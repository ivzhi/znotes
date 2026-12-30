// Draws the background of the window of the disk image: an arrow from znotes to Applications. Called by dmg.sh.
// Usage: swift dmg-background.swift <file.tiff> <width> <height> <icon size> <x and y of znotes> <x and y of Applications>
// The file has two pictures, for usual screens and for Retina. No words: they would need a translation.
import CoreGraphics
import Foundation
import ImageIO

let arguments = CommandLine.arguments
let numbers = arguments.dropFirst(2).compactMap(Double.init)
guard arguments.count == 9, numbers.count == 7 else { fatalError("wrong arguments") }
let (width, height, icon) = (numbers[0], numbers[1], numbers[2])
let (from, to) = (CGPoint(x: numbers[3], y: numbers[4]), CGPoint(x: numbers[5], y: numbers[6]))
let space = CGColorSpace(name: CGColorSpace.sRGB)!

func color(_ hex: Int) -> CGColor {
    CGColor(colorSpace: space, components: [16, 8, 0].map { CGFloat(hex >> $0 & 0xFF) / 255 } + [1])!
}

func picture(scale: Double) -> CGImage {
    let context = CGContext(data: nil, width: Int(width * scale), height: Int(height * scale), bitsPerComponent: 8, bytesPerRow: 0,
                            space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
    // Points from the upper left corner, as Finder counts.
    context.translateBy(x: 0, y: height * scale)
    context.scaleBy(x: scale, y: -scale)
    // Light in dark mode too: over a picture Finder writes the names of the files in black in both modes.
    context.setFillColor(color(0xE8ECF8))
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))

    let gap = icon / 2 + 34
    let (start, end, y) = (from.x + gap, to.x - gap, from.y)
    let head = 20.0
    context.setStrokeColor(color(0x6474AC))
    context.setLineWidth(9)
    context.setLineCap(.round)
    context.setLineJoin(.round)
    context.move(to: CGPoint(x: start, y: y))
    context.addLine(to: CGPoint(x: end, y: y))
    context.move(to: CGPoint(x: end - head, y: y - head))
    context.addLine(to: CGPoint(x: end, y: y))
    context.addLine(to: CGPoint(x: end - head, y: y + head))
    context.strokePath()
    return context.makeImage()!
}

let url = URL(fileURLWithPath: arguments[1]) as CFURL
let file = CGImageDestinationCreateWithURL(url, "public.tiff" as CFString, 2, nil)!
for scale in [1.0, 2.0] {
    let options: [CFString: Any] = [
        kCGImagePropertyDPIWidth: 72 * scale, kCGImagePropertyDPIHeight: 72 * scale,
        kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFCompression: 5],  // LZW
    ]
    CGImageDestinationAddImage(file, picture(scale: scale), options as CFDictionary)
}
guard CGImageDestinationFinalize(file) else { fatalError("cannot write \(arguments[1])") }
