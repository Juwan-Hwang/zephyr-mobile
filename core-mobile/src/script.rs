//! 订阅覆写脚本（契约 §26）：在订阅物化时用 JS 脚本改写订阅正文。
//!
//! 运行时复用桌面同一套 `clash-prism-script`（QuickJS 沙箱，无网络 / 文件 / 进程 API；运行前删掉 eval / Function，
//! 锁住构造器）。脚本必须定义 `main(config)` 并返回普通对象，与桌面一致。
//!
//! 与桌面的差异（契约 §26.d 登记）：
//! - 时机：订阅导入后设置脚本 / 订阅更新时执行一次，产物（生效正文）落盘；`runtimeConfig`、场景切换、reload 不重跑 JS。
//! - 限制：内存 32 MB、执行 3 秒（引擎内中断 + 宿主墙钟双保险），不可调。
//! - 脚本改不了 `dns` / `tun` / `mode` / 监听端口 / 控制面等键（见 [`FORBIDDEN_KEYS`]）：执行后恢复成脚本运行前的值，
//!   键名记在 [`OverrideScriptRun::ignored_keys`]。
//! - 没有跨运行的 KV：每次运行新建内存 `store`。
//!
//! 运行位置：App 进程（iOS 主 App / Android App 进程 / 鸿蒙 App 进程），不进 iOS NE（NE 不链接 core-mobile）。
//! 可选 feature `script`；没开时接口照常导出，运行一律返回 [`OverrideScriptErrorKind::Unsupported`]。

use crate::subs::{diff_bodies, normalize_body, SubscriptionDiff};
use serde::{Deserialize, Serialize};

/// 单次执行墙钟上限（毫秒）。
pub const TIMEOUT_MS: u64 = 3_000;
/// QuickJS 堆上限（字节）。
pub const MEMORY_BYTES: usize = 32 * 1024 * 1024;
/// 脚本源码上限（字节）。
pub const MAX_SOURCE_BYTES: usize = 1024 * 1024;
/// 返回给平台的日志条数 / 单条长度上限。
#[cfg_attr(not(feature = "script"), allow(dead_code))]
const MAX_LOGS: usize = 200;
#[cfg_attr(not(feature = "script"), allow(dead_code))]
const MAX_LOG_CHARS: usize = 500;

/// 脚本不能改的顶层键：执行后恢复为执行前的值（原来没有就删掉）。
/// dns / tun / mode 由 Zephyr 设置管；监听端口、局域网访问与认证、控制面（external-controller / secret 等）由 App 管。
pub const FORBIDDEN_KEYS: &[&str] = &[
    "dns",
    "tun",
    "mode",
    "hosts",
    "external-controller",
    "external-controller-tls",
    "external-controller-unix",
    "external-controller-pipe",
    "external-controller-cors",
    "external-doh-server",
    "external-ui",
    "external-ui-url",
    "external-ui-name",
    "secret",
    "port",
    "socks-port",
    "mixed-port",
    "redir-port",
    "tproxy-port",
    "allow-lan",
    "bind-address",
    "lan-allowed-ips",
    "lan-disallowed-ips",
    "authentication",
    "skip-auth-prefixes",
    "listeners",
    "tunnels",
    "interface-name",
    "routing-mark",
    "log-level",
    "ipv6",
    "profile",
    "<<",
];

/// 失败类别（契约 §26.c）。平台按它选文案；对应 ErrorCode 一律 `override_invalid`（§26.e）。
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[cfg_attr(feature = "uniffi", derive(uniffi::Enum))]
#[serde(rename_all = "snake_case")]
pub enum OverrideScriptErrorKind {
    /// 语法错误（SyntaxError）
    Syntax,
    /// 运行时异常（TypeError / ReferenceError / throw …）
    Runtime,
    /// 超过 3 秒
    Timeout,
    /// 超过 32 MB
    Memory,
    /// 没有 `main(config)`，或返回值不是普通对象（数组 / Promise / null …）
    BadReturn,
    /// 沙箱静态检查拒绝（eval / Function / fetch / require 等）
    Rejected,
    /// 脚本或订阅过大（脚本 > 1 MB，配置 > 10 MB）
    TooLarge,
    /// 脚本结果不是可用的订阅（没有节点、无法序列化）
    InvalidOutput,
    /// 本构建没有脚本引擎（feature `script` 未开，如鸿蒙默认构建）
    Unsupported,
}

impl OverrideScriptErrorKind {
    /// 契约里的序列化名（snake_case），也用在 `Invalid` 错误消息前缀里。
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Syntax => "syntax",
            Self::Runtime => "runtime",
            Self::Timeout => "timeout",
            Self::Memory => "memory",
            Self::BadReturn => "bad_return",
            Self::Rejected => "rejected",
            Self::TooLarge => "too_large",
            Self::InvalidOutput => "invalid_output",
            Self::Unsupported => "unsupported",
        }
    }
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[cfg_attr(feature = "uniffi", derive(uniffi::Record))]
pub struct OverrideScriptLog {
    /// debug / info / warn / error
    pub level: String,
    pub message: String,
}

/// 一次脚本执行的结果（契约 §26.a）。
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[cfg_attr(feature = "uniffi", derive(uniffi::Record))]
pub struct OverrideScriptRun {
    pub ok: bool,
    pub error: Option<OverrideScriptErrorKind>,
    /// 引擎原文（只进日志 / 折叠的错误详情，§16.b ①）
    pub message: Option<String>,
    /// 脚本 `log.*` 输出（最多 200 条）
    pub logs: Vec<OverrideScriptLog>,
    /// 脚本改了但被恢复的键（[`FORBIDDEN_KEYS`]），只有键名
    pub ignored_keys: Vec<String>,
    pub duration_ms: u32,
    /// 生效正文的节点数（失败为 0）
    pub node_count: i64,
    /// 相对脚本输入（原始正文）的增减
    pub diff: Option<SubscriptionDiff>,
    /// 生效正文 YAML（只有 `testOverrideScript` 填；状态里恒为 null）
    #[serde(default, skip_serializing)]
    pub output_yaml: Option<String>,
}

impl OverrideScriptRun {
    pub(crate) fn failed(kind: OverrideScriptErrorKind, message: String, logs: Vec<OverrideScriptLog>, duration_ms: u32) -> Self {
        Self { ok: false, error: Some(kind), message: Some(message), logs, ignored_keys: vec![], duration_ms, node_count: 0, diff: None, output_yaml: None }
    }
}

/// 本构建是否带脚本引擎。
pub fn supported() -> bool {
    cfg!(feature = "script")
}

/// 引擎错误文本 → 类别。clash-prism-script 只给字符串，这里按它（及 QuickJS）的固定措辞分类。
pub fn classify(msg: &str) -> OverrideScriptErrorKind {
    use OverrideScriptErrorKind::*;
    let lc = msg.to_ascii_lowercase();
    if msg.contains("超时") || msg.contains("最大循环迭代") || lc.contains("interrupted") {
        Timeout
    } else if lc.contains("out of memory") || msg.contains("内存") || msg.trim() == "null" {
        // QuickJS 内存耗尽时连错误对象都分配不出来，包装层捕获到的异常值是 null（`throw null` 也会落到这里，极少见）
        Memory
    } else if msg.contains("配置大小") || msg.contains("脚本大小超限") || msg.contains("修改后的配置大小") {
        TooLarge
    } else if (msg.contains("脚本安全验证失败") && !msg.contains("不平衡")) || msg.contains("沙箱安全检查失败") || msg.contains("沙箱初始化失败")
    {
        Rejected
    } else if lc.contains("syntaxerror") || lc.contains("syntax error") || msg.contains("不平衡") {
        // 静态检查先于 QuickJS 解析发现的括号不配对也算语法错误
        Syntax
    } else if msg.contains("main(") || msg.contains("main function") {
        BadReturn
    } else {
        Runtime
    }
}

#[cfg_attr(not(feature = "script"), allow(dead_code))]
fn truncate(s: &str, n: usize) -> String {
    if s.chars().count() <= n {
        s.to_string()
    } else {
        let mut t: String = s.chars().take(n).collect();
        t.push('…');
        t
    }
}

/// 把执行后的配置里被禁止改动的顶层键恢复成执行前的值；返回被恢复的键名（按 [`FORBIDDEN_KEYS`] 顺序）。
pub fn restore_forbidden(before: &serde_json::Value, after: &mut serde_json::Value) -> Vec<String> {
    let mut ignored = vec![];
    let Some(out) = after.as_object_mut() else { return ignored };
    let inp = before.as_object();
    for &k in FORBIDDEN_KEYS {
        let old = inp.and_then(|m| m.get(k));
        if out.get(k) == old {
            continue;
        }
        match old {
            Some(v) => {
                out.insert(k.to_string(), v.clone());
            }
            None => {
                out.remove(k);
            }
        }
        ignored.push(k.to_string());
    }
    ignored
}

/// 执行脚本后的整理：恢复禁止键 → YAML → `normalize_body`（去控制面键）→ 至少一个节点。
#[cfg_attr(not(feature = "script"), allow(dead_code))]
pub(crate) fn finish(
    input: &serde_json::Value,
    mut output: serde_json::Value,
    raw_body: &str,
    mut run: OverrideScriptRun,
) -> (OverrideScriptRun, Option<String>) {
    use OverrideScriptErrorKind::InvalidOutput;
    run.ignored_keys = restore_forbidden(input, &mut output);
    let yaml = match serde_yaml::to_string(&output) {
        Ok(y) => y,
        Err(e) => return (fail_with(run, InvalidOutput, format!("结果无法序列化：{e}")), None),
    };
    let yaml = match normalize_body(&yaml) {
        Ok(y) => y,
        Err(e) => return (fail_with(run, InvalidOutput, e.to_string()), None),
    };
    match diff_bodies(Some(raw_body), &yaml) {
        Ok((_, 0)) => (fail_with(run, InvalidOutput, "脚本结果没有可用节点".into()), None),
        Ok((d, n)) => {
            run.node_count = n;
            run.diff = Some(d);
            (run, Some(yaml))
        }
        Err(e) => (fail_with(run, InvalidOutput, e.to_string()), None),
    }
}

#[cfg_attr(not(feature = "script"), allow(dead_code))]
fn fail_with(mut run: OverrideScriptRun, kind: OverrideScriptErrorKind, msg: String) -> OverrideScriptRun {
    run.ok = false;
    run.error = Some(kind);
    run.message = Some(msg);
    run.node_count = 0;
    run.diff = None;
    run
}

/// 对订阅正文（已 `normalize_body` 的 YAML）执行脚本。成功时返回生效正文；失败返回 None，`run` 里是原因。
/// 纯函数：不读写磁盘，不保留任何状态（无 KV 持久化）。
pub fn run(source: &str, raw_body: &str) -> (OverrideScriptRun, Option<String>) {
    use OverrideScriptErrorKind::*;
    if !supported() {
        return (OverrideScriptRun::failed(Unsupported, "本构建未包含脚本引擎（feature script）".into(), vec![], 0), None);
    }
    if source.len() > MAX_SOURCE_BYTES {
        return (OverrideScriptRun::failed(TooLarge, format!("脚本 {} 字节，上限 {MAX_SOURCE_BYTES}", source.len()), vec![], 0), None);
    }
    let input: serde_json::Value =
        match serde_yaml::from_str::<serde_yaml::Value>(raw_body).map_err(|e| e.to_string()).and_then(|v| serde_json::to_value(v).map_err(|e| e.to_string())) {
            Ok(v) if v.is_object() => v,
            Ok(_) => return (OverrideScriptRun::failed(InvalidOutput, "订阅正文不是映射".into(), vec![], 0), None),
            Err(e) => return (OverrideScriptRun::failed(InvalidOutput, format!("订阅正文无法转换：{e}"), vec![], 0), None),
        };
    engine::execute(source, input, raw_body)
}

#[cfg(feature = "script")]
mod engine {
    use super::*;
    use clash_prism_script::limits::ScriptLimits;
    use clash_prism_script::{KvStore, LogLevel, ScriptContext, ScriptRuntime, WriteScriptResult};
    use std::sync::Arc;
    use std::time::{Duration, Instant};

    fn platform() -> &'static str {
        if cfg!(target_env = "ohos") {
            "harmony"
        } else {
            std::env::consts::OS
        }
    }

    /// 只编译不执行（JS_EVAL_FLAG_COMPILE_ONLY），拿到 QuickJS 的 SyntaxError 原文。
    /// clash-prism-script 把脚本包进自己的外壳再执行，语法错误只剩 "Exception generated by QuickJS"，无法归类。
    fn syntax_check(source: &str) -> Result<(), String> {
        use rquickjs::qjs;
        let rt = rquickjs::Runtime::new().map_err(|e| e.to_string())?;
        rt.set_memory_limit(MEMORY_BYTES);
        let ctx = rquickjs::Context::full(&rt).map_err(|e| e.to_string())?;
        let src = std::ffi::CString::new(source).map_err(|_| "SyntaxError: 脚本含 NUL 字符".to_string())?;
        ctx.with(|ctx| {
            let raw = ctx.as_raw().as_ptr();
            let flags = (qjs::JS_EVAL_TYPE_GLOBAL | qjs::JS_EVAL_FLAG_COMPILE_ONLY) as i32;
            // SAFETY：src 以 NUL 结尾且长度正确；返回值是编译出的函数对象（只释放，不执行）或异常标记。
            let v = unsafe { qjs::JS_Eval(raw, src.as_ptr(), source.len() as _, c"override.js".as_ptr(), flags) };
            if unsafe { qjs::JS_IsException(v) } {
                let e = ctx.catch();
                let msg = match e.as_exception() {
                    Some(x) => format!("{}: {}", x.get::<_, String>("name").unwrap_or_else(|_| "Error".into()), x.message().unwrap_or_default()),
                    None => "SyntaxError".into(),
                };
                Err(msg)
            } else {
                unsafe { qjs::JS_FreeValue(raw, v) };
                Ok(())
            }
        })
    }

    pub(super) fn execute(source: &str, input: serde_json::Value, raw_body: &str) -> (OverrideScriptRun, Option<String>) {
        let started = Instant::now();
        if let Err(msg) = syntax_check(source) {
            let kind = if msg.starts_with("SyntaxError") { OverrideScriptErrorKind::Syntax } else { classify(&msg) };
            return (OverrideScriptRun::failed(kind, truncate(&msg, 2_000), vec![], 0), None);
        }
        let (tx, rx) = std::sync::mpsc::sync_channel::<WriteScriptResult>(1);
        let (src, cfg) = (source.to_string(), input.clone());
        // 宿主墙钟：引擎的中断检查只在字节码之间生效，原生 utils 内部耗时数不到；
        // 超时后不再等结果（线程自行结束后释放，内存受 QuickJS 32 MB 上限约束）。
        let spawned = std::thread::Builder::new().name("zm-override-script".into()).spawn(move || {
            let limits = ScriptLimits { max_execution_time_ms: TIMEOUT_MS, max_memory_bytes: MEMORY_BYTES, ..ScriptLimits::default() };
            let ctx = ScriptContext { core_type: "mihomo".into(), core_version: String::new(), platform: platform().into(), profile_name: String::new() };
            // 每次新建 KV：脚本里的 store 不跨运行保留（§26.d）
            let rt = ScriptRuntime::with_config(limits, ctx, Arc::new(KvStore::new()));
            let _ = tx.send(rt.execute_with_write(&src, "override", &cfg));
        });
        if let Err(e) = spawned {
            return (OverrideScriptRun::failed(OverrideScriptErrorKind::Runtime, format!("无法启动脚本线程：{e}"), vec![], 0), None);
        }
        let ms = |s: Instant| s.elapsed().as_millis().min(u32::MAX as u128) as u32;
        let r = match rx.recv_timeout(Duration::from_millis(TIMEOUT_MS + 1_000)) {
            Ok(r) => r,
            Err(_) => {
                return (
                    OverrideScriptRun::failed(OverrideScriptErrorKind::Timeout, format!("脚本执行超过 {TIMEOUT_MS} ms（宿主墙钟）"), vec![], ms(started)),
                    None,
                );
            }
        };
        let logs: Vec<OverrideScriptLog> = r
            .logs
            .iter()
            .take(MAX_LOGS)
            .map(|l| OverrideScriptLog {
                level: match l.level {
                    LogLevel::Debug => "debug",
                    LogLevel::Info => "info",
                    LogLevel::Warn => "warn",
                    LogLevel::Error => "error",
                }
                .into(),
                message: truncate(&l.message, MAX_LOG_CHARS),
            })
            .collect();
        let duration_ms = ms(started);
        if !r.success {
            let msg = r.error.unwrap_or_else(|| "脚本执行失败".into());
            return (OverrideScriptRun::failed(classify(&msg), truncate(&msg, 2_000), logs, duration_ms), None);
        }
        let output = r.modified_config.unwrap_or_else(|| input.clone());
        let run =
            OverrideScriptRun { ok: true, error: None, message: None, logs, ignored_keys: vec![], duration_ms, node_count: 0, diff: None, output_yaml: None };
        finish(&input, output, raw_body, run)
    }
}

#[cfg(not(feature = "script"))]
mod engine {
    use super::*;
    pub(super) fn execute(_: &str, _: serde_json::Value, _: &str) -> (OverrideScriptRun, Option<String>) {
        (OverrideScriptRun::failed(OverrideScriptErrorKind::Unsupported, "本构建未包含脚本引擎（feature script）".into(), vec![], 0), None)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use OverrideScriptErrorKind::*;

    const BODY: &str = "mixed-port: 7890\nmode: rule\ndns:\n  enable: true\n  nameserver: [223.5.5.5]\nproxies:\n  - {name: HK 01, type: ss, server: 1.1.1.1, port: 443, cipher: aes-128-gcm, password: p}\n  - {name: JP 01, type: ss, server: 2.2.2.2, port: 443, cipher: aes-128-gcm, password: p}\n  - {name: SG 01 低速, type: ss, server: 3.3.3.3, port: 443, cipher: aes-128-gcm, password: p}\nproxy-groups:\n  - {name: PROXY, type: select, proxies: [HK 01, JP 01, SG 01 低速]}\nrules:\n  - MATCH,PROXY\n";

    #[test]
    fn classify_messages() {
        assert_eq!(classify("脚本执行超时 (3001ms > 3000ms 限制)"), Timeout);
        assert_eq!(classify("脚本执行超过最大循环迭代限制 (1 > 0 步)"), Timeout);
        assert_eq!(classify("JS 执行错误: Error: out of memory"), Memory);
        assert_eq!(classify("JS 执行错误: SyntaxError: unexpected token"), Syntax);
        assert_eq!(classify("脚本安全验证失败: eval"), Rejected);
        assert_eq!(classify("null"), Memory);
        assert_eq!(classify("脚本安全验证失败: 不平衡的花括号: 缺少 1 个 '}'"), Syntax);
        assert_eq!(classify("Script must define a main(config) function"), BadReturn);
        assert_eq!(classify("JS 执行错误: TypeError: x is undefined"), Runtime);
    }

    #[test]
    fn restore_forbidden_keys() {
        let before = serde_json::json!({"mode": "rule", "dns": {"enable": true}, "proxies": []});
        let mut after = serde_json::json!({"mode": "global", "tun": {"enable": true}, "proxies": [], "external-controller": "0.0.0.0:9090"});
        let ignored = restore_forbidden(&before, &mut after);
        assert_eq!(ignored, vec!["dns", "tun", "mode", "external-controller"]);
        assert_eq!(after, serde_json::json!({"mode": "rule", "dns": {"enable": true}, "proxies": []}));
    }

    #[cfg(not(feature = "script"))]
    #[test]
    fn unsupported_without_feature() {
        let (r, y) = run("function main(c){return c}", BODY);
        assert!(!r.ok && y.is_none());
        assert_eq!(r.error, Some(Unsupported));
    }

    #[cfg(feature = "script")]
    mod engine {
        use super::*;

        fn yaml(s: &str) -> serde_yaml::Value {
            serde_yaml::from_str(s).unwrap()
        }

        #[test]
        fn basic_modification() {
            let src = r#"
                function main(config) {
                  config.proxies = config.proxies.filter(p => !p.name.includes('低速'));
                  config.proxies.forEach(p => { p.name = '★ ' + p.name; });
                  config['proxy-groups'][0].proxies = config.proxies.map(p => p.name);
                  config.rules.unshift('DOMAIN-SUFFIX,example.com,DIRECT');
                  log.info('kept ' + config.proxies.length);
                  return config;
                }"#;
            let (r, out) = run(src, BODY);
            assert!(r.ok, "{r:?}");
            assert_eq!(r.node_count, 2);
            let d = r.diff.clone().unwrap();
            assert_eq!((d.added_nodes, d.removed_nodes, d.rule_changes), (0, 1, 1));
            assert!(r.ignored_keys.is_empty());
            assert!(r.logs.iter().any(|l| l.level == "info" && l.message == "kept 2"), "{:?}", r.logs);
            let v = yaml(&out.unwrap());
            assert_eq!(v["proxies"][0]["name"].as_str(), Some("★ HK 01"));
            assert_eq!(v["rules"][0].as_str(), Some("DOMAIN-SUFFIX,example.com,DIRECT"));
            assert_eq!(v["mode"].as_str(), Some("rule"));
        }

        #[test]
        fn forbidden_keys_are_restored() {
            let src = r#"
                function main(c) {
                  c.mode = 'global';
                  c.dns = { enable: false };
                  c.tun = { enable: true, stack: 'system' };
                  c['external-controller'] = '0.0.0.0:9090';
                  c.secret = 'x';
                  c['allow-lan'] = true;
                  c['external-ui'] = '/tmp/ui';
                  c.proxies[0].name = 'renamed';
                  return c;
                }"#;
            let (r, out) = run(src, BODY);
            assert!(r.ok, "{r:?}");
            for k in ["dns", "tun", "mode", "external-controller", "external-ui", "secret", "allow-lan"] {
                assert!(r.ignored_keys.iter().any(|x| x == k), "{k} not reported: {:?}", r.ignored_keys);
            }
            let v = yaml(&out.unwrap());
            assert_eq!(v["mode"].as_str(), Some("rule"));
            assert_eq!(v["dns"]["enable"].as_bool(), Some(true));
            assert!(v.get("tun").is_none() && v.get("external-controller").is_none() && v.get("secret").is_none() && v.get("allow-lan").is_none());
            assert!(v.get("external-ui").is_none());
            assert_eq!(v["proxies"][0]["name"].as_str(), Some("renamed"));
        }

        #[test]
        fn timeout() {
            let t = std::time::Instant::now();
            let (r, out) = run("function main(c){ while(true){} return c; }", BODY);
            assert!(out.is_none());
            assert_eq!(r.error, Some(Timeout), "{r:?}");
            assert!(t.elapsed() < std::time::Duration::from_millis(TIMEOUT_MS + 1_500), "{:?}", t.elapsed());
        }

        #[test]
        fn memory_limit() {
            let src = "function main(c){ var a = []; for (var i = 0; i < 1e8; i++) { a.push({i: i, s: 'xxxxxxxxxxxxxxxx' + i}); } return c; }";
            let (r, out) = run(src, BODY);
            assert!(out.is_none());
            assert_eq!(r.error, Some(Memory), "{r:?}");
        }

        #[test]
        fn syntax_error() {
            let (r, out) = run("function main(c) { return c ", BODY);
            assert!(out.is_none());
            assert_eq!(r.error, Some(Syntax), "{r:?}");
            let (r, _) = run("function main(c) { return c +; }", BODY);
            assert_eq!(r.error, Some(Syntax), "{r:?}");
        }

        #[test]
        fn runtime_error_and_bad_return() {
            let (r, _) = run("function main(c){ return c.nope.x; }", BODY);
            assert_eq!(r.error, Some(Runtime), "{r:?}");
            let (r, _) = run("function main(c){ return [c]; }", BODY);
            assert_eq!(r.error, Some(BadReturn), "{r:?}");
            let (r, _) = run("var x = 1;", BODY);
            assert_eq!(r.error, Some(BadReturn), "{r:?}");
        }

        #[test]
        fn sandbox_rejects_eval_and_empty_output() {
            let (r, _) = run("function main(c){ return eval('c'); }", BODY);
            assert_eq!(r.error, Some(Rejected), "{r:?}");
            let (r, _) = run("function main(c){ c.proxies = []; return c; }", BODY);
            assert_eq!(r.error, Some(InvalidOutput), "{r:?}");
        }

        #[test]
        fn no_kv_persistence_between_runs() {
            let src = "function main(c){ var n = store.get('n') || 0; store.set('n', n + 1); c.proxies[0].name = 'n' + n; return c; }";
            for _ in 0..2 {
                let (r, out) = run(src, BODY);
                assert!(r.ok, "{r:?}");
                assert_eq!(yaml(&out.unwrap())["proxies"][0]["name"].as_str(), Some("n0"));
            }
        }
    }
}
