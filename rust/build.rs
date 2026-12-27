fn main() {
    // ONNX Runtime 1.29.0 iOS static library references UIDevice (UIKit) and nw_path_* (Network).
    if std::env::var("CARGO_CFG_TARGET_OS").as_deref() == Ok("ios") {
        println!("cargo:rustc-link-lib=framework=UIKit");
        println!("cargo:rustc-link-lib=framework=Network");
    }
}
