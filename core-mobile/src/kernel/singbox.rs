//! sing-box 运行配置（契约 §27.e / §27.i）：mihomo 运行 YAML → 桌面 zephyr-kernel managed 管线 → JSON。

use super::{
    kernel_unsupported, ConfigFormat, ControllerEndpoint, DroppedNode, KernelFile, KernelKind, KernelResource, KernelResourceBody, KernelResourceKind,
    RuntimeConfig, DEFAULT_CONTROLLER_PORT,
};
use crate::error::MobileError;
use serde_json::Value as Json;
use serde_yaml::{Mapping, Value};
use sha2::{Digest as _, Sha256};
use std::collections::BTreeMap;
use std::sync::{Arc, OnceLock};
use zephyr_kernel::managed::{FetchPolicy, ProviderFormat, ProviderKey, ProviderSource, RuleBehavior, RuleFormat, RuleKey};
use zephyr_kernel::{managed, BuildFeatures, BuildIdentity, Feature, ImpactCode, KernelVersion, Platform, SourceRef};

/// 合并变体链接的 sing-box 版本（`mihomo-mobile/kernels/singbox.mod`；单测校验两者一致）。
pub const SINGBOX_VERSION: &str = "v1.14.13";

/// 合并变体的 sing-box build tags（`tools/build-mihomo.sh`：TAGS = with_gvisor + SB_TAGS，去掉了 with_naive_outbound）里
/// 桌面 `Feature` 认得的那几个。单测校验与脚本一致。
pub const ADVERTISED: &[Feature] = &[Feature::ClashApi, Feature::Quic, Feature::WireGuard, Feature::Utls, Feature::Gvisor];

/// 桌面用它绑定"渲染结果 ↔ 已安装的那个可执行文件"（防换包）。移动端 sing-box 编进 App 自己的库，随 App 签名发布，
/// 没有可单独替换的内核文件，也没有下载归档；这里给固定占位（合法 64 位 hex），只为满足 BuildIdentity 的格式校验。
const PLACEHOLDER_SHA256: &str = "0000000000000000000000000000000000000000000000000000000000000000";

/// DNS 上游域名的引导解析（mihomo v1.19.36 内置 default-nameserver 之一，与默认 DoH 上游同属阿里）。
pub const BOOTSTRAP_DNS: &str = "223.5.5.5";

/// 规则集 / provider 缓存的作用域摘要（桌面按网络策略算；移动端 core 不联网，固定一个值，只用于文件名派生）。
const SCOPE: [u8; 32] = *b"zephyr-mobile/singbox/scope/v1\0\0";

fn build() -> &'static BuildFeatures {
    static B: OnceLock<BuildFeatures> = OnceLock::new();
    B.get_or_init(|| {
        let version = KernelVersion::parse_token(SINGBOX_VERSION).expect("SINGBOX_VERSION 可解析");
        // 移动端（Android / 鸿蒙 / iOS）按桌面的 Linux 处理：platform.rs 只有三个桌面平台，Linux 的语义（信号重载、回环控制面）最接近
        let identity =
            BuildIdentity::new(zephyr_kernel::KernelKind::SingBox, version, Platform::Linux, PLACEHOLDER_SHA256, PLACEHOLDER_SHA256).expect("占位摘要合法");
        BuildFeatures { identity, advertised: Some(ADVERTISED.to_vec()) }
    })
}

/// 桌面 sing-box caps：只能从 AuditedConfig 取（`static_caps`），用一份最小配置渲染一次后缓存。
pub(crate) fn desktop_caps() -> &'static zephyr_kernel::KernelCaps {
    static C: OnceLock<zephyr_kernel::KernelCaps> = OnceLock::new();
    C.get_or_init(|| {
        let secret = "abcdefghijklmnopqrstuvwxyz012345";
        let src = format!(
            "external-controller: 127.0.0.1:{DEFAULT_CONTROLLER_PORT}\nsecret: {secret}\nmode: rule\nproxies: []\nproxy-groups: [{{type: select, name: GLOBAL, proxies: [DIRECT]}}]\nrules: ['MATCH,DIRECT']\n"
        );
        let host = managed::Host { profile_id: "caps", controller_port: DEFAULT_CONTROLLER_PORT, secret };
        let audited = render_audited(&src, &host, &Bodies::new()).unwrap_or_else(|e| panic!("桌面 sing-box 管线拒绝最小配置：{}", e.into_error(&Value::Null)));
        audited.static_caps()
    })
}

/// 32 位字母数字（桌面 `valid_secret`：恰好 32 个 ASCII 字母数字）= 16 字节随机数的 hex。
pub(crate) fn fresh_secret() -> Result<String, MobileError> {
    let mut b = [0u8; 16];
    getrandom::fill(&mut b).map_err(|e| MobileError::Io(format!("secret 随机数：{e}")))?;
    Ok(b.iter().map(|x| format!("{x:02x}")).collect())
}

/// 平台交回的外部正文：`KernelResource.key` → 正文。
pub(crate) type Bodies = BTreeMap<String, Arc<[u8]>>;

pub(crate) fn bodies(list: Vec<KernelResourceBody>) -> Bodies {
    list.into_iter().map(|b| (b.key, Arc::from(b.bytes))).collect()
}

/// 桌面管线拒绝的原因（保留原始类型，便于决定是否先剔除不支持的节点再试）。
enum Reject {
    /// 缺这些 key 的正文（§27.j：平台先 `singboxResources` 拉取）
    Missing(Vec<String>),
    /// `type: file` 的 provider：移动端没有对应文件
    LocalFile,
    Collect(managed::TranslationIssue),
    Bind(String),
    Prepare(managed::PrepareIssue),
    Audit(managed::AuditIssue),
}

impl Reject {
    /// `source`：交给桌面的 mihomo YAML（用来把规则下标说成规则原文）。
    fn into_error(self, source: &Value) -> MobileError {
        use managed::{PrepareIssue as P, TranslationIssue as T};
        kernel_unsupported(match self {
            Reject::Missing(keys) => format!(
                "sing-box 需要的外部资源缺正文（{} 项，平台先调 singboxResources 拉取，再把正文交给 runtimeConfigForWith）：{}",
                keys.len(),
                keys.join("、")
            ),
            Reject::LocalFile => "订阅里有 type: file 的 proxy-providers / rule-providers，移动端没有对应文件".into(),
            Reject::Collect(T::ProviderSizeLimit(r)) => format!("资源正文超过订阅 size-limit（{r:?}）"),
            Reject::Collect(e) => format!("订阅无法转换（{e:?}）"),
            Reject::Bind(e) => e,
            Reject::Prepare(P::Translate(T::MissingFeature(f))) => format!("需要本构建没有的 sing-box 功能 {f:?}"),
            Reject::Prepare(P::Translate(T::AmbiguousName | T::AmbiguousMember(_))) => "节点 / 策略组重名".into(),
            Reject::Prepare(P::Translate(T::DnsEnhancedMode)) => "dns.enhanced-mode 无法转换".into(),
            Reject::Prepare(e) => format!("渲染失败（{e:?}）"),
            Reject::Audit(managed::AuditIssue::Dns(ImpactCode::ResolverRedundancyLost)) => {
                "DNS 上游有多个（mihomo 并发查询，sing-box 不能；桌面渲染器不静默只用第一个）：订阅 dns 段里的多上游列表 sing-box 无法保真".into()
            }
            Reject::Audit(managed::AuditIssue::Path(managed::PathIssue::Group(i, code))) => format!("第 {} 个策略组渲染后无法保真（{code:?}）", i + 1),
            Reject::Audit(managed::AuditIssue::Route(r)) if r.code == ImpactCode::ProtectionLost => route_protection_lost(source, r.source),
            Reject::Audit(e) => format!("渲染结果无法保真（{e:?}）"),
        })
    }
}

/// 桌面路由审计的 ProtectionLost（第 `index` 条规则）说成人话。原因按规则形状判断（桌面只给下标与代码）：
/// ① fake-ip 下要先解析域名的 IP 规则（GEOIP / IP-CIDR / RULE-SET 没写 no-resolve）；② 内容无法判定的规则集（.srs）；
/// ③ 其余：目标的 UDP 能力（节点没写 udp: true）。
fn route_protection_lost(source: &Value, index: usize) -> String {
    let rule = source.get("rules").and_then(|v| v.get(index)).and_then(Value::as_str).unwrap_or("?");
    let mut parts = rule.split(',').map(str::trim);
    let kind = parts.next().unwrap_or_default().to_ascii_uppercase();
    let term = parts.next().unwrap_or_default();
    let no_resolve = rule.split(',').any(|p| p.trim().eq_ignore_ascii_case("no-resolve"));
    let fake_ip = source
        .get("dns")
        .is_some_and(|d| d.get("enable").and_then(Value::as_bool) == Some(true) && d.get("enhanced-mode").and_then(Value::as_str) == Some("fake-ip"));
    let lan = kind == "GEOIP" && matches!(term.to_ascii_lowercase().as_str(), "lan" | "private");
    let ip_rule = matches!(kind.as_str(), "GEOIP" | "IP-CIDR" | "IP-CIDR6" | "IP6-CIDR") && !lan && !no_resolve;
    let why = if ip_rule && fake_ip {
        "DNS 为 fake-ip 时，这条按目标 IP 匹配的规则要先解析域名（mihomo 会解析），sing-box 渲染结果保证不了同样的顺序；\
         该规则写 no-resolve 或 DNS 关闭 fake-ip 后可用"
    } else if kind == "RULE-SET" {
        // 规则集的内容 core 看不到：两种原因都可能，不给单一建议
        "规则集要么内容无法判定是按域名还是按目标 IP 匹配（如 .srs 二进制），要么是 IP 规则集且需要先解析域名（fake-ip 下做不到），桌面不冒险"
    } else {
        "目标里有没写 udp: true 的节点（mihomo 对这类节点不转发 UDP、改由后续规则决定），而该目标是 MATCH 兜底或混有支持 UDP 的成员，\
         sing-box 表达不了同样的跳过语义"
    };
    format!("规则「{rule}」在 sing-box 下无法保持 mihomo 的语义（桌面 ProtectionLost）：{why}")
}

/// 规则集 / provider 的稳定 key：订阅 id、作用域、地址、格式、detour 的 SHA-256（长度前缀拼接）取前 16 字节。
/// 不含地址原文（地址可能带 token），同一订阅同一地址不变。
fn key_id(prefix: &str, parts: &[&[u8]]) -> String {
    let mut h = Sha256::new();
    h.update(b"zephyr-mobile/kernel-resource/v1");
    h.update(SCOPE);
    for p in parts {
        h.update((p.len() as u64).to_be_bytes());
        h.update(p);
    }
    let d = h.finalize();
    let hex: String = d.iter().take(16).map(|b| format!("{b:02x}")).collect();
    format!("{prefix}:{hex}")
}

fn behavior_name(b: RuleBehavior) -> &'static str {
    match b {
        RuleBehavior::Domain => "domain",
        RuleBehavior::IpCidr => "ipcidr",
        RuleBehavior::Classical => "classical",
    }
}

fn provider_format(f: ProviderFormat) -> (KernelResourceKind, &'static str, Option<&'static str>) {
    match f {
        ProviderFormat::Proxies => (KernelResourceKind::ProxyProvider, "yaml", None),
        ProviderFormat::Yaml(b) => (KernelResourceKind::RuleSet, "yaml", Some(behavior_name(b))),
        ProviderFormat::Text(b) => (KernelResourceKind::RuleSet, "text", Some(behavior_name(b))),
    }
}

fn provider_key_id(k: &ProviderKey) -> Result<String, Reject> {
    let ProviderSource::Http(url) = &k.source else { return Err(Reject::LocalFile) };
    let (kind, format, behavior) = provider_format(k.format);
    let prefix = if kind == KernelResourceKind::ProxyProvider { "proxy-provider" } else { "rule-set" };
    let fmt = format!("{format}/{}", behavior.unwrap_or_default());
    Ok(key_id(prefix, &[k.profile_id.as_bytes(), url.as_bytes(), fmt.as_bytes(), k.detour.as_deref().unwrap_or_default().as_bytes()]))
}

fn rule_format(f: RuleFormat) -> &'static str {
    match f {
        RuleFormat::Binary => "srs",
        RuleFormat::Source => "json",
    }
}

fn rule_key_id(k: &RuleKey) -> String {
    key_id("rule-set", &[k.profile_id.as_bytes(), k.url.as_bytes(), rule_format(k.format).as_bytes(), k.detour.as_deref().unwrap_or_default().as_bytes()])
}

/// jsDelivr 的 testingcf 节点（与 `runtime_config::GEOX_MIRROR` 同一个国内可达镜像）。
const JSDELIVR_GH: &str = "https://testingcf.jsdelivr.net/gh";

/// 同内容镜像：只对 GitHub 上公开、jsDelivr 可镜像的规则仓库（GEOIP / GEOSITE 转出的 SagerNet sing-geoip / sing-geosite `.srs`，
/// 桌面 submorph 固定用 raw.githubusercontent.com；MetaCubeX meta-rules-dat）。其它地址（可能是私有 / 带 token）不给镜像。
pub(crate) fn mirror_url(url: &str) -> Option<String> {
    let rest = url.strip_prefix("https://raw.githubusercontent.com/")?;
    if rest.contains(['?', '#']) {
        return None;
    }
    let mut parts = rest.splitn(4, '/');
    let (owner, repo, branch, path) = (parts.next()?, parts.next()?, parts.next()?, parts.next()?);
    let known = matches!((owner, repo), ("SagerNet", "sing-geoip") | ("SagerNet", "sing-geosite") | ("MetaCubeX", "meta-rules-dat"));
    let (branch, path) = if branch == "refs" { path.strip_prefix("heads/")?.split_once('/')? } else { (branch, path) };
    (known && !branch.is_empty() && !path.is_empty()).then(|| format!("{JSDELIVR_GH}/{owner}/{repo}@{branch}/{path}"))
}

fn max_bytes(p: &FetchPolicy) -> Option<u64> {
    (p.max_bytes != u64::MAX).then_some(p.max_bytes)
}

/// 只为列出规则集请求：provider 正文还没拉到时，用最小的合法正文代替（规则集请求只取决于规则 / DNS 段，与 provider 内容无关）。
fn placeholder(format: ProviderFormat, i: usize) -> Arc<[u8]> {
    let s = match format {
        ProviderFormat::Proxies => format!("proxies:\n  - {{name: zephyr-placeholder-{i}, type: http, server: 127.0.0.1, port: 9}}\n"),
        ProviderFormat::Yaml(RuleBehavior::Domain) => "payload: [placeholder.invalid]\n".into(),
        ProviderFormat::Yaml(RuleBehavior::IpCidr) => "payload: [192.0.2.0/24]\n".into(),
        ProviderFormat::Yaml(RuleBehavior::Classical) => "payload: ['DOMAIN,placeholder.invalid']\n".into(),
        ProviderFormat::Text(RuleBehavior::Domain) => "placeholder.invalid\n".into(),
        ProviderFormat::Text(RuleBehavior::IpCidr) => "192.0.2.0/24\n".into(),
        ProviderFormat::Text(RuleBehavior::Classical) => "DOMAIN,placeholder.invalid\n".into(),
    };
    Arc::from(s.into_bytes())
}

/// 走桌面 managed 管线（`ProviderPlan::collect` → `bind` → `prepare` → `PendingRules::bind` → `finish`）。
/// 返回本次需要的外部资源（两阶段的请求，按出现顺序），以及正文齐全时的渲染结果；缺正文时为 None（core 不联网，不自动回落 mihomo）。
fn run(source: &str, host: &managed::Host<'_>, bodies: &Bodies) -> Result<(Vec<KernelResource>, Option<managed::AuditedConfig>), Reject> {
    let plan = managed::ProviderPlan::collect(source, host.profile_id, SCOPE).map_err(Reject::Collect)?;
    let mut needed = vec![];
    let mut complete = true;
    let mut pmap = BTreeMap::new();
    for (i, (k, policy)) in plan.requests().iter().enumerate() {
        let key = provider_key_id(k)?;
        let ProviderSource::Http(url) = &k.source else { return Err(Reject::LocalFile) };
        let (kind, format, behavior) = provider_format(k.format);
        let body = match bodies.get(&key) {
            Some(b) => b.clone(),
            None => {
                complete = false;
                placeholder(k.format, i)
            }
        };
        pmap.insert(k.clone(), body);
        needed.push(KernelResource {
            key,
            kind,
            url: url.clone(),
            mirror_url: mirror_url(url),
            format: format.into(),
            behavior: behavior.map(String::from),
            max_bytes: max_bytes(policy),
            interval_secs: policy.interval.as_secs(),
            detour: k.detour.clone(),
        });
    }
    let providers = plan.bind(pmap).map_err(|e| match e {
        managed::TranslationIssue::ProviderSizeLimit(_) => Reject::Collect(e),
        e => Reject::Bind(format!("proxy-providers / rule-providers 正文无法使用（{e:?}）")),
    })?;
    let pending = managed::prepare(source, build(), providers, managed::NativeTrust::Unconfirmed, host, None, SCOPE).map_err(Reject::Prepare)?;
    let mut rmap = BTreeMap::new();
    for (k, policy) in pending.requests() {
        let key = rule_key_id(k);
        match bodies.get(&key) {
            Some(b) => {
                rmap.insert(k.clone(), b.clone());
            }
            None => complete = false,
        }
        needed.push(KernelResource {
            key,
            kind: KernelResourceKind::RuleSet,
            url: k.url.clone(),
            mirror_url: mirror_url(&k.url),
            format: rule_format(k.format).into(),
            behavior: None,
            max_bytes: max_bytes(policy),
            interval_secs: policy.interval.as_secs(),
            detour: k.detour.clone(),
        });
    }
    if !complete {
        return Ok((needed, None));
    }
    let bound = pending.bind(rmap).map_err(|e| Reject::Bind(format!("规则集正文无法使用（{e:?}）")))?;
    let audited = bound.finish(&[]).map_err(Reject::Audit)?;
    Ok((needed, Some(audited)))
}

fn render_audited(source: &str, host: &managed::Host<'_>, bodies: &Bodies) -> Result<managed::AuditedConfig, Reject> {
    match run(source, host, bodies)? {
        (_, Some(a)) => Ok(a),
        (needed, None) => Err(Reject::Missing(needed.into_iter().map(|r| r.key).filter(|k| !bodies.contains_key(k)).collect())),
    }
}

/// 桌面判定的、sing-box 跑不了的节点（source 里 `proxies` 的下标）。
/// 桌面只在节点没被任何组引用时剔除（否则整组 GroupLosesExit）；契约 §27.e ① 要求"所在组去掉该成员"。
/// 所以用只含节点列表的探测配置让桌面判定（判定完全以 zephyr-kernel / submorph 为准，core 不维护类型表），
/// 再由 core 在 canonical 上把这些节点连同组成员一起去掉，交桌面完整渲染、审计。
fn probe_unsupported(source: &Value) -> Vec<usize> {
    let Some(proxies) = source.get("proxies").filter(|p| p.as_sequence().is_some_and(|v| !v.is_empty())) else { return vec![] };
    let secret = "zephyrmobileprobe000000000000000";
    let mut m = Mapping::new();
    m.insert(s("external-controller"), s(&format!("127.0.0.1:{DEFAULT_CONTROLLER_PORT}")));
    m.insert(s("secret"), s(secret));
    m.insert(s("mode"), s("rule"));
    m.insert(s("proxies"), proxies.clone());
    m.insert(s("rules"), Value::Sequence(vec![s("MATCH,DIRECT")]));
    let Ok(text) = serde_yaml::to_string(&Value::Mapping(m)) else { return vec![] };
    let host = managed::Host { profile_id: "probe", controller_port: DEFAULT_CONTROLLER_PORT, secret };
    match render_audited(&text, &host, &Bodies::new()) {
        Ok(a) => dropped_indices(&a),
        Err(_) => vec![],
    }
}

fn dropped_indices(a: &managed::AuditedConfig) -> Vec<usize> {
    a.report()
        .impacts
        .iter()
        .filter(|i| i.code == ImpactCode::UnsupportedNodeDropped)
        .filter_map(|i| match &i.source {
            SourceRef::Proxy { index, .. } => Some(*index),
            _ => None,
        })
        .collect()
}

fn node_field(source: &Value, index: usize, key: &str) -> String {
    source.get("proxies").and_then(|p| p.get(index)).and_then(|p| p.get(key)).and_then(Value::as_str).unwrap_or_default().to_string()
}

/// 把下标为 `drop` 的节点从 `proxies` 与各组成员里去掉；某组因此没有成员 → 组名。
fn strip_nodes(source: &mut Value, drop: &[usize]) -> Result<(), MobileError> {
    let names: Vec<String> = drop.iter().map(|i| node_field(source, *i, "name")).collect();
    let Value::Mapping(m) = source else { return Ok(()) };
    if let Some(Value::Sequence(ps)) = m.get_mut(s("proxies")) {
        let mut i = 0;
        ps.retain(|_| {
            let keep = !drop.contains(&i);
            i += 1;
            keep
        });
    }
    let mut empty = vec![];
    if let Some(Value::Sequence(gs)) = m.get_mut(s("proxy-groups")) {
        for g in gs.iter_mut() {
            let gname = g.get("name").and_then(Value::as_str).unwrap_or_default().to_string();
            if let Some(Value::Sequence(members)) = g.get_mut("proxies") {
                let before = members.len();
                members.retain(|x| !x.as_str().is_some_and(|n| names.iter().any(|d| d == n)));
                if before > 0 && members.is_empty() {
                    empty.push(gname);
                }
            }
        }
    }
    if !empty.is_empty() {
        return Err(kernel_unsupported(format!("策略组 {} 去掉 sing-box 不支持的节点（{}）后没有成员", empty.join("、"), names.join("、"))));
    }
    Ok(())
}

fn controller_port(o: &crate::runtime_config::RuntimeOptions) -> Result<u16, MobileError> {
    match o.controller_port {
        None => Ok(DEFAULT_CONTROLLER_PORT),
        Some(p) if (1..=65535).contains(&p) => Ok(p as u16),
        Some(p) => Err(MobileError::Invalid(format!("controllerPort 必须在 1..65535（平台要事先知道端口，不能是 0）：{p}"))),
    }
}

/// 契约 §27.j `singboxResources`：本次渲染需要平台拉取的外部正文（proxy-providers、RULE-SET、GEOIP / GEOSITE 转出的规则集）。
/// 输入与 `render` 相同；key 只取决于订阅 id 与各资源的地址 / 格式 / detour，与控制面端口、secret 无关。
pub(crate) fn resources(mihomo_yaml: &str, profile_id: &str, o: &crate::runtime_config::RuntimeOptions) -> Result<Vec<KernelResource>, MobileError> {
    let port = controller_port(o)?;
    let secret = fresh_secret()?;
    let source = prepare_source(mihomo_yaml, port, &secret, &mut vec![])?;
    let host = managed::Host { profile_id, controller_port: port, secret: &secret };
    let text = serde_yaml::to_string(&source).map_err(|e| MobileError::Invalid(e.to_string()))?;
    run(&text, &host, &Bodies::new()).map(|(needed, _)| needed).map_err(|e| e.into_error(&source))
}

/// 输入：`runtime_config` 产出的 mihomo 运行 YAML（场景 / 覆写 / DNS / 脚本覆写都已在里面）。
/// `protected`：当前场景选中节点 + 全局节点的成员名，被剔除即整份失败（§27.e ②）。
/// `bodies`：平台按 `resources` 拉到的正文（§27.j）；缺任何一项 → kernel_unsupported 并列出缺的 key。
pub(crate) fn render(
    mihomo_yaml: &str,
    profile_id: &str,
    o: &crate::runtime_config::RuntimeOptions,
    protected: &[String],
    bodies: &Bodies,
) -> Result<RuntimeConfig, MobileError> {
    let port = controller_port(o)?;
    let secret = fresh_secret()?;
    let mut notes = vec![];
    let mut source = prepare_source(mihomo_yaml, port, &secret, &mut notes)?;
    let host = managed::Host { profile_id, controller_port: port, secret: &secret };
    let mut dropped = vec![];
    let text = serde_yaml::to_string(&source).map_err(|e| MobileError::Invalid(e.to_string()))?;
    let audited = match render_audited(&text, &host, bodies) {
        Ok(a) => a,
        Err(missing @ Reject::Missing(_)) => return Err(missing.into_error(&source)),
        Err(first) => {
            let drop = probe_unsupported(&source);
            if drop.is_empty() {
                return Err(first.into_error(&source));
            }
            for &i in &drop {
                dropped.push(DroppedNode {
                    name: node_field(&source, i, "name"),
                    node_type: node_field(&source, i, "type"),
                    reason: "kernel_unsupported".into(),
                });
            }
            check_protected(&dropped, protected)?;
            strip_nodes(&mut source, &drop)?;
            let text = serde_yaml::to_string(&source).map_err(|e| MobileError::Invalid(e.to_string()))?;
            render_audited(&text, &host, bodies).map_err(|e| e.into_error(&source))?
        }
    };
    // 没被组引用的不支持节点：桌面自己剔除并报告
    for i in dropped_indices(&audited) {
        dropped.push(DroppedNode { name: node_field(&source, i, "name"), node_type: node_field(&source, i, "type"), reason: "kernel_unsupported".into() });
    }
    check_protected(&dropped, protected)?;
    // §27.j：附件（规则集正文）按桌面约定以相对内核工作目录的路径出现在 JSON 里；平台在 zs_start 前写进 home_dir
    let mut files = vec![];
    for (path, bytes) in audited.files() {
        if path.is_empty() || path.starts_with('/') || path.split('/').any(|p| p.is_empty() || p == "." || p == "..") {
            return Err(kernel_unsupported(format!("附件路径不是内核目录下的相对路径：{path}")));
        }
        files.push(KernelFile { relative_path: path.clone(), bytes: bytes.to_vec() });
    }
    let report = audited.report();
    let blocked: Vec<String> = report.impacts.iter().filter(|i| i.blocked).map(|i| format!("{:?} {}", i.code, i.object)).collect();
    if !blocked.is_empty() {
        return Err(kernel_unsupported(format!("策略或目标无法保真：{}", blocked.join("；"))));
    }
    let mut json: Json = serde_json::from_slice(audited.bytes()).map_err(|e| kernel_unsupported(format!("渲染结果不是 JSON：{e}")))?;
    platform_tun(&mut json, o)?;
    check_no_bind_fields(&json)?;
    let text = serde_json::to_string(&json).map_err(|e| MobileError::Invalid(e.to_string()))?;
    notes.extend(
        report
            .diagnostics
            .iter()
            .filter(|d| d.severity != zephyr_kernel::render::Severity::Info)
            .map(|d| format!("{:?} {}: {}", d.kind, d.location, d.message)),
    );
    Ok(RuntimeConfig {
        kernel: KernelKind::Singbox,
        format: ConfigFormat::Json,
        text,
        controller: ControllerEndpoint { unix_path: None, tcp: Some(format!("127.0.0.1:{port}")), secret: Some(secret) },
        dropped,
        notes,
        files,
    })
}

fn check_protected(dropped: &[DroppedNode], protected: &[String]) -> Result<(), MobileError> {
    let lost: Vec<&str> = dropped.iter().map(|d| d.name.as_str()).filter(|n| protected.iter().any(|p| p == n)).collect();
    if lost.is_empty() {
        Ok(())
    } else {
        Err(kernel_unsupported(format!("当前选中的节点 sing-box 不支持：{}", lost.join("、"))))
    }
}

fn s(v: &str) -> Value {
    Value::String(v.into())
}

/// mihomo 运行 YAML → 桌面管线的输入：控制面换成 TCP 回环 + secret（桌面 verify_controller 要求 canonical 里就写好），
/// TUN 关掉（平台 fd 的 tun 入站在渲染后按 §30 补），去掉 §30.e 禁止的绑定字段与 Android 分应用键。
fn prepare_source(mihomo_yaml: &str, port: u16, secret: &str, notes: &mut Vec<String>) -> Result<Value, MobileError> {
    let mut v: Value = serde_yaml::from_str(mihomo_yaml).map_err(|e| MobileError::SubscriptionInvalid(e.to_string()))?;
    let Value::Mapping(m) = &mut v else { return Err(MobileError::SubscriptionInvalid("配置根不是映射".into())) };
    m.remove(s("external-controller-unix"));
    m.insert(s("external-controller"), s(&format!("127.0.0.1:{port}")));
    m.insert(s("secret"), s(secret));
    let mut tun = match m.remove(s("tun")) {
        Some(Value::Mapping(t)) => t,
        _ => Mapping::new(),
    };
    for k in ["include-package", "exclude-package"] {
        if tun.remove(s(k)).is_some() {
            notes.push(format!("tun.{k} 对 sing-box 暂不生效（§27.e ③，分应用在 VpnService 里做）"));
        }
    }
    if tun.get(s("enable")).and_then(Value::as_bool) == Some(true) {
        // 平台 fd 的 TUN（§30）：交给桌面渲染的形状 = 桌面 TUN（auto-route / auto-detect-interface 开，劫持 UDP+TCP 53），
        // 渲染后 platform_tun 把 tun 入站改成平台 fd 用的（sing-tun 拿到 fd 时不建网卡、不碰路由，见 §27.i）。
        tun.remove(s("file-descriptor"));
        tun.insert(s("auto-route"), Value::Bool(true));
        tun.insert(s("auto-detect-interface"), Value::Bool(true));
    }
    m.insert(s("tun"), Value::Mapping(tun));
    if let Some(Value::Mapping(dns)) = m.get_mut(s("dns")) {
        // mihomo 没写 default-nameserver 时用内置的 4 个 IP 并发解析 DoH / DoT 上游的域名；桌面 sing-box 渲染器要求显式写、且只能一个
        // （不静默退化成列表第一个）。移动端设置里没有这一项，这里显式补 mihomo 内置默认里的 223.5.5.5，只用于解析 DNS 上游自身的域名。
        if dns.get(s("enable")).and_then(Value::as_bool) == Some(true) && dns.get(s("default-nameserver")).is_none_or(Value::is_null) {
            dns.insert(s("default-nameserver"), Value::Sequence(vec![s(BOOTSTRAP_DNS)]));
            notes.push(format!("dns.default-nameserver 未设置：sing-box 用 {BOOTSTRAP_DNS} 解析 DNS 上游域名"));
        }
    }
    for k in ["interface-name", "routing-mark"] {
        if m.remove(s(k)).is_some() {
            notes.push(format!("{k} 已去掉（sing-box 出站由平台 protect，§30.e）"));
        }
    }
    if let Some(Value::Sequence(ps)) = m.get_mut(s("proxies")) {
        let mut n = 0;
        for p in ps.iter_mut() {
            if let Value::Mapping(p) = p {
                for k in ["interface-name", "routing-mark"] {
                    n += usize::from(p.remove(s(k)).is_some());
                }
            }
        }
        if n > 0 {
            notes.push(format!("节点的 interface-name / routing-mark 已去掉 {n} 处（§30.e）"));
        }
    }
    Ok(v)
}

/// §30：有平台 fd 时加 tun 入站（sing-box 经 PlatformInterface.OpenInterface 用 zs_start 的 fd，不建网卡、不改路由）。
/// 平台 VpnService / NEPacketTunnel 配的 TUN 地址（Android `TunBridge`：198.18.0.1/30，开 IPv6 时再加 fdfe:dcba:9876::1/126）。
/// §30.c：tun 入站的 address 须与平台 Builder 一致（sing-box 用它识别本机地址）。
pub const TUN_INET4: &str = "198.18.0.1/30";
pub const TUN_INET6: &str = "fdfe:dcba:9876::1/126";

fn platform_tun(json: &mut Json, o: &crate::runtime_config::RuntimeOptions) -> Result<(), MobileError> {
    let inbounds = json.get_mut("inbounds").and_then(Json::as_array_mut);
    let Some(inbounds) = inbounds else {
        return if o.tun.file_descriptor.is_some() { Err(kernel_unsupported("渲染结果没有 tun 入站")) } else { Ok(()) };
    };
    let tuns: Vec<usize> = inbounds.iter().enumerate().filter(|(_, x)| x.get("type").and_then(Json::as_str) == Some("tun")).map(|(i, _)| i).collect();
    match (o.tun.file_descriptor, tuns.as_slice()) {
        (None, []) => Ok(()),
        (None, _) => Err(kernel_unsupported("没有 TUN fd 却渲染出了 tun 入站")),
        (Some(_), [i]) => {
            let Some(t) = inbounds[*i].as_object_mut() else { return Err(kernel_unsupported("tun 入站不是对象")) };
            // 网卡名由 fd 决定（TUNGETIFF），分应用只在平台 Builder 里做（§30.c：出现这些键 OpenInterface 直接失败）
            for k in [
                "interface_name",
                "include_uid",
                "include_uid_range",
                "exclude_uid",
                "exclude_uid_range",
                "include_android_user",
                "include_package",
                "exclude_package",
            ] {
                t.remove(k);
            }
            let mut address = vec![Json::from(TUN_INET4)];
            if o.tun.ipv6 {
                address.push(Json::from(TUN_INET6));
            }
            t.insert("address".into(), Json::Array(address));
            Ok(())
        }
        (Some(_), _) => Err(kernel_unsupported(format!("渲染结果有 {} 个 tun 入站，应恰好一个", tuns.len()))),
    }
}

/// §30.e：出站写了这些字段就不经平台 protect（回环 / 泄漏），一律不允许出现在交给平台的配置里。
fn check_no_bind_fields(json: &Json) -> Result<(), MobileError> {
    const BIND: [&str; 5] = ["bind_interface", "inet4_bind_address", "inet6_bind_address", "netns", "routing_mark"];
    for key in ["outbounds", "endpoints"] {
        for o in json.get(key).and_then(Json::as_array).into_iter().flatten() {
            if let Some(k) = BIND.iter().find(|k| o.get(**k).is_some()) {
                return Err(kernel_unsupported(format!("出站 {} 带 {k}（§30.e 不允许）", o.get("tag").and_then(Json::as_str).unwrap_or("?"))));
            }
        }
    }
    for k in ["default_interface", "default_mark"] {
        if json.pointer(&format!("/route/{k}")).is_some() {
            return Err(kernel_unsupported(format!("route.{k}（§30.e 不允许）")));
        }
    }
    Ok(())
}

#[cfg(test)]
pub(crate) mod tests {
    use super::*;
    use crate::runtime_config::*;

    pub(crate) fn opts(fd: Option<i32>) -> RuntimeOptions {
        RuntimeOptions {
            // sing-box 只能有一个 DNS 上游（见 multiple_nameservers_are_unsupported）
            dns: DnsConfig { fake_ip: true, nameservers: vec!["https://dns.alidns.com/dns-query".into()], fallback: vec![], ipv6: false },
            tun: TunConfig { stack: TunStackKind::Gvisor, mtu: 9000, ipv6: false, strict_route: true, file_descriptor: fd },
            mode: ProxyMode::Rule,
            controller_socket: "/data/zm.sock".into(),
            find_process: false,
            log_level: "warning".into(),
            local_proxy: None,
            kernel_home: None,
            webrtc_leak_protection: false,
            kernel: Some(KernelKind::Singbox),
            controller_port: None,
        }
    }

    /// ss + vmess，select / url-test 组；snell 是 sing-box 跑不了的节点（由桌面 submorph 判定）。
    pub(crate) const SUB: &str = "proxies:\n  - {name: ss1, type: ss, server: ss.example.com, port: 8388, cipher: aes-128-gcm, password: pw, udp: true}\n  - {name: vm1, type: vmess, server: vm.example.com, port: 443, uuid: 5a1f0c7e-8d3b-4c2a-9f6e-1b2c3d4e5f60, alterId: 0, cipher: auto, tls: true, udp: true}\n  - {name: odd, type: snell, server: sn.example.com, port: 443, psk: k, version: 3}\nproxy-groups:\n  - {name: PROXY, type: select, proxies: [AUTO, ss1, vm1, odd]}\n  - {name: AUTO, type: url-test, proxies: [ss1, vm1], url: 'https://www.gstatic.com/generate_204', interval: 300}\nrules:\n  - DOMAIN-SUFFIX,google.com,PROXY\n  - MATCH,PROXY\n";

    fn yaml(sub: &str, o: &RuntimeOptions) -> String {
        build_runtime_config(&crate::subs::normalize_body(sub).unwrap(), o).unwrap()
    }

    fn json(r: &RuntimeConfig) -> Json {
        serde_json::from_str(&r.text).expect("合法 JSON")
    }

    fn tags(j: &Json) -> Vec<String> {
        j["outbounds"].as_array().unwrap().iter().filter_map(|o| o["tag"].as_str().map(String::from)).collect()
    }

    fn err(r: Result<RuntimeConfig, MobileError>) -> String {
        match r {
            Ok(_) => panic!("应失败"),
            Err(e) => e.to_string(),
        }
    }

    #[test]
    fn renders_json_with_loopback_controller_and_fresh_secret() {
        let o = opts(None);
        let y = yaml(SUB, &o);
        let a = render(&y, "sub-1", &o, &[], &Bodies::new()).unwrap();
        let b = render(&y, "sub-1", &o, &[], &Bodies::new()).unwrap();
        assert_eq!((a.kernel, a.format), (KernelKind::Singbox, ConfigFormat::Json));
        let j = json(&a);
        assert_eq!(j["experimental"]["clash_api"]["external_controller"].as_str(), Some("127.0.0.1:19190"));
        let secret = j["experimental"]["clash_api"]["secret"].as_str().unwrap();
        assert_eq!(secret.len(), 32);
        assert_eq!(a.controller, ControllerEndpoint { unix_path: None, tcp: Some("127.0.0.1:19190".into()), secret: Some(secret.into()) });
        assert_ne!(a.controller.secret, b.controller.secret, "每次随机");
        assert_eq!(json(&b)["experimental"]["clash_api"]["secret"].as_str(), b.controller.secret.as_deref());
        let t = tags(&j);
        for n in ["ss1", "vm1", "PROXY", "AUTO", "GLOBAL"] {
            assert!(t.iter().any(|x| x == n), "{n} 应在 outbounds：{t:?}");
        }
        assert!(!t.iter().any(|x| x == "odd"));
        let proxy = j["outbounds"].as_array().unwrap().iter().find(|o| o["tag"] == "PROXY").unwrap();
        assert_eq!(proxy["type"], "selector");
        assert!(!proxy["outbounds"].as_array().unwrap().iter().any(|m| m == "odd"), "组里去掉了不支持的成员");
        assert_eq!(j["outbounds"].as_array().unwrap().iter().find(|o| o["tag"] == "AUTO").unwrap()["type"], "urltest");
        assert_eq!(a.dropped, vec![DroppedNode { name: "odd".into(), node_type: "snell".into(), reason: "kernel_unsupported".into() }]);
        assert!(j.get("inbounds").is_none_or(|i| i.as_array().unwrap().is_empty()), "没有 fd、没有本地代理：无入站");
        assert!(!a.text.contains("sn.example.com"));
    }

    #[test]
    fn controller_port_is_configurable_and_zero_is_rejected() {
        let mut o = opts(None);
        o.controller_port = Some(23456);
        let y = yaml(SUB, &o);
        let r = render(&y, "s", &o, &[], &Bodies::new()).unwrap();
        assert_eq!(json(&r)["experimental"]["clash_api"]["external_controller"].as_str(), Some("127.0.0.1:23456"));
        for bad in [0, -1, 65536] {
            o.controller_port = Some(bad);
            let e = render(&y, "s", &o, &[], &Bodies::new()).expect_err("拒绝");
            assert!(matches!(e, MobileError::Invalid(ref m) if m.contains("controllerPort")), "{e}");
        }
    }

    #[test]
    fn group_left_empty_or_selected_node_dropped_is_unsupported() {
        let o = opts(None);
        let only = SUB.replace("  - {name: AUTO, type: url-test", "  - {name: SNELL, type: select, proxies: [odd]}\n  - {name: AUTO, type: url-test");
        let e = err(render(&yaml(&only, &o), "s", &o, &[], &Bodies::new()));
        assert!(e.contains("kernel_unsupported") && e.contains("SNELL"), "{e}");
        let e = err(render(&yaml(SUB, &o), "s", &o, &["odd".into()], &Bodies::new()));
        assert!(e.contains("kernel_unsupported") && e.contains("odd"), "{e}");
    }

    #[test]
    fn platform_tun_inbound_matches_vpn_builder() {
        let mut o = opts(Some(7));
        let j = json(&render(&yaml(SUB, &o), "s", &o, &[], &Bodies::new()).unwrap());
        let ins = j["inbounds"].as_array().unwrap();
        let tun: Vec<&Json> = ins.iter().filter(|i| i["type"] == "tun").collect();
        assert_eq!(tun.len(), 1);
        assert_eq!(tun[0]["address"], serde_json::json!([TUN_INET4]));
        assert_eq!(tun[0]["stack"], "gvisor");
        assert_eq!(tun[0]["mtu"], 9000);
        assert!(tun[0].get("interface_name").is_none() && tun[0].get("include_package").is_none());
        let rules = j["route"]["rules"].as_array().unwrap();
        assert!(rules.iter().any(|r| r["action"] == "hijack-dns"), "劫持 53：{rules:?}");
        o.tun.ipv6 = true;
        let j = json(&render(&yaml(SUB, &o), "s", &o, &[], &Bodies::new()).unwrap());
        assert_eq!(j["inbounds"].as_array().unwrap().iter().find(|i| i["type"] == "tun").unwrap()["address"], serde_json::json!([TUN_INET4, TUN_INET6]));
    }

    #[test]
    fn local_proxy_is_a_loopback_mixed_inbound() {
        let mut o = opts(None);
        o.local_proxy = Some(LocalProxy { port: 7890, auth: None });
        let j = json(&render(&yaml(SUB, &o), "s", &o, &[], &Bodies::new()).unwrap());
        let mixed: Vec<&Json> = j["inbounds"].as_array().unwrap().iter().filter(|i| i["type"] == "mixed").collect();
        assert_eq!(mixed.len(), 1, "{j}");
        assert_eq!(mixed[0]["listen"], "127.0.0.1");
        assert_eq!(mixed[0]["listen_port"], 7890);
    }

    #[test]
    fn bind_fields_and_per_app_keys_are_removed_with_notes() {
        let sub = SUB.replace("password: pw, udp: true}", "password: pw, udp: true, interface-name: wlan0}") + "interface-name: rmnet0\n";
        let o = opts(None);
        let r = render(&yaml(&sub, &o), "s", &o, &[], &Bodies::new()).unwrap();
        assert!(!r.text.contains("bind_interface") && !r.text.contains("wlan0") && !r.text.contains("rmnet0"));
        assert!(r.notes.iter().any(|n| n.contains("interface-name")), "{:?}", r.notes);
    }

    #[test]
    fn unsupported_inputs_fail_with_reason() {
        let mut o = opts(None);
        o.dns.nameservers.push("https://doh.pub/dns-query".into());
        let e = err(render(&yaml(SUB, &o), "s", &o, &[], &Bodies::new()));
        assert!(e.contains("kernel_unsupported") && e.contains("DNS"), "{e}");
        let o = opts(None);
        let geo = SUB.replace("  - MATCH,PROXY", "  - GEOIP,CN,DIRECT\n  - MATCH,PROXY");
        let e = err(render(&yaml(&geo, &o), "s", &o, &[], &Bodies::new()));
        assert!(e.contains("kernel_unsupported") && e.contains("singboxResources") && e.contains("rule-set:"), "{e}");
        let prov = SUB
            .replace("proxy-groups:\n", "proxy-providers:\n  p1: {type: http, url: 'https://p.example/sub', interval: 3600}\nproxy-groups:\n")
            .replace("[AUTO, ss1, vm1, odd]", "[AUTO, ss1, vm1, odd], use: [p1]");
        let e = err(render(&yaml(&prov, &o), "s", &o, &[], &Bodies::new()));
        assert!(e.contains("kernel_unsupported") && e.contains("proxy-provider:") && !e.contains("p.example"), "{e}");
        let file = prov.replace("p1: {type: http, url: 'https://p.example/sub', interval: 3600}", "p1: {type: file, path: ./p1.yaml}");
        let e = err(render(&yaml(&file, &o), "s", &o, &[], &Bodies::new()));
        assert!(e.contains("kernel_unsupported") && e.contains("type: file"), "{e}");
    }

    #[test]
    fn mirrors_only_public_rule_repos() {
        assert_eq!(
            mirror_url("https://raw.githubusercontent.com/SagerNet/sing-geosite/rule-set/geosite-cn.srs").as_deref(),
            Some("https://testingcf.jsdelivr.net/gh/SagerNet/sing-geosite@rule-set/geosite-cn.srs")
        );
        assert_eq!(
            mirror_url("https://raw.githubusercontent.com/MetaCubeX/meta-rules-dat/refs/heads/sing/geo/geosite/cn.srs").as_deref(),
            Some("https://testingcf.jsdelivr.net/gh/MetaCubeX/meta-rules-dat@sing/geo/geosite/cn.srs")
        );
        for url in [
            "https://raw.githubusercontent.com/someone/private/main/list.srs",
            "https://raw.githubusercontent.com/SagerNet/sing-geoip/rule-set/geoip-cn.srs?token=x",
            "https://example.com/SagerNet/sing-geoip/rule-set/geoip-cn.srs",
        ] {
            assert_eq!(mirror_url(url), None, "{url}");
        }
    }

    #[test]
    fn version_and_tags_match_the_merged_build() {
        let root = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("..");
        let m = std::fs::read_to_string(root.join("mihomo-mobile/kernels/singbox.mod")).unwrap();
        let line = m.lines().find(|l| l.trim_start().starts_with("github.com/sagernet/sing-box ")).expect("singbox.mod 有 sing-box");
        assert_eq!(line.split_whitespace().nth(1), Some(SINGBOX_VERSION), "SINGBOX_VERSION 与 mihomo-mobile/kernels/singbox.mod 不一致");
        let sh = std::fs::read_to_string(root.join("tools/build-mihomo.sh")).unwrap();
        let get = |k: &str| sh.lines().find_map(|l| l.strip_prefix(&format!("{k}=\""))).map(|v| v.trim_end_matches('"').to_string()).unwrap();
        let tags = format!("{},{}", get("TAGS"), get("SB_TAGS"));
        let tags: Vec<&str> = tags.split(',').collect();
        let known = [
            ("with_clash_api", Feature::ClashApi),
            ("with_naive_outbound", Feature::NaiveOutbound),
            ("with_quic", Feature::Quic),
            ("with_wireguard", Feature::WireGuard),
            ("with_utls", Feature::Utls),
            ("with_gvisor", Feature::Gvisor),
        ];
        let expect: Vec<Feature> = known.iter().filter(|(t, _)| tags.contains(t)).map(|(_, f)| *f).collect();
        assert_eq!(ADVERTISED, expect.as_slice(), "ADVERTISED 与 tools/build-mihomo.sh 的 tags 不一致");
    }
}
