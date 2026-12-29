package com.zephyr.engine.core

import java.io.File

/**
 * Contract §26.b `testOverrideScript(source, sampleYaml)`: the sample is the subscription's own raw body. Core keeps it
 * but does not export it, so the platform keeps the last fetched / imported body per subscription (as iOS does) in
 * `<dataDir>/script-samples/<id>.yaml`. Written on import and update, removed with the subscription. Best effort:
 * a failed write only means the next test run fetches the body again.
 */
class ScriptSamples(private val dir: File) {
    private fun file(id: String) = File(dir, id.replace(Regex("[^A-Za-z0-9._-]"), "_") + ".yaml")

    fun read(id: String): String? = runCatching { file(id).takeIf { it.isFile }?.readText() }.getOrNull()

    fun write(id: String, body: String) {
        runCatching {
            dir.mkdirs()
            val f = file(id)
            val tmp = File(dir, f.name + ".tmp")
            tmp.writeText(body)
            if (!tmp.renameTo(f)) { f.delete(); tmp.renameTo(f) }
        }.onFailure { android.util.Log.w("Zephyr", "script sample not saved: ${it.message}") }
    }

    fun delete(id: String) { runCatching { file(id).delete() } }
}
