package ren.onekb.openuu

import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.provider.Settings
import androidx.core.content.FileProvider
import java.io.File
import java.io.FileOutputStream
import java.net.HttpURLConnection
import java.net.URL
import java.security.MessageDigest
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import org.json.JSONArray
import org.json.JSONObject

enum class UpdateChannel(val code: String, private val labelKey: String) {
    STABLE("stable", "upd.channel.stable"),
    BETA("beta", "upd.channel.beta");

    val label: String get() = L10n.t(labelKey)

    companion object {
        fun fromCode(raw: String?): UpdateChannel = when (raw?.trim()?.lowercase()) {
            "beta", "prerelease", "pre", "exp", "experimental" -> BETA
            else -> STABLE
        }
    }
}

enum class UpdateCheckPolicy(val code: String, private val labelKey: String) {
    LAUNCH_AND_DAILY("launch_and_daily", "upd.policy.launch_daily"),
    DAILY_ONLY("daily", "upd.policy.daily"),
    MANUAL_ONLY("manual", "upd.policy.manual");

    val label: String get() = L10n.t(labelKey)

    companion object {
        fun fromCode(raw: String?): UpdateCheckPolicy =
            entries.firstOrNull { it.code == raw?.trim() } ?: MANUAL_ONLY
    }
}

data class ReleaseUpdateInfo(
    val hasUpdate: Boolean,
    val isPrerelease: Boolean,
    val currentVersion: String,
    val latestVersion: String,
    val tagName: String,
    val title: String,
    val releaseNotes: String,
    val publishedAt: String,
    val htmlUrl: String,
    val assetName: String,
    val downloadUrl: String,
    val assetSizeBytes: Long,
    val assetSha256: String
) {
    val formattedSize: String
        get() = if (assetSizeBytes > 0L) {
            String.format(Locale.US, "%.1f MB", assetSizeBytes / 1048576.0)
        } else {
            ""
        }

    val formattedDate: String
        get() = if (publishedAt.length >= 10) publishedAt.substring(0, 10) else publishedAt
}

sealed class ApkInstallState {
    data object Idle : ApkInstallState()
    data class Downloading(val downloadedBytes: Long, val totalBytes: Long) : ApkInstallState()
    data class ReadyToInstall(val apkFile: File, val message: String) : ApkInstallState()
    data class Failed(val error: String) : ApkInstallState()

    val isBusy: Boolean
        get() = this is Downloading
}

class AppUpdater(
    private val appContext: Context,
    private val scope: CoroutineScope,
    private val onLog: (String) -> Unit
) {
    companion object {
        const val GITHUB_LATEST_API = "https://api.github.com/repos/appdev/SoloPane/releases/latest"
        const val GITHUB_RELEASES_LIST_API = "https://api.github.com/repos/appdev/SoloPane/releases?per_page=15"
        const val GITHUB_RELEASES_PAGE = "https://github.com/appdev/SoloPane/releases/latest"
        private const val PREFS_NAME = "openuu_updater_prefs"
        private const val KEY_POLICY = "policy"
        private const val KEY_CHANNEL = "channel"
        private const val KEY_LAST_CHECK = "last_check_sec"
        private const val KEY_SKIPPED_VER = "skipped_ver"

        /** Non-empty prerelease identifier marks a Beta build and renders the BETA badge. Leave empty on stable builds. */
        const val PRERELEASE_TAG = ""

        val currentVersion: String
            get() = BuildConfig.VERSION_NAME.ifBlank { "0.15.0" }

        val isBeta: Boolean
            get() = PRERELEASE_TAG.isNotEmpty() || currentVersion.contains('-')

        val fullSemVer: String
            get() = if (currentVersion.contains('-') || PRERELEASE_TAG.isEmpty()) {
                currentVersion
            } else {
                "$currentVersion-$PRERELEASE_TAG"
            }

        val displayVersion: String
            get() = if (fullSemVer.startsWith("v")) fullSemVer else "v$fullSemVer"

        fun parseSemVer(raw: String): Triple<Int, Int, Int>? = parseSemVerFull(raw)?.first

        private fun parseSemVerFull(raw: String): Pair<Triple<Int, Int, Int>, List<String>>? {
            val noBuild = raw.trim().trimStart('v', 'V').substringBefore('+')
            val dashIdx = noBuild.indexOf('-')
            val core = if (dashIdx >= 0) noBuild.substring(0, dashIdx) else noBuild
            val pre = if (dashIdx >= 0) {
                noBuild.substring(dashIdx + 1).split('.').filter { it.isNotEmpty() }
            } else {
                emptyList()
            }
            val parts = core.split('.')
            val maj = parts.getOrNull(0)?.toIntOrNull() ?: return null
            val min = parts.getOrNull(1)?.toIntOrNull() ?: 0
            val pat = parts.getOrNull(2)?.toIntOrNull() ?: 0
            return Triple(maj, min, pat) to pre
        }

        fun compareSemVer(aRaw: String, bRaw: String): Int? {
            val (ac, ap) = parseSemVerFull(aRaw) ?: return null
            val (bc, bp) = parseSemVerFull(bRaw) ?: return null
            if (ac.first != bc.first) return ac.first.compareTo(bc.first)
            if (ac.second != bc.second) return ac.second.compareTo(bc.second)
            if (ac.third != bc.third) return ac.third.compareTo(bc.third)
            if (ap.isEmpty() && bp.isEmpty()) return 0
            if (ap.isEmpty()) return 1
            if (bp.isEmpty()) return -1
            val n = maxOf(ap.size, bp.size)
            for (i in 0 until n) {
                if (i >= ap.size) return -1
                if (i >= bp.size) return 1
                val ai = ap[i]
                val bi = bp[i]
                if (ai == bi) continue
                val an = ai.toLongOrNull()
                val bn = bi.toLongOrNull()
                if (an != null && bn != null) return an.compareTo(bn)
                if (an != null) return -1
                if (bn != null) return 1
                return ai.compareTo(bi)
            }
            return 0
        }

        fun isNewer(current: String, latest: String): Boolean =
            (compareSemVer(latest, current) ?: 0) > 0
    }

    private val prefs = appContext.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)

    private val _policy = MutableStateFlow(UpdateCheckPolicy.fromCode(prefs.getString(KEY_POLICY, null)))
    val policy: StateFlow<UpdateCheckPolicy> = _policy.asStateFlow()

    private val _channel = MutableStateFlow(UpdateChannel.fromCode(prefs.getString(KEY_CHANNEL, null)))
    val channel: StateFlow<UpdateChannel> = _channel.asStateFlow()

    private val _isChecking = MutableStateFlow(false)
    val isChecking: StateFlow<Boolean> = _isChecking.asStateFlow()

    private val _releaseInfo = MutableStateFlow<ReleaseUpdateInfo?>(null)
    val releaseInfo: StateFlow<ReleaseUpdateInfo?> = _releaseInfo.asStateFlow()

    private val _statusSummary = MutableStateFlow(L10n.t("upd.status.current", displayVersion))
    val statusSummary: StateFlow<String> = _statusSummary.asStateFlow()

    private var lastErrorMessage: String? = null

    private val _showUpdateDialog = MutableStateFlow(false)
    val showUpdateDialog: StateFlow<Boolean> = _showUpdateDialog.asStateFlow()

    private val _installState = MutableStateFlow<ApkInstallState>(ApkInstallState.Idle)
    val installState: StateFlow<ApkInstallState> = _installState.asStateFlow()

    private var downloadJob: Job? = null

    init {
        refreshLastCheckLabel()
        startScheduledLoop()
    }

    fun setPolicy(newPolicy: UpdateCheckPolicy) {
        _policy.value = newPolicy
        prefs.edit().putString(KEY_POLICY, newPolicy.code).apply()
    }

    fun setChannel(newChannel: UpdateChannel) {
        if (_channel.value == newChannel) return
        _channel.value = newChannel
        prefs.edit().putString(KEY_CHANNEL, newChannel.code).apply()
        _releaseInfo.value = null
        lastErrorMessage = null
        refreshLastCheckLabel()
        checkForUpdates(manual = false, suppressDialog = false)
    }

    fun setShowUpdateDialog(visible: Boolean) {
        _showUpdateDialog.value = visible
    }

    fun skipCurrentAvailableVersion() {
        val ver = _releaseInfo.value?.latestVersion.orEmpty()
        if (ver.isNotBlank()) {
            prefs.edit().putString(KEY_SKIPPED_VER, ver).apply()
            _showUpdateDialog.value = false
            onLog(L10n.t("upd.log.skipped", ver))
        }
    }

    private fun startScheduledLoop() {
        scope.launch {
            delay(2200L)
            runScheduledCheckIfDue(isLaunch = true)
            while (true) {
                delay(6L * 3600L * 1000L)
                runScheduledCheckIfDue(isLaunch = false)
            }
        }
    }

    private fun runScheduledCheckIfDue(isLaunch: Boolean) {
        when (_policy.value) {
            UpdateCheckPolicy.MANUAL_ONLY -> return
            UpdateCheckPolicy.LAUNCH_AND_DAILY -> {
                if (isLaunch || isDailyDue()) checkForUpdates(manual = false)
            }
            UpdateCheckPolicy.DAILY_ONLY -> {
                if (isDailyDue()) checkForUpdates(manual = false)
            }
        }
    }

    private fun isDailyDue(): Boolean {
        val last = prefs.getLong(KEY_LAST_CHECK, 0L)
        if (last <= 0L) return true
        val nowSec = System.currentTimeMillis() / 1000L
        return (nowSec - last) >= 24L * 3600L
    }

    fun refreshLocalizedStatus() {
        if (_isChecking.value) {
            _statusSummary.value = L10n.t("upd.status.checking")
            return
        }
        val info = _releaseInfo.value
        if (info != null) {
            _statusSummary.value = if (info.hasUpdate) {
                L10n.t("upd.status.found", info.tagName)
            } else {
                L10n.t("upd.status.latest", displayVersion)
            }
            return
        }
        val err = lastErrorMessage
        if (!err.isNullOrBlank()) {
            _statusSummary.value = L10n.t("upd.status.failed", err)
            return
        }
        refreshLastCheckLabel()
    }

    private fun refreshLastCheckLabel() {
        val last = prefs.getLong(KEY_LAST_CHECK, 0L)
        if (last <= 0L) {
            _statusSummary.value = L10n.t("upd.status.current", displayVersion)
            return
        }
        val fmt = SimpleDateFormat("MM-dd HH:mm", Locale.getDefault())
        _statusSummary.value = L10n.t("upd.status.last_checked", fmt.format(Date(last * 1000L)))
    }

    fun checkForUpdates(manual: Boolean, suppressDialog: Boolean = false) {
        if (_isChecking.value) return
        _isChecking.value = true
        lastErrorMessage = null
        if (manual) {
            _statusSummary.value = L10n.t("upd.status.checking")
            if (_installState.value is ApkInstallState.Failed) {
                _installState.value = ApkInstallState.Idle
            }
        }

        val activeChannel = _channel.value
        scope.launch {
            try {
                val isList = activeChannel == UpdateChannel.BETA
                val url = if (isList) GITHUB_RELEASES_LIST_API else GITHUB_LATEST_API
                var lastErr = L10n.t("upd.err.unreachable")
                val resolved = try {
                    val rawJson = withContext(Dispatchers.IO) { fetchUrlText(url) }
                    if (isList) parseReleaseListJson(rawJson, activeChannel) else parseReleaseJson(rawJson)
                } catch (e: CancellationException) {
                    throw e
                } catch (e: Throwable) {
                    lastErr = e.message ?: L10n.t("upd.err.network")
                    null
                }

                if (resolved != null) {
                    val nowSec = System.currentTimeMillis() / 1000L
                    prefs.edit().putLong(KEY_LAST_CHECK, nowSec).apply()
                    _releaseInfo.value = resolved

                    if (resolved.hasUpdate) {
                        _statusSummary.value = L10n.t("upd.status.found", resolved.tagName)
                        onLog(L10n.t("upd.log.found", resolved.tagName))
                        val skipped = prefs.getString(KEY_SKIPPED_VER, "").orEmpty()
                        if (!suppressDialog && (manual || skipped != resolved.latestVersion)) {
                            _showUpdateDialog.value = true
                        }
                    } else {
                        _statusSummary.value = L10n.t("upd.status.latest", displayVersion)
                        if (manual && !suppressDialog) {
                            _showUpdateDialog.value = true
                        }
                    }
                } else if (manual) {
                    lastErrorMessage = lastErr
                    _statusSummary.value = L10n.t("upd.status.failed", lastErr)
                    onLog(L10n.t("upd.log.failed", lastErr))
                }
            } finally {
                _isChecking.value = false
            }
        }
    }

    private fun fetchUrlText(urlStr: String): String {
        val conn = (URL(urlStr).openConnection() as HttpURLConnection).apply {
            requestMethod = "GET"
            useCaches = false
            connectTimeout = 6000
            readTimeout = 7000
            instanceFollowRedirects = true
            setRequestProperty("Accept", "application/vnd.github+json")
            setRequestProperty("User-Agent", "OpenUU-Android/$currentVersion")
        }
        try {
            val code = conn.responseCode
            if (code !in 200..299) {
                throw IllegalStateException("HTTP $code")
            }
            return conn.inputStream.bufferedReader(Charsets.UTF_8).use { it.readText() }
        } finally {
            conn.disconnect()
        }
    }

    private fun parseReleaseListJson(rawJson: String, channel: UpdateChannel): ReleaseUpdateInfo? {
        val arr = JSONArray(rawJson)
        var bestObj: JSONObject? = null
        var bestTag = ""
        for (i in 0 until arr.length()) {
            val item = arr.optJSONObject(i) ?: continue
            if (item.optBoolean("draft", false)) continue
            val tag = item.optString("tag_name", "").trim()
            if (tag.isEmpty()) continue
            if (channel == UpdateChannel.STABLE && item.optBoolean("prerelease", false)) continue
            if (bestObj == null || (compareSemVer(tag, bestTag) ?: 0) > 0) {
                bestObj = item
                bestTag = tag
            }
        }
        return bestObj?.let { parseReleaseObject(it) }
    }

    private fun parseReleaseJson(rawJson: String): ReleaseUpdateInfo? =
        parseReleaseObject(JSONObject(rawJson))

    private fun parseReleaseObject(obj: JSONObject): ReleaseUpdateInfo? {
        if (obj.optBoolean("draft", false)) return null
        val rawTag = obj.optString("tag_name", "").trim()
        if (rawTag.isEmpty()) return null

        val curVer = fullSemVer
        val latestClean = rawTag.trimStart('v', 'V')
        val newer = isNewer(curVer, rawTag)
        val isPre = obj.optBoolean("prerelease", false) || rawTag.contains('-')

        val primaryAbi = Build.SUPPORTED_ABIS.firstOrNull().orEmpty().lowercase()
        val preferX86 = primaryAbi.contains("x86")
        val assetsArr = obj.optJSONArray("assets")

        var chosenName = ""
        var chosenUrl = ""
        var chosenSize = 0L
        var chosenSha = ""

        if (assetsArr != null) {
            var fallbackIdx = -1
            var exactIdx = -1
            for (i in 0 until assetsArr.length()) {
                val a = assetsArr.optJSONObject(i) ?: continue
                val n = a.optString("name", "")
                val dl = a.optString("browser_download_url", "")
                if (!n.lowercase().endsWith(".apk") || dl.isBlank()) continue
                if (fallbackIdx == -1) fallbackIdx = i
                val lc = n.lowercase()
                if ((preferX86 && lc.contains("x86")) || (!preferX86 && lc.contains("arm64"))) {
                    exactIdx = i
                    break
                }
            }
            val pick = if (exactIdx >= 0) exactIdx else fallbackIdx
            if (pick >= 0) {
                val a = assetsArr.getJSONObject(pick)
                chosenName = a.optString("name", "")
                chosenUrl = a.optString("browser_download_url", "")
                chosenSize = a.optLong("size", 0L)
                chosenSha = a.optString("digest", "")
                    .removePrefix("sha256:")
                    .trim()
                    .lowercase()
            }
        }

        return ReleaseUpdateInfo(
            hasUpdate = newer && chosenUrl.isNotBlank(),
            isPrerelease = isPre,
            currentVersion = curVer,
            latestVersion = latestClean,
            tagName = if (rawTag.startsWith("v")) rawTag else "v$rawTag",
            title = obj.optString("name", "").ifBlank { "SoloPane $rawTag" },
            releaseNotes = obj.optString("body", "").trim(),
            publishedAt = obj.optString("published_at", ""),
            htmlUrl = obj.optString("html_url", "").ifBlank { GITHUB_RELEASES_PAGE },
            assetName = chosenName,
            downloadUrl = chosenUrl,
            assetSizeBytes = chosenSize,
            assetSha256 = chosenSha
        )
    }

    fun openReleaseInBrowser(context: Context) {
        val url = _releaseInfo.value?.downloadUrl?.takeIf { it.isNotBlank() }
            ?: _releaseInfo.value?.htmlUrl
            ?: GITHUB_RELEASES_PAGE
        runCatching {
            val intent = Intent(Intent.ACTION_VIEW, Uri.parse(url)).apply {
                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            }
            context.startActivity(intent)
        }
    }

    fun cancelDownload() {
        downloadJob?.cancel()
        downloadJob = null
        _installState.value = ApkInstallState.Idle
    }

    fun startDownloadAndInstallApk(context: Context) {
        val currentState = _installState.value
        if (currentState is ApkInstallState.ReadyToInstall && currentState.apkFile.exists()) {
            launchSystemApkInstaller(context, currentState.apkFile)
            return
        }
        val info = _releaseInfo.value ?: return
        if (currentState.isBusy) return
        if (info.downloadUrl.isBlank()) {
            openReleaseInBrowser(context)
            return
        }

        _installState.value = ApkInstallState.Downloading(0L, info.assetSizeBytes)
        downloadJob = scope.launch {
            try {
                // 没有摘要就没法确认安装包完整，直接中止，不必先下载
                if (info.assetSha256.isBlank()) {
                    throw IllegalStateException(L10n.t("upd.err.sha_missing"))
                }
                val apkFile = withContext(Dispatchers.IO) {
                    val dir = File(appContext.cacheDir, "updates").apply { mkdirs() }
                    val target = File(dir, "SoloPane-${info.latestVersion}.apk")
                    val conn = (URL(info.downloadUrl).openConnection() as HttpURLConnection).apply {
                        requestMethod = "GET"
                        connectTimeout = 15000
                        readTimeout = 30000
                        instanceFollowRedirects = true
                        setRequestProperty("User-Agent", "OpenUU-Android/$currentVersion")
                    }
                    try {
                        val code = conn.responseCode
                        if (code !in 200..299) throw IllegalStateException(L10n.t("upd.err.dl_http", code))
                        val total = conn.contentLengthLong.takeIf { it > 0L } ?: info.assetSizeBytes
                        val digest = MessageDigest.getInstance("SHA-256")
                        var downloaded = 0L
                        var lastUiMs = 0L

                        conn.inputStream.use { input ->
                            FileOutputStream(target).use { out ->
                                val buf = ByteArray(65536)
                                while (true) {
                                    ensureActive()
                                    val n = input.read(buf)
                                    if (n <= 0) break
                                    out.write(buf, 0, n)
                                    digest.update(buf, 0, n)
                                    downloaded += n
                                    val now = System.currentTimeMillis()
                                    if (now - lastUiMs >= 80L || (total > 0L && downloaded >= total)) {
                                        lastUiMs = now
                                        _installState.value = ApkInstallState.Downloading(downloaded, total)
                                    }
                                }
                            }
                        }

                        val actualHex = digest.digest().joinToString("") { "%02x".format(it) }
                        if (!actualHex.equals(info.assetSha256, ignoreCase = true)) {
                            throw IllegalStateException(L10n.t("upd.err.sha"))
                        }
                    } catch (e: Throwable) {
                        target.delete()
                        throw e
                    } finally {
                        conn.disconnect()
                    }
                    target
                }

                _installState.value = ApkInstallState.ReadyToInstall(apkFile, L10n.t("upd.ready_installing"))
                launchSystemApkInstaller(context, apkFile)
            } catch (_: CancellationException) {
                _installState.value = ApkInstallState.Idle
            } catch (e: Throwable) {
                val msg = e.message ?: L10n.t("upd.err.dl_failed")
                _installState.value = ApkInstallState.Failed(L10n.t("upd.err.dl_banner", msg))
                onLog(L10n.t("upd.log.apk_failed", msg))
            }
        }
    }

    private fun launchSystemApkInstaller(context: Context, apkFile: File) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O && !context.packageManager.canRequestPackageInstalls()) {
            _installState.value = ApkInstallState.ReadyToInstall(
                apkFile,
                L10n.t("upd.need_unknown_perm")
            )
            runCatching {
                val permIntent = Intent(
                    Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES,
                    Uri.parse("package:${context.packageName}")
                ).apply {
                    addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                }
                context.startActivity(permIntent)
            }
            return
        }

        runCatching {
            val uri = FileProvider.getUriForFile(
                context,
                "${context.packageName}.fileprovider",
                apkFile
            )
            val installIntent = Intent(Intent.ACTION_VIEW).apply {
                setDataAndType(uri, "application/vnd.android.package-archive")
                addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            }
            context.startActivity(installIntent)
        }.onFailure { e ->
            _installState.value = ApkInstallState.Failed(L10n.t("upd.err.installer", e.message ?: ""))
        }
    }
}
