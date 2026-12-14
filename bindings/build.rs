fn main() -> Result<(), Box<dyn std::error::Error>> {
    println!("cargo:rerun-if-changed=src");
    let root = std::env::var("CARGO_MANIFEST_DIR")?;
    let output = std::path::PathBuf::from(std::env::var("OUT_DIR")?).join("sra.h");
    cbindgen::Builder::new()
        .with_crate(root)
        .with_language(cbindgen::Language::C)
        .with_include_guard("SRA_H")
        .generate()?
        .write_to_file(output);
    Ok(())
}
