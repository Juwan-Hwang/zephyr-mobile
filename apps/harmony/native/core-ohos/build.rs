fn main() {
    napi_build_ohos::setup();
    if std::env::var("CARGO_CFG_TARGET_ENV").as_deref() == Ok("ohos") {
        // 给 .so 一个 SONAME，便于 HAP 打包与 readelf 核对。
        println!("cargo:rustc-cdylib-link-arg=-Wl,-soname,libcore_ohos.so");
    } else if std::env::var("CARGO_CFG_TARGET_OS").as_deref() == Ok("linux") {
        // 主机测试：库内对 napi_module_register / napi_reference_unref 的调用绑定到 src/host_shim.rs，而不是 Node 导出的那个。
        println!("cargo:rustc-cdylib-link-arg=-Wl,-Bsymbolic");
    }
}
