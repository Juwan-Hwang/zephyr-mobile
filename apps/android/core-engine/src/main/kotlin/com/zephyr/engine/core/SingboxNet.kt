package com.zephyr.engine.core

import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.buildJsonArray
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put

/** Contract §30.d / §30.e payloads the VPN process hands to sing-box. Pure, so they are unit tested. */
object SingboxNet {
    /** Linux `IFF_*` bits (§30.d). */
    const val IFF_UP = 0x1
    const val IFF_BROADCAST = 0x2
    const val IFF_LOOPBACK = 0x8
    const val IFF_POINTOPOINT = 0x10
    const val IFF_RUNNING = 0x40
    const val IFF_MULTICAST = 0x1000

    enum class Type(val id: String) { WIFI("wifi"), CELLULAR("cellular"), ETHERNET("ethernet"), OTHER("other") }

    data class Iface(
        val name: String,
        val index: Int,
        val mtu: Int,
        val addresses: List<String>,
        val flags: Int,
        val type: Type,
        val dns: List<String>,
        val metered: Boolean,
    )

    fun flags(up: Boolean, loopback: Boolean, pointToPoint: Boolean, multicast: Boolean, broadcast: Boolean): Int =
        (if (up) IFF_UP or IFF_RUNNING else 0) or (if (loopback) IFF_LOOPBACK else 0) or (if (pointToPoint) IFF_POINTOPOINT else 0) or
            (if (multicast) IFF_MULTICAST else 0) or (if (broadcast) IFF_BROADCAST else 0)

    /**
     * The `zs_update_interfaces` array. Go rejects the whole list for one bad entry, so entries without a name or a
     * positive index are left out here; a second interface with the same name is dropped too (Go keeps the first).
     */
    fun interfacesJson(list: List<Iface>): String {
        val seen = HashSet<String>()
        return buildJsonArray {
            list.filter { it.name.isNotBlank() && it.index > 0 && seen.add(it.name) }.forEach { i ->
                add(buildJsonObject {
                    put("name", i.name)
                    put("index", i.index)
                    if (i.mtu > 0) put("mtu", i.mtu)
                    put("addresses", JsonArray(i.addresses.map { JsonPrimitive(it) }))
                    put("flags", i.flags)
                    put("type", i.type.id)
                    put("dns", JsonArray(i.dns.map { JsonPrimitive(it) }))
                    put("metered", i.metered)
                })
            }
        }.toString()
    }

    /** `find_owner`'s answer: `{"uid":10123,"packages":["com.example"]}`; null for an unknown uid. */
    fun ownerJson(uid: Int, packages: List<String>): String? {
        if (uid < 0) return null
        return buildJsonObject {
            put("uid", uid)
            put("packages", JsonArray(packages.map { JsonPrimitive(it) }))
        }.toString()
    }

    /** Literal IPv4 / IPv6 text only (no host names): find_owner must never trigger a DNS lookup. */
    fun isIpLiteral(s: String): Boolean = s.isNotEmpty() && s.length <= 45 && s.all { it.isDigit() || it in "abcdefABCDEF.:%" } &&
        (s.contains(':') || s.count { it == '.' } == 3)
}
