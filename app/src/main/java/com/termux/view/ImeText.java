package com.termux.view;

import java.util.regex.Pattern;

/**
 * Decides which newlines from an input method are the Enter key (HomeAttach).
 *
 * Both arrive through commitText(): AOSP-style keyboards send a bare "\n" when Enter is pressed,
 * and voice engines put newlines inside or after the sentence they recognized. A terminal has no
 * neutral newline — each one runs whatever is on the line — so treating the second kind like the
 * first submits a half-dictated prompt nobody pressed Enter on. What tells them apart is company:
 * Enter is committed alone, so a newline that travels with other text is only layout.
 *
 * Text that really should keep its lines has its own route, the clipboard paste, which can bracket
 * them (see TerminalEmulator#paste).
 */
final class ImeText {

    private static final Pattern EDGE_NEWLINES = Pattern.compile("^[\r\n]+|[\r\n]+$");
    private static final Pattern INNER_NEWLINES = Pattern.compile("[ \t]*[\r\n]\\s*");

    private ImeText() {}

    /** Text of a commitText() call: a lone newline is Enter and passes, any other is layout. */
    static String forCommit(CharSequence text) {
        String committed = text.toString();
        if (committed.equals("\n") || committed.equals("\r") || committed.equals("\r\n")) return "\n";
        return withoutNewlines(committed);
    }

    /** Text that must not press Enter whatever it holds, such as a finished composing region. */
    static String withoutNewlines(CharSequence text) {
        // Dropped at the edges, where a space would be noise; a space inside, so words stay apart.
        String trimmed = EDGE_NEWLINES.matcher(text).replaceAll("");
        return INNER_NEWLINES.matcher(trimmed).replaceAll(" ");
    }
}
