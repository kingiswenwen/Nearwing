fn main() {
    println!("cargo:rerun-if-changed=vendor/rustdesk/message.proto");
    protobuf_codegen::Codegen::new()
        .pure()
        .cargo_out_dir("protos")
        .include("vendor/rustdesk")
        .input("vendor/rustdesk/message.proto")
        .customize(protobuf_codegen::Customize::default().tokio_bytes(true))
        .run_from_script();
}
