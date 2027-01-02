//! 多内核（契约 §27.b / §27.e，实现与取舍见 §27.i）：内核选择、能力矩阵、按内核产出运行配置。
//!
//! mihomo：沿用 `runtime_config` 的 YAML（唯一真源 canonical）。
//! sing-box（feature `singbox`）：把同一份 mihomo 运行 YAML 交给桌面 `zephyr-kernel` 的 managed 管线
//! （`ProviderPlan::collect` → `managed::prepare` → `bind` → `finish`）得 JSON，**不在移动端手写第二套渲染语义**。
//! 移动端只做桌面没有的部分：控制面端口 / secret、平台 TUN fd 对应的 tun 入站、去掉 §30.e 禁止的绑定字段。

use crate::error::MobileError;

/// 契约 §27.a。序列化名 mihomo / singbox（桌面写法 "sing-box" 由平台读设置时归一）。
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
#[cfg_attr(feature = "uniffi", derive(uniffi::Enum))]
pub enum KernelKind {
    #[default]
    Mihomo,
    Singbox,
}

/// 契约 §27.e。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[cfg_attr(feature = "uniffi", derive(uniffi::Enum))]
pub enum ConfigFormat {
    Yaml,
    Json,
}

/// 契约 §27.b `rulesView`。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[cfg_attr(feature = "uniffi", derive(uniffi::Enum))]
pub enum KernelRulesView {
    /// 规则页读内核 `/rules`
    Native,
    /// 规则页显示 canonical 规则，不读内核 `/rules`
    Canonical,
}

/// 契约 §27.b `geodata`。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[cfg_attr(feature = "uniffi", derive(uniffi::Enum))]
pub enum KernelGeodata {
    /// GeoIP.dat / GeoSite.dat / mmdb（§20 预检、seedKernelGeodata 只对它）
    DatMmdb,
    /// 远程 `.srs` 规则集
    RuleSetSrs,
}

/// 契约 §27.b：桌面 `zephyr_kernel::KernelCaps` 中移动端用到的字段。
#[derive(Debug, Clone, PartialEq)]
#[cfg_attr(feature = "uniffi", derive(uniffi::Record))]
pub struct KernelCaps {
    pub kind: KernelKind,
    pub reload_is_disruptive: bool,
    pub runtime_mode_switch: bool,
    /// mihomo 写法：select / url-test / fallback / load-balance / relay / smart
    pub group_kinds: Vec<String>,
    pub proxy_providers_api: bool,
    pub rules_view: KernelRulesView,
    pub geodata: KernelGeodata,
    /// 该内核跑不了的 canonical 节点 type（桌面表；sing-box 为空表 = 按订阅逐次判定，见 `RuntimeConfig.dropped`）
    pub unsupported_node_types: Vec<String>,
}

/// 契约 §27.e：mihomo 只有 `unix_path`；sing-box 只有 `tcp` + `secret`。
#[derive(Debug, Clone, PartialEq, Eq)]
#[cfg_attr(feature = "uniffi", derive(uniffi::Record))]
pub struct ControllerEndpoint {
    pub unix_path: Option<String>,
    /// `"127.0.0.1:<port>"`
    pub tcp: Option<String>,
    /// `Authorization: Bearer <secret>`
    pub secret: Option<String>,
}

/// 契约 §27.e ①：渲染时剔除的节点。字段 `node_type` 即契约里的 `type`（`type` 是 Rust 关键字，记录字段用 node_type，平台侧为 nodeType）。
#[derive(Debug, Clone, PartialEq, Eq)]
#[cfg_attr(feature = "uniffi", derive(uniffi::Record))]
pub struct DroppedNode {
    pub name: String,
    pub node_type: String,
    /// 恒为 "kernel_unsupported"
    pub reason: String,
}

/// 契约 §27.e。
#[derive(Debug, Clone, PartialEq, Eq)]
#[cfg_attr(feature = "uniffi", derive(uniffi::Record))]
pub struct RuntimeConfig {
    pub kernel: KernelKind,
    pub format: ConfigFormat,
    pub text: String,
    pub controller: ControllerEndpoint,
    pub dropped: Vec<DroppedNode>,
    pub notes: Vec<String>,
    /// 契约 §27.j：渲染结果引用的附件（规则集正文等）。平台在 `zs_start` 前逐个写进内核目录（`zs_start` 的 home_dir）下的
    /// `relativePath`；JSON 里就是这个相对路径（与桌面一致：相对内核工作目录）。mihomo 恒为空。
    pub files: Vec<KernelFile>,
}

/// 契约 §27.j：`RuntimeConfig.files` 的一项。
#[derive(Debug, Clone, PartialEq, Eq)]
#[cfg_attr(feature = "uniffi", derive(uniffi::Record))]
pub struct KernelFile {
    /// 相对内核目录的路径（目前总是单层文件名，如 `<sha256>.srs`），不含 `..`、不以 `/` 开头
    pub relative_path: String,
    pub bytes: Vec<u8>,
}

/// 契约 §27.j：sing-box 渲染需要的外部正文种类。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[cfg_attr(feature = "uniffi", derive(uniffi::Enum))]
pub enum KernelResourceKind {
    /// `proxy-providers` 的节点列表
    ProxyProvider,
    /// 规则集：`RULE-SET` 引用的 rule-providers，以及 `GEOIP` / `GEOSITE` 规则对应的 sing-box `.srs`
    RuleSet,
}

/// 契约 §27.j：`singboxResources` 的一项。平台按 `mirrorUrl ?? url` 在本机拉取（失败再试 `url`），
/// 把正文原样（不解压、不转码）经 `runtimeConfigForWith` 交回 core。
#[derive(Debug, Clone, PartialEq, Eq)]
#[cfg_attr(feature = "uniffi", derive(uniffi::Record))]
pub struct KernelResource {
    /// 稳定标识（`proxy-provider:<hex>` / `rule-set:<hex>`，由订阅 id + 地址 + 格式 + detour 派生）：同一订阅、同一地址不变，
    /// 可作平台缓存键；不含地址本身，可以进日志。
    pub key: String,
    pub kind: KernelResourceKind,
    /// 完整地址（可能含订阅 token）：只在本机用于拉取，不进日志、不上传
    pub url: String,
    /// 国内可达的同内容镜像（目前只有 GitHub 上公开的 sing-geoip / sing-geosite / meta-rules-dat）；None = 只能用 `url`
    pub mirror_url: Option<String>,
    /// 正文格式：proxyProvider 为 `yaml`（mihomo provider 正文，原样交回）；ruleSet 为 `yaml` / `text`（mihomo rule-provider 正文）
    /// 或 `srs`（sing-box 二进制）/ `json`（sing-box 源格式）
    pub format: String,
    /// `yaml` / `text` 规则集的 behavior：domain / ipcidr / classical；其余 None
    pub behavior: Option<String>,
    /// 正文字节上限（订阅 `size-limit`）；None = 无单项上限（全部正文合计仍不超过 128 MiB）。超限不要截断，交回会被拒
    pub max_bytes: Option<u64>,
    /// 建议的刷新间隔（秒，订阅 `interval`，默认 86400）
    pub interval_secs: u64,
    /// 订阅要求经这个策略 / 节点下载（`proxy` 字段）。内核启动前平台只能直连拉取；正文相同即可，detour 只是提示
    pub detour: Option<String>,
}

/// 契约 §27.j：平台拉到的一项正文，`key` 取自 `KernelResource.key`。
#[derive(Debug, Clone, PartialEq, Eq)]
#[cfg_attr(feature = "uniffi", derive(uniffi::Record))]
pub struct KernelResourceBody {
    pub key: String,
    pub bytes: Vec<u8>,
}

/// sing-box 控制面默认端口（契约 §27.d）。
pub const DEFAULT_CONTROLLER_PORT: u16 = 19190;

/// 错误串（§27.f）：平台按子串 `kernel_unsupported` / `kernel_unavailable` 映射，沿用 §26.e 的做法放在 `MobileError::Invalid` 里，不加新变体。
pub fn kernel_unsupported(msg: impl std::fmt::Display) -> MobileError {
    MobileError::Invalid(format!("kernel_unsupported: {msg}"))
}

pub fn kernel_unavailable(msg: impl std::fmt::Display) -> MobileError {
    MobileError::Invalid(format!("kernel_unavailable: {msg}"))
}

/// 本构建是否带 sing-box 渲染器（契约 §27.e；平台 `availableKernels` 与之取交集）。
#[cfg_attr(feature = "uniffi", uniffi::export)]
pub fn singbox_renderer_available() -> bool {
    cfg!(feature = "singbox")
}

/// 契约 §27.b。mihomo 取桌面 Mihomo 适配器（release）的 caps；sing-box 取桌面 managed 管线的 caps。
/// 本构建没有 sing-box 渲染器时，sing-box 仍按契约常量作答（平台靠 `singboxRendererAvailable` 决定是否提供）。
#[cfg_attr(feature = "uniffi", uniffi::export)]
pub fn kernel_caps(kind: KernelKind) -> KernelCaps {
    match kind {
        KernelKind::Mihomo => mihomo_caps(),
        KernelKind::Singbox => singbox_caps(),
    }
}

fn group_kinds(kinds: &[zephyr_kernel::GroupKind]) -> Vec<String> {
    use zephyr_kernel::GroupKind as G;
    kinds
        .iter()
        .map(|k| match k {
            G::Select => "select",
            G::UrlTest => "url-test",
            G::Fallback => "fallback",
            G::LoadBalance => "load-balance",
            G::Relay => "relay",
            G::Smart => "smart",
        })
        .map(String::from)
        .collect()
}

fn from_desktop(kind: KernelKind, c: &zephyr_kernel::KernelCaps) -> KernelCaps {
    KernelCaps {
        kind,
        reload_is_disruptive: c.reload_is_disruptive,
        runtime_mode_switch: c.runtime_mode_switch,
        group_kinds: group_kinds(c.group_kinds),
        proxy_providers_api: c.proxy_providers_api,
        rules_view: match c.rules_view {
            zephyr_kernel::RulesView::Native => KernelRulesView::Native,
            zephyr_kernel::RulesView::Canonical => KernelRulesView::Canonical,
        },
        // 桌面的 Dat（扩展自带 DAT 对）移动端不出现；按"读 .dat"归入 DatMmdb
        geodata: match c.geodata {
            zephyr_kernel::GeoData::RuleSetSrs => KernelGeodata::RuleSetSrs,
            zephyr_kernel::GeoData::Dat | zephyr_kernel::GeoData::DatMmdb => KernelGeodata::DatMmdb,
        },
        unsupported_node_types: c.unsupported_proxy_types.iter().map(|t| t.to_string()).collect(),
    }
}

/// 移动端的 mihomo 固定 release（§27.a：桌面 Flavor 不暴露）。
fn mihomo_caps() -> KernelCaps {
    from_desktop(KernelKind::Mihomo, &zephyr_kernel::Mihomo { flavor: zephyr_kernel::Flavor::Release }.static_caps())
}

#[cfg(feature = "singbox")]
fn singbox_caps() -> KernelCaps {
    from_desktop(KernelKind::Singbox, singbox::desktop_caps())
}

/// 没编 sing-box 渲染器的构建（鸿蒙 core-ohos）：桌面 sing-box caps 只能从渲染结果取（`AuditedConfig::static_caps`），
/// 这里按契约 §27.b 的表作答；平台此时不会提供 sing-box（`singboxRendererAvailable() == false`）。
#[cfg(not(feature = "singbox"))]
fn singbox_caps() -> KernelCaps {
    KernelCaps {
        kind: KernelKind::Singbox,
        reload_is_disruptive: true,
        runtime_mode_switch: true,
        group_kinds: vec!["select".into(), "url-test".into()],
        proxy_providers_api: false,
        rules_view: KernelRulesView::Canonical,
        geodata: KernelGeodata::RuleSetSrs,
        unsupported_node_types: vec![],
    }
}

#[cfg(feature = "singbox")]
pub(crate) mod singbox;

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn caps_come_from_the_desktop_adapters() {
        let m = kernel_caps(KernelKind::Mihomo);
        assert_eq!(m.kind, KernelKind::Mihomo);
        assert!(!m.reload_is_disruptive && m.runtime_mode_switch && m.proxy_providers_api);
        assert_eq!(m.rules_view, KernelRulesView::Native);
        assert_eq!(m.geodata, KernelGeodata::DatMmdb);
        for g in ["select", "url-test", "fallback", "load-balance"] {
            assert!(m.group_kinds.iter().any(|x| x == g), "{g}");
        }
        assert!(m.unsupported_node_types.iter().any(|t| t == "naive"), "桌面 release mihomo 不支持 naive");
        let s = kernel_caps(KernelKind::Singbox);
        assert_eq!(s.kind, KernelKind::Singbox);
        assert!(s.reload_is_disruptive && s.runtime_mode_switch && !s.proxy_providers_api);
        assert_eq!(s.group_kinds, vec!["select".to_string(), "url-test".to_string()]);
        assert_eq!((s.rules_view, s.geodata), (KernelRulesView::Canonical, KernelGeodata::RuleSetSrs));
        assert_eq!(singbox_renderer_available(), cfg!(feature = "singbox"));
    }

    #[cfg(feature = "singbox")]
    #[test]
    fn runtime_config_for_dispatches_by_kernel() {
        use crate::subs::FetchedSubscription;
        let d = tempfile::tempdir().unwrap();
        let core = crate::MobileCore::new(d.path().to_string_lossy().into()).unwrap();
        let f = FetchedSubscription { body: singbox::tests::SUB.into(), userinfo: None, now_millis: 1 };
        let sub = core.import_subscription("S".into(), None, f, 0, None).unwrap();
        let mut o = singbox::tests::opts(Some(9));
        o.kernel = None;
        let old = core.runtime_config(sub.id.clone(), o.clone()).unwrap();
        let m = core.runtime_config_for(sub.id.clone(), o.clone()).unwrap();
        assert_eq!((m.kernel, m.format), (KernelKind::Mihomo, ConfigFormat::Yaml));
        assert_eq!(m.text, old, "kernel = mihomo 与旧 runtimeConfig 一致");
        assert_eq!(m.controller, ControllerEndpoint { unix_path: Some("/data/zm.sock".into()), tcp: None, secret: None });
        assert!(m.dropped.is_empty());
        o.kernel = Some(KernelKind::Mihomo);
        assert_eq!(core.runtime_config_for(sub.id.clone(), o.clone()).unwrap().text, old);

        o.kernel = Some(KernelKind::Singbox);
        let e = core.runtime_config(sub.id.clone(), o.clone()).unwrap_err().to_string();
        assert!(e.contains("kernel_unsupported") && e.contains("runtimeConfigFor"), "{e}");
        let s = core.runtime_config_for(sub.id.clone(), o.clone()).unwrap();
        assert_eq!((s.kernel, s.format), (KernelKind::Singbox, ConfigFormat::Json));
        assert_eq!(s.controller.tcp.as_deref(), Some("127.0.0.1:19190"));
        assert_eq!(s.dropped.len(), 1);
        let j: serde_json::Value = serde_json::from_str(&s.text).unwrap();
        assert!(j["inbounds"].as_array().unwrap().iter().any(|i| i["type"] == "tun"));
        assert!(core.runtime_config_for("nope".into(), o).is_err());
    }

    #[cfg(feature = "singbox")]
    fn core_with(body: &str) -> (tempfile::TempDir, std::sync::Arc<crate::MobileCore>, String) {
        use crate::subs::FetchedSubscription;
        let d = tempfile::tempdir().unwrap();
        let core = crate::MobileCore::new(d.path().to_string_lossy().into()).unwrap();
        let f = FetchedSubscription { body: body.into(), userinfo: None, now_millis: 1 };
        let id = core.import_subscription("S".into(), None, f, 0, None).unwrap().id;
        (d, core, id)
    }

    /// §27.j ①：默认 DNS 设置（两个 DoH，§13）在 sing-box 下只用第一个，写进 notes；fallback 同理，渲染器仍拒绝时去掉。
    #[cfg(feature = "singbox")]
    #[test]
    fn default_dns_renders_with_first_nameserver_only() {
        let (_d, core, id) = core_with(singbox::tests::SUB);
        let mut o = singbox::tests::opts(None);
        o.dns.nameservers = vec!["https://dns.alidns.com/dns-query".into(), "https://doh.pub/dns-query".into()];
        let r = core.runtime_config_for(id.clone(), o.clone()).unwrap();
        assert!(r.notes.iter().any(|n| n == "dns: singbox uses first nameserver only"), "{:?}", r.notes);
        let j: serde_json::Value = serde_json::from_str(&r.text).unwrap();
        let servers = j["dns"]["servers"].to_string();
        assert!(servers.contains("dns.alidns.com") && !servers.contains("doh.pub"), "{servers}");
        // 一个上游：不改写、不加 note
        o.dns.nameservers.truncate(1);
        let r = core.runtime_config_for(id.clone(), o.clone()).unwrap();
        assert!(!r.notes.iter().any(|n| n.starts_with("dns: singbox uses first")), "{:?}", r.notes);
        // fallback：只留第一个仍被渲染器拒绝 → 去掉 fallback
        o.dns.nameservers = vec!["https://dns.alidns.com/dns-query".into(), "https://doh.pub/dns-query".into()];
        o.dns.fallback = vec!["https://1.0.0.1/dns-query".into(), "https://8.8.8.8/dns-query".into()];
        let r = core.runtime_config_for(id.clone(), o.clone()).unwrap();
        assert!(r.notes.iter().any(|n| n == "dns: singbox uses first nameserver only"), "{:?}", r.notes);
        assert!(r.notes.iter().any(|n| n == "dns: singbox ignores fallback"), "{:?}", r.notes);
        assert!(!r.text.contains("1.0.0.1") && !r.text.contains("8.8.8.8"));
        // 旧默认 fallback（§23.a）按空处理：不触发
        o.dns.fallback = crate::runtime_config::LEGACY_DEFAULT_FALLBACK.iter().map(|s| s.to_string()).collect();
        let r = core.runtime_config_for(id, o).unwrap();
        assert!(!r.notes.iter().any(|n| n.contains("fallback")), "{:?}", r.notes);
    }

    /// §27.j ②：GEOIP + http RULE-SET + proxy-provider 由平台拉取正文交回。
    #[cfg(feature = "singbox")]
    #[test]
    fn external_resources_are_fetched_by_the_platform() {
        let sub = singbox::tests::SUB
            .replace(
                "proxy-groups:\n",
                "proxy-providers:\n  p1: {type: http, url: 'https://p.example/sub?token=SECRET1', interval: 3600, size-limit: 4096}\n\
                 rule-providers:\n  ads: {type: http, behavior: domain, url: 'https://r.example/ads.yaml?token=SECRET2', interval: 600}\nproxy-groups:\n",
            )
            .replace("[AUTO, ss1, vm1, odd]", "[AUTO, ss1, vm1, odd], use: [p1]")
            .replace("  - MATCH,PROXY", "  - RULE-SET,ads,REJECT\n  - GEOIP,CN,DIRECT\n  - MATCH,PROXY");
        let (_d, core, id) = core_with(&sub);
        // GEOIP 按目标 IP 匹配：sing-box 下 core 关掉 fake-ip（§27.k，见 geoip_renders_with_real_ip）；这里直接用 redir-host
        let mut o = singbox::tests::opts(Some(9));
        o.dns.fake_ip = false;
        let mut m = o.clone();
        m.kernel = None;
        assert!(core.singbox_resources(id.clone(), m).unwrap().is_empty(), "mihomo 不需要");

        let res = core.singbox_resources(id.clone(), o.clone()).unwrap();
        assert_eq!(res.len(), 3, "{res:?}");
        let provider = res.iter().find(|r| r.kind == KernelResourceKind::ProxyProvider).unwrap();
        assert_eq!(provider.url, "https://p.example/sub?token=SECRET1");
        assert_eq!((provider.format.as_str(), provider.max_bytes, provider.interval_secs), ("yaml", Some(4096), 3600));
        assert!(provider.key.starts_with("proxy-provider:") && provider.mirror_url.is_none());
        let ads = res.iter().find(|r| r.url.contains("ads.yaml")).unwrap();
        assert_eq!((ads.kind, ads.format.as_str(), ads.behavior.as_deref(), ads.max_bytes), (KernelResourceKind::RuleSet, "yaml", Some("domain"), None));
        let geo = res.iter().find(|r| r.format == "srs").unwrap();
        assert_eq!(geo.url, "https://raw.githubusercontent.com/SagerNet/sing-geoip/rule-set/geoip-cn.srs", "桌面 submorph 的源");
        assert_eq!(geo.mirror_url.as_deref(), Some("https://testingcf.jsdelivr.net/gh/SagerNet/sing-geoip@rule-set/geoip-cn.srs"));
        assert!(geo.key.starts_with("rule-set:"));
        // key 稳定（与 secret / 端口无关），互不相同，不含地址
        let mut o2 = o.clone();
        o2.controller_port = Some(23456);
        assert_eq!(core.singbox_resources(id.clone(), o2).unwrap(), res);
        let mut keys: Vec<&str> = res.iter().map(|r| r.key.as_str()).collect();
        keys.dedup();
        assert_eq!(keys.len(), 3);
        assert!(res.iter().all(|r| !r.key.contains("example") && !r.key.contains("SECRET")));

        // 不给正文：列出缺的 key，不泄露地址
        let e = core.runtime_config_for(id.clone(), o.clone()).unwrap_err().to_string();
        assert!(e.contains("kernel_unsupported") && e.contains("singboxResources"), "{e}");
        for r in &res {
            assert!(e.contains(&r.key), "{e}");
        }
        assert!(!e.contains("SECRET") && !e.contains("example"), "{e}");
        // 只给一部分：只列缺的
        let body = |r: &KernelResource| -> Vec<u8> {
            match (r.kind, r.format.as_str()) {
                (KernelResourceKind::ProxyProvider, _) => {
                    b"proxies:\n  - {name: pp1, type: trojan, server: t.example.com, port: 443, password: pw, udp: true}\n".to_vec()
                }
                (_, "yaml") => b"payload:\n  - '+.ads.example'\n".to_vec(),
                // 桌面按内容解析 .srs（#2990），用桌面仓库里 sing-box rule-set compile 生成的 IP 样本
                (_, "srs") => SRS_IP.to_vec(),
                _ => unreachable!(),
            }
        };
        let partial: Vec<KernelResourceBody> = res.iter().take(1).map(|r| KernelResourceBody { key: r.key.clone(), bytes: body(r) }).collect();
        let e = core.runtime_config_for_with(id.clone(), o.clone(), partial).unwrap_err().to_string();
        assert!(!e.contains(&res[0].key) && e.contains(&res[1].key) && e.contains(&res[2].key), "{e}");

        let all: Vec<KernelResourceBody> = res.iter().map(|r| KernelResourceBody { key: r.key.clone(), bytes: body(r) }).collect();
        let r = core.runtime_config_for_with(id.clone(), o.clone(), all.clone()).unwrap();
        assert_eq!(r.files.len(), 1, "geoip-cn.srs 作为附件");
        let f = &r.files[0];
        assert!(f.relative_path.ends_with(".srs") && !f.relative_path.contains('/'), "{}", f.relative_path);
        assert_eq!(f.bytes, body(geo));
        let j: serde_json::Value = serde_json::from_str(&r.text).unwrap();
        let sets = j["route"]["rule_set"].as_array().unwrap();
        let local: Vec<&str> = sets.iter().filter(|s| s["type"] == "local").map(|s| s["path"].as_str().unwrap()).collect();
        assert_eq!(local, vec![f.relative_path.as_str()], "JSON 里的路径 = files 的相对路径：{sets:?}");
        assert!(sets.iter().all(|s| s["type"] != "remote"), "不再有远程规则集：{sets:?}");
        assert!(r.text.contains("pp1") && r.text.contains("ads.example"), "provider 节点与规则集已内联");
        assert!(!r.text.contains("SECRET"));

        // 超过 size-limit：拒绝（不截断）
        let mut big = all.clone();
        let i = res.iter().position(|r| r.kind == KernelResourceKind::ProxyProvider).unwrap();
        big[i].bytes = [big[i].bytes.clone(), vec![b'#'; 5000]].concat();
        let e = core.runtime_config_for_with(id.clone(), o.clone(), big).unwrap_err().to_string();
        assert!(e.contains("kernel_unsupported") && e.contains("size-limit"), "{e}");
        // 坏的 .srs
        let mut bad = all;
        let i = res.iter().position(|r| r.format == "srs").unwrap();
        bad[i].bytes = b"not srs".to_vec();
        let e = core.runtime_config_for_with(id, o, bad).unwrap_err().to_string();
        assert!(e.contains("kernel_unsupported") && e.contains("InvalidContent"), "{e}");
    }

    /// sing-box 1.14.10 `rule-set compile` 生成的 ip_cidr 规则集（桌面 #2990 的测试样本）。
    #[cfg(feature = "singbox")]
    const SRS_IP: &[u8] = include_bytes!("../../vendor/zephyr/crates/kernel/src/singbox/rules/fixtures/ip.srs");

    /// 给 sing-box 规则集请求交回合法的 .srs 正文。
    #[cfg(feature = "singbox")]
    fn srs_bodies(core: &crate::MobileCore, id: &str, o: &crate::runtime_config::RuntimeOptions) -> Vec<KernelResourceBody> {
        core.singbox_resources(id.into(), o.clone()).unwrap().into_iter().map(|r| KernelResourceBody { key: r.key, bytes: SRS_IP.to_vec() }).collect()
    }

    /// §27.k：默认设置（fakeIp true、两个 DoH）+ 订阅常见的 `GEOIP,CN,DIRECT`（无 no-resolve）、`MATCH,Proxy`、ss 节点（udp: true）：
    /// sing-box 下 core 改用 real-ip，桌面渲染通过，notes 记一行；mihomo 输出不变（仍 fake-ip）。
    #[cfg(feature = "singbox")]
    #[test]
    fn geoip_renders_with_real_ip() {
        let sub = "proxies:\n  - {name: ss1, type: ss, server: ss.example.com, port: 8388, cipher: aes-128-gcm, password: pw, udp: true}\n\
                   proxy-groups:\n  - {name: Proxy, type: select, proxies: [ss1]}\n\
                   rules:\n  - GEOIP,CN,DIRECT\n  - MATCH,Proxy\n";
        let (_d, core, id) = core_with(sub);
        let mut o = singbox::tests::opts(Some(9));
        o.dns.nameservers = vec!["https://dns.alidns.com/dns-query".into(), "https://doh.pub/dns-query".into()];
        assert!(o.dns.fake_ip);
        let r = core.runtime_config_for_with(id.clone(), o.clone(), srs_bodies(&core, &id, &o)).unwrap();
        assert!(r.notes.iter().any(|n| n == "dns: singbox uses real-ip (fake-ip off)"), "{:?}", r.notes);
        assert!(r.notes.iter().any(|n| n == "dns: singbox uses first nameserver only"), "{:?}", r.notes);
        assert_eq!(r.files.len(), 1, "geoip-cn.srs 附件");
        let j: serde_json::Value = serde_json::from_str(&r.text).unwrap();
        assert!(!j["dns"].to_string().contains("fakeip"), "{}", j["dns"]);
        // GEOIP,CN,DIRECT 保留为 geoip-cn 规则集 → DIRECT，且之前有 resolve 动作（real-ip 下先解析再按 IP 匹配，同 mihomo）
        let rules = j["route"]["rules"].as_array().unwrap();
        let geo = rules.iter().position(|r| r["rule_set"] == serde_json::json!(["geoip-cn"])).expect("geoip-cn 规则");
        assert_eq!(rules[geo]["outbound"], "DIRECT", "{}", rules[geo]);
        assert!(rules[..geo].iter().any(|r| r["action"] == "resolve"), "{rules:?}");
        assert_eq!(j["route"]["final"], "Proxy");

        // 用户已关 fake-ip：不改写、不加 note
        let mut off = o.clone();
        off.dns.fake_ip = false;
        let r = core.runtime_config_for_with(id.clone(), off.clone(), srs_bodies(&core, &id, &off)).unwrap();
        assert!(!r.notes.iter().any(|n| n.contains("real-ip")), "{:?}", r.notes);

        // mihomo：输出不变（仍 fake-ip，且与不带 kernel 的旧调用逐字相同）
        let mut m = o.clone();
        m.kernel = Some(KernelKind::Mihomo);
        let r = core.runtime_config_for(id.clone(), m.clone()).unwrap();
        assert!(!r.notes.iter().any(|n| n.contains("real-ip")), "{:?}", r.notes);
        let v: serde_yaml::Value = serde_yaml::from_str(&r.text).unwrap();
        assert_eq!(v["dns"]["enhanced-mode"].as_str(), Some("fake-ip"));
        assert_eq!(v["dns"]["fake-ip-range"].as_str(), Some("198.18.0.1/16"));
        m.kernel = None;
        assert_eq!(core.runtime_config_for(id, m).unwrap().text, r.text);
    }

    /// §27.k：订阅自己的 dns 段写了 fake-ip（含 fake-ip-range / fake-ip-filter，直接写或经 `<<` 继承）：覆盖层的 enhanced-mode 盖住它，
    /// sing-box 下同样是 real-ip，桌面渲染接受。
    #[cfg(feature = "singbox")]
    #[test]
    fn subscription_fake_ip_is_overridden_for_singbox() {
        let node = "proxies:\n  - {name: ss1, type: ss, server: ss.example.com, port: 8388, cipher: aes-128-gcm, password: pw, udp: true}\n\
                    proxy-groups:\n  - {name: Proxy, type: select, proxies: [ss1]}\n\
                    rules:\n  - GEOIP,CN,DIRECT\n  - MATCH,Proxy\n";
        let direct = format!(
            "dns:\n  enable: true\n  enhanced-mode: fake-ip\n  fake-ip-range: 198.18.0.1/16\n  fake-ip-filter: ['*.lan', '+.msftconnecttest.com']\n  nameserver: [223.5.5.5]\n{node}"
        );
        let inherited = format!(
            "base-dns: &d\n  enable: true\n  enhanced-mode: fake-ip\n  fake-ip-range: 198.18.0.1/16\n  fake-ip-filter: ['*.lan']\n\
             dns:\n  <<: *d\n  nameserver: [223.5.5.5]\n{node}"
        );
        for sub in [direct, inherited] {
            let (_d, core, id) = core_with(&sub);
            let o = singbox::tests::opts(Some(9));
            let r = core.runtime_config_for_with(id.clone(), o.clone(), srs_bodies(&core, &id, &o)).unwrap();
            assert!(r.notes.iter().any(|n| n == "dns: singbox uses real-ip (fake-ip off)"), "{:?}", r.notes);
            let j: serde_json::Value = serde_json::from_str(&r.text).unwrap();
            assert!(!j["dns"].to_string().contains("fakeip"), "{}", j["dns"]);
            // 用户关了 fake-ip 时订阅的 fake-ip 同样被盖住（不靠 note 才生效）
            let mut off = o.clone();
            off.dns.fake_ip = false;
            core.runtime_config_for_with(id.clone(), off.clone(), srs_bodies(&core, &id, &off)).unwrap();
            // mihomo 照旧 fake-ip
            let mut m = o.clone();
            m.kernel = Some(KernelKind::Mihomo);
            let v: serde_yaml::Value = serde_yaml::from_str(&core.runtime_config_for(id, m).unwrap().text).unwrap();
            assert_eq!(v["dns"]["enhanced-mode"].as_str(), Some("fake-ip"));
        }
    }

    /// 桌面 #2990：没写 udp: true 的节点做 MATCH 兜底时，桌面在 MATCH 前插 `NETWORK,UDP,REJECT` 照常渲染并报一条 finding；
    /// real-ip 改写不影响这条检查，finding 经 notes 交给平台。
    #[cfg(feature = "singbox")]
    #[test]
    fn real_ip_does_not_bypass_other_desktop_checks() {
        let sub = "proxies:\n  - {name: ss1, type: ss, server: ss.example.com, port: 8388, cipher: aes-128-gcm, password: pw}\n\
                   proxy-groups:\n  - {name: Proxy, type: select, proxies: [ss1]}\n\
                   rules:\n  - GEOIP,CN,DIRECT\n  - MATCH,Proxy\n";
        let (_d, core, id) = core_with(sub);
        let o = singbox::tests::opts(None);
        let r = core.runtime_config_for_with(id.clone(), o.clone(), srs_bodies(&core, &id, &o)).unwrap();
        assert_udp_rejected_before_final(&r, "Proxy");
    }

    #[cfg(feature = "singbox")]
    fn assert_udp_rejected_before_final(r: &RuntimeConfig, final_tag: &str) {
        assert!(r.notes.iter().any(|n| n.contains(zephyr_kernel::render::UDP_FALLBACK_REJECTED)), "{:?}", r.notes);
        let j: serde_json::Value = serde_json::from_str(&r.text).unwrap();
        assert_eq!(j["route"]["final"], final_tag);
        let rules = j["route"]["rules"].as_array().unwrap();
        let last = rules.last().unwrap();
        assert!(last["network"].to_string().contains("udp") && last["action"] == "reject", "{rules:?}");
    }

    /// §27.j ③ + 桌面 #2990：节点没写 udp: true（mihomo 默认不转发 UDP）且作为 MATCH 兜底：桌面在兜底前拒绝 UDP、照常渲染并报 finding；
    /// 只出现在非兜底规则时桌面把该规则限制为 TCP。
    #[cfg(feature = "singbox")]
    #[test]
    fn nodes_without_udp_follow_the_desktop_verdict() {
        let o = singbox::tests::opts(None);
        let node = "proxies:\n  - {name: ss1, type: ss, server: ss.example.com, port: 8388, cipher: aes-128-gcm, password: pw}\n";
        let (_d, core, id) = core_with(&format!("{node}proxy-groups:\n  - {{name: PROXY, type: select, proxies: [ss1]}}\nrules:\n  - MATCH,PROXY\n"));
        let r = core.runtime_config_for(id, o.clone()).unwrap();
        assert_udp_rejected_before_final(&r, "PROXY");
        let (_d, core, id) = core_with(&format!(
            "{node}proxy-groups:\n  - {{name: PROXY, type: select, proxies: [ss1]}}\nrules:\n  - DOMAIN,a.example,PROXY\n  - MATCH,DIRECT\n"
        ));
        let r = core.runtime_config_for(id, o).unwrap();
        let j: serde_json::Value = serde_json::from_str(&r.text).unwrap();
        let rule = j["route"]["rules"].as_array().unwrap().iter().find(|r| r["outbound"] == "PROXY").unwrap().clone();
        assert_eq!(rule["network"], serde_json::json!(["tcp"]), "{rule}");
    }
}
