fn main() {
    println!("cargo:rerun-if-env-changed=TEXO_EDITION");
    println!("cargo::rustc-check-cfg=cfg(texo_internal)");
    match std::env::var("TEXO_EDITION").unwrap_or_default().trim() {
        "" | "external" => {}
        "internal" => println!("cargo:rustc-cfg=texo_internal"),
        value => panic!("Invalid TEXO_EDITION: {value}"),
    }
}
