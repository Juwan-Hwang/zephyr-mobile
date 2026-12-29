package com.zephyr.engine.core

import com.zephyr.engine.ErrorCode
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.int
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import org.junit.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNull
import kotlin.test.assertTrue

/** Contract §27.f / §30.d / §30.e: what the VPN process hands to sing-box and how its errors map. */
class SingboxTest {
    @Test fun errorPrefixes() {
        assertEquals(ErrorCode.INTERNAL, SingboxErrors.code("kernel_busy: mihomo is running"))
        assertEquals(ErrorCode.INTERNAL, SingboxErrors.code("config_invalid: bad outbound"))
        assertEquals(ErrorCode.INTERNAL, SingboxErrors.code("platform_required: tun_fd without platform"))
        assertEquals(ErrorCode.NOT_RUNNING, SingboxErrors.code("not_running: sing-box"))
        assertEquals(ErrorCode.KERNEL_UNAVAILABLE, SingboxErrors.code("kernel_unavailable: not compiled"))
        assertEquals(ErrorCode.KERNEL_UNSUPPORTED, SingboxErrors.code("kernel_unsupported: group 视频 has no members"))
        assertEquals(ErrorCode.KERNEL_UNAVAILABLE, SingboxErrors.fromCoreMessage("v1=kernel_unavailable: renderer not vendored"))
        assertEquals(ErrorCode.KERNEL_UNSUPPORTED, SingboxErrors.fromCoreMessage("kernel_unsupported: selected node dropped"))
        assertEquals(null, SingboxErrors.fromCoreMessage("no active subscription"))
        assertEquals(ErrorCode.CORE_CRASHED, SingboxErrors.code("listen tcp 127.0.0.1:19190: address already in use"))
        assertEquals("not_running: x", SingboxErrors.error("not_running: x").message)
    }

    @Test fun flagsAreLinuxBits() {
        assertEquals(0x1 or 0x40 or 0x1000 or 0x2, SingboxNet.flags(up = true, loopback = false, pointToPoint = false, multicast = true, broadcast = true))
        assertEquals(0x1 or 0x40 or 0x10, SingboxNet.flags(up = true, loopback = false, pointToPoint = true, multicast = false, broadcast = false))
        assertEquals(0, SingboxNet.flags(up = false, loopback = false, pointToPoint = false, multicast = false, broadcast = false))
    }

    @Test fun interfacesJsonShape() {
        val wifi = SingboxNet.Iface("wlan0", 30, 1500, listOf("192.168.1.5/24", "fe80::1/64"), 69 or 0x1000, SingboxNet.Type.WIFI, listOf("192.168.1.1"), false)
        val cell = SingboxNet.Iface("rmnet_data0", 12, 0, listOf("10.0.0.2/32"), 0x51, SingboxNet.Type.CELLULAR, emptyList(), true)
        val arr = Json.parseToJsonElement(SingboxNet.interfacesJson(listOf(wifi, cell))).jsonArray
        assertEquals(2, arr.size)
        val w = arr[0].jsonObject
        assertEquals("wlan0", w["name"]!!.jsonPrimitive.content)
        assertEquals(30, w["index"]!!.jsonPrimitive.int)
        assertEquals(1500, w["mtu"]!!.jsonPrimitive.int)
        assertEquals("wifi", w["type"]!!.jsonPrimitive.content)
        assertEquals(listOf("192.168.1.5/24", "fe80::1/64"), w["addresses"]!!.jsonArray.map { it.jsonPrimitive.content })
        assertEquals("false", w["metered"]!!.jsonPrimitive.content)
        val c = arr[1].jsonObject
        assertNull(c["mtu"]) // unknown MTU left out
        assertEquals("cellular", c["type"]!!.jsonPrimitive.content)
        assertEquals("true", c["metered"]!!.jsonPrimitive.content)
    }

    @Test fun invalidEntriesAreLeftOutNotTheWholeList() {
        val ok = SingboxNet.Iface("wlan0", 30, 1500, emptyList(), 0x41, SingboxNet.Type.WIFI, emptyList(), false)
        val list = listOf(ok.copy(name = ""), ok.copy(name = "x", index = 0), ok, ok.copy(index = 31))
        val arr = Json.parseToJsonElement(SingboxNet.interfacesJson(list)).jsonArray
        assertEquals(1, arr.size) // nameless, index 0 and the duplicate name dropped
        assertEquals(30, arr[0].jsonObject["index"]!!.jsonPrimitive.int)
        assertEquals("[]", SingboxNet.interfacesJson(emptyList()))
    }

    @Test fun ownerJson() {
        val o = Json.parseToJsonElement(SingboxNet.ownerJson(10123, listOf("com.example", "com.example.shared"))!!).jsonObject
        assertEquals(10123, o["uid"]!!.jsonPrimitive.int)
        assertEquals(listOf("com.example", "com.example.shared"), o["packages"]!!.jsonArray.map { it.jsonPrimitive.content })
        assertNull(SingboxNet.ownerJson(-1, emptyList()))
    }

    @Test fun onlyIpLiteralsAreLookedUp() {
        assertTrue(SingboxNet.isIpLiteral("192.168.1.5"))
        assertTrue(SingboxNet.isIpLiteral("2001:db8::1"))
        assertTrue(SingboxNet.isIpLiteral("fe80::1%wlan0".substringBefore('%')))
        assertFalse(SingboxNet.isIpLiteral("example.com"))
        assertFalse(SingboxNet.isIpLiteral(""))
        assertFalse(SingboxNet.isIpLiteral("1.2.3"))
    }
}
