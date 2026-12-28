package com.zephyr.app.vpn

import android.net.ConnectivityManager
import android.net.InetAddresses
import android.net.VpnService
import android.os.Build
import android.os.Process
import android.system.OsConstants
import com.zephyr.engine.core.Mihomo
import com.zephyr.engine.core.SingboxNet
import java.net.InetSocketAddress
import java.util.concurrent.ConcurrentHashMap

/**
 * Contract §30.e, VPN process side: sing-box's outbound sockets go through [VpnService.protect] so they leave by the
 * real network instead of looping into our own tun; connection owners come from
 * [ConnectivityManager.getConnectionOwnerUid] (API 29+). Called on Go threads, concurrently; nothing here blocks
 * (no network IO, no UI). After [release] every protect fails (fail-closed): the service is going away.
 */
class SingboxPlatform(private val service: VpnService) : Mihomo.SingboxPlatform {
    @Volatile private var alive = true
    private val cm = service.getSystemService(ConnectivityManager::class.java)
    private val packages = ConcurrentHashMap<Int, List<String>>()

    override fun protect(fd: Int): Boolean = alive && runCatching { service.protect(fd) }.getOrDefault(false)

    override fun findOwner(ipProtocol: Int, srcIp: String, srcPort: Int, dstIp: String, dstPort: Int): String? {
        if (!alive || Build.VERSION.SDK_INT < 29 || cm == null) return null
        val proto = when (ipProtocol) { 6 -> OsConstants.IPPROTO_TCP; 17 -> OsConstants.IPPROTO_UDP; else -> return null }
        if (!SingboxNet.isIpLiteral(srcIp) || !SingboxNet.isIpLiteral(dstIp)) return null
        val uid = runCatching {
            cm.getConnectionOwnerUid(
                proto,
                InetSocketAddress(InetAddresses.parseNumericAddress(srcIp), srcPort),
                InetSocketAddress(InetAddresses.parseNumericAddress(dstIp), dstPort),
            )
        }.getOrDefault(Process.INVALID_UID)
        if (uid == Process.INVALID_UID) return null
        // Package names per uid do not change while the tunnel runs often enough to matter; cached (§30.e allows it).
        val names = packages.getOrPut(uid) { runCatching { service.packageManager.getPackagesForUid(uid)?.toList() }.getOrNull().orEmpty() }
        return SingboxNet.ownerJson(uid, names)
    }

    /** The tunnel is stopping: refuse every protect from here on. */
    fun release() { alive = false; packages.clear() }
}
