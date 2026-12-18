package com.termux.terminal;

import org.junit.Test;

import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.List;

import static org.junit.Assert.*;

public class TerminalEmulatorSyncTest {

    private static final class RecordingClient implements TerminalSessionClient {
        final List<String> warnings = new ArrayList<>();
        final List<String> errors = new ArrayList<>();

        @Override public void onTextChanged(TerminalSession changedSession) {}
        @Override public void onTitleChanged(TerminalSession changedSession) {}
        @Override public void onSessionFinished(TerminalSession finishedSession) {}
        @Override public void onCopyTextToClipboard(TerminalSession session, String text) {}
        @Override public void onPasteTextFromClipboard(TerminalSession session) {}
        @Override public void onBell(TerminalSession session) {}
        @Override public void onColorsChanged(TerminalSession session) {}
        @Override public void onTerminalCursorStateChange(boolean state) {}
        @Override public void setTerminalShellPid(TerminalSession session, int pid) {}
        @Override public Integer getTerminalCursorStyle() { return null; }
        @Override public void logError(String tag, String message) { errors.add(message); }
        @Override public void logWarn(String tag, String message) { warnings.add(message); }
        @Override public void logInfo(String tag, String message) {}
        @Override public void logDebug(String tag, String message) {}
        @Override public void logVerbose(String tag, String message) {}
        @Override public void logStackTraceWithMessage(String tag, String message, Exception e) { errors.add(message); }
        @Override public void logStackTrace(String tag, Exception e) { errors.add(e.getMessage()); }
    }

    private static final class RecordingOutput extends TerminalOutput {
        final StringBuilder written = new StringBuilder();

        @Override
        public void write(byte[] data, int offset, int count) {
            written.append(new String(data, offset, count, StandardCharsets.UTF_8));
        }

        @Override public void titleChanged(String oldTitle, String newTitle) {}
        @Override public void onCopyTextToClipboard(String text) {}
        @Override public void onPasteTextFromClipboard() {}
        @Override public void onBell() {}
        @Override public void onColorsChanged() {}
    }

    private static void feed(TerminalEmulator emulator, String text) {
        byte[] bytes = text.getBytes(StandardCharsets.UTF_8);
        emulator.append(bytes, bytes.length);
    }

    @Test
    public void synchronizedOutputTogglesAndResetsOnRis() {
        RecordingOutput output = new RecordingOutput();
        RecordingClient client = new RecordingClient();
        TerminalEmulator emulator = new TerminalEmulator(output, 80, 24, 8, 16, 100, client);

        assertFalse(emulator.isSynchronizedOutputActive());

        feed(emulator, "\u001b[?2026hhello");
        assertTrue(emulator.isSynchronizedOutputActive());

        feed(emulator, " world\u001b[?2026l");
        assertFalse(emulator.isSynchronizedOutputActive());
        assertEquals("hello world", emulator.getScreen().getSelectedText(0, 0, 10, 0));

        // RIS (\x1bc) must clear synchronized output cleanly even if CSI ? 2026 l was never sent.
        feed(emulator, "\u001b[?2026hpartial");
        assertTrue(emulator.isSynchronizedOutputActive());
        feed(emulator, "\u001bc");
        assertFalse(emulator.isSynchronizedOutputActive());

        assertTrue("CSI ? 2026 should not log warnings: " + client.warnings, client.warnings.isEmpty());
        assertTrue("CSI ? 2026 should not log errors: " + client.errors, client.errors.isEmpty());
    }

    @Test
    public void decrqmReportsSynchronizedOutputState() {
        RecordingOutput output = new RecordingOutput();
        RecordingClient client = new RecordingClient();
        TerminalEmulator emulator = new TerminalEmulator(output, 80, 24, 8, 16, 100, client);

        feed(emulator, "\u001b[?2026$p");
        assertEquals("\u001b[?2026;2$y", output.written.toString());

        output.written.setLength(0);
        feed(emulator, "\u001b[?2026h\u001b[?2026$p");
        assertEquals("\u001b[?2026;1$y", output.written.toString());
        assertTrue("DECRQM 2026 should not log errors: " + client.errors, client.errors.isEmpty());
    }
}
