//! Zephyr 移动端核心扩展（只在 zephyr-mobile 内；桌面 zephyr-core 以只读子模块依赖）。
//!
//! 模块：
//! - `nodes`：千万级节点 mmap 存储、属性倒排（Roaring）、查询与分页
//! - `rules`：上亿规则编译（域名哈希排序表 / CIDR 压平区段 / 关键字 AC 自动机）与逐层测试
//! - `subscription`：Clash YAML → 节点；`regions`：地区识别；`diff`：订阅差异
//! - `engine`：UniFFI 对象 `MobileCore`
//! - `mock`：原型数据生成器移植（基准与一致性测试）
//! - `import_payload`：二维码 / 剪贴板导入载荷解析（contract §15）
//! - `fetch_policy`：订阅拉取的 SSRF 判定（contract §16.i）
//! - `diagnostic`：错误详情脱敏（contract §22.b）
//! - `script` / `script_api`：订阅覆写脚本（feature `script` 带 QuickJS，contract §26）
//! - `kernel`：内核选择 / 能力矩阵 / sing-box 运行配置（feature `singbox` 复用桌面 zephyr-kernel，contract §27）
//! - `unlock`（feature `unlock`）：AI / 流媒体解锁检测，复用桌面 zephyr-unlock（contract §24）

#![allow(clippy::type_complexity)] // 索引/缓存元组类型集中在少数内部函数，拆别名反而难读
#[cfg(feature = "uniffi")]
uniffi::setup_scaffolding!("zephyr_mobile_core");

pub mod diagnostic;
pub mod diff;
pub mod engine;
pub mod error;
pub mod failover;
pub mod fetch_policy;
pub mod geo;
pub mod import_payload;
pub mod kernel;
pub mod latency;
pub mod mihomo;
pub mod mock;
pub mod node_api;
pub mod nodes;
pub mod regions;
pub mod rule_providers;
pub mod rules;
pub mod runtime_config;
pub mod runtime_dns;
pub mod scene_api;
pub mod scenes;
pub mod script;
pub mod script_api;
pub mod subs;
pub mod subscription;
#[cfg(feature = "unlock")]
pub mod unlock;

pub use engine::MobileCore;
pub use error::MobileError;
