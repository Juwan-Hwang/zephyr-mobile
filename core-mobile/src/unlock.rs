//! 解锁检测（契约 §24）：AI / 流媒体服务对某个节点出口的判定，复用桌面 `zephyr-unlock`（只读子模块）。
//!
//! 流程（平台侧）：`unlockProbeDefinition(nodeId)` 取单节点代理定义 → mihomo-mobile `zm_probe_listener_open`
//! 起临时 SOCKS5 监听 → `UnlockRunner.run("socks5h://user:pass@127.0.0.1:port", ids, perCheckMs)`（阻塞，放后台线程）
//! → `recordUnlock` 入缓存 → `zm_probe_listener_close`（finally 里关）。
//!
//! TLS：reqwest 的 builder 一律 `.tls_certs_only(webpki 根证书)`，不走 rustls-platform-verifier
//! （Android 上它要先经 JNI 初始化，否则建 client 直接失败），三端行为一致，也不受用户自装 CA 影响。
//! `.proxy()` 同时关掉了系统代理探测。

use crate::engine::MobileCore;
use crate::error::MobileError;
use rustc_hash::FxHashMap;
use serde::{Deserialize, Serialize};
use std::path::Path;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, OnceLock};
use std::time::Duration;

/// 每项检测的默认时限（与桌面 unlock_check 一致）；perCheckMs 传 0 时使用。
pub const DEFAULT_PER_CHECK_MS: u32 = 45_000;
const MIN_PER_CHECK_MS: u32 = 1_000;
const MAX_PER_CHECK_MS: u32 = 120_000;
/// 缓存最多保留的节点数（超出丢最早检测的）。
const CACHE_NODES: usize = 256;
const CACHE_FILE: &str = "unlock.json";

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
#[cfg_attr(feature = "uniffi", derive(uniffi::Enum))]
pub enum UnlockVerdict {
    Available,
    Restricted,
    Partial,
    Undetermined,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
#[cfg_attr(feature = "uniffi", derive(uniffi::Enum))]
pub enum UnlockBasis {
    ServiceResponse,
    OfficialList,
    Inferred,
    None,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
#[cfg_attr(feature = "uniffi", derive(uniffi::Enum))]
pub enum UnlockCategory {
    Ai,
    Streaming,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
#[cfg_attr(feature = "uniffi", derive(uniffi::Enum))]
pub enum UnlockSurface {
    Web,
    App,
    Api,
    Cli,
    Ide,
    Stream,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[cfg_attr(feature = "uniffi", derive(uniffi::Record))]
pub struct UnlockSpec {
    pub id: String,
    pub name: String,
    pub category: UnlockCategory,
    pub surface: UnlockSurface,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[cfg_attr(feature = "uniffi", derive(uniffi::Record))]
pub struct UnlockEvidence {
    pub request: String,
    pub observed: String,
}

/// 一项检测的结果。字段与桌面 `CheckResult` 的 JSON 一一对应（snake_case → camelCase），
/// 不带英文 `note`（平台按 `noteKey` 翻译，键与桌面 i18n 相同）与 `verification`。
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[cfg_attr(feature = "uniffi", derive(uniffi::Record))]
pub struct UnlockResult {
    pub id: String,
    pub name: String,
    pub category: UnlockCategory,
    pub surface: UnlockSurface,
    pub verdict: UnlockVerdict,
    pub basis: UnlockBasis,
    /// ISO 3166-1 alpha-2
    pub region: Option<String>,
    pub reason: Option<String>,
    pub note_key: Option<String>,
    pub evidence: Vec<UnlockEvidence>,
    pub elapsed_ms: u64,
    /// `YYYY-MM-DD`
    pub verified_at: String,
    pub rule_stale: bool,
}

/// 桌面 `CheckResult` 序列化后的形状（`tests/fixtures/contract/check-results.json`）。
/// 映射走 JSON 而不是逐字段拷贝：桌面那边改名或改枚举值时，这里与共享样本测试一起失败。
#[derive(Deserialize)]
struct WireResult {
    id: String,
    name: String,
    category: UnlockCategory,
    surface: UnlockSurface,
    verdict: UnlockVerdict,
    basis: UnlockBasis,
    region: Option<String>,
    reason: Option<String>,
    note_key: Option<String>,
    evidence: Vec<UnlockEvidence>,
    elapsed_ms: u64,
    verified_at: String,
    rule_stale: bool,
}

impl From<WireResult> for UnlockResult {
    fn from(w: WireResult) -> Self {
        Self {
            id: w.id,
            name: w.name,
            category: w.category,
            surface: w.surface,
            verdict: w.verdict,
            basis: w.basis,
            region: w.region,
            reason: w.reason,
            note_key: w.note_key,
            evidence: w.evidence,
            elapsed_ms: w.elapsed_ms,
            verified_at: w.verified_at,
            rule_stale: w.rule_stale,
        }
    }
}

/// 桌面结果 JSON（数组）→ 契约记录。
pub(crate) fn results_from_json(v: serde_json::Value) -> Result<Vec<UnlockResult>, MobileError> {
    let wire: Vec<WireResult> = serde_json::from_value(v).map_err(|e| MobileError::Invalid(format!("unlock result: {e}")))?;
    Ok(wire.into_iter().map(UnlockResult::from).collect())
}

fn spec_from(s: &zephyr_unlock::Spec) -> Result<UnlockSpec, MobileError> {
    let v = serde_json::to_value(s).map_err(|e| MobileError::Invalid(e.to_string()))?;
    serde_json::from_value(v).map_err(|e| MobileError::Invalid(format!("unlock spec: {e}")))
}

/// 全部检测项，按展示顺序。
#[cfg_attr(feature = "uniffi", uniffi::export)]
pub fn unlock_catalog() -> Vec<UnlockSpec> {
    zephyr_unlock::catalog().iter().filter_map(|s| spec_from(s).ok()).collect()
}

/// webpki 根证书（Mozilla 列表）转成 reqwest 证书，进程内只转一次；Probe 的 builder 工厂会被调两次。
fn roots() -> &'static [reqwest::Certificate] {
    static ROOTS: OnceLock<Vec<reqwest::Certificate>> = OnceLock::new();
    ROOTS.get_or_init(|| webpki_root_certs::TLS_SERVER_ROOT_CERTS.iter().filter_map(|c| reqwest::Certificate::from_der(c.as_ref()).ok()).collect())
}

/// 经 `proxy_url` 出站的 client builder：只信任 webpki 根证书，不碰平台验证器与系统代理。
pub(crate) fn client_builder(proxy: &reqwest::Proxy) -> reqwest::ClientBuilder {
    reqwest::Client::builder().proxy(proxy.clone()).tls_certs_only(roots().iter().cloned())
}

/// 一次解锁检测。阻塞调用，平台放后台线程；`cancel()` 让进行中的（以及之后的）`run` 返回 `cancelled`。
/// 一个 runner 对应一次检测：取消后不再复用，下次检测新建一个。
#[cfg_attr(feature = "uniffi", derive(uniffi::Object))]
pub struct UnlockRunner {
    cancelled: AtomicBool,
    running: AtomicBool,
    notify: Arc<tokio::sync::Notify>,
}

impl Default for UnlockRunner {
    fn default() -> Self {
        Self { cancelled: AtomicBool::new(false), running: AtomicBool::new(false), notify: Arc::new(tokio::sync::Notify::new()) }
    }
}

#[cfg_attr(feature = "uniffi", uniffi::export)]
impl UnlockRunner {
    #[cfg_attr(feature = "uniffi", uniffi::constructor)]
    pub fn new() -> Arc<Self> {
        Arc::new(Self::default())
    }

    /// proxy_url：`socks5h://user:pass@127.0.0.1:port`（zm_probe_listener_open 的返回拼成；socks5h 让域名在节点出口解析）。
    /// ids：要跑的检测 id（`unlockCatalog` 的 id），空 = 全部；未知 id 忽略。per_check_ms：每项时限，0 = 45000，限制在 1000–120000。
    /// 结果按目录顺序。同一个 runner 同时只能跑一次（否则 invalid）。
    pub fn run(&self, proxy_url: String, ids: Vec<String>, per_check_ms: u32) -> Result<Vec<UnlockResult>, MobileError> {
        if self.cancelled.load(Ordering::SeqCst) {
            return Err(MobileError::Cancelled);
        }
        if self.running.swap(true, Ordering::SeqCst) {
            return Err(MobileError::Invalid("unlock runner already running".into()));
        }
        let out = self.run_inner(&proxy_url, &ids, per_check_ms);
        self.running.store(false, Ordering::SeqCst);
        out
    }

    pub fn cancel(&self) {
        self.cancelled.store(true, Ordering::SeqCst);
        // notify_one 在没有等待者时留一个许可：run 刚好还没开始等也不会漏掉
        self.notify.notify_one();
        self.notify.notify_waiters();
    }
}

impl UnlockRunner {
    fn run_inner(&self, proxy_url: &str, ids: &[String], per_check_ms: u32) -> Result<Vec<UnlockResult>, MobileError> {
        let proxy = proxy_for(proxy_url)?;
        let per_check = Duration::from_millis(u64::from(clamp_per_check(per_check_ms)));
        let probe = zephyr_unlock::Probe::new(|| client_builder(&proxy)).map_err(MobileError::Invalid)?;
        let rt = tokio::runtime::Builder::new_current_thread().enable_all().build()?;
        let notify = self.notify.clone();
        let results = rt.block_on(async {
            let work = zephyr_unlock::run(&probe, ids, per_check);
            let stop = notify.notified();
            futures_util::pin_mut!(work, stop);
            match futures_util::future::select(work, stop).await {
                futures_util::future::Either::Left((r, _)) => Some(r),
                futures_util::future::Either::Right(_) => None,
            }
        });
        // 先丢掉 probe 再关运行时：连接池里的连接在运行时上注销
        drop(probe);
        rt.shutdown_timeout(Duration::from_millis(200));
        let results = match results {
            Some(r) if !self.cancelled.load(Ordering::SeqCst) => r,
            _ => return Err(MobileError::Cancelled),
        };
        let v = serde_json::to_value(&results).map_err(|e| MobileError::Invalid(e.to_string()))?;
        results_from_json(v)
    }
}

fn clamp_per_check(ms: u32) -> u32 {
    if ms == 0 {
        DEFAULT_PER_CHECK_MS
    } else {
        ms.clamp(MIN_PER_CHECK_MS, MAX_PER_CHECK_MS)
    }
}

/// 只收 socks5h / socks5 / http 代理（本地探测监听）；其它写法报 invalid。
fn proxy_for(url: &str) -> Result<reqwest::Proxy, MobileError> {
    let scheme = url.split("://").next().unwrap_or_default().to_ascii_lowercase();
    if !matches!(scheme.as_str(), "socks5h" | "socks5" | "http") || !url.contains("://") {
        return Err(MobileError::Invalid("unlock proxy url: expected socks5h://user:pass@127.0.0.1:port".into()));
    }
    reqwest::Proxy::all(url).map_err(|e| MobileError::Invalid(format!("unlock proxy url: {e}")))
}

/// 每个节点最近一次检测：(检测时刻毫秒, 结果)。
#[derive(Default, Serialize, Deserialize)]
pub(crate) struct UnlockCache {
    nodes: FxHashMap<u64, (i64, Vec<UnlockResult>)>,
}

impl UnlockCache {
    fn open(dir: &Path) -> Self {
        std::fs::read(dir.join(CACHE_FILE)).ok().and_then(|b| serde_json::from_slice(&b).ok()).unwrap_or_default()
    }

    fn save(&self, dir: &Path) {
        // 缓存写失败不影响检测本身（下次启动只是看不到旧结果）
        if let Ok(b) = serde_json::to_vec(self) {
            let tmp = dir.join(format!("{CACHE_FILE}.tmp"));
            if std::fs::write(&tmp, b).is_ok() {
                let _ = std::fs::rename(&tmp, dir.join(CACHE_FILE));
            }
        }
    }

    fn insert(&mut self, id: u64, at: i64, results: Vec<UnlockResult>) {
        self.nodes.insert(id, (at, results));
        while self.nodes.len() > CACHE_NODES {
            let Some(oldest) = self.nodes.iter().min_by_key(|(_, (at, _))| *at).map(|(k, _)| *k) else { break };
            self.nodes.remove(&oldest);
        }
    }
}

fn now_millis() -> i64 {
    std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map(|d| d.as_millis() as i64).unwrap_or(0)
}

impl MobileCore {
    fn with_unlock<R>(&self, f: impl FnOnce(&mut UnlockCache) -> R) -> R {
        let mut g = self.unlock.lock();
        let cache = g.get_or_insert_with(|| UnlockCache::open(&self.dir));
        f(cache)
    }
}

#[cfg_attr(feature = "uniffi", uniffi::export)]
impl MobileCore {
    /// 单节点代理定义（JSON 数组，一项，name = id 十六进制；与 latencyTestBatch 同格式），交给 zm_probe_listener_open。
    /// 节点不存在或订阅里找不到定义 → not_found。
    pub fn unlock_probe_definition(&self, node_id: u64) -> Result<String, MobileError> {
        let defs = self.latency_test_batch(vec![node_id])?;
        let v: serde_json::Value = serde_json::from_str(&defs).map_err(|e| MobileError::Invalid(e.to_string()))?;
        if v.as_array().is_none_or(|a| a.is_empty()) {
            return Err(MobileError::NotFound(format!("node {node_id:x}")));
        }
        Ok(defs)
    }

    /// 记下某节点的一次检测结果（覆盖旧的；与旧结果合并由平台决定，只跑了部分 id 时平台先合并再记）。
    /// 落盘到数据目录，最多保留 256 个节点。
    pub fn record_unlock(&self, node_id: u64, results: Vec<UnlockResult>, now_millis: i64) {
        self.with_unlock(|c| {
            c.insert(node_id, now_millis, results);
            c.save(&self.dir);
        });
    }

    /// 某节点最近一次检测结果；从未检测或超过 max_age_millis（≤0 = 不限）→ 空数组。
    pub fn unlock_results(&self, node_id: u64, max_age_millis: i64) -> Vec<UnlockResult> {
        let now = now_millis();
        self.with_unlock(|c| match c.nodes.get(&node_id) {
            Some((at, r)) if max_age_millis <= 0 || now - at <= max_age_millis => r.clone(),
            _ => Vec::new(),
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// 桌面共享样本（vendor/zephyr/crates/unlock/tests/fixtures/contract/check-results.json）：
    /// 桌面前端与 zephyr-unlock 都对拍它；这里核对映射到契约记录后的每个字段。
    const FIXTURE: &str = include_str!("../../vendor/zephyr/crates/unlock/tests/fixtures/contract/check-results.json");

    #[test]
    fn fixture_maps_to_contract_records() {
        let v: serde_json::Value = serde_json::from_str(FIXTURE).unwrap();
        let r = results_from_json(v).unwrap();
        assert_eq!(r.len(), 5);
        assert_eq!(
            r[0],
            UnlockResult {
                id: "openai_api".into(),
                name: "OpenAI API".into(),
                category: UnlockCategory::Ai,
                surface: UnlockSurface::Api,
                verdict: UnlockVerdict::Available,
                basis: UnlockBasis::ServiceResponse,
                region: Some("JP".into()),
                reason: None,
                note_key: None,
                evidence: vec![
                    UnlockEvidence { request: "GET api.openai.com/cdn-cgi/trace".into(), observed: "ip=2001:db8:1::1 loc=JP warp=off".into() },
                    UnlockEvidence { request: "GET api.openai.com/v1/models".into(), observed: r#"401 {"error":{"type":"invalid_request_error"}}"#.into() },
                ],
                elapsed_ms: 812,
                verified_at: "2026-12-15".into(),
                rule_stale: false,
            }
        );
        assert_eq!(
            (r[1].verdict, r[1].basis, r[1].region.as_deref(), r[1].reason.as_deref()),
            (UnlockVerdict::Restricted, UnlockBasis::ServiceResponse, Some("HK"), Some("app-unavailable-in-region"))
        );
        assert_eq!(
            (r[2].category, r[2].surface, r[2].verdict, r[2].reason.as_deref()),
            (UnlockCategory::Streaming, UnlockSurface::Stream, UnlockVerdict::Partial, Some("originals_only"))
        );
        assert!(r[2].evidence.is_empty());
        assert_eq!(
            (r[3].surface, r[3].basis, r[3].note_key.as_deref(), r[3].rule_stale),
            (UnlockSurface::Cli, UnlockBasis::Inferred, Some("codex_inherits_api"), true)
        );
        assert_eq!(
            (r[4].verdict, r[4].basis, r[4].region.as_deref(), r[4].reason.as_deref()),
            (UnlockVerdict::Undetermined, UnlockBasis::None, None, Some("google_sorry"))
        );
        assert_eq!(r[4].elapsed_ms, 1500);
    }

    /// 真实 CheckResult（而不是样本 JSON）经同一条路径映射：桌面字段名或枚举值变了这里会失败。
    #[test]
    fn real_check_results_map() {
        let specs = zephyr_unlock::catalog();
        let v = serde_json::to_value(
            specs
                .iter()
                .map(|s| zephyr_unlock::CheckResult {
                    id: s.id,
                    name: s.name,
                    category: s.category,
                    surface: s.surface,
                    verdict: zephyr_unlock::Verdict::Undetermined,
                    basis: zephyr_unlock::Basis::None,
                    region: None,
                    reason: Some("timeout".into()),
                    note: None,
                    note_key: None,
                    evidence: vec![],
                    elapsed_ms: 1,
                    verification: zephyr_unlock::Verification::Unverified,
                    verified_at: "2026-12-15",
                    rule_stale: false,
                })
                .collect::<Vec<_>>(),
        )
        .unwrap();
        let r = results_from_json(v).unwrap();
        assert_eq!(r.len(), specs.len());
        assert!(r.iter().all(|x| x.verdict == UnlockVerdict::Undetermined && x.reason.as_deref() == Some("timeout")));
    }

    #[test]
    fn catalog_is_complete_and_ordered() {
        let c = unlock_catalog();
        assert_eq!(c.len(), zephyr_unlock::catalog().len());
        assert!(c.len() >= 20);
        assert!(c.iter().any(|s| s.id == "openai_api" && s.category == UnlockCategory::Ai && s.surface == UnlockSurface::Api));
        assert!(c.iter().any(|s| s.id == "netflix" && s.category == UnlockCategory::Streaming));
        let mut ids: Vec<&str> = c.iter().map(|s| s.id.as_str()).collect();
        ids.sort_unstable();
        ids.dedup();
        assert_eq!(ids.len(), c.len(), "id 唯一");
    }

    #[test]
    fn builder_skips_platform_verifier() {
        assert!(roots().len() > 100);
        let p = proxy_for("socks5h://u:p@127.0.0.1:1080").unwrap();
        // tls_certs_only 时 build 不调用 rustls-platform-verifier（Android 上未经 JNI 初始化会在这里报错）
        client_builder(&p).build().unwrap();
        zephyr_unlock::Probe::new(|| client_builder(&p)).unwrap();
    }

    #[test]
    fn proxy_url_validation_and_clamp() {
        assert!(proxy_for("socks5h://u:p@127.0.0.1:1").is_ok());
        assert!(proxy_for("http://127.0.0.1:1").is_ok());
        assert!(proxy_for("127.0.0.1:1").is_err());
        assert!(proxy_for("ftp://127.0.0.1:1").is_err());
        assert_eq!(clamp_per_check(0), DEFAULT_PER_CHECK_MS);
        assert_eq!(clamp_per_check(5), MIN_PER_CHECK_MS);
        assert_eq!(clamp_per_check(999_999), MAX_PER_CHECK_MS);
    }

    #[test]
    fn cancel_before_run_and_unreachable_proxy() {
        let r = UnlockRunner::new();
        r.cancel();
        assert!(matches!(r.run("socks5h://u:p@127.0.0.1:1".into(), vec![], 0), Err(MobileError::Cancelled)));
        // 无人监听的本地端口：每项很快失败，结果是 undetermined 而不是错误
        let r = UnlockRunner::new();
        let out = r.run("socks5h://u:p@127.0.0.1:1".into(), vec!["openai_api".into(), "netflix".into()], 3000).unwrap();
        assert_eq!(out.iter().map(|x| x.id.as_str()).collect::<Vec<_>>(), ["openai_api", "netflix"]);
        assert!(out.iter().all(|x| x.verdict == UnlockVerdict::Undetermined));
        assert!(r.run("bad".into(), vec![], 0).is_err());
    }

    #[test]
    fn cancel_interrupts_running_check() {
        // 一个接受连接但从不回应的本地监听：检测会一直等到 cancel
        let l = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let port = l.local_addr().unwrap().port();
        // 不 join：接受的连接数取决于检测实现，线程随测试进程结束
        std::thread::spawn(move || {
            let _conns: Vec<_> = l.incoming().collect();
        });
        let r = UnlockRunner::new();
        let r2 = r.clone();
        let t = std::thread::spawn(move || r2.run(format!("socks5h://u:p@127.0.0.1:{port}"), vec!["openai_api".into()], 60_000));
        std::thread::sleep(Duration::from_millis(300));
        let t0 = std::time::Instant::now();
        r.cancel();
        assert!(matches!(t.join().unwrap(), Err(MobileError::Cancelled)));
        assert!(t0.elapsed() < Duration::from_secs(2));
    }

    #[test]
    fn cache_records_expires_and_persists() {
        let d = tempfile::tempdir().unwrap();
        let core = MobileCore::new(d.path().to_string_lossy().into()).unwrap();
        assert!(core.unlock_results(7, 0).is_empty());
        let v: serde_json::Value = serde_json::from_str(FIXTURE).unwrap();
        let r = results_from_json(v).unwrap();
        let now = now_millis();
        core.record_unlock(7, r.clone(), now - 10_000);
        assert_eq!(core.unlock_results(7, 0), r);
        assert_eq!(core.unlock_results(7, 60_000), r);
        assert!(core.unlock_results(7, 1_000).is_empty());
        drop(core);
        let core = MobileCore::new(d.path().to_string_lossy().into()).unwrap();
        assert_eq!(core.unlock_results(7, 0), r, "重启后从磁盘恢复");
        assert!(core.unlock_probe_definition(7).is_err(), "空库没有节点定义");
    }

    #[test]
    fn cache_keeps_newest_nodes() {
        let mut c = UnlockCache::default();
        for i in 0..(CACHE_NODES as u64 + 10) {
            c.insert(i, i as i64, vec![]);
        }
        assert_eq!(c.nodes.len(), CACHE_NODES);
        assert!(!c.nodes.contains_key(&0) && c.nodes.contains_key(&(CACHE_NODES as u64 + 9)));
    }
}
