//! Builds the text storage of the editor (`Sources/CSoftText`) into the plugin, see `src/table/soft.m`.

const SHARED: &str = "../../Sources/CSoftText";
const CLASSES: [&str; 3] = ["ZSoftTextStorage", "ZSoftString", "ZSoftContentStorage"];

fn main() {
    let version = std::env::var("CARGO_PKG_VERSION").expect("cargo sets it").replace(['.', '-', '+'], "_");
    let mut build = cc::Build::new();
    build.file("src/table/soft.m").include(SHARED).include(format!("{SHARED}/include"));
    // `-Wextra` does not like parameters of blocks that are not used.
    build.flag("-fobjc-arc").extra_warnings(false);
    for class in CLASSES {
        build.define(class, format!("ZnotesCsv{}_{version}", &class[1..]).as_str());
    }
    build.compile("soft");
    println!("cargo:rustc-link-lib=framework=AppKit");
    println!("cargo:rerun-if-changed={SHARED}");
    println!("cargo:rerun-if-changed=src/table/soft.m");
}
