package com.zephyr.engine.core

import com.zephyr.core.mobile.MobileException
import com.zephyr.engine.GroupType
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test
import java.net.InetAddress
import java.net.ServerSocket
import java.util.concurrent.CopyOnWriteArrayList
import kotlin.concurrent.thread

/** Contract §27.d: the controller over loopback TCP with a Bearer secret, against a canned clash_api server. */
class TcpLiveTest {
    private class Server(private val replies: List<String>) : AutoCloseable {
        val socket = ServerSocket(0, 8, InetAddress.getByName("127.0.0.1"))
        val requests = CopyOnWriteArrayList<String>()
        private val t = thread(isDaemon = true) {
            for (reply in replies) {
                val s = runCatching { socket.accept() }.getOrNull() ?: return@thread
                s.use {
                    val inp = it.getInputStream()
                    val buf = StringBuilder()
                    // Head, then Content-Length bytes of body.
                    while (!buf.endsWith("\r\n\r\n")) { val b = inp.read(); if (b < 0) break; buf.append(b.toChar()) }
                    val len = Regex("(?im)^Content-Length: (\\d+)").find(buf)?.groupValues?.get(1)?.toInt() ?: 0
                    val body = ByteArray(len).also { b -> var n = 0; while (n < len) { val r = inp.read(b, n, len - n); if (r < 0) break; n += r } }
                    requests += buf.toString() + String(body, Charsets.UTF_8)
                    it.getOutputStream().write(reply.toByteArray(Charsets.UTF_8))
                }
            }
        }
        val endpoint get() = ControllerEndpoint(tcp = "127.0.0.1:${socket.localPort}", secret = SECRET)
        override fun close() { socket.close(); t.join(2_000) }
    }

    private fun ok(body: String) = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: ${body.toByteArray().size}\r\n\r\n$body"
    private val noContent = "HTTP/1.1 204 No Content\r\nContent-Length: 0\r\n\r\n"

    @Test fun groupsInGlobalOrderWithBearer() = Server(listOf(ok(PROXIES))).use { srv ->
        val groups = LivePorts.open(srv.endpoint).groups()
        assertEquals(listOf("AI", "视频", "节点选择", "US Fixed IP"), groups.map { it.name })
        assertEquals(GroupType.SELECT, groups[0].type)
        assertEquals("US Fixed IP", groups[0].selected)
        assertEquals(2, groups[0].memberCount)
        assertEquals(1_793_929_241_000L, groups[0].testedAt) // newest member history (新加坡 02, 09:40:41 +08:00)
        val req = srv.requests.single()
        assertTrue(req, req.startsWith("GET /proxies HTTP/1.1\r\n"))
        assertTrue(req, req.contains("\r\nAuthorization: Bearer $SECRET\r\n"))
    }

    @Test fun membersMapLatencyAndTimeouts() = Server(listOf(ok(PROXIES))).use { srv ->
        val m = LivePorts.open(srv.endpoint).members("AI", 0, 50)
        assertEquals(listOf("US Fixed IP", "新加坡 02"), m.map { it.name })
        assertEquals(-1, m[1].latencyMs) // delay 0 = timeout
        assertEquals("Trojan", m[1].type)
    }

    @Test fun missingGroupIsNotFound() = Server(listOf(ok(PROXIES))).use { srv ->
        try { LivePorts.open(srv.endpoint).members("nope", 0, 10); fail() } catch (expected: MobileException.NotFound) {}
    }

    @Test fun selectPutsEncodedGroupAndJsonBody() = Server(listOf(noContent)).use { srv ->
        LivePorts.open(srv.endpoint).select("节点 选择", "香港 HKT")
        val req = srv.requests.single()
        assertTrue(req, req.startsWith("PUT /proxies/%E8%8A%82%E7%82%B9%20%E9%80%89%E6%8B%A9 HTTP/1.1\r\n"))
        assertTrue(req, req.contains("Content-Type: application/json"))
        assertTrue(req, req.endsWith("""{"name":"香港 HKT"}"""))
    }

    @Test fun testGroupSortsFastestFirstTimeoutsLast() = Server(listOf(ok("""{"a":0,"b":120,"c":80}"""))).use { srv ->
        val r = LivePorts.open(srv.endpoint).test("AI", LivePort.TEST_URL, 5_000)
        assertEquals(listOf("c" to 80, "b" to 120, "a" to -1), r.map { it.name to it.latencyMs })
        assertTrue(srv.requests.single().startsWith("GET /group/AI/delay?url=https%3A%2F%2Fwww.gstatic.com%2Fgenerate_204&timeout=5000 "))
    }

    @Test fun connectionsHostsAndTrace() = Server(listOf(ok(CONNS), ok(CONNS), ok(CONNS))).use { srv ->
        val live = LivePorts.open(srv.endpoint)
        val conns = live.connections(10)
        assertEquals(listOf("c1", "c2", "c3"), conns.map { it.id })
        assertEquals("AI", conns[0].scene)
        assertEquals("US-Fixed-01", conns[0].node)
        assertEquals("DomainSuffix,claude.ai", conns[0].rule)
        assertNull(conns[0].app) // empty process
        assertEquals("36.1.2.3", conns[2].host) // no host → destination IP
        assertEquals("DIRECT", conns[2].node)
        assertNull(conns[2].scene)
        val hosts = live.hosts(10)
        assertEquals(listOf("claude.ai" to 2, "36.1.2.3" to 1), hosts.map { it.host to it.connections })
        assertEquals(1_110L, hosts[0].totalBytes)
        val tr = live.trace("claude.ai")
        assertEquals(listOf("AI", "US Fixed IP", "US-Fixed-01"), tr.chain)
        assertEquals(2, tr.connections)
    }

    @Test fun chunkedBodyIsDecoded() {
        val raw = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n4\r\n{\"a\"\r\n3\r\n:1}\r\n0\r\n\r\n".toByteArray()
        assertEquals(200 to "{\"a\":1}", TcpController.parseResponse(raw))
    }

    @Test fun unauthorizedIsIo() = Server(listOf("HTTP/1.1 401 Unauthorized\r\nContent-Length: 26\r\n\r\n{\"message\":\"Unauthorized\"}")).use { srv ->
        try { LivePorts.open(srv.endpoint).setMode("rule"); fail() } catch (e: MobileException.Io) { assertTrue(e.v1, e.v1.contains("401")) }
    }

    @Test fun nothingListeningIsNotRunning() {
        val port = ServerSocket(0, 1, InetAddress.getByName("127.0.0.1")).use { it.localPort }
        try { LivePorts.open(ControllerEndpoint(tcp = "127.0.0.1:$port", secret = SECRET)).groups(); fail() } catch (expected: MobileException.NotRunning) {}
    }

    @Test fun emptySecretAndNonLoopbackAreRejected() {
        try { LivePorts.open(ControllerEndpoint(tcp = "127.0.0.1:19190", secret = "")); fail() } catch (expected: IllegalArgumentException) {}
        try { LivePorts.open(ControllerEndpoint(tcp = "192.168.1.2:19190", secret = SECRET)); fail() } catch (expected: IllegalArgumentException) {}
        try { LivePorts.open(ControllerEndpoint()); fail() } catch (expected: IllegalArgumentException) {}
        assertEquals(19190, TcpController.parse("[::1]:19190", SECRET).port)
        assertTrue(!ControllerEndpoint(tcp = "127.0.0.1:1", secret = SECRET).toString().contains(SECRET))
    }

    @Test fun setModeAndLogLevelPatchConfigs() = Server(listOf(noContent, noContent)).use { srv ->
        val live = LivePorts.open(srv.endpoint)
        live.setMode("global"); live.setLogLevel("DEBUG")
        assertTrue(srv.requests[0].startsWith("PATCH /configs ") && srv.requests[0].endsWith("""{"mode":"global"}"""))
        assertTrue(srv.requests[1].endsWith("""{"log-level":"debug"}"""))
    }

    companion object {
        const val SECRET = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"

        const val PROXIES = """{"proxies":{
          "GLOBAL":{"type":"Selector","now":"AI","all":["AI","视频","节点选择"]},
          "AI":{"type":"Selector","now":"US Fixed IP","all":["US Fixed IP","新加坡 02"]},
          "视频":{"type":"URLTest","now":"香港 HKT","all":["香港 HKT"]},
          "节点选择":{"type":"Fallback","now":"新加坡 02","all":["新加坡 02","香港 HKT"]},
          "US Fixed IP":{"type":"Relay","all":["US-Fixed-01"]},
          "US-Fixed-01":{"type":"VLESS","history":[{"time":"2026-11-06T09:40:00.000+08:00","delay":168}]},
          "新加坡 02":{"type":"Trojan","history":[{"time":"2026-11-06T09:40:41+08:00","delay":0}]},
          "香港 HKT":{"type":"Hysteria2","history":[]}
        }}"""

        const val CONNS = """{"downloadTotal":1,"uploadTotal":1,"connections":[
          {"id":"c1","metadata":{"host":"claude.ai","destinationIP":"1.1.1.1","process":""},"upload":100,"download":1000,"start":"2026-11-06T09:41:02.5+08:00","chains":["US-Fixed-01","US Fixed IP","AI"],"rule":"DomainSuffix","rulePayload":"claude.ai"},
          {"id":"c2","metadata":{"host":"claude.ai","destinationIP":"1.1.1.1"},"upload":1,"download":9,"start":"2026-11-06T01:41:01Z","chains":["US-Fixed-01","US Fixed IP","AI"],"rule":"DomainSuffix","rulePayload":"claude.ai"},
          {"id":"c3","metadata":{"host":"","destinationIP":"36.1.2.3"},"upload":5,"download":5,"start":"2026-11-06T09:40:00+08:00","chains":["DIRECT"],"rule":"GeoIP","rulePayload":"CN"}
        ]}"""
    }
}
