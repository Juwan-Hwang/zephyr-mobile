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
    private class Entry(val bytes: ByteArray, val at: Long)

    private val cache = HashMap<String, Entry>()

    /**
     * One body per resource, in order. A cached body younger than `intervalSecs` is reused without a request. Otherwise
     * `mirrorUrl ?: url` is fetched, `url` when the mirror fails; a body over `maxBytes` is dropped. When nothing could
     * be fetched an older cached body is used; with none, the resource is left out and core reports what is missing.
     */
    fun gather(list: List<KernelResource>, fetch: (url: String, maxBytes: Long) -> ByteArray): List<KernelResourceBody> {
        val out = ArrayList<KernelResourceBody>(list.size)
        for (r in list) {
            val now = clock()
            val hit = synchronized(cache) { cache[r.key] }
            val limit = r.maxBytes?.toLong()?.takeIf { it > 0 } ?: DEFAULT_MAX_BYTES
            if (hit != null && now - hit.at < r.intervalSecs.toLong().coerceAtMost(MAX_INTERVAL_SECS) * 1000 && hit.bytes.size <= limit) {
                out += KernelResourceBody(r.key, hit.bytes)
                continue
            }
            val body = fetchOne(r, limit, fetch) ?: hit?.bytes?.takeIf { it.size <= limit }
            if (body != null) {
                if (body !== hit?.bytes) synchronized(cache) { cache[r.key] = Entry(body, now) }
                out += KernelResourceBody(r.key, body)
            }
        }
        return out
    }

    private fun fetchOne(r: KernelResource, limit: Long, fetch: (String, Long) -> ByteArray): ByteArray? {
        val urls = listOfNotNull(r.mirrorUrl?.takeIf { it.isNotBlank() }, r.url).distinct()
        for (u in urls) {
            val b = try { fetch(u, limit) } catch (e: kotlinx.coroutines.CancellationException) { throw e } catch (_: Throwable) { continue }
            if (b.size <= limit) return b
        }
        return null
    }

    companion object {
        /** Core caps the total at 128 MiB; a single resource without `size-limit` gets the same ceiling. */
        const val DEFAULT_MAX_BYTES = 128L * 1024 * 1024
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
