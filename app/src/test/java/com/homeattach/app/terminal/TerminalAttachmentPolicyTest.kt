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

    private fun claims(
        previous: RemoteTerminalSize?,
        next: RemoteTerminalSize,
        foreground: Boolean = true,
        resizeRemotePty: Boolean = true,
    ) = shouldClaimOnResize(previous, next, foreground, resizeRemotePty)

    @Test
    fun `initial layout does not duplicate the claim already sent in open`() {
        assertFalse(claims(previous = null, next = phoneTall))
    }

    @Test
    fun `unchanged size never reclaims`() {
        assertFalse(claims(phoneTall, phoneTall))
    }

    @Test
    fun `any grid change claims so both sides agree on rows`() {
        assertTrue(claims(phoneTall, phoneLandscape))
        assertTrue(claims(phoneTall, phoneWithIme))
        assertTrue(claims(phoneWithIme, phoneTall))
    }

    @Test
    fun `keeping pc size never claims on any resize`() {
        assertFalse(claims(phoneTall, phoneLandscape, resizeRemotePty = false))
        assertFalse(claims(phoneTall, phoneWithIme, resizeRemotePty = false))
    }

    @Test
    fun `backgrounded attachment never claims on any resize`() {
        assertFalse(claims(phoneTall, phoneLandscape, foreground = false))
    }

    // ---------- shouldRedrawOnResize ----------

    @Test
    fun `primary screen redraws on any grid change`() {
        assertTrue(shouldRedrawOnResize(phoneTall, phoneLandscape, alternateScreen = false))
        assertTrue(shouldRedrawOnResize(phoneWithIme, phoneTall, alternateScreen = false))
        assertFalse(shouldRedrawOnResize(phoneTall, phoneTall, alternateScreen = false))
        assertFalse(shouldRedrawOnResize(null, phoneTall, alternateScreen = false))
    }

    @Test
    fun `keyboard over a fullscreen tui costs no redraw`() {
        assertFalse(shouldRedrawOnResize(phoneTall, phoneWithIme, alternateScreen = true))
        assertTrue(shouldRedrawOnResize(phoneTall, phoneLandscape, alternateScreen = true))
    }

    // ---------- hostTookSize ----------

    private val pc = RemoteTerminalSize(columns = 224, rows = 66)

    @Test
    fun `the pc has the size once a settled report disagrees with the phone`() {
        assertTrue(hostTookSize(pc, phoneTall, HOST_SIZE_SETTLE_MS))
        assertFalse(hostTookSize(phoneTall, phoneTall, HOST_SIZE_SETTLE_MS))
    }

    @Test
    fun `a report that may predate the last claim proves nothing`() {
        assertFalse(hostTookSize(pc, phoneTall, HOST_SIZE_SETTLE_MS - 1))
    }

    @Test
    fun `an unknown size on either side proves nothing`() {
        assertFalse(hostTookSize(null, phoneTall, HOST_SIZE_SETTLE_MS))
        assertFalse(hostTookSize(pc, null, HOST_SIZE_SETTLE_MS))
    }
}
