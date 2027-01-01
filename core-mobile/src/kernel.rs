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
}
