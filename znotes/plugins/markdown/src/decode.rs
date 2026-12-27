//! Decoding of images, at the size they are shown. Only `znotes-markdown-image` does it: a process can be stopped at any
//! moment, and all its memory goes with it.

use crate::raster::{Raster, LARGEST_AREA};
use objc2::rc::Retained;
use objc2::runtime::AnyObject;
use objc2::AnyThread;
use objc2_app_kit::*;
use objc2_foundation::*;

/// The first frame, not larger than `largest` pixels in width and in height.
pub fn decode(data: &[u8], largest: (u32, u32)) -> Option<Raster> {
    let start = data.strip_prefix(b"\xef\xbb\xbf").unwrap_or(data).trim_ascii_start();
    if start.starts_with(b"<") {
        drawing(data, largest)
    } else {
        pixels(data, largest)
    }
}

#[link(name = "ImageIO", kind = "framework")]
extern "C-unwind" {
    // CFData, CFDictionary and CFString are NSData, NSDictionary and NSString. What `Create` and `Copy` give is owned.
    fn CGImageSourceCreateWithData(data: &NSData, options: Option<&Options>) -> *mut AnyObject;
    fn CGImageSourceCopyPropertiesAtIndex(source: &AnyObject, at: usize, options: Option<&Options>) -> *mut Options;
    fn CGImageSourceCreateThumbnailAtIndex(source: &AnyObject, at: usize, options: &Options) -> *mut AnyObject;
    static kCGImagePropertyPixelWidth: &'static NSString;
    static kCGImagePropertyPixelHeight: &'static NSString;
    static kCGImagePropertyOrientation: &'static NSString;
    static kCGImageSourceCreateThumbnailFromImageAlways: &'static NSString;
    static kCGImageSourceCreateThumbnailWithTransform: &'static NSString;
    static kCGImageSourceThumbnailMaxPixelSize: &'static NSString;
    static kCGImageSourceShouldCacheImmediately: &'static NSString;
}

#[link(name = "CoreGraphics", kind = "framework")]
extern "C-unwind" {
    fn CGColorSpaceIsWideGamutRGB(space: *const AnyObject) -> bool;
}

type Options = NSDictionary<NSString, AnyObject>;

/// How many times smaller the image becomes: it fits both ways. Not more than `most`.
fn scale(size: (f64, f64), largest: (u32, u32), most: f64) -> f64 {
    let fit = |have: f64, want: u32| f64::from(want.max(1)) / have;
    fit(size.0, largest.0).min(fit(size.1, largest.1)).min(most)
}

/// Whole pixels, at least one.
fn whole(size: (f64, f64), scale: f64, largest: (u32, u32)) -> (u32, u32) {
    let side = |n: f64, most: u32| ((n * scale).ceil() as u32).clamp(1, most.max(1));
    (side(size.0, largest.0), side(size.1, largest.1))
}

/// PNG, JPEG, GIF, HEIC, WebP…
fn pixels(data: &[u8], largest: (u32, u32)) -> Option<Raster> {
    let data = NSData::with_bytes(data);
    // SAFETY: the types are as described above, and the results are checked for NULL by `from_raw`.
    let (bitmap, size, scale) = unsafe {
        let source = Retained::from_raw(CGImageSourceCreateWithData(&data, None))?;
        // Only the header is read here.
        let about = Retained::from_raw(CGImageSourceCopyPropertiesAtIndex(&source, 0, None))?;
        let number = |key| about.objectForKey(key)?.downcast_ref::<NSNumber>().map(|n| n.doubleValue());
        let (w, h) = (number(kCGImagePropertyPixelWidth)?, number(kCGImagePropertyPixelHeight)?);
        if w < 1.0 || h < 1.0 || w * h > LARGEST_AREA {
            return None;
        }
        // 5…8: the camera was turned on its side.
        let turned = number(kCGImagePropertyOrientation).is_some_and(|o| o >= 5.0);
        let size = if turned { (h, w) } else { (w, h) };
        let scale = scale(size, largest, 1.0);
        let (yes, longest) = (NSNumber::new_bool(true), NSNumber::new_f64((w.max(h) * scale).ceil().max(1.0)));
        let options = NSDictionary::<NSString, AnyObject>::from_slices(
            &[
                kCGImageSourceCreateThumbnailFromImageAlways,
                kCGImageSourceCreateThumbnailWithTransform,
                kCGImageSourceShouldCacheImmediately,
                kCGImageSourceThumbnailMaxPixelSize,
            ],
            &[&*yes, &*yes, &*yes, &*longest],
        );
        let image = Retained::from_raw(CGImageSourceCreateThumbnailAtIndex(&source, 0, &options))?;
        let image: *const AnyObject = &*image;
        (NSBitmapImageRep::initWithCGImage(NSBitmapImageRep::alloc(), &*image.cast()), size, scale)
    };
    // SAFETY: a color space of Core Graphics, alive as long as the one of AppKit.
    let wide = bitmap.colorSpace().CGColorSpace().is_some_and(|c| unsafe {
        let c: *const _ = &*c;
        CGColorSpaceIsWideGamutRGB(c.cast())
    });
    // As ImageIO rounded it: scaled once more, it would be blurred.
    let made = |n: isize, most: u32| u32::try_from(n).ok().map(|n| n.clamp(1, most.max(1)));
    let (w, h) = (made(bitmap.pixelsWide(), largest.0)?, made(bitmap.pixelsHigh(), largest.1)?);
    let pixels = draw(w, h, wide, |all| {
        bitmap.drawInRect(all);
    })?;
    Some(Raster { width: w, height: h, size, whole: scale >= 1.0, wide, pixels })
}

/// SVG. `NSImage` has no address to start from here, and it loads nothing that the file refers to.
fn drawing(data: &[u8], largest: (u32, u32)) -> Option<Raster> {
    let source = NSImage::initWithData(NSImage::alloc(), &NSData::with_bytes(data))?;
    let size = source.size();
    let sane = |n: f64| n.is_finite() && (1.0..1e6).contains(&n);
    if !sane(size.width) || !sane(size.height) {
        return None;
    }
    let size = (size.width, size.height);
    // It has no pixels of its own: twice as many as points are enough for any screen.
    let scale = scale(size, largest, 2.0);
    let (w, h) = whole(size, scale, largest);
    if f64::from(w) * f64::from(h) > LARGEST_AREA {
        return None;
    }
    let pixels = draw(w, h, false, |all| source.drawInRect(all))?;
    Some(Raster { width: w, height: h, size, whole: scale >= 2.0, wide: false, pixels })
}

/// The pixels `f` draws into the rectangle it gets.
fn draw(w: u32, h: u32, wide: bool, f: impl FnOnce(NSRect)) -> Option<Vec<u8>> {
    let row = w as usize * 4;
    // SAFETY: with no planes given the bitmap has its own memory.
    let bitmap = unsafe {
        NSBitmapImageRep::initWithBitmapDataPlanes_pixelsWide_pixelsHigh_bitsPerSample_samplesPerPixel_hasAlpha_isPlanar_colorSpaceName_bytesPerRow_bitsPerPixel(
            NSBitmapImageRep::alloc(), std::ptr::null_mut(), w as isize, h as isize, 8, 4, true, false, NSDeviceRGBColorSpace, row as isize, 32,
        )?
    };
    let space = if wide { NSColorSpace::displayP3ColorSpace() } else { NSColorSpace::sRGBColorSpace() };
    let bitmap = bitmap.bitmapImageRepByRetaggingWithColorSpace(&space)?;
    // The current context belongs to the thread.
    let context = NSGraphicsContext::graphicsContextWithBitmapImageRep(&bitmap)?;
    NSGraphicsContext::setCurrentContext(Some(&context));
    f(NSRect::new(NSPoint::ZERO, NSSize::new(w.into(), h.into())));
    context.flushGraphics();
    NSGraphicsContext::setCurrentContext(None);
    let from = bitmap.bitmapData();
    if from.is_null() || bitmap.bytesPerRow() != row as isize {
        return None;
    }
    // SAFETY: that many rows of that length were asked for above.
    Some(unsafe { std::slice::from_raw_parts(from, row * h as usize) }.to_vec())
}
