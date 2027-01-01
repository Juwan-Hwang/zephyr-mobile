package com.zephyr.engine.core

import com.zephyr.core.mobile.KernelFile
import com.zephyr.core.mobile.KernelResource
import com.zephyr.core.mobile.KernelResourceBody
import java.io.File
import java.nio.file.Files
import java.nio.file.StandardCopyOption

/**
 * Contract §27.j platform half for sing-box: fetch what `singboxResources` lists, and write what `RuntimeConfig.files`
 * names into the kernel home. Pure apart from [fetch] and the file system, so it is unit tested.
 * URLs may carry a subscription token: they are only handed to [fetch] and never logged; logs use [KernelResource.key].
 */
class SingboxResources(private val clock: () -> Long = System::currentTimeMillis) {
    /** [seq] orders fetches by when they started, so an older fetch finishing last never replaces a newer body. */
    internal class Entry(val bytes: ByteArray, val at: Long, val seq: Long, val ttlMs: Long)

    private val cache = HashMap<String, Entry>()
    private val seq = java.util.concurrent.atomic.AtomicLong()

    /**
     * What one [gather] produced. [bodies] go to core's `runtimeConfigForWith`; bodies fetched in this gather are not in
     * the cache yet. Call [commit] once core accepted them, so a body core rejects is never reused until `intervalSecs`
     * runs out: it is fetched again next time, and the last good cached body stays. [previous] is [bodies] with every
     * freshly fetched body swapped for the cached body it would have replaced, for one retry when core rejects the new
     * ones; null when nothing fresh replaced a cached body (a retry could not differ) or the swap would break the budget.
     */
    inner class Gathered internal constructor(
        val bodies: List<KernelResourceBody>,
        val previous: List<KernelResourceBody>?,
        private val fresh: List<Pair<String, Entry>>,
        private val used: Set<String>,
    ) {
        /**
         * Core validation gates the cache: runs [build] (`runtimeConfigForWith`) with [bodies] and caches the fresh ones
         * only when it succeeds. When it fails and [previous] exists, [build] runs once more with those last good bodies
         * (nothing is cached: the rejected ones are fetched again next time); if that fails too the first error is thrown.
         */
        fun <T> validate(onRetry: (Throwable) -> Unit = {}, build: (List<KernelResourceBody>) -> T): T {
            val result = try { build(bodies) } catch (e: kotlinx.coroutines.CancellationException) { throw e } catch (e: Exception) {
                val prev = previous ?: throw e
                onRetry(e)
                return try { build(prev) } catch (c: kotlinx.coroutines.CancellationException) { throw c } catch (e2: Exception) { e.addSuppressed(e2); throw e }
            }
            commit()
            return result
        }

        /** Core validated [bodies]: cache what was fetched. Newer entries win (older-concurrent-fetch rule); idempotent. */
        fun commit() {
            for ((k, e) in fresh) store(k, e)
            evict(used)
        }
    }

    /**
     * One body per resource, in order. A cached body younger than `intervalSecs` is reused without a request. Otherwise
     * `mirrorUrl ?: url` is fetched, `url` when the mirror fails; a body over its limit is dropped, never truncated. When
     * nothing could be fetched an older cached body is used; with none, the resource is left out and core reports what
     * is missing (`kernel_unsupported`). Fetched bodies are cached only by [Gathered.commit].
     *
     * §27.j: all bodies together stay within [DEFAULT_MAX_BYTES]. Each read is capped at the smaller of the resource's
     * `maxBytes` and what is left of that budget; once the budget is spent the remaining resources are not fetched.
     */
    fun gather(list: List<KernelResource>, fetch: (url: String, maxBytes: Long) -> ByteArray): Gathered {
        val out = ArrayList<KernelResourceBody>(list.size)
        val prev = ArrayList<KernelResourceBody>(list.size)
        val fresh = ArrayList<Pair<String, Entry>>()
        var swapped = false
        var left = DEFAULT_MAX_BYTES
        for (r in list) {
            val now = clock()
            val hit = synchronized(cache) { cache[r.key] }
            val ttl = ttlMs(r)
            val own = minOf(r.maxBytes?.toLong()?.takeIf { it > 0 } ?: DEFAULT_MAX_BYTES, DEFAULT_MAX_BYTES)
            val limit = minOf(own, left)
            // The fallback set is built apart from this gather's budget: a refresh that grew must not squeeze a cached
            // body out of it. Its own total is checked at the end.
            val old = hit?.bytes?.takeIf { it.size <= own }
            if (limit <= 0) { old?.let { prev += KernelResourceBody(r.key, it) }; continue } // budget spent: left out, core names the missing key
            if (hit != null && now - hit.at < ttl && hit.bytes.size <= limit) {
                out += KernelResourceBody(r.key, hit.bytes); prev += KernelResourceBody(r.key, hit.bytes); left -= hit.bytes.size
                continue
            }
            val mine = seq.incrementAndGet()
            val fetched = fetchOne(r, limit, fetch)
            if (fetched != null) {
                fresh += r.key to Entry(fetched, now, mine, ttl)
                if (old != null) swapped = true
            }
            val body = fetched ?: hit?.bytes?.takeIf { it.size <= limit }
            if (body != null) { out += KernelResourceBody(r.key, body); left -= body.size }
            (old ?: fetched ?: body)?.let { prev += KernelResourceBody(r.key, it) }
        }
        val used = list.mapTo(HashSet()) { it.key }
        evict(used)
        val previous = prev.takeIf { swapped && it.sumOf { b -> b.bytes.size.toLong() } <= DEFAULT_MAX_BYTES }
        return Gathered(out, previous, fresh, used)
    }

    /** Keeps the newest fetch per key: an entry from a fetch that started later is never replaced by an older one. */
    private fun store(key: String, e: Entry) {
        synchronized(cache) {
            val cur = cache[key]
            if (cur == null || cur.seq < e.seq) cache[key] = e
        }
    }

    /**
     * Bounds the cache: keys this gather did not ask for go once expired, and the total kept stays within
     * [CACHE_MAX_BYTES] by dropping the oldest unused entries first.
     */
    private fun evict(used: Set<String>) {
        val now = clock()
        synchronized(cache) {
            cache.entries.removeAll { it.key !in used && now - it.value.at >= it.value.ttlMs }
            var total = cache.values.sumOf { it.bytes.size.toLong() }
            if (total <= CACHE_MAX_BYTES) return
            for ((k, e) in cache.entries.filter { it.key !in used }.sortedBy { it.value.at }) {
                cache.remove(k); total -= e.bytes.size
                if (total <= CACHE_MAX_BYTES) break
            }
        }
    }

    /** Cached keys (tests). */
    internal fun cachedKeys(): Set<String> = synchronized(cache) { cache.keys.toSet() }

    private fun ttlMs(r: KernelResource): Long = r.intervalSecs.toLong().coerceIn(0, MAX_INTERVAL_SECS) * 1000

    private fun fetchOne(r: KernelResource, limit: Long, fetch: (String, Long) -> ByteArray): ByteArray? {
        val urls = listOfNotNull(r.mirrorUrl?.takeIf { it.isNotBlank() }, r.url).distinct()
        for (u in urls) {
            val b = try { fetch(u, limit) } catch (e: kotlinx.coroutines.CancellationException) { throw e } catch (_: Throwable) { continue }
            if (b.size <= limit) return b
        }
        return null
    }

    companion object {
        /** §27.j: core caps all bodies together at 128 MiB; a single resource is never allowed more. */
        const val DEFAULT_MAX_BYTES = 128L * 1024 * 1024
        /** What the cache keeps across gathers (current bodies are within [DEFAULT_MAX_BYTES] on their own). */
        const val CACHE_MAX_BYTES = 128L * 1024 * 1024
        private const val MAX_INTERVAL_SECS = 30L * 86_400

        /** `relativePath` must stay inside [home]: no `..`, no leading `/`, no backslash, not empty. */
        fun safePath(rel: String): Boolean =
            rel.isNotEmpty() && !rel.startsWith("/") && !rel.contains('\\') && !rel.contains('\u0000') && rel.split('/').none { it == ".." || it.isEmpty() }

        /**
         * Writes each file to `<home>/<relativePath>` through a temp file and an atomic move, so a running sing-box never
         * sees a half-written rule set. An unsafe path fails the whole call before anything is written.
         */
        fun writeFiles(home: File, files: List<KernelFile>) {
            files.firstOrNull { !safePath(it.relativePath) }?.let { throw IllegalArgumentException("unsafe kernel file path") }
            home.mkdirs()
            for (f in files) {
                val dest = File(home, f.relativePath)
                dest.parentFile?.mkdirs()
                val tmp = File.createTempFile(dest.name + ".", ".part", dest.parentFile)
                try {
                    tmp.writeBytes(f.bytes)
                    Files.move(tmp.toPath(), dest.toPath(), StandardCopyOption.ATOMIC_MOVE, StandardCopyOption.REPLACE_EXISTING)
                } finally { tmp.delete() }
            }
        }
    }
}
