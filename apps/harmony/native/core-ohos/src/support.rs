//! 手写的转换辅助：错误、数值、BigInt、后台线程与建库进度回调。`generated.rs` 只调用这里的函数。

use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Arc;

use napi_ohos::bindgen_prelude::{BigInt, FnArgs};
use napi_ohos::threadsafe_function::{ThreadsafeFunction, ThreadsafeFunctionCallMode};
use napi_ohos::{Error, Result, Status};
use zephyr_mobile_core::engine::BuildProgress;
use zephyr_mobile_core::nodes::BuildPhase;
use zephyr_mobile_core::MobileError;

/// MobileError → JS Error。message 形如 `SceneNotFound: <详情>`（`Cancelled` 只有变体名），
/// 前缀即 UniFFI 的变体名，平台按契约 §16.b① 表映射成 ErrorCode。
/// 新增变体时这里的 match 不再穷尽，编译失败提醒同步。
pub fn to_napi(e: MobileError) -> Error {
    let (variant, detail) = match e {
        MobileError::Io(s) => ("Io", s),
        MobileError::Invalid(s) => ("Invalid", s),
        MobileError::Corrupt(s) => ("Corrupt", s),
        MobileError::NotFound(s) => ("NotFound", s),
        MobileError::RuleInputInvalid(s) => ("RuleInputInvalid", s),
        MobileError::SubscriptionInvalid(s) => ("SubscriptionInvalid", s),
        MobileError::StaleToken(s) => ("StaleToken", s),
        MobileError::SubscriptionNotFound(s) => ("SubscriptionNotFound", s),
        MobileError::SceneNotFound(s) => ("SceneNotFound", s),
        MobileError::NotRunning(s) => ("NotRunning", s),
        MobileError::Cancelled => return Error::new(Status::GenericFailure, "Cancelled".to_string()),
    };
    Error::new(Status::GenericFailure, format!("{variant}: {detail}"))
}

/// 入参不合法（枚举字符串未知、数值越界、BigInt 有损）：与核心的 `MobileError::Invalid` 同形。
pub fn invalid(what: impl std::fmt::Display) -> Error {
    to_napi(MobileError::Invalid(what.to_string()))
}

/// 节点 id 等 64 位标识：JS 侧是 bigint（xxh3 指纹会超过 2^53，不能用 number）。
pub fn big_u64(v: BigInt, field: &str) -> Result<u64> {
    let (signed, value, lossless) = v.get_u64();
    if signed || !lossless {
        return Err(invalid(format!("{field}: not a u64 bigint")));
    }
    Ok(value)
}

pub fn u64_from(v: i64, field: &str) -> Result<u64> {
    u64::try_from(v).map_err(|_| invalid(format!("{field}: negative")))
}

pub fn u16_from(v: u32, field: &str) -> Result<u16> {
    u16::try_from(v).map_err(|_| invalid(format!("{field}: out of range")))
}

/// 在 tokio 阻塞线程池里跑核心调用，不占 ArkTS 主线程。
pub async fn blocking<T, F>(f: F) -> Result<T>
where
    T: Send + 'static,
    F: FnOnce() -> std::result::Result<T, MobileError> + Send + 'static,
{
    napi_ohos::tokio::task::spawn_blocking(f)
        .await
        .map_err(|e| Error::new(Status::GenericFailure, format!("join: {e}")))?
        .map_err(to_napi)
}

/// JS 进度回调 `(phase, done, total) => boolean | void`，在主线程上执行。
/// `FnArgs` 把元组展开成三个参数（裸元组会作为一个数组参数传入）。
pub type ProgressArgs = FnArgs<(String, i64, i64)>;
pub type ProgressFn = ThreadsafeFunction<ProgressArgs, bool, ProgressArgs, Status, false>;

/// BuildProgress 的 JS 实现。回调异步排到主线程执行：返回 `false` 后，下一次 onProgress 起核心收到取消
/// （与 UniFFI 同步返回相比晚一拍；核心按阶段回调，取消仍及时）。返回 undefined / 抛错都当作继续。
pub struct JsProgress {
    tsfn: ProgressFn,
    cancelled: Arc<AtomicBool>,
}

impl JsProgress {
    pub fn boxed(tsfn: ProgressFn) -> Box<dyn BuildProgress> {
        Box::new(Self { tsfn, cancelled: Arc::new(AtomicBool::new(false)) })
    }
}

impl BuildProgress for JsProgress {
    fn on_progress(&self, phase: BuildPhase, done: u64, total: u64) -> bool {
        if self.cancelled.load(Ordering::Acquire) {
            return false;
        }
        let flag = self.cancelled.clone();
        let phase = crate::generated::build_phase_to_js(phase);
        self.tsfn.call_with_return_value(
            FnArgs::from((phase, done as i64, total as i64)),
            ThreadsafeFunctionCallMode::NonBlocking,
            move |r, _env| {
                if let Ok(false) = r {
                    flag.store(true, Ordering::Release);
                }
                Ok(())
            },
        );
        !self.cancelled.load(Ordering::Acquire)
    }
}
