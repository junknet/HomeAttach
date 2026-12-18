#!/usr/bin/env python3
"""Integration tests for HomeAttach zmx stability & burst-coalescing patches.

Drives the real built zmx binary with isolated temporary ZMX_DIR and real PTYs:
  1. Terminal reply filtering: owner sending Kitty query / DECRPM / DA / CPR
     replies after `zmx claim` does NOT hijack leader; real typing DOES reclaim.
     Mirror auto-replies are dropped while real Kitty keypresses pass through.
  2. Idempotent `zmx claim`: repeating `zmx claim` with unchanged (cols, rows)
     preserves existing history-page anchors.
  3. Pre-init `.Output` isolation + multi-read `stat`: concurrent `zmx stat`
     succeeds 20/20 under heavy output, and `--framed` attach receives zero
     pre-init leakage with exact `replay_bytes` framing.
  4. Burst coalescing (`--framed`, `SyncFrame=24`): >512 KB bursts coalesce into
     `tag=0x02, mode=2` SyncFrames delivering far fewer bytes than raw output
     while ending with exact final screen content, cursor position, and a valid
     history-page anchor. Also verifies post-resize 16 KB coalescing and legacy
     `zmx tail` silent subscription promotion.

Usage: python3 test-sync-stability.py [path-to-zmx]
"""
import concurrent.futures
import fcntl
import json
import os
import pty
import re
import select
import signal
import struct
import subprocess
import sys
import tempfile
import termios
import time

ZMX = os.path.abspath(
    sys.argv[1] if len(sys.argv) > 1 else os.path.join(os.path.dirname(__file__), "zig-out/bin/zmx")
)

STATUS_STRUCT = struct.Struct(">BQQQQHB")
assert STATUS_STRUCT.size == 36

FAILURES = []


def check(name, cond, detail=""):
    status = "ok" if cond else "FAIL"
    print(f"  [{status}] {name}" + (f"  ({detail})" if detail and not cond else ""), flush=True)
    if not cond:
        FAILURES.append(name)


def make_env(zmx_dir):
    env = {**os.environ, "ZMX_DIR": zmx_dir, "SHELL": "/bin/bash"}
    env.pop("ZMX_SESSION", None)
    return env


def run_zmx(env, *args, timeout=10):
    return subprocess.run([ZMX, *args], env=env, capture_output=True, text=True, timeout=timeout)


def stat(env, name):
    r = run_zmx(env, "stat", name)
    if r.returncode != 0 or not r.stdout.strip():
        return {}
    return dict(kv.split("=", 1) for kv in r.stdout.strip().split())


def wait_for(cond, seconds=5.0):
    end = time.monotonic() + seconds
    while time.monotonic() < end:
        if cond():
            return True
        time.sleep(0.03)
    return cond()


class PtyClient:
    """Real `zmx attach` running on a PTY (separate stderr pipe)."""

    def __init__(self, env, args, cols=80, rows=24):
        self.master, slave = pty.openpty()
        fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", rows, cols, 0, 0))
        self.err_r, err_w = os.pipe()
        self.proc = subprocess.Popen(
            [ZMX, *args],
            stdin=slave,
            stdout=slave,
            stderr=err_w,
            env=env,
            start_new_session=True,
        )
        os.close(slave)
        os.close(err_w)
        os.set_blocking(self.master, False)
        os.set_blocking(self.err_r, False)
        self.out = b""
        self.err = b""

    def send(self, data: bytes):
        os.write(self.master, data)

    def pump(self, seconds=0.4):
        end = time.monotonic() + seconds
        while time.monotonic() < end:
            for fd, attr in ((self.master, "out"), (self.err_r, "err")):
                try:
                    chunk = os.read(fd, 65536)
                    if chunk:
                        setattr(self, attr, getattr(self, attr) + chunk)
                except (BlockingIOError, OSError):
                    pass
            time.sleep(0.015)
        return self.out

    def close(self):
        try:
            self.proc.terminate()
            self.proc.wait(timeout=5)
        except (ProcessLookupError, subprocess.TimeoutExpired):
            try:
                self.proc.kill()
                self.proc.wait(timeout=2)
            except ProcessLookupError:
                pass
        for fd in (self.master, self.err_r):
            try:
                os.close(fd)
            except OSError:
                pass


class FramedClient:
    """`zmx attach --framed` over binary pipes (exact production tsess-mux transport)."""

    def __init__(self, env, args):
        self.proc = subprocess.Popen(
            [ZMX, *args],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            env=env,
            start_new_session=True,
        )
        self.out_fd = self.proc.stdout.fileno()
        self.err_fd = self.proc.stderr.fileno()
        os.set_blocking(self.out_fd, False)
        os.set_blocking(self.err_fd, False)
        self.raw_buf = bytearray()
        self.err = b""
        self.frames = []

    def send(self, data: bytes):
        self.proc.stdin.write(data)
        self.proc.stdin.flush()

    def pump(self, seconds=0.3):
        end = time.monotonic() + seconds
        while True:
            rem = end - time.monotonic()
            if rem <= 0:
                break
            ready, _, _ = select.select([self.out_fd, self.err_fd], [], [], min(rem, 0.05))
            if self.out_fd in ready:
                while True:
                    try:
                        chunk = os.read(self.out_fd, 262144)
                        if not chunk:
                            break
                        self.raw_buf.extend(chunk)
                    except BlockingIOError:
                        break
                self._parse_frames()
            if self.err_fd in ready:
                while True:
                    try:
                        chunk = os.read(self.err_fd, 65536)
                        if not chunk:
                            break
                        self.err += chunk
                    except BlockingIOError:
                        break
        return self.frames

    def _parse_frames(self):
        while len(self.raw_buf) >= 5:
            tag = self.raw_buf[0]
            length = struct.unpack(">I", self.raw_buf[1:5])[0]
            if len(self.raw_buf) < 5 + length:
                break
            payload = bytes(self.raw_buf[5 : 5 + length])
            del self.raw_buf[: 5 + length]
            if tag in (0x01, 0x02):
                if len(payload) != STATUS_STRUCT.size:
                    raise AssertionError(f"bad status frame len={len(payload)} for tag={tag}")
                mode, epoch, offset, replay_bytes, anchor, cols, more = STATUS_STRUCT.unpack(payload)
                self.frames.append((tag, {
                    "mode": mode,
                    "epoch": epoch,
                    "offset": offset,
                    "replay_bytes": replay_bytes,
                    "anchor": anchor,
                    "cols": cols,
                    "more": more,
                }))
            elif tag == 0x03:
                self.frames.append((tag, payload))
            else:
                raise AssertionError(f"unexpected framed stdout tag={tag:#x}")

    def close(self):
        try:
            self.proc.terminate()
            self.proc.wait(timeout=5)
        except (ProcessLookupError, subprocess.TimeoutExpired):
            try:
                self.proc.kill()
                self.proc.wait(timeout=2)
            except ProcessLookupError:
                pass
        for stream in (self.proc.stdin, self.proc.stdout, self.proc.stderr):
            try:
                stream.close()
            except OSError:
                pass


def test_reply_filtering(env):
    print("== 1. Terminal reply filtering (no leader hijack on Kitty/DECRPM replies) ==", flush=True)
    # Use a raw stdin echoer so we can also inspect exact bytes reaching the PTY.
    prog = (
        "import os, sys, tty; tty.setraw(0); "
        "os.write(1, b'READY\\r\\n');\n"
        "while True:\n"
        "  d = os.read(0, 4096)\n"
        "  if not d: break\n"
        "  os.write(1, b'RX:' + d.hex().encode() + b'\\r\\n')\n"
    )
    owner = PtyClient(env, ["attach", "--bind", "s_reply", "python3", "-u", "-c", prog], cols=120, rows=40)
    mirror = None
    try:
        ok = wait_for(lambda: stat(env, "s_reply").get("owners") == "1")
        check("session up with sync_frames=1 advertised",
              ok and stat(env, "s_reply").get("sync_frames") == "1",
              str(stat(env, "s_reply")))
        wait_for(lambda: b"READY" in owner.pump(0.05))

        # Claim mobile size 72x30 (leaves leader vacant)
        r = run_zmx(env, "claim", "s_reply", "72", "30")
        check("zmx claim 72x30 succeeds", r.returncode == 0, r.stderr)
        ok = wait_for(lambda: stat(env, "s_reply").get("cols") == "72" and stat(env, "s_reply").get("rows") == "30")
        check("pty resized to 72x30", ok, str(stat(env, "s_reply")))

        # Owner sends terminal auto-replies (Kitty query response, DECRPM, DA1/DA2, CPR)
        for reply in (b"\x1b[?5u", b"\x1b[?0u", b"\x1b[?2026;2$y", b"\x1b[?1;2c", b"\x1b[>1;10;0c", b"\x1b[12;34R"):
            owner.send(reply)
            time.sleep(0.03)
        time.sleep(0.3)
        s = stat(env, "s_reply")
        check("owner terminal replies do NOT hijack leader or resize pty",
              s.get("cols") == "72" and s.get("rows") == "30",
              str(s))

        # Attach a mirror and verify mirror replies are dropped while real Kitty keys pass through
        mirror = PtyClient(env, ["attach", "--mirror", "s_reply"], cols=60, rows=20)
        wait_for(lambda: stat(env, "s_reply").get("mirrors") == "1")
        owner.pump(0.1)
        owner.out = b""
        mirror.send(b"\x1b[?5u")
        mirror.send(b"\x1b[?2026;2$y")
        time.sleep(0.2)
        mirror.send(b"\x1b[97u")
        out = owner.pump(0.4)
        check("mirror Kitty query reply dropped", b"1b5b3f3575" not in out, repr(out))
        check("mirror DECRPM report dropped", b"1b5b3f32303236" not in out, repr(out))
        check("mirror real Kitty keypress forwarded", b"1b5b393775" in out, repr(out))
        s = stat(env, "s_reply")
        check("pty still 72x30 after mirror input",
              s.get("cols") == "72" and s.get("rows") == "30", str(s))

        # Now owner sends real typing -> MUST reclaim leader & resize back to 120x40
        owner.send(b"a")
        ok = wait_for(lambda: stat(env, "s_reply").get("cols") == "120" and stat(env, "s_reply").get("rows") == "40")
        check("owner real typing ('a') reclaims leader and restores 120x40", ok, str(stat(env, "s_reply")))
    finally:
        if mirror:
            mirror.close()
        owner.close()
        wait_for(lambda: not stat(env, "s_reply"), 3.0)


def test_idempotent_claim(env):
    print("== 2. Idempotent zmx claim preserves history anchors ==", flush=True)
    owner = PtyClient(env, ["attach", "--bind", "s_idem", "bash", "--norc"], cols=60, rows=10)
    mirror = None
    try:
        wait_for(lambda: stat(env, "s_idem").get("owners") == "1")
        owner.send(b"stty -echo; PS1=''; for i in $(seq 0 249); do printf 'IDEM%05d\\n' \"$i\"; done; echo IDEM_DONE\n")
        wait_for(lambda: b"IDEM_DONE" in owner.pump(0.05), 5.0)

        # Claim once to 50x10 so we test repeated identical claims
        run_zmx(env, "claim", "s_idem", "50", "10")
        wait_for(lambda: stat(env, "s_idem").get("cols") == "50" and stat(env, "s_idem").get("rows") == "10")

        mirror = PtyClient(env, ["attach", "--mirror", "--resume", "0:0", "--tail", "10", "--history-pages", "s_idem"])
        mirror.pump(0.5)
        m = re.search(rb"history=(\d+) more=1 columns=50", mirror.err)
        check("captured history anchor after initial claim", m is not None, repr(mirror.err))
        if not m:
            return
        anchor = m.group(1).decode()

        page1 = json.loads(run_zmx(env, "history-page", "s_idem", anchor, "0", "20").stdout)
        check("history-page returns ok before duplicate claims", page1.get("status") == "ok" and len(page1["rows"]) == 20, str(page1)[:200])

        # Duplicate identical claims MUST NOT expire the anchor
        for _ in range(3):
            r = run_zmx(env, "claim", "s_idem", "50", "10")
            assert r.returncode == 0
        time.sleep(0.2)
        page2 = json.loads(run_zmx(env, "history-page", "s_idem", anchor, "0", "20").stdout)
        check("idempotent claims preserve history anchor identically", page2 == page1, str(page2)[:200])

        # Changing size DOES expire the anchor
        run_zmx(env, "claim", "s_idem", "51", "10")
        wait_for(lambda: stat(env, "s_idem").get("cols") == "51")
        page3 = json.loads(run_zmx(env, "history-page", "s_idem", anchor, "0", "20").stdout)
        check("real size change expires history anchor", page3.get("status") == "expired", str(page3)[:200])
    finally:
        if mirror:
            mirror.close()
        owner.close()
        wait_for(lambda: not stat(env, "s_idem"), 3.0)


def test_preinit_isolation_and_stat(env):
    print("== 3. Pre-init isolation, concurrent stat (20/20), and exact replay_bytes ==", flush=True)
    spammer = (
        "import os, time\n"
        "for i in range(600):\n"
        "  os.write(1, (f'SPAM_{i:05d}_' + 'X'*120 + '\\r\\n').encode())\n"
        "  time.sleep(0.004)\n"
        "os.write(1, b'SPAM_DONE\\r\\n')\n"
        "time.sleep(10)\n"
    )
    owner = PtyClient(env, ["attach", "--bind", "s_busy", "python3", "-u", "-c", spammer], cols=80, rows=24)
    framed_clients = []
    try:
        wait_for(lambda: stat(env, "s_busy").get("owners") == "1")
        wait_for(lambda: b"SPAM_00010" in owner.pump(0.05), 4.0)

        # Fire 20 concurrent/rapid `zmx stat` probes while PTY is continuously flooding
        with concurrent.futures.ThreadPoolExecutor(max_workers=5) as pool:
            futs = [pool.submit(run_zmx, env, "stat", "s_busy") for _ in range(20)]
            results = [f.result() for f in futs]
        ok_count = sum(1 for r in results if r.returncode == 0 and "sync_frames=1" in r.stdout)
        check("20/20 concurrent zmx stat probes succeed during heavy output", ok_count == 20, f"{ok_count}/20")

        # Attach 3 --framed mirrors during active flood and verify first frame is ALWAYS 0x01
        epoch = int(stat(env, "s_busy")["epoch"])
        first_frame_ok = True
        no_stderr_resume = True
        detail = ""
        for idx in range(3):
            fc = FramedClient(env, ["attach", "--mirror", "--resume", "0:0", "--tail", "15", "--history-pages", "--framed", "s_busy"])
            framed_clients.append(fc)
            fc.pump(0.35)
            owner.pump(0.05)
            if not fc.frames or fc.frames[0][0] != 0x01:
                first_frame_ok = False
                detail = f"client {idx}: frames[:2]={fc.frames[:2]!r}"
            elif fc.frames[0][1]["epoch"] != epoch:
                first_frame_ok = False
                detail = f"client {idx}: epoch mismatch {fc.frames[0][1]}"
            if b"zmx-resume" in fc.err:
                no_stderr_resume = False
        check("zero pre-init byte leakage on --framed attach (first frame is 0x01)", first_frame_ok, detail)
        check("--framed suppresses stderr zmx-resume line", no_stderr_resume)

        # Wait until spam stops, then verify EXACT replay_bytes count on a quiet snapshot attach
        wait_for(lambda: b"SPAM_DONE" in owner.pump(0.05), 8.0)
        time.sleep(0.15)
        quiet_fc = FramedClient(env, ["attach", "--mirror", "--resume", "0:0", "--tail", "15", "--history-pages", "--framed", "s_busy"])
        framed_clients.append(quiet_fc)
        quiet_fc.pump(0.4)
        check("quiet framed attach starts with 0x01", bool(quiet_fc.frames) and quiet_fc.frames[0][0] == 0x01)
        if quiet_fc.frames and quiet_fc.frames[0][0] == 0x01:
            hdr = quiet_fc.frames[0][1]
            data_bytes = sum(len(p) for t, p in quiet_fc.frames[1:] if t == 0x03)
            check(
                "exact replay_bytes framing (delivered 0x03 bytes == header replay_bytes)",
                data_bytes == hdr["replay_bytes"] and hdr["replay_bytes"] > 0 and len(quiet_fc.raw_buf) == 0,
                f"data_bytes={data_bytes} replay_bytes={hdr['replay_bytes']} leftover={len(quiet_fc.raw_buf)}",
            )
    finally:
        for fc in framed_clients:
            fc.close()
        owner.close()
        wait_for(lambda: not stat(env, "s_busy"), 3.0)


def test_burst_coalescing_and_tail(env):
    print("== 4. Burst coalescing (>512 KB -> SyncFrame), post-resize coalesce, and zmx tail ==", flush=True)
    producer = r'''
import os, sys, tty
tty.setraw(0)
os.write(1, b"PRODUCER_UP\r\n")
buf = b""
while True:
    ch = os.read(0, 1024)
    if not ch:
        break
    buf += ch
    while b"\n" in buf:
        line, buf = buf.split(b"\n", 1)
        cmd = line.strip()
        if cmd == b"BIGBURST":
            # ~780 KB single burst
            chunks = [f"BURST_LINE_{i:05d}_".encode() + b"Z" * 50 + b"\r\n" for i in range(11500)]
            data = b"".join(chunks)
            mv = memoryview(data)
            off = 0
            while off < len(data):
                off += os.write(1, mv[off:off+16384])
            os.write(1, b"\x1b[2J\x1b[5;10HFINAL_HEADER_OK\x1b[12;4HFINAL_BODY_OK\x1b[15;7H")
        elif cmd == b"RESIZEBURST":
            # ~48 KB burst (< 128 KB normal threshold, > 16 KB post-resize threshold)
            data = b"".join(f"RESIZE_ROW_{i:04d}_".encode() + b"R" * 44 + b"\r\n" for i in range(800))
            mv = memoryview(data)
            off = 0
            while off < len(data):
                off += os.write(1, mv[off:off+8192])
            os.write(1, b"\x1b[2J\x1b[4;6HPOST_RESIZE_OK\x1b[8;5H")
        elif cmd == b"SUSTAINED":
            # Continuous ~450ms flood (>128 KB upfront + steady output every 15ms) to exercise
            # both Case B (250ms viewport preview, anchor=0) and Case A (80ms settled, anchor!=0).
            import time as _t
            head = b"".join(f"SUST_HEAD_{i:04d}_".encode() + b"S" * 50 + b"\r\n" for i in range(2600))
            mv = memoryview(head)
            off = 0
            while off < len(head):
                off += os.write(1, mv[off:off+16384])
            for step in range(28):
                os.write(1, f"SUST_TICK_{step:03d}_".encode() + b"T" * 40 + b"\r\n")
                _t.sleep(0.015)
            os.write(1, b"\x1b[2J\x1b[6;8HSUSTAINED_END_OK\x1b[10;4H")
        elif cmd == b"TAILPING":
            os.write(1, b"TAIL_STILL_WORKS\r\n")
'''
    owner = PtyClient(env, ["attach", "--bind", "s_burst", "python3", "-u", "-c", producer], cols=80, rows=24)
    fc = None
    tail_proc = None
    try:
        wait_for(lambda: stat(env, "s_burst").get("owners") == "1")
        wait_for(lambda: b"PRODUCER_UP" in owner.pump(0.05), 4.0)

        fc = FramedClient(env, ["attach", "--mirror", "--resume", "0:0", "--tail", "20", "--history-pages", "--framed", "s_burst"])
        fc.pump(0.35)
        check("framed mirror received initial 0x01", bool(fc.frames) and fc.frames[0][0] == 0x01)
        init_epoch = fc.frames[0][1]["epoch"]
        init_offset = fc.frames[0][1]["offset"]

        # Clear frame list and trigger ~780 KB burst
        fc.frames.clear()
        owner.send(b"BIGBURST\n")

        # Keep pumping owner + framed mirror until burst finishes and quiet settled SyncFrame arrives
        def got_settled_sync():
            owner.pump(0.02)
            fc.pump(0.05)
            for tag, payload in fc.frames:
                if tag == 0x02 and payload["anchor"] != 0:
                    return True
            return False

        settled = wait_for(got_settled_sync, 8.0)
        fc.pump(0.25)
        owner.pump(0.1)

        sync_indices = [i for i, (t, _) in enumerate(fc.frames) if t == 0x02]
        check("huge burst triggered at least one SyncFrame (tag=0x02)", settled and len(sync_indices) >= 1,
              f"sync_count={len(sync_indices)} total_frames={len(fc.frames)}")

        end_stat = stat(env, "s_burst")
        raw_burst_bytes = int(end_stat["stream_end"]) - init_offset
        delivered_bytes = sum(len(p) for t, p in fc.frames if t == 0x03)
        check(
            "coalesced delivery far smaller than raw burst (>512 KB)",
            raw_burst_bytes > 512 * 1024 and delivered_bytes * 3 < raw_burst_bytes,
            f"raw={raw_burst_bytes}B delivered={delivered_bytes}B",
        )

        if sync_indices:
            last_idx = sync_indices[-1]
            sync_hdr = fc.frames[last_idx][1]
            tail_payload = b"".join(p for t, p in fc.frames[last_idx + 1 :] if t == 0x03)

            check("final SyncFrame has mode=2 (RESUME_SYNC) and matching epoch",
                  sync_hdr["mode"] == 2 and sync_hdr["epoch"] == init_epoch,
                  str(sync_hdr))
            check("final SyncFrame offset matches daemon stream_end",
                  sync_hdr["offset"] == int(end_stat["stream_end"]),
                  f"sync_offset={sync_hdr['offset']} stream_end={end_stat['stream_end']}")
            check("final SyncFrame replay_bytes matches following 0x03 payload exactly",
                  len(tail_payload) == sync_hdr["replay_bytes"] and sync_hdr["replay_bytes"] > 0,
                  f"got={len(tail_payload)} expected={sync_hdr['replay_bytes']}")
            check("final SyncFrame contains exact final screen markers and cursor (15;7H)",
                  b"FINAL_HEADER_OK" in tail_payload
                  and b"FINAL_BODY_OK" in tail_payload
                  and b"\x1b[15;7H" in tail_payload,
                  repr(tail_payload[-300:]))
            check("final SyncFrame carries valid history anchor (more=1, cols=80)",
                  sync_hdr["anchor"] != 0 and sync_hdr["more"] == 1 and sync_hdr["cols"] == 80,
                  str(sync_hdr))

            # Fetch history page from the SyncFrame's anchor
            hp = run_zmx(env, "history-page", "s_burst", str(sync_hdr["anchor"]), "0", "20")
            page = json.loads(hp.stdout) if hp.returncode == 0 and hp.stdout.strip() else {}
            check(
                "SyncFrame history anchor fetches valid BURST_LINE history rows",
                page.get("status") == "ok"
                and len(page.get("rows", [])) == 20
                and any("BURST_LINE_" in row["text"] for row in page["rows"]),
                str(page)[:220],
            )

        # Verify post-resize 16 KB threshold coalescing:
        # Claim a new size (72x24), then trigger ~48 KB via mirror input (so owner
        # does not reclaim 80x24) — < 128 KB normal threshold, > 16 KB post-resize.
        fc.frames.clear()
        run_zmx(env, "claim", "s_burst", "72", "24")
        wait_for(lambda: stat(env, "s_burst").get("cols") == "72")
        fc.send(b"RESIZEBURST\n")

        def got_resize_sync():
            owner.pump(0.02)
            fc.pump(0.05)
            return any(t == 0x02 and p["cols"] == 72 and p["anchor"] != 0 for t, p in fc.frames)

        got_rs = wait_for(got_resize_sync, 5.0)
        fc.pump(0.2)
        rs_syncs = [i for i, (t, _) in enumerate(fc.frames) if t == 0x02]
        rs_hdr = fc.frames[rs_syncs[-1]][1] if rs_syncs else None
        rs_tail = b"".join(p for t, p in fc.frames[rs_syncs[-1] + 1 :] if t == 0x03) if rs_syncs else b""
        check("post-resize 48 KB redraw triggers SyncFrame via 16 KB threshold",
              got_rs and b"POST_RESIZE_OK" in rs_tail and b"\x1b[8;5H" in rs_tail,
              f"got_rs={got_rs} rs_hdr={rs_hdr} tail={rs_tail[-120:]!r}")

        # Verify sustained flood exercises Case B (250ms viewport preview, anchor=0)
        # followed by Case A (80ms settled snapshot, anchor!=0).
        fc.frames.clear()
        fc.send(b"SUSTAINED\n")

        def got_sustained_settled():
            owner.pump(0.02)
            fc.pump(0.04)
            return any(t == 0x02 and p["anchor"] != 0 for t, p in fc.frames)

        got_sust = wait_for(got_sustained_settled, 5.0)
        fc.pump(0.2)
        sust_syncs = [(i, p) for i, (t, p) in enumerate(fc.frames) if t == 0x02]
        saw_preview = any(p["anchor"] == 0 and p["more"] == 0 for _, p in sust_syncs)
        sust_tail = b"".join(p for t, p in fc.frames[sust_syncs[-1][0] + 1 :] if t == 0x03) if sust_syncs else b""
        check("sustained flood emits viewport preview (anchor=0) then settled SyncFrame (anchor!=0)",
              got_sust and saw_preview and b"SUSTAINED_END_OK" in sust_tail and b"\x1b[10;4H" in sust_tail,
              f"got_sust={got_sust} saw_preview={saw_preview} syncs={[p for _, p in sust_syncs]}")

        # Verify legacy `zmx tail` still promotes after 30ms silent wait
        tail_proc = subprocess.Popen(
            [ZMX, "tail", "s_burst"],
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            env=env,
            start_new_session=True,
        )
        os.set_blocking(tail_proc.stdout.fileno(), False)
        time.sleep(0.12)  # past 30ms promotion threshold
        owner.send(b"TAILPING\n")
        tail_out = b""
        deadline = time.monotonic() + 3.0
        while time.monotonic() < deadline and b"TAIL_STILL_WORKS" not in tail_out:
            owner.pump(0.02)
            try:
                chunk = os.read(tail_proc.stdout.fileno(), 65536)
                if chunk:
                    tail_out += chunk
            except BlockingIOError:
                time.sleep(0.02)
        check("legacy `zmx tail` still receives output after silent promotion",
              b"TAIL_STILL_WORKS" in tail_out, repr(tail_out))
    finally:
        if tail_proc:
            tail_proc.terminate()
            try:
                tail_proc.wait(timeout=3)
            except subprocess.TimeoutExpired:
                tail_proc.kill()
        if fc:
            fc.close()
        owner.close()
        wait_for(lambda: not stat(env, "s_burst"), 3.0)


def main():
    with tempfile.TemporaryDirectory(prefix="zmx-sync-stability-") as tmpdir:
        env = make_env(tmpdir)
        test_reply_filtering(env)
        test_idempotent_claim(env)
        test_preinit_isolation_and_stat(env)
        test_burst_coalescing_and_tail(env)

    print()
    if FAILURES:
        print(f"FAILED: {len(FAILURES)} check(s): {FAILURES}")
        return 1
    print("ALL SYNC STABILITY CHECKS PASSED")
    return 0


if __name__ == "__main__":
    sys.exit(main())
