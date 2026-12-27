//! 仅主机测试（host-test.sh 在 Node.js 里加载本库；鸿蒙构建不编译本文件）。
//! napi-ohos 的模块构造函数把一个栈上的 `napi_module` 交给 `napi_module_register`：ArkNAPI 拷贝它，Node 只存指针，
//! 返回后悬空，加载时 SIGBUS。build.rs 给主机构建加了 `-Wl,-Bsymbolic`，库内调用绑定到这里的空实现，
//! Node 随后照惯例 dlsym `napi_register_module_v1`（同 core-ohos/src/host_shim.rs 第 1 条；本库没有类，不需要第 2 条）。

use napi_ohos::sys;

#[no_mangle]
pub extern "C" fn napi_module_register(_module: *mut sys::napi_module) {}
