fn main() {
    napi_build_ohos::setup();
    if std::env::var("CARGO_CFG_TARGET_ENV").as_deref() == Ok("ohos") {
        println!("cargo:rustc-cdylib-link-arg=-Wl,-soname,libmihomo_ohos.so");
    } else if std::env::var("CARGO_CFG_TARGET_OS").as_deref() == Ok("linux") {
        // 主机测试：库内 napi_module_register 绑定到 src/host_shim.rs（同 core-ohos）。
        println!("cargo:rustc-cdylib-link-arg=-Wl,-Bsymbolic");
    }
}
