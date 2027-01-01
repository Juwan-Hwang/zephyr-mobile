//! sing-box 运行配置（契约 §27.e / §27.i）：mihomo 运行 YAML → 桌面 zephyr-kernel managed 管线 → JSON。

use super::{kernel_unsupported, ConfigFormat, ControllerEndpoint, DroppedNode, KernelKind, RuntimeConfig, DEFAULT_CONTROLLER_PORT};
use crate::error::MobileError;
use serde_json::Value as Json;
use serde_yaml::{Mapping, Value};
use std::collections::BTreeMap;
use std::sync::OnceLock;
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
        let audited = render_audited(&src, &host).unwrap_or_else(|e| panic!("桌面 sing-box 管线拒绝最小配置：{}", e.into_error()));
        audited.static_caps()
    })
}

/// 32 位字母数字（桌面 `valid_secret`：恰好 32 个 ASCII 字母数字）= 16 字节随机数的 hex。
pub(crate) fn fresh_secret() -> Result<String, MobileError> {
    let mut b = [0u8; 16];
    getrandom::fill(&mut b).map_err(|e| MobileError::Io(format!("secret 随机数：{e}")))?;
    Ok(b.iter().map(|x| format!("{x:02x}")).collect())
}

/// 桌面管线拒绝的原因（保留原始类型，便于决定是否先剔除不支持的节点再试）。
enum Reject {
    Providers(usize),
    RuleSets(usize),
    Collect(managed::TranslationIssue),
    Bind(String),
    Prepare(managed::PrepareIssue),
    Audit(managed::AuditIssue),
}

impl Reject {
    fn into_error(self) -> MobileError {
        use managed::{PrepareIssue as P, TranslationIssue as T};
        kernel_unsupported(match self {
            Reject::Providers(n) => format!("proxy-providers 需要联网拉取（{n} 个）；core 渲染 sing-box 配置时不联网，当前不支持"),
            Reject::RuleSets(n) => format!("规则集需要联网拉取（{n} 个，来自 RULE-SET / GEOSITE / GEOIP 规则）；core 渲染 sing-box 配置时不联网，当前不支持"),
            Reject::Collect(e) => format!("订阅无法转换（{e:?}）"),
            Reject::Bind(e) => e,
            Reject::Prepare(P::Translate(T::MissingFeature(f))) => format!("需要本构建没有的 sing-box 功能 {f:?}"),
            Reject::Prepare(P::Translate(T::AmbiguousName | T::AmbiguousMember(_))) => "节点 / 策略组重名".into(),
            Reject::Prepare(P::Translate(T::DnsEnhancedMode)) => "dns.enhanced-mode 无法转换".into(),
            Reject::Prepare(e) => format!("渲染失败（{e:?}）"),
            Reject::Audit(managed::AuditIssue::Dns(ImpactCode::ResolverRedundancyLost)) => {
                "DNS 上游有多个（mihomo 并发查询，sing-box 不能；桌面渲染器不静默只用第一个）：设置里 DNS 只保留一个服务器后可用 sing-box".into()
            }
            Reject::Audit(managed::AuditIssue::Path(managed::PathIssue::Group(i, code))) => format!("第 {} 个策略组渲染后无法保真（{code:?}）", i + 1),
            Reject::Audit(e) => format!("渲染结果无法保真（{e:?}）"),
        })
    }
}

/// 走桌面 managed 管线。core 不联网：provider / 规则集的请求非空即拒绝（不自动回落 mihomo）。
fn render_audited(source: &str, host: &managed::Host<'_>) -> Result<managed::AuditedConfig, Reject> {
    let plan = managed::ProviderPlan::collect(source, host.profile_id, SCOPE).map_err(Reject::Collect)?;
    if !plan.requests().is_empty() {
        return Err(Reject::Providers(plan.requests().len()));
    }
    let providers = plan.bind(BTreeMap::new()).map_err(|e| Reject::Bind(format!("proxy-providers（{e:?}）")))?;
    let pending = managed::prepare(source, build(), providers, managed::NativeTrust::Unconfirmed, host, None, SCOPE).map_err(Reject::Prepare)?;
    if !pending.requests().is_empty() {
        return Err(Reject::RuleSets(pending.requests().len()));
    }
    let bound = pending.bind(BTreeMap::new()).map_err(|e| Reject::Bind(format!("规则集（{e:?}）")))?;
    bound.finish(&[]).map_err(Reject::Audit)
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
    match render_audited(&text, &host) {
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

/// 输入：`runtime_config` 产出的 mihomo 运行 YAML（场景 / 覆写 / DNS / 脚本覆写都已在里面）。
/// `protected`：当前场景选中节点 + 全局节点的成员名，被剔除即整份失败（§27.e ②）。
pub(crate) fn render(
    mihomo_yaml: &str,
    profile_id: &str,
    o: &crate::runtime_config::RuntimeOptions,
    protected: &[String],
) -> Result<RuntimeConfig, MobileError> {
    let port = match o.controller_port {
        None => DEFAULT_CONTROLLER_PORT,
        Some(p) if (1..=65535).contains(&p) => p as u16,
        Some(p) => return Err(MobileError::Invalid(format!("controllerPort 必须在 1..65535（平台要事先知道端口，不能是 0）：{p}"))),
    };
    let secret = fresh_secret()?;
    let mut notes = vec![];
    let mut source = prepare_source(mihomo_yaml, port, &secret, &mut notes)?;
    let host = managed::Host { profile_id, controller_port: port, secret: &secret };
    let mut dropped = vec![];
    let text = serde_yaml::to_string(&source).map_err(|e| MobileError::Invalid(e.to_string()))?;
    let audited = match render_audited(&text, &host) {
        Ok(a) => a,
        Err(first) => {
            let drop = probe_unsupported(&source);
            if drop.is_empty() {
                return Err(first.into_error());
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
            render_audited(&text, &host).map_err(Reject::into_error)?
        }
    };
    // 没被组引用的不支持节点：桌面自己剔除并报告
    for i in dropped_indices(&audited) {
        dropped.push(DroppedNode { name: node_field(&source, i, "name"), node_type: node_field(&source, i, "type"), reason: "kernel_unsupported".into() });
    }
    check_protected(&dropped, protected)?;
    if !audited.files().is_empty() {
        // 桌面把附件写进内核 home、JSON 里用相对路径引用；core 不联网，正常到不了这里
        return Err(kernel_unsupported(format!("渲染结果带 {} 个附件文件，移动端要求自包含配置", audited.files().len())));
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
        let a = render(&y, "sub-1", &o, &[]).unwrap();
        let b = render(&y, "sub-1", &o, &[]).unwrap();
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
        let r = render(&y, "s", &o, &[]).unwrap();
        assert_eq!(json(&r)["experimental"]["clash_api"]["external_controller"].as_str(), Some("127.0.0.1:23456"));
        for bad in [0, -1, 65536] {
            o.controller_port = Some(bad);
            let e = render(&y, "s", &o, &[]).expect_err("拒绝");
            assert!(matches!(e, MobileError::Invalid(ref m) if m.contains("controllerPort")), "{e}");
        }
    }

    #[test]
    fn group_left_empty_or_selected_node_dropped_is_unsupported() {
        let o = opts(None);
        let only = SUB.replace("  - {name: AUTO, type: url-test", "  - {name: SNELL, type: select, proxies: [odd]}\n  - {name: AUTO, type: url-test");
        let e = err(render(&yaml(&only, &o), "s", &o, &[]));
        assert!(e.contains("kernel_unsupported") && e.contains("SNELL"), "{e}");
        let e = err(render(&yaml(SUB, &o), "s", &o, &["odd".into()]));
        assert!(e.contains("kernel_unsupported") && e.contains("odd"), "{e}");
    }

    #[test]
    fn platform_tun_inbound_matches_vpn_builder() {
        let mut o = opts(Some(7));
        let j = json(&render(&yaml(SUB, &o), "s", &o, &[]).unwrap());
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
        let j = json(&render(&yaml(SUB, &o), "s", &o, &[]).unwrap());
        assert_eq!(j["inbounds"].as_array().unwrap().iter().find(|i| i["type"] == "tun").unwrap()["address"], serde_json::json!([TUN_INET4, TUN_INET6]));
    }

    #[test]
    fn local_proxy_is_a_loopback_mixed_inbound() {
        let mut o = opts(None);
        o.local_proxy = Some(LocalProxy { port: 7890, auth: None });
        let j = json(&render(&yaml(SUB, &o), "s", &o, &[]).unwrap());
        let mixed: Vec<&Json> = j["inbounds"].as_array().unwrap().iter().filter(|i| i["type"] == "mixed").collect();
        assert_eq!(mixed.len(), 1, "{j}");
        assert_eq!(mixed[0]["listen"], "127.0.0.1");
        assert_eq!(mixed[0]["listen_port"], 7890);
    }

    #[test]
    fn bind_fields_and_per_app_keys_are_removed_with_notes() {
        let sub = SUB.replace("password: pw, udp: true}", "password: pw, udp: true, interface-name: wlan0}") + "interface-name: rmnet0\n";
        let o = opts(None);
        let r = render(&yaml(&sub, &o), "s", &o, &[]).unwrap();
        assert!(!r.text.contains("bind_interface") && !r.text.contains("wlan0") && !r.text.contains("rmnet0"));
        assert!(r.notes.iter().any(|n| n.contains("interface-name")), "{:?}", r.notes);
    }

    #[test]
    fn unsupported_inputs_fail_with_reason() {
        let mut o = opts(None);
        o.dns.nameservers.push("https://doh.pub/dns-query".into());
        let e = err(render(&yaml(SUB, &o), "s", &o, &[]));
        assert!(e.contains("kernel_unsupported") && e.contains("DNS"), "{e}");
        let o = opts(None);
        let geo = SUB.replace("  - MATCH,PROXY", "  - GEOIP,CN,DIRECT\n  - MATCH,PROXY");
        let e = err(render(&yaml(&geo, &o), "s", &o, &[]));
        assert!(e.contains("kernel_unsupported") && e.contains("规则集"), "{e}");
        let prov = SUB
            .replace("proxy-groups:\n", "proxy-providers:\n  p1: {type: http, url: 'https://p.example/sub', interval: 3600}\nproxy-groups:\n")
            .replace("[AUTO, ss1, vm1, odd]", "[AUTO, ss1, vm1, odd], use: [p1]");
        let e = err(render(&yaml(&prov, &o), "s", &o, &[]));
        assert!(e.contains("kernel_unsupported") && e.contains("proxy-providers"), "{e}");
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
