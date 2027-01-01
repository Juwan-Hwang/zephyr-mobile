//! 生成交给嵌入式 mihomo 的运行时配置。
//!
//! 复用桌面端：`merge_yaml`（覆盖层合并）、`restore_security_settings`（钉死控制面、清掉
//! unix/pipe/TLS/CORS/DoH/外部 UI 等不受管入口）、`quote_short_id_values`（订阅正文入库时已做）。
//! 移动端特有（桌面端没有）：控制面只走 App 私有目录下的 unix socket，不开 TCP 端口；
//! TUN 由系统 VPN 框架提供 fd（Android VpnService / iOS NEPacketTunnelProvider）；内存相关的保守默认值。

use crate::error::MobileError;
use serde_yaml::{Mapping, Value};
use zephyr_core::config::merge::{copy_inherited_mappings, merge_yaml, null_out_inherited, restore_security_settings, SecuritySettings};
use zephyr_core::config::sanitizer::merged_mapping_get;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[cfg_attr(feature = "uniffi", derive(uniffi::Enum))]
pub enum TunStackKind {
    System,
    Gvisor,
    Mixed,
}

#[derive(Debug, Clone, PartialEq)]
#[cfg_attr(feature = "uniffi", derive(uniffi::Record))]
pub struct DnsConfig {
    pub fake_ip: bool,
    pub nameservers: Vec<String>,
    pub fallback: Vec<String>,
    pub ipv6: bool,
}

#[derive(Debug, Clone, PartialEq)]
#[cfg_attr(feature = "uniffi", derive(uniffi::Record))]
pub struct TunConfig {
    pub stack: TunStackKind,
    pub mtu: i32,
    pub ipv6: bool,
    pub strict_route: bool,
    /// 系统 VPN 框架交来的 TUN fd；None = 不开 TUN（仅本地代理，调试用）
    pub file_descriptor: Option<i32>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[cfg_attr(feature = "uniffi", derive(uniffi::Enum))]
pub enum ProxyMode {
    Rule,
    Global,
    Direct,
}

#[derive(Debug, Clone)]
#[cfg_attr(feature = "uniffi", derive(uniffi::Record))]
pub struct RuntimeOptions {
    pub dns: DnsConfig,
    pub tun: TunConfig,
    pub mode: ProxyMode,
    /// external-controller-unix 路径（App Group / 私有目录内）
    pub controller_socket: String,
    /// iOS 扩展里关掉进程识别（系统不给），Android 可开
    pub find_process: bool,
    /// mihomo `log-level`：debug / info / warning / error / silent（不区分大小写）；其他值按 info（契约 §16.h）
    pub log_level: String,
    /// 本地代理（设置 → 本地代理端口）：只监听 127.0.0.1 的 mixed 端口；None = 关（默认）。
    #[cfg_attr(feature = "uniffi", uniffi(default = None))]
    pub local_proxy: Option<LocalProxy>,
    /// mihomo 内核目录（`zm_start` 的 home_dir）。可选：给了且里面有非空 `GeoSite.dat` 时，DNS 分流防泄漏（§25）
    /// 用 `geosite:cn` / `geosite:private`；None 或没有该文件 → 用后缀策略（订阅本身已用 geosite 时除外）。
    #[cfg_attr(feature = "uniffi", uniffi(default = None))]
    pub kernel_home: Option<String>,
    /// WebRTC 防泄漏（§28，桌面设置 `webrtc_leak_protection`，默认关）：开 = `rules` 最前面插入
    /// STUN UDP 3478 / 19302 走代理目标的规则，规则模式下网页 WebRTC 拿不到直连出口 IP。
    #[cfg_attr(feature = "uniffi", uniffi(default = false))]
    pub webrtc_leak_protection: bool,
    /// 内核（§27.e / §27.i）：`runtimeConfigFor` 按它产出 mihomo YAML 或 sing-box JSON；旧接口 `runtimeConfig` 只接受 mihomo。
    /// None = mihomo（UniFFI 过程宏不支持枚举字面量默认值，所以是可选字段；平台旧调用照常编译）。
    #[cfg_attr(feature = "uniffi", uniffi(default = None))]
    pub kernel: Option<crate::kernel::KernelKind>,
    /// sing-box clash_api 的回环 TCP 端口（§27.d）：None = 19190；0 / 越界被拒。mihomo 不用。
    #[cfg_attr(feature = "uniffi", uniffi(default = None))]
    pub controller_port: Option<i32>,
}

#[derive(Debug, Clone, PartialEq)]
#[cfg_attr(feature = "uniffi", derive(uniffi::Record))]
pub struct LocalProxy {
    pub port: u16,
    /// "user:pass"；None = 不鉴权（仍只绑回环地址）
    pub auth: Option<String>,
}

/// 地理数据下载镜像（jsDelivr 的 testingcf 节点，MetaCubeX/meta-rules-dat 上游 README 列出的国内可达镜像）。
/// 订阅没写 `geox-url` 的键时补这个，代替 mihomo 默认的 GitHub Release（大陆在 VPN 起来前常连不上）。
/// 内核启动前缺地理数据才会用到，且 mihomo-mobile 有界下载（默认 15 秒）；推荐做法仍是随安装包分发（docs/geodata.md）。
pub const GEOX_MIRROR: &str = "https://testingcf.jsdelivr.net/gh/MetaCubeX/meta-rules-dat@release";

/// 契约 v0.10 及以前的默认 DNS fallback。大陆直连不可达（mihomo 直连拨号 fallback，非 CN 结果要等它超时），
/// v0.11 起默认改为空；已存设置恰好等于这个旧默认时按空处理（§23.a），平台不必各自迁移。
pub const LEGACY_DEFAULT_FALLBACK: &[&str] = &["https://1.1.1.1/dns-query"];

/// 生效的 fallback：恰好等于旧默认 → 空。
pub fn effective_fallback(v: &[String]) -> &[String] {
    if v.len() == LEGACY_DEFAULT_FALLBACK.len() && v.iter().zip(LEGACY_DEFAULT_FALLBACK).all(|(a, b)| a.trim() == *b) {
        &[]
    } else {
        v
    }
}

/// Android 上 PROCESS-NAME / PROCESS-PATH 拿不到进程信息（SELinux 拒 NETLINK_INET_DIAG 与 /proc/net，
/// 且未配 include/exclude-package 时不读包列表，§21），strict 只会让每条连接白白查一次。核心在 Android 上一律 off（§23.b）。
fn find_process_mode(requested: bool) -> &'static str {
    if requested && !cfg!(target_os = "android") {
        "strict"
    } else {
        "off"
    }
}

/// 订阅里被运行配置原样保留、且会影响解析或直连目的地的键（§23.c）。平台在 start / reload 时打一行 info 日志，便于排障。
/// 只列键名和开关，不输出取值（可能含内网地址）。
pub fn retained_subscription_keys(subscription_yaml: &str) -> Vec<String> {
    let Ok(Value::Mapping(m)) = serde_yaml::from_str::<Value>(subscription_yaml) else { return vec![] };
    let mut out = vec![];
    if let Some(Value::Mapping(dns)) = m.get(s("dns")) {
        for k in [
            "default-nameserver",
            "direct-nameserver",
            "direct-nameserver-follow-policy",
            "nameserver-policy",
            "proxy-server-nameserver",
            "fallback-filter",
            "respect-rules",
            "fake-ip-filter",
            "use-hosts",
            "use-system-hosts",
        ] {
            if dns.get(s(k)).is_some_and(|v| !v.is_null()) {
                out.push(format!("dns.{k}"));
            }
        }
    }
    if m.get(s("hosts")).is_some_and(|v| !v.is_null()) {
        out.push("hosts".into());
    }
    if let Some(Value::Mapping(sn)) = m.get(s("sniffer")) {
        let enabled = sn.get(s("enable")).and_then(|v| v.as_bool()).unwrap_or(false);
        out.push(format!("sniffer(enable={enabled})"));
        if enabled {
            let mut over = sn.get(s("override-destination")).and_then(|v| v.as_bool()).unwrap_or(false);
            if let Some(Value::Mapping(sniff)) = sn.get(s("sniff")) {
                for (proto, cfg) in sniff {
                    let o = cfg.get("override-destination").and_then(|v| v.as_bool()).unwrap_or(over);
                    if o {
                        out.push(format!("sniffer.{}.override-destination", proto.as_str().unwrap_or("?")));
                    }
                }
                over = false;
            }
            if over {
                out.push("sniffer.override-destination".into());
            }
        }
    }
    out
}

fn s(v: &str) -> Value {
    Value::String(v.into())
}

/// mihomo 认得的日志级别（小写）；未知值 → None。
pub fn mihomo_log_level(level: &str) -> Option<&'static str> {
    const LEVELS: [&str; 5] = ["debug", "info", "warning", "error", "silent"];
    let l = level.trim();
    LEVELS.into_iter().find(|x| x.eq_ignore_ascii_case(l))
}

fn overlay(o: &RuntimeOptions) -> Value {
    let mut m = Mapping::new();
    m.insert(
        s("mode"),
        s(match o.mode {
            ProxyMode::Rule => "rule",
            ProxyMode::Global => "global",
            ProxyMode::Direct => "direct",
        }),
    );
    // 未知级别不交给 mihomo（会整份配置加载失败），按契约默认 info
    m.insert(s("log-level"), s(mihomo_log_level(&o.log_level).unwrap_or("info")));
    m.insert(s("ipv6"), Value::Bool(o.dns.ipv6 || o.tun.ipv6));
    m.insert(s("allow-lan"), Value::Bool(false));
    m.insert(s("unified-delay"), Value::Bool(true));
    m.insert(s("tcp-concurrent"), Value::Bool(true));
    m.insert(s("find-process-mode"), s(find_process_mode(o.find_process)));
    // 本地监听端口全部关掉：流量只从 TUN 进
    for k in ["port", "socks-port", "mixed-port", "redir-port", "tproxy-port"] {
        m.insert(s(k), Value::Null);
    }
    let mut profile = Mapping::new();
    if let Some(lp) = o.local_proxy.as_ref().filter(|lp| lp.port >= 1024) {
        m.insert(s("mixed-port"), Value::Number(lp.port.into()));
        m.insert(s("bind-address"), s("127.0.0.1"));
        m.insert(
            s("authentication"),
            match &lp.auth {
                Some(a) if a.contains(':') => Value::Sequence(vec![s(a)]),
                _ => Value::Null,
            },
        );
    }
    profile.insert(s("store-selected"), Value::Bool(true));
    profile.insert(s("store-fake-ip"), Value::Bool(o.dns.fake_ip));
    m.insert(s("profile"), Value::Mapping(profile));

    let list = |v: &[String]| Value::Sequence(v.iter().map(|x| s(x)).collect());
    let mut dns = Mapping::new();
    dns.insert(s("enable"), Value::Bool(true));
    dns.insert(s("ipv6"), Value::Bool(o.dns.ipv6));
    dns.insert(s("enhanced-mode"), s(if o.dns.fake_ip { "fake-ip" } else { "redir-host" }));
    if o.dns.fake_ip {
        dns.insert(s("fake-ip-range"), s("198.18.0.1/16"));
    }
    dns.insert(s("nameserver"), list(&o.dns.nameservers));
    let fallback = effective_fallback(&o.dns.fallback);
    dns.insert(s("fallback"), if fallback.is_empty() { Value::Null } else { list(fallback) });
    m.insert(s("dns"), Value::Mapping(dns));

    let mut tun = Mapping::new();
    match o.tun.file_descriptor {
        Some(fd) => {
            tun.insert(s("enable"), Value::Bool(true));
            tun.insert(
                s("stack"),
                s(match o.tun.stack {
                    TunStackKind::System => "system",
                    TunStackKind::Gvisor => "gvisor",
                    TunStackKind::Mixed => "mixed",
                }),
            );
            tun.insert(s("file-descriptor"), Value::Number(fd.into()));
            tun.insert(s("mtu"), Value::Number(o.tun.mtu.clamp(1280, 65535).into()));
            tun.insert(s("inet6-address"), if o.tun.ipv6 { Value::Sequence(vec![s("fdfe:dcba:9876::1/126")]) } else { Value::Null });
            tun.insert(s("strict-route"), Value::Bool(o.tun.strict_route));
            // 路由由系统 VPN 框架设置，mihomo 不碰路由表
            tun.insert(s("auto-route"), Value::Bool(false));
            tun.insert(s("auto-detect-interface"), Value::Bool(false));
            // 复用桌面端：dns-hijack 同时劫持 UDP 与 TCP 53
            zephyr_core::config::tun::ensure_dns_hijack_entries(&mut tun);
        }
        None => {
            tun.insert(s("enable"), Value::Bool(false));
        }
    }
    m.insert(s("tun"), Value::Mapping(tun));
    Value::Mapping(m)
}

/// 场景注入计划（由 MobileCore 根据场景/覆写/例外算出）。
#[derive(Debug, Default, Clone)]
pub struct ScenePlan {
    /// 注入的代理定义（name 已改成 member 名）
    pub proxies: Vec<Value>,
    /// (组名, 成员)；成员空时放 DIRECT
    pub groups: Vec<(String, Vec<String>)>,
    /// 前插规则（覆写 → 例外 → 场景应用）
    pub rules_front: Vec<String>,
    /// "其他"场景接管 MATCH
    pub match_target: Option<String>,
}

fn apply_plan(m: &mut Mapping, plan: &ScenePlan) {
    let seq = |m: &mut Mapping, k: &str| -> Vec<Value> {
        match m.remove(s(k)) {
            Some(Value::Sequence(v)) => v,
            // 只经 `<<` 继承的列表：取继承值，写回时成为显式键（不丢订阅规则 / 节点）
            None => merged_mapping_get(m, k, 0).and_then(|x| x.as_sequence()).cloned().unwrap_or_default(),
            _ => vec![],
        }
    };
    let mut proxies = seq(m, "proxies");
    let mut taken: std::collections::HashSet<String> = proxies.iter().filter_map(|p| p.get("name").and_then(|n| n.as_str()).map(String::from)).collect();
    for p in &plan.proxies {
        let n = p.get("name").and_then(|n| n.as_str()).unwrap_or_default().to_string();
        if taken.insert(n) {
            proxies.push(p.clone());
        }
    }
    m.insert(s("proxies"), Value::Sequence(proxies));

    let mut groups = seq(m, "proxy-groups");
    let names: Vec<&str> = plan.groups.iter().map(|g| g.0.as_str()).collect();
    groups.retain(|g| !g.get("name").and_then(|n| n.as_str()).is_some_and(|n| names.contains(&n)));
    for (name, members) in plan.groups.iter().rev() {
        let mut g = Mapping::new();
        g.insert(s("name"), s(name));
        g.insert(s("type"), s("select"));
        let mut ms: Vec<Value> = members.iter().map(|x| s(x)).collect();
        if ms.is_empty() {
            ms.push(s("DIRECT"));
        }
        g.insert(s("proxies"), Value::Sequence(ms));
        groups.insert(0, Value::Mapping(g));
    }
    m.insert(s("proxy-groups"), Value::Sequence(groups));

    let mut rules = seq(m, "rules");
    if let Some(t) = &plan.match_target {
        for r in rules.iter_mut() {
            if r.as_str().is_some_and(|x| x.trim_start().to_ascii_uppercase().starts_with("MATCH,")) {
                *r = s(&format!("MATCH,{t}"));
            }
        }
    }
    let mut front: Vec<Value> = plan.rules_front.iter().map(|x| s(x)).collect();
    front.append(&mut rules);
    m.insert(s("rules"), Value::Sequence(front));
}

/// 订阅没给的 `geox-url` 键补成国内可达镜像；订阅自己写了的保持不动。
fn fill_geox_url(m: &mut Mapping) {
    let mut g = match m.remove(s("geox-url")) {
        Some(Value::Mapping(g)) => g,
        _ => Mapping::new(),
    };
    for (k, file) in [("geoip", "geoip.dat"), ("geosite", "geosite.dat"), ("mmdb", "geoip.metadb"), ("asn", "GeoLite2-ASN.mmdb")] {
        if !g.get(s(k)).and_then(|v| v.as_str()).is_some_and(|v| !v.trim().is_empty()) {
            g.insert(s(k), s(&format!("{GEOX_MIRROR}/{file}")));
        }
    }
    m.insert(s("geox-url"), Value::Mapping(g));
}

/// 订阅正文（已经过 normalize_body）+ Zephyr 设置 → mihomo 运行时 YAML。
pub fn build_runtime_config(subscription_yaml: &str, o: &RuntimeOptions) -> Result<String, MobileError> {
    build_runtime_config_with(subscription_yaml, o, &ScenePlan::default())
}

pub fn build_runtime_config_with(subscription_yaml: &str, o: &RuntimeOptions, plan: &ScenePlan) -> Result<String, MobileError> {
    let mut v: Value = serde_yaml::from_str(subscription_yaml).map_err(|e| MobileError::SubscriptionInvalid(e.to_string()))?;
    if !v.is_mapping() {
        return Err(MobileError::SubscriptionInvalid("配置根不是映射".into()));
    }
    let patch = overlay(o);
    // 桌面同款（ff196c57）：只经 `<<` 继承来的映射（如 `dns`）先写成显式副本，合并后不丢继承字段；
    // 覆盖层删除（Null）的键若仍经 `<<` 继承，写成显式 null 盖住（否则 `<<` 继承的 dns.fallback 删不掉）
    copy_inherited_mappings(&mut v, &patch, 0);
    merge_yaml(&mut v, &patch, 0).map_err(MobileError::Invalid)?;
    null_out_inherited(&mut v, &patch, 0);
    // 桌面端安全钉死：不开 TCP 控制端口、去掉 secret 以外的一切控制面入口
    restore_security_settings(&mut v, &SecuritySettings { external_controller: None, secret: None, tun_enabled: o.tun.file_descriptor.is_some() });
    let Value::Mapping(m) = &mut v else { unreachable!() };
    // dns 展开合并键（mihomo 同样展开），之后按普通映射处理
    if let Some(dns) = m.get_mut(s("dns")) {
        let inner = match std::mem::take(dns) {
            Value::Tagged(t) => t.value,
            other => other,
        };
        *dns = match inner {
            Value::Mapping(d) => {
                let mut flat = Mapping::new();
                crate::runtime_dns::flatten_merge_keys(&d, 0, &mut flat);
                Value::Mapping(flat)
            }
            other => other,
        };
    }
    // 覆盖层里的 Null 是"删除"语义；目标原本不存在时会被原样插入，这里清掉——但盖住 `<<` 继承值的显式 null 保留
    if let Some(Value::Mapping(sub)) = m.get_mut(s("dns")) {
        sub.retain(|_, x| !x.is_null());
    }
    if let Some(Value::Mapping(sub)) = m.get_mut(s("tun")) {
        drop_nulls_keep_shadowing(sub);
    }
    drop_nulls_keep_shadowing(m);
    m.remove(s("external-controller"));
    m.remove(s("secret"));
    // 移动端唯一控制面：私有目录 unix socket（文件权限即访问控制）
    m.insert(s("external-controller-unix"), s(&o.controller_socket));
    if merged_mapping_get(m, "rules", 0).is_none() {
        m.insert(s("rules"), Value::Sequence(vec![s("MATCH,DIRECT")]));
    }
    fill_geox_url(m);
    apply_plan(m, plan);
    // 规则模式 DNS 分流防泄漏（§25）：在场景计划之后做，MATCH 目标与组以最终配置为准
    let has_geosite = o.kernel_home.as_deref().is_some_and(kernel_has_geosite) || crate::runtime_dns::config_uses_geosite(m);
    let scene_groups: Vec<String> = plan.groups.iter().map(|g| g.0.clone()).collect();
    crate::runtime_dns::apply(m, &o.dns.nameservers, effective_fallback(&o.dns.fallback), has_geosite, &scene_groups);
    // WebRTC 防泄漏（§28）：同样在场景计划之后，插在全部规则（含场景规则）之前；与模式无关（桌面同）
    if o.webrtc_leak_protection {
        crate::runtime_dns::inject_webrtc_leak_protection_rules(m, &scene_groups);
    }
    serde_yaml::to_string(&v).map_err(|e| MobileError::Invalid(e.to_string()))
}

/// 删掉值为 null 的键，除非它盖住了经 `<<` 继承的非空值（那是 `null_out_inherited` 有意写的）。
fn drop_nulls_keep_shadowing(m: &mut Mapping) {
    let shadowing: Vec<Value> = m
        .iter()
        .filter(|(k, x)| x.is_null() && k.as_str() != Some("<<"))
        .filter(|(k, _)| {
            let Some(name) = k.as_str() else { return false };
            m.iter().filter(|(mk, _)| mk.as_str() == Some("<<")).any(|(_, src)| {
                let mut tmp = Mapping::new();
                tmp.insert(s("<<"), src.clone());
                merged_mapping_get(&tmp, name, 0).is_some_and(|v| !v.is_null())
            })
        })
        .map(|(k, _)| k.clone())
        .collect();
    m.retain(|k, x| !x.is_null() || shadowing.contains(k));
}

/// 内核目录里有非空的 GeoSite.dat（名字不区分大小写，同 `seedKernelGeodata`）。
pub fn kernel_has_geosite(kernel_home: &str) -> bool {
    std::fs::read_dir(kernel_home)
        .map(|d| {
            d.flatten()
                .any(|e| e.file_name().to_string_lossy().eq_ignore_ascii_case("GeoSite.dat") && e.metadata().is_ok_and(|md| md.is_file() && md.len() > 0))
        })
        .unwrap_or(false)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn opts(fd: Option<i32>) -> RuntimeOptions {
        RuntimeOptions {
            dns: DnsConfig { fake_ip: true, nameservers: vec!["https://dns.alidns.com/dns-query".into()], fallback: vec![], ipv6: false },
            tun: TunConfig { stack: TunStackKind::Gvisor, mtu: 9000, ipv6: false, strict_route: true, file_descriptor: fd },
            mode: ProxyMode::Rule,
            controller_socket: "/data/zm.sock".into(),
            find_process: false,
            log_level: "warning".into(),
            local_proxy: None,
            kernel_home: None,
            webrtc_leak_protection: false,
            kernel: None,
            controller_port: None,
        }
    }

    const SUB: &str = "mixed-port: 7890\nallow-lan: true\nexternal-controller: 0.0.0.0:9090\nsecret: leaked\nexternal-ui: ui\nexternal-controller-unix: /tmp/evil.sock\ndns:\n  enable: true\n  fallback: [8.8.8.8]\n  nameserver-policy: {'+.corp': 10.0.0.1}\nproxies:\n  - {name: a, server: a.example, port: 443, type: trojan, password: p}\nproxy-groups:\n  - {name: AI, type: select, proxies: [a]}\nrules:\n  - DOMAIN-SUFFIX,claude.ai,AI\n  - MATCH,DIRECT\n";

    #[test]
    fn local_proxy_binds_loopback_only() {
        let mut o = opts(Some(3));
        o.local_proxy = Some(LocalProxy { port: 7890, auth: Some("zephyr:s3cret".into()) });
        let v: Value = serde_yaml::from_str(&build_runtime_config(SUB, &o).unwrap()).unwrap();
        assert_eq!(v["mixed-port"].as_i64(), Some(7890));
        assert_eq!(v["bind-address"].as_str(), Some("127.0.0.1"));
        assert_eq!(v["allow-lan"].as_bool(), Some(false));
        assert_eq!(v["authentication"][0].as_str(), Some("zephyr:s3cret"));
        o.local_proxy = Some(LocalProxy { port: 80, auth: None });
        let v: Value = serde_yaml::from_str(&build_runtime_config(SUB, &o).unwrap()).unwrap();
        assert!(v.get("mixed-port").is_none(), "特权端口拒绝");
    }

    #[test]
    fn pins_control_plane_and_applies_settings() {
        let out = build_runtime_config(SUB, &opts(Some(42))).unwrap();
        let v: Value = serde_yaml::from_str(&out).unwrap();
        assert_eq!(v["external-controller-unix"].as_str(), Some("/data/zm.sock"));
        for k in ["external-controller", "secret", "external-ui", "mixed-port"] {
            assert!(v.get(k).is_none(), "{k} 应被移除：{out}");
        }
        assert_eq!(v["allow-lan"].as_bool(), Some(false));
        assert_eq!(v["tun"]["file-descriptor"].as_i64(), Some(42));
        assert_eq!(v["tun"]["stack"].as_str(), Some("gvisor"));
        assert_eq!(v["tun"]["auto-route"].as_bool(), Some(false));
        let hj: Vec<&str> = v["tun"]["dns-hijack"].as_sequence().unwrap().iter().filter_map(|x| x.as_str()).collect();
        assert_eq!(hj, vec!["any:53", "tcp://any:53"]);
        assert_eq!(v["dns"]["enhanced-mode"].as_str(), Some("fake-ip"));
        assert!(v["dns"].get("fallback").is_none(), "空 fallback 删除订阅自带的");
        assert!(v["dns"].get("nameserver-policy").is_some(), "订阅里其它 DNS 设置保留");
        assert_eq!(v["rules"][0].as_str(), Some("DOMAIN-SUFFIX,claude.ai,AI"));
        assert_eq!(v["find-process-mode"].as_str(), Some("off"));
    }

    /// 写出一份真实形状的配置，供 mihomo-mobile 的 Go 测试加载（ZM_RUNTIME_CONFIG）。
    #[test]
    fn emit_for_mihomo_smoke() {
        let Ok(p) = std::env::var("ZM_RUNTIME_CONFIG") else { return };
        let body = crate::subs::normalize_body(SUB).unwrap();
        std::fs::write(p, build_runtime_config(&body, &opts(None)).unwrap()).unwrap();
    }

    #[test]
    fn geox_url_defaults_to_mirror_but_keeps_subscription_values() {
        let v: Value = serde_yaml::from_str(&build_runtime_config(SUB, &opts(None)).unwrap()).unwrap();
        assert_eq!(v["geox-url"]["mmdb"].as_str(), Some(format!("{GEOX_MIRROR}/geoip.metadb").as_str()));
        assert_eq!(v["geox-url"]["geosite"].as_str(), Some(format!("{GEOX_MIRROR}/geosite.dat").as_str()));
        assert_eq!(v["geox-url"]["geoip"].as_str(), Some(format!("{GEOX_MIRROR}/geoip.dat").as_str()));
        assert_eq!(v["geox-url"]["asn"].as_str(), Some(format!("{GEOX_MIRROR}/GeoLite2-ASN.mmdb").as_str()));
        assert!(v.get("geodata-mode").is_none(), "geodata-mode 跟订阅走，不强加");
        let sub = format!("{SUB}geodata-mode: true\ngeox-url:\n  geosite: https://my.mirror/gs.dat\n");
        let v: Value = serde_yaml::from_str(&build_runtime_config(&sub, &opts(None)).unwrap()).unwrap();
        assert_eq!(v["geox-url"]["geosite"].as_str(), Some("https://my.mirror/gs.dat"));
        assert_eq!(v["geox-url"]["geoip"].as_str(), Some(format!("{GEOX_MIRROR}/geoip.dat").as_str()));
        assert_eq!(v["geodata-mode"].as_bool(), Some(true));
    }

    #[test]
    fn no_fd_means_tun_off() {
        let v: Value = serde_yaml::from_str(&build_runtime_config("proxies: []\n", &opts(None)).unwrap()).unwrap();
        assert_eq!(v["tun"]["enable"].as_bool(), Some(false));
        assert!(!build_runtime_config("proxies: []\n", &opts(None)).unwrap().contains("null"));
        assert_eq!(v["rules"][0].as_str(), Some("MATCH,DIRECT"));
    }

    #[test]
    fn legacy_default_fallback_dropped() {
        let mut o = opts(Some(3));
        o.dns.fallback = vec!["https://1.1.1.1/dns-query".into()];
        let v: Value = serde_yaml::from_str(&build_runtime_config(SUB, &o).unwrap()).unwrap();
        assert!(v["dns"].get("fallback").is_none(), "旧默认按空处理");
        o.dns.fallback = vec!["https://1.1.1.1/dns-query#🚀 节点".into()];
        let v: Value = serde_yaml::from_str(&build_runtime_config(SUB, &o).unwrap()).unwrap();
        assert_eq!(v["dns"]["fallback"][0].as_str(), Some("https://1.1.1.1/dns-query#🚀 节点"), "用户自己改过的保留");
    }

    #[test]
    fn find_process_requested() {
        let mut o = opts(Some(3));
        o.find_process = true;
        let v: Value = serde_yaml::from_str(&build_runtime_config(SUB, &o).unwrap()).unwrap();
        let want = if cfg!(target_os = "android") { "off" } else { "strict" };
        assert_eq!(v["find-process-mode"].as_str(), Some(want));
    }

    #[test]
    fn retained_keys_listed_without_values() {
        let sub = format!("{SUB}hosts: {{a.lan: 10.0.0.2}}\nsniffer:\n  enable: true\n  sniff:\n    HTTP: {{ports: [80], override-destination: true}}\n    TLS: {{ports: [443]}}\n");
        let sub = sub.replace("  fallback: [8.8.8.8]\n", "  fallback: [8.8.8.8]\n  direct-nameserver: [223.5.5.5]\n");
        let keys = retained_subscription_keys(&sub);
        assert_eq!(keys, vec!["dns.direct-nameserver", "dns.nameserver-policy", "hosts", "sniffer(enable=true)", "sniffer.HTTP.override-destination"]);
        assert!(keys.iter().all(|k| !k.contains("10.0") && !k.contains("223.")));
        assert!(retained_subscription_keys("proxies: []\n").is_empty());
        assert!(retained_subscription_keys("::: not yaml").is_empty());
    }

    #[test]
    fn log_level_normalized() {
        let mut o = opts(Some(3));
        for (given, want) in
            [("debug", "debug"), ("INFO", "info"), (" Warning ", "warning"), ("error", "error"), ("silent", "silent"), ("verbose", "info"), ("", "info")]
        {
            o.log_level = given.into();
            let v: Value = serde_yaml::from_str(&build_runtime_config(SUB, &o).unwrap()).unwrap();
            assert_eq!(v["log-level"].as_str(), Some(want), "{given:?}");
        }
    }

    // ── §25 DNS 分流防泄漏（对照桌面 runtime_dns.rs 的测试） ─────────────────

    const DOMESTIC: &str = "https://doh.pub/dns-query";

    fn dns_out(sub: &str, fallback: &[&str], geosite_file: bool) -> Value {
        dns_out_plan(sub, fallback, geosite_file, &ScenePlan::default())
    }

    fn dns_out_plan(sub: &str, fallback: &[&str], geosite_file: bool, plan: &ScenePlan) -> Value {
        let home = tempfile::tempdir().unwrap();
        if geosite_file {
            std::fs::write(home.path().join("GeoSite.dat"), b"dat").unwrap();
        }
        let mut o = opts(Some(3));
        o.dns.nameservers = vec![DOMESTIC.into()];
        o.dns.fallback = fallback.iter().map(|x| x.to_string()).collect();
        o.kernel_home = Some(home.path().to_string_lossy().into());
        let v: Value = serde_yaml::from_str(&build_runtime_config_with(sub, &o, plan).unwrap()).unwrap();
        v["dns"].clone()
    }

    fn keys(m: &Value) -> Vec<String> {
        m.as_mapping().unwrap().keys().filter_map(|k| k.as_str().map(String::from)).collect()
    }

    const OVERSEAS: [&str; 2] = ["https://dns.cloudflare.com/dns-query", "https://dns.google/dns-query"];

    #[test]
    fn split_dns_keeps_the_profile_dns_routing() {
        let sub = "proxies:\n  - {name: Proxy, type: hysteria2, server: 192.0.2.10, port: 443}\ndns:\n  enable: true\n  nameserver: [192.0.2.1]\n  proxy-server-nameserver: [192.0.2.53]\n  fallback-filter: {geoip: false}\n  nameserver-policy: {'+.lan': 192.0.2.9}\nrules:\n  - MATCH,Proxy\n";
        let out = dns_out(sub, &["https://dns.google/dns-query"], true);
        assert_eq!(out["proxy-server-nameserver"][0].as_str(), Some("192.0.2.53"));
        assert_eq!(out["direct-nameserver"][0].as_str(), Some(DOMESTIC));
        assert_eq!(out["direct-nameserver-follow-policy"].as_bool(), Some(true));
        assert_eq!(out["respect-rules"].as_bool(), Some(true));
        assert!(out.get("fallback").is_none() && out.get("fallback-filter").is_none());
        assert_eq!(out["nameserver"][0].as_str(), Some("https://dns.google/dns-query"), "MATCH 走代理：不加 #组名，跟随规则");
        assert_eq!(out["nameserver-policy"]["+.lan"].as_str(), Some("192.0.2.9#DIRECT"));
        assert_eq!(out["nameserver-policy"]["geosite:cn"][0].as_str(), Some("https://doh.pub/dns-query#DIRECT"));
        assert_eq!(out["nameserver-policy"]["geosite:private"][0].as_str(), Some("https://doh.pub/dns-query#DIRECT"));
        assert_eq!(keys(&out["nameserver-policy"])[0], "+.lan", "订阅自己的策略排在前面");
    }

    #[test]
    fn split_dns_fixes_respect_rules_false_and_empty_direct_nameserver() {
        let sub = "proxies:\n  - {name: YKKCLOUD, type: hysteria2, server: 192.0.2.10, port: 443}\ndns:\n  enable: true\n  respect-rules: false\n  fallback: []\n  fallback-filter: {geoip: true, geoip-code: CN}\n  proxy-server-nameserver: [119.29.29.29, 'https://dns.alidns.com/dns-query']\n  direct-nameserver: []\nrules:\n  - PROCESS-NAME,Spotify.exe,DIRECT\n  - GEOIP,CN,DIRECT\n  - MATCH,YKKCLOUD\n";
        let out = dns_out(sub, &OVERSEAS, true);
        assert_eq!(out["respect-rules"].as_bool(), Some(true));
        assert!(out.get("fallback").is_none() && out.get("fallback-filter").is_none());
        assert_eq!(out["nameserver"], serde_yaml::from_str::<Value>("[https://dns.cloudflare.com/dns-query, https://dns.google/dns-query]").unwrap());
        assert_eq!(out["proxy-server-nameserver"][0].as_str(), Some("119.29.29.29"));
        assert_eq!(out["direct-nameserver"][0].as_str(), Some(DOMESTIC));
        assert_eq!(out["direct-nameserver-follow-policy"].as_bool(), Some(true));
    }

    #[test]
    fn split_dns_without_geosite_uses_suffix_policies() {
        let sub = "proxies: [{name: Proxy, type: hysteria2, server: 192.0.2.10, port: 443}]\ndns: {enable: true}\nrules: ['GEOIP,CN,DIRECT', 'MATCH,Proxy']\n";
        let out = dns_out(sub, &OVERSEAS, false);
        let ks = keys(&out["nameserver-policy"]);
        assert!(ks.iter().all(|k| !k.starts_with("geosite:")), "{ks:?}");
        assert_eq!(ks, crate::runtime_dns::FALLBACK_DOMESTIC_POLICY_PATTERNS.iter().map(|x| x.to_string()).collect::<Vec<_>>());
        assert_eq!(out["nameserver-policy"]["+.cn"][0].as_str(), Some("https://doh.pub/dns-query#DIRECT"));
        // 订阅规则本来就用 GEOSITE：内核必须有 GeoSite.dat，没给 kernelHome 也用 geosite:cn
        let sub = sub.replace("'GEOIP,CN,DIRECT'", "'GEOSITE,cn,DIRECT'");
        let out = dns_out(&sub, &OVERSEAS, false);
        assert!(out["nameserver-policy"].get("geosite:cn").is_some());
    }

    #[test]
    fn split_dns_match_direct_tags_remote_dns_with_primary_proxy_group() {
        let sub = "proxy-groups:\n  - {name: AdBlock, type: select, proxies: [REJECT, DIRECT]}\n  - {name: '🚀 Proxy', type: select, proxies: [HK-01, DIRECT]}\nproxies:\n  - {name: HK-01, type: socks5, server: 192.0.2.10, port: 1080}\nrules:\n  - DOMAIN-SUFFIX,google.com,'🚀 Proxy'\n  - GEOIP,CN,DIRECT\n  - MATCH,DIRECT\n";
        let out = dns_out(sub, &OVERSEAS, true);
        assert_eq!(out["nameserver"][0].as_str(), Some("https://dns.cloudflare.com/dns-query#🚀%20Proxy"));
        assert_eq!(out["nameserver"][1].as_str(), Some("https://dns.google/dns-query#🚀%20Proxy"));
        assert_eq!(out["proxy-server-nameserver"][0].as_str(), Some(DOMESTIC));
        assert_eq!(out["direct-nameserver"][0].as_str(), Some(DOMESTIC));
    }

    #[test]
    fn split_dns_scene_groups_rank_after_subscription_groups() {
        // "其他"场景接管 MATCH 但没有成员 → DIRECT；兜底组优先选订阅自己的组，而不是排在最前面的场景组
        let sub = "proxies:\n  - {name: HK-01, type: hysteria2, server: 192.0.2.10, port: 443}\nproxy-groups:\n  - {name: 节点选择, type: select, proxies: [HK-01]}\nrules:\n  - MATCH,节点选择\n";
        let plan =
            ScenePlan {
                groups: vec![("AI".into(), vec!["HK-01".into()]), ("其他".into(), vec![])], match_target: Some("其他".into()), ..Default::default()
            };
        let out = dns_out_plan(sub, &OVERSEAS, true, &plan);
        assert_eq!(out["nameserver"][0].as_str(), Some("https://dns.cloudflare.com/dns-query#节点选择"));
        // 场景接管 MATCH 且有成员 → MATCH 走代理，不加标签
        let plan = ScenePlan { groups: vec![("其他".into(), vec!["HK-01".into()])], match_target: Some("其他".into()), ..Default::default() };
        let out = dns_out_plan(sub, &OVERSEAS, true, &plan);
        assert_eq!(out["nameserver"][0].as_str(), Some("https://dns.cloudflare.com/dns-query"));
    }

    #[test]
    fn split_dns_preserves_profile_geosite_and_non_empty_direct_nameserver() {
        let sub = "proxies:\n  - {name: Proxy, type: hysteria2, server: 192.0.2.10, port: 443}\ndns:\n  enable: true\n  direct-nameserver: [223.6.6.6]\n  nameserver-policy:\n    'geosite:cn,private': [114.114.114.114]\n    '+.corp.lan': 10.0.0.53\nrules:\n  - MATCH,Proxy\n";
        // 没有 GeoSite.dat 文件，但订阅策略本来就用 geosite → 照用
        let out = dns_out(sub, &OVERSEAS, false);
        assert_eq!(out["direct-nameserver"][0].as_str(), Some("223.6.6.6"));
        assert!(out.get("direct-nameserver-follow-policy").is_none(), "订阅给了 direct-nameserver 就不改 follow-policy");
        let p = &out["nameserver-policy"];
        assert!(p.get("geosite:cn").is_none() && p.get("geosite:private").is_none());
        assert_eq!(p["geosite:cn,private"][0].as_str(), Some("114.114.114.114#DIRECT"));
        assert_eq!(p["+.corp.lan"].as_str(), Some("10.0.0.53#DIRECT"));
    }

    #[test]
    fn split_dns_policy_respects_follow_policy_and_order() {
        let sub = "proxies:\n  - {name: Proxy, type: hysteria2, server: 192.0.2.10, port: 443}\ndns:\n  enable: true\n  direct-nameserver-follow-policy: false\n  nameserver-policy:\n    '+.corp.cn': 10.0.0.53\nrules:\n  - MATCH,Proxy\n";
        let out = dns_out(sub, &OVERSEAS, true);
        assert_eq!(out["direct-nameserver-follow-policy"].as_bool(), Some(false));
        assert_eq!(keys(&out["nameserver-policy"]), vec!["+.corp.cn", "geosite:cn", "geosite:private"]);
    }

    #[test]
    fn profile_policy_tagged_direct_only_when_respect_rules_was_off() {
        let on = "proxies:\n  - {name: Proxy, type: hysteria2, server: 192.0.2.10, port: 443}\ndns:\n  enable: true\n  respect-rules: true\n  nameserver-policy:\n    '+.corp.lan': 10.0.0.53\n    '+.proxy.example': 'https://dns.example/dns-query#CustomProxy'\nrules:\n  - MATCH,Proxy\n";
        let out = dns_out(on, &OVERSEAS, true);
        assert_eq!(out["nameserver-policy"]["+.corp.lan"].as_str(), Some("10.0.0.53"));
        let off = "proxies:\n  - {name: Proxy, type: hysteria2, server: 192.0.2.10, port: 443}\ndns:\n  enable: true\n  nameserver-policy:\n    '+.corp.lan': 10.0.0.53\n    '+.opt.lan': 'https://corp.dns/dns-query#h3=false'\n    '+.proxy.example': 'https://dns.example/dns-query#CustomProxy'\nrules:\n  - MATCH,Proxy\n";
        let out = dns_out(off, &OVERSEAS, true);
        let p = &out["nameserver-policy"];
        assert_eq!(p["+.corp.lan"].as_str(), Some("10.0.0.53#DIRECT"));
        assert_eq!(p["+.opt.lan"].as_str(), Some("https://corp.dns/dns-query#DIRECT&h3=false"));
        assert_eq!(p["+.proxy.example"].as_str(), Some("https://dns.example/dns-query#CustomProxy"));
    }

    #[test]
    fn split_dns_stays_off_by_default_and_for_legacy_fallback() {
        // §23.a：默认 fallback 为空、旧默认按空 → 不触发，nameserver 照用户设置，不加 respect-rules
        let sub = "proxies:\n  - {name: Proxy, type: hysteria2, server: 192.0.2.10, port: 443}\nrules:\n  - MATCH,Proxy\n";
        for fb in [&[][..], &["https://1.1.1.1/dns-query"][..]] {
            let out = dns_out(sub, fb, true);
            assert_eq!(out["nameserver"][0].as_str(), Some(DOMESTIC));
            assert!(out.get("respect-rules").is_none() && out.get("nameserver-policy").is_none() && out.get("fallback").is_none(), "{out:?}");
            assert!(out.get("proxy-server-nameserver").is_none(), "没开 respect-rules 不动 proxy-server-nameserver");
        }
    }

    #[test]
    fn respect_rules_without_proxy_server_nameserver_is_filled() {
        // mihomo：respect-rules 开着而 proxy-server-nameserver 为空 → 整份配置加载失败（01be1ed6）
        let sub = "proxies:\n  - {name: Proxy, type: hysteria2, server: 192.0.2.10, port: 443}\ndns:\n  enable: true\n  respect-rules: true\nrules:\n  - MATCH,Proxy\n";
        let out = dns_out(sub, &[], true);
        assert_eq!(out["respect-rules"].as_bool(), Some(true));
        assert_eq!(out["proxy-server-nameserver"][0].as_str(), Some(DOMESTIC));
        let sub = sub.replace("  respect-rules: true\n", "  respect-rules: true\n  proxy-server-nameserver: [223.5.5.5]\n");
        assert_eq!(dns_out(&sub, &[], true)["proxy-server-nameserver"][0].as_str(), Some("223.5.5.5"), "订阅给了就不动");
    }

    #[test]
    fn split_dns_skips_promotion_without_proxy_target() {
        let sub = "dns:\n  enable: true\n  nameserver: [223.5.5.5]\nrules:\n  - MATCH,REJECT\n";
        let out = dns_out(sub, &OVERSEAS, true);
        assert_eq!(out["nameserver"][0].as_str(), Some(DOMESTIC));
        assert!(out.get("fallback").is_some(), "没有代理目标：fallback 照旧");
        assert!(out.get("respect-rules").is_none());
        // 未知 MATCH 目标且没有 proxy-providers
        let out = dns_out("dns: {enable: true}\nrules:\n  - MATCH,TypoGroup\n", &OVERSEAS, true);
        assert!(out.get("fallback").is_some() && out.get("respect-rules").is_none());
    }

    #[test]
    fn split_dns_keeps_proxy_server_policy() {
        let sub = "proxies:\n  - {name: Proxy, type: hysteria2, server: 192.0.2.10, port: 443}\ndns:\n  enable: true\n  proxy-server-nameserver-policy:\n    '+.example.org': [119.29.29.29]\nrules:\n  - MATCH,Proxy\n";
        let out = dns_out(sub, &OVERSEAS, false);
        assert!(out["proxy-server-nameserver-policy"].get("+.example.org").is_some());
    }

    #[test]
    fn split_dns_requires_udp_for_plain_ip_remote() {
        let sub = "proxy-groups:\n  - {name: HttpGroup, type: select, proxies: [HttpNode]}\nproxies:\n  - {name: HttpNode, type: http, server: 192.0.2.20, port: 8080}\nrules:\n  - MATCH,DIRECT\n";
        let out = dns_out(sub, &["1.1.1.1"], true);
        assert_eq!(out["nameserver"][0].as_str(), Some(DOMESTIC), "裸 IP 要 UDP，HTTP 节点承载不了");
        assert_eq!(out["fallback"][0].as_str(), Some("1.1.1.1"));
        let out = dns_out(sub, &OVERSEAS, true);
        assert_eq!(out["nameserver"][0].as_str(), Some("https://dns.cloudflare.com/dns-query#HttpGroup"), "DoH 走 TCP");
    }

    #[test]
    fn split_dns_edge_cases_stay_compatible() {
        let sub = "proxy-groups:\n  - {name: Proxy, type: select, proxies: [UdpNode]}\nproxies:\n  - {name: UdpNode, type: hysteria2, server: 192.0.2.11, port: 443}\nrules:\n  - MATCH,DIRECT\n";
        for bad in [
            "dhcp://en0",
            "system",
            "127.0.0.1:5353",
            "https://dns.google/dns-query#DIRECT",
            "https://dns.google/dns-query#eth0",
            "https://dns.google/dns-query#Proxy&DIRECT",
        ] {
            let out = dns_out(sub, &[bad], true);
            assert_eq!(out["nameserver"][0].as_str(), Some(DOMESTIC), "{bad}");
            assert_eq!(out["fallback"][0].as_str(), Some(bad));
        }
        // 名为 RULES 的组不能当兜底拨号器（mihomo 保留的哨兵）
        let sub = "proxy-groups:\n  - {name: RULES, type: select, proxies: [UdpNode]}\n  - {name: SafeProxy, type: select, proxies: [UdpNode]}\nproxies:\n  - {name: UdpNode, type: hysteria2, server: 192.0.2.11, port: 443}\nrules:\n  - MATCH,DIRECT\n";
        assert_eq!(dns_out(sub, &OVERSEAS, true)["nameserver"][0].as_str(), Some("https://dns.cloudflare.com/dns-query#SafeProxy"));
        // 自动组含 DIRECT 成员不算走代理
        let sub = "proxy-groups:\n  - {name: FailoverWithDirect, type: fallback, proxies: [UdpNode, DIRECT]}\n  - {name: PureBackup, type: select, proxies: [UdpNode]}\nproxies:\n  - {name: UdpNode, type: hysteria2, server: 192.0.2.11, port: 443}\nrules:\n  - MATCH,DIRECT\n";
        assert_eq!(dns_out(sub, &OVERSEAS, true)["nameserver"][0].as_str(), Some("https://dns.cloudflare.com/dns-query#PureBackup"));
    }

    #[test]
    fn split_dns_merge_keys_comma_and_tagged_policies() {
        let sub = "dns:\n  enable: true\n  respect-rules: false\n  nameserver-policy:\n    <<: !custom\n      '+.corp.lan': 10.0.0.53\n    '+.cn,+.example.internal': 10.0.0.54\n    'geosite:cn,+.corp.example': 10.0.0.55\n    '+.tagged.lan': !custom '10.0.0.56'\nproxy-groups:\n  - {name: Proxy, type: select, proxies: [UdpNode]}\nproxies:\n  - {name: UdpNode, type: hysteria2, server: 192.0.2.11, port: 443}\nrules:\n  - MATCH,Proxy\n";
        // 订阅策略用了 geosite → 内核本来就要 GeoSite.dat；这里强制看无 geosite 路径要靠 runtime_dns 单测，故只验证合并键与逗号键
        let out = dns_out(sub, &OVERSEAS, true);
        let p = &out["nameserver-policy"];
        assert_eq!(p["+.corp.lan"].as_str(), Some("10.0.0.53#DIRECT"));
        assert_eq!(p["+.tagged.lan"].as_str(), Some("10.0.0.56#DIRECT"));
        assert_eq!(p["geosite:cn,+.corp.example"].as_str(), Some("10.0.0.55#DIRECT"));
        assert!(p.get("geosite:cn").is_none(), "已有 geosite:cn 分类就不再加");
        assert!(p.get("geosite:private").is_some());
    }

    #[test]
    fn split_dns_promotes_all_explicitly_dialed_fallback() {
        let sub = "proxy-groups:\n  - {name: HiddenProxy, type: select, hidden: true, proxies: [UdpNode]}\nproxies:\n  - {name: UdpNode, type: hysteria2, server: 192.0.2.11, port: 443}\nrules:\n  - MATCH,DIRECT\n";
        let out = dns_out(sub, &["https://dns.google/dns-query#HiddenProxy"], true);
        assert_eq!(out["respect-rules"].as_bool(), Some(true));
        assert_eq!(out["nameserver"][0].as_str(), Some("https://dns.google/dns-query#HiddenProxy"));
        assert!(out.get("fallback").is_none());
        // §23.a 之后用户自己写的 `#组名` 写法同样触发
        let out = dns_out(sub, &["https://1.1.1.1/dns-query#HiddenProxy"], true);
        assert_eq!(out["nameserver"][0].as_str(), Some("https://1.1.1.1/dns-query#HiddenProxy"));
    }

    #[test]
    fn inherited_dns_fallback_can_be_removed() {
        // dns 整段经顶层 `<<` 继承：继承字段保留，fallback 被 Zephyr 设置删掉
        let top = "x-base: &base\n  dns:\n    enable: true\n    fallback: [8.8.8.8]\n    nameserver-policy: {'+.corp': 10.0.0.1}\n<<: *base\nproxies:\n  - {name: P, type: hysteria2, server: 192.0.2.1, port: 443}\nrules:\n  - MATCH,P\n";
        let out = dns_out(top, &[], true);
        assert!(out.get("fallback").is_none(), "{out:?}");
        assert_eq!(out["nameserver-policy"]["+.corp"].as_str(), Some("10.0.0.1"), "继承的其它 DNS 键保留");
        assert_eq!(out["nameserver"][0].as_str(), Some(DOMESTIC));
        // dns 映射内部 `<<`
        let inner = "x-dns: &d\n  fallback: [8.8.8.8]\n  fallback-filter: {geoip: true}\n  use-hosts: true\ndns:\n  <<: *d\n  enable: true\nproxies:\n  - {name: P, type: hysteria2, server: 192.0.2.1, port: 443}\nrules:\n  - MATCH,P\n";
        let out = dns_out(inner, &[], true);
        assert!(out.get("fallback").is_none(), "<< 继承的 dns.fallback 删得掉：{out:?}");
        assert!(out.get("<<").is_none(), "dns 合并键已展开");
        assert_eq!(out["use-hosts"].as_bool(), Some(true));
        assert_eq!(out["fallback-filter"]["geoip"].as_bool(), Some(true));
        // 继承的 dns + 分流：继承的 fallback-filter 一并去掉
        let out = dns_out(inner, &OVERSEAS, true);
        assert!(out.get("fallback").is_none() && out.get("fallback-filter").is_none());
        assert_eq!(out["nameserver"][0].as_str(), Some(OVERSEAS[0]));
    }

    #[test]
    fn inherited_top_level_keys_stay_closed() {
        // 顶层 `<<` 继承的监听端口：覆盖层删除的键写成显式 null 盖住，不会被清理掉后让继承值生效
        let sub =
            "x-base: &base\n  mixed-port: 7890\n  rules: ['MATCH,P']\n<<: *base\nproxies:\n  - {name: P, type: hysteria2, server: 192.0.2.1, port: 443}\n";
        let out = build_runtime_config(sub, &opts(Some(3))).unwrap();
        let v: Value = serde_yaml::from_str(&out).unwrap();
        let m = v.as_mapping().unwrap();
        assert!(m.get(Value::from("mixed-port")).is_some_and(|x| x.is_null()), "{out}");
        assert_eq!(v["rules"][0].as_str(), Some("MATCH,P"), "只经 << 继承的 rules 不被 MATCH,DIRECT 顶掉：{out}");
    }

    // ── §28 WebRTC 防泄漏：开关默认关；开 = 插在场景规则之前 ─────────────

    #[test]
    fn webrtc_leak_protection_default_off_and_prepends_when_on() {
        let sub = "proxies:\n  - {name: JP, type: trojan, server: 192.0.2.1, port: 443, password: x, udp: true}\nproxy-groups:\n  - {name: Proxy, type: select, proxies: [JP]}\nrules:\n  - GEOIP,CN,DIRECT\n  - MATCH,Proxy\n";
        let rules = |o: &RuntimeOptions| -> Vec<String> {
            let v: Value = serde_yaml::from_str(&build_runtime_config(sub, o).unwrap()).unwrap();
            v["rules"].as_sequence().unwrap().iter().filter_map(|x| x.as_str().map(String::from)).collect()
        };
        let mut o = opts(Some(3));
        assert!(!o.webrtc_leak_protection);
        assert_eq!(rules(&o), vec!["GEOIP,CN,DIRECT", "MATCH,Proxy"]);
        o.webrtc_leak_protection = true;
        assert_eq!(
            rules(&o),
            vec!["AND,((NETWORK,UDP),(DST-PORT,3478)),Proxy", "AND,((NETWORK,UDP),(DST-PORT,19302)),Proxy", "GEOIP,CN,DIRECT", "MATCH,Proxy"]
        );
        // 与模式无关（桌面同）：全局 / 直连模式下规则不生效，但同一份配置 setMode 热切即可
        o.mode = ProxyMode::Global;
        assert_eq!(rules(&o).len(), 4);
    }
}
