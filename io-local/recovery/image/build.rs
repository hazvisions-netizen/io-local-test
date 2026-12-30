fn main() {
    let here = std::env::var("CARGO_MANIFEST_DIR").unwrap();
    println!("cargo:rustc-link-arg-bins=-L{here}");
    println!("cargo:rustc-link-arg-bin=skeleton-a=-Ta.ld");
    println!("cargo:rustc-link-arg-bin=skeleton-b=-Tb.ld");
    println!("cargo:rerun-if-changed=.");
}
