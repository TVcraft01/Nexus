use std::env;
use std::path::PathBuf;
use std::process::Command;

fn main() {
    println!("cargo:rerun-if-changed=c/ort_embed.c");
    println!("cargo:rerun-if-changed=c/onnxruntime_c_api.h");
    if env::var("CARGO_CFG_TARGET_OS").as_deref() != Ok("linux") {
        return;
    }
    let out = PathBuf::from(env::var("OUT_DIR").unwrap());
    let obj = out.join("ort_embed.o");
    let lib = out.join("libort_embed.a");
    let status = Command::new("cc")
        .args(["-O2", "-fPIC", "-c", "c/ort_embed.c", "-Ic"])
        .arg("-o")
        .arg(&obj)
        .status()
        .expect("run cc for probe shim");
    assert!(status.success(), "cc failed for c/ort_embed.c");
    let status = Command::new("ar")
        .args(["rcs"])
        .arg(&lib)
        .arg(&obj)
        .status()
        .expect("run ar for probe shim");
    assert!(status.success(), "ar failed for orb probe shim");
    println!("cargo:rustc-link-search=native={}", out.display());
    println!("cargo:rustc-link-lib=static=ort_embed");
    println!("cargo:rustc-link-lib=dl");
}
