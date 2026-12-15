fn main() -> std::io::Result<()> {
    let schema = "../../proto/apple/media.proto";
    println!("cargo:rerun-if-changed={schema}");
    prost_build::compile_protos(&[schema], &["../../proto"])?;
    Ok(())
}
