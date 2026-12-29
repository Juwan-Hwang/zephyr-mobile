package com.zephyr.engine.core

/**
 * 场景选择回滚（§16.b③，契约 2026-12-29 `clearSceneSelection`，答 D #367 / A #380）。
 *
 * - 原来有节点（`previous != null`）→ 写回原节点；
 * - 首次选择（`previous == null`）→ `clearSceneSelection` 清回「未选」；
 * - 两种情况都再 `setSceneSourceQuiet(原来源)`：`applySceneChange` 会把来源改成手动，
 *   而 `setSceneSource(Auto)` 会立刻换点，回滚只能用 Quiet 版本。
 *
 * 不依赖 UniFFI 类型（端口 + 泛型来源），便于在 JVM 单测里验证调用顺序。
 */
internal object SceneRollback {
    interface Port<S> {
        fun apply(sceneId: String, nodeId: ULong)
        fun clear(sceneId: String)
        fun sourceQuiet(sceneId: String, source: S)
    }

    /** [oldSource] 为 null 表示改动前没读到来源：只回滚选择，不动来源。 */
    fun <S> undo(port: Port<S>, sceneId: String, previous: ULong?, oldSource: S?) {
        if (previous != null) port.apply(sceneId, previous) else port.clear(sceneId)
        if (oldSource != null) port.sourceQuiet(sceneId, oldSource)
    }
}
