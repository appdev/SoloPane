package ren.onekb.openuu

import org.junit.Assert.assertEquals
import org.junit.Test

class RemoteAppListTest {
    private fun app(id: String, installedOnly: Boolean = false) = RemoteAppSummary(
        bundleId = id,
        name = id,
        pid = 0,
        windowCount = 0,
        iconPngB64 = "",
        isInstalledOnly = installedOnly
    )

    private fun List<RemoteAppSummary>.ids() = map { it.bundleId to it.isInstalledOnly }

    @Test
    fun pushedUpdateKeepsInstalledApps() {
        val shown = listOf(app("terminal"), app("mail", true), app("notes", true))
        val update = listOf(app("terminal"), app("mail"))
        assertEquals(
            listOf("terminal" to false, "mail" to false, "notes" to true),
            update.keepingInstalledFrom(shown).ids()
        )
    }

    @Test
    fun fullListReplacesEverything() {
        val shown = listOf(app("terminal"), app("removed", true))
        val full = listOf(app("terminal"), app("mail", true))
        assertEquals(full, full.keepingInstalledFrom(shown))
    }
}
