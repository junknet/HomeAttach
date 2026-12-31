package com.termux.view

import org.junit.Assert.assertEquals
import org.junit.Test

class ImeTextTest {
    @Test
    fun aNewlineCommittedAloneIsTheEnterKey() {
        for (enter in listOf("\n", "\r", "\r\n")) assertEquals("\n", ImeText.forCommit(enter))
    }

    @Test
    fun newlinesAroundTextAreDropped() {
        assertEquals("你好", ImeText.forCommit("你好\n"))
        assertEquals("你好", ImeText.forCommit("\r\n你好\r\n\r\n"))
        assertEquals("ls ", ImeText.forCommit("ls \n"))
    }

    @Test
    fun newlinesInsideTextBecomeOneSpace() {
        assertEquals("第一句 第二句", ImeText.forCommit("第一句\n第二句"))
        assertEquals("one two", ImeText.forCommit("one \r\n\r\n  two\n"))
    }

    @Test
    fun textWithoutNewlinesIsUntouched() {
        for (text in listOf("", " ", "a  b", "\t", "\u001b[A", "\u0003", "中文🙂")) {
            assertEquals(text, ImeText.forCommit(text))
        }
    }

    @Test
    fun aFinishedCompositionNeverPressesEnter() {
        assertEquals("", ImeText.withoutNewlines("\n"))
        assertEquals("语音 结果", ImeText.withoutNewlines("语音\n结果\n"))
    }
}
