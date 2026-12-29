package com.zephyr.engine.core

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

/** Contract §25.g: Android passes the mihomo home (the controller socket's directory) as `kernelHome`. */
class KernelHomeTest {
    @Test fun kernelHomeIsTheSocketDirectory() {
        assertEquals("/data/user/0/com.juwanh.zephyr/files/mihomo", CoreEngine.kernelHomeFor("/data/user/0/com.juwanh.zephyr/files/mihomo/zm.sock"))
    }

    @Test fun bareNameHasNoHome() {
        assertNull(CoreEngine.kernelHomeFor("zm.sock"))
    }
}
