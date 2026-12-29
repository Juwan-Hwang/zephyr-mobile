package com.zephyr.engine.core

import com.zephyr.core.mobile.MobileException
import com.zephyr.engine.GroupType
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.longOrNull
import kotlinx.serialization.json.put
import java.io.ByteArrayOutputStream
import java.net.InetSocketAddress
import java.net.Socket

/**
 * Contract §27.e `ControllerEndpoint`: where the running kernel's REST controller listens. mihomo: [unixPath] only
 * (`external-controller-unix`, §3); sing-box: [tcp] (`127.0.0.1:<port>`) + [secret] (clash_api has no unix socket, §27.d).
 */
data class ControllerEndpoint(val unixPath: String? = null, val tcp: String? = null, val secret: String? = null) {
    override fun toString() = "ControllerEndpoint(unixPath=$unixPath, tcp=$tcp, secret=${if (secret.isNullOrEmpty()) "none" else "***"})"
}

/** Picks the [LivePort] transport for an endpoint (§27.d: same paths and semantics, only the transport differs). */
object LivePorts {
    fun open(endpoint: ControllerEndpoint): LivePort = when {
        endpoint.unixPath != null -> RustLive(endpoint.unixPath)
        endpoint.tcp != null -> TcpLive(TcpController.parse(endpoint.tcp, endpoint.secret.orEmpty()))
        else -> throw IllegalArgumentException("controller endpoint without unixPath or tcp")
    }
}

/**
 * Contract §27.d: the clash-compatible REST controller over loopback TCP with `Authorization: Bearer <secret>`.
 * Hand-written HTTP/1.1 (`Connection: close`, Content-Length or chunked), like core-mobile's unix-socket client, so no
 * HTTP library is added to the VPN process. Calls block; [CoreEngine] runs them on its IO dispatcher.
 *
 * Errors are the core's [MobileException] variants, so [CoreEngine] maps them through the same §16.b table as
 * [RustLive]: nothing listening → `NotRunning`, 404 → `NotFound`, 400 → `Invalid`, 401/403 and others → `Io`.
 */
class TcpController(val host: String, val port: Int, private val secret: String, private val timeoutMs: Int = 10_000) {
    init {
        // §27.d: the port is visible to other apps on the device; an empty secret would hand them the controller.
        require(secret.isNotBlank()) { "controller secret must not be empty" }
        require(host == "127.0.0.1" || host == "::1" || host == "localhost") { "controller must listen on loopback, got $host" }
        require(port in 1..65535) { "controller port out of range: $port" }
    }

    fun request(method: String, path: String, body: String? = null): Pair<Int, String> {
        val s = Socket()
        try {
            try {
                s.connect(InetSocketAddress(host, port), timeoutMs)
            } catch (e: java.io.IOException) {
                throw MobileException.NotRunning("$host:$port: ${e.message}")
            }
            s.soTimeout = timeoutMs
            val b = (body ?: "").toByteArray(Charsets.UTF_8)
            val head = buildString {
                append("$method $path HTTP/1.1\r\n")
                append("Host: ${if (host.contains(':')) "[$host]" else host}:$port\r\n")
                append("Connection: close\r\nAccept: application/json\r\n")
                append("Authorization: Bearer $secret\r\n")
                if (body != null) append("Content-Type: application/json\r\n")
                append("Content-Length: ${b.size}\r\n\r\n")
            }
            val out = s.getOutputStream()
            out.write(head.toByteArray(Charsets.UTF_8)); out.write(b); out.flush()
            val raw = ByteArrayOutputStream()
            s.getInputStream().copyTo(raw)
            return parseResponse(raw.toByteArray())
        } catch (e: MobileException) {
            throw e
        } catch (e: java.io.IOException) {
            throw MobileException.Io("controller $host:$port: ${e.message}")
        } finally {
            runCatching { s.close() }
        }
    }

    fun json(method: String, path: String, body: String? = null): JsonElement {
        val (code, text) = request(method, path, body)
        if (code !in 200..299) {
            val msg = runCatching { (Json.parseToJsonElement(text) as? JsonObject)?.str("message") }.getOrNull() ?: text
            throw when (code) {
                404 -> MobileException.NotFound(msg)
                400 -> MobileException.Invalid(msg)
                else -> MobileException.Io("controller $code: $msg")
            }
        }
        if (text.isBlank()) return JsonNull
        return try { Json.parseToJsonElement(text) } catch (e: Exception) { throw MobileException.Io("controller json: ${e.message}") }
    }

    companion object {
        /** `"127.0.0.1:19190"` / `"[::1]:19190"` from `ControllerEndpoint.tcp`. */
        fun parse(tcp: String, secret: String): TcpController {
            val hostPart = tcp.substringBeforeLast(':', "").removePrefix("[").removeSuffix("]")
            val port = tcp.substringAfterLast(':').toIntOrNull() ?: throw IllegalArgumentException("controller address without port: $tcp")
            return TcpController(hostPart, port, secret)
        }

        /** Status and body of an HTTP/1.1 response (Content-Length, chunked, or until close). */
        fun parseResponse(raw: ByteArray): Pair<Int, String> {
            val split = indexOf(raw, byteArrayOf(13, 10, 13, 10), 0).takeIf { it >= 0 } ?: throw MobileException.Io("http: incomplete response")
            val head = String(raw, 0, split, Charsets.UTF_8).split("\r\n")
            val status = head.first().split(' ').getOrNull(1)?.toIntOrNull() ?: throw MobileException.Io("http: status line")
            val headers = head.drop(1).mapNotNull { l -> l.indexOf(':').takeIf { it > 0 }?.let { l.substring(0, it).trim().lowercase() to l.substring(it + 1).trim() } }.toMap()
            val start = split + 4
            val body: ByteArray = when {
                headers["transfer-encoding"].equals("chunked", ignoreCase = true) -> {
                    val out = ByteArrayOutputStream(); var p = start
                    while (true) {
                        val le = indexOf(raw, byteArrayOf(13, 10), p).takeIf { it >= 0 } ?: throw MobileException.Io("http: chunk")
                        val size = String(raw, p, le - p, Charsets.US_ASCII).substringBefore(';').trim().toIntOrNull(16) ?: throw MobileException.Io("http: chunk size")
                        p = le + 2
                        if (size == 0) break
                        if (p + size > raw.size) throw MobileException.Io("http: chunk truncated")
                        out.write(raw, p, size); p += size + 2
                    }
                    out.toByteArray()
                }
                headers["content-length"]?.toIntOrNull() != null -> raw.copyOfRange(start, minOf(raw.size, start + headers.getValue("content-length").toInt()))
                else -> raw.copyOfRange(start, raw.size)
            }
            return status to String(body, Charsets.UTF_8)
        }

        private fun indexOf(a: ByteArray, needle: ByteArray, from: Int): Int {
            outer@ for (i in from..a.size - needle.size) {
                for (j in needle.indices) if (a[i + j] != needle[j]) continue@outer
                return i
            }
            return -1
        }

        /** Percent-encoding of a path segment / query value (unreserved characters kept), as core-mobile's `enc`. */
        fun enc(s: String): String = buildString {
            for (c in s.toByteArray(Charsets.UTF_8)) {
                val ch = c.toInt() and 0xff
                if ((ch in 'a'.code..'z'.code) || (ch in 'A'.code..'Z'.code) || (ch in '0'.code..'9'.code) || ch.toChar() in "-._~") append(ch.toChar())
                else append('%').append("%02X".format(ch))
            }
        }
    }
}

/** [LivePort] over [TcpController]; the JSON mapping mirrors core-mobile's `MihomoClient` (`mihomo.rs`). */
class TcpLive(private val c: TcpController) : LivePort {
    private fun proxies(): JsonObject =
        (c.json("GET", "/proxies") as? JsonObject)?.get("proxies") as? JsonObject ?: throw MobileException.Io("controller: proxies")

    override fun groups(): List<LivePort.Group> {
        val proxies = proxies()
        val order = (proxies["GLOBAL"] as? JsonObject)?.strings("all").orEmpty()
        return proxies.keys.filter { it != "GLOBAL" }
            .sortedWith(compareBy<String>({ n -> order.indexOf(n).let { if (it < 0) Int.MAX_VALUE else it } }, { it }))
            .mapNotNull { n ->
                val p = proxies[n] as? JsonObject ?: return@mapNotNull null
                val type = groupType(p.str("type")) ?: return@mapNotNull null
                val all = p.strings("all")
                val tested = all.mapNotNull { m -> (proxies[m] as? JsonObject)?.let(::lastDelay)?.second }.maxOrNull()?.takeIf { it > 0 }
                LivePort.Group(n, type, p.str("now"), all.size, tested)
            }
    }

    override fun members(group: String, offset: Int, limit: Int): List<LivePort.Member> {
        val proxies = proxies()
        val g = proxies[group] as? JsonObject ?: throw MobileException.NotFound("group $group")
        return g.strings("all").drop(offset.coerceAtLeast(0)).take(limit.coerceIn(0, 500)).map { m ->
            val p = proxies[m] as? JsonObject
            LivePort.Member(m, p?.str("type").orEmpty(), p?.let(::lastDelay)?.first)
        }
    }

    override fun select(group: String, member: String) {
        c.json("PUT", "/proxies/${TcpController.enc(group)}", buildJsonObject { put("name", member) }.toString())
    }

    override fun test(group: String, url: String, timeoutMs: Int): List<LivePort.Member> {
        val v = c.json("GET", "/group/${TcpController.enc(group)}/delay?url=${TcpController.enc(url)}&timeout=$timeoutMs") as? JsonObject
        return v.orEmpty().map { (k, d) ->
            LivePort.Member(k, "", ((d as? JsonPrimitive)?.longOrNull?.takeIf { it > 0 }?.toInt()) ?: -1)
        }.sortedWith(compareBy<LivePort.Member>({ m -> m.latencyMs?.let { if (it < 0) Int.MAX_VALUE else it } ?: Int.MAX_VALUE }, { it.name }))
    }

    override fun connections(limit: Int): List<LivePort.Conn> =
        connectionsRaw().sortedByDescending { it.startedAt }.take(limit.coerceIn(0, 200))

    override fun hosts(limit: Int): List<LivePort.Host> = aggregate(connectionsRaw(), limit.coerceIn(0, 50))

    override fun trace(host: String): LivePort.Trace {
        val arr = ((c.json("GET", "/connections") as? JsonObject)?.get("connections") as? JsonArray).orEmpty()
        val mine = arr.mapNotNull { v -> (v as? JsonObject)?.let { o -> conn(o)?.takeIf { it.host == host }?.let { o to it } } }
        val (raw, latest) = mine.maxByOrNull { it.second.startedAt } ?: throw MobileException.NotFound("host $host")
        return LivePort.Trace(
            host = host, lastSeenAt = latest.startedAt, connections = mine.size,
            totalBytes = mine.sumOf { it.second.up + it.second.down }, rule = latest.rule,
            chain = raw.strings("chains").reversed(), scene = latest.scene, node = latest.node,
        )
    }

    override fun setMode(mode: String) { c.json("PATCH", "/configs", buildJsonObject { put("mode", mode) }.toString()) }
    override fun close(id: String) { c.json("DELETE", "/connections/${TcpController.enc(id)}") }
    override fun closeAll() { c.json("DELETE", "/connections") }

    override fun setLogLevel(level: String) {
        val l = when (level.lowercase()) { "debug", "info", "warning", "error", "silent" -> level.lowercase(); else -> throw MobileException.Invalid("unknown log level: $level") }
        c.json("PATCH", "/configs", buildJsonObject { put("log-level", l) }.toString())
    }

    private fun connectionsRaw(): List<LivePort.Conn> =
        ((c.json("GET", "/connections") as? JsonObject)?.get("connections") as? JsonArray).orEmpty().mapNotNull { (it as? JsonObject)?.let(::conn) }

    companion object {
        fun groupType(t: String?): GroupType? = when (t) {
            "Selector" -> GroupType.SELECT
            "URLTest" -> GroupType.URL_TEST
            "Fallback" -> GroupType.FALLBACK
            "LoadBalance" -> GroupType.LOAD_BALANCE
            "Relay" -> GroupType.RELAY
            else -> null
        }

        /** Last history entry: (delay, 0 → -1 timeout; time in ms). */
        fun lastDelay(p: JsonObject): Pair<Int, Long>? {
            val h = (p["history"] as? JsonArray)?.lastOrNull() as? JsonObject ?: return null
            val d = (h["delay"] as? JsonPrimitive)?.longOrNull?.toInt() ?: return null
            return (if (d == 0) -1 else d) to (h.str("time")?.let(::rfc3339Millis) ?: 0L)
        }

        fun rfc3339Millis(s: String): Long? = runCatching { java.time.OffsetDateTime.parse(s).toInstant().toEpochMilli() }.getOrNull()

        /** One `/connections` entry; `chains` is [exit node, …, top-level group]. */
        fun conn(v: JsonObject): LivePort.Conn? {
            val m = v["metadata"] as? JsonObject ?: return null
            val host = m.str("host")?.takeIf { it.isNotEmpty() } ?: m.str("destinationIP") ?: return null
            val chains = v.strings("chains")
            val rule = v.str("rule").orEmpty(); val payload = v.str("rulePayload").orEmpty()
            return LivePort.Conn(
                id = v.str("id") ?: return null, host = host,
                app = m.str("process")?.takeIf { it.isNotEmpty() },
                scene = if (chains.size > 1) chains.last() else null,
                node = chains.firstOrNull() ?: "DIRECT",
                up = v.long("upload"), down = v.long("download"),
                startedAt = v.str("start")?.let(::rfc3339Millis) ?: 0L,
                rule = if (payload.isEmpty()) rule else "$rule,$payload",
            )
        }

        fun aggregate(conns: List<LivePort.Conn>, limit: Int): List<LivePort.Host> {
            val by = LinkedHashMap<String, LivePort.Host>()
            for (c in conns) {
                val e = by[c.host] ?: LivePort.Host(c.host, c.scene, c.node, 0, 0, 0)
                val newer = c.startedAt >= e.lastSeenAt
                by[c.host] = e.copy(
                    connections = e.connections + 1, totalBytes = e.totalBytes + c.up + c.down,
                    lastSeenAt = if (newer) c.startedAt else e.lastSeenAt,
                    scene = if (newer) c.scene else e.scene, node = if (newer) c.node else e.node,
                )
            }
            return by.values.sortedWith(compareByDescending<LivePort.Host> { it.lastSeenAt }.thenBy { it.host }).take(limit)
        }

    }
}

private fun JsonObject.str(k: String): String? = (this[k] as? JsonPrimitive)?.takeIf { it.isString }?.contentOrNull
private fun JsonObject.long(k: String): Long = (this[k] as? JsonPrimitive)?.longOrNull ?: 0L
private fun JsonObject.strings(k: String): List<String> =
    (this[k] as? JsonArray)?.mapNotNull { (it as? JsonPrimitive)?.takeIf { p -> p.isString }?.content }.orEmpty()

/**
 * The sing-box controller of the running tunnel (§27.e `RuntimeConfig.controller`: tcp + secret), published by the VPN
 * bridge while sing-box runs and cleared when it stops; the app's [LivePort] provider dials it with [TcpLive].
 * mihomo keeps its fixed unix socket and never sets this.
 */
object ActiveController {
    @Volatile var singbox: ControllerEndpoint? = null
}
