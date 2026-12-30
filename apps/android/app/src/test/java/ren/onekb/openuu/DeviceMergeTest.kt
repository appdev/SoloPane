package ren.onekb.openuu

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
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

    private fun lan(key: String, ip: String = "192.168.1.8", code: String = this.code) =
        DiscoveredPeer("X", "Mac mini", "macos", listOf(ip), 39481, 1, code, key)

    @Test
    fun discoveredDeviceMatchesOnlyTheSameKeyOrTarget() {
        val saved = entry("a", "10.0.0.2", key = "K").copy(savedPin = "pin", deviceCode = code)
        val list = listOf(saved)
        assertEquals(saved, DeviceBookRepository.findDiscovered(list, lan("K")))
        assertEquals(saved, DeviceBookRepository.findDiscovered(list, lan("", ip = "10.0.0.2", code = "")))
        // 设备 ID 和设备码都报成一样的，公钥不对就不算。
        assertNull(DeviceBookRepository.findDiscovered(list, lan("Z")))
        assertNull(DeviceBookRepository.findDiscovered(list, lan("Z", ip = "10.0.0.2")))
    }

    @Test
    fun savingADiscoveredDeviceLeavesOtherEntriesAlone() {
        val saved = entry("a", "10.0.0.2", key = "K").copy(savedPin = "pin", favorite = true, notes = "备注", deviceCode = code)
        assertEquals(listOf(saved), DeviceBookRepository.addDiscovered(listOf(saved), lan("K")))

        val list = DeviceBookRepository.addDiscovered(listOf(saved), lan("Z"))
        assertEquals(saved, list.first())
        assertEquals(2, list.size)
        assertEquals(code, list.last().target)
        assertEquals("", list.last().savedPin)
        assertEquals(list, DeviceBookRepository.addDiscovered(list, lan("Z")))
    }

    @Test
    fun anotherHostWithAKnownCodeDoesNotTakeOverTheEntry() {
        val list = listOf(entry("a", "10.0.0.2", key = "K").copy(savedPin = "pin", deviceCode = code))
        assertEquals(list, connect(list, code, "X", "Z"))
        assertEquals(100L, connect(list, code, "X", "K").single().lastConnectedMs)
    }
}
