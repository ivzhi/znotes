//! Packs the engine of Mermaid for `znotes-diagram`, which holds it inside: 2.7 MB become 0.9 MB.

use std::{env, fs, path::Path};

/// `COMPRESSION_LZFSE` of macOS.
const LZFSE: i32 = 0x801;

#[link(name = "compression")]
extern "C" {
    fn compression_encode_buffer(
        to: *mut u8,
        room: usize,
        from: *const u8,
        length: usize,
        scratch: *mut u8,
        algorithm: i32,
    ) -> usize;
}

fn main() {
    let engine = "assets/mermaid.min.js";
    println!("cargo:rerun-if-changed=build.rs");
    println!("cargo:rerun-if-changed={engine}");
    let from = fs::read(engine).expect("the engine is in assets");
    let mut to = vec![0; from.len()];
    // SAFETY: both buffers are as long as said; without a scratch buffer the function makes its own.
    let length = unsafe {
        compression_encode_buffer(to.as_mut_ptr(), to.len(), from.as_ptr(), from.len(), std::ptr::null_mut(), LZFSE)
    };
    assert!(length > 0, "the engine cannot be packed");
    let out = env::var("OUT_DIR").expect("set by cargo");
    fs::write(Path::new(&out).join("mermaid.lzfse"), &to[..length]).expect("the packed engine is written");
    println!("cargo:rustc-env=MERMAID_LENGTH={}", from.len());
}
