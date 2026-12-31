package com.termux.view

import org.junit.Assert.assertEquals
import org.junit.Test

class GridViewportTest {
    @Test
    fun aGridThatFitsNeverPans() {
        assertEquals(0, GridViewport.liveTopRow(44, 44, 43))
    }

    @Test
    fun aFullScreenRestsOnItsLastRow() {
        assertEquals(18, GridViewport.liveTopRow(44, 26, 43))
    }

    @Test
    fun aPromptNearTheTopStaysInView() {
        assertEquals(0, GridViewport.liveTopRow(44, 26, 2))
        assertEquals(0, GridViewport.liveTopRow(44, 26, 25))
        assertEquals(1, GridViewport.liveTopRow(44, 26, 26))
    }
}
