//! mihomo-ohos：libzmihomo.so（mihomo-mobile 的 cgo c-shared，zm_* C ABI）的 napi-ohos 薄层，只在 VPN 扩展进程用。
//!
//! ArkTS 侧：`import mihomo from 'libmihomo_ohos.so'`，类型见 `index.d.ts`（手写，`gen-dts.mjs --check` 与本文件核对）。
//! - libzmihomo.so 用 `dlopen` 按需加载（`load()`），不在 DT_NEEDED 里：缺库时本模块照常加载，`load()` 返回错误串，
//!   ArkTS 侧据此保持 `MihomoNative.available = false`（失败关闭），而不是整个 import 变成 undefined。
//! - 会阻塞的 zm_start / zm_reload / zm_url_test 走 napi_async_work（`AsyncTask`），ArkTS 侧是 Promise；其余同步。
//! - 返回 `char*` 的 zm_* 由本层 `zm_free`。
//! - `setSocketHook(fn)`：zm_set_socket_hook 的 JS 版。mihomo 每建一个出站 socket，在 Go 线程上回调 C 钩子，
//!   这里经 threadsafe function 把 `(fd, network)` 排到 ArkTS 主线程，阻塞等 JS 返回 `boolean` 或 `Promise<boolean>`
//!   （典型实现：`VpnConnection.protect(fd)`）；超时、抛错、拒绝、返回非布尔都按拒连处理（fail-closed）。

use std::ffi::{c_char, c_int, c_void, CStr, CString};
use std::future::Future;
use std::pin::pin;
use std::sync::mpsc::{sync_channel, RecvTimeoutError};
use std::sync::{Arc, Mutex, OnceLock, RwLock};
use std::task::{Context, Poll, Wake, Waker};
use std::thread::{self, Thread};
use std::time::{Duration, Instant};

use napi_derive_ohos::napi;
use napi_ohos::bindgen_prelude::{AsyncTask, Either, FnArgs, Promise};
use napi_ohos::threadsafe_function::{ThreadsafeFunction, ThreadsafeFunctionCallMode};
use napi_ohos::{Env, Error, Result, Status, Task};

// ---------- dlopen ----------

extern "C" {
    fn dlopen(filename: *const c_char, flags: c_int) -> *mut c_void;
    fn dlsym(handle: *mut c_void, symbol: *const c_char) -> *mut c_void;
    fn dlerror() -> *mut c_char;
}
const RTLD_NOW: c_int = 2;

type HookFnC = extern "C" fn(ctx: *mut c_void, fd: c_int, network: *const c_char) -> c_int;

/// libzmihomo.so 的函数表（签名见 mihomo-mobile/zmihomo.go 头注释）。
struct Zm {
    start: unsafe extern "C" fn(*const c_char, *const c_char, *const c_char) -> *mut c_char,
    reload: unsafe extern "C" fn(*const c_char) -> *mut c_char,
    stop: unsafe extern "C" fn(),
    running: unsafe extern "C" fn() -> c_int,
    traffic: unsafe extern "C" fn(*mut i64, *mut i64, *mut i64, *mut i64),
    memory: unsafe extern "C" fn() -> i64,
    set_memory_limit: unsafe extern "C" fn(i64),
    free_os_memory: unsafe extern "C" fn(),
    url_test: unsafe extern "C" fn(*const c_char, *const c_char, c_int, c_int) -> *mut c_char,
    logs: unsafe extern "C" fn(i64, *const c_char, c_int) -> *mut c_char,
    set_socket_hook: unsafe extern "C" fn(Option<HookFnC>, *mut c_void),
    set_geodata_timeout: unsafe extern "C" fn(i64),
    version: unsafe extern "C" fn() -> *mut c_char,
    free: unsafe extern "C" fn(*mut c_char),
    /// 契约 §24.c 单节点出站监听（较新的 libzmihomo 才有；缺符号不影响加载，调用时报错）。
    probe_open: Option<unsafe extern "C" fn(*const c_char, i64) -> *mut c_char>,
    probe_close: Option<unsafe extern "C" fn(*const c_char) -> c_int>,
}

/// 第一次成功的加载结果（进程内只加载一次：Go 运行时不能卸载）。失败可以换路径再试。
static ZM: OnceLock<Zm> = OnceLock::new();
static LOAD_LOCK: Mutex<()> = Mutex::new(());
static LAST_ERROR: Mutex<Option<String>> = Mutex::new(None);

fn last_dlerror() -> String {
    let p = unsafe { dlerror() };
    if p.is_null() {
        "unknown dlerror".to_string()
    } else {
        unsafe { CStr::from_ptr(p) }.to_string_lossy().into_owned()
    }
}

unsafe fn sym<T: Copy>(h: *mut c_void, name: &CStr) -> std::result::Result<T, String> {
    let p = unsafe { dlsym(h, name.as_ptr()) };
    if p.is_null() {
        return Err(format!("missing symbol {}", name.to_string_lossy()));
    }
    debug_assert_eq!(std::mem::size_of::<T>(), std::mem::size_of::<*mut c_void>());
    Ok(unsafe { std::mem::transmute_copy::<*mut c_void, T>(&p) })
}

/// 可选符号：缺了返回 None（旧库照常加载）。
unsafe fn opt_sym<T: Copy>(h: *mut c_void, name: &CStr) -> Option<T> {
    unsafe { sym(h, name) }.ok()
}

fn open(path: &str) -> std::result::Result<Zm, String> {
    let c = CString::new(path).map_err(|_| "path contains NUL".to_string())?;
    let h = unsafe { dlopen(c.as_ptr(), RTLD_NOW) };
    if h.is_null() {
        return Err(format!("dlopen {path}: {}", last_dlerror()));
    }
    unsafe {
        Ok(Zm {
            start: sym(h, c"zm_start")?,
            reload: sym(h, c"zm_reload")?,
            stop: sym(h, c"zm_stop")?,
            running: sym(h, c"zm_running")?,
            traffic: sym(h, c"zm_traffic")?,
            memory: sym(h, c"zm_memory")?,
            set_memory_limit: sym(h, c"zm_set_memory_limit")?,
            free_os_memory: sym(h, c"zm_free_os_memory")?,
            url_test: sym(h, c"zm_url_test")?,
            logs: sym(h, c"zm_logs")?,
            set_socket_hook: sym(h, c"zm_set_socket_hook")?,
            set_geodata_timeout: sym(h, c"zm_set_geodata_timeout")?,
            version: sym(h, c"zm_version")?,
            free: sym(h, c"zm_free")?,
            probe_open: opt_sym(h, c"zm_probe_listener_open"),
            probe_close: opt_sym(h, c"zm_probe_listener_close"),
        })
    }
}

fn zm() -> Result<&'static Zm> {
    ZM.get().ok_or_else(|| {
        let why = LAST_ERROR.lock().unwrap().clone().unwrap_or_else(|| "load() not called".to_string());
        Error::new(Status::GenericFailure, format!("libzmihomo not loaded: {why}"))
    })
}

/// 接管 zm_* 返回的 C 串：NULL → None，否则拷成 String 并 zm_free。
fn take(z: &Zm, p: *mut c_char) -> Option<String> {
    if p.is_null() {
        return None;
    }
    let s = unsafe { CStr::from_ptr(p) }.to_string_lossy().into_owned();
    unsafe { (z.free)(p) };
    Some(s)
}

fn cstr(s: &str, what: &str) -> Result<CString> {
    CString::new(s).map_err(|_| Error::new(Status::InvalidArg, format!("{what} contains NUL")))
}

/// 本模块版本（Cargo 包版本）。
#[napi]
pub fn version() -> String {
    env!("CARGO_PKG_VERSION").to_string()
}

/// 加载 libzmihomo.so。`path` 省略 = 按 soname 在应用的库命名空间里找（HAP 的 libs/<abi>/）。
/// 返回 null = 已加载（之前成功过也算），否则 dlopen / dlsym 的错误串（可换路径再调）。
#[napi]
pub fn load(path: Option<String>) -> Option<String> {
    let _g = LOAD_LOCK.lock().unwrap();
    if ZM.get().is_some() {
        return None;
    }
    let path = path.unwrap_or_else(|| "libzmihomo.so".to_string());
    match open(&path) {
        Ok(z) => {
            let _ = ZM.set(z);
            *LAST_ERROR.lock().unwrap() = None;
            None
        }
        Err(e) => {
            *LAST_ERROR.lock().unwrap() = Some(e.clone());
            Some(e)
        }
    }
}

/// libzmihomo.so 已加载。
#[napi]
pub fn loaded() -> bool {
    ZM.get().is_some()
}

/// 最近一次 load 失败的原因（成功后为 null）。
#[napi]
pub fn load_error() -> Option<String> {
    LAST_ERROR.lock().unwrap().clone()
}

// ---------- 阻塞调用：AsyncTask ----------

pub struct StartTask {
    home: CString,
    cfg: CString,
    ctl: CString,
}

impl Task for StartTask {
    type Output = Option<String>;
    type JsValue = Option<String>;
    fn compute(&mut self) -> Result<Self::Output> {
        let z = zm()?;
        Ok(take(z, unsafe { (z.start)(self.home.as_ptr(), self.cfg.as_ptr(), self.ctl.as_ptr()) }))
    }
    fn resolve(&mut self, _env: Env, out: Self::Output) -> Result<Self::JsValue> {
        Ok(out)
    }
}

/// zm_start：resolve null = 成功，string = 内核错误串。
#[napi(ts_return_type = "Promise<string | null>")]
pub fn start(home_dir: String, config_yaml: String, controller_unix: String) -> Result<AsyncTask<StartTask>> {
    zm()?;
    Ok(AsyncTask::new(StartTask {
        home: cstr(&home_dir, "homeDir")?,
        cfg: cstr(&config_yaml, "configYaml")?,
        ctl: cstr(&controller_unix, "controllerUnix")?,
    }))
}

pub struct ReloadTask {
    cfg: CString,
}

impl Task for ReloadTask {
    type Output = Option<String>;
    type JsValue = Option<String>;
    fn compute(&mut self) -> Result<Self::Output> {
        let z = zm()?;
        Ok(take(z, unsafe { (z.reload)(self.cfg.as_ptr()) }))
    }
    fn resolve(&mut self, _env: Env, out: Self::Output) -> Result<Self::JsValue> {
        Ok(out)
    }
}

/// zm_reload：同一 tun fd、新配置。resolve null = 成功。
#[napi(ts_return_type = "Promise<string | null>")]
pub fn reload(config_yaml: String) -> Result<AsyncTask<ReloadTask>> {
    zm()?;
    Ok(AsyncTask::new(ReloadTask { cfg: cstr(&config_yaml, "configYaml")? }))
}

pub struct UrlTestTask {
    proxies: CString,
    url: CString,
    timeout_ms: i32,
    concurrency: i32,
}

impl Task for UrlTestTask {
    type Output = String;
    type JsValue = String;
    fn compute(&mut self) -> Result<Self::Output> {
        let z = zm()?;
        let p = unsafe { (z.url_test)(self.proxies.as_ptr(), self.url.as_ptr(), self.timeout_ms, self.concurrency) };
        take(z, p).ok_or_else(|| Error::new(Status::GenericFailure, "zm_url_test returned NULL".to_string()))
    }
    fn resolve(&mut self, _env: Env, out: Self::Output) -> Result<Self::JsValue> {
        Ok(out)
    }
}

/// zm_url_test：返回 JSON（mihomo-mobile/urltest.go）。
#[napi(ts_return_type = "Promise<string>")]
pub fn url_test(proxies_json: String, url: String, timeout_ms: i32, concurrency: i32) -> Result<AsyncTask<UrlTestTask>> {
    zm()?;
    Ok(AsyncTask::new(UrlTestTask {
        proxies: cstr(&proxies_json, "proxiesJson")?,
        url: cstr(&url, "url")?,
        timeout_ms,
        concurrency,
    }))
}

// ---------- 同步调用 ----------

/// zm_stop：返回时内核已停（不关 tun fd）。未加载时什么都不做（停止路径不抛）。
#[napi]
pub fn stop() {
    if let Some(z) = ZM.get() {
        unsafe { (z.stop)() };
    }
}

/// zm_running != 0；未加载为 false。
#[napi]
pub fn running() -> bool {
    ZM.get().is_some_and(|z| unsafe { (z.running)() } != 0)
}

#[napi(object)]
pub struct Traffic {
    pub up_bps: i64,
    pub down_bps: i64,
    pub up_total: i64,
    pub down_total: i64,
}

/// zm_traffic；未加载为全 0。
#[napi]
pub fn traffic() -> Traffic {
    let (mut a, mut b, mut c, mut d) = (0i64, 0i64, 0i64, 0i64);
    if let Some(z) = ZM.get() {
        unsafe { (z.traffic)(&mut a, &mut b, &mut c, &mut d) };
    }
    Traffic { up_bps: a, down_bps: b, up_total: c, down_total: d }
}

/// zm_memory：mihomo 自报字节数；未加载为 0。
#[napi]
pub fn memory() -> i64 {
    ZM.get().map_or(0, |z| unsafe { (z.memory)() })
}

/// zm_set_memory_limit。
#[napi]
pub fn set_memory_limit(bytes: i64) -> Result<()> {
    let z = zm()?;
    unsafe { (z.set_memory_limit)(bytes) };
    Ok(())
}

/// zm_free_os_memory；未加载时什么都不做（内存告警路径不抛）。
#[napi]
pub fn free_os_memory() {
    if let Some(z) = ZM.get() {
        unsafe { (z.free_os_memory)() };
    }
}

/// zm_logs：返回 JSON（mihomo-mobile/logs.go）。
#[napi]
pub fn logs(since: i64, min_level: String, limit: i32) -> Result<String> {
    let z = zm()?;
    let lv = cstr(&min_level, "minLevel")?;
    take(z, unsafe { (z.logs)(since, lv.as_ptr(), limit) })
        .ok_or_else(|| Error::new(Status::GenericFailure, "zm_logs returned NULL".to_string()))
}

/// zm_set_geodata_timeout：缺地理数据时启动前下载的总时限（毫秒）；<0 恢复默认 15000，0 = 只用本地文件。
#[napi]
pub fn set_geodata_timeout(ms: i64) -> Result<()> {
    let z = zm()?;
    unsafe { (z.set_geodata_timeout)(ms) };
    Ok(())
}

/// zm_version，例如 "mihomo v1.19.35"。
#[napi]
pub fn mihomo_version() -> Result<String> {
    let z = zm()?;
    take(z, unsafe { (z.version)() }).ok_or_else(|| Error::new(Status::GenericFailure, "zm_version returned NULL".to_string()))
}

// ---------- 解锁检测的单节点出站监听（契约 §24.c）----------

/// 已加载的 libzmihomo 带 zm_probe_listener_open / close。
#[napi]
pub fn probe_supported() -> bool {
    ZM.get().is_some_and(|z| z.probe_open.is_some() && z.probe_close.is_some())
}

/// zm_probe_listener_open：在 127.0.0.1 上为一个节点开临时 SOCKS5（用户名 / 密码随机）监听。
/// 返回 JSON：成功 `{"id","port","user","pass"}`，失败 `{"error":"..."}`（原样透传）。
#[napi]
pub fn probe_listener_open(proxy_json: String, idle_ms: i64) -> Result<String> {
    let z = zm()?;
    let f = z.probe_open.ok_or_else(|| Error::new(Status::GenericFailure, "zm_probe_listener_open missing".to_string()))?;
    let p = cstr(&proxy_json, "proxyJson")?;
    take(z, unsafe { f(p.as_ptr(), idle_ms) })
        .ok_or_else(|| Error::new(Status::GenericFailure, "zm_probe_listener_open returned NULL".to_string()))
}

/// zm_probe_listener_close：true = 已关闭，false = 不存在（已空闲关闭 / 从未打开）。未加载 / 缺符号为 false（finally 路径不抛）。
#[napi]
pub fn probe_listener_close(id: String) -> bool {
    let Some(z) = ZM.get() else { return false };
    let Some(f) = z.probe_close else { return false };
    let Ok(c) = CString::new(id) else { return false };
    unsafe { f(c.as_ptr()) == 1 }
}

// ---------- 出站 socket 钩子 ----------

type HookArgs = FnArgs<(i32, String)>;
type HookRet = Either<bool, Promise<bool>>;
type HookFn = ThreadsafeFunction<HookArgs, HookRet, HookArgs, Status, false>;

struct Hook {
    tsfn: HookFn,
    timeout: Duration,
}

static HOOK: RwLock<Option<Arc<Hook>>> = RwLock::new(None);

/// 钩子拒连时的返回码（只进 mihomo 的错误串 "socket hook rejected … rc=N"，便于看日志区分原因）。
const RC_REJECTED: c_int = 1; // JS 返回 false
const RC_CALL_FAILED: c_int = 2; // threadsafe function 已关闭 / 排队失败
const RC_TIMEOUT: c_int = 3; // 超时
const RC_JS_ERROR: c_int = 4; // JS 抛错 / Promise 拒绝 / 返回值不是布尔

struct Unpark(Thread);
impl Wake for Unpark {
    fn wake(self: Arc<Self>) {
        self.0.unpark();
    }
}

/// 在当前（Go）线程上等一个 future，至多到 deadline。Promise 的 then/catch 在 JS 线程上执行后唤醒本线程。
fn block_until<F: Future>(f: F, deadline: Instant) -> Option<F::Output> {
    let waker = Waker::from(Arc::new(Unpark(thread::current())));
    let mut cx = Context::from_waker(&waker);
    let mut f = pin!(f);
    loop {
        if let Poll::Ready(v) = f.as_mut().poll(&mut cx) {
            return Some(v);
        }
        let now = Instant::now();
        if now >= deadline {
            return None;
        }
        thread::park_timeout(deadline - now);
    }
}

extern "C" fn socket_hook(_ctx: *mut c_void, fd: c_int, network: *const c_char) -> c_int {
    let hook = match HOOK.read() {
        Ok(g) => g.clone(),
        Err(_) => return RC_CALL_FAILED,
    };
    // 卸载与 Go 侧换指针之间的竞争：已卸载就放行（与 Go 侧“卸载后放行”一致）。
    let Some(hook) = hook else { return 0 };
    let net = if network.is_null() {
        String::new()
    } else {
        unsafe { CStr::from_ptr(network) }.to_string_lossy().into_owned()
    };
    let deadline = Instant::now() + hook.timeout;
    let (tx, rx) = sync_channel::<std::result::Result<HookRet, String>>(1);
    let st = hook.tsfn.call_with_return_value(
        FnArgs::from((fd, net)),
        ThreadsafeFunctionCallMode::NonBlocking,
        move |r: Result<HookRet>, _env: Env| {
            let _ = tx.send(r.map_err(|e| e.reason.clone()));
            Ok(())
        },
    );
    if st != Status::Ok {
        return RC_CALL_FAILED;
    }
    let first = match rx.recv_timeout(deadline.saturating_duration_since(Instant::now())) {
        Ok(v) => v,
        Err(RecvTimeoutError::Timeout) => return RC_TIMEOUT,
        Err(RecvTimeoutError::Disconnected) => return RC_CALL_FAILED,
    };
    let ok = match first {
        Ok(Either::A(b)) => b,
        Ok(Either::B(p)) => match block_until(p, deadline) {
            Some(Ok(b)) => b,
            Some(Err(_)) => return RC_JS_ERROR,
            None => return RC_TIMEOUT,
        },
        Err(_) => return RC_JS_ERROR,
    };
    if ok {
        0
    } else {
        RC_REJECTED
    }
}

/// 安装 / 卸载（null）出站 socket 钩子。`hook(fd, network)` 在 ArkTS 主线程上执行，返回 `true`（或 resolve true）放行；
/// `false`、抛错、拒绝、非布尔、超过 `timeoutMs`（默认 5000）都拒连。回调里不得 close fd。
/// 注意：钩子等待期间 mihomo 的那个拨号阻塞；ArkTS 主线程被同步调用占住时（例如 `stop()`），钩子会等到超时。
#[napi(ts_args_type = "hook: ((fd: number, network: string) => boolean | Promise<boolean>) | null, timeoutMs?: number")]
pub fn set_socket_hook(hook: Option<HookFn>, timeout_ms: Option<u32>) -> Result<()> {
    let z = zm()?;
    let timeout = Duration::from_millis(u64::from(timeout_ms.unwrap_or(5000).max(1)));
    match hook {
        Some(tsfn) => {
            *HOOK.write().unwrap() = Some(Arc::new(Hook { tsfn, timeout }));
            unsafe { (z.set_socket_hook)(Some(socket_hook), std::ptr::null_mut()) };
        }
        None => {
            unsafe { (z.set_socket_hook)(None, std::ptr::null_mut()) };
            *HOOK.write().unwrap() = None;
        }
    }
    Ok(())
}

#[cfg(all(target_os = "linux", not(target_env = "ohos")))]
mod host_shim;
