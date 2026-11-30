use which::which;

/// Building this crate has an undeclared dependency on the `bpf-linker` binary.
/// This causes cargo to rebuild the crate when the linker changes.
fn main() {
    let bpf_linker = which("bpf-linker").unwrap();
    println!("cargo:rerun-if-changed={}", bpf_linker.to_str().unwrap());
}
