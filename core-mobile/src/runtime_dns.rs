//! 规则模式 DNS 分流防泄漏（契约 §25）。
//!
//! 移植自桌面 `apps/desktop/src-tauri/src/runtime_dns.rs`（Zephyr 92b2d229、01be1ed6）里的纯函数部分。
//! 与桌面的差别：
//! - 桌面读运行中内核的 `/proxies`（选择器当前选中、自动组 `fixed`）判断某组最终是否走代理；
//!   移动端生成配置时内核未必在跑，只看订阅里的**静态**组：select 组看 `default-selected`，否则第一个成员；
//!   url-test / fallback / load-balance 组要求**每个**静态成员都走代理（与桌面不看实时数据时一致）。
//! - 桌面的 "geosite.dat 在不在" 看内核目录；移动端由调用方给（`RuntimeOptions.kernelHome` 里有 `GeoSite.dat`，
//!   或订阅本身已用到 geosite，即内核本来就必须有它）。
//! - 没有桌面的测速隐藏组；Zephyr 场景注入的组在挑 "兜底代理组" 时排在订阅自己的组之后。
//!
//! 触发：用户的国内 `nameserver` 与境外 `fallback`（§23.a 旧默认按空）都非空、境外列表全部可经代理
//! （非 system / dhcp / rcode / 回环；显式 `#拨号器` 必须是已知且走代理的组或节点），并且
//! MATCH 走代理、或能找到一个走代理的兜底组、或境外列表全部显式带了拨号器。

use serde_yaml::{Mapping, Value};
use std::collections::{HashMap, HashSet};
use zephyr_core::config::sanitizer::{merged_mapping_get, remove_keys_resolved};

/// 没有 geosite.dat 时代替 `geosite:cn` / `geosite:private` 的后缀策略（桌面同表），
/// 免得 mihomo 为 nameserver-policy 去下载 GeoSite.dat（§20 有界下载，失败报 `geodata missing:`）。
pub const FALLBACK_DOMESTIC_POLICY_PATTERNS: [&str; 8] = ["+.cn", "+.xn--fiqs8s", "+.xn--fiqz9s", "*.lan", "*.local", "*.localhost", "*.localdomain", "*.arpa"];

fn s(v: &str) -> Value {
    Value::String(v.into())
}

fn starts_with_ignore_ascii_case(text: &str, prefix: &str) -> bool {
    text.get(..prefix.len()).is_some_and(|head| head.eq_ignore_ascii_case(prefix))
}

fn non_empty(list: &[String]) -> Vec<String> {
    list.iter().map(|x| x.trim()).filter(|x| !x.is_empty()).map(String::from).collect()
}

fn non_empty_yaml_string_list(m: &Mapping, key: &str) -> Option<Vec<String>> {
    let items: Vec<String> = merged_mapping_get(m, key, 0)?
        .as_sequence()?
        .iter()
        .filter_map(|v| untagged(v).as_str())
        .map(str::trim)
        .filter(|x| !x.is_empty())
        .map(String::from)
        .collect();
    (!items.is_empty()).then_some(items)
}

fn seq(values: &[String]) -> Value {
    Value::Sequence(values.iter().map(|x| s(x)).collect())
}

fn untagged(v: &Value) -> &Value {
    let mut cur = v;
    while let Value::Tagged(t) = cur {
        cur = &t.value;
    }
    cur
}

fn is_builtin_non_proxy_target(t: &str) -> bool {
    matches!(t.trim().to_ascii_uppercase().as_str(), "DIRECT" | "REJECT" | "REJECT-DROP" | "PASS" | "COMPATIBLE")
}

fn is_non_proxy_node_type(kind: &str) -> bool {
    let n: String = kind.chars().filter(|c| !matches!(c, '-' | '_')).map(|c| c.to_ascii_lowercase()).collect();
    matches!(n.as_str(), "direct" | "reject" | "rejectdrop" | "pass" | "compatible" | "dns")
}

fn dns_server_requires_udp(server: &str) -> bool {
    let t = server.trim();
    if t.is_empty() || t.eq_ignore_ascii_case("system") || starts_with_ignore_ascii_case(t, "dhcp://") || starts_with_ignore_ascii_case(t, "rcode:") {
        return false;
    }
    let (raw_base, fragment) = t.split_once('#').unwrap_or((t, ""));
    let base = raw_base.trim();
    if starts_with_ignore_ascii_case(base, "https://") {
        // DoH 走 TCP，除非 `#h3=true` 强制 HTTP/3（QUIC/UDP）
        return fragment.split('&').map(str::trim).any(|p| decode_dialer(p).eq_ignore_ascii_case("h3=true"));
    }
    if starts_with_ignore_ascii_case(base, "tls://") || starts_with_ignore_ascii_case(base, "tcp://") {
        return false;
    }
    // udp:// quic:// h3:// 与裸 IP / host:port 在 mihomo 里走 UDP
    true
}

fn is_non_proxyable_dns_server(server: &str) -> bool {
    let t = server.trim();
    t.is_empty() || t.eq_ignore_ascii_case("system") || starts_with_ignore_ascii_case(t, "dhcp://") || starts_with_ignore_ascii_case(t, "rcode:")
}

fn is_loopback_dns_server(server: &str) -> bool {
    let t = server.trim();
    let no_frag = t.split_once('#').map_or(t, |(b, _)| b);
    let after_scheme = no_frag.split_once("://").map_or(no_frag, |(_, r)| r);
    let authority_raw = after_scheme.split(['/', '?']).next().unwrap_or("");
    let authority = authority_raw.rsplit_once('@').map_or(authority_raw, |(_, h)| h).trim();
    let host = if let Some(rest) = authority.strip_prefix('[') {
        rest.split_once(']').map_or(authority, |(ip, _)| ip)
    } else if authority.matches(':').count() == 1 {
        authority.split_once(':').map_or(authority, |(h, _)| h)
    } else {
        authority
    };
    host.trim_end_matches('.').eq_ignore_ascii_case("localhost") || host.parse::<std::net::IpAddr>().is_ok_and(|ip| ip.is_loopback() || ip.is_unspecified())
}

fn decode_dialer(raw: &str) -> String {
    let mut out = String::with_capacity(raw.len());
    let mut rest = raw;
    let mut pct = Vec::new();
    while !rest.is_empty() {
        let start = rest;
        pct.clear();
        while let Some(hex) = rest.strip_prefix('%').and_then(|x| x.get(..2)) {
            match u8::from_str_radix(hex, 16) {
                Ok(b) => {
                    pct.push(b);
                    rest = rest.get(3..).unwrap_or("");
                }
                Err(_) => break,
            }
        }
        if !pct.is_empty() {
            match std::str::from_utf8(&pct) {
                Ok(text) => out.push_str(text),
                Err(_) => out.push_str(&start[..start.len() - rest.len()]),
            }
            continue;
        }
        if let Some(ch) = rest.chars().next() {
            out.push(ch);
            rest = &rest[ch.len_utf8()..];
        }
    }
    out
}

fn encode_dialer(d: &str) -> String {
    let mut out = String::with_capacity(d.len());
    for ch in d.chars() {
        match ch {
            '%' => out.push_str("%25"),
            ' ' => out.push_str("%20"),
            _ => out.push(ch),
        }
    }
    out
}

/// mihomo 从左到右扫描 `#` 后的段，最后一个不含 `=` 的段是生效的拨号器（`#Proxy&DIRECT` → DIRECT；末尾空段清空拨号器）。
fn explicit_dns_dialer(server: &str) -> Option<String> {
    let (_, fragment) = server.trim().split_once('#')?;
    fragment.split('&').map(str::trim).rfind(|p| !p.contains('=')).filter(|p| !p.is_empty()).map(decode_dialer)
}

fn format_dns_base(base: &str) -> String {
    if !base.contains("://") && !base.starts_with('[') && base.matches(':').count() >= 2 {
        format!("[{base}]")
    } else {
        base.to_owned()
    }
}

/// 给 DNS 服务器加 `#拨号器`；已有显式拨号器的保持不动，`key=value` 选项（如 `h3=false`）保留在后面。
pub fn tag_dns_server_with_dialer(server: &str, dialer: &str) -> String {
    let t = server.trim();
    if is_non_proxyable_dns_server(t) {
        return t.to_owned();
    }
    let enc = encode_dialer(dialer);
    if let Some((base, fragment)) = t.split_once('#') {
        if explicit_dns_dialer(t).is_some() {
            return t.to_owned();
        }
        let opts: Vec<&str> = fragment.split('&').map(str::trim).filter(|p| !p.is_empty() && p.contains('=')).collect();
        let b = format_dns_base(base);
        return if opts.is_empty() { format!("{b}#{enc}") } else { format!("{b}#{enc}&{}", opts.join("&")) };
    }
    format!("{}#{enc}", format_dns_base(t))
}

fn tag_policy_value_with_dialer(v: &Value, dialer: &str) -> Value {
    match untagged(v) {
        Value::String(x) => s(&tag_dns_server_with_dialer(x, dialer)),
        Value::Sequence(items) => {
            Value::Sequence(items.iter().map(|i| untagged(i).as_str().map_or_else(|| i.clone(), |x| s(&tag_dns_server_with_dialer(x, dialer)))).collect())
        }
        _ => v.clone(),
    }
}

// ── 静态代理组解析（代替桌面的实时 /proxies） ─────────────────────────────

struct Groups<'a> {
    root: &'a Mapping,
}

impl<'a> Groups<'a> {
    fn find(&self, key: &str, name: &str) -> Option<&'a Mapping> {
        merged_mapping_get(self.root, key, 0)?
            .as_sequence()?
            .iter()
            .filter_map(|x| untagged(x).as_mapping())
            .find(|g| merged_mapping_get(g, "name", 0).and_then(|n| n.as_str()) == Some(name))
    }
    fn group(&self, name: &str) -> Option<&'a Mapping> {
        self.find("proxy-groups", name)
    }
    fn node(&self, name: &str) -> Option<&'a Mapping> {
        self.find("proxies", name)
    }
    fn has_providers(&self) -> bool {
        merged_mapping_get(self.root, "proxy-providers", 0).and_then(|v| v.as_mapping()).is_some_and(|p| !p.is_empty())
    }
    fn known(&self, target: &str) -> bool {
        target.eq_ignore_ascii_case("GLOBAL") || self.group(target).is_some() || self.node(target).is_some()
    }
}

fn group_has_dynamic_proxies(g: &Mapping) -> bool {
    merged_mapping_get(g, "use", 0).and_then(|v| v.as_sequence()).is_some_and(|l| !l.is_empty())
        || ["include-all", "include-all-proxies", "include-all-providers"]
            .into_iter()
            .any(|k| merged_mapping_get(g, k, 0).and_then(|v| v.as_bool()) == Some(true))
}

fn proxy_node_supports_udp(p: &Mapping) -> bool {
    let kind = merged_mapping_get(p, "type", 0).and_then(|v| v.as_str());
    let udp = merged_mapping_get(p, "udp", 0).and_then(|v| v.as_bool());
    match kind.map(str::to_ascii_lowercase).as_deref() {
        Some("http" | "ssh") => false,
        Some("ss" | "ssr" | "vmess" | "vless" | "trojan" | "socks5" | "snell") => udp == Some(true),
        _ => udp != Some(false),
    }
}

struct Resolver<'a> {
    g: Groups<'a>,
    require_udp: bool,
    /// 严格：select 组也要求**每个**静态成员都走代理（用户在 App 里切到任一成员都不会变直连）。§28 WebRTC 用。
    strict: bool,
    visiting: HashSet<String>,
    memo: HashMap<String, bool>,
}

impl<'a> Resolver<'a> {
    fn new(root: &'a Mapping, require_udp: bool) -> Self {
        Self { g: Groups { root }, require_udp, strict: false, visiting: HashSet::new(), memo: HashMap::new() }
    }

    fn group_accepts(g: &Mapping, members: Option<&Vec<Value>>, m: &str) -> bool {
        group_has_dynamic_proxies(g) || members.is_some_and(|l| l.iter().any(|x| x.as_str() == Some(m)))
    }

    fn group(&mut self, g: &'a Mapping) -> bool {
        if self.require_udp && merged_mapping_get(g, "disable-udp", 0).and_then(|v| v.as_bool()) == Some(true) {
            return false;
        }
        let kind = merged_mapping_get(g, "type", 0).and_then(|v| v.as_str());
        let members = merged_mapping_get(g, "proxies", 0).and_then(|v| v.as_sequence());
        if kind == Some("select") && !self.strict {
            let selected = merged_mapping_get(g, "default-selected", 0)
                .and_then(|v| v.as_str())
                .filter(|v| !v.is_empty() && Self::group_accepts(g, members, v))
                .or_else(|| members.and_then(|l| l.iter().find_map(|x| x.as_str())));
            return match selected {
                Some(sel) => self.target(sel),
                None => group_has_dynamic_proxies(g),
            };
        }
        // 自动组（url-test / fallback / load-balance）：健康检查会在成员间切换，每个静态成员都必须走代理
        let statics: Vec<&str> = members.map(|l| l.iter().filter_map(|x| x.as_str()).collect()).unwrap_or_default();
        if !statics.is_empty() {
            return statics.into_iter().all(|m| self.target(m));
        }
        group_has_dynamic_proxies(g)
    }

    fn target(&mut self, target: &str) -> bool {
        if target.is_empty() || is_builtin_non_proxy_target(target) {
            return false;
        }
        let key = if target.eq_ignore_ascii_case("GLOBAL") { "GLOBAL".to_string() } else { target.to_string() };
        if let Some(&c) = self.memo.get(&key) {
            return c;
        }
        if !self.visiting.insert(key.clone()) {
            return false;
        }
        let r = if key == "GLOBAL" {
            // 内建 GLOBAL 组只有显式写出来时能静态判断
            match self.g.group("GLOBAL") {
                Some(g) => self.group(g),
                None => false,
            }
        } else if let Some(g) = self.g.group(target) {
            self.group(g)
        } else if let Some(p) = self.g.node(target) {
            let kind = merged_mapping_get(p, "type", 0).and_then(|v| v.as_str());
            !kind.is_some_and(is_non_proxy_node_type) && (!self.require_udp || proxy_node_supports_udp(p))
        } else {
            // 可能是 proxy-providers 里的节点
            self.g.has_providers()
        };
        self.visiting.remove(&key);
        self.memo.insert(key, r);
        r
    }
}

fn target_resolves_to_proxy(root: &Mapping, target: &str, require_udp: bool) -> bool {
    Resolver::new(root, require_udp).target(target)
}

/// 严格版：目标的**任何**静态选择都走代理（select 组按全部成员判断，同自动组）。
fn target_always_proxy(root: &Mapping, target: &str, require_udp: bool) -> bool {
    let mut r = Resolver::new(root, require_udp);
    r.strict = true;
    r.target(target)
}

fn effective_match_rule_target(root: &Mapping) -> Option<String> {
    for rule in merged_mapping_get(root, "rules", 0)?.as_sequence()? {
        let Some(raw) = rule.as_str() else { continue };
        let mut parts = raw.split(',');
        let kind = parts.next().map_or("", str::trim);
        if kind.eq_ignore_ascii_case("MATCH") || kind.eq_ignore_ascii_case("FINAL") {
            return parts.next().map(str::trim).filter(|t| !t.is_empty()).map(String::from);
        }
    }
    None
}

fn is_safe_dns_dialer_name(name: &str) -> bool {
    // `#RULES` 是 mihomo 保留的 "跟随规则" 哨兵，不能当兜底拨号器
    !name.is_empty()
        && name.trim() == name
        && !name.chars().any(|c| matches!(c, '#' | '&' | '=' | '?') || c.is_control())
        && !name.eq_ignore_ascii_case("RULES")
}

/// MATCH 不走代理时给境外 DoH 挑的兜底拨号器：先 select 组、再自动组、最后单个节点；
/// `deprioritized`（Zephyr 场景注入的组）排在订阅自己的组之后。
fn fallback_proxy_target(root: &Mapping, require_udp: bool, deprioritized: &[String]) -> Option<String> {
    fallback_proxy_target_named(root, require_udp, deprioritized, is_safe_dns_dialer_name, false)
}

/// 同 [`fallback_proxy_target`]，名字合法性由调用方给（DNS 拨号器与规则目标的限制不同，桌面同）。
fn fallback_proxy_target_named(root: &Mapping, require_udp: bool, deprioritized: &[String], name_ok: fn(&str) -> bool, strict: bool) -> Option<String> {
    let groups: Vec<&Mapping> = merged_mapping_get(root, "proxy-groups", 0)
        .and_then(|v| v.as_sequence())
        .map(|l| l.iter().filter_map(|x| untagged(x).as_mapping()).collect())
        .unwrap_or_default();
    let name_of = |g: &Mapping| merged_mapping_get(g, "name", 0).and_then(|n| n.as_str()).map(String::from);
    for scene_pass in [false, true] {
        for types in [&["select"][..], &["url-test", "fallback", "load-balance"][..]] {
            for g in &groups {
                let kind = merged_mapping_get(g, "type", 0).and_then(|v| v.as_str());
                if !kind.is_some_and(|k| types.contains(&k)) || merged_mapping_get(g, "hidden", 0).and_then(|v| v.as_bool()) == Some(true) {
                    continue;
                }
                let Some(name) = name_of(g) else { continue };
                if deprioritized.contains(&name) != scene_pass || name.eq_ignore_ascii_case("GLOBAL") || is_builtin_non_proxy_target(&name) || !name_ok(&name) {
                    continue;
                }
                let ok = if strict { target_always_proxy(root, &name, require_udp) } else { target_resolves_to_proxy(root, &name, require_udp) };
                if ok {
                    return Some(name);
                }
            }
        }
    }
    for p in merged_mapping_get(root, "proxies", 0)?.as_sequence()?.iter().filter_map(|x| untagged(x).as_mapping()) {
        let kind = merged_mapping_get(p, "type", 0).and_then(|v| v.as_str());
        if kind.is_some_and(is_non_proxy_node_type) || (require_udp && !proxy_node_supports_udp(p)) {
            continue;
        }
        let Some(name) = merged_mapping_get(p, "name", 0).and_then(|n| n.as_str()) else { continue };
        if !name.eq_ignore_ascii_case("GLOBAL") && !is_builtin_non_proxy_target(name) && name_ok(name) {
            return Some(name.to_owned());
        }
    }
    None
}

fn dns_server_eligible_for_split(root: &Mapping, server: &str) -> bool {
    if is_non_proxyable_dns_server(server) || is_loopback_dns_server(server) {
        return false;
    }
    if let Some(d) = explicit_dns_dialer(server) {
        // 未知的 `#name` 在 mihomo 里当网卡名（直连），只接受已知且走代理的拨号器
        let g = Groups { root };
        return !d.eq_ignore_ascii_case("RULES") && g.known(&d) && target_resolves_to_proxy(root, &d, dns_server_requires_udp(server));
    }
    true
}

// ── nameserver-policy ───────────────────────────────────────────────────

fn is_geosite_segment(part: &str) -> bool {
    part.split_once(':').is_some_and(|(p, _)| p.trim().eq_ignore_ascii_case("geosite"))
}

/// 去掉策略键里的 geosite 段；整键以 `geosite:` 开头时（`geosite:cn,private`）裸分类名一并去掉。
pub fn strip_geosite_segments(raw: &str) -> Option<String> {
    let whole = is_geosite_segment(raw.trim());
    let kept: Vec<&str> = raw
        .split(',')
        .map(str::trim)
        .filter(|p| !p.is_empty())
        .filter(|p| !is_geosite_segment(p))
        .filter(|p| !(whole && !p.contains(['.', '*', '+', ':'])))
        .collect();
    (!kept.is_empty()).then(|| kept.join(","))
}

fn policy_contains_geosite_category(policy: &Mapping, category: &str) -> bool {
    policy.keys().any(|k| {
        untagged(k).as_str().is_some_and(|raw| {
            let t = raw.trim();
            if t.split_once(':')
                .is_some_and(|(p, rest)| p.trim().eq_ignore_ascii_case("geosite") && rest.split(',').any(|i| i.trim().eq_ignore_ascii_case(category)))
            {
                return true;
            }
            t.split(',')
                .any(|part| part.split_once(':').is_some_and(|(p, v)| p.trim().eq_ignore_ascii_case("geosite") && v.trim().eq_ignore_ascii_case(category)))
        })
    })
}

fn policy_contains_exact_pattern(policy: &Mapping, pattern: &str) -> bool {
    policy.keys().any(|k| untagged(k).as_str().is_some_and(|raw| raw.split(',').any(|p| p.trim().eq_ignore_ascii_case(pattern))))
}

/// YAML 1.1 合并键展开：先应用 `<<` 来源（序列里靠前的优先），再盖上显式键。
pub(crate) fn flatten_merge_keys(entries: &Mapping, depth: usize, out: &mut Mapping) {
    if depth >= 16 {
        return;
    }
    for (k, merged) in entries {
        if untagged(k).as_str() != Some("<<") {
            continue;
        }
        match untagged(merged) {
            Value::Mapping(src) => flatten_merge_keys(src, depth + 1, out),
            Value::Sequence(srcs) => {
                for src in srcs.iter().rev() {
                    if let Value::Mapping(m) = untagged(src) {
                        flatten_merge_keys(m, depth + 1, out);
                    }
                }
            }
            _ => {}
        }
    }
    for (k, v) in entries {
        if untagged(k).as_str() == Some("<<") {
            continue;
        }
        // 显式键盖过继承来的同名键（含带标签的写法）
        let name = untagged(k).as_str().map(String::from);
        if let Some(n) = &name {
            out.retain(|ok, _| untagged(ok).as_str() != Some(n.as_str()));
        }
        out.insert(k.clone(), v.clone());
    }
}

fn insert_filtered_policy_entries(target: &mut Mapping, entries: &Mapping, has_geosite: bool, default_dialer: Option<&str>) {
    let mut flat = Mapping::new();
    flatten_merge_keys(entries, 0, &mut flat);
    for (k, v) in &flat {
        let key = match untagged(k).as_str() {
            Some(raw) if !has_geosite && raw.split(',').any(is_geosite_segment) => match strip_geosite_segments(raw) {
                Some(rest) => s(&rest),
                None => continue,
            },
            Some(raw) if matches!(k, Value::Tagged(_)) => s(raw),
            _ => k.clone(),
        };
        let val = default_dialer.map_or_else(|| v.clone(), |d| tag_policy_value_with_dialer(v, d));
        target.insert(key, val);
    }
}

fn build_anti_leak_nameserver_policy(
    domestic: &[String],
    profile_policy: Option<&Mapping>,
    has_geosite: bool,
    profile_default_dialer: Option<&str>,
) -> Mapping {
    let direct: Vec<String> = domestic.iter().map(|x| tag_dns_server_with_dialer(x, "DIRECT")).collect();
    let dseq = seq(&direct);
    let mut policy = Mapping::new();
    // 订阅自己的策略排在生成的默认值前面（分域 / 内网解析优先）
    if let Some(p) = profile_policy {
        insert_filtered_policy_entries(&mut policy, p, has_geosite, profile_default_dialer);
    }
    if has_geosite {
        for cat in ["cn", "private"] {
            if !policy_contains_geosite_category(&policy, cat) {
                policy.insert(s(&format!("geosite:{cat}")), dseq.clone());
            }
        }
    } else {
        for pat in FALLBACK_DOMESTIC_POLICY_PATTERNS {
            if !policy_contains_exact_pattern(&policy, pat) {
                policy.insert(s(pat), dseq.clone());
            }
        }
    }
    policy
}

fn ensure_non_empty_dns_list(dns: &mut Mapping, key: &str, servers: &[String]) -> bool {
    if non_empty_yaml_string_list(dns, key).is_none() {
        remove_keys_resolved(dns, &[key]);
        dns.insert(s(key), seq(servers));
        return true;
    }
    false
}

fn strip_geosite_from_policy_key(dns: &mut Mapping, key: &str) {
    let Some(entries) = merged_mapping_get(dns, key, 0).and_then(|v| untagged(v).as_mapping()).cloned() else { return };
    let mut filtered = Mapping::new();
    insert_filtered_policy_entries(&mut filtered, &entries, false, None);
    remove_keys_resolved(dns, &[key]);
    if !filtered.is_empty() {
        dns.insert(s(key), Value::Mapping(filtered));
    }
}

/// 订阅本身是否已经要用 GeoSite.dat（规则或 DNS 策略里有 geosite）。用到了说明内核本来就必须有它，
/// 再加 `geosite:cn` / `geosite:private` 不会多出下载。
pub fn config_uses_geosite(root: &Mapping) -> bool {
    let rules = merged_mapping_get(root, "rules", 0).and_then(|v| v.as_sequence()).map(|l| {
        l.iter().filter_map(|x| x.as_str()).any(|r| {
            let mut p = r.split(',');
            p.next().is_some_and(|k| k.trim().eq_ignore_ascii_case("GEOSITE"))
        })
    });
    if rules == Some(true) {
        return true;
    }
    let Some(dns) = merged_mapping_get(root, "dns", 0).and_then(|v| untagged(v).as_mapping()) else { return false };
    ["nameserver-policy", "proxy-server-nameserver-policy"].into_iter().any(|k| {
        merged_mapping_get(dns, k, 0).and_then(|v| untagged(v).as_mapping()).is_some_and(|m| {
            let mut flat = Mapping::new();
            flatten_merge_keys(m, 0, &mut flat);
            flat.keys().any(|key| untagged(key).as_str().is_some_and(|raw| raw.split(',').any(is_geosite_segment)))
        })
    })
}

/// 分流防泄漏的结果（给测试 / 日志看）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum DnsMode {
    /// 没触发：nameserver / fallback 照用户设置
    Compat,
    /// 触发；Some = MATCH 不走代理时给境外 DoH 加的 `#组名`
    Split(Option<String>),
}

/// 在最终运行配置（订阅 + 覆盖层 + 场景计划已合并，`dns` 已展开合并键）上应用分流防泄漏。
/// `domestic` / `overseas` 是用户设置里的 nameserver / 生效 fallback。
pub fn apply(root: &mut Mapping, domestic: &[String], overseas: &[String], has_geosite: bool, deprioritized: &[String]) -> DnsMode {
    let domestic = non_empty(domestic);
    let overseas = non_empty(overseas);
    let mode = decide(root, &domestic, &overseas, deprioritized);
    let Some(Value::Mapping(dns)) = root.get_mut(s("dns")) else { return DnsMode::Compat };
    match &mode {
        DnsMode::Split(group) => apply_split(dns, &domestic, &overseas, group.as_deref(), has_geosite),
        DnsMode::Compat => {
            // mihomo：respect-rules 开着而 proxy-server-nameserver 为空 → 整份配置加载失败。
            // 订阅自带 respect-rules: true 时用（被 Zephyr 设置替换后的）nameserver 补上（01be1ed6）。
            if dns.get(s("respect-rules")).and_then(|v| v.as_bool()) == Some(true) {
                if let Some(ns) = non_empty_yaml_string_list(dns, "nameserver") {
                    ensure_non_empty_dns_list(dns, "proxy-server-nameserver", &ns);
                }
            }
        }
    }
    mode
}

fn decide(root: &Mapping, domestic: &[String], overseas: &[String], deprioritized: &[String]) -> DnsMode {
    if domestic.is_empty() || overseas.is_empty() || !overseas.iter().all(|x| dns_server_eligible_for_split(root, x)) {
        return DnsMode::Compat;
    }
    if overseas.iter().all(|x| explicit_dns_dialer(x).is_some()) {
        return DnsMode::Split(None);
    }
    let require_udp = overseas.iter().filter(|x| explicit_dns_dialer(x).is_none()).any(|x| dns_server_requires_udp(x));
    let match_proxy = effective_match_rule_target(root).is_some_and(|t| target_resolves_to_proxy(root, &t, require_udp));
    if match_proxy {
        return DnsMode::Split(None);
    }
    match fallback_proxy_target(root, require_udp, deprioritized) {
        Some(g) => DnsMode::Split(Some(g)),
        None => DnsMode::Compat,
    }
}

fn apply_split(dns: &mut Mapping, domestic: &[String], overseas: &[String], group: Option<&str>, has_geosite: bool) {
    if !has_geosite {
        strip_geosite_from_policy_key(dns, "proxy-server-nameserver-policy");
    }
    ensure_non_empty_dns_list(dns, "proxy-server-nameserver", domestic);
    if ensure_non_empty_dns_list(dns, "direct-nameserver", domestic) && merged_mapping_get(dns, "direct-nameserver-follow-policy", 0).is_none() {
        dns.insert(s("direct-nameserver-follow-policy"), Value::Bool(true));
    }
    let profile_had_respect_rules = merged_mapping_get(dns, "respect-rules", 0).and_then(|v| v.as_bool()) == Some(true);
    remove_keys_resolved(dns, &["respect-rules", "fallback", "fallback-filter"]);
    dns.insert(s("respect-rules"), Value::Bool(true));
    let remote: Vec<String> = match group {
        Some(g) => overseas.iter().map(|x| tag_dns_server_with_dialer(x, g)).collect(),
        None => overseas.to_vec(),
    };
    remove_keys_resolved(dns, &["nameserver"]);
    dns.insert(s("nameserver"), seq(&remote));
    let profile_policy = merged_mapping_get(dns, "nameserver-policy", 0).and_then(|v| untagged(v).as_mapping()).cloned();
    // 订阅原来没开 respect-rules：它的策略服务器原本是直连拨号，开了之后要显式 `#DIRECT` 才保持原样
    let merged = build_anti_leak_nameserver_policy(domestic, profile_policy.as_ref(), has_geosite, (!profile_had_respect_rules).then_some("DIRECT"));
    remove_keys_resolved(dns, &["nameserver-policy"]);
    dns.insert(s("nameserver-policy"), Value::Mapping(merged));
}

// ── WebRTC 防泄漏（契约 §28，移植桌面 92b2d229 `inject_webrtc_leak_protection_rules`） ──────────

/// 规则模式下 STUN（WebRTC 取公网地址）常用的 UDP 端口：3478（RFC 5389 默认）、19302（Google STUN）。桌面同表。
pub const WEBRTC_STUN_UDP_PORTS: [u16; 2] = [3478, 19302];

/// mihomo 规则目标名能否原样写进 `AND,(...),<target>`：非空、两端无空白、无逗号与控制字符（桌面 `is_valid_mihomo_rule_target`）。
fn is_valid_rule_target(name: &str) -> bool {
    !name.is_empty() && name.trim() == name && !name.contains(',') && !name.chars().any(char::is_control)
}

/// STUN 规则改走的目标：MATCH 目标，否则兜底组（同 §25 的挑法），最后单个节点；都要求支持 UDP。
/// 与桌面的差别：桌面读运行中内核 `/proxies` 看选择器**当前**选中谁；移动端生成配置时看不到，而用户之后可在 App 里
/// 切换任一 select 组（不重新生成规则，`store-selected` 还会记住）。所以这里要求目标**严格**走代理：select 组的每个
/// 静态成员都走代理（含 `DIRECT` 成员的组不选），否则把 STUN 绑到一个之后可能被切成直连的组上，反而比不开更漏。
fn proxy_target_for_webrtc_rules(root: &Mapping, deprioritized: &[String]) -> Option<String> {
    let g = Groups { root };
    effective_match_rule_target(root)
        .filter(|t| is_valid_rule_target(t) && g.known(t) && target_always_proxy(root, t, true))
        .or_else(|| fallback_proxy_target_named(root, true, deprioritized, is_valid_rule_target, true))
}

fn normalize_rule_tokens(rule: &str) -> String {
    rule.chars().filter(|c| !c.is_ascii_whitespace()).collect::<String>().to_ascii_uppercase()
}

/// 这条规则是否已"保护"某个 STUN 端口（UDP + 该端口 → REJECT / 走代理的目标）。DIRECT / PASS / COMPATIBLE 不算。
fn protected_stun_udp_port(root: &Mapping, rule: &str) -> Option<u16> {
    let normalized = normalize_rule_tokens(rule);
    for port in WEBRTC_STUN_UDP_PORTS {
        let and_prefix = format!("AND,((NETWORK,UDP),(DST-PORT,{port})),");
        let reversed_prefix = format!("AND,((DST-PORT,{port}),(NETWORK,UDP)),");
        let bare_prefix = format!("DST-PORT,{port},");
        let raw_target = if normalized.starts_with(&and_prefix) || normalized.starts_with(&reversed_prefix) {
            rule.rsplit_once("))").and_then(|(_, tail)| tail.trim_start().strip_prefix(',')).and_then(|tail| tail.split(',').next()).map_or("", str::trim)
        } else if normalized.starts_with(&bare_prefix) {
            rule.split(',').nth(2).map_or("", str::trim)
        } else {
            continue;
        };
        let upper = raw_target.to_ascii_uppercase();
        if upper.is_empty() || matches!(upper.as_str(), "DIRECT" | "PASS" | "COMPATIBLE") {
            return None;
        }
        if matches!(upper.as_str(), "REJECT" | "REJECT-DROP") || target_always_proxy(root, raw_target, true) {
            return Some(port);
        }
        return None;
    }
    None
}

/// 只认 `rules` **最前面**连续的保护规则（中间夹了别的规则就可能被它先命中）。
fn leading_protected_stun_ports(root: &Mapping, rules: &[Value]) -> Vec<u16> {
    let mut out = Vec::new();
    for r in rules {
        let Some(port) = untagged(r).as_str().and_then(|x| protected_stun_udp_port(root, x)) else { break };
        out.push(port);
    }
    out
}

/// 最终运行配置的 `rules` 最前面是否已有覆盖全部 STUN 端口的保护规则（测试 / 诊断用，对照桌面 `rules_protect_webrtc`）。
pub fn rules_protect_webrtc(root: &Mapping) -> bool {
    let Some(rules) = merged_mapping_get(root, "rules", 0).and_then(|v| v.as_sequence()) else { return false };
    let protected = leading_protected_stun_ports(root, rules);
    WEBRTC_STUN_UDP_PORTS.iter().all(|p| protected.contains(p))
}

/// 在 `rules` 最前面插入 `AND,((NETWORK,UDP),(DST-PORT,<port>)),<代理目标>`（3478、19302），
/// 让规则模式下的 WebRTC STUN 探测不能经直连规则暴露真实出口 IP，同时语音 / 视频通话仍可用（走代理，不是 REJECT）。
/// 找不到走代理且支持 UDP 的目标、或没有规则时不改；已在最前面受保护的端口不重复插（幂等）。返回插入的条数。
pub fn inject_webrtc_leak_protection_rules(root: &mut Mapping, deprioritized: &[String]) -> usize {
    let Some(target) = proxy_target_for_webrtc_rules(root, deprioritized) else { return 0 };
    let existing: Vec<Value> = match merged_mapping_get(root, "rules", 0).and_then(|v| v.as_sequence()) {
        Some(l) if !l.is_empty() => l.clone(),
        _ => return 0,
    };
    let already = leading_protected_stun_ports(root, &existing);
    let mut rules: Vec<Value> =
        WEBRTC_STUN_UDP_PORTS.iter().filter(|p| !already.contains(p)).map(|p| s(&format!("AND,((NETWORK,UDP),(DST-PORT,{p})),{target}"))).collect();
    let n = rules.len();
    if n == 0 {
        return 0;
    }
    rules.extend(existing);
    remove_keys_resolved(root, &["rules"]);
    root.insert(s("rules"), Value::Sequence(rules));
    n
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn tag_dns_server_with_dialer_handles_uri_and_special_forms() {
        let t = tag_dns_server_with_dialer;
        assert_eq!(t("https://doh.pub/dns-query", "DIRECT"), "https://doh.pub/dns-query#DIRECT");
        assert_eq!(t("tls://223.5.5.5", "DIRECT"), "tls://223.5.5.5#DIRECT");
        assert_eq!(t("223.5.5.5", "DIRECT"), "223.5.5.5#DIRECT");
        assert_eq!(t("[2400:3200::1]", "DIRECT"), "[2400:3200::1]#DIRECT");
        assert_eq!(t("2400:3200::1", "DIRECT"), "[2400:3200::1]#DIRECT");
        assert_eq!(t("https://doh.pub/dns-query#Custom", "DIRECT"), "https://doh.pub/dns-query#Custom");
        assert_eq!(t("https://dns.google/dns-query#h3=false", "Proxy"), "https://dns.google/dns-query#Proxy&h3=false");
        assert_eq!(t("https://dns.google/dns-query#disable-ipv6=true&h3=false", "Proxy"), "https://dns.google/dns-query#Proxy&disable-ipv6=true&h3=false");
        assert_eq!(t("https://dns.google/dns-query#Custom&h3=false", "Proxy"), "https://dns.google/dns-query#Custom&h3=false");
        assert_eq!(t("https://dns.google/dns-query", "50% Proxy"), "https://dns.google/dns-query#50%25%20Proxy");
        assert_eq!(t("https://dns.google/dns-query#h3=false", "100%20off"), "https://dns.google/dns-query#100%2520off&h3=false");
        assert_eq!(t("system", "DIRECT"), "system");
        assert_eq!(t("dhcp://en0", "DIRECT"), "dhcp://en0");
        assert_eq!(t("rcode:refused", "DIRECT"), "rcode:refused");
    }

    #[test]
    fn strip_geosite_segments_keeps_literals() {
        assert_eq!(strip_geosite_segments("geosite:cn,private"), None);
        assert_eq!(strip_geosite_segments("geosite:cn,+.corp.example").as_deref(), Some("+.corp.example"));
        assert_eq!(strip_geosite_segments("+.corp.example,geosite:cn,printer").as_deref(), Some("+.corp.example,printer"));
    }

    #[test]
    fn dialer_parsing_and_loopback() {
        assert_eq!(explicit_dns_dialer("https://x/dns-query#Proxy&DIRECT").as_deref(), Some("DIRECT"));
        assert_eq!(explicit_dns_dialer("https://x/dns-query#Proxy&"), None);
        assert_eq!(explicit_dns_dialer("https://x/dns-query#%F0%9F%9A%80%20Node").as_deref(), Some("🚀 Node"));
        assert!(is_loopback_dns_server("127.0.0.1:5353"));
        assert!(is_loopback_dns_server("https://localhost/dns-query"));
        assert!(is_loopback_dns_server("[::1]:53"));
        assert!(!is_loopback_dns_server("https://dns.google/dns-query"));
        assert!(dns_server_requires_udp("1.1.1.1"));
        assert!(dns_server_requires_udp("https://dns.google/dns-query#h3=true"));
        assert!(!dns_server_requires_udp("https://dns.google/dns-query"));
        assert!(!dns_server_requires_udp("tls://8.8.8.8"));
    }

    #[test]
    fn static_group_resolution() {
        let root: Value = serde_yaml::from_str(
            "proxies:\n  - {name: U, type: hysteria2, server: 192.0.2.1, port: 443}\n  - {name: H, type: http, server: 192.0.2.2, port: 80}\n\
             proxy-groups:\n  - {name: S, type: select, proxies: [DIRECT, U], default-selected: U}\n  - {name: F, type: fallback, proxies: [U, DIRECT]}\n  - {name: Hs, type: select, proxies: [H]}\n  - {name: Loop, type: select, proxies: [Loop]}\n",
        )
        .unwrap();
        let m = root.as_mapping().unwrap();
        assert!(target_resolves_to_proxy(m, "S", true), "default-selected 优先于第一个成员");
        assert!(!target_resolves_to_proxy(m, "F", false), "自动组含 DIRECT 成员不算走代理");
        assert!(target_resolves_to_proxy(m, "Hs", false));
        assert!(!target_resolves_to_proxy(m, "Hs", true), "HTTP 节点不承载 UDP");
        assert!(!target_resolves_to_proxy(m, "Loop", false));
        assert!(!target_resolves_to_proxy(m, "GLOBAL", false), "隐式 GLOBAL 静态无法判断");
        assert!(!target_resolves_to_proxy(m, "Typo", false), "未知目标且无 proxy-providers");
    }

    #[test]
    fn apply_without_geosite_strips_profile_geosite_entries() {
        // 直接调用（runtime_config 里订阅用了 geosite 就视为有 GeoSite.dat，走不到这条路径）
        let mut root: Value = serde_yaml::from_str(
            "dns:\n  enable: true\n  nameserver: [https://doh.pub/dns-query]\n  respect-rules: false\n  nameserver-policy:\n    'geosite:cn,+.corp.example': 10.0.0.53\n    !custom 'geosite:private': 10.0.0.54\n    '+.cn,+.example.internal': 10.0.0.55\n  proxy-server-nameserver-policy:\n    'geosite:cn': [223.5.5.5]\n    '+.example.org': [119.29.29.29]\n\
             proxies:\n  - {name: P, type: hysteria2, server: 192.0.2.1, port: 443}\nrules:\n  - MATCH,P\n",
        )
        .unwrap();
        let m = root.as_mapping_mut().unwrap();
        let mode = apply(m, &["https://doh.pub/dns-query".into()], &["https://dns.google/dns-query".into()], false, &[]);
        assert_eq!(mode, DnsMode::Split(None));
        let dns = &root["dns"];
        let p = dns["nameserver-policy"].as_mapping().unwrap();
        assert_eq!(p.get(s("+.corp.example")).and_then(|v| v.as_str()), Some("10.0.0.53#DIRECT"));
        assert!(!p.keys().any(|k| untagged(k).as_str().is_some_and(|x| x.contains("geosite"))), "{p:?}");
        assert!(p.get(s("+.cn")).is_none(), "逗号键里已有 +.cn 不再重复加");
        assert!(p.get(s("*.local")).is_some());
        let pp = dns["proxy-server-nameserver-policy"].as_mapping().unwrap();
        assert!(pp.get(s("geosite:cn")).is_none() && pp.get(s("+.example.org")).is_some());
    }

    // ── §28 WebRTC 防泄漏（对照桌面 runtime_dns.rs 92b2d229 的测试） ─────────────

    fn webrtc(src: &str) -> (Mapping, usize) {
        let mut m: Mapping = serde_yaml::from_str(src).unwrap();
        let n = inject_webrtc_leak_protection_rules(&mut m, &[]);
        (m, n)
    }

    fn rules_of(m: &Mapping) -> Vec<String> {
        m.get(s("rules")).unwrap().as_sequence().unwrap().iter().filter_map(|x| x.as_str().map(String::from)).collect()
    }

    const JP: &str = "proxies:\n  - {name: JP-01, type: hysteria2, server: 192.0.2.10, port: 443}\n";

    #[test]
    fn webrtc_rules_prepend_using_match_proxy_target() {
        let (m, n) = webrtc(&format!(
            "mode: rule\n{JP}proxy-groups:\n  - {{name: YKKCLOUD, type: select, proxies: [JP-01]}}\nrules:\n  - DOMAIN-SUFFIX,bilibili.com,DIRECT\n  - GEOIP,CN,DIRECT\n  - MATCH,YKKCLOUD\n"
        ));
        assert_eq!(n, 2);
        assert_eq!(
            rules_of(&m),
            vec![
                "AND,((NETWORK,UDP),(DST-PORT,3478)),YKKCLOUD",
                "AND,((NETWORK,UDP),(DST-PORT,19302)),YKKCLOUD",
                "DOMAIN-SUFFIX,bilibili.com,DIRECT",
                "GEOIP,CN,DIRECT",
                "MATCH,YKKCLOUD",
            ]
        );
        assert!(rules_protect_webrtc(&m));
    }

    #[test]
    fn webrtc_rules_fall_back_to_primary_proxy_group_when_match_is_direct() {
        let (m, _) = webrtc(&format!(
            "mode: rule\n{JP}proxy-groups:\n  - {{name: AdBlock, type: select, proxies: [REJECT, DIRECT]}}\n  - {{name: '🚀 节点选择', type: select, proxies: [JP-01, DIRECT]}}\nrules:\n  - DOMAIN-SUFFIX,google.com,🚀 节点选择\n  - MATCH,DIRECT\n"
        ));
        // 桌面在这里选 "🚀 节点选择"（读运行中选择）；移动端严格：含 DIRECT 成员的组可能被用户切成直连，改用单个 UDP 节点
        let r = rules_of(&m);
        assert_eq!(r[0], "AND,((NETWORK,UDP),(DST-PORT,3478)),JP-01");
        assert_eq!(r[1], "AND,((NETWORK,UDP),(DST-PORT,19302)),JP-01");
        // 有全走代理的组时优先用组
        let (m, _) = webrtc(&format!(
            "{JP}proxy-groups:\n  - {{name: '🚀 节点选择', type: select, proxies: [JP-01, DIRECT]}}\n  - {{name: Auto, type: url-test, proxies: [JP-01]}}\nrules:\n  - MATCH,DIRECT\n"
        ));
        assert_eq!(rules_of(&m)[0], "AND,((NETWORK,UDP),(DST-PORT,3478)),Auto");
    }

    #[test]
    fn webrtc_never_targets_a_selector_that_can_be_switched_to_direct() {
        // 审阅（#364）：原订阅 `NETWORK,UDP,JP` 已让 UDP 走代理；若把 STUN 绑到 Media [JP, DIRECT]，用户在 App 里把
        // Media 切成 DIRECT 后 STUN 反而直连。严格判断下不选 Media，也不选可切成 DIRECT 的 MATCH 组。
        let (m, _) = webrtc(&format!(
            "{JP}proxy-groups:\n  - {{name: Media, type: select, proxies: [JP-01, DIRECT]}}\n  - {{name: Final, type: select, proxies: [Media, DIRECT]}}\nrules:\n  - NETWORK,UDP,JP-01\n  - MATCH,Final\n"
        ));
        let r = rules_of(&m);
        assert_eq!(r[0], "AND,((NETWORK,UDP),(DST-PORT,3478)),JP-01");
        assert_eq!(r[1], "AND,((NETWORK,UDP),(DST-PORT,19302)),JP-01");
        // 已有的 STUN 规则指向可切成直连的组：不算已保护
        let m: Mapping = serde_yaml::from_str(&format!(
            "{JP}proxy-groups:\n  - {{name: Media, type: select, proxies: [JP-01, DIRECT]}}\nrules:\n  - DST-PORT,3478,Media\n  - MATCH,Media\n"
        ))
        .unwrap();
        assert_eq!(protected_stun_udp_port(&m, "DST-PORT,3478,Media"), None);
    }

    #[test]
    fn webrtc_rules_are_idempotent_and_respect_existing_port_rules() {
        let mut m: Mapping = serde_yaml::from_str(&format!(
            "mode: rule\n{JP}proxy-groups:\n  - {{name: Proxy, type: select, proxies: [JP-01]}}\nrules:\n  - AND,((DST-PORT,3478),(NETWORK,UDP)),REJECT\n  - MATCH,Proxy\n"
        ))
        .unwrap();
        assert_eq!(inject_webrtc_leak_protection_rules(&mut m, &[]), 1);
        assert_eq!(inject_webrtc_leak_protection_rules(&mut m, &[]), 0);
        assert_eq!(rules_of(&m), vec!["AND,((NETWORK,UDP),(DST-PORT,19302)),Proxy", "AND,((DST-PORT,3478),(NETWORK,UDP)),REJECT", "MATCH,Proxy"]);
    }

    #[test]
    fn webrtc_rules_resolve_merge_keys_and_skip_when_no_proxy_target_exists() {
        let (m, _) = webrtc(&format!(
            "base: &base\n  rules:\n    - DOMAIN-SUFFIX,miwifi.com,DIRECT\n    - MATCH,Proxy\n<<: *base\n{JP}proxy-groups:\n  - {{name: Proxy, type: select, proxies: [JP-01]}}\n"
        ));
        assert_eq!(
            rules_of(&m),
            vec!["AND,((NETWORK,UDP),(DST-PORT,3478)),Proxy", "AND,((NETWORK,UDP),(DST-PORT,19302)),Proxy", "DOMAIN-SUFFIX,miwifi.com,DIRECT", "MATCH,Proxy"]
        );
        let (direct_only, n) = webrtc("mode: rule\nrules:\n  - MATCH,DIRECT\n");
        assert_eq!(n, 0);
        assert_eq!(rules_of(&direct_only), vec!["MATCH,DIRECT"], "只有直连的订阅不插坏规则");
        let (no_rules, n) = webrtc(&format!("{JP}proxy-groups:\n  - {{name: Proxy, type: select, proxies: [JP-01]}}\n"));
        assert_eq!(n, 0);
        assert!(no_rules.get(s("rules")).is_none());
    }

    #[test]
    fn webrtc_rules_skip_comma_group_names_and_udp_less_targets() {
        let (m, _) = webrtc(&format!(
            "mode: rule\n{JP}proxy-groups:\n  - {{name: 'Bad,Group', type: select, proxies: [JP-01]}}\n  - {{name: CleanProxy, type: select, proxies: [JP-01]}}\nrules:\n  - MATCH,DIRECT\n"
        ));
        assert_eq!(rules_of(&m)[0], "AND,((NETWORK,UDP),(DST-PORT,3478)),CleanProxy");
        // MATCH 组禁用 UDP、唯一节点是 HTTP：没有能承载 STUN 的代理目标 → 不改
        let (m, n) = webrtc(
            "proxies:\n  - {name: H, type: http, server: 192.0.2.1, port: 80}\nproxy-groups:\n  - {name: P, type: select, proxies: [H]}\nrules:\n  - MATCH,P\n",
        );
        assert_eq!(n, 0);
        assert_eq!(rules_of(&m), vec!["MATCH,P"]);
    }

    #[test]
    fn webrtc_skips_direct_first_utility_groups_and_deprioritizes_scene_groups() {
        let src = "proxy-groups:\n  - {name: AdBlock, type: select, proxies: [REJECT, DIRECT, MainProxy]}\n  - {name: LocalOnly, type: select, proxies: [DIRECT]}\n  - {name: Scene, type: select, proxies: [JP-01]}\n  - {name: MainProxy, type: select, proxies: [JP-01]}\n  - {name: Mixed, type: select, proxies: [JP-01, DIRECT]}\nproxies:\n  - {name: JP-01, type: socks5, server: 192.0.2.10, port: 1080, udp: true}\nrules:\n  - MATCH,LocalOnly\n";
        let mut m: Mapping = serde_yaml::from_str(src).unwrap();
        inject_webrtc_leak_protection_rules(&mut m, &["Scene".to_string()]);
        let r = rules_of(&m);
        assert_eq!(r[0], "AND,((NETWORK,UDP),(DST-PORT,3478)),MainProxy");
        assert_eq!(r[1], "AND,((NETWORK,UDP),(DST-PORT,19302)),MainProxy");
    }

    #[test]
    fn webrtc_rules_override_direct_and_shadowed_stun_rules() {
        let mut m: Mapping = serde_yaml::from_str(&format!(
            "mode: rule\n{JP}proxy-groups:\n  - {{name: Proxy, type: select, proxies: [JP-01]}}\nrules:\n  - AND,((NETWORK,UDP),(DST-PORT,3478)),DIRECT\n  - GEOIP,CN,DIRECT\n  - AND,((NETWORK,UDP),(DST-PORT,19302)),Proxy\n  - MATCH,Proxy\n"
        ))
        .unwrap();
        assert!(!rules_protect_webrtc(&m));
        inject_webrtc_leak_protection_rules(&mut m, &[]);
        let r = rules_of(&m);
        assert_eq!(r[0], "AND,((NETWORK,UDP),(DST-PORT,3478)),Proxy");
        assert_eq!(r[1], "AND,((NETWORK,UDP),(DST-PORT,19302)),Proxy");
        assert_eq!(r[2], "AND,((NETWORK,UDP),(DST-PORT,3478)),DIRECT");
        inject_webrtc_leak_protection_rules(&mut m, &[]);
        assert_eq!(rules_of(&m).len(), 6);
        assert!(rules_protect_webrtc(&m));
    }

    #[test]
    fn protected_stun_port_parsing() {
        let m: Mapping = serde_yaml::from_str(&format!("{JP}proxy-groups:\n  - {{name: Proxy, type: select, proxies: [JP-01]}}\n")).unwrap();
        assert_eq!(protected_stun_udp_port(&m, "DST-PORT,19302,REJECT-DROP"), Some(19302));
        assert_eq!(protected_stun_udp_port(&m, "and, ((network, udp), (dst-port, 3478)), Proxy"), Some(3478));
        assert_eq!(protected_stun_udp_port(&m, "AND,((NETWORK,UDP),(DST-PORT,3478)),PASS"), None);
        assert_eq!(protected_stun_udp_port(&m, "AND,((NETWORK,UDP),(DST-PORT,3478)),Unknown"), None);
        assert_eq!(protected_stun_udp_port(&m, "DST-PORT,443,Proxy"), None);
    }
}
