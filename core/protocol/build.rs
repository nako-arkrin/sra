fn main() -> Result<(), Box<dyn std::error::Error>> {
    println!("cargo:rerun-if-changed=sra.proto");
    prost_build::Config::new()
        .type_attribute(".", "#[derive(serde::Serialize, serde::Deserialize)]")
        .field_attribute(".sra.v1.Window.can_quit", "#[serde(default)]")
        .field_attribute(
            ".sra.v1.App.icon_png",
            "#[serde(default, skip_serializing_if = \"Vec::is_empty\")]",
        )
        .field_attribute(
            ".sra.v1.App.file_extensions",
            "#[serde(default, skip_serializing_if = \"Vec::is_empty\")]",
        )
        .field_attribute(
            ".sra.v1.App.content_types",
            "#[serde(default, skip_serializing_if = \"Vec::is_empty\")]",
        )
        .field_attribute(
            ".sra.v1.AppList.tailscale_address",
            "#[serde(default, skip_serializing_if = \"Option::is_none\")]",
        )
        .field_attribute(
            ".sra.v1.AppList.wallpaper_rgba",
            "#[serde(default, skip_serializing_if = \"Vec::is_empty\")]",
        )
        .field_attribute(
            ".sra.v1.AppList.host_model",
            "#[serde(default, skip_serializing_if = \"Option::is_none\")]",
        )
        .protoc_executable(protoc_bin_vendored::protoc_bin_path()?)
        .compile_protos(&["sra.proto"], &["."])?;
    Ok(())
}
