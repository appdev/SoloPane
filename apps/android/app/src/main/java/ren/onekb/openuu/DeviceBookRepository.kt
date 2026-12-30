package ren.onekb.openuu

import org.json.JSONArray
import java.io.File
import java.util.UUID

class DeviceBookRepository(filesDir: File) {
    private val file = File(filesDir, "device_book.json")
    private val lock = Any()

    fun loadAll(): List<DeviceBookEntry> = synchronized(lock) {
        if (!file.exists()) return emptyList()
        return try {
            val arr = JSONArray(file.readText(Charsets.UTF_8))
            val list = buildList {
                for (i in 0 until arr.length()) {
                    arr.optJSONObject(i)?.let { add(DeviceBookEntry.fromJson(it)) }
                }
            }
            sortEntries(list)
        } catch (_: Throwable) {
            emptyList()
        }
    }

    fun saveAll(entries: List<DeviceBookEntry>): List<DeviceBookEntry> = synchronized(lock) {
        val sorted = sortEntries(entries)
        try {
            file.parentFile?.mkdirs()
            val arr = JSONArray()
            sorted.forEach { arr.put(it.toJson()) }
            val tmp = File(file.parentFile, "${file.name}.tmp")
            tmp.writeText(arr.toString(2), Charsets.UTF_8)
            if (!tmp.renameTo(file)) {
                file.writeText(arr.toString(2), Charsets.UTF_8)
                tmp.delete()
            }
        } catch (_: Throwable) {
            // Ignore disk write failure on read-only storage
        }
        sorted
    }

    fun upsert(entry: DeviceBookEntry): List<DeviceBookEntry> = synchronized(lock) {
        val current = loadAll().toMutableList()
        val cleanTarget = sanitizeTargetForUse(entry.target)
        val normDigits = extractNineDigitCode(cleanTarget)
        val normalized = entry.copy(
            id = entry.id.ifBlank { UUID.randomUUID().toString() },
            alias = entry.alias.trim().ifBlank { cleanTarget },
            target = cleanTarget,
            deviceCode = entry.deviceCode.ifBlank { normDigits }
        )

        val idx = current.indexOfFirst {
            it.id == normalized.id ||
                (cleanTarget.isNotEmpty() && sanitizeTargetForUse(it.target) == cleanTarget) ||
                (normDigits.isNotEmpty() && it.deviceCode == normDigits)
        }
        if (idx >= 0) {
            val prev = current[idx]
            current[idx] = normalized.copy(
                id = prev.id,
                remoteDeviceId = normalized.remoteDeviceId.ifBlank { prev.remoteDeviceId },
                lastConnectedMs = maxOf(prev.lastConnectedMs, normalized.lastConnectedMs),
                // 换了地址，对面不一定还是原来那台，等连上重新验证。
                remoteKey = if (prev.target == cleanTarget) prev.remoteKey else ""
            )
        } else {
            // 局域网发现带来的设备 ID 只是对方自报的，没验证前不参与合并。
            current.add(normalized.copy(remoteKey = ""))
        }
        saveAll(current)
    }

    /** 把局域网里发现的设备存进列表，已有的不动。 */
    fun saveDiscovered(peer: DiscoveredPeer): List<DeviceBookEntry> = synchronized(lock) {
        saveAll(addDiscovered(loadAll(), peer))
    }

    fun delete(id: String): List<DeviceBookEntry> = synchronized(lock) {
        saveAll(loadAll().filterNot { it.id == id })
    }

    fun toggleFavorite(id: String): List<DeviceBookEntry> = synchronized(lock) {
        val updated = loadAll().map {
            if (it.id == id) it.copy(favorite = !it.favorite) else it
        }
        saveAll(updated)
    }

    fun syncFromTrustedPeers(trustedPeers: List<TrustedPeer>): List<DeviceBookEntry> = synchronized(lock) {
        val current = loadAll().toMutableList()
        var changed = false
        for (tp in trustedPeers) {
            val normCode = tp.deviceCode.filter { it.isDigit() }
            val idx = current.indexOfFirst { d ->
                (tp.deviceId.isNotBlank() && d.remoteDeviceId == tp.deviceId) ||
                    (normCode.length == 9 && d.deviceCode == normCode) ||
                    (tp.lastTicket.isNotBlank() && d.target == tp.lastTicket)
            }
            if (idx >= 0) {
                var item = current[idx]
                if (item.remoteDeviceId.isBlank() && tp.deviceId.isNotBlank()) {
                    item = item.copy(remoteDeviceId = tp.deviceId)
                    changed = true
                }
                if (item.deviceCode.isBlank() && normCode.length == 9) {
                    item = item.copy(deviceCode = normCode)
                    changed = true
                }
                if (tp.lastConnectedMs > item.lastConnectedMs) {
                    item = item.copy(lastConnectedMs = tp.lastConnectedMs)
                    changed = true
                }
                current[idx] = item
            } else {
                val target = tp.connectTarget
                if (target.isNotBlank()) {
                    current.add(
                        DeviceBookEntry(
                            id = UUID.randomUUID().toString(),
                            alias = tp.deviceName.ifBlank { L10n.t("device.default_mac") },
                            target = target,
                            port = OpenUUConstants.DEFAULT_PORT,
                            savedPin = "",
                            favorite = false,
                            notes = "",
                            remoteDeviceId = tp.deviceId,
                            deviceCode = normCode,
                            lastConnectedMs = tp.lastConnectedMs
                        )
                    )
                    changed = true
                }
            }
        }
        var merged: List<DeviceBookEntry> = current
        for (tp in trustedPeers) {
            merged = mergeDuplicates(adoptTrustedKey(merged, tp), tp.deviceId, tp.endpointId, tp.deviceName)
        }
        if (changed || merged != current) saveAll(merged) else sortEntries(merged)
    }

    /** 连上之后记下对方验证过的身份，并把同一台设备的其他条目并进来。 */
    fun recordConnected(target: String, deviceId: String, key: String, remoteName: String): List<DeviceBookEntry> =
        synchronized(lock) {
            saveAll(applyConnected(loadAll(), target, deviceId, key, remoteName, System.currentTimeMillis()))
        }

    private fun sortEntries(list: List<DeviceBookEntry>): List<DeviceBookEntry> {
        return list.sortedWith(
            compareByDescending<DeviceBookEntry> { it.favorite }
                .thenByDescending { it.lastConnectedMs }
                .thenBy { it.alias.lowercase() }
        )
    }

    companion object {
        /** 局域网里发现的设备对应哪一条。设备 ID、IP 都能被冒用或换人，只认公钥，或者目标完全相同的那条。 */
        internal fun findDiscovered(entries: List<DeviceBookEntry>, peer: DiscoveredPeer): DeviceBookEntry? {
            val key = peer.endpointId.trim()
            val target = sanitizeTargetForUse(peer.connectTarget)
            return entries.firstOrNull { key.isNotEmpty() && it.remoteKey == key }
                ?: entries.firstOrNull { target.isNotEmpty() && sanitizeTargetForUse(it.target) == target }
        }

        /** 新建的条目不带密码，也不去动设备码相同的旧条目。 */
        internal fun addDiscovered(entries: List<DeviceBookEntry>, peer: DiscoveredPeer): List<DeviceBookEntry> {
            val target = sanitizeTargetForUse(peer.connectTarget)
            if (target.isEmpty() || findDiscovered(entries, peer) != null) return entries
            return entries + DeviceBookEntry(
                id = UUID.randomUUID().toString(),
                alias = peer.deviceName.trim().ifBlank { target },
                target = target,
                port = peer.port,
                deviceCode = extractNineDigitCode(target),
                remoteKey = ""
            )
        }

        internal fun applyConnected(
            entries: List<DeviceBookEntry>,
            target: String,
            deviceId: String,
            key: String,
            remoteName: String,
            nowMs: Long
        ): List<DeviceBookEntry> {
            val clean = sanitizeTargetForUse(target)
            val code = extractNineDigitCode(clean)
            val prev = entries.firstOrNull {
                val saved = sanitizeTargetForUse(it.target)
                saved.equals(clean, ignoreCase = true) || "$saved:${it.port}".equals(clean, ignoreCase = true)
            } ?: entries.firstOrNull {
                // 只有设备码相同的，公钥也得对上，不然别的机器会接手这条和里面的密码。
                code.isNotEmpty() && it.deviceCode == code && key.isNotEmpty() && it.remoteKey == key
            } ?: return entries
            // 同一个地址后面换了机器，例如路由器重新分配了 IP。
            val hostChanged = (prev.remoteDeviceId.isNotEmpty() && deviceId.isNotEmpty() && prev.remoteDeviceId != deviceId) ||
                (!prev.remoteKey.isNullOrEmpty() && key.isNotEmpty() && prev.remoteKey != key)
            val connected = prev.copy(
                remoteDeviceId = deviceId.ifEmpty { prev.remoteDeviceId },
                deviceCode = code.ifEmpty { if (hostChanged) "" else prev.deviceCode },
                lastConnectedMs = nowMs,
                remoteKey = key
            )
            val updated = entries.map { if (it.id == prev.id) connected else it }
            return mergeDuplicates(updated, deviceId, key, remoteName, connected.id, hostChanged)
        }

        /** 旧记录没存公钥。设备码、公钥地址和连接串都绑定在公钥上，目标对得上就能补；只有 IP 的不补。 */
        internal fun adoptTrustedKey(entries: List<DeviceBookEntry>, tp: TrustedPeer): List<DeviceBookEntry> {
            if (tp.deviceId.isEmpty() || tp.endpointId.isEmpty()) return entries
            val code = tp.deviceCode.filter { it.isDigit() }
            return entries.map {
                val target = sanitizeTargetForUse(it.target)
                val bound = (code.length == 9 && target == code) || target == tp.endpointId ||
                    (tp.lastTicket.isNotEmpty() && target == tp.lastTicket)
                if (it.remoteKey == null && it.remoteDeviceId == tp.deviceId && bound) it.copy(remoteKey = tp.endpointId) else it
            }
        }

        /**
         * 把同一台设备的多条记录并成一条。设备 ID 是对方自报的，必须公钥也一致才算同一台；
         * 没存过公钥的旧记录只能并入已验证的那条，反过来不行。
         */
        internal fun mergeDuplicates(
            entries: List<DeviceBookEntry>,
            deviceId: String,
            key: String,
            remoteName: String,
            preferredId: String? = null,
            preferOtherAlias: Boolean = false
        ): List<DeviceBookEntry> {
            if (deviceId.isEmpty() || key.isEmpty()) return entries
            val sameId = entries.filter { it.remoteDeviceId == deviceId }
            val verified = sameId.filter { it.remoteKey == key }
            var kept = verified.firstOrNull { it.id == preferredId }
                ?: verified.maxByOrNull { it.lastConnectedMs } ?: return entries
            // 同一个设备 ID 出现过别的公钥时，说不清旧记录属于谁，留着不动。
            val keyIsUnique = sameId.all { it.remoteKey.isNullOrEmpty() || it.remoteKey == key }
            val others = sameId
                .filter { it.id != kept.id && (it.remoteKey == key || (it.remoteKey == null && keyIsUnique)) }
                .sortedByDescending { it.lastConnectedMs }
            if (others.isEmpty()) return entries

            fun isDefaultAlias(e: DeviceBookEntry) = e.alias.isBlank() || e.alias == e.target || e.alias == remoteName
            val customAlias = others.firstOrNull { !isDefaultAlias(it) }?.alias
            if (customAlias != null && (preferOtherAlias || isDefaultAlias(kept))) kept = kept.copy(alias = customAlias)
            for (other in others) {
                // 手填的地址只此一份，放进备注免得丢了；设备码另有字段，连接串会过期。
                val isAddress = extractNineDigitCode(other.target).isEmpty() &&
                    !other.target.startsWith("openuu://") && other.target != key && other.target != kept.target
                val lines = listOf(other.notes, if (isAddress) other.displayTarget else "")
                    .filter { it.isNotEmpty() && !kept.notes.contains(it) }
                kept = kept.copy(
                    savedPin = kept.savedPin.ifEmpty { other.savedPin },
                    deviceCode = kept.deviceCode.ifEmpty { other.deviceCode },
                    favorite = kept.favorite || other.favorite,
                    lastConnectedMs = maxOf(kept.lastConnectedMs, other.lastConnectedMs),
                    notes = (listOf(kept.notes).filter { it.isNotEmpty() } + lines).joinToString("\n")
                )
            }
            val removed = others.map { it.id }.toSet()
            return entries.filterNot { it.id in removed }.map { if (it.id == kept.id) kept else it }
        }

        fun isDeviceCodeLike(raw: String): Boolean {
            val clean = raw.trim()
            return clean.isNotEmpty() && clean.all { (it in '0'..'9') || it.isWhitespace() }
        }

        fun formatTargetInput(raw: String): String {
            if (raw.isEmpty()) return ""
            val trimmed = raw.trim()
            if (trimmed.isEmpty()) return ""
            if (trimmed.all { (it in '0'..'9') || it.isWhitespace() }) {
                val digits = trimmed.filter { it in '0'..'9' }
                if (digits.isEmpty()) return ""
                return digits.chunked(3).joinToString(" ")
            }
            if (raw.any { it.isWhitespace() }) {
                return raw.filterNot { it.isWhitespace() }
            }
            return raw
        }

        fun sanitizeTargetForUse(raw: String): String {
            val trimmed = raw.trim()
            if (trimmed.isEmpty()) return ""
            if (trimmed.all { (it in '0'..'9') || it.isWhitespace() || it == '-' }) {
                return trimmed.filter { it in '0'..'9' }
            }
            return trimmed.filterNot { it.isWhitespace() }
        }

        fun extractNineDigitCode(raw: String): String {
            val clean = raw.trim()
            if (clean.all { it.isDigit() || it == ' ' || it == '-' }) {
                val digits = clean.filter { it.isDigit() }
                if (digits.length == 9) return digits
            }
            return ""
        }
    }
}
