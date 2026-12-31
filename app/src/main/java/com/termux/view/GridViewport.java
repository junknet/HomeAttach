package com.termux.view;

import com.termux.terminal.TerminalBuffer;
import com.termux.terminal.TerminalEmulator;
import com.termux.terminal.TerminalRow;
import com.termux.terminal.TextStyle;

/**
 * Where a grid taller than the view comes to rest (HomeAttach).
 *
 * The emulator must have exactly as many rows as the remote pty: a program that draws by absolute
 * row, as codex and every other inline TUI does, otherwise aims past the last local row, where
 * everything clamps onto one line and nothing it erases is what it drew. So the soft keyboard may
 * only cover the grid, never shorten it, and the view shows a window onto the part that matters.
 *
 * That window rests on the last row in use rather than on the last row of the grid. A fresh shell
 * has its prompt at the top and nothing below; resting on the grid's edge would show only blanks.
 */
final class GridViewport {

    private GridViewport() {}

    /** Top row of the window at rest, for a grid whose last used row is [lastUsedRow]. */
    static int liveTopRow(int gridRows, int visibleRows, int lastUsedRow) {
        int bottomRow = Math.max(0, Math.min(gridRows - 1, lastUsedRow));
        return Math.max(0, bottomRow + 1 - visibleRows);
    }

    /** Last screen row holding the cursor, text or a coloured background. */
    static int lastUsedRow(TerminalEmulator emulator) {
        // A full-screen program owns every row, including the ones it leaves empty.
        if (emulator.isAlternateBufferActive()) return emulator.mRows - 1;
        TerminalBuffer screen = emulator.getScreen();
        int cursorRow = emulator.getCursorRow();
        for (int row = emulator.mRows - 1; row > cursorRow; row--) {
            TerminalRow line = screen.allocateFullLineIfNecessary(screen.externalToInternalRow(row));
            if (!line.isBlank() || TextStyle.decodeBackColor(line.getStyle(0)) != TextStyle.COLOR_INDEX_BACKGROUND) {
                return row;
            }
        }
        return cursorRow;
    }
}
