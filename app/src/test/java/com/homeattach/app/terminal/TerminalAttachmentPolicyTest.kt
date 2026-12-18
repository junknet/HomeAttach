package com.homeattach.app.terminal

import com.homeattach.app.ssh.RemoteTerminalSize
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class TerminalAttachmentPolicyTest {

    private val phoneTall = RemoteTerminalSize(columns = 50, rows = 59)
    private val phoneWithIme = RemoteTerminalSize(columns = 50, rows = 33)
    private val phoneLandscape = RemoteTerminalSize(columns = 92, rows = 28)

    // ---------- claimSizeForOpen ----------

    @Test
    fun `open claims measured size when foreground and resize enabled`() {
        assertEquals(
            phoneTall,
            claimSizeForOpen(measured = phoneTall, foreground = true, resizeRemotePty = true),
        )
    }

    @Test
    fun `open declares no grid when backgrounded`() {
        assertNull(
            claimSizeForOpen(measured = phoneTall, foreground = false, resizeRemotePty = true),
        )
    }

    @Test
    fun `open declares no grid when keeping pc size`() {
        assertNull(
            claimSizeForOpen(measured = phoneTall, foreground = true, resizeRemotePty = false),
        )
    }

    @Test
    fun `open declares no grid before first layout measurement`() {
        assertNull(
            claimSizeForOpen(measured = null, foreground = true, resizeRemotePty = true),
        )
    }

    // ---------- shouldClaimOnResize ----------

    @Test
    fun `initial layout does not duplicate the claim already sent in open`() {
        assertFalse(
            shouldClaimOnResize(
                previous = null,
                next = phoneTall,
                foreground = true,
                resizeRemotePty = true,
                alternateScreen = false,
            ),
        )
        assertFalse(
            shouldClaimOnResize(
                previous = null,
                next = phoneTall,
                foreground = true,
                resizeRemotePty = true,
                alternateScreen = true,
            ),
        )
    }

    @Test
    fun `unchanged size never reclaims`() {
        assertFalse(
            shouldClaimOnResize(
                previous = phoneTall,
                next = phoneTall,
                foreground = true,
                resizeRemotePty = true,
                alternateScreen = true,
            ),
        )
    }

    @Test
    fun `width change always claims when foreground and resize enabled`() {
        assertTrue(
            shouldClaimOnResize(
                previous = phoneTall,
                next = phoneLandscape,
                foreground = true,
                resizeRemotePty = true,
                alternateScreen = false,
            ),
        )
        assertTrue(
            shouldClaimOnResize(
                previous = phoneTall,
                next = phoneLandscape,
                foreground = true,
                resizeRemotePty = true,
                alternateScreen = true,
            ),
        )
    }

    @Test
    fun `height only change in primary screen skips remote sigwinch`() {
        assertFalse(
            shouldClaimOnResize(
                previous = phoneTall,
                next = phoneWithIme,
                foreground = true,
                resizeRemotePty = true,
                alternateScreen = false,
            ),
        )
        assertFalse(
            shouldClaimOnResize(
                previous = phoneWithIme,
                next = phoneTall,
                foreground = true,
                resizeRemotePty = true,
                alternateScreen = false,
            ),
        )
    }

    @Test
    fun `height only change in alternate screen still claims for fullscreen tuis`() {
        assertTrue(
            shouldClaimOnResize(
                previous = phoneTall,
                next = phoneWithIme,
                foreground = true,
                resizeRemotePty = true,
                alternateScreen = true,
            ),
        )
    }

    @Test
    fun `keeping pc size never claims on any resize`() {
        assertFalse(
            shouldClaimOnResize(
                previous = phoneTall,
                next = phoneLandscape,
                foreground = true,
                resizeRemotePty = false,
                alternateScreen = false,
            ),
        )
        assertFalse(
            shouldClaimOnResize(
                previous = phoneTall,
                next = phoneWithIme,
                foreground = true,
                resizeRemotePty = false,
                alternateScreen = true,
            ),
        )
    }

    @Test
    fun `backgrounded attachment never claims on any resize`() {
        assertFalse(
            shouldClaimOnResize(
                previous = phoneTall,
                next = phoneLandscape,
                foreground = false,
                resizeRemotePty = true,
                alternateScreen = true,
            ),
        )
    }
}
