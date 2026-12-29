import com.android.build.api.artifact.SingleArtifact
import java.io.ByteArrayOutputStream
import java.util.zip.ZipFile
import javax.inject.Inject
import org.gradle.process.ExecOperations

plugins {
    alias(libs.plugins.android.application)
    alias(libs.plugins.kotlin.compose)
    alias(libs.plugins.kotlin.serialization)
    alias(libs.plugins.paparazzi)
}

/** ABIs core-mobile and libzmihomo are built for (tools/build-android-libs.sh, tools/build-mihomo.sh). */
val SHIPPED_ABIS = listOf("arm64-v8a", "x86_64")

/**
 * Split APKs per ABI when a release APK is assembled (`assembleRelease`, `packageRelease`) on its own, or on request
 * (`-Pzephyr.splitAbi=true` / `false`). Debug builds keep one APK: CI installs it on the x86_64 16 KB emulator.
 * Not together with a bundle task in the same invocation: AGP fails `buildReleasePreBundle` when splits and
 * shrinkResources meet a bundle build ("Multiple shrunk-resources files", issuetracker.google.com/402800800).
 */
val splitAbi: Boolean = providers.gradleProperty("zephyr.splitAbi").orNull?.toBoolean() ?: run {
    val tasks = gradle.startParameter.taskNames.map { it.substringAfterLast(':') }
    tasks.any { Regex("(?i)^(assemble|package)\\w*release$").matches(it) } && tasks.none { Regex("(?i)^bundle").containsMatchIn(it) }
}

android {
    namespace = "com.zephyr.app"
    compileSdk = 37
    defaultConfig {
        // D3（docs/release.md）：上架标识 com.juwanh.zephyr；namespace / Kotlin 包名保持 com.zephyr.app（只影响代码包名）。
        applicationId = "com.juwanh.zephyr"
        minSdk = 28
        targetSdk = 36
        // P1-1：build number = CI run_number（-Pzephyr.versionCode=N）；本地默认 1。
        versionCode = providers.gradleProperty("zephyr.versionCode").orNull?.toInt() ?: 1
        // 发布流水线可传 -Pzephyr.versionName=<tag 去掉 mobile-v>；本地默认 1.0。
        versionName = providers.gradleProperty("zephyr.versionName").orNull?.takeIf(String::isNotBlank) ?: "1.0"
        // ./gradlew -Pzephyr.demo=true installDebug → starts in the prototype's connected "2:14:07" state.
        buildConfigField("double", "CORE_SEED", (providers.gradleProperty("zephyr.coreSeed").orNull ?: "0.0"))
        // core-mobile and mihomo ship only for these ABIs (tools/build-*.sh); dropping JNA's armeabi/mips/x86
        // stubs keeps the APK lean and avoids installing on devices where the engine cannot load.
        // AGP rejects ndk.abiFilters together with splits.abi, so a split build relies on the jniLibs excludes below.
        if (!splitAbi) ndk { abiFilters += SHIPPED_ABIS }
        buildConfigField("boolean", "DEMO", (providers.gradleProperty("zephyr.demo").orNull == "true").toString())
    }
    // minSdk 28: calling a newer API without a version check must fail the build, not crash a device.
    lint { fatal += "NewApi"; ignoreTestSources = true }
    // R P0-2：release 签名从环境变量读（流水线 .github/workflows/release-android.yml 把 keystore 解到临时文件）。
    // 四个变量都在才启用；缺任意一个（本地、PR CI）就退回 debug 签名，只用于测试。上传密钥只放在仓库 Secrets，不入库。
    val releaseKeystore = System.getenv("ZEPHYR_ANDROID_KEYSTORE")?.takeIf { it.isNotBlank() && file(it).isFile }
    val releaseSigningEnv = listOf("ZEPHYR_ANDROID_KEYSTORE_PASSWORD", "ZEPHYR_ANDROID_KEY_ALIAS", "ZEPHYR_ANDROID_KEY_PASSWORD")
        .associateWith { System.getenv(it)?.takeIf(String::isNotBlank) }
    val hasReleaseSigning = releaseKeystore != null && releaseSigningEnv.values.all { it != null }
    // 只配了一部分（例如 keystore 路径写错、少一个 Secret）时直接失败，不悄悄退回 debug 签名；只报变量名，不打印值。
    val signingEnvSet = (listOf("ZEPHYR_ANDROID_KEYSTORE") + releaseSigningEnv.keys).filter { !System.getenv(it).isNullOrBlank() }
    if (signingEnvSet.isNotEmpty() && !hasReleaseSigning) {
        val missing = buildList {
            if (releaseKeystore == null) add("ZEPHYR_ANDROID_KEYSTORE（未设置或不是文件）")
            releaseSigningEnv.filterValues { it == null }.keys.forEach(::add)
        }
        throw GradleException("release 签名配置不完整：缺少 ${missing.joinToString("、")}")
    }
    if (hasReleaseSigning) {
        signingConfigs.create("release") {
            storeFile = file(releaseKeystore!!)
            storePassword = releaseSigningEnv.getValue("ZEPHYR_ANDROID_KEYSTORE_PASSWORD")
            keyAlias = releaseSigningEnv.getValue("ZEPHYR_ANDROID_KEY_ALIAS")
            keyPassword = releaseSigningEnv.getValue("ZEPHYR_ANDROID_KEY_PASSWORD")
            enableV1Signing = false // minSdk 28：v2 + v3 足够
            enableV2Signing = true
            enableV3Signing = true
        }
    }
    buildTypes {
        release {
            isMinifyEnabled = true
            isShrinkResources = true
            proguardFiles(getDefaultProguardFile("proguard-android-optimize.txt"), "proguard-rules.pro")
            signingConfig = signingConfigs.getByName(if (hasReleaseSigning) "release" else "debug")
        }
    }
    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }
    // Ship only the App's own languages (keeps library translations out); keep in sync with res/xml/locales_config.xml.
    androidResources { localeFilters += listOf("en", "zh", "ja", "ko", "ru", "es", "fa", "tk", "my", "ar", "ur", "sw", "tr", "vi") }
    buildFeatures { compose = true; buildConfig = true }
    packaging {
        resources.excludes += "/META-INF/{AL2.0,LGPL2.1}"
        // Same effect as the abiFilters above, also for split builds: only arm64-v8a / x86_64 native code ships.
        jniLibs.excludes += listOf("lib/armeabi/**", "lib/armeabi-v7a/**", "lib/x86/**", "lib/mips/**", "lib/mips64/**", "lib/riscv64/**", "lib/loongarch64/**")
    }
    // Contract §27.g: release APKs per ABI (the merged mihomo + sing-box library is ~37 MiB compressed per ABI), plus
    // a universal APK for testing. AAB is split by Play anyway (not built with splits on, see splitAbi). Debug stays one APK
    // with both ABIs (the android-16k CI job installs it on an x86_64 emulator). Outputs: app-arm64-v8a-release.apk,
    // app-x86_64-release.apk, app-universal-release.apk.
    splits {
        abi {
            isEnable = splitAbi
            reset()
            include(*SHIPPED_ABIS.toTypedArray())
            isUniversalApk = true
        }
    }
}

dependencies {
    implementation(project(":core-engine"))
    implementation(project(":design"))
    implementation(libs.androidx.core.ktx)
    implementation(libs.androidx.work.runtime)
    // QR import (contract §15): CameraX preview + ZXing decoding, no Play services needed.
    implementation(libs.androidx.camera.camera2)
    implementation(libs.androidx.camera.lifecycle)
    implementation(libs.androidx.camera.view)
    implementation(libs.zxing.core)
    implementation(libs.androidx.activity.compose)
    implementation(libs.androidx.lifecycle.runtime.compose)
    implementation(libs.androidx.lifecycle.viewmodel.compose)
    implementation(libs.androidx.lifecycle.service)
    implementation(libs.androidx.navigation.compose)
    implementation(libs.androidx.glance.appwidget)
    implementation(libs.androidx.datastore.preferences)
    implementation(libs.androidx.profileinstaller)
    implementation(libs.kotlinx.coroutines.android)
    implementation(libs.kotlinx.serialization.json)
    debugImplementation(libs.compose.ui.tooling)
    testImplementation(libs.junit)
    testImplementation(libs.kotlinx.coroutines.test)
}

// Contract fixtures (command-parse-v1.json …) live at repo root; tests read them via this system property.
tasks.withType<Test>().configureEach {
    systemProperty("zephyr.fixtures", rootProject.file("../../contract/fixtures").absolutePath)
    inputs.dir(rootProject.file("../../contract/fixtures")).withPropertyName("contractFixtures").withPathSensitivity(PathSensitivity.RELATIVE)
    // §24 service logos: UnlockLogoTest checks the generated UnlockLogos.kt still matches services.json.
    systemProperty("zephyr.unlockLogos", rootProject.file("../../contract/unlock-logos").absolutePath)
    inputs.dir(rootProject.file("../../contract/unlock-logos")).withPropertyName("contractUnlockLogos").withPathSensitivity(PathSensitivity.RELATIVE)
}

// Local-only: run unit/screenshot tests on another JVM (e.g. x86_64 under qemu on aarch64 hosts, where
// Paparazzi's layoutlib has no native build). `-Pzephyr.testJava=/path/to/java`. CI leaves it unset.
providers.gradleProperty("zephyr.testJava").orNull?.let { java ->
    tasks.withType<Test>().configureEach {
        javaLauncher.unset()
        executable = java
        // ByteBuddy (Paparazzi) must self-attach: it can't spawn a helper JVM through qemu.
        jvmArgs("-Duser.timezone=UTC", "-Djdk.attach.allowAttachSelf=true", "-XX:+EnableDynamicAgentLoading")
    }
}

// ── 16 KB page alignment (Android 15+, Google Play requirement) ───────────────────────────────────
// Every 64-bit .so packaged into the APK must have PT_LOAD p_align >= 16384, otherwise it fails to load
// on 16 KB-page devices and Play rejects the update. Scans the merged native libs of each variant
// (ours + JNA + any AAR). Warns locally; `-Pzephyr.strict16k=true` (CI) turns violations into failures.
abstract class Verify16kAlignment : DefaultTask() {
    @get:InputFiles @get:PathSensitive(PathSensitivity.RELATIVE)
    abstract val libs: ConfigurableFileCollection
    @get:Input abstract val strict: Property<Boolean>

    @TaskAction fun verify() {
        val bad = mutableListOf<String>()
        libs.asFileTree.matching { include("**/arm64-v8a/*.so", "**/x86_64/*.so") }.forEach { so ->
            val align = minLoadAlign(so.readBytes())
            if (align != null && align < 16384) bad += "${so.parentFile.name}/${so.name}: p_align=$align"
        }
        if (bad.isEmpty()) return
        val msg = "Native libs not 16 KB aligned (link with -Wl,-z,max-page-size=16384):\n  " + bad.joinToString("\n  ")
        if (strict.get()) throw GradleException(msg) else logger.warn("w: $msg")
    }

    /** Smallest p_align among PT_LOAD segments of an ELF64 little-endian file; null if not ELF64. */
    private fun minLoadAlign(b: ByteArray): Long? {
        if (b.size < 64 || b[0] != 0x7f.toByte() || b[1] != 'E'.code.toByte() || b[4] != 2.toByte() || b[5] != 1.toByte()) return null
        fun u16(o: Int) = (b[o].toInt() and 0xff) or ((b[o + 1].toInt() and 0xff) shl 8)
        fun u32(o: Int) = u16(o).toLong() or (u16(o + 2).toLong() shl 16)
        fun u64(o: Int) = u32(o) or (u32(o + 4) shl 32)
        val phoff = u64(0x20).toInt(); val phentsize = u16(0x36); val phnum = u16(0x38)
        var min: Long? = null
        for (i in 0 until phnum) {
            val p = phoff + i * phentsize
            if (p + 56 > b.size) break
            if (u32(p) == 1L) { val a = u64(p + 48); min = if (min == null) a else minOf(min, a) }
        }
        return min
    }
}

// ── In-app 开源许可 page (GPL-3.0 distribution, docs/release.md §6) ────────────────────────────────
// The repo-root LICENSE / THIRD_PARTY_NOTICES.md / THIRD_PARTY_LICENSES.txt (from tools/gen-third-party.sh) are
// copied into the APK's assets/licenses/ at build time, so the App always ships the committed files, never a copy.
abstract class BundleLicenses : DefaultTask() {
    @get:InputFiles @get:PathSensitive(PathSensitivity.NAME_ONLY)
    abstract val sources: ConfigurableFileCollection
    @get:OutputDirectory abstract val outputDir: DirectoryProperty

    @TaskAction fun copy() {
        val dir = outputDir.get().dir("licenses").asFile
        dir.deleteRecursively(); dir.mkdirs()
        sources.forEach { f ->
            if (!f.isFile) throw GradleException("Missing license file: $f (run tools/gen-third-party.sh)")
            f.copyTo(File(dir, f.name), overwrite = true)
        }
    }
}
val bundleLicenses = tasks.register<BundleLicenses>("bundleLicenseAssets") {
    group = "build"
    description = "Copies the repo-root license files into assets/licenses/"
    sources.from(listOf("LICENSE", "THIRD_PARTY_NOTICES.md", "THIRD_PARTY_LICENSES.txt").map { rootProject.file("../../$it") })
    outputDir.set(layout.buildDirectory.dir("generated/licenseAssets"))
}

// ── R8 release check (docs/release.md, Issue #208) ────────────────────────────────────────────────
// CI already builds the minified release APK/AAB; this reads the dex of that APK and fails the build when a class
// the framework or a library creates by reflection lost its name or the constructor it is created with:
//   · Glance ActionCallback (actionRunCallback<T>(), no-arg; Glance 1.2.0 + R8 strips it, widget buttons go dead)
//   · WorkManager workers ((Context, WorkerParameters))
//   · manifest components (VpnService, TileService, receivers: no-arg)
//   · JNA / UniFFI entry points (com.sun.jna.Native, Mihomo's Library interface, MobileCore)
// The class list comes from the sources (top-level classes by their declared supertype), so a new ActionCallback or
// Worker is checked without editing this file. Runs as part of assembleRelease.
abstract class VerifyR8Keeps : DefaultTask() {
    @get:InputFiles @get:PathSensitive(PathSensitivity.RELATIVE) abstract val apkDir: DirectoryProperty
    @get:InputFiles @get:PathSensitive(PathSensitivity.RELATIVE) abstract val sources: ConfigurableFileCollection
    @get:Input abstract val alwaysKept: ListProperty<String>

    private val noArg = "<init>()V"
    private val workerCtor = "<init>(Landroid/content/Context;Landroidx/work/WorkerParameters;)V"

    @TaskAction fun verify() {
        val wanted = linkedMapOf<String, String?>() // class (binary name) → constructor signature, null = class only
        alwaysKept.get().forEach { wanted[it] = null }
        val decl = Regex("""(?m)^(?:public |internal |open |abstract |final )*class\s+(\w+)\s*(\([^)]*\))?\s*:\s*([^{\n]+)""")
        sources.asFileTree.matching { include("**/*.kt") }.forEach { f ->
            val text = f.readText()
            val pkg = Regex("""(?m)^package\s+([\w.]+)""").find(text)?.groupValues?.get(1) ?: return@forEach
            decl.findAll(text).forEach { m ->
                val supers = m.groupValues[3]
                val ctor = when {
                    Regex("""\bActionCallback\b""").containsMatchIn(supers) -> noArg
                    Regex("""\b(Coroutine|Listenable)?Worker\(""").containsMatchIn(supers) -> workerCtor
                    Regex("""\b(VpnService|TileService|BroadcastReceiver|GlanceAppWidgetReceiver)\(\)""").containsMatchIn(supers) -> noArg
                    else -> return@forEach
                }
                wanted["$pkg.${m.groupValues[1]}"] = ctor
            }
        }
        val apk = apkDir.get().asFile.walkTopDown().firstOrNull { it.isFile && it.name.endsWith(".apk") }
            ?: throw GradleException("verifyR8Keeps: no APK in ${apkDir.get().asFile}")
        val methods = mutableMapOf<String, MutableSet<String>>() // class → direct methods "name(params)ret"
        ZipFile(apk).use { zip ->
            zip.entries().asSequence().filter { Regex("""classes\d*\.dex""").matches(it.name) }.forEach { e ->
                Dex(zip.getInputStream(e).readBytes()).directMethods(methods)
            }
        }
        val problems = wanted.mapNotNull { (cls, ctor) ->
            val found = methods[cls]
            when {
                found == null -> "$cls: class missing or renamed"
                ctor != null && ctor !in found -> "$cls: constructor ${ctor.removePrefix("<init>")} removed"
                else -> null
            }
        }
        if (problems.isNotEmpty()) throw GradleException(
            "R8 removed what reflection needs in ${apk.name} (add -keep rules to app/proguard-rules.pro):\n  " + problems.joinToString("\n  "))
        logger.lifecycle("verifyR8Keeps: ${wanted.size} classes intact in ${apk.name}")
    }

    /** Minimal dex reader: class_defs → class_data direct methods, as "name(params)return" descriptors. */
    private class Dex(val b: ByteArray) {
        private fun u16(o: Int) = (b[o].toInt() and 0xff) or ((b[o + 1].toInt() and 0xff) shl 8)
        private fun u32(o: Int) = u16(o) or (u16(o + 2) shl 16)
        private var pos = 0
        private fun uleb(): Int {
            var r = 0; var shift = 0
            while (true) { val x = b[pos++].toInt() and 0xff; r = r or ((x and 0x7f) shl shift); if (x and 0x80 == 0) return r; shift += 7 }
        }
        private fun string(i: Int): String {
            pos = u32(u32(0x3C) + i * 4); uleb()
            val start = pos; while (b[pos] != 0.toByte()) pos++
            return String(b, start, pos - start, Charsets.UTF_8)
        }
        private fun type(i: Int) = string(u32(u32(0x44) + i * 4))
        private fun method(i: Int): String {
            val m = u32(0x5C) + i * 8
            val proto = u32(0x4C) + u16(m + 2) * 12
            val paramsOff = u32(proto + 8)
            val params = if (paramsOff == 0) "" else (0 until u32(paramsOff)).joinToString("") { type(u16(paramsOff + 4 + it * 2)) }
            return string(u32(m + 4)) + "(" + params + ")" + type(u32(proto + 4))
        }
        fun directMethods(into: MutableMap<String, MutableSet<String>>) {
            val defs = u32(0x64)
            for (c in 0 until u32(0x60)) {
                val def = defs + c * 32
                val desc = type(u32(def))
                val name = desc.removePrefix("L").removeSuffix(";").replace('/', '.')
                val set = into.getOrPut(name) { mutableSetOf() }
                val data = u32(def + 24)
                if (data == 0) continue
                pos = data
                val sf = uleb(); val inf = uleb(); val dm = uleb(); uleb()
                repeat((sf + inf) * 2) { uleb() }
                var idx = 0
                val ids = (0 until dm).map { idx += uleb(); uleb(); uleb(); idx }
                ids.forEach { set += method(it) }
            }
        }
    }
}

// ── Bundled kernel geodata (contract §20.d, docs/geodata.md) ──────────────────────────────────────
// tools/fetch-geodata.sh pulls the pinned snapshot (geoip.metadb + GeoSite.dat, sha256 from tools/geodata.lock) into
// the repo-root build/geodata cache (skips files whose hash already matches), then the files are copied to the APK's
// assets/geodata/. Nothing is committed. Release builds fail without them; debug builds only warn (offline dev
// machines still build; the app then falls back to mihomo's bounded 15 s download) and retry on the next build.
abstract class BundleGeodata : DefaultTask() {
    @get:InputFile @get:PathSensitive(PathSensitivity.NAME_ONLY) abstract val lockFile: RegularFileProperty
    @get:InputFile @get:PathSensitive(PathSensitivity.NAME_ONLY) abstract val script: RegularFileProperty
    @get:Internal abstract val cacheDir: DirectoryProperty
    @get:Input abstract val required: Property<Boolean>
    @get:OutputDirectory abstract val outputDir: DirectoryProperty
    @get:Inject abstract val exec: ExecOperations

    /** File names listed in tools/geodata.lock (`<name> <sha256> <url>` per line). */
    fun names(): List<String> = lockFile.get().asFile.readLines()
        .map { it.trim() }.filter { it.isNotEmpty() && !it.startsWith("#") }.map { it.split(Regex("\\s+")).first() }

    @TaskAction fun bundle() {
        val dir = outputDir.get().dir("geodata").asFile
        dir.deleteRecursively(); dir.mkdirs()
        val cache = cacheDir.get().asFile
        val log = ByteArrayOutputStream()
        val result = exec.exec {
            commandLine("bash", script.get().asFile.absolutePath, cache.absolutePath)
            standardOutput = log; errorOutput = log; isIgnoreExitValue = true
        }
        val missing = names().filterNot { File(cache, it).isFile }
        if (result.exitValue != 0 || missing.isNotEmpty()) {
            val msg = "Kernel geodata not bundled (tools/fetch-geodata.sh exit ${result.exitValue}, missing $missing):\n$log" +
                "Run tools/fetch-geodata.sh by hand or check the network; see docs/geodata.md."
            if (required.get()) throw GradleException(msg)
            logger.warn("w: $msg\nw: this debug APK ships without geodata (mihomo downloads it on first connect, ≤15 s).")
            return
        }
        names().forEach { File(cache, it).copyTo(File(dir, it), overwrite = true) }
        logger.lifecycle("geodata → assets/geodata: ${names()}")
    }
}

androidComponents {
    onVariants { variant ->
        variant.sources.assets?.addGeneratedSourceDirectory(bundleLicenses, BundleLicenses::outputDir)
        val geodata = tasks.register<BundleGeodata>("bundleGeodataAssets${variant.name.replaceFirstChar { it.uppercase() }}") {
            group = "build"
            description = "Fetches the pinned mihomo geodata snapshot into assets/geodata/ (docs/geodata.md)"
            lockFile.set(rootProject.file("../../tools/geodata.lock"))
            script.set(rootProject.file("../../tools/fetch-geodata.sh"))
            cacheDir.set(rootProject.layout.projectDirectory.dir("../../build/geodata"))
            required.set(variant.buildType == "release" || providers.gradleProperty("zephyr.requireGeodata").orNull == "true")
            // A debug build that could not fetch the files is not up to date: try again next build.
            outputs.upToDateWhen { t -> (t as BundleGeodata).names().all { t.outputDir.get().dir("geodata").file(it).asFile.isFile } }
        }
        variant.sources.assets?.addGeneratedSourceDirectory(geodata, BundleGeodata::outputDir)
        val cap = variant.name.replaceFirstChar { it.uppercase() }
        val check = tasks.register<Verify16kAlignment>("verify16kAlignment$cap") {
            group = "verification"
            description = "Checks 64-bit .so files of $cap are 16 KB page aligned"
            libs.from(layout.buildDirectory.dir("intermediates/merged_native_libs/${variant.name}"))
            strict.set(providers.gradleProperty("zephyr.strict16k").map { it.toBoolean() }.orElse(false))
            dependsOn("merge${cap}NativeLibs")
        }
        tasks.matching { it.name == "package$cap" }.configureEach { dependsOn(check) }
        if (variant.buildType == "release") {
            val r8 = tasks.register<VerifyR8Keeps>("verifyR8Keeps$cap") {
                group = "verification"
                description = "Checks R8 kept the reflection-created classes and constructors in the $cap APK"
                apkDir.set(variant.artifacts.get(SingleArtifact.APK))
                sources.from(layout.projectDirectory.dir("src/main/kotlin"))
                alwaysKept.set(listOf("com.sun.jna.Native", "com.zephyr.engine.core.Mihomo\$Lib", "com.zephyr.core.mobile.MobileCore"))
            }
            tasks.matching { it.name == "assemble$cap" }.configureEach { dependsOn(r8) }
        }
    }
}
