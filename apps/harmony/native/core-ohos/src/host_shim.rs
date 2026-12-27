//! 仅主机测试（host-test.sh 在 Node.js 里加载本库；鸿蒙构建不编译本文件）。
//! napi-ohos 按鸿蒙 ArkNAPI 的行为写了两处，Node.js 上不成立；这里在库内截住（build.rs 给主机构建加了
//! `-Wl,-Bsymbolic`，库内调用绑定到这里而不是 Node 导出的同名函数）：
//! 1. 模块构造函数把一个栈上的 `napi_module` 交给 `napi_module_register`：ArkNAPI 拷贝它，Node 只存指针，
//!    返回后悬空，加载时跳到垃圾地址（SIGBUS）。这里空实现，Node 随后照惯例 dlsym `napi_register_module_v1`。
//! 2. 构造类实例后 `napi_wrap` 的引用要 `napi_reference_unref` 一次（ArkNAPI 的引用初始计数是 1）；Node 的初始计数是 0，
//!    unref 失败，构造抛 "Failed to ref class"。这里转发给 Node 的实现，计数已为 0 时当作成功。

use std::ffi::{c_char, c_void};

use napi_ohos::sys;

extern "C" {
    fn dlopen(filename: *const c_char, flags: i32) -> *mut c_void;
    fn dlsym(handle: *mut c_void, symbol: *const c_char) -> *mut c_void;
}
const RTLD_NOW: i32 = 2;

#[no_mangle]
pub extern "C" fn napi_module_register(_module: *mut sys::napi_module) {}

type UnrefFn = unsafe extern "C" fn(sys::napi_env, sys::napi_ref, *mut u32) -> sys::napi_status;

#[no_mangle]
pub unsafe extern "C" fn napi_reference_unref(env: sys::napi_env, r: sys::napi_ref, result: *mut u32) -> sys::napi_status {
    // 主程序（node）的句柄：RTLD_DEFAULT / RTLD_NEXT 都不行——本库带 DT_SYMBOLIC 时先搜自己（无限递归），
    // 而 node 排在本库之前，RTLD_NEXT 找不到它。
    let real = unsafe { dlsym(dlopen(std::ptr::null(), RTLD_NOW), c"napi_reference_unref".as_ptr()) };
    if real.is_null() {
        return sys::Status::napi_generic_failure;
    }
    let real: UnrefFn = unsafe { std::mem::transmute(real) };
    match unsafe { real(env, r, result) } {
        sys::Status::napi_generic_failure => {
            if !result.is_null() {
                unsafe { *result = 0 };
            }
            sys::Status::napi_ok
        }
        s => s,
    }
}
