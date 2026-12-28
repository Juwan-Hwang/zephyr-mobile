//! 覆写脚本的 UniFFI 接口（契约 §26）。执行在 `script` 模块；存储与物化在 `subs`。

use crate::engine::MobileCore;
use crate::error::MobileError;
use crate::script::OverrideScriptRun;
use crate::subs::normalize_body;

/// 本构建是否带脚本引擎（feature `script`）。false 时平台隐藏「覆写脚本」入口（如鸿蒙默认构建）。
#[cfg_attr(feature = "uniffi", uniffi::export)]
pub fn override_script_supported() -> bool {
    crate::script::supported()
}

#[cfg_attr(feature = "uniffi", uniffi::export)]
impl MobileCore {
    /// 设置（Some）或清除（None / 空白）订阅的覆写脚本，立即对该订阅的原始正文执行并重建节点库、同步订阅规则。
    /// 脚本失败 → `Invalid("override_invalid: <类别>: …")`，不做任何改动（平台映射为 `override_invalid`，§26.e）。
    /// 成功返回执行记录（diff 相对设置前的生效正文）；清除返回 None。隧道运行中平台随后重写配置并 reload（§16.b ③）。
    pub fn set_override_script(&self, subscription_id: String, source: Option<String>) -> Result<Option<OverrideScriptRun>, MobileError> {
        let (run, snap) = self.subs.lock().set_override_script(&subscription_id, source.as_deref())?;
        if let Err(e) = self.rebuild_from_subscriptions(None).and_then(|_| self.sync_subscription_rules()) {
            {
                let mut s = self.subs.lock();
                let _ = s.restore_script(&snap);
                s.clear_undo();
            }
            let _ = self.rebuild_from_subscriptions(None);
            let _ = self.sync_subscription_rules();
            return Err(e);
        }
        Ok(run)
    }

    /// 撤销该订阅最近一次成功的 `setOverrideScript`（§16.b ③ 重载失败时的回滚）：原样恢复旧脚本、旧生效正文与旧状态，
    /// 不重跑脚本（旧脚本在最近一次更新时已被跳过也能恢复）；随后重建节点库、同步订阅规则。
    /// 只限本进程内最近一次、且之后没有更新 / 删除该订阅或改动别的订阅脚本；否则 `Invalid`。
    pub fn undo_override_script(&self, subscription_id: String) -> Result<(), MobileError> {
        self.subs.lock().undo_override_script(&subscription_id)?;
        self.rebuild_from_subscriptions(None)?;
        self.sync_subscription_rules()
    }

    /// 订阅当前的覆写脚本源码；没有为 None。
    pub fn override_script(&self, subscription_id: String) -> Result<Option<String>, MobileError> {
        self.subs.lock().override_script(&subscription_id)
    }

    /// 最近一次物化（设置脚本 / 更新订阅）时脚本的执行记录；没有脚本为 None。
    /// `ok = false` 表示最近一次更新时脚本失败、已跳过（订阅照常用原始正文），UI 标红。
    pub fn override_script_status(&self, subscription_id: String) -> Result<Option<OverrideScriptRun>, MobileError> {
        self.subs.lock().override_script_status(&subscription_id)
    }

    /// 试运行：对 `sample_yaml`（订阅正文，可为 base64 / JSON，先按导入规则规整）执行脚本，不落盘。
    /// 脚本失败体现在返回值（`ok = false` + `error`），不抛错；正文本身无效才抛 `SubscriptionInvalid`。
    /// 成功时 `output_yaml` 是生效正文，`diff` 相对规整后的样本。
    pub fn test_override_script(&self, source: String, sample_yaml: String) -> Result<OverrideScriptRun, MobileError> {
        let raw = normalize_body(&sample_yaml)?;
        let (mut run, out) = crate::script::run(&source, &raw);
        run.output_yaml = out;
        Ok(run)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::subs::FetchedSubscription;

    const BODY: &str = "proxies:\n  - {name: HK 01, type: ss, server: 1.1.1.1, port: 443, cipher: aes-128-gcm, password: p}\n  - {name: SG 01 低速, type: ss, server: 3.3.3.3, port: 443, cipher: aes-128-gcm, password: p}\nproxy-groups:\n  - {name: PROXY, type: select, proxies: [HK 01, SG 01 低速]}\nrules:\n  - MATCH,PROXY\n";

    fn fetched(body: &str, t: i64) -> FetchedSubscription {
        FetchedSubscription { body: body.into(), userinfo: None, now_millis: t }
    }

    #[test]
    fn unsupported_or_lifecycle() {
        let d = tempfile::tempdir().unwrap();
        let core = MobileCore::new(d.path().to_string_lossy().into()).unwrap();
        let sub = core.import_subscription("S".into(), None, fetched(BODY, 1), 0, None).unwrap();
        assert_eq!(core.override_script(sub.id.clone()).unwrap(), None);
        assert_eq!(core.override_script_status(sub.id.clone()).unwrap(), None);
        assert!(matches!(core.override_script("nope".into()), Err(MobileError::SubscriptionNotFound(_))));
        let drop_expired =
            "function main(c){ c.proxies = c.proxies.filter(p => !p.name.includes('低速')); c['proxy-groups'][0].proxies = ['HK 01']; return c; }";

        if !override_script_supported() {
            let e = core.set_override_script(sub.id.clone(), Some(drop_expired.into())).unwrap_err();
            assert!(matches!(&e, MobileError::Invalid(m) if m.starts_with("override_invalid: unsupported")), "{e:?}");
            assert_eq!(core.override_script(sub.id).unwrap(), None, "失败不落盘");
            return;
        }

        // 试运行不落盘
        let t = core.test_override_script(drop_expired.into(), BODY.into()).unwrap();
        assert!(t.ok && t.output_yaml.is_some());
        assert_eq!(core.subscriptions()[0].node_count, 2);

        // 设置：节点库、订阅节点数随生效正文
        let run = core.set_override_script(sub.id.clone(), Some(drop_expired.into())).unwrap().unwrap();
        assert_eq!(run.diff.as_ref().unwrap().removed_nodes, 1);
        assert!(run.output_yaml.is_none());
        assert_eq!(core.subscriptions()[0].node_count, 1);
        assert_eq!(core.node_index().unwrap().total, 1);
        assert!(core.override_script_status(sub.id.clone()).unwrap().unwrap().ok);
        let rt = core.runtime_config(sub.id.clone(), crate::scene_api::tests::opts()).unwrap();
        assert!(!rt.contains("SG 01 低速"), "运行配置读生效正文");

        // 失败的脚本：报 override_invalid，保留原脚本
        let e = core.set_override_script(sub.id.clone(), Some("function main(c) { return c ".into())).unwrap_err();
        assert!(matches!(&e, MobileError::Invalid(m) if m.starts_with("override_invalid: syntax")), "{e:?}");
        assert_eq!(core.override_script(sub.id.clone()).unwrap().as_deref(), Some(drop_expired));

        // 更新订阅：脚本重跑
        let v2 = BODY.replace("HK 01", "HK 02");
        let d2 = core.update_subscription(sub.id.clone(), fetched(&v2, 2), None).unwrap();
        assert_eq!((d2.added_nodes, d2.removed_nodes), (0, 0), "改名不算增删；低速节点仍被脚本删掉");
        assert_eq!(core.subscriptions()[0].node_count, 1);

        // 重开后仍在
        drop(core);
        let core = MobileCore::new(d.path().to_string_lossy().into()).unwrap();
        assert_eq!(core.override_script(sub.id.clone()).unwrap().as_deref(), Some(drop_expired));
        assert!(core.override_script_status(sub.id.clone()).unwrap().unwrap().ok);

        // 撤销：恢复上一次的脚本（这里是 drop_expired），只能撤销一次
        let other = "function main(c){ c.proxies[0].name = 'X'; return c; }";
        core.set_override_script(sub.id.clone(), Some(other.into())).unwrap();
        core.undo_override_script(sub.id.clone()).unwrap();
        assert_eq!(core.override_script(sub.id.clone()).unwrap().as_deref(), Some(drop_expired));
        assert_eq!(core.subscriptions()[0].node_count, 1);
        assert!(matches!(core.undo_override_script(sub.id.clone()), Err(MobileError::Invalid(_))));

        // 清除：回到原始正文
        assert_eq!(core.set_override_script(sub.id.clone(), None).unwrap(), None);
        assert_eq!(core.subscriptions()[0].node_count, 2);
        assert_eq!(core.node_index().unwrap().total, 2);
        assert_eq!(core.override_script_status(sub.id).unwrap(), None);
    }

    #[cfg(feature = "script")]
    #[test]
    fn failing_script_is_skipped_on_update() {
        let d = tempfile::tempdir().unwrap();
        let core = MobileCore::new(d.path().to_string_lossy().into()).unwrap();
        let sub = core.import_subscription("S".into(), None, fetched(BODY, 1), 0, None).unwrap();
        // 只在节点名含 HK 01 时成功
        let src = "function main(c){ if (!c.proxies.some(p => p.name === 'HK 01')) throw new Error('boom'); c.proxies.pop(); c['proxy-groups'][0].proxies = ['HK 01']; return c; }";
        core.set_override_script(sub.id.clone(), Some(src.into())).unwrap();
        assert_eq!(core.subscriptions()[0].node_count, 1);
        core.update_subscription(sub.id.clone(), fetched(&BODY.replace("HK 01", "HK 09"), 2), None).unwrap();
        let st = core.override_script_status(sub.id.clone()).unwrap().unwrap();
        assert!(!st.ok);
        assert_eq!(st.error, Some(crate::script::OverrideScriptErrorKind::Runtime));
        assert_eq!(core.subscriptions()[0].node_count, 2, "脚本失败：跳过，用原始正文");
        assert_eq!(core.override_script(sub.id.clone()).unwrap().as_deref(), Some(src), "脚本保留");

        // 换成能用的脚本后撤销（模拟重载失败回滚）：旧脚本对当前正文会失败，撤销不重跑，原样恢复
        let ok = "function main(c){ c.proxies.pop(); c['proxy-groups'][0].proxies = [c.proxies[0].name]; return c; }";
        core.set_override_script(sub.id.clone(), Some(ok.into())).unwrap();
        assert_eq!(core.subscriptions()[0].node_count, 1);
        core.undo_override_script(sub.id.clone()).unwrap();
        assert_eq!(core.override_script(sub.id.clone()).unwrap().as_deref(), Some(src));
        assert!(!core.override_script_status(sub.id.clone()).unwrap().unwrap().ok);
        assert_eq!(core.subscriptions()[0].node_count, 2);
        assert_eq!(core.node_index().unwrap().total, 2);
    }
}
