fn main() -> Result<(), Box<dyn std::error::Error>> {
    println!("cargo:rerun-if-changed=sra.proto");
    prost_build::Config::new()
        .type_attribute(".", "#[derive(serde::Serialize, serde::Deserialize)]")
        .protoc_executable(protoc_bin_vendored::protoc_bin_path()?)
        .compile_protos(&["sra.proto"], &["."])?;
    Ok(())
}
