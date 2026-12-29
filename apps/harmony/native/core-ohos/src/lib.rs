//! core-ohos：core-mobile 的 napi-ohos 薄层。
//!
//! ArkTS 侧：`import core from 'libcore_ohos.so'`，类型见 `index.d.ts`。
//! 不做业务逻辑：core-mobile 的每个 UniFFI 导出一对一转发，只做类型转换。
//! - `generated.rs`：由 `gen-bindings.mjs` 从 core-mobile 源码生成（Record / Enum 转换与全部方法）；
//! - `support.rs`：手写的错误、数值、BigInt、后台线程与进度回调辅助；
//! - 本文件：UniFFI Object（MobileCore、MihomoClient，feature unlock 下还有 UnlockRunner）的 napi 类与构造函数，及 core-ohos 自身的 version / greeting。

use std::sync::Arc;

use napi_derive_ohos::napi;
use napi_ohos::Result;
use zephyr_mobile_core::{engine::core_greeting, mihomo::MihomoClient as Mihomo, MobileCore as Core};

// 注意：`#[napi] impl` 只认在它之前展开过的 `#[napi(js_name = …)] struct`，否则用 Rust 名注册，
// 而 napi 按 TypeId 合并类、最后注册的名字生效（ArkTS 侧会看到 `JsMobileCore`）。
// 所以 generated / support 模块声明放在本文件末尾，两个类的 struct 先展开。
use support::to_napi;

/// core-ohos 自身版本（Cargo 包版本）。
#[napi]
pub fn version() -> String {
    env!("CARGO_PKG_VERSION").to_string()
}

/// zephyr-core 链接探针（与生成的 `coreGreeting` 相同，保留给 M0 的调用方）。
#[napi]
pub fn greeting() -> String {
    core_greeting()
}

/// 包装 core-mobile 的 `MobileCore`；方法在 `generated.rs`。
#[napi(js_name = "MobileCore")]
pub struct JsMobileCore {
    pub(crate) inner: Arc<Core>,
}

#[napi]
impl JsMobileCore {
    /// data_dir：应用沙箱 filesDir 下的目录。
    #[napi(constructor)]
    pub fn new(data_dir: String) -> Result<Self> {
        Ok(Self { inner: Core::new(data_dir).map_err(to_napi)? })
    }
}

/// 包装 core-mobile 的 `MihomoClient`（mihomo external-controller 的 unix socket 客户端）；方法在 `generated.rs`。
#[napi(js_name = "MihomoClient")]
pub struct JsMihomoClient {
    pub(crate) inner: Arc<Mihomo>,
}

#[napi]
impl JsMihomoClient {
    /// socket_path：控制 socket 路径。构造不连接，调用方法时才连。
    #[napi(constructor)]
    pub fn new(socket_path: String) -> Self {
        Self { inner: Mihomo::new(socket_path) }
    }
}

/// 包装 core-mobile 的 `UnlockRunner`（契约 §24.b，一次解锁检测）；方法在 `generated.rs`。只在 feature `unlock` 下编译。
#[cfg(feature = "unlock")]
#[napi(js_name = "UnlockRunner")]
pub struct JsUnlockRunner {
    pub(crate) inner: Arc<zephyr_mobile_core::unlock::UnlockRunner>,
}

#[cfg(feature = "unlock")]
#[napi]
impl JsUnlockRunner {
    #[napi(constructor)]
    #[allow(clippy::new_without_default)]
    pub fn new() -> Self {
        Self { inner: zephyr_mobile_core::unlock::UnlockRunner::new() }
    }
}

pub mod generated;
#[cfg(all(target_os = "linux", not(target_env = "ohos")))]
mod host_shim;
pub mod support;
