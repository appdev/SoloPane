package ren.onekb.openuu

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class DeviceMergeTest {
    private val code = "123456789"
    private val peer = TrustedPeer("X", "Mac mini", "", "K", code, "", "", 1L)

    private fun entry(id: String, target: String, deviceId: String = "X", key: String? = null, alias: String = "Mac mini") =
        DeviceBookEntry(id = id, alias = alias, target = target, remoteDeviceId = deviceId, remoteKey = key)

    private fun connect(list: List<DeviceBookEntry>, target: String, deviceId: String, key: String) =
        DeviceBookRepository.applyConnected(list, target, deviceId, key, "Mac mini", 100L)

    private fun sync(list: List<DeviceBookEntry>) =
        DeviceBookRepository.mergeDuplicates(DeviceBookRepository.adoptTrustedKey(list, peer), "X", "K", "Mac mini")

    @Test
    fun verifiedRoutesBecomeOneEntry() {
        val byCode = entry("a", code, key = "K", alias = "书房").copy(savedPin = "pin", favorite = true, deviceCode = code)
        val merged = connect(listOf(byCode, entry("b", "100.64.0.8", deviceId = "", key = "")), "100.64.0.8:39481", "X", "K")
        val kept = merged.single()
        assertEquals("b", kept.id)
        assertEquals("书房", kept.alias)
        assertEquals("100.64.0.8", kept.target)
        assertEquals("pin", kept.savedPin)
        assertEquals(code, kept.deviceCode)
        assertTrue(kept.favorite)
    }

    @Test
    fun unverifiedOrMismatchedPeersStaySeparate() {
        var list = listOf(entry("a", code, key = "K"), entry("b", "10.0.0.2", ""), entry("c", "10.0.0.3", ""))
        list = connect(list, "10.0.0.2", "X", "")
        list = connect(list, "10.0.0.3", "X", "Z")
        assertEquals(3, sync(list).size)
    }

    @Test
    fun legacyDuplicatesJoinOnlyAVerifiedEntry() {
        val addresses = listOf(entry("b", "192.168.1.5"), entry("c", "100.64.0.8"))
        assertEquals(2, sync(addresses).size)

        val kept = sync(listOf(entry("a", code)) + addresses).single()
        assertEquals("a", kept.id)
        assertEquals("192.168.1.5\n100.64.0.8", kept.notes)
    }
}
