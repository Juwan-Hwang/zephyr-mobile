package com.zephyr.app.vpn

import android.content.Context
import android.net.ConnectivityManager
import android.net.LinkProperties
import android.net.Network
import android.net.NetworkCapabilities
import android.net.NetworkRequest
import android.os.Build
import android.os.Handler
import android.os.HandlerThread
import com.zephyr.engine.core.SingboxNet
import java.net.Inet4Address
import java.net.NetworkInterface
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit

/**
 * Contract §30.b ② / §30.d: Android 11+ apps cannot read netlink, so sing-box learns the underlying networks from us.
 * Every change seen by [ConnectivityManager.NetworkCallback] (available / lost / link properties / capabilities) pushes
 * the interface list first, then the default network — all on one HandlerThread, so pushes never overlap (§30.e).
 * Only real networks are listed (NOT_VPN): never our own tun. The app is excluded from its own VPN, so its default
 * network is the underlying one.
 */
class SingboxNetworkPusher(context: Context, private val sink: Sink) {
    interface Sink {
        /** `zs_update_interfaces`; null = accepted. */
        fun interfaces(json: String): String?
        /** `zs_update_default_interface`; [index] -1 = no network. */
        fun defaultInterface(name: String, index: Int, expensive: Boolean, constrained: Boolean): String?
    }

    private val cm = context.getSystemService(ConnectivityManager::class.java)
    private val thread = HandlerThread("zs-network").apply { start() }
    private val handler = Handler(thread.looper)
    // Touched only on [handler]'s thread.
    private val links = LinkedHashMap<Network, LinkProperties?>()
    private val caps = HashMap<Network, NetworkCapabilities?>()
    private var defaultNet: Network? = null
    @Volatile private var stopped = false

    private val all = object : ConnectivityManager.NetworkCallback() {
        override fun onAvailable(network: Network) { links.putIfAbsent(network, cm?.getLinkProperties(network)); caps.putIfAbsent(network, cm?.getNetworkCapabilities(network)); push() }
        override fun onLost(network: Network) { links.remove(network); caps.remove(network); push() }
        override fun onLinkPropertiesChanged(network: Network, lp: LinkProperties) { links[network] = lp; push() }
        override fun onCapabilitiesChanged(network: Network, nc: NetworkCapabilities) { caps[network] = nc; push() }
    }

    private val defaultCb = object : ConnectivityManager.NetworkCallback() {
        override fun onAvailable(network: Network) { defaultNet = network; push() }
        override fun onLost(network: Network) { if (defaultNet == network) defaultNet = null; push() }
        override fun onLinkPropertiesChanged(network: Network, lp: LinkProperties) { if (defaultNet == network) push() }
        override fun onCapabilitiesChanged(network: Network, nc: NetworkCapabilities) { if (defaultNet == network) push() }
    }

    /**
     * Pushes the current state once and waits for it (§30.b: before `zs_start`), then follows changes. False when
     * the first push did not finish in time; the callbacks still follow.
     */
    fun start(): Boolean {
        val c = cm ?: return false
        val done = CountDownLatch(1)
        handler.post {
            @Suppress("DEPRECATION") // allNetworks: one-time snapshot; the callbacks below keep it current
            runCatching { c.allNetworks }.getOrDefault(emptyArray()).forEach { n ->
                val nc = c.getNetworkCapabilities(n)
                if (nc != null && nc.hasCapability(NetworkCapabilities.NET_CAPABILITY_NOT_VPN)) { links[n] = c.getLinkProperties(n); caps[n] = nc }
            }
            defaultNet = c.activeNetwork?.takeIf { links.containsKey(it) }
            push()
            done.countDown()
        }
        val pushed = done.await(START_WAIT_MS, TimeUnit.MILLISECONDS)
        val request = NetworkRequest.Builder()
            .addCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)
            .addCapability(NetworkCapabilities.NET_CAPABILITY_NOT_VPN)
            .build()
        runCatching { c.registerNetworkCallback(request, all, handler) }.onFailure { android.util.Log.w("Zephyr", "zs network callback: ${it.message}") }
        runCatching { c.registerDefaultNetworkCallback(defaultCb, handler) }.onFailure { android.util.Log.w("Zephyr", "zs default callback: ${it.message}") }
        return pushed
    }

    fun stop() {
        stopped = true
        cm?.let { c -> runCatching { c.unregisterNetworkCallback(all) }; runCatching { c.unregisterNetworkCallback(defaultCb) } }
        thread.quitSafely()
    }

    private fun push() {
        if (stopped) return
        val ifaces = links.mapNotNull { (n, lp) -> lp?.let { iface(it, caps[n]) } }
        sink.interfaces(SingboxNet.interfacesJson(ifaces))?.let { android.util.Log.w("Zephyr", "zs_update_interfaces: $it") }
        val d = defaultNet
        val lp = d?.let { links[it] ?: cm?.getLinkProperties(it) }
        val name = lp?.interfaceName
        val index = name?.let(::indexOf) ?: -1
        val nc = d?.let { caps[it] ?: cm?.getNetworkCapabilities(it) }
        val expensive = nc != null && !nc.hasCapability(NetworkCapabilities.NET_CAPABILITY_NOT_METERED)
        // Data Saver (§30.d constrained); its toggle has no network callback, the next network change carries it.
        val constrained = runCatching { cm?.restrictBackgroundStatus == ConnectivityManager.RESTRICT_BACKGROUND_STATUS_ENABLED }.getOrDefault(false)
        val err = if (index > 0 && name != null) sink.defaultInterface(name, index, expensive, constrained) else sink.defaultInterface("", -1, false, false)
        err?.let { android.util.Log.w("Zephyr", "zs_update_default_interface: $it") }
    }

    private fun iface(lp: LinkProperties, nc: NetworkCapabilities?): SingboxNet.Iface? {
        val name = lp.interfaceName ?: return null
        val ni = runCatching { NetworkInterface.getByName(name) }.getOrNull() ?: return null
        val type = when {
            nc == null -> SingboxNet.Type.OTHER
            nc.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) -> SingboxNet.Type.WIFI
            nc.hasTransport(NetworkCapabilities.TRANSPORT_CELLULAR) -> SingboxNet.Type.CELLULAR
            nc.hasTransport(NetworkCapabilities.TRANSPORT_ETHERNET) -> SingboxNet.Type.ETHERNET
            else -> SingboxNet.Type.OTHER
        }
        val flags = runCatching {
            SingboxNet.flags(
                up = ni.isUp, loopback = ni.isLoopback, pointToPoint = ni.isPointToPoint, multicast = ni.supportsMulticast(),
                broadcast = ni.interfaceAddresses.any { it.address is Inet4Address && it.broadcast != null },
            )
        }.getOrDefault(SingboxNet.IFF_UP or SingboxNet.IFF_RUNNING)
        val mtu = (if (Build.VERSION.SDK_INT >= 29) lp.mtu else 0).takeIf { it > 0 } ?: runCatching { ni.mtu }.getOrDefault(0)
        return SingboxNet.Iface(
            name = name,
            index = ni.index,
            mtu = mtu,
            addresses = lp.linkAddresses.map { it.toString() },
            flags = flags,
            type = type,
            dns = lp.dnsServers.mapNotNull { it.hostAddress },
            metered = nc != null && !nc.hasCapability(NetworkCapabilities.NET_CAPABILITY_NOT_METERED),
        )
    }

    private fun indexOf(name: String): Int? = runCatching { NetworkInterface.getByName(name)?.index }.getOrNull()?.takeIf { it > 0 }

    private companion object { const val START_WAIT_MS = 2_000L }
}
