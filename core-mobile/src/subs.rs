//! 订阅存储（contract §7）：元数据 + 原始 YAML 缓存，更新前差异预览，增删改后重建节点库。
//!
//! 网络拉取由平台层做（URLSession / OkHttp：跟随系统代理/VPN 绕行策略、后台任务、证书策略），
//! 核心只接收「正文 + subscription-userinfo 响应头」。这样 iOS 扩展里不需要 TLS 栈，也便于后台刷新。
//!
//! 磁盘布局（data_dir 下）：
//! ```text
//! subs/index.json      元数据数组（原子写：tmp + rename）
//! subs/<id>.yaml       每个订阅最近一次成功的正文（原始，已规整）
//! subs/<id>.override.js     覆写脚本（契约 §26，可无）
//! subs/<id>.effective.yaml  脚本处理后的生效正文（有脚本且最近一次执行成功时才有）
//! ```
//! 节点库、运行配置、订阅规则一律读生效正文（`SubStore::body`）。

use crate::error::MobileError;
use crate::nodes::fingerprint;
use crate::script::OverrideScriptRun;
use crate::subscription::parse_proxies_yaml;
use serde::{Deserialize, Serialize};
use std::collections::HashSet;
use std::path::{Path, PathBuf};

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[cfg_attr(feature = "uniffi", derive(uniffi::Record))]
pub struct SubscriptionDiff {
    pub added_nodes: i64,
    pub removed_nodes: i64,
    pub rule_changes: i64,
    /// Zephyr 覆写层不随订阅更新被冲掉（恒 true，核心保证）
    pub overrides_kept: bool,
    /// 平台层在更新后对受影响场景重测时置 true
    pub scenes_retested: bool,
    /// 生效正文（§26：有脚本时是脚本结果）的内容变了：按 YAML 结构比较，键顺序算变化，注释 / 缩进 / 引号不算
    /// （桌面 f157078f `profile_changed`）。false = 只有用量 / 到期等元数据变了，运行配置不变，不必重载（契约 §29）。
    /// 首次导入恒 true。
    #[serde(default)]
    #[cfg_attr(feature = "uniffi", uniffi(default = false))]
    pub content_changed: bool,
    /// 该订阅是生效订阅（订阅列表第一个，§22.a，运行配置读它）。与 `content_changed` 同为 true 时隧道运行中需要重载（§29）。
    #[serde(default)]
    #[cfg_attr(feature = "uniffi", uniffi(default = false))]
    pub is_active: bool,
}

/// 两份 YAML 是否结构相同且映射键顺序一致（桌面 `same_in_order`：`nameserver-policy` 等按顺序匹配，换序也是变化）。
fn same_in_order(a: &serde_yaml::Value, b: &serde_yaml::Value) -> bool {
    use serde_yaml::Value;
    match (a, b) {
        (Value::Mapping(x), Value::Mapping(y)) => x.len() == y.len() && x.iter().zip(y).all(|((ka, va), (kb, vb))| ka == kb && same_in_order(va, vb)),
        (Value::Sequence(x), Value::Sequence(y)) => x.len() == y.len() && x.iter().zip(y).all(|(p, q)| same_in_order(p, q)),
        (Value::Tagged(x), Value::Tagged(y)) => x.tag == y.tag && same_in_order(&x.value, &y.value),
        _ => a == b,
    }
}

/// 正文内容是否变了（任一方解析失败或缺失按变了处理，宁可多重载一次）。
pub fn body_changed(old: Option<&str>, new: &str) -> bool {
    let parse = |s: &str| serde_yaml::from_str::<serde_yaml::Value>(s).ok();
    match (old.and_then(parse), parse(new)) {
        (Some(a), Some(b)) => !same_in_order(&a, &b),
        _ => true,
    }
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[cfg_attr(feature = "uniffi", derive(uniffi::Record))]
pub struct Subscription {
    pub id: String,
    pub name: String,
    /// 脱敏：只保留 scheme://host/…，查询参数与路径 token 去掉
    pub url: Option<String>,
    pub node_count: i64,
    pub used_bytes: Option<i64>,
    pub total_bytes: Option<i64>,
    pub remaining_bytes: Option<i64>,
    pub expires_at: Option<i64>,
    pub updated_at: Option<i64>,
    pub auto_update_hours: i32,
    pub last_diff: Option<SubscriptionDiff>,
}

#[derive(Debug, Clone, PartialEq)]
#[cfg_attr(feature = "uniffi", derive(uniffi::Record))]
pub struct SubscriptionsSummary {
    pub count: i32,
    pub total_nodes: i64,
}

/// 自动更新间隔上限（小时），与 §15 导入码 `auto` 的范围一致。
pub const MAX_AUTO_UPDATE_HOURS: i32 = 720;

/// 平台拉取结果。
#[derive(Debug, Clone)]
#[cfg_attr(feature = "uniffi", derive(uniffi::Record))]
pub struct FetchedSubscription {
    pub body: String,
    /// 原样的 `subscription-userinfo` 响应头（可为空）
    pub userinfo: Option<String>,
    /// 平台当前时间（毫秒），便于测试注入
    pub now_millis: i64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub(crate) struct Entry {
    /// 节点库内的订阅序号（u16，写进节点记录）
    pub slot: u16,
    pub meta: Subscription,
    /// 完整 URL（仅本地保存，不出核心）
    pub full_url: Option<String>,
    /// 覆写脚本最近一次执行（设置脚本或更新订阅时），没有脚本为 None（契约 §26）
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub script_status: Option<OverrideScriptRun>,
}

/// 设置脚本前的状态，失败或撤销时恢复（契约 §16.b / §26.b）。
#[derive(Clone)]
pub(crate) struct ScriptSnapshot {
    id: String,
    script: Option<String>,
    effective: Option<String>,
    status: Option<OverrideScriptRun>,
    node_count: i64,
}

pub(crate) struct SubStore {
    dir: PathBuf,
    pub entries: Vec<Entry>,
    /// 最近一次成功的 `set_override_script` 之前的状态（只在内存，供 `undoOverrideScript`）
    undo: Option<ScriptSnapshot>,
}

/// 脱敏：复用桌面端 `mask_url`（https://sub***com/***）。
pub fn redact_url(url: &str) -> String {
    zephyr_core::config::merge::mask_url(url.to_string())
}

/// 正文规整，全部复用桌面端：short-id 加引号 → 非 YAML 时尝试 base64 解码 → 去掉控制面字段。
/// 返回可安全落盘、之后可交给 mihomo 合并的 YAML。
pub fn normalize_body(body: &str) -> Result<String, MobileError> {
    use zephyr_core::config::subscription::{parse_json_clash_config, quote_short_id_values, try_decode_base64_content};
    // JSON 格式的 Clash 订阅（BPB Panel 等 `JSON.stringify(config)`，桌面 ee823f6c / 5f90f3f1）：先按 JSON 读，
    // 去掉控制面键后转成 YAML 入库（之后节点解析、运行配置都只看 YAML）
    if let Some(mut v) = parse_json_clash_config(body) {
        zephyr_core::config::sanitizer::remove_control_plane_keys(&mut v);
        return serde_yaml::to_string(&v).map_err(|e| MobileError::SubscriptionInvalid(e.to_string()));
    }
    let has_proxies = |t: &str| serde_yaml::from_str::<serde_yaml::Value>(t).ok().is_some_and(|v| v.get("proxies").is_some_and(|p| p.is_sequence()));
    let mut text = quote_short_id_values(body);
    if !has_proxies(&text) {
        match try_decode_base64_content(body) {
            Some(d) => text = quote_short_id_values(&d),
            None => return Err(MobileError::SubscriptionInvalid("不是 Clash/mihomo YAML，也不是 base64 编码的 YAML".into())),
        }
    }
    let mut v: serde_yaml::Value = serde_yaml::from_str(&text).map_err(|e| MobileError::SubscriptionInvalid(e.to_string()))?;
    let before = serde_yaml::to_string(&v).unwrap_or_default().len();
    zephyr_core::config::sanitizer::remove_control_plane_keys(&mut v);
    if serde_yaml::to_string(&v).unwrap_or_default().len() == before {
        return Ok(text); // 无改动：保留原文（注释、顺序）
    }
    serde_yaml::to_string(&v).map_err(|e| MobileError::SubscriptionInvalid(e.to_string()))
}

/// URL 校验：复用桌面端 `validate_subscription_url_basic`（scheme/host/控制字符/斜杠畸形）。
pub fn validate_url(url: &str) -> Result<(), MobileError> {
    zephyr_core::config::subscription::validate_subscription_url_basic(url).map(|_| ()).map_err(MobileError::SubscriptionInvalid)
}

/// `upload=1; download=2; total=3; expire=1700000000`（expire 单位秒）
pub fn parse_userinfo(h: &str) -> (Option<i64>, Option<i64>, Option<i64>) {
    let (mut up, mut down, mut total, mut expire) = (None, None, None, None);
    for kv in h.split([';', ',']) {
        let Some((k, v)) = kv.split_once('=') else { continue };
        let v: Option<i64> = v.trim().parse::<f64>().ok().map(|f| f as i64);
        match k.trim().to_ascii_lowercase().as_str() {
            "upload" => up = v,
            "download" => down = v,
            "total" => total = v,
            "expire" => expire = v.filter(|&x| x > 0).map(|s| s * 1000),
            _ => {}
        }
    }
    let used = match (up, down) {
        (None, None) => None,
        (a, b) => Some(a.unwrap_or(0) + b.unwrap_or(0)),
    };
    (used, total, expire)
}

fn rule_lines(yaml: &str) -> HashSet<String> {
    let v: serde_yaml::Value = match serde_yaml::from_str(yaml) {
        Ok(v) => v,
        Err(_) => return HashSet::new(),
    };
    v.get("rules")
        .and_then(|r| r.as_sequence())
        .map(|s| s.iter().filter_map(|x| x.as_str()).map(|x| x.split_whitespace().collect::<String>()).collect())
        .unwrap_or_default()
}

fn fingerprints(yaml: &str) -> Result<(HashSet<u64>, i64), MobileError> {
    let (nodes, _) = parse_proxies_yaml(yaml, 0)?;
    let n = nodes.len() as i64;
    Ok((nodes.iter().map(|x| fingerprint(&x.server, x.port, &x.protocol)).collect(), n))
}

/// 纯函数：新旧正文的差异。old = None 视为首次导入。
pub fn diff_bodies(old: Option<&str>, new: &str) -> Result<(SubscriptionDiff, i64), MobileError> {
    let (nf, n) = fingerprints(new)?;
    let (of, orules) = match old {
        Some(o) => (fingerprints(o).map(|x| x.0).unwrap_or_default(), rule_lines(o)),
        None => (HashSet::new(), HashSet::new()),
    };
    let nrules = rule_lines(new);
    let added = nf.difference(&of).count() as i64;
    let removed = of.difference(&nf).count() as i64;
    let rule_changes = nrules.symmetric_difference(&orules).count() as i64;
    let content_changed = body_changed(old, new);
    Ok((
        SubscriptionDiff {
            added_nodes: added,
            removed_nodes: removed,
            rule_changes,
            overrides_kept: true,
            scenes_retested: false,
            content_changed,
            is_active: false,
        },
        n,
    ))
}

impl SubStore {
    pub fn open(data_dir: &Path) -> Result<Self, MobileError> {
        let dir = data_dir.join("subs");
        std::fs::create_dir_all(&dir)?;
        let entries = match std::fs::read(dir.join("index.json")) {
            Ok(b) => serde_json::from_slice(&b).map_err(|e| MobileError::Corrupt(format!("subs/index.json: {e}")))?,
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => vec![],
            Err(e) => return Err(e.into()),
        };
        Ok(Self { dir, entries, undo: None })
    }

    fn save(&self) -> Result<(), MobileError> {
        let tmp = self.dir.join("index.json.tmp");
        std::fs::write(&tmp, serde_json::to_vec_pretty(&self.entries).map_err(|e| MobileError::Io(e.to_string()))?)?;
        std::fs::rename(tmp, self.dir.join("index.json"))?;
        Ok(())
    }

    pub fn body_path(&self, slot: u16) -> PathBuf {
        self.dir.join(format!("{slot}.yaml"))
    }

    fn script_path(&self, slot: u16) -> PathBuf {
        self.dir.join(format!("{slot}.override.js"))
    }

    fn effective_path(&self, slot: u16) -> PathBuf {
        self.dir.join(format!("{slot}.effective.yaml"))
    }

    /// 生效正文：有脚本且最近一次执行成功时是脚本结果，否则是原始正文。节点库、运行配置、订阅规则都读它。
    pub fn body(&self, slot: u16) -> Option<String> {
        std::fs::read_to_string(self.effective_path(slot)).ok().or_else(|| self.raw_body(slot))
    }

    /// 原始正文（平台拉取、规整后的订阅，脚本的输入）。
    pub fn raw_body(&self, slot: u16) -> Option<String> {
        std::fs::read_to_string(self.body_path(slot)).ok()
    }

    pub fn script(&self, slot: u16) -> Option<String> {
        std::fs::read_to_string(self.script_path(slot)).ok()
    }

    fn write_atomic(p: &Path, body: &str) -> Result<(), MobileError> {
        let tmp = p.with_extension("tmp");
        std::fs::write(&tmp, body)?;
        std::fs::rename(tmp, p)?;
        Ok(())
    }

    fn write_body(&self, slot: u16, body: &str) -> Result<(), MobileError> {
        Self::write_atomic(&self.body_path(slot), body)
    }

    fn write_effective(&self, slot: u16, effective: Option<&str>) -> Result<(), MobileError> {
        match effective {
            Some(b) => Self::write_atomic(&self.effective_path(slot), b),
            None => match std::fs::remove_file(self.effective_path(slot)) {
                Err(e) if e.kind() != std::io::ErrorKind::NotFound => Err(e.into()),
                _ => Ok(()),
            },
        }
    }

    /// 物化：对原始正文执行该订阅的脚本。没有脚本 → (None, None)；脚本失败 → (None, Some(失败记录))，
    /// 即跳过脚本、用原始正文（"已跳过，其余照常"，§26.b）。
    fn materialize(&self, slot: u16, raw: &str) -> (Option<String>, Option<OverrideScriptRun>) {
        match self.script(slot) {
            None => (None, None),
            Some(src) => {
                let (run, out) = crate::script::run(&src, raw);
                (out, Some(run))
            }
        }
    }

    pub fn find(&self, id: &str) -> Result<usize, MobileError> {
        self.entries.iter().position(|e| e.meta.id == id).ok_or_else(|| MobileError::SubscriptionNotFound(id.into()))
    }

    fn free_slot(&self) -> u16 {
        // 0 留给 mock / 无订阅
        (1..=u16::MAX).find(|s| !self.entries.iter().any(|e| e.slot == *s)).unwrap_or(u16::MAX)
    }

    pub fn list(&self) -> Vec<Subscription> {
        self.entries.iter().map(|e| e.meta.clone()).collect()
    }

    pub fn summary(&self) -> SubscriptionsSummary {
        SubscriptionsSummary { count: self.entries.len() as i32, total_nodes: self.entries.iter().map(|e| e.meta.node_count).sum() }
    }

    pub fn import(&mut self, name: String, url: Option<String>, f: &FetchedSubscription, auto_update_hours: i32) -> Result<Subscription, MobileError> {
        if let Some(u) = &url {
            validate_url(u)?;
        }
        let name = name.trim().to_string();
        if !name.is_empty() {
            zephyr_core::config::subscription::validate_subscription_name(&name).map_err(|e| MobileError::SubscriptionInvalid(e.to_string()))?;
        }
        let body = normalize_body(&f.body)?;
        let (mut diff, n) = diff_bodies(None, &body)?;
        diff.is_active = self.entries.is_empty();
        if n == 0 {
            return Err(MobileError::SubscriptionInvalid("没有可用节点".into()));
        }
        let slot = self.free_slot();
        // 槽位复用：清掉可能残留的脚本与生效正文
        let _ = std::fs::remove_file(self.script_path(slot));
        self.write_effective(slot, None)?;
        let (used, total, expire) = f.userinfo.as_deref().map(parse_userinfo).unwrap_or((None, None, None));
        let meta = Subscription {
            id: format!("sub-{slot}-{}", f.now_millis),
            name: if name.trim().is_empty() { url.as_deref().map(redact_url).unwrap_or_else(|| "订阅".into()) } else { name },
            url: url.as_deref().map(redact_url),
            node_count: n,
            used_bytes: used,
            total_bytes: total,
            remaining_bytes: total.zip(used).map(|(t, u)| (t - u).max(0)),
            expires_at: expire,
            updated_at: Some(f.now_millis),
            auto_update_hours,
            last_diff: Some(diff),
        };
        self.write_body(slot, &body)?;
        self.entries.push(Entry { slot, meta: meta.clone(), full_url: url, script_status: None });
        self.save()?;
        Ok(meta)
    }

    pub fn preview(&self, id: &str, f: &FetchedSubscription) -> Result<SubscriptionDiff, MobileError> {
        let e = &self.entries[self.find(id)?];
        let raw = normalize_body(&f.body)?;
        let (eff, _) = self.materialize(e.slot, &raw);
        let mut d = diff_bodies(self.body(e.slot).as_deref(), eff.as_deref().unwrap_or(&raw))?.0;
        d.is_active = self.entries.first().is_some_and(|f| f.meta.id == id);
        Ok(d)
    }

    pub fn update(&mut self, id: &str, f: &FetchedSubscription) -> Result<SubscriptionDiff, MobileError> {
        let i = self.find(id)?;
        let slot = self.entries[i].slot;
        let body = normalize_body(&f.body)?;
        if diff_bodies(None, &body)?.1 == 0 {
            // 机场偶发返回空列表：拒绝覆盖，保留上次成功的正文
            return Err(MobileError::SubscriptionInvalid("新正文没有可用节点，已保留旧版本".into()));
        }
        // 有脚本时比较的是生效正文（脚本失败则跳过脚本，用原始正文）
        let (eff, status) = self.materialize(slot, &body);
        let (mut diff, n) = diff_bodies(self.body(slot).as_deref(), eff.as_deref().unwrap_or(&body))?;
        diff.is_active = i == 0;
        // 原始正文与生效正文要么都换新、要么都保持旧版本
        let (old_raw, old_eff) = (self.raw_body(slot), std::fs::read_to_string(self.effective_path(slot)).ok());
        if let Err(e) = self.write_body(slot, &body).and_then(|_| self.write_effective(slot, eff.as_deref())) {
            if let Some(r) = &old_raw {
                let _ = self.write_body(slot, r);
            }
            let _ = self.write_effective(slot, old_eff.as_deref());
            return Err(e);
        }
        if self.undo.as_ref().is_some_and(|u| u.id == id) {
            self.undo = None; // 原始正文变了，旧快照的生效正文不再对应
        }
        self.entries[i].script_status = status;
        let (used, total, expire) = f.userinfo.as_deref().map(parse_userinfo).unwrap_or((None, None, None));
        let m = &mut self.entries[i].meta;
        m.node_count = n;
        if f.userinfo.is_some() {
            m.used_bytes = used;
            m.total_bytes = total;
            m.remaining_bytes = total.zip(used).map(|(t, u)| (t - u).max(0));
            m.expires_at = expire;
        }
        m.updated_at = Some(f.now_millis);
        m.last_diff = Some(diff.clone());
        self.save()?;
        Ok(diff)
    }

    pub fn delete(&mut self, id: &str) -> Result<(), MobileError> {
        let i = self.find(id)?;
        let e = self.entries.remove(i);
        if self.undo.as_ref().is_some_and(|u| u.id == id) {
            self.undo = None;
        }
        let _ = std::fs::remove_file(self.body_path(e.slot));
        let _ = std::fs::remove_file(self.script_path(e.slot));
        let _ = std::fs::remove_file(self.effective_path(e.slot));
        self.save()
    }

    // ---------- 覆写脚本（契约 §26）----------

    pub fn override_script(&self, id: &str) -> Result<Option<String>, MobileError> {
        Ok(self.script(self.entries[self.find(id)?].slot))
    }

    pub fn override_script_status(&self, id: &str) -> Result<Option<OverrideScriptRun>, MobileError> {
        Ok(self.entries[self.find(id)?].script_status.clone())
    }

    /// 设置 / 清除订阅的覆写脚本，并立即物化。脚本对当前原始正文执行失败 → `Invalid("override_invalid: <类别>: …")`，
    /// 什么都不改。成功返回执行记录（diff 相对设置前的生效正文）与回滚快照；清除返回 None。
    pub fn set_override_script(&mut self, id: &str, source: Option<&str>) -> Result<(Option<OverrideScriptRun>, ScriptSnapshot), MobileError> {
        let i = self.find(id)?;
        let slot = self.entries[i].slot;
        let raw = self.raw_body(slot).ok_or_else(|| MobileError::SubscriptionNotFound(id.into()))?;
        let old_body = self.body(slot);
        let snap = ScriptSnapshot {
            id: id.into(),
            script: self.script(slot),
            effective: std::fs::read_to_string(self.effective_path(slot)).ok(),
            status: self.entries[i].script_status.clone(),
            node_count: self.entries[i].meta.node_count,
        };
        let src = source.filter(|s| !s.trim().is_empty());
        let (run, eff) = match src {
            None => (None, None),
            Some(src) => {
                let (mut run, out) = crate::script::run(src, &raw);
                let Some(out) = out else {
                    let kind = run.error.map(|k| k.as_str()).unwrap_or("runtime");
                    return Err(MobileError::Invalid(format!("override_invalid: {kind}: {}", run.message.unwrap_or_default())));
                };
                if let Ok((d, _)) = diff_bodies(old_body.as_deref(), &out) {
                    run.diff = Some(d);
                }
                (Some(run), Some(out))
            }
        };
        let n = diff_bodies(None, eff.as_deref().unwrap_or(&raw))?.1;
        // 先写生效正文、再写脚本、最后写索引；任何一步失败都恢复到设置前（不留半截状态）
        let written = (|| -> Result<(), MobileError> {
            self.write_effective(slot, eff.as_deref())?;
            match src {
                Some(s) => Self::write_atomic(&self.script_path(slot), s)?,
                None => match std::fs::remove_file(self.script_path(slot)) {
                    Err(e) if e.kind() != std::io::ErrorKind::NotFound => return Err(e.into()),
                    _ => {}
                },
            }
            Ok(())
        })();
        let saved = written.and_then(|_| {
            self.entries[i].script_status = run.clone();
            self.entries[i].meta.node_count = n;
            self.save()
        });
        if let Err(e) = saved {
            let _ = self.restore_script(&snap);
            return Err(e);
        }
        self.undo = Some(snap.clone());
        Ok((run, snap))
    }

    /// 恢复到快照（重建节点库失败、写盘失败或撤销时）。
    pub(crate) fn restore_script(&mut self, snap: &ScriptSnapshot) -> Result<(), MobileError> {
        let i = self.find(&snap.id)?;
        let slot = self.entries[i].slot;
        match &snap.script {
            Some(s) => Self::write_atomic(&self.script_path(slot), s)?,
            None => {
                let _ = std::fs::remove_file(self.script_path(slot));
            }
        }
        self.write_effective(slot, snap.effective.as_deref())?;
        self.entries[i].script_status = snap.status.clone();
        self.entries[i].meta.node_count = snap.node_count;
        self.save()
    }

    /// 撤销该订阅最近一次成功的 `set_override_script`（只限本进程内最近一次、且之后没有别的脚本改动）。
    /// 不重跑脚本：原样恢复旧脚本、旧生效正文与旧状态，所以对"更新时已被跳过"的旧脚本也成立。
    pub fn undo_override_script(&mut self, id: &str) -> Result<(), MobileError> {
        self.find(id)?;
        match self.undo.take() {
            Some(snap) if snap.id == id => self.restore_script(&snap),
            other => {
                self.undo = other;
                Err(MobileError::Invalid("没有可撤销的覆写脚本改动".into()))
            }
        }
    }

    pub(crate) fn clear_undo(&mut self) {
        self.undo = None;
    }

    /// 设为生效订阅（契约 §22.a）：把该订阅移到列表第一位并落盘，其余订阅相对顺序不变。
    /// 已是第一位时不写盘。返回调整后的列表。
    pub fn set_active(&mut self, id: &str) -> Result<Vec<Subscription>, MobileError> {
        let i = self.find(id)?;
        if i != 0 {
            let e = self.entries.remove(i);
            self.entries.insert(0, e);
            self.save()?;
        }
        Ok(self.list())
    }

    /// 改自动更新间隔（小时，0 = 手动更新；契约 §15 导入码同范围 0–720）。
    pub fn set_auto_update(&mut self, id: &str, hours: i32) -> Result<Subscription, MobileError> {
        if !(0..=MAX_AUTO_UPDATE_HOURS).contains(&hours) {
            return Err(MobileError::Invalid(format!("自动更新间隔超出范围（0–{MAX_AUTO_UPDATE_HOURS} 小时）：{hours}")));
        }
        let i = self.find(id)?;
        if self.entries[i].meta.auto_update_hours != hours {
            self.entries[i].meta.auto_update_hours = hours;
            self.save()?;
        }
        Ok(self.entries[i].meta.clone())
    }

    pub fn full_url(&self, id: &str) -> Result<Option<String>, MobileError> {
        Ok(self.entries[self.find(id)?].full_url.clone())
    }

    /// 自动更新到期的订阅 id（平台后台任务调用）。没有 url 的本地订阅（剪贴板正文 / 文件导入）
    /// 无从拉取，永不到期（契约 §16.g，E31）。
    pub fn due(&self, now_millis: i64) -> Vec<String> {
        self.entries
            .iter()
            .filter(|e| e.full_url.is_some())
            .filter(|e| e.meta.auto_update_hours > 0 && e.meta.updated_at.is_none_or(|t| now_millis - t >= e.meta.auto_update_hours as i64 * 3_600_000))
            .map(|e| e.meta.id.clone())
            .collect()
    }
}

/// 从订阅正文里取出指定指纹的原始代理定义（生成场景组时注入 mihomo 配置）。
pub fn proxy_defs(body: &str, wanted: &rustc_hash::FxHashSet<u64>) -> Vec<(u64, serde_yaml::Value)> {
    let Ok(v) = serde_yaml::from_str::<serde_yaml::Value>(body) else { return vec![] };
    let Some(list) = v.get("proxies").and_then(|p| p.as_sequence()) else { return vec![] };
    list.iter()
        .filter_map(|p| {
            let server = p.get("server")?.as_str()?.trim();
            let port = p.get("port").and_then(|x| x.as_u64().or_else(|| x.as_str().and_then(|s| s.parse().ok())))? as u16;
            let proto = crate::subscription::normalize_protocol(p.get("type")?.as_str()?);
            let fp = fingerprint(server, port, &proto);
            wanted.contains(&fp).then(|| (fp, p.clone()))
        })
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn y(nodes: &[(&str, &str, u16)], rules: &[&str]) -> String {
        let mut s = String::from("proxies:\n");
        for (n, sv, p) in nodes {
            s += &format!("  - {{name: \"{n}\", server: {sv}, port: {p}, type: vless}}\n");
        }
        s += "rules:\n";
        for r in rules {
            s += &format!("  - {r}\n");
        }
        s
    }
    fn f(body: String, t: i64) -> FetchedSubscription {
        FetchedSubscription { body, userinfo: Some("upload=100; download=900; total=10000; expire=1800000000".into()), now_millis: t }
    }

    #[test]
    fn userinfo_and_redact() {
        assert_eq!(parse_userinfo("upload=1; download=2; total=10; expire=5"), (Some(3), Some(10), Some(5000)));
        assert_eq!(parse_userinfo("total=10"), (None, Some(10), None));
        let r = redact_url("https://user:pw@sub.example.com/api/v1/client/subscribe?token=SECRET");
        assert!(!r.contains("SECRET") && !r.contains("pw") && !r.contains("subscribe"), "{r}");
        assert!(validate_url("ftp://x.example/s").is_err());
        assert!(validate_url("http:/sub").is_err());
    }

    #[test]
    fn body_base64_short_id_and_control_plane() {
        use base64::Engine;
        let yaml = "proxies:\n  - name: 香港 01\n    server: a.example\n    port: 443\n    type: vless\n    reality-opts:\n      short-id: 34010e92\n";
        let b64 = base64::engine::general_purpose::STANDARD.encode(yaml);
        let n = normalize_body(&b64).unwrap();
        assert!(n.contains("\"34010e92\"") || n.contains("'34010e92'"), "short-id 保持字符串：{n}");
        assert!(normalize_body("not yaml at all ###").is_err());
        let evil = format!("{yaml}external-ui: /tmp/x\nexternal-controller-tls: 0.0.0.0:9443\n");
        let n = normalize_body(&evil).unwrap();
        assert!(!n.contains("external-controller-tls") && !n.contains("external-ui"), "控制面字段被清掉：{n}");
        assert!(n.contains("a.example"));
    }

    #[test]
    fn body_json_clash_subscription() {
        // BPB Worker Panel 形态：JSON.stringify(config)，带控制面键、数字 short-id、重复键（JSON 取后者）
        let json = r#"{"external-controller-unix":"/tmp/evil.sock","external-ui":"ui","dns":{"enable":true,"nameserver":["1.1.1.1"]},
"proxies":[{"name":"BPB 01","type":"vless","server":"a.example","port":443,"uuid":"00000000-0000-0000-0000-000000000000",
"reality-opts":{"public-key":"k","short-id":1e5}},{"name":"BPB 02","type":"trojan","server":"b.example","port":443,"password":"p","password":"q"}],
"proxy-groups":[{"name":"✅ Selector","type":"select","proxies":["BPB 01","BPB 02"]}],"rules":["MATCH,✅ Selector"]}"#;
        let body = format!("\u{feff}  {json}\n");
        let n = normalize_body(&body).unwrap();
        let v: serde_yaml::Value = serde_yaml::from_str(&n).unwrap();
        assert_eq!(v["proxies"].as_sequence().unwrap().len(), 2);
        assert_eq!(v["proxies"][0]["reality-opts"]["short-id"].as_str(), Some("1e5"), "short-id 保持原文：{n}");
        assert_eq!(v["proxies"][1]["password"].as_str(), Some("q"));
        assert!(v.get("external-controller-unix").is_none() && v.get("external-ui").is_none(), "控制面字段被清掉：{n}");
        assert_eq!(v["rules"][0].as_str(), Some("MATCH,✅ Selector"));
        assert_eq!(crate::subscription::parse_proxies_yaml(&n, 0).unwrap().0.len(), 2);
        // 不是 Clash 的 JSON（控制器的 /proxies 回包）不当订阅
        assert!(normalize_body(r#"{"proxies":{"DIRECT":{}}}"#).is_err());
    }

    #[test]
    fn import_preview_update_delete_persist() {
        let d = tempfile::tempdir().unwrap();
        let mut s = SubStore::open(d.path()).unwrap();
        let v1 = y(&[("香港 01", "a.example", 443), ("日本 01", "b.example", 443), ("美国 01", "c.example", 443)], &["DOMAIN,x.com,P", "MATCH,P"]);
        let sub = s.import("Nebula".into(), Some("https://sub.example.com/s?token=T".into()), &f(v1, 1000), 24).unwrap();
        assert_eq!(sub.node_count, 3);
        assert_eq!(sub.remaining_bytes, Some(9000));
        assert_eq!(sub.expires_at, Some(1_800_000_000_000));
        assert!(!sub.url.as_deref().unwrap().contains("token"));
        assert_eq!(s.full_url(&sub.id).unwrap().as_deref(), Some("https://sub.example.com/s?token=T"));

        let v2 = y(
            &[("香港 01", "a.example", 443), ("日本 01 改名", "b.example", 443), ("新加坡 01", "d.example", 443), ("新加坡 02", "e.example", 443)],
            &["DOMAIN,x.com,P", "DOMAIN,y.com,P", "MATCH,P"],
        );
        let p = s.preview(&sub.id, &f(v2.clone(), 2000)).unwrap();
        assert_eq!((p.added_nodes, p.removed_nodes, p.rule_changes), (2, 1, 1), "改名不算增删（指纹=server+port+协议）");
        assert_eq!(s.list()[0].node_count, 3, "预览不落盘");

        let u = s.update(&sub.id, &f(v2, 2000)).unwrap();
        assert_eq!(u, p);
        let empty = y(&[], &[]);
        assert!(s.update(&sub.id, &f(empty, 3000)).is_err(), "空列表拒绝覆盖");

        let s2 = SubStore::open(d.path()).unwrap();
        assert_eq!(s2.summary(), SubscriptionsSummary { count: 1, total_nodes: 4 });
        assert_eq!(s2.list()[0].last_diff.as_ref().unwrap().added_nodes, 2);
        assert_eq!(s2.due(2000 + 23 * 3_600_000), Vec::<String>::new());
        assert_eq!(s2.due(2000 + 24 * 3_600_000), vec![sub.id.clone()]);

        let mut s3 = s2;
        assert_eq!(s3.set_auto_update(&sub.id, 0).unwrap().auto_update_hours, 0);
        assert_eq!(s3.due(2000 + 240 * 3_600_000), Vec::<String>::new(), "0 = 手动，永不到期");
        assert!(matches!(s3.set_auto_update(&sub.id, 721), Err(MobileError::Invalid(_))));
        assert!(matches!(s3.set_auto_update(&sub.id, -1), Err(MobileError::Invalid(_))));
        assert!(matches!(s3.set_auto_update("nope", 6), Err(MobileError::SubscriptionNotFound(_))));
        s3.set_auto_update(&sub.id, 6).unwrap();
        assert_eq!(SubStore::open(d.path()).unwrap().list()[0].auto_update_hours, 6, "落盘");
        assert_eq!(s3.due(2000 + 6 * 3_600_000), vec![sub.id.clone()]);
        s3.delete(&sub.id).unwrap();
        assert!(matches!(s3.delete(&sub.id), Err(MobileError::SubscriptionNotFound(_))));
        assert_eq!(SubStore::open(d.path()).unwrap().summary().count, 0);
    }

    #[test]
    fn update_reports_content_changed_and_active_for_reload() {
        // 契约 §29：后台更新后平台据 contentChanged && isActive 决定是否重载（桌面 f157078f）
        let d = tempfile::tempdir().unwrap();
        let mut s = SubStore::open(d.path()).unwrap();
        let v1 = y(&[("香港 01", "a.example", 443)], &["MATCH,P"]);
        let a = s.import("A".into(), Some("https://a.example/s".into()), &f(v1.clone(), 1000), 24).unwrap();
        assert!(a.last_diff.as_ref().is_some_and(|x| x.content_changed && x.is_active), "首个导入 = 生效订阅、内容新");
        let b = s.import("B".into(), Some("https://b.example/s".into()), &f(v1.clone(), 1000), 24).unwrap();
        assert!(!b.last_diff.unwrap().is_active);

        // 同内容（只换了注释 / 缩进 / 用量头）→ 不变
        let same = format!("# updated 11:00\n{}", v1.replace("  - ", "    - "));
        let mut fs = f(same, 2000);
        fs.userinfo = Some("upload=5; download=5; total=100".into());
        let u = s.update(&a.id, &fs).unwrap();
        assert!(!u.content_changed && u.is_active, "{u:?}");
        assert_eq!((u.added_nodes, u.removed_nodes, u.rule_changes), (0, 0, 0));
        assert!(!s.preview(&a.id, &f(v1.clone(), 2500)).unwrap().content_changed);

        // 节点参数变了但指纹不变（增删计数为 0）→ 仍算内容变化
        let v2 = v1.replace("type: vless}", "type: vless, udp: true}");
        assert_ne!(v1, v2);
        let u = s.update(&a.id, &f(v2, 3000)).unwrap();
        assert_eq!((u.added_nodes, u.removed_nodes, u.rule_changes), (0, 0, 0));
        assert!(u.content_changed && u.is_active);

        // 非生效订阅变了：content_changed 但 is_active = false → 不必重载
        let u = s.update(&b.id, &f(y(&[("日本 01", "j.example", 443)], &["MATCH,P"]), 4000)).unwrap();
        assert!(u.content_changed && !u.is_active);

        // 旧版本落盘的 last_diff（无新字段）照常读出
        let legacy: SubscriptionDiff =
            serde_json::from_str(r#"{"added_nodes":1,"removed_nodes":0,"rule_changes":0,"overrides_kept":true,"scenes_retested":false}"#).unwrap();
        assert!(!legacy.content_changed && !legacy.is_active);
        assert!(body_changed(Some("a: 1\nb: 2\n"), "b: 2\na: 1\n"), "键换序算变化（桌面同）");
        assert!(body_changed(Some("::bad"), "a: 1\n"));
    }

    #[test]
    fn due_skips_local_subscriptions_without_url() {
        let d = tempfile::tempdir().unwrap();
        let mut s = SubStore::open(d.path()).unwrap();
        let body = y(&[("香港 01", "a.example", 443)], &["MATCH,DIRECT"]);
        let local = s.import("剪贴板".into(), None, &f(body.clone(), 0), 12).unwrap();
        let remote = s.import("Nebula".into(), Some("https://sub.example.com/s?token=T".into()), &f(body, 0), 12).unwrap();
        assert_eq!(local.auto_update_hours, 12);
        let later = 100 * 3_600_000;
        assert_eq!(s.due(later), vec![remote.id.clone()], "本地订阅无 url，永不到期");
        assert!(!SubStore::open(d.path()).unwrap().due(later).contains(&local.id), "重开后同样排除");
    }
    #[test]
    fn set_active_moves_to_front_and_persists() {
        let d = tempfile::tempdir().unwrap();
        let mut s = SubStore::open(d.path()).unwrap();
        let mk = |n: &str, h: &str| y(&[(n, h, 443)], &["MATCH,P"]);
        let a = s.import("A".into(), None, &f(mk("a", "a.example"), 1), 0).unwrap();
        let b = s.import("B".into(), None, &f(mk("b", "b.example"), 1), 0).unwrap();
        let c = s.import("C".into(), None, &f(mk("c", "c.example"), 1), 0).unwrap();
        let ids = |v: Vec<Subscription>| v.into_iter().map(|x| x.id).collect::<Vec<_>>();
        assert_eq!(ids(s.set_active(&c.id).unwrap()), vec![c.id.clone(), a.id.clone(), b.id.clone()], "其余相对顺序不变");
        assert_eq!(ids(SubStore::open(d.path()).unwrap().list()), vec![c.id.clone(), a.id.clone(), b.id.clone()], "落盘");
        assert_eq!(ids(s.set_active(&c.id).unwrap())[0], c.id, "已是第一位：不变");
        assert!(matches!(s.set_active("nope"), Err(MobileError::SubscriptionNotFound(_))));
        s.delete(&c.id).unwrap();
        assert_eq!(s.list()[0].id, a.id, "删除生效订阅后回退到下一个");
    }
}
