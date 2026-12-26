fn main() {
    // the phone's pages are compiled into the exe
    println!("cargo:rerun-if-changed=../web/index.html");
    println!("cargo:rerun-if-changed=../web/viewer.html");
    tauri_build::build()
}
