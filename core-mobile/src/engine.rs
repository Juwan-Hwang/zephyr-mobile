//! UniFFI 导出的 `MobileCore`：CoreEngine（Swift/Kotlin）只包这一层。
//! 线程安全：内部 RwLock；节点库/规则替换为原子换指针，查询不阻塞写入。

use crate::diff::{diff_sorted, NodeDiff};
use crate::error::MobileError;
use crate::latency::{LatencyCache, LatencySample};
use crate::nodes::{BuildPhase, NodeQueryResult, NodeRow, NodeStore, NodeStoreBuilder, RegionSection};
use crate::rules::{Layer, LayerBuilder, LayerKind, RuleLayerInfo, RuleSet, RuleTrace};
use crate::subs::{FetchedSubscription, SubStore, Subscription, SubscriptionDiff, SubscriptionsSummary};
use parking_lot::{Mutex, RwLock};
use roaring::RoaringBitmap;
use rustc_hash::FxHashMap;
use std::collections::VecDeque;
use std::path::PathBuf;
use std::sync::Arc;

#[derive(Debug, Clone, PartialEq)]
#[cfg_attr(feature = "uniffi", derive(uniffi::Record))]
pub struct NodeIndex {
    pub total: u64,
    pub sections: Vec<RegionSection>,
}

#[derive(Debug, Clone, PartialEq)]
#[cfg_attr(feature = "uniffi", derive(uniffi::Record))]
pub struct NodePage {
    pub rows: Vec<NodeRow>,
    pub offset: u64,
    pub total: u64,
}

#[derive(Debug, Clone, PartialEq)]
#[cfg_attr(feature = "uniffi", derive(uniffi::Record))]
pub struct SubscriptionSource {
    pub id: u16,
    /// Clash/mihomo YAML 全文
    pub yaml: String,
}

/// 节点 + 延迟（场景候选 / 最快节点）。
#[derive(Debug, Clone, PartialEq)]
#[cfg_attr(feature = "uniffi", derive(uniffi::Record))]
pub struct RankedNode {
    pub row: NodeRow,
    /// 最近一次延迟；-1 = 超时
    pub latency_ms: i32,
    pub tested_at: i64,
    /// 桌面端 smart_selector 分数（P90 延迟 + 成功率 + 稳定性，越高越好）
    pub score: f64,
}

#[derive(Debug, Clone, PartialEq)]
#[cfg_attr(feature = "uniffi", derive(uniffi::Record))]
pub struct BuildReport {
    pub total: u64,
    pub skipped: u64,
    pub diff: NodeDiff,
    pub took_millis: u64,
}

#[derive(Debug, Clone, PartialEq)]
#[cfg_attr(feature = "uniffi", derive(uniffi::Record))]
pub struct RuleStats {
    pub total: u64,
    pub layers: Vec<RuleLayerInfo>,
    pub disk_bytes: u64,
}

const QUERY_CACHE: usize = 8;

#[cfg_attr(feature = "uniffi", derive(uniffi::Object))]
pub struct MobileCore {
    pub(crate) dir: PathBuf,
    pub(crate) store: RwLock<Option<Arc<NodeStore>>>,
    pub(crate) rules: RwLock<Arc<RuleSet>>,
    pub(crate) queries: Mutex<VecDeque<(u64, Arc<RoaringBitmap>)>>,
    pub(crate) next_token: Mutex<u64>,
    pub(crate) generation: Mutex<u64>,
    pub(crate) subs: Mutex<SubStore>,
    pub(crate) latency: Mutex<LatencyCache>,
    /// (库代际, 指纹 → 行号)：只为测过速的节点建，按需扫描补齐
    pub(crate) fp_pos: Mutex<(u64, FxHashMap<u64, u32>)>,
    pub(crate) scenes: Mutex<crate::scenes::SceneStore>,
    /// 场景自动切换：复用桌面端 failover 策略（clash-prism-core FailoverTracker），每场景一个
    pub(crate) failover: Mutex<crate::failover::FailoverState>,
    /// 场景候选/自动选点/热备/"n 个可用"视为新鲜的测速年龄（毫秒），跟随用户设置 latencyTtlHours（§15.e）
    pub(crate) latency_ttl_ms: std::sync::atomic::AtomicI64,
    /// 解锁检测结果缓存（§24），首次访问时从磁盘读
    #[cfg(feature = "unlock")]
    pub(crate) unlock: Mutex<Option<crate::unlock::UnlockCache>>,
}

impl MobileCore {
    /// 给定指纹集合 → 行号（当前库）。未命中的批量扫描一次补齐；库换代后整表作废。
    pub(crate) fn positions(&self, store: &NodeStore, ids: &[u64]) -> FxHashMap<u64, u32> {
        let gen = *self.generation.lock();
        let mut g = self.fp_pos.lock();
        if g.0 != gen {
            *g = (gen, FxHashMap::default());
        }
        let missing: rustc_hash::FxHashSet<u64> = ids.iter().copied().filter(|id| !g.1.contains_key(id)).collect();
        if !missing.is_empty() {
            for (fp, pos) in store.scan_fingerprints(&missing) {
                g.1.insert(fp, pos);
            }
            // 扫过仍未找到的记为不存在，避免反复全表扫
            for id in missing {
                g.1.entry(id).or_insert(u32::MAX);
            }
            save_positions(&self.dir, gen, &g.1);
        }
        ids.iter().filter_map(|id| g.1.get(id).filter(|&&p| p != u32::MAX).map(|&p| (*id, p))).collect()
    }

    pub(crate) fn store(&self) -> Result<Arc<NodeStore>, MobileError> {
        self.store.read().clone().ok_or_else(|| MobileError::NotFound("节点库未建立".into()))
    }
    fn swap_store(&self, builder: NodeStoreBuilder, skipped: u64, t0: std::time::Instant) -> Result<BuildReport, MobileError> {
        self.swap_store_p(builder, skipped, t0, &|_, _, _| true)
    }
    fn swap_store_p(
        &self,
        builder: NodeStoreBuilder,
        skipped: u64,
        t0: std::time::Instant,
        progress: &dyn Fn(BuildPhase, u64, u64) -> bool,
    ) -> Result<BuildReport, MobileError> {
        let gen = {
            let mut g = self.generation.lock();
            *g += 1;
            *g
        };
        let path = self.dir.join(format!("nodes.{gen}.zn"));
        if let Err(e) = builder.write_with_progress(&path, progress) {
            let _ = std::fs::remove_file(&path);
            return Err(e);
        }
        let new = Arc::new(NodeStore::open(&path)?);
        let old = self.store.read().clone();
        let diff = match &old {
            Some(o) => diff_sorted(&o.fingerprints_sorted(), &new.fingerprints_sorted()),
            None => NodeDiff { added: new.total(), removed: 0, kept: 0 },
        };
        *self.store.write() = Some(new.clone());
        self.queries.lock().clear();
        // 旧文件：Arc 释放后删除（mmap 在 unix 上删除后仍有效）
        for e in std::fs::read_dir(&self.dir)?.flatten() {
            let n = e.file_name().to_string_lossy().to_string();
            if n.starts_with("nodes.") && n.ends_with(".zn") && n != format!("nodes.{gen}.zn") {
                let _ = std::fs::remove_file(e.path());
            }
        }
        let _ = std::fs::write(self.dir.join("nodes.current"), gen.to_string());
        // 预热：测过速/场景引用的节点在建库阶段就算好行号并落盘，首页冷开不再全表扫描（1310 万行约 2 s）
        let mut warm: Vec<u64> = self.latency.lock().map.keys().copied().collect();
        warm.extend(self.scenes.lock().referenced_nodes());
        if !warm.is_empty() {
            self.positions(&new, &warm);
        }
        Ok(BuildReport { total: new.total(), skipped, diff, took_millis: t0.elapsed().as_millis() as u64 })
    }
}

const POS_MAGIC: &[u8; 8] = b"ZPOS\0\0\0\x01";

/// 指纹→行号缓存落盘：[magic][gen u64][(fp u64, pos u32)…]
fn save_positions(dir: &std::path::Path, gen: u64, m: &FxHashMap<u64, u32>) {
    let mut b = Vec::with_capacity(16 + m.len() * 12);
    b.extend_from_slice(POS_MAGIC);
    b.extend_from_slice(&gen.to_le_bytes());
    for (fp, p) in m {
        b.extend_from_slice(&fp.to_le_bytes());
        b.extend_from_slice(&p.to_le_bytes());
    }
    let tmp = dir.join("positions.tmp");
    if std::fs::write(&tmp, b).is_ok() {
        let _ = std::fs::rename(tmp, dir.join("positions.bin"));
    }
}

fn load_positions(dir: &std::path::Path, gen: u64) -> (u64, FxHashMap<u64, u32>) {
    let Ok(b) = std::fs::read(dir.join("positions.bin")) else { return (0, FxHashMap::default()) };
    if b.len() < 16 || &b[..8] != POS_MAGIC || u64::from_le_bytes(b[8..16].try_into().unwrap()) != gen || gen == 0 {
        return (0, FxHashMap::default());
    }
    let m =
        b[16..].as_chunks::<12>().0.iter().map(|c| (u64::from_le_bytes(c[..8].try_into().unwrap()), u32::from_le_bytes(c[8..].try_into().unwrap()))).collect();
    (gen, m)
}

/// 订阅 rules 里最后一条 MATCH 的去向；没有则 DIRECT（规则页最终策略）。
fn match_target(lines: &[&str]) -> String {
    lines
        .iter()
        .rev()
        .find_map(|l| {
            let mut it = l.split(',').map(str::trim);
            (it.next()? == "MATCH").then(|| it.next().map(String::from)).flatten()
        })
        .unwrap_or_else(|| "DIRECT".into())
}

impl MobileCore {
    /// 构造时调用：把 rules/ 下已编译的层按文件名序载入，最终策略按生效订阅的 MATCH 算（与 sync_subscription_rules 一致）。
    /// 没有层文件时什么都不做；单个层打不开就跳过。
    fn restore_rules(&self) {
        let Ok(rd) = std::fs::read_dir(self.dir.join("rules")) else { return };
        let mut files: Vec<PathBuf> = rd.flatten().map(|e| e.path()).filter(|p| p.extension().is_some_and(|e| e == "zr")).collect();
        if files.is_empty() {
            return;
        }
        files.sort();
        let layers: Vec<Layer> = files.iter().filter_map(|f| Layer::open(f).ok()).collect();
        let fin = match self.active_subscription_body() {
            Some(body) => {
                let v: serde_yaml::Value = serde_yaml::from_str(&body).unwrap_or(serde_yaml::Value::Null);
                let lines: Vec<&str> = v.get("rules").and_then(|r| r.as_sequence()).map(|s| s.iter().filter_map(|x| x.as_str()).collect()).unwrap_or_default();
                match_target(&lines)
            }
            None => "DIRECT".into(),
        };
        *self.rules.write() = Arc::new(RuleSet { layers, final_policy: fin });
    }
}

/// 建库进度回调（平台实现）。返回 false = 取消。会在后台线程调用。
#[cfg_attr(feature = "uniffi", uniffi::export(callback_interface))]
pub trait BuildProgress: Send + Sync {
    fn on_progress(&self, phase: BuildPhase, done: u64, total: u64) -> bool;
}

#[cfg_attr(feature = "uniffi", uniffi::export)]
impl MobileCore {
    /// data_dir：App Group 容器下的目录（iOS 扩展与 App 共享）/ Android filesDir。
    #[cfg_attr(feature = "uniffi", uniffi::constructor)]
    pub fn new(data_dir: String) -> Result<Arc<Self>, MobileError> {
        let dir = PathBuf::from(data_dir);
        std::fs::create_dir_all(dir.join("rules"))?;
        let dir_for_subs = dir.clone();
        let gen: u64 = std::fs::read_to_string(dir.join("nodes.current")).ok().and_then(|s| s.trim().parse().ok()).unwrap_or(0);
        let store = if gen > 0 { NodeStore::open(&dir.join(format!("nodes.{gen}.zn"))).ok().map(Arc::new) } else { None };
        let core = Arc::new(Self {
            dir,
            store: RwLock::new(store),
            rules: RwLock::new(Arc::new(RuleSet { layers: vec![], final_policy: "other".into() })),
            queries: Mutex::new(VecDeque::new()),
            next_token: Mutex::new(1),
            generation: Mutex::new(gen),
            subs: Mutex::new(SubStore::open(&dir_for_subs)?),
            latency: Mutex::new(LatencyCache::open(&dir_for_subs)),
            fp_pos: Mutex::new(load_positions(&dir_for_subs, gen)),
            scenes: Mutex::new(crate::scenes::SceneStore::open(&dir_for_subs)?),
            failover: Mutex::new(crate::failover::FailoverState::open(&dir_for_subs)),
            latency_ttl_ms: std::sync::atomic::AtomicI64::new(crate::scene_api::DEFAULT_LATENCY_TTL_MS),
            #[cfg(feature = "unlock")]
            unlock: Mutex::new(None),
        });
        // 进程重启（App 冷启动、VPN 进程被拉起）后从磁盘恢复已编译的规则层，否则 ruleStats / testRule 一直是空的，
        // 直到下一次导入/更新订阅。层文件坏了跳过那一层，不让构造失败。
        core.restore_rules();
        Ok(core)
    }

    /// 由全部订阅重建节点库，返回与旧库的差异（"+1,204 节点 −318 节点"）。
    pub fn rebuild_nodes(&self, sources: Vec<SubscriptionSource>) -> Result<BuildReport, MobileError> {
        let t0 = std::time::Instant::now();
        let mut b = NodeStoreBuilder::new();
        let mut skipped = 0;
        for s in sources {
            let (nodes, sk) = crate::subscription::parse_proxies_yaml(&s.yaml, s.id)?;
            skipped += sk;
            for n in nodes {
                b.push(n);
            }
        }
        self.swap_store(b, skipped, t0)
    }

    /// 开发/演示：用原型生成器建库。scale=1.0 即 13,109,802 个节点。
    pub fn rebuild_mock_nodes(&self, scale: f64) -> Result<BuildReport, MobileError> {
        let t0 = std::time::Instant::now();
        let scale = scale.clamp(0.000_01, 1.0);
        let mut b = NodeStoreBuilder::with_capacity((crate::mock::total() as f64 * scale) as usize);
        for n in crate::mock::nodes(scale) {
            b.push(n);
        }
        self.swap_store(b, 0, t0)
    }

    /// 同 rebuild_nodes，带进度与取消（UI 显示"正在建立索引 62%"；回调返回 false 取消，旧库保持不变）。
    pub fn rebuild_nodes_with_progress(&self, sources: Vec<SubscriptionSource>, progress: Box<dyn BuildProgress>) -> Result<BuildReport, MobileError> {
        let t0 = std::time::Instant::now();
        let mut b = NodeStoreBuilder::new();
        let mut skipped = 0;
        let n = sources.len() as u64;
        for (k, s) in sources.into_iter().enumerate() {
            if !progress.on_progress(BuildPhase::Parse, k as u64, n) {
                return Err(MobileError::Cancelled);
            }
            let (nodes, sk) = crate::subscription::parse_proxies_yaml(&s.yaml, s.id)?;
            skipped += sk;
            for x in nodes {
                b.push(x);
            }
        }
        self.swap_store_p(b, skipped, t0, &|ph, d, t| progress.on_progress(ph, d, t))
    }

    pub fn rebuild_mock_nodes_with_progress(&self, scale: f64, progress: Box<dyn BuildProgress>) -> Result<BuildReport, MobileError> {
        let t0 = std::time::Instant::now();
        let scale = scale.clamp(0.000_01, 1.0);
        let total = (crate::mock::total() as f64 * scale) as u64;
        let mut b = NodeStoreBuilder::with_capacity(total as usize);
        for (k, x) in crate::mock::nodes(scale).enumerate() {
            if k & 0xFFFF == 0 && !progress.on_progress(BuildPhase::Parse, k as u64, total) {
                return Err(MobileError::Cancelled);
            }
            b.push(x);
        }
        self.swap_store_p(b, 0, t0, &|ph, d, t| progress.on_progress(ph, d, t))
    }

    // ---------- 延迟缓存（contract §5 latencyUpdates 的落地值） ----------

    /// 平台/mihomo 测速结果写入（UI 同时直接推送，不必等这里）。
    /// 在后台线程调用：新出现的节点会在这里一次性补齐行号（1310 万行全表扫描约 2 s），
    /// 这样随后的 fastestNodes / scenes 在主线程上始终是毫秒级。
    pub fn record_latencies(&self, samples: Vec<LatencySample>) -> Result<(), MobileError> {
        {
            let mut c = self.latency.lock();
            c.record(&samples);
            c.flush()?;
        }
        if let Ok(st) = self.store() {
            let ids: Vec<u64> = samples.iter().map(|s| s.id).collect();
            self.positions(&st, &ids);
        }
        Ok(())
    }

    /// 按 id 取缓存延迟：None = 未测或超过 max_age_millis（<=0 不过期）；-1 = 超时。顺序与 ids 一致。
    pub fn cached_latencies(&self, ids: Vec<u64>, now_millis: i64, max_age_millis: i64) -> Vec<Option<i32>> {
        let c = self.latency.lock();
        ids.iter().map(|&id| c.get(id, now_millis, max_age_millis).map(|x| x.0)).collect()
    }

    /// 查询结果里已测速节点，用桌面端 smart_selector 打分排序后取前 limit 个（未测/过期不出现）。
    /// 先按最近延迟预筛 256 个再打分，千万级库里也只对少量节点计算。
    /// 场景候选：query = 地区代码（"JP"）；命令"最快节点"：query = 用户输入。
    pub fn fastest_nodes(&self, query: String, limit: u32, now_millis: i64, max_age_millis: i64) -> Result<Vec<RankedNode>, MobileError> {
        self.fastest_nodes_in(&query, false, limit, now_millis, max_age_millis)
    }
}

impl MobileCore {
    /// fastest_nodes，uhd_only 时结果集再与 4K 位图取交集（§15.h）。
    pub(crate) fn fastest_nodes_in(
        &self,
        query: &str,
        uhd_only: bool,
        limit: u32,
        now_millis: i64,
        max_age_millis: i64,
    ) -> Result<Vec<RankedNode>, MobileError> {
        const PREFILTER: usize = 256;
        const TIMEOUT_AS_MS: f64 = 5000.0;
        let s = self.store()?;
        let (mut bm, _) = s.timed_query(query);
        if uhd_only {
            bm &= s.uhd_bitmap();
        }
        let cand: Vec<(u64, Vec<(i32, i64)>)> = {
            let c = self.latency.lock();
            c.map
                .iter()
                .filter(|(_, v)| v.last().is_some_and(|&(_, at)| max_age_millis <= 0 || now_millis - at <= max_age_millis))
                .map(|(&id, v)| (id, v.clone()))
                .collect()
        };
        let ids: Vec<u64> = cand.iter().map(|x| x.0).collect();
        let pos = self.positions(&s, &ids);
        let mut hits: Vec<(i64, u32, Vec<(i32, i64)>)> = cand
            .into_iter()
            .filter_map(|(id, v)| pos.get(&id).filter(|&&p| bm.contains(p)).map(|&p| (LatencyCache::rank_key(v.last().unwrap().0), p, v)))
            .collect();
        hits.sort_unstable_by_key(|h| (h.0, h.1));
        hits.truncate(PREFILTER);
        let names: Vec<String> = hits.iter().map(|h| h.1.to_string()).collect();
        let lat: Vec<Vec<f64>> = hits.iter().map(|h| h.2.iter().map(|&(ms, _)| if ms < 0 { TIMEOUT_AS_MS } else { ms as f64 }).collect()).collect();
        let ok: Vec<Vec<bool>> = hits.iter().map(|h| h.2.iter().map(|&(ms, _)| ms >= 0).collect()).collect();
        let ranked = zephyr_core::smart_selector::compute_smart_rank(Default::default(), Default::default(), names, lat, ok);
        let by_pos: FxHashMap<u32, &(i64, u32, Vec<(i32, i64)>)> = hits.iter().map(|h| (h.1, h)).collect();
        Ok(ranked
            .into_iter()
            .take(limit.min(500) as usize)
            .filter_map(|r| {
                let p: u32 = r.name.parse().ok()?;
                let h = by_pos.get(&p)?;
                let &(ms, at) = h.2.last()?;
                Some(RankedNode { row: s.row(p), latency_ms: ms, tested_at: at, score: r.score })
            })
            .collect())
    }
}

#[cfg_attr(feature = "uniffi", uniffi::export)]
impl MobileCore {
    // ---------- 订阅（contract §7）：平台拉取正文，核心存储/差异/重建 ----------

    pub fn subscriptions(&self) -> Vec<Subscription> {
        self.subs.lock().list()
    }

    pub fn subscriptions_summary(&self) -> SubscriptionsSummary {
        self.subs.lock().summary()
    }

    /// 平台拉取用的完整 URL（不出现在 Subscription.url 里）。
    pub fn subscription_fetch_url(&self, id: String) -> Result<Option<String>, MobileError> {
        self.subs.lock().full_url(&id)
    }

    /// 到了自动更新时间的订阅 id（后台任务：逐个拉取后 update_subscription）。
    pub fn due_subscriptions(&self, now_millis: i64) -> Vec<String> {
        self.subs.lock().due(now_millis)
    }

    /// 改订阅的自动更新间隔（小时，0 = 手动，0–720，越界 Invalid）。设置页"自动更新"改动时，
    /// 平台对每个间隔 > 0 的订阅调用（契约 §16.c / §16.g）。返回更新后的订阅。
    pub fn set_subscription_auto_update(&self, id: String, hours: i32) -> Result<Subscription, MobileError> {
        self.subs.lock().set_auto_update(&id, hours)
    }

    /// 导入并重建节点库。url 可空（剪贴板/文件导入）。
    pub fn import_subscription(
        &self,
        name: String,
        url: Option<String>,
        fetched: FetchedSubscription,
        auto_update_hours: i32,
        progress: Option<Box<dyn BuildProgress>>,
    ) -> Result<Subscription, MobileError> {
        let sub = self.subs.lock().import(name, url, &fetched, auto_update_hours)?;
        if let Err(e) = self.rebuild_from_subscriptions(progress) {
            let _ = self.subs.lock().delete(&sub.id);
            return Err(e);
        }
        self.sync_subscription_rules()?;
        Ok(sub)
    }

    /// "更新前显示更改"：不落盘。
    pub fn preview_subscription_update(&self, id: String, fetched: FetchedSubscription) -> Result<SubscriptionDiff, MobileError> {
        self.subs.lock().preview(&id, &fetched)
    }

    pub fn update_subscription(
        &self,
        id: String,
        fetched: FetchedSubscription,
        progress: Option<Box<dyn BuildProgress>>,
    ) -> Result<SubscriptionDiff, MobileError> {
        let d = self.subs.lock().update(&id, &fetched)?;
        self.rebuild_from_subscriptions(progress)?;
        self.sync_subscription_rules()?;
        Ok(d)
    }

    /// 嵌入式 mihomo 的运行时配置（zm_start / zm_reload 的输入）：该订阅正文 + Zephyr 设置。
    /// 只产出 mihomo YAML（§27.e）：`options.kernel = singbox` 时返回 kernel_unsupported，改调 `runtime_config_for`。
    pub fn runtime_config(&self, subscription_id: String, options: crate::runtime_config::RuntimeOptions) -> Result<String, MobileError> {
        if options.kernel == Some(crate::kernel::KernelKind::Singbox) {
            return Err(crate::kernel::kernel_unsupported("runtimeConfig 只产出 mihomo YAML；sing-box 请改调 runtimeConfigFor"));
        }
        self.mihomo_yaml(&subscription_id, &options)
    }

    /// 按 `options.kernel` 产出运行配置（契约 §27.e / §27.i）：mihomo → YAML + unix socket 控制面；
    /// sing-box → 桌面 zephyr-kernel 渲染的 JSON + `127.0.0.1:<controllerPort>` 与本次随机 secret。平台按 `kernel` 调 zm_* 或 zs_*。
    /// sing-box 需要外部正文（§27.j：proxy-providers / 规则集）时请改用 `runtimeConfigForWith`；这里等于不带正文调用它。
    pub fn runtime_config_for(
        &self,
        subscription_id: String,
        options: crate::runtime_config::RuntimeOptions,
    ) -> Result<crate::kernel::RuntimeConfig, MobileError> {
        self.runtime_config_for_with(subscription_id, options, vec![])
    }

    /// 契约 §27.j：`runtimeConfigFor` + 平台按 `singboxResources` 拉到的正文。sing-box 缺任何一项 → kernel_unsupported，
    /// message 列出缺的 key（不含地址）；渲染结果的 `files` 由平台在 `zs_start` 前写进内核目录。mihomo 忽略 `resources`。
    pub fn runtime_config_for_with(
        &self,
        subscription_id: String,
        options: crate::runtime_config::RuntimeOptions,
        resources: Vec<crate::kernel::KernelResourceBody>,
    ) -> Result<crate::kernel::RuntimeConfig, MobileError> {
        use crate::kernel::{ConfigFormat, ControllerEndpoint, KernelKind, RuntimeConfig};
        match options.kernel.unwrap_or_default() {
            KernelKind::Mihomo => Ok(RuntimeConfig {
                kernel: KernelKind::Mihomo,
                format: ConfigFormat::Yaml,
                text: self.mihomo_yaml(&subscription_id, &options)?,
                controller: ControllerEndpoint { unix_path: Some(options.controller_socket.clone()), tcp: None, secret: None },
                dropped: vec![],
                notes: self.runtime_config_notes(subscription_id)?,
                files: vec![],
            }),
            KernelKind::Singbox => self.singbox_runtime_config(subscription_id, options, resources),
        }
    }

    /// 契约 §27.j：sing-box 渲染这份订阅需要、由平台在本机拉取的外部正文（proxy-providers、RULE-SET 规则集、
    /// GEOIP / GEOSITE 规则对应的 `.srs`）。`options` 与随后的 `runtimeConfigForWith` 相同；`options.kernel` 不是 sing-box → 空表。
    /// core 不联网；本构建没有 sing-box 渲染器 → kernel_unavailable。
    pub fn singbox_resources(
        &self,
        subscription_id: String,
        options: crate::runtime_config::RuntimeOptions,
    ) -> Result<Vec<crate::kernel::KernelResource>, MobileError> {
        if options.kernel != Some(crate::kernel::KernelKind::Singbox) {
            return Ok(vec![]);
        }
        self.singbox_resources_inner(subscription_id, options)
    }

    /// 该订阅里被运行配置原样保留的解析 / 嗅探相关键（契约 §23.c），只有键名。平台在 start / reload 时打一行 info 日志。
    pub fn runtime_config_notes(&self, subscription_id: String) -> Result<Vec<String>, MobileError> {
        let s = self.subs.lock();
        let e = &s.entries[s.find(&subscription_id)?];
        let body = s.body(e.slot).ok_or_else(|| MobileError::SubscriptionNotFound(subscription_id.clone()))?;
        Ok(crate::runtime_config::retained_subscription_keys(&body))
    }

    pub fn delete_subscription(&self, id: String) -> Result<(), MobileError> {
        self.subs.lock().delete(&id)?;
        self.rebuild_from_subscriptions(None)?;
        self.sync_subscription_rules()
    }

    /// 设为生效订阅（契约 §22.a）：移到订阅列表第一位，随后同步第 2 层订阅规则并热加载。
    /// 节点库不重建（各订阅的节点都在库里，顺序不影响查询）。隧道运行中平台随后重写配置并 reloadConfig。
    pub fn set_active_subscription(&self, id: String) -> Result<Vec<Subscription>, MobileError> {
        let list = self.subs.lock().set_active(&id)?;
        self.sync_subscription_rules()?;
        Ok(list)
    }

    /// 规则页第 2 层"订阅规则"：生效订阅（列表第一个，与运行配置一致）的 rules 编译进 rules/001.zr，
    /// MATCH 的去向作为最终策略；没有订阅时删除该层、最终策略回到 DIRECT。随后热加载全部层。
    pub fn sync_subscription_rules(&self) -> Result<(), MobileError> {
        let active = {
            let s = self.subs.lock();
            s.entries.first().and_then(|e| s.body(e.slot).map(|b| (e.meta.name.clone(), b)))
        };
        // 第 1 层"Zephyr 覆写"恒在（可为空），层序号才稳定（UI "第 N 层"）
        if !self.dir.join("rules").join("000.zr").exists() {
            self.compile_rule_layer(0, "Zephyr 覆写".into(), LayerKind::Override, "在订阅之上".into(), "DIRECT".into(), String::new())?;
        } else {
            // 已存在时按场景与覆写重新生成（内容不变；层很小，开销可忽略）。
            // 旧安装的说明文案随之更新，且不依赖内存里是否已加载过规则层。
            self.sync_override_layer()?;
        }
        let path = self.dir.join("rules").join("001.zr");
        let fin = match active {
            Some((name, body)) => {
                let v: serde_yaml::Value = serde_yaml::from_str(&body).unwrap_or(serde_yaml::Value::Null);
                let lines: Vec<&str> = v.get("rules").and_then(|r| r.as_sequence()).map(|s| s.iter().filter_map(|x| x.as_str()).collect()).unwrap_or_default();
                let fin = match_target(&lines);
                let text: String = lines.iter().filter(|l| !l.trim_start().starts_with("MATCH")).fold(String::new(), |mut acc, l| {
                    acc.push_str(l);
                    acc.push('\n');
                    acc
                });
                // 与原型一致：层名为订阅名，说明为"订阅规则"
                let title = if name.trim().is_empty() { "订阅规则".to_string() } else { name };
                self.compile_rule_layer(1, title, LayerKind::Subscription, "订阅规则".into(), fin.clone(), text)?;
                fin
            }
            None => {
                let _ = std::fs::remove_file(&path);
                "DIRECT".into()
            }
        };
        self.prune_provider_layers()?;
        self.load_rules(fin)?;
        Ok(())
    }

    /// 由已保存的全部订阅正文重建节点库（启动修复、批量更新后调用一次即可）。
    pub fn rebuild_from_subscriptions(&self, progress: Option<Box<dyn BuildProgress>>) -> Result<BuildReport, MobileError> {
        let sources: Vec<SubscriptionSource> = {
            let s = self.subs.lock();
            s.entries.iter().filter_map(|e| s.body(e.slot).map(|yaml| SubscriptionSource { id: e.slot, yaml })).collect()
        };
        match progress {
            Some(p) => self.rebuild_nodes_with_progress(sources, p),
            None => self.rebuild_nodes(sources),
        }
    }

    pub fn node_index(&self) -> Result<NodeIndex, MobileError> {
        let s = self.store()?;
        let mut row = 0;
        let sections = s
            .region_codes()
            .into_iter()
            .map(|(region, count)| {
                let sec = RegionSection { region, count, row_offset: row };
                row += 1 + count;
                sec
            })
            .collect();
        Ok(NodeIndex { total: s.total(), sections })
    }

    pub fn query_nodes(&self, query: String) -> Result<NodeQueryResult, MobileError> {
        let s = self.store()?;
        let (bm, mut res) = s.timed_query(&query);
        let token = {
            let mut t = self.next_token.lock();
            *t += 1;
            *t
        };
        res.token = token;
        let mut q = self.queries.lock();
        q.push_back((token, Arc::new(bm)));
        while q.len() > QUERY_CACHE {
            q.pop_front();
        }
        Ok(res)
    }

    /// offset：结果集内节点序号（不含分区头行）。
    pub fn node_rows(&self, token: u64, offset: u64, limit: u32) -> Result<NodePage, MobileError> {
        let s = self.store()?;
        let bm = self.queries.lock().iter().find(|(t, _)| *t == token).map(|(_, b)| b.clone());
        let bm = bm.ok_or_else(|| MobileError::StaleToken(format!("查询句柄 {token} 已过期")))?;
        Ok(NodePage { rows: s.page(&bm, offset, limit), offset, total: bm.len() })
    }

    /// 编译一层规则（文本为 Clash 规则行或规则集 payload）。index 决定匹配顺序。
    pub fn compile_rule_layer(
        &self,
        index: u32,
        name: String,
        kind: LayerKind,
        note: String,
        default_policy: String,
        text: String,
    ) -> Result<RuleLayerInfo, MobileError> {
        let mut b = LayerBuilder::new(&name, kind, &note, &default_policy);
        b.add_text(&text);
        let path = self.dir.join("rules").join(format!("{index:03}.zr"));
        static SEQ: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);
        let tmp = path.with_extension(format!("tmp{}", SEQ.fetch_add(1, std::sync::atomic::Ordering::Relaxed)));
        b.write(&tmp)?;
        std::fs::rename(&tmp, &path)?;
        Ok(Layer::open(&path)?.info(index))
    }

    /// 重新加载 rules/ 下全部层（按文件名序），final_policy 为 MATCH 的去向（通常是场景 "other"）。
    pub fn load_rules(&self, final_policy: String) -> Result<RuleStats, MobileError> {
        let mut files: Vec<PathBuf> =
            std::fs::read_dir(self.dir.join("rules"))?.flatten().map(|e| e.path()).filter(|p| p.extension().map(|e| e == "zr").unwrap_or(false)).collect();
        files.sort();
        let mut layers = Vec::with_capacity(files.len());
        for f in files {
            layers.push(Layer::open(&f)?);
        }
        *self.rules.write() = Arc::new(RuleSet { layers, final_policy });
        Ok(self.rule_stats())
    }

    pub fn rule_stats(&self) -> RuleStats {
        let r = self.rules.read().clone();
        RuleStats { total: r.total(), layers: r.layers.iter().enumerate().map(|(i, l)| l.info(i as u32)).collect(), disk_bytes: r.disk_bytes() }
    }

    pub fn test_rule(&self, input: String) -> Result<RuleTrace, MobileError> {
        let r = self.rules.read().clone();
        r.test(&input)
    }
}

/// zephyr-core（桌面共用核心）版本探针，确认链接正常。
impl MobileCore {
    fn mihomo_yaml(&self, subscription_id: &str, options: &crate::runtime_config::RuntimeOptions) -> Result<String, MobileError> {
        let body = {
            let s = self.subs.lock();
            let e = &s.entries[s.find(subscription_id)?];
            s.body(e.slot).ok_or_else(|| MobileError::SubscriptionNotFound(subscription_id.to_string()))?
        };
        let plan = self.scene_plan()?;
        crate::runtime_config::build_runtime_config_with(&body, options, &plan)
    }

    /// sing-box 的 mihomo 源 YAML（§27.j ①）：生效 DNS 上游只留第一个（sing-box 不能像 mihomo 那样并发查询多个上游，
    /// 桌面渲染器因此拒绝多上游；这是移动端显式改写，写进 notes）；fake-ip 改为 real-ip（§27.k，同样写进 notes）。`clear_fallback`：连 fallback 也去掉。
    #[cfg(feature = "singbox")]
    fn singbox_source(
        &self,
        subscription_id: &str,
        options: &crate::runtime_config::RuntimeOptions,
        clear_fallback: bool,
    ) -> Result<(String, Vec<String>), MobileError> {
        let mut o = options.clone();
        // sing-box 不读 GeoSite.dat（§27.b geodata = rule_set_srs）：§25 DNS 分流按没有 GeoSite.dat 生成（后缀策略），不引出 geosite 规则集
        o.kernel_home = None;
        let mut notes = vec![];
        // §27.k：sing-box 不用 fake-ip。fake-ip 下没写 no-resolve 的 IP 规则（订阅常见的 `GEOIP,CN,DIRECT`）桌面审计拒绝
        // （ProtectionLost）；real-ip 下可以保真。覆盖层的 `enhanced-mode` 总是盖住订阅自己的值，所以订阅里的 fake-ip 也随之改掉。
        if o.dns.fake_ip {
            o.dns.fake_ip = false;
            notes.push("dns: singbox uses real-ip (fake-ip off)".to_string());
        }
        if o.dns.nameservers.len() > 1 {
            o.dns.nameservers.truncate(1);
            notes.push("dns: singbox uses first nameserver only".to_string());
        }
        let fallback = crate::runtime_config::effective_fallback(&o.dns.fallback).to_vec();
        o.dns.fallback = fallback;
        if clear_fallback {
            o.dns.fallback.clear();
            notes.push("dns: singbox ignores fallback".to_string());
        } else if o.dns.fallback.len() > 1 {
            o.dns.fallback.truncate(1);
            notes.push("dns: singbox uses first fallback only".to_string());
        }
        Ok((self.mihomo_yaml(subscription_id, &o)?, notes))
    }

    /// 先按"各只留第一个"渲染；有 fallback 且被拒时去掉 fallback 再试一次（§27.j ①）。
    #[cfg(feature = "singbox")]
    fn with_singbox_source<T>(
        &self,
        subscription_id: &str,
        options: &crate::runtime_config::RuntimeOptions,
        f: impl Fn(&str) -> Result<T, MobileError>,
    ) -> Result<(T, Vec<String>), MobileError> {
        let (yaml, notes) = self.singbox_source(subscription_id, options, false)?;
        match f(&yaml) {
            Ok(v) => Ok((v, notes)),
            Err(first) => {
                if crate::runtime_config::effective_fallback(&options.dns.fallback).is_empty() {
                    return Err(first);
                }
                let (yaml, notes) = self.singbox_source(subscription_id, options, true)?;
                Ok((f(&yaml)?, notes))
            }
        }
    }

    #[cfg(feature = "singbox")]
    fn singbox_runtime_config(
        &self,
        subscription_id: String,
        options: crate::runtime_config::RuntimeOptions,
        resources: Vec<crate::kernel::KernelResourceBody>,
    ) -> Result<crate::kernel::RuntimeConfig, MobileError> {
        let protected = self.selected_members();
        let bodies = crate::kernel::singbox::bodies(resources);
        let (mut r, mut dns_notes) =
            self.with_singbox_source(&subscription_id, &options, |yaml| crate::kernel::singbox::render(yaml, &subscription_id, &options, &protected, &bodies))?;
        let mut notes = self.runtime_config_notes(subscription_id)?;
        notes.append(&mut dns_notes);
        notes.append(&mut r.notes);
        r.notes = notes;
        Ok(r)
    }

    #[cfg(feature = "singbox")]
    fn singbox_resources_inner(
        &self,
        subscription_id: String,
        options: crate::runtime_config::RuntimeOptions,
    ) -> Result<Vec<crate::kernel::KernelResource>, MobileError> {
        Ok(self.with_singbox_source(&subscription_id, &options, |yaml| crate::kernel::singbox::resources(yaml, &subscription_id, &options))?.0)
    }

    #[cfg(not(feature = "singbox"))]
    fn singbox_runtime_config(
        &self,
        _subscription_id: String,
        _options: crate::runtime_config::RuntimeOptions,
        _resources: Vec<crate::kernel::KernelResourceBody>,
    ) -> Result<crate::kernel::RuntimeConfig, MobileError> {
        Err(crate::kernel::kernel_unavailable("renderer not in this build (core-mobile 未开 feature singbox)"))
    }

    #[cfg(not(feature = "singbox"))]
    fn singbox_resources_inner(
        &self,
        _subscription_id: String,
        _options: crate::runtime_config::RuntimeOptions,
    ) -> Result<Vec<crate::kernel::KernelResource>, MobileError> {
        Err(crate::kernel::kernel_unavailable("renderer not in this build (core-mobile 未开 feature singbox)"))
    }
}

#[cfg_attr(feature = "uniffi", uniffi::export)]
pub fn core_greeting() -> String {
    zephyr_core::greet("mobile".into())
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::atomic::{AtomicU64, Ordering};

    struct P {
        calls: Arc<AtomicU64>,
        cancel_at_index: bool,
    }
    impl BuildProgress for P {
        fn on_progress(&self, phase: BuildPhase, done: u64, total: u64) -> bool {
            self.calls.fetch_add(1, Ordering::Relaxed);
            assert!(total == 0 || done <= total);
            !(self.cancel_at_index && phase == BuildPhase::Index)
        }
    }

    #[test]
    fn fastest_nodes_rank_by_cached_latency() {
        let d = tempfile::tempdir().unwrap();
        let core = MobileCore::new(d.path().to_string_lossy().into()).unwrap();
        core.rebuild_mock_nodes(0.001).unwrap();
        let q = core.query_nodes("JP".into()).unwrap();
        let rows = core.node_rows(q.token, 0, 5).unwrap().rows;
        let other = core.node_rows(core.query_nodes("US".into()).unwrap().token, 0, 1).unwrap().rows;
        let mut samples: Vec<LatencySample> =
            rows.iter().enumerate().map(|(k, r)| LatencySample { id: r.id, ms: [300, 40, -1, 120, 80][k], at: 1000 }).collect();
        samples.push(LatencySample { id: other[0].id, ms: 1, at: 1000 });
        core.record_latencies(samples).unwrap();
        let best = core.fastest_nodes("JP".into(), 3, 1000, 0).unwrap();
        assert_eq!(best.iter().map(|b| b.latency_ms).collect::<Vec<_>>(), vec![40, 80, 120], "只在查询内、按分数");
        assert!(best[0].score >= best[1].score && best[1].score >= best[2].score);
        // 稳定性：一直 60 ms 的节点应胜过偶尔 30 ms、经常超时的节点
        let (a, b) = (rows[3].id, rows[4].id);
        let mut more = vec![];
        for k in 0..6 {
            more.push(LatencySample { id: a, ms: 60, at: 2000 + k });
            more.push(LatencySample { id: b, ms: if k % 2 == 0 { 30 } else { -1 }, at: 2000 + k });
        }
        more.push(LatencySample { id: b, ms: 30, at: 2010 });
        core.record_latencies(more).unwrap();
        let r = core.fastest_nodes("JP".into(), 5, 2010, 0).unwrap();
        let ia = r.iter().position(|x| x.row.id == a).unwrap();
        let ib = r.iter().position(|x| x.row.id == b).unwrap();
        assert!(ia < ib, "smart 打分惩罚不稳定：{r:?}");
        let all = core.fastest_nodes("JP".into(), 10, 1000, 0).unwrap();
        assert_eq!(all.last().unwrap().latency_ms, -1, "超时排最后");
        assert!(core.fastest_nodes("JP".into(), 10, 10_000, 100).unwrap().is_empty(), "过期不计");
        assert_eq!(core.cached_latencies(vec![rows[1].id, 42], 1000, 0), vec![Some(40), None]);
        // 重开后缓存仍在
        drop(core);
        let core = MobileCore::new(d.path().to_string_lossy().into()).unwrap();
        assert_eq!(core.fastest_nodes("JP".into(), 1, 1000, 0).unwrap()[0].latency_ms, 40);
    }

    /// 进程重启后：新的 MobileCore 打开同一数据目录，ruleStats 与 testRule 和重启前一致（不必等下次导入/更新订阅）。
    #[test]
    fn rules_survive_restart() {
        let d = tempfile::tempdir().unwrap();
        let dir: String = d.path().to_string_lossy().into();
        let body = "proxies:\n  - {name: a, server: a.example, port: 443, type: trojan, password: p}\nrules:\n  - DOMAIN-SUFFIX,claude.ai,a\n  - DOMAIN,www.qq.com,DIRECT\n  - IP-CIDR,10.0.0.0/8,DIRECT\n  - MATCH,a\n";
        let core = MobileCore::new(dir.clone()).unwrap();
        assert_eq!(core.rule_stats().total, 0);
        core.import_subscription("S".into(), None, FetchedSubscription { body: body.into(), userinfo: None, now_millis: 1 }, 0, None).unwrap();
        let before = core.rule_stats();
        assert!(before.total >= 3, "{before:?}");
        let probes = ["claude.ai", "www.qq.com", "10.1.2.3", "example.org"];
        let traces: Vec<(Option<u32>, String)> = probes.iter().map(|h| core.test_rule((*h).into()).map(|t| (t.layer_index, t.policy)).unwrap()).collect();
        drop(core);

        let core = MobileCore::new(dir.clone()).unwrap();
        let after = core.rule_stats();
        assert_eq!(after.total, before.total);
        assert_eq!(after.layers.iter().map(|l| (&l.name, l.count)).collect::<Vec<_>>(), before.layers.iter().map(|l| (&l.name, l.count)).collect::<Vec<_>>());
        let again: Vec<(Option<u32>, String)> = probes.iter().map(|h| core.test_rule((*h).into()).map(|t| (t.layer_index, t.policy)).unwrap()).collect();
        assert_eq!(again, traces);
        assert_eq!(again[3], (None, "a".to_string()), "最终策略取订阅 MATCH");
        drop(core);

        // 某层文件损坏：跳过那一层，构造照常成功
        std::fs::write(d.path().join("rules").join("001.zr"), b"garbage").unwrap();
        let core = MobileCore::new(dir).unwrap();
        assert!(core.rule_stats().total < before.total);
    }

    #[test]
    fn subscriptions_drive_node_store() {
        let d = tempfile::tempdir().unwrap();
        let core = MobileCore::new(d.path().to_string_lossy().into()).unwrap();
        let body = |n: usize| {
            let mut s = String::from("proxies:\n");
            for i in 0..n {
                s += &format!("  - {{name: \"香港 {i:02}\", server: h{i}.example, port: 443, type: trojan}}\n");
            }
            s
        };
        let f = |b: String| FetchedSubscription { body: b, userinfo: None, now_millis: 1 };
        let a = core.import_subscription("A".into(), None, f(body(30)), 24, None).unwrap();
        assert_eq!(core.node_index().unwrap().total, 30);
        let p = core.preview_subscription_update(a.id.clone(), f(body(40))).unwrap();
        assert_eq!((p.added_nodes, p.removed_nodes), (10, 0));
        core.update_subscription(a.id.clone(), f(body(40)), None).unwrap();
        assert_eq!(core.node_index().unwrap().total, 40);
        assert_eq!(core.query_nodes("香港".into()).unwrap().total, 40);
        // 重开：订阅与节点库都持久
        drop(core);
        let core = MobileCore::new(d.path().to_string_lossy().into()).unwrap();
        assert_eq!(core.subscriptions_summary().total_nodes, 40);
        assert_eq!(core.node_index().unwrap().total, 40);
        core.delete_subscription(a.id).unwrap();
        assert_eq!(core.node_index().unwrap().total, 0);
        assert!(core.import_subscription("bad".into(), None, f("proxies: []".into()), 0, None).is_err());
        assert_eq!(core.subscriptions().len(), 0);
    }

    #[test]
    fn set_active_subscription_switches_rule_layer() {
        let d = tempfile::tempdir().unwrap();
        let core = MobileCore::new(d.path().to_string_lossy().into()).unwrap();
        let body = |h: &str, rule: &str| {
            format!("proxies:\n  - {{name: \"{h}\", server: {h}.example, port: 443, type: trojan}}\nrules:\n  - {rule}\n  - MATCH,DIRECT\n")
        };
        let f = |b: String| FetchedSubscription { body: b, userinfo: None, now_millis: 1 };
        let a = core.import_subscription("Alpha".into(), None, f(body("a", "DOMAIN,a.com,DIRECT")), 0, None).unwrap();
        let b = core.import_subscription("Beta".into(), None, f(body("b", "DOMAIN,b.com,DIRECT")), 0, None).unwrap();
        let layer2 = |c: &MobileCore| c.rule_stats().layers.into_iter().find(|l| l.kind == LayerKind::Subscription).map(|l| l.name);
        assert_eq!(layer2(&core).as_deref(), Some("Alpha"), "生效订阅 = 列表第一个");
        let list = core.set_active_subscription(b.id.clone()).unwrap();
        assert_eq!(list.iter().map(|s| s.id.clone()).collect::<Vec<_>>(), vec![b.id.clone(), a.id.clone()]);
        assert_eq!(layer2(&core).as_deref(), Some("Beta"), "第 2 层跟着切换");
        assert_eq!(core.node_index().unwrap().total, 2, "节点库不变");
        drop(core);
        let core = MobileCore::new(d.path().to_string_lossy().into()).unwrap();
        assert_eq!(core.subscriptions()[0].id, b.id, "重开后仍是 Beta");
        assert!(matches!(core.set_active_subscription("nope".into()), Err(MobileError::SubscriptionNotFound(_))));
    }

    #[test]
    fn progress_and_cancel_keep_old_store() {
        let d = tempfile::tempdir().unwrap();
        let core = MobileCore::new(d.path().to_string_lossy().into()).unwrap();
        let calls = Arc::new(AtomicU64::new(0));
        let r = core.rebuild_mock_nodes_with_progress(0.01, Box::new(P { calls: calls.clone(), cancel_at_index: false })).unwrap();
        assert!(calls.load(Ordering::Relaxed) >= 4);
        let before = core.node_index().unwrap().total;
        assert_eq!(before, r.total);
        let e = core.rebuild_mock_nodes_with_progress(0.02, Box::new(P { calls: calls.clone(), cancel_at_index: true })).unwrap_err();
        assert!(matches!(e, MobileError::Cancelled));
        assert_eq!(core.node_index().unwrap().total, before, "取消后旧库不变");
        let zn = std::fs::read_dir(d.path()).unwrap().flatten().filter(|e| e.file_name().to_string_lossy().ends_with(".zn")).count();
        assert_eq!(zn, 1, "取消不留半成品文件");
        // 句柄过期 → StaleToken
        assert!(matches!(core.node_rows(987654, 0, 10).unwrap_err(), MobileError::StaleToken(_)));
    }

    #[test]
    fn end_to_end_mock_store() {
        let d = tempfile::tempdir().unwrap();
        let core = MobileCore::new(d.path().to_string_lossy().into()).unwrap();
        let rep = core.rebuild_mock_nodes(0.001).unwrap();
        assert!(rep.total > 13_000 && rep.total < 13_200, "{}", rep.total);
        let idx = core.node_index().unwrap();
        assert_eq!(idx.sections[0].region, "US");
        let q = core.query_nodes("东京 iplc".into()).unwrap();
        assert_eq!(q.sections.len(), 1);
        assert_eq!(q.sections[0].region, "JP");
        let page = core.node_rows(q.token, 0, 5).unwrap();
        assert_eq!(page.rows.len(), 5);
        assert!(page.rows.iter().all(|r| r.name.starts_with("东京") && r.tag.as_deref() == Some("IPLC")));
        // 重建：再次建库差异为 0 新增
        let rep2 = core.rebuild_mock_nodes(0.001).unwrap();
        assert_eq!(rep2.diff.added, 0);
        assert_eq!(rep2.diff.removed, 0);
        // 重开（持久化）
        drop(core);
        let core = MobileCore::new(d.path().to_string_lossy().into()).unwrap();
        assert_eq!(core.node_index().unwrap().total, rep.total);
        // 规则
        core.compile_rule_layer(0, "覆写".into(), LayerKind::Override, "在订阅之上".into(), "DIRECT".into(), "DOMAIN-SUFFIX,github.com,DIRECT".into()).unwrap();
        core.compile_rule_layer(1, "OpenAI".into(), LayerKind::Domain, "规则集".into(), "ai".into(), "+.openai.com\n+.chatgpt.com".into()).unwrap();
        let st = core.load_rules("other".into()).unwrap();
        assert_eq!(st.total, 3);
        assert_eq!(core.test_rule("chat.openai.com".into()).unwrap().policy, "ai");
        assert_eq!(core.test_rule("example.org".into()).unwrap().rule, "MATCH");
    }
}
