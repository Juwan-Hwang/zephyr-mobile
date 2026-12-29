package com.zephyr.engine.core

import org.junit.Test
import kotlin.test.assertEquals

/** 场景选择失败回滚（#367 / #380）：有原节点写回，首次选择清空；两种情况都静默写回原来源。 */
class SceneRollbackTest {
    private enum class Src { AUTO, MANUAL, SUBSCRIPTION_GROUP }

    /** 模拟核心：记录调用，并按核心语义改状态（apply 会把来源改成手动）。 */
    private class FakeCore(var selected: ULong?, var source: Src) : SceneRollback.Port<Src> {
        val calls = mutableListOf<String>()
        override fun apply(sceneId: String, nodeId: ULong) { calls += "apply $sceneId $nodeId"; selected = nodeId; source = Src.MANUAL }
        override fun clear(sceneId: String) { calls += "clear $sceneId"; selected = null }
        override fun sourceQuiet(sceneId: String, source: Src) { calls += "quiet $sceneId $source"; this.source = source }
    }

    @Test fun restoresPreviousNodeThenSource() {
        val core = FakeCore(selected = 9u, source = Src.MANUAL) // 失败的 apply 已把 9 写进核心
        SceneRollback.undo(core, "video", previous = 3u, oldSource = Src.AUTO)
        assertEquals(listOf("apply video 3", "quiet video AUTO"), core.calls)
        assertEquals(3uL, core.selected)
        assertEquals(Src.AUTO, core.source)
    }

    @Test fun firstSelectionClearsInsteadOfKeepingNewNode() {
        val core = FakeCore(selected = 9u, source = Src.MANUAL)
        SceneRollback.undo(core, "ai", previous = null, oldSource = Src.SUBSCRIPTION_GROUP)
        assertEquals(listOf("clear ai", "quiet ai SUBSCRIPTION_GROUP"), core.calls)
        assertEquals(null, core.selected)
        assertEquals(Src.SUBSCRIPTION_GROUP, core.source)
    }

    @Test fun sourceNeverEndsManualWhenItWasNot() {
        for (prev in listOf<ULong?>(null, 5u)) {
            val core = FakeCore(selected = 9u, source = Src.MANUAL)
            SceneRollback.undo(core, "s", prev, Src.AUTO)
            assertEquals(Src.AUTO, core.source)
            assertEquals("quiet s AUTO", core.calls.last())
        }
    }

    @Test fun unknownOldSourceOnlyRollsBackSelection() {
        val core = FakeCore(selected = 9u, source = Src.MANUAL)
        SceneRollback.undo(core, "s", previous = null, oldSource = null)
        assertEquals(listOf("clear s"), core.calls)
    }
}
