"""Behaviour `tsess-mux` has to have, driven through the real protocol.

The point of the mux is to carry every attached session on one SSH channel. So
the tests that matter are not "does it forward bytes" but the two properties
that a single shared channel puts at risk, both of which are regressions of
problems measured on a real device against the current N-channel design:

  * closing one session must not disturb the others — the N-channel version
    tore a pty channel down while opening an exec channel on the same JSch
    transport, and every other session EOF'd and reconnected;
  * a session flooding output must not starve the rest — SSH gives each
    channel its own flow-control window and merging them throws that away, so
    the mux has to schedule fairly itself or it trades one problem for a worse
    one.
"""

from __future__ import annotations

import json
import time

import muxproto
from conftest import MuxClient, pgid_process_count, read_calls

OUT = muxproto.OUTPUT

# Bounded so no session can own the shared channel for longer than one piece.
MAX_OUTPUT_FRAME = 32 * 1024


def output_of(frames, sid: int) -> bytes:
    return b"".join(f.payload for f in frames if f.type == OUT and f.sid == sid)


def test_open_is_acknowledged_with_ready_naming_the_session(mux):
    ready = mux.open_session(1, "quiet-alpha")
    assert ready.name == "quiet-alpha"


def test_session_output_arrives_tagged_with_its_slot(mux):
    mux.open_session(1, "quiet-alpha")
    frame = mux.expect(lambda f: f.type == OUT and f.sid == 1)
    assert b"quiet-alpha ready" in frame.payload


def test_two_sessions_never_cross_streams(mux):
    mux.open_session(1, "quiet-alpha")
    mux.open_session(2, "quiet-beta")
    frames = mux.collect(1.0)
    assert b"alpha" in output_of(frames, 1)
    assert b"beta" in output_of(frames, 2)
    assert b"beta" not in output_of(frames, 1)
    assert b"alpha" not in output_of(frames, 2)


def test_input_reaches_only_its_own_session(mux):
    mux.open_session(1, "echo-alpha")
    mux.open_session(2, "echo-beta")
    mux.send(muxproto.input_frame(1, b"ping\n"))
    mux.expect(lambda f: f.type == OUT and f.sid == 1 and b"echo:ping" in f.payload)
    assert b"ping" not in output_of(mux.collect(0.3), 2)


def test_a_bare_keystroke_gets_through_without_a_newline(mux):
    """The session pty has to be raw. Left in canonical mode it buffers until a
    newline, which means arrow keys, Ctrl-C and every single keypress are simply
    swallowed — the terminal looks hung."""
    mux.open_session(1, "echo-alpha")
    mux.send(muxproto.input_frame(1, b"\x03"))
    mux.expect(lambda f: f.type == OUT and f.sid == 1 and b"echo:\x03" in f.payload)


def test_the_session_pty_does_not_echo_input_back(mux):
    """Also raw: with ECHO on, the pty repeats the keystroke and the session
    sends its own copy, so the user sees every character twice."""
    mux.open_session(1, "echo-alpha")
    mux.send(muxproto.input_frame(1, b"z\n"))
    # Every frame, not expect(): a pty echo arrives *before* the session's own
    # reply, so skipping ahead to `echo:z` would step straight over the bug.
    out = output_of(mux.collect(0.8), 1)
    assert b"echo:z" in out, f"session never answered: {out!r}"
    assert out.count(b"z") == 1, f"pty echoed the keystroke back: {out!r}"


def test_an_inherited_zmx_session_is_stripped_before_attaching(mux, zmx_log):
    """ZMX_SESSION makes zmx switch the session it was launched from instead of attaching to the
    one it was told to. The mux is started over SSH from whatever login environment the host has,
    so it cannot assume the variable is absent — it has to strip it."""
    mux.open_session(1, "quiet-alpha")
    mux.collect(0.5)
    leaked = [c for c in read_calls(zmx_log) if c.startswith("leaked-zmx-session")]
    assert leaked == [], f"mux passed ZMX_SESSION through to zmx: {leaked}"


def test_attaching_never_claims_the_pty(mux, zmx_log):
    # A mirror attach must not take size ownership. The device build regressed
    # exactly here: every attach claimed, so a backgrounded session coming back
    # from a radio gap resized the terminal the user was looking at.
    mux.open_session(1, "quiet-alpha")
    mux.collect(0.4)
    assert read_calls(zmx_log) == []


def test_focus_claims_the_pty_at_the_requested_grid(mux, zmx_log):
    mux.open_session(1, "quiet-alpha")
    mux.send(muxproto.focus_frame(1, cols=100, rows=40))
    deadline = time.monotonic() + 3.0
    while time.monotonic() < deadline and not read_calls(zmx_log):
        time.sleep(0.05)
    assert read_calls(zmx_log) == ["claim quiet-alpha 100 40"]


def test_closing_a_session_releases_its_pty_ownership(mux, zmx_log):
    mux.open_session(1, "quiet-alpha")
    mux.send(muxproto.focus_frame(1, cols=80, rows=24))
    mux.send(muxproto.close_frame(1))
    deadline = time.monotonic() + 3.0
    while time.monotonic() < deadline and "release quiet-alpha" not in read_calls(zmx_log):
        time.sleep(0.05)
    assert "release quiet-alpha" in read_calls(zmx_log)


def test_closing_one_session_leaves_the_others_streaming(mux):
    """Regression: on the N-channel design this cost every other session a
    reconnect, measured at 0.6-1.0s each."""
    mux.open_session(1, "beat-alpha")
    mux.open_session(2, "beat-beta")
    mux.expect(lambda f: f.type == OUT and f.sid == 2 and b"beat" in f.payload)

    mux.send(muxproto.close_frame(1))
    frames = mux.collect(0.8)

    assert b"beat" in output_of(frames, 2), "surviving session stopped producing"
    assert not [f for f in frames if f.type == muxproto.ENDED and f.sid == 2]
    assert not [f for f in frames if f.type == muxproto.ERROR]


def test_closed_session_stops_producing(mux):
    mux.open_session(1, "beat-alpha")
    mux.expect(lambda f: f.type == OUT and f.sid == 1 and b"beat" in f.payload)
    mux.send(muxproto.close_frame(1))
    mux.collect(0.3)  # let the teardown settle
    assert output_of(mux.collect(0.4), 1) == b""


def test_output_frames_stay_small_enough_to_interleave(mux):
    """A necessary condition for fairness, and the one that is cheap to check:
    however much a session has buffered, the mux must hand it out in bounded
    pieces. One giant frame is one session owning the channel for its whole
    duration, with nothing else able to slip in behind it."""
    mux.open_session(1, "flood-alpha")
    frames = [f for f in mux.collect(1.0) if f.type == OUT]
    assert frames, "flood produced nothing"
    biggest = max(len(f.payload) for f in frames)
    assert biggest <= MAX_OUTPUT_FRAME, f"a single frame carried {biggest} bytes"


def test_a_flooding_session_does_not_starve_a_quiet_one(slow_mux):
    """The reason to be careful about collapsing N channels into one: SSH gives
    each channel its own flow-control window, and merging them throws that away.

    Read at phone speed on purpose. With a reader that drains instantly the
    mux's stdout never backs up, pty backpressure absorbs everything, and an
    unfair scheduler passes this test just as easily as a fair one.
    """
    slow_mux.open_session(1, "flood-alpha")
    slow_mux.open_session(2, "beat-beta")

    frames = slow_mux.collect(3.0)
    beats = [f for f in frames if f.type == OUT and f.sid == 2 and b"beat" in f.payload]
    flooded = len(output_of(frames, 1))

    assert flooded > 64 * 1024, f"flood was throttled to a crawl ({flooded} bytes)"
    # ~60 beats are produced in 3s. Requiring a sixth of them tolerates real
    # scheduling slack while still failing outright on starvation.
    assert len(beats) >= 10, f"quiet session starved: only {len(beats)} beats got through"


def test_session_that_exits_is_reported_as_ended(mux):
    mux.open_session(1, "die-alpha")
    frame = mux.expect(lambda f: f.type == muxproto.ENDED and f.sid == 1)
    assert frame.sid == 1


def test_ending_one_session_does_not_end_the_others(mux):
    mux.open_session(1, "die-alpha")
    mux.open_session(2, "beat-beta")
    mux.expect(lambda f: f.type == muxproto.ENDED and f.sid == 1)
    frames = mux.collect(0.5)
    assert b"beat" in output_of(frames, 2)
    assert not [f for f in frames if f.type == muxproto.ENDED and f.sid == 2]


def test_input_for_an_unknown_slot_is_an_error_not_a_crash(mux):
    mux.open_session(1, "quiet-alpha")
    mux.send(muxproto.input_frame(200, b"nobody home"))
    mux.expect(lambda f: f.type == muxproto.ERROR and f.sid == 200)
    # the live session has to survive a bad frame
    mux.send(muxproto.input_frame(1, b"still here"))
    mux.collect(0.3)
    assert mux.proc.poll() is None


def test_reusing_a_live_slot_is_an_error(mux):
    mux.open_session(1, "quiet-alpha")
    mux.send(muxproto.open_frame(1, "quiet-beta"))
    mux.expect(lambda f: f.type == muxproto.ERROR and f.sid == 1)


def test_a_slot_can_be_reused_after_it_is_closed(mux):
    mux.open_session(1, "quiet-alpha")
    mux.send(muxproto.close_frame(1))
    mux.collect(0.3)
    ready = mux.open_session(1, "quiet-beta")
    assert ready.name == "quiet-beta"


def test_frames_split_across_writes_are_reassembled(mux):
    wire = muxproto.open_frame(1, "quiet-alpha")
    for i in range(len(wire)):
        mux.send_raw(wire[i:i + 1])
        time.sleep(0.005)
    assert mux.expect(lambda f: f.type == muxproto.READY and f.sid == 1)


# ---------- resuming a session the client already holds ----------
#
# Reopening the app used to re-transfer and re-parse every session's entire
# scrollback - measured at 134KB-850KB per session on a real host. The client
# now says what it already has, and the host answers with either the delta or
# an admission that the delta is gone.


def resume_calls(attach_log):
    return [c for c in read_calls(attach_log) if c.startswith("resume ")]


def test_a_client_holding_nothing_is_told_its_screen_is_new(mux, attach_log):
    ready = mux.open_session(1, "quiet-alpha")
    assert not ready.continued
    assert ready.name == "quiet-alpha"


def test_a_client_holding_a_live_cursor_is_told_the_stream_continues(
    require_mux, zmx_log, attach_log, tmp_path, host
):
    # The fake host stands where a daemon would: epoch 4242, 5000 bytes emitted.
    client = MuxClient(
        zmx_log, tmp_path, attach_log=attach_log,
        extra_env={**host.env(), "FAKE_ZMX_EPOCH": "4242", "FAKE_ZMX_OFFSET": "5000"},
    )
    try:
        ready = client.open_session(1, "quiet-alpha", epoch=4242, offset=1234)
        assert ready.continued, "a cursor the host still holds must continue the stream"
        assert (ready.epoch, ready.offset) == (4242, 5000)
        # The delta about to arrive, which the new offset already counts. Dropping this on the
        # floor is invisible until the *next* open: the client's cursor ends up past the stream,
        # the host can never continue from it, and every reopen silently reloads in full again.
        assert ready.replay_bytes == 5000 - 1234
        assert resume_calls(attach_log) == ["resume quiet-alpha continued 4242 1234"]
    finally:
        client.shutdown()


def test_a_cursor_from_another_daemon_is_refused(
    require_mux, zmx_log, attach_log, tmp_path, host
):
    """Session names are reused. An offset from a previous daemon points into a
    different stream, and splicing the two would corrupt the terminal silently."""
    client = MuxClient(
        zmx_log, tmp_path, attach_log=attach_log,
        extra_env={**host.env(), "FAKE_ZMX_EPOCH": "4242", "FAKE_ZMX_OFFSET": "5000"},
    )
    try:
        ready = client.open_session(1, "quiet-alpha", epoch=1111, offset=1234)
        assert not ready.continued
        assert ready.epoch == 4242, "the client must learn the epoch it should save"
    finally:
        client.shutdown()


def test_a_host_that_cannot_resume_is_attached_the_old_way(
    require_mux, zmx_log, attach_log, tmp_path, host
):
    """An un-upgraded daemon ignores the init message that asks to resume - and
    a mirror it never registered as a mirror is a client that can take the pty
    size, i.e. resize the terminal someone is working in. So the mux must find
    out before attaching, not after.
    """
    client = MuxClient(
        zmx_log, tmp_path, attach_log=attach_log,
        extra_env={**host.env(), "FAKE_ZMX_NO_EPOCH": "1"},
    )
    try:
        ready = client.open_session(1, "quiet-alpha", epoch=4242, offset=1234)
        assert not ready.continued
        assert resume_calls(attach_log) == [], "resume was requested from a host without it"
        # And it still works: a plain mirror attach, exactly as before.
        client.expect(lambda f: f.type == OUT and f.sid == 1 and b"quiet-alpha" in f.payload)
    finally:
        client.shutdown()


def test_a_visible_session_takes_its_size_before_the_host_draws(mux, zmx_log):
    """The picture the host sends is serialized for the width it believes the
    terminal is. Painted at a different width, lines wrap differently, everything
    below shifts, and the absolute cursor the picture ends with lands on content -
    which the next output overwrites. So the size goes first, then the picture."""
    mux.open_session(1, "quiet-alpha", cols=60, rows=50)
    deadline = time.monotonic() + 3.0
    while time.monotonic() < deadline and not read_calls(zmx_log):
        time.sleep(0.05)
    assert read_calls(zmx_log) == ["claim quiet-alpha 60 50"]


def test_a_session_that_is_not_on_screen_takes_no_size(mux, zmx_log):
    """A backgrounded session's slot is re-opened on every reconnect. A size in
    that frame would resize the terminal the user is actually looking at."""
    mux.open_session(1, "quiet-alpha")
    mux.collect(0.4)
    assert read_calls(zmx_log) == []


def test_the_snapshot_cap_reaches_the_host(mux, attach_log):
    """A snapshot the client falls back to must not be the whole scrollback
    either - that is the case this whole path exists to stop being expensive."""
    mux.open_session(1, "quiet-alpha")
    tails = [c for c in read_calls(attach_log) if c.startswith("tail ")]
    assert tails, "the mux attached without capping the snapshot"
    assert int(tails[0].split()[2]) > 0


def test_no_output_reaches_the_client_before_the_ready_that_explains_it(mux):
    """READY says whether what follows continues the client's screen or replaces
    it. Output arriving first would be applied under the wrong assumption."""
    mux.send(muxproto.open_frame(1, "quiet-alpha"))
    frames = mux.collect(1.0)
    for_slot = [f for f in frames if f.sid == 1]
    assert for_slot, "session produced nothing"
    assert for_slot[0].type == muxproto.READY, f"first frame was {for_slot[0]}"


def test_a_host_too_old_to_answer_still_readies_the_slot(
    require_mux, zmx_log, attach_log, tmp_path, host
):
    """An un-upgraded PC must degrade to "your screen is stale", not to a
    terminal that never opens."""
    client = MuxClient(
        zmx_log, tmp_path, attach_log=attach_log,
        extra_env={**host.env(), "FAKE_ZMX_SILENT_RESUME": "1"},
    )
    try:
        client.send(muxproto.open_frame(1, "quiet-alpha"))
        frame = client.expect(
            lambda f: f.type == muxproto.READY and f.sid == 1, timeout=6.0
        )
        ready = muxproto.decode_ready(frame.payload)
        assert not ready.continued
        assert ready.name == "quiet-alpha"
    finally:
        client.shutdown()


# ---------- the host's own state, on the control slot ----------
#
# The phone lights a lamp per session, including sessions it has never
# attached. That used to come from a second SSH channel on its own clock, which
# is why an attached session's lamp and its neighbour's could never agree.


def names_in(frames, type_) -> list[str]:
    out: list[str] = []
    for frame in frames:
        if frame.type != type_ or frame.sid != muxproto.CONNECTION_SLOT:
            continue
        if type_ == muxproto.SESSIONS:
            out.extend(row[0] for row in muxproto.decode_sessions(frame.payload))
        else:
            out.extend(muxproto.decode_activity(frame.payload))
    return out


def test_the_session_list_arrives_on_the_control_slot(mux, host):
    host.set_sessions({"alpha": 1, "beta": 1})
    frame = mux.expect(
        lambda f: f.type == muxproto.SESSIONS and b"alpha" in f.payload, timeout=2.0
    )
    assert frame.sid == muxproto.CONNECTION_SLOT
    rows = muxproto.decode_sessions(frame.payload)
    assert [row[0] for row in rows] == ["alpha", "beta"]
    # tsess-list's columns, unchanged: the mux carries the list, it does not
    # reinvent it.
    assert rows[0][1:3] == ["bash", "~/work"]


def test_a_session_that_disappears_updates_the_list_without_waiting_for_the_heartbeat(mux, host):
    host.set_sessions({"alpha": 1, "beta": 1})
    mux.expect(lambda f: f.type == muxproto.SESSIONS and b"beta" in f.payload, timeout=2.0)

    host.set_sessions({"alpha": 1})
    started = time.monotonic()
    frame = mux.expect(
        lambda f: f.type == muxproto.SESSIONS and b"beta" not in f.payload, timeout=3.0
    )
    # The list heartbeat is 5s; membership has to be noticed by the activity
    # poll instead, or a killed session sits on the phone's screen for seconds.
    assert time.monotonic() - started < 2.0
    assert [row[0] for row in muxproto.decode_sessions(frame.payload)] == ["alpha"]


def test_activity_names_a_session_the_client_never_attached(mux, host):
    host.set_sessions({"alpha": 1, "beta": 1})
    mux.expect(lambda f: f.type == muxproto.SESSIONS and b"alpha" in f.payload, timeout=2.0)

    # Keep printing, the way a session the lamp is meant to report does. A single
    # bump can land inside the poll window that first read this host, and a
    # sequence nobody has seen before is not a change — so one bump proves
    # nothing either way, while a stream has to be noticed.
    for sequence in range(2, 9):
        host.set_sessions({"alpha": sequence, "beta": 1})
        time.sleep(0.15)

    frame = mux.expect(lambda f: f.type == muxproto.ACTIVITY, timeout=2.0)
    # beta never printed, so it must not be in there.
    assert muxproto.decode_activity(frame.payload) == ["alpha"]


def test_activity_names_an_attached_session_from_its_own_bytes(mux, host):
    """An attached session must not wait for a poll to be seen as busy: its
    output is already crossing this channel."""
    host.set_sessions({})
    mux.open_session(1, "beat-alpha")
    frame = mux.expect(lambda f: f.type == muxproto.ACTIVITY, timeout=2.0)
    assert "beat-alpha" in muxproto.decode_activity(frame.payload)


def test_a_quiet_host_produces_no_activity_frames(mux, host):
    host.set_sessions({"alpha": 7})
    mux.expect(lambda f: f.type == muxproto.SESSIONS and b"alpha" in f.payload, timeout=2.0)
    # Nothing changes from here: a lamp that blinks on a still session is a
    # lamp nobody can read.
    assert names_in(mux.collect(1.0), muxproto.ACTIVITY) == []


def test_a_list_command_that_cannot_run_is_reported_not_silently_empty(
    require_mux, zmx_log, tmp_path, host
):
    host.fail_list = True
    client = MuxClient(zmx_log, tmp_path, extra_env=host.env())
    try:
        frame = client.expect(
            lambda f: f.type == muxproto.ERROR and f.sid == muxproto.CONNECTION_SLOT,
            timeout=3.0,
        )
        assert b"failed" in frame.payload
        assert names_in(client.collect(0.5), muxproto.SESSIONS) == []
    finally:
        client.shutdown()


def test_closing_the_channel_leaves_no_orphan_host_processes(mux):
    """A resident process that leaks a `zmx attach` per session would pile them
    up on the host every time the phone's connection drops."""
    mux.open_session(1, "linger-alpha")
    mux.open_session(2, "linger-beta")
    mux.expect(lambda f: f.type == OUT and f.sid == 2)
    assert pgid_process_count(mux.pgid) >= 3  # mux + two attaches

    mux.close_stdin()
    assert mux.wait(timeout=5.0) is not None, "mux did not exit when its channel closed"

    deadline = time.monotonic() + 3.0
    while time.monotonic() < deadline and pgid_process_count(mux.pgid) > 0:
        time.sleep(0.05)
    assert pgid_process_count(mux.pgid) == 0, "mux exited but left zmx children behind"


# ---------- opening a session must not re-ask what the poll already knows ----------


def stat_probes(stat_log) -> list[str]:
    return [c for c in read_calls(stat_log) if not c.startswith("stat-bulk")]


def wait_for_warm_stat_cache(stat_log, deadline_s: float = 5.0) -> None:
    """Block until the mux has consumed a bulk poll.

    Two polls, not one: the mux never starts a poll while another is
    outstanding, so a second `stat-bulk` in the log proves the first one was
    read to EOF and folded into the cache. Waiting for the first would race the
    fake's log write against the mux's read of its output.
    """
    deadline = time.monotonic() + deadline_s
    while time.monotonic() < deadline:
        if len([c for c in read_calls(stat_log) if c.startswith("stat-bulk")]) >= 2:
            return
        time.sleep(0.02)
    raise AssertionError("the mux never polled the host twice")


def test_opening_a_session_reuses_the_polls_answer_instead_of_probing(
    require_mux, zmx_log, attach_log, stat_log, tmp_path, host
):
    """The activity poll asks every daemon the same capability question four
    times a second, and its answer carries the same fields the probe reads. A
    process per open on top of that is pure latency in front of the first byte
    the user sees — and the phone re-opens a session on every reconnect."""
    host.set_sessions({"quiet-alpha": 1}, resumable=True, history=True)
    client = MuxClient(
        zmx_log, tmp_path, attach_log=attach_log, stat_log=stat_log,
        extra_env={**host.env(), "FAKE_ZMX_EPOCH": "4242",
                   "FAKE_ZMX_OFFSET": "5000"},
    )
    try:
        wait_for_warm_stat_cache(stat_log)
        ready = client.open_session(1, "quiet-alpha", epoch=4242, offset=1234)
        assert ready.name == "quiet-alpha"
        assert stat_probes(stat_log) == [], "the open probed what the poll had answered"
        # And it used the answer rather than merely skipping the question: both
        # capabilities the poll reported have to reach the attach.
        assert ready.continued
        assert resume_calls(attach_log) == ["resume quiet-alpha continued 4242 1234"]
        assert [c for c in read_calls(attach_log) if c.startswith("history-pages")]
    finally:
        client.shutdown()


def test_a_session_the_poll_has_not_seen_is_still_probed(
    require_mux, zmx_log, attach_log, stat_log, tmp_path, host
):
    """The cache is an accelerator, never the authority. A session born since
    the last poll, or a daemon too old to print the fields that settle it, has
    to be asked directly — attaching a client the daemon never registered as a
    mirror is what lets a phone resize the terminal someone is working in."""
    host.set_sessions({"quiet-alpha": 1})
    client = MuxClient(
        zmx_log, tmp_path, attach_log=attach_log, stat_log=stat_log,
        extra_env=host.env(),
    )
    try:
        wait_for_warm_stat_cache(stat_log)
        client.open_session(1, "quiet-alpha")
        assert stat_probes(stat_log) == ["stat quiet-alpha"]
    finally:
        client.shutdown()


# ---------- focus ownership & release ----------


def test_open_with_grid_marks_claimed_and_releases_on_close(mux, zmx_log):
    """OPEN with a non-zero grid claims the pty before the host draws, so
    closing that slot must release ownership even if no FOCUS frame followed."""
    mux.open_session(1, "quiet-alpha", cols=60, rows=50)
    deadline = time.monotonic() + 3.0
    while time.monotonic() < deadline and "claim quiet-alpha 60 50" not in read_calls(zmx_log):
        time.sleep(0.05)
    assert read_calls(zmx_log) == ["claim quiet-alpha 60 50"]

    mux.send(muxproto.close_frame(1))
    deadline = time.monotonic() + 3.0
    while time.monotonic() < deadline and "release quiet-alpha" not in read_calls(zmx_log):
        time.sleep(0.05)
    assert read_calls(zmx_log) == ["claim quiet-alpha 60 50", "release quiet-alpha"]


def test_focus_zero_releases_pty_ownership(mux, zmx_log):
    mux.open_session(1, "quiet-alpha", cols=80, rows=24)
    mux.send(muxproto.release_focus_frame(1))
    deadline = time.monotonic() + 3.0
    while time.monotonic() < deadline and "release quiet-alpha" not in read_calls(zmx_log):
        time.sleep(0.05)
    assert read_calls(zmx_log) == ["claim quiet-alpha 80 24", "release quiet-alpha"]

    # Closing after an explicit FOCUS(0, 0) release must not emit a duplicate release.
    mux.send(muxproto.close_frame(1))
    mux.collect(0.3)
    assert read_calls(zmx_log) == ["claim quiet-alpha 80 24", "release quiet-alpha"]


# ---------- framed pipe mode (`sync_frames=1` / `--framed`) ----------


def test_framed_mode_ready_history_output_and_input_echo(
    require_mux, zmx_log, attach_log, tmp_path, host
):
    client = MuxClient(
        zmx_log, tmp_path, attach_log=attach_log,
        extra_env={
            **host.env(),
            "FAKE_SYNC_FRAMES": "1",
            "FAKE_HISTORY_ENABLED": "1",
            "FAKE_ZMX_EPOCH": "4242",
        },
    )
    try:
        client.send(muxproto.open_frame(1, "echo-alpha"))
        first = client.expect(lambda f: f.sid == 1)
        assert first.type == muxproto.READY
        ready = muxproto.decode_ready(first.payload)
        assert ready.name == "echo-alpha"
        assert ready.epoch == 4242
        assert not ready.continued
        assert not ready.sync

        second = client.expect(lambda f: f.sid == 1)
        assert second.type == muxproto.HISTORY_PAGE
        assert json.loads(second.payload) == {
            "status": "ok",
            "anchor": "18446744073709551615",
            "before": 0,
            "next": 0,
            "columns": 80,
            "more": True,
            "rows": [],
        }

        third = client.expect(lambda f: f.sid == 1)
        assert third.type == OUT
        assert third.payload == b"echo-alpha ready\n"

        client.send(muxproto.input_frame(1, b"hello\x03"))
        reply = client.expect(lambda f: f.type == OUT and f.sid == 1 and b"echo:hello\x03" in f.payload)
        assert b"echo:hello\x03" in reply.payload
        assert "framed echo-alpha" in read_calls(attach_log)
    finally:
        client.shutdown()


def test_framed_mode_continued_and_unsupported_history_invariants(
    require_mux, zmx_log, attach_log, tmp_path, host
):
    client = MuxClient(
        zmx_log, tmp_path, attach_log=attach_log,
        extra_env={
            **host.env(),
            "FAKE_SYNC_FRAMES": "1",
            "FAKE_HISTORY_ENABLED": "1",
            "FAKE_ZMX_EPOCH": "4242",
            "FAKE_ZMX_OFFSET": "5000",
        },
    )
    try:
        ready = client.open_session(1, "quiet-alpha", epoch=4242, offset=1234)
        assert ready.continued
        assert not ready.sync
        assert (ready.epoch, ready.offset, ready.replay_bytes) == (4242, 5000, 5000 - 1234)
        meta_frame = client.expect(lambda f: f.type == muxproto.HISTORY_PAGE and f.sid == 1)
        assert json.loads(meta_frame.payload) == {
            "status": "ok",
            "anchor": "0",
            "before": 0,
            "next": 0,
            "columns": 80,
            "more": False,
            "rows": [],
        }
    finally:
        client.shutdown()

    no_history = MuxClient(
        zmx_log, tmp_path, attach_log=attach_log,
        extra_env={**host.env(), "FAKE_SYNC_FRAMES": "1"},
    )
    try:
        no_history.open_session(1, "quiet-beta")
        meta_frame = no_history.expect(lambda f: f.type == muxproto.HISTORY_PAGE and f.sid == 1)
        assert json.loads(meta_frame.payload) == {
            "status": "unsupported",
            "anchor": "0",
            "before": 0,
            "next": 0,
            "columns": 0,
            "more": False,
            "rows": [],
        }
    finally:
        no_history.shutdown()


def test_framed_mid_stream_sync_ordering_and_exact_snapshot(
    require_mux, zmx_log, attach_log, tmp_path, host
):
    """Mid-stream SYNC (mode=RESUME_SYNC) must land strictly after all pre-sync
    OUTPUT chunks, followed immediately by its HISTORY_PAGE metadata and exact
    snapshot OUTPUT bytes."""
    client = MuxClient(
        zmx_log, tmp_path, attach_log=attach_log,
        extra_env={
            **host.env(),
            "FAKE_SYNC_FRAMES": "1",
            "FAKE_HISTORY_ENABLED": "1",
            "FAKE_ZMX_EPOCH": "4242",
        },
    )
    try:
        client.send(muxproto.open_frame(1, "sync-big-alpha"))
        slot_frames: list[muxproto.Frame] = []
        deadline = time.monotonic() + 5.0
        while time.monotonic() < deadline:
            frame = client.expect(lambda f: f.sid == 1, timeout=max(0.1, deadline - time.monotonic()))
            slot_frames.append(frame)
            if frame.type == OUT and b"after-sync-live\n" in frame.payload:
                break

        ready_indices = [i for i, f in enumerate(slot_frames) if f.type == muxproto.READY]
        assert len(ready_indices) == 2, f"expected initial READY + SYNC READY, got {slot_frames}"
        first_idx, sync_idx = ready_indices

        # Initial READY -> HISTORY_PAGE -> pre-sync OUTPUT (20KB+ across chunks).
        assert first_idx == 0
        initial_ready = muxproto.decode_ready(slot_frames[0].payload)
        assert initial_ready.mode == muxproto.RESUME_SNAPSHOT
        assert not initial_ready.sync
        assert initial_ready.offset == 100
        assert initial_ready.replay_bytes == len(b"initial-screen\n")

        assert slot_frames[1].type == muxproto.HISTORY_PAGE
        assert json.loads(slot_frames[1].payload) == {
            "status": "ok",
            "anchor": "1001",
            "before": 0,
            "next": 0,
            "columns": 80,
            "more": True,
            "rows": [],
        }

        pre_sync_frames = slot_frames[2:sync_idx]
        assert pre_sync_frames and all(f.type == OUT for f in pre_sync_frames)
        assert b"".join(f.payload for f in pre_sync_frames) == b"initial-screen\n" + (b"P" * 20000)

        # Mid-stream SYNC -> HISTORY_PAGE -> exact snapshot + live OUTPUT.
        sync_ready = muxproto.decode_ready(slot_frames[sync_idx].payload)
        assert sync_ready.mode == muxproto.RESUME_SYNC
        assert sync_ready.sync
        assert not sync_ready.continued
        assert (sync_ready.epoch, sync_ready.offset, sync_ready.replay_bytes, sync_ready.name) == (
            4242, 500, len(b"SYNC-SNAPSHOT-PAYLOAD\n"), "sync-big-alpha"
        )

        assert slot_frames[sync_idx + 1].type == muxproto.HISTORY_PAGE
        assert json.loads(slot_frames[sync_idx + 1].payload) == {
            "status": "ok",
            "anchor": "2002",
            "before": 0,
            "next": 0,
            "columns": 100,
            "more": True,
            "rows": [],
        }

        post_sync_frames = slot_frames[sync_idx + 2:]
        assert post_sync_frames and all(f.type == OUT for f in post_sync_frames)
        assert b"".join(f.payload for f in post_sync_frames) == (
            b"SYNC-SNAPSHOT-PAYLOAD\n" + b"after-sync-live\n"
        )
    finally:
        client.shutdown()


def test_framed_preview_sync_then_settled_sync(
    require_mux, zmx_log, attach_log, tmp_path, host
):
    client = MuxClient(
        zmx_log, tmp_path, attach_log=attach_log,
        extra_env={
            **host.env(),
            "FAKE_SYNC_FRAMES": "1",
            "FAKE_HISTORY_ENABLED": "1",
            "FAKE_ZMX_EPOCH": "4242",
        },
    )
    try:
        client.send(muxproto.open_frame(1, "sync-preview-alpha"))
        slot_frames: list[muxproto.Frame] = []
        deadline = time.monotonic() + 5.0
        while time.monotonic() < deadline:
            frame = client.expect(lambda f: f.sid == 1, timeout=max(0.1, deadline - time.monotonic()))
            slot_frames.append(frame)
            if frame.type == OUT and b"after-sync-live\n" in frame.payload:
                break

        ready_indices = [i for i, f in enumerate(slot_frames) if f.type == muxproto.READY]
        assert len(ready_indices) == 3
        _, preview_idx, settled_idx = ready_indices

        preview_ready = muxproto.decode_ready(slot_frames[preview_idx].payload)
        assert preview_ready.sync and preview_ready.offset == 200
        assert json.loads(slot_frames[preview_idx + 1].payload) == {
            "status": "ok",
            "anchor": "0",
            "before": 0,
            "next": 0,
            "columns": 80,
            "more": False,
            "rows": [],
        }
        assert b"".join(f.payload for f in slot_frames[preview_idx + 2:settled_idx]) == b"PREVIEW-SNAP\n"

        settled_ready = muxproto.decode_ready(slot_frames[settled_idx].payload)
        assert settled_ready.sync and settled_ready.offset == 500
        assert json.loads(slot_frames[settled_idx + 1].payload) == {
            "status": "ok",
            "anchor": "2002",
            "before": 0,
            "next": 0,
            "columns": 100,
            "more": True,
            "rows": [],
        }
    finally:
        client.shutdown()


def test_framed_flooding_session_does_not_starve_a_quiet_one(
    require_mux, zmx_log, attach_log, tmp_path, host
):
    slow_client = MuxClient(
        zmx_log, tmp_path, read_chunk=8192, read_pause_s=0.02,
        attach_log=attach_log,
        extra_env={**host.env(), "FAKE_SYNC_FRAMES": "1"},
    )
    try:
        slow_client.open_session(1, "flood-alpha")
        slow_client.open_session(2, "beat-beta")

        frames = slow_client.collect(3.0)
        beats = [f for f in frames if f.type == OUT and f.sid == 2 and b"beat" in f.payload]
        flood_frames = [f for f in frames if f.type == OUT and f.sid == 1]
        flooded = sum(len(f.payload) for f in flood_frames)

        assert flooded > 64 * 1024, f"framed flood was throttled to a crawl ({flooded} bytes)"
        assert max(len(f.payload) for f in flood_frames) <= MAX_OUTPUT_FRAME
        assert len(beats) >= 10, f"framed quiet session starved: only {len(beats)} beats"
        attach_calls = read_calls(attach_log)
        assert "framed flood-alpha" in attach_calls
        assert "framed beat-beta" in attach_calls
    finally:
        slow_client.shutdown()


def test_framed_exiting_session_drains_output_before_ended(
    require_mux, zmx_log, attach_log, tmp_path, host
):
    client = MuxClient(
        zmx_log, tmp_path, attach_log=attach_log,
        extra_env={**host.env(), "FAKE_SYNC_FRAMES": "1"},
    )
    try:
        client.send(muxproto.open_frame(1, "die-alpha"))
        slot_frames: list[muxproto.Frame] = []
        deadline = time.monotonic() + 5.0
        while time.monotonic() < deadline:
            frame = client.expect(lambda f: f.sid == 1, timeout=max(0.1, deadline - time.monotonic()))
            slot_frames.append(frame)
            if frame.type == muxproto.ENDED:
                break
        types = [f.type for f in slot_frames]
        assert types == [muxproto.READY, muxproto.HISTORY_PAGE, OUT, muxproto.ENDED]
        assert slot_frames[2].payload == b"die-alpha ready\n"
    finally:
        client.shutdown()


def test_framed_corrupt_stream_ends_only_the_bad_slot(
    require_mux, zmx_log, attach_log, tmp_path, host
):
    client = MuxClient(
        zmx_log, tmp_path, attach_log=attach_log,
        extra_env={**host.env(), "FAKE_SYNC_FRAMES": "1"},
    )
    try:
        client.open_session(2, "beat-survivor")
        client.send(muxproto.open_frame(1, "sync-corrupt-bad"))
        client.expect(lambda f: f.type == muxproto.ENDED and f.sid == 1)
        frames = client.collect(0.5)
        assert b"beat" in output_of(frames, 2)
        assert not [f for f in frames if f.type == muxproto.ENDED and f.sid == 2]
    finally:
        client.shutdown()


def test_framed_bulk_stat_cache_enables_framed_without_probing(
    require_mux, zmx_log, attach_log, stat_log, tmp_path, host
):
    host._write(
        host.stat_file,
        "name=quiet-alpha pid=1 cols=80 rows=24 owners=1 mirrors=0 bound=1 "
        "output_seq=1 epoch=4242 stream_start=0 stream_end=5000 history_pages=1 sync_frames=1\n",
    )
    client = MuxClient(
        zmx_log, tmp_path, attach_log=attach_log, stat_log=stat_log,
        extra_env={**host.env(), "FAKE_ZMX_EPOCH": "4242", "FAKE_ZMX_OFFSET": "5000"},
    )
    try:
        wait_for_warm_stat_cache(stat_log)
        ready = client.open_session(1, "quiet-alpha", epoch=4242, offset=1234)
        assert ready.continued
        assert stat_probes(stat_log) == []
        assert "framed quiet-alpha" in read_calls(attach_log)
    finally:
        client.shutdown()


def test_transient_empty_stat_probe_retries_before_downgrading(
    require_mux, zmx_log, attach_log, stat_log, tmp_path, host
):
    client = MuxClient(
        zmx_log, tmp_path, attach_log=attach_log, stat_log=stat_log,
        extra_env={
            **host.env(),
            "FAKE_ZMX_FLAKY_STAT": str(tmp_path / "flaky-stat.once"),
            "FAKE_SYNC_FRAMES": "1",
            "FAKE_ZMX_EPOCH": "4242",
            "FAKE_ZMX_OFFSET": "5000",
        },
    )
    try:
        ready = client.open_session(1, "quiet-alpha", epoch=4242, offset=1234)
        assert ready.continued
        assert "framed quiet-alpha" in read_calls(attach_log)
        assert stat_probes(stat_log) == ["stat quiet-alpha", "stat quiet-alpha"]
    finally:
        client.shutdown()


def test_framed_disconnect_leaves_no_orphan_processes(
    require_mux, zmx_log, attach_log, tmp_path, host
):
    client = MuxClient(
        zmx_log, tmp_path, attach_log=attach_log,
        extra_env={**host.env(), "FAKE_SYNC_FRAMES": "1"},
    )
    try:
        client.open_session(1, "linger-alpha")
        client.open_session(2, "linger-beta")
        client.expect(lambda f: f.type == OUT and f.sid == 2)
        assert pgid_process_count(client.pgid) >= 3

        client.close_stdin()
        assert client.wait(timeout=5.0) is not None
        deadline = time.monotonic() + 3.0
        while time.monotonic() < deadline and pgid_process_count(client.pgid) > 0:
            time.sleep(0.05)
        assert pgid_process_count(client.pgid) == 0
    finally:
        client.shutdown()
