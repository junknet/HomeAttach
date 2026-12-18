const history_pages = @import("history_pages.zig");
const upgrade_handoff = @import("upgrade_handoff.zig");
const upgrade_journal = @import("upgrade_journal.zig");
const upgrades = @import("upgrade_session.zig").Controller(Daemon, Cfg, Client, daemonLoop, ghostty_version);
const std = @import("std");
const posix = std.posix;
const build_options = @import("build_options");
const ghostty_vt = @import("ghostty-vt");
const ipc = @import("ipc.zig");
const log = @import("log.zig");
const completions = @import("completions.zig");
const util = @import("util.zig");
const cross = @import("cross.zig");
const socket = @import("socket.zig");

pub const version = build_options.version;
pub const ghostty_version = build_options.ghostty_version;

var log_system = log.LogSystem{};

pub const std_options: std.Options = .{
    .logFn = zmxLogFn,
    .log_level = .debug,
};

fn zmxLogFn(
    comptime level: std.log.Level,
    comptime scope: @Type(.enum_literal),
    comptime format: []const u8,
    args: anytype,
) void {
    log_system.log(level, scope, format, args);
}

/// Self-pipe woken by signal handlers. std.posix.poll loops on .INTR internally
/// (PollError has no Interrupted member), so a signal that lands during poll()
/// never surfaces; the handler writes a byte here and poll() wakes on POLLIN.
var sig_pipe: [2]posix.fd_t = .{ -1, -1 };

// https://github.com/ziglang/zig/blob/738d2be9d6b6ef3ff3559130c05159ef53336224/lib/std/posix.zig#L3505
const O_NONBLOCK: usize = 1 << @bitOffsetOf(posix.O, "NONBLOCK");

const SessionMatch = struct {
    name: []const u8,
    is_prefix: bool,

    fn matches(self: SessionMatch, session_name: []const u8) bool {
        if (self.is_prefix) return std.mem.startsWith(u8, session_name, self.name);
        return std.mem.eql(u8, session_name, self.name);
    }
};

fn parseSessionArg(alloc: std.mem.Allocator, raw: []const u8) !SessionMatch {
    if (raw.len > 0 and raw[raw.len - 1] == '*') {
        const name = try socket.getSeshName(alloc, raw[0 .. raw.len - 1]);
        return .{ .name = name, .is_prefix = true };
    }
    const name = try socket.getSeshName(alloc, raw);
    return .{ .name = name, .is_prefix = false };
}

fn openSignalPipe() !void {
    sig_pipe = try posix.pipe2(.{ .CLOEXEC = true, .NONBLOCK = true });
}

fn drainSignalPipe() void {
    var b: [16]u8 = undefined;
    while (true) {
        const n = posix.read(sig_pipe[0], &b) catch return;
        if (n == 0) return;
    }
}

pub fn main() !void {
    // use c_allocator to avoid "reached unreachable code" panic in DebugAllocator when forking
    const alloc = std.heap.c_allocator;

    // Every subcommand may write to a Unix-domain socket; a peer that
    // disappears between probe and send would otherwise kill us before
    // write() can return BrokenPipe. Inherited across fork, so this also
    // covers the daemon.
    ignoreSigpipe();

    var args = try std.process.argsWithAllocator(alloc);
    defer args.deinit();
    _ = args.skip(); // skip program name

    const requested_command = args.next();
    if (requested_command != null and std.mem.eql(u8, requested_command.?, "__restore-upgrade-v1")) {
        const checkpoint = try std.fmt.parseInt(i32, args.next() orelse return error.CheckpointRequired, 10);
        const incoming = try std.fmt.parseInt(i32, args.next() orelse return error.HandshakeRequired, 10);
        const outgoing = try std.fmt.parseInt(i32, args.next() orelse return error.HandshakeRequired, 10);
        upgrades.restore(checkpoint, incoming, outgoing) catch |failure| {
            std.log.err("upgrade candidate rejected: {s}", .{@errorName(failure)});
            posix.exit(1);
        };
        return;
    }

    var cfg = try Cfg.init(alloc);
    defer cfg.deinit(alloc);

    const log_path = try std.fs.path.join(alloc, &.{ cfg.log_dir, "zmx.log" });
    defer alloc.free(log_path);
    try log_system.init(alloc, log_path, cfg.log_mode);
    defer log_system.deinit();

    const cmd = requested_command orelse {
        return list(&cfg, false);
    };

    if (std.mem.eql(u8, cmd, "version") or std.mem.eql(u8, cmd, "v") or std.mem.eql(u8, cmd, "-v") or std.mem.eql(u8, cmd, "--version")) {
        return printVersion(&cfg);
    } else if (std.mem.eql(u8, cmd, "help") or std.mem.eql(u8, cmd, "h") or std.mem.eql(u8, cmd, "-h")) {
        return help();
    } else if (std.mem.eql(u8, cmd, "list") or std.mem.eql(u8, cmd, "l") or std.mem.eql(u8, cmd, "ls")) {
        var short = false;
        if (args.next()) |arg| {
            if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
                return help();
            }
            short = std.mem.eql(u8, arg, "--short");
        }
        return list(&cfg, short);
    } else if (std.mem.eql(u8, cmd, "completions") or std.mem.eql(u8, cmd, "c")) {
        const arg = args.next() orelse return;
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            return help();
        }
        const shell = completions.Shell.fromString(arg) orelse return;
        return printCompletions(shell);
    } else if (std.mem.eql(u8, cmd, "detach") or std.mem.eql(u8, cmd, "d")) {
        return detachAll(&cfg);
    } else if (std.mem.eql(u8, cmd, "history") or std.mem.eql(u8, cmd, "hi")) {
        var session_name: ?[]const u8 = null;
        var format: util.HistoryFormat = .plain;
        while (args.next()) |arg| {
            if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
                return help();
            } else if (std.mem.eql(u8, arg, "--vt")) {
                format = .vt;
            } else if (std.mem.eql(u8, arg, "--html")) {
                format = .html;
            } else if (session_name == null) {
                session_name = arg;
            }
        }
        const sesh_env = socket.getSeshNameFromEnv();
        const sesh = try socket.getSeshName(alloc, session_name orelse sesh_env);
        defer alloc.free(sesh);
        return history(&cfg, sesh, format);
    } else if (std.mem.eql(u8, cmd, "history-page")) {
        const session = args.next() orelse return error.SessionRequired;
        const anchor = args.next() orelse return error.AnchorRequired;
        const before = args.next() orelse return error.CursorRequired;
        const limit = args.next() orelse return error.LimitRequired;
        return historyPage(&cfg, session, .{
            .anchor = try std.fmt.parseInt(u64, anchor, 10),
            .before = try std.fmt.parseInt(u64, before, 10),
            .limit = try std.fmt.parseInt(u32, limit, 10),
        });
    } else if (std.mem.eql(u8, cmd, "upgrade")) {
        const session = args.next() orelse return error.SessionRequired;
        const executable = args.next() orelse return error.ExecutableRequired;
        if (args.next() != null) return error.UnexpectedArgument;
        return requestUpgrade(&cfg, session, executable);
    } else if (std.mem.eql(u8, cmd, "attach") or std.mem.eql(u8, cmd, "a")) {
        // Flags must precede the session name; everything after the name is
        // the command to run inside a newly created session.
        //   --bind    tie the session lifetime to its owner clients: when the
        //             last owner (non-mirror) client disconnects, the daemon
        //             SIGHUPs the child and exits (HomeAttach "view-bound").
        //   --mirror  attach as a mirror: receive output and type, but never
        //             own the pty size and never answer terminal queries.
        //   --resume <epoch>:<offset>
        //             mirror only: continue the stream from [offset] if the
        //             daemon still holds it, instead of being handed the
        //             session's whole picture again.
        //   --tail <rows>
        //             mirror only: cap the scrollback a snapshot carries.
        //   --framed  mirror only: emit length-prefixed binary frames on stdout
        //             and enable server-side burst coalescing (.SyncFrame).
        var bind_lifetime = false;
        var mirror = false;
        var history_enabled = false;
        var framed = false;
        var resume_req: ?ipc.ResumeInit = null;
        var tail_rows: u32 = 0;
        var session_name: []const u8 = "";
        while (args.next()) |arg| {
            if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
                return help();
            } else if (std.mem.eql(u8, arg, "--bind")) {
                bind_lifetime = true;
            } else if (std.mem.eql(u8, arg, "--mirror")) {
                mirror = true;
            } else if (std.mem.eql(u8, arg, "--history-pages")) {
                history_enabled = true;
            } else if (std.mem.eql(u8, arg, "--framed")) {
                framed = true;
                mirror = true;
            } else if (std.mem.eql(u8, arg, "--resume")) {
                const spec = args.next() orelse return error.ResumeSpecRequired;
                const sep = std.mem.indexOfScalar(u8, spec, ':') orelse return error.ResumeSpecRequired;
                resume_req = .{
                    .rows = 0,
                    .cols = 0,
                    .epoch = try std.fmt.parseInt(u64, spec[0..sep], 10),
                    .offset = try std.fmt.parseInt(u64, spec[sep + 1 ..], 10),
                };
            } else if (std.mem.eql(u8, arg, "--tail")) {
                const rows = args.next() orelse return error.TailRowsRequired;
                tail_rows = try std.fmt.parseInt(u32, rows, 10);
            } else {
                session_name = arg;
                break;
            }
        }
        // A cold mirror still wants the cap; carry it on an empty resume request.
        if (mirror and (tail_rows > 0 or history_enabled or framed) and resume_req == null) {
            resume_req = .{ .rows = 0, .cols = 0 };
        }
        if (resume_req) |*req| {
            req.tail_rows = if (history_enabled and tail_rows == 0) 200 else tail_rows;
            if (framed) req.flags |= ipc.RESUME_FLAG_COALESCE_SYNC;
        }

        var command_args: std.ArrayList([]const u8) = .empty;
        defer command_args.deinit(alloc);
        while (args.next()) |arg| {
            try command_args.append(alloc, arg);
        }

        const clients = try std.ArrayList(*Client).initCapacity(alloc, 10);
        var command: ?[][]const u8 = null;
        if (command_args.items.len > 0) {
            command = command_args.items;
        }

        var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
        const cwd = std.posix.getcwd(&cwd_buf) catch "";

        const sesh = try socket.getSeshName(alloc, session_name);
        defer alloc.free(sesh);
        var daemon = Daemon{
            .running = true,
            .cfg = &cfg,
            .alloc = alloc,
            .clients = clients,
            .session_name = sesh,
            .socket_path = undefined,
            .pid = undefined,
            .command = command,
            .cwd = cwd,
            .created_at = @intCast(std.time.timestamp()),
            .leader_client_fd = null,
            .view_bound = bind_lifetime,
        };
        daemon.socket_path = socket.getSocketPath(alloc, cfg.socket_dir, sesh) catch |err| switch (err) {
            error.NameTooLong => return socket.printSessionNameTooLong(sesh, cfg.socket_dir),
            error.OutOfMemory => return err,
        };
        std.log.info("socket path={s}", .{daemon.socket_path});
        return attach(&daemon, mirror, if (mirror) resume_req else null, history_enabled, framed);
    } else if (std.mem.eql(u8, cmd, "run") or std.mem.eql(u8, cmd, "r")) {
        const session_name = args.next() orelse "";
        if (std.mem.eql(u8, session_name, "--help") or std.mem.eql(u8, session_name, "-h")) {
            return help();
        }

        var cmd_args_raw: std.ArrayList([]const u8) = .empty;
        defer cmd_args_raw.deinit(alloc);
        var detached = false;
        while (args.next()) |arg| {
            if (std.mem.startsWith(u8, arg, "-d")) {
                detached = true;
                continue;
            }
            try cmd_args_raw.append(alloc, arg);
        }
        const clients = try std.ArrayList(*Client).initCapacity(alloc, 10);

        var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
        const cwd = std.posix.getcwd(&cwd_buf) catch "";

        const sesh = try socket.getSeshName(alloc, session_name);
        defer alloc.free(sesh);
        var daemon = Daemon{
            .running = true,
            .cfg = &cfg,
            .alloc = alloc,
            .clients = clients,
            .session_name = sesh,
            .socket_path = undefined,
            .pid = undefined,
            .command = null,
            .cwd = cwd,
            .created_at = @intCast(std.time.timestamp()),
            .is_task_mode = true,
            .leader_client_fd = null,
        };
        daemon.socket_path = socket.getSocketPath(alloc, cfg.socket_dir, sesh) catch |err| switch (err) {
            error.NameTooLong => return socket.printSessionNameTooLong(sesh, cfg.socket_dir),
            error.OutOfMemory => return err,
        };
        std.log.info("socket path={s}", .{daemon.socket_path});
        return run(&daemon, detached, cmd_args_raw.items);
    } else if (std.mem.eql(u8, cmd, "send") or std.mem.eql(u8, cmd, "s")) {
        const session_name = args.next() orelse "";
        if (std.mem.eql(u8, session_name, "--help") or std.mem.eql(u8, session_name, "-h")) {
            return help();
        }
        if (session_name.len == 0) return error.SessionNameRequired;

        var text_parts: std.ArrayList([]const u8) = .empty;
        defer text_parts.deinit(alloc);
        while (args.next()) |arg| {
            try text_parts.append(alloc, arg);
        }

        const sesh = try socket.getSeshName(alloc, session_name);
        defer alloc.free(sesh);
        const socket_path = socket.getSocketPath(alloc, cfg.socket_dir, sesh) catch |err| switch (err) {
            error.NameTooLong => return socket.printSessionNameTooLong(sesh, cfg.socket_dir),
            error.OutOfMemory => return err,
        };
        return send(&cfg, sesh, socket_path, text_parts.items, .Input);
    } else if (std.mem.eql(u8, cmd, "print") or std.mem.eql(u8, cmd, "p")) {
        const session_name = args.next() orelse "";
        if (std.mem.eql(u8, session_name, "--help") or std.mem.eql(u8, session_name, "-h")) {
            return help();
        }
        if (session_name.len == 0) return error.SessionNameRequired;

        var text_parts: std.ArrayList([]const u8) = .empty;
        defer text_parts.deinit(alloc);
        while (args.next()) |arg| {
            try text_parts.append(alloc, arg);
        }

        const sesh = try socket.getSeshName(alloc, session_name);
        defer alloc.free(sesh);
        const socket_path = socket.getSocketPath(alloc, cfg.socket_dir, sesh) catch |err| switch (err) {
            error.NameTooLong => return socket.printSessionNameTooLong(sesh, cfg.socket_dir),
            error.OutOfMemory => return err,
        };
        return send(&cfg, sesh, socket_path, text_parts.items, .Output);
    } else if (std.mem.eql(u8, cmd, "kill") or std.mem.eql(u8, cmd, "k")) {
        var stderr_buffer: [1024]u8 = undefined;
        var stderr_writer = std.fs.File.stderr().writer(&stderr_buffer);
        const stderr = &stderr_writer.interface;

        var matchers: std.ArrayList(SessionMatch) = .empty;
        defer {
            for (matchers.items) |m| {
                alloc.free(m.name);
            }
            matchers.deinit(alloc);
        }
        var force = false;
        while (args.next()) |session_name| {
            if (std.mem.eql(u8, session_name, "--help") or std.mem.eql(u8, session_name, "-h")) {
                return help();
            }
            if (std.mem.eql(u8, session_name, "--force")) {
                force = true;
                continue;
            }
            const m = try parseSessionArg(alloc, session_name);
            try matchers.append(alloc, m);
        }
        if (matchers.items.len == 0) {
            return error.SessionNameRequired;
        }
        var sessions = try util.get_session_entries(alloc, cfg.socket_dir);
        defer {
            for (sessions.items) |session| {
                session.deinit(alloc);
            }
            sessions.deinit(alloc);
        }

        for (sessions.items) |session| {
            for (matchers.items) |m| {
                if (!m.matches(session.name)) {
                    continue;
                }

                kill(&cfg, session.name, force) catch |err| {
                    try stderr.print(
                        "failed to kill session={s}: {s}\n",
                        .{ session.name, @errorName(err) },
                    );
                    try stderr.flush();
                };
                break;
            }
        }
    } else if (std.mem.eql(u8, cmd, "wait") or std.mem.eql(u8, cmd, "w")) {
        var matchers: std.ArrayList(SessionMatch) = .empty;
        defer {
            for (matchers.items) |m| {
                alloc.free(m.name);
            }
            matchers.deinit(alloc);
        }
        while (args.next()) |session_name| {
            if (std.mem.eql(u8, session_name, "--help") or std.mem.eql(u8, session_name, "-h")) {
                return help();
            }
            const m = try parseSessionArg(alloc, session_name);
            try matchers.append(alloc, m);
        }
        if (matchers.items.len == 0) {
            return error.SessionNameRequired;
        }
        return wait(&cfg, matchers);
    } else if (std.mem.eql(u8, cmd, "tail") or std.mem.eql(u8, cmd, "t")) {
        var matchers: std.ArrayList(SessionMatch) = .empty;
        defer {
            for (matchers.items) |m| {
                alloc.free(m.name);
            }
            matchers.deinit(alloc);
        }
        while (args.next()) |session_name| {
            if (std.mem.eql(u8, session_name, "--help") or std.mem.eql(u8, session_name, "-h")) {
                return help();
            }
            const m = try parseSessionArg(alloc, session_name);
            try matchers.append(alloc, m);
        }
        if (matchers.items.len == 0) {
            return error.SessionNameRequired;
        }

        // Resolve matchers against session list to get actual session names.
        var resolved_names: std.ArrayList([]const u8) = .empty;
        defer {
            for (resolved_names.items) |name| {
                alloc.free(name);
            }
            resolved_names.deinit(alloc);
        }

        var any_prefix = false;
        for (matchers.items) |m| {
            if (m.is_prefix) {
                any_prefix = true;
                break;
            }
        }

        if (any_prefix) {
            var sessions = try util.get_session_entries(alloc, cfg.socket_dir);
            defer {
                for (sessions.items) |session| {
                    session.deinit(alloc);
                }
                sessions.deinit(alloc);
            }
            for (sessions.items) |session| {
                for (matchers.items) |m| {
                    if (m.matches(session.name)) {
                        try resolved_names.append(alloc, try alloc.dupe(u8, session.name));
                        break;
                    }
                }
            }
        }
        // Add exact-match names directly.
        for (matchers.items) |m| {
            if (!m.is_prefix) {
                try resolved_names.append(alloc, try alloc.dupe(u8, m.name));
            }
        }

        var client_socket_fds = try std.ArrayList(i32).initCapacity(alloc, resolved_names.items.len);
        defer {
            for (client_socket_fds.items) |client_fd| {
                posix.close(client_fd);
            }
            client_socket_fds.deinit(alloc);
        }

        for (resolved_names.items) |session_name| {
            const socket_path = socket.getSocketPath(alloc, cfg.socket_dir, session_name) catch |err| switch (err) {
                error.NameTooLong => return socket.printSessionNameTooLong(session_name, cfg.socket_dir),
                error.OutOfMemory => return err,
            };
            const client_sock = try socket.sessionConnect(socket_path);
            try client_socket_fds.append(alloc, client_sock);
        }
        _ = try tail(client_socket_fds, false, false);
    } else if (std.mem.eql(u8, cmd, "write") or std.mem.eql(u8, cmd, "wr")) {
        const session_name = args.next() orelse "";
        if (std.mem.eql(u8, session_name, "--help") or std.mem.eql(u8, session_name, "-h")) {
            return help();
        }
        if (session_name.len == 0) return error.SessionNameRequired;
        const file_path = args.next() orelse "";
        if (std.mem.eql(u8, file_path, "--help") or std.mem.eql(u8, file_path, "-h")) {
            return help();
        }
        if (file_path.len == 0) return error.FilePathRequired;

        var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
        const cwd = std.posix.getcwd(&cwd_buf) catch "";
        const clients = try std.ArrayList(*Client).initCapacity(alloc, 10);
        const sesh = try socket.getSeshName(alloc, session_name);
        defer alloc.free(sesh);
        var daemon = Daemon{
            .running = true,
            .cfg = &cfg,
            .alloc = alloc,
            .clients = clients,
            .session_name = sesh,
            .socket_path = undefined,
            .pid = undefined,
            .command = null,
            .cwd = cwd,
            .created_at = @intCast(std.time.timestamp()),
            .is_task_mode = true,
            .leader_client_fd = null,
        };
        daemon.socket_path = socket.getSocketPath(alloc, cfg.socket_dir, sesh) catch |err| switch (err) {
            error.NameTooLong => return socket.printSessionNameTooLong(sesh, cfg.socket_dir),
            error.OutOfMemory => return err,
        };
        std.log.info("socket path={s}", .{daemon.socket_path});
        try writeFile(&daemon, file_path);
    } else if (std.mem.eql(u8, cmd, "claim")) {
        // zmx claim <session> <cols> <rows>: external focus grant. The pty
        // takes the given size and no client owns it until an owner types.
        const session_name = args.next() orelse return error.SessionNameRequired;
        if (std.mem.eql(u8, session_name, "--help") or std.mem.eql(u8, session_name, "-h")) {
            return help();
        }
        const cols_arg = args.next() orelse return error.SizeRequired;
        const rows_arg = args.next() orelse return error.SizeRequired;
        const size = ipc.Resize{
            .cols = try std.fmt.parseInt(u16, cols_arg, 10),
            .rows = try std.fmt.parseInt(u16, rows_arg, 10),
        };
        if (size.cols == 0 or size.rows == 0) return error.SizeRequired;
        return controlMessage(alloc, &cfg, session_name, .Claim, std.mem.asBytes(&size));
    } else if (std.mem.eql(u8, cmd, "release")) {
        // zmx release <session>: hand the pty size back to the first
        // attached owner client (the PC view).
        const session_name = args.next() orelse return error.SessionNameRequired;
        if (std.mem.eql(u8, session_name, "--help") or std.mem.eql(u8, session_name, "-h")) {
            return help();
        }
        return controlMessage(alloc, &cfg, session_name, .Release, "");
    } else if (std.mem.eql(u8, cmd, "stat")) {
        // zmx stat [session]: one "key=value ..." line for shell scripts, or
        // one line per live session when no name is given.
        const session_name = args.next() orelse return statAll(alloc, &cfg);
        if (std.mem.eql(u8, session_name, "--help") or std.mem.eql(u8, session_name, "-h")) {
            return help();
        }
        return stat(alloc, &cfg, session_name);
    } else {
        return help();
    }
}

/// Fire-and-forget control message to a session daemon over a short-lived
/// socket connection (used by `zmx claim`/`zmx release`). Data written to a
/// unix stream socket is delivered even after we close our end.
fn controlMessage(
    alloc: std.mem.Allocator,
    cfg: *Cfg,
    session_name: []const u8,
    tag: ipc.Tag,
    payload: []const u8,
) !void {
    const socket_path = socket.getSocketPath(alloc, cfg.socket_dir, session_name) catch |err| switch (err) {
        error.NameTooLong => return socket.printSessionNameTooLong(session_name, cfg.socket_dir),
        error.OutOfMemory => return err,
    };
    defer alloc.free(socket_path);
    const fd = ipc.connectSession(socket_path) catch |err| {
        std.log.err("session unresponsive: {s}", .{@errorName(err)});
        return err;
    };
    defer posix.close(fd);
    ipc.send(fd, tag, payload) catch |err| switch (err) {
        error.BrokenPipe, error.ConnectionResetByPeer => return,
        else => return err,
    };
}

/// One session daemon's status line, owned by the caller. Silent on failure:
/// [statAll] walks sessions that may die between listing and asking.
fn statLine(alloc: std.mem.Allocator, cfg: *Cfg, session_name: []const u8) ![]u8 {
    const socket_path = try socket.getSocketPath(alloc, cfg.socket_dir, session_name);
    defer alloc.free(socket_path);
    const fd = try ipc.connectSession(socket_path);
    defer posix.close(fd);
    try ipc.send(fd, .Stat, "");

    var sb = try ipc.SocketBuffer.init(alloc);
    defer sb.deinit();

    const deadline = std.time.milliTimestamp() + 1000;
    while (true) {
        const remaining = deadline - std.time.milliTimestamp();
        if (remaining <= 0) return error.Timeout;

        var poll_fds = [_]posix.pollfd{.{ .fd = fd, .events = posix.POLL.IN, .revents = 0 }};
        if (try posix.poll(&poll_fds, @intCast(remaining)) == 0) return error.Timeout;

        const n = try sb.read(fd);
        if (n == 0) return error.ConnectionClosed;
        while (sb.next()) |msg| {
            if (msg.header.tag == .Stat) return alloc.dupe(u8, msg.payload);
        }
    }
}

/// Query a session daemon for its status line and print it to stdout.
fn stat(alloc: std.mem.Allocator, cfg: *Cfg, session_name: []const u8) !void {
    const line = statLine(alloc, cfg, session_name) catch |err| switch (err) {
        error.NameTooLong => return socket.printSessionNameTooLong(session_name, cfg.socket_dir),
        else => {
            std.log.err("session unresponsive: {s}", .{@errorName(err)});
            return err;
        },
    };
    defer alloc.free(line);
    var buf: [512]u8 = undefined;
    var stdout = std.fs.File.stdout().writer(&buf);
    try stdout.interface.print("{s}", .{line});
    try stdout.interface.flush();
}

/// Every live session's status line, `name=` first.
///
/// HomeAttach's phone-side activity feed polls this a few times a second to
/// tell which sessions are producing output. Spawning `zmx stat` once per
/// session is what makes that poll cost real money — the session count
/// multiplies the process count — so the walk happens inside one process, and
/// a session that dies between the listing and the question is skipped rather
/// than failing the batch.
fn statAll(alloc: std.mem.Allocator, cfg: *Cfg) !void {
    var dir = std.fs.openDirAbsolute(cfg.socket_dir, .{ .iterate = true }) catch return;
    defer dir.close();

    var buf: [4096]u8 = undefined;
    var stdout = std.fs.File.stdout().writer(&buf);
    var iter = dir.iterate();
    while (try iter.next()) |entry| {
        const exists = socket.sessionExists(dir, entry.name) catch continue;
        if (!exists) continue;
        const line = statLine(alloc, cfg, entry.name) catch continue;
        defer alloc.free(line);
        try stdout.interface.print("name={s} {s}", .{ entry.name, line });
    }
    try stdout.interface.flush();
}

/// Client represents each terminal that has connected to a session.
///
/// Multiple Clients can connect to a single session.
const Client = struct {
    alloc: std.mem.Allocator,
    socket_fd: i32,
    has_pending_output: bool = false,
    /// Sent .Init or .InitMirror - a real attached terminal, as opposed to a
    /// short-lived control connection (list/stat/claim/release probes).
    did_init: bool = false,
    /// Mirror clients receive output and may type, but never own the pty
    /// size, never become leader, and never answer terminal queries.
    is_mirror: bool = false,
    /// Only clients that subscribed to terminal output (attach/run/legacy tail)
    /// receive .Output broadcasts; short-lived control probes never do.
    subscribed_output: bool = false,
    saw_first_msg: bool = false,
    connected_at_ms: i64 = 0,
    coalesce_sync: bool = false,
    coalesce_history: bool = false,
    coalesce_tail_rows: u32 = 200,
    coalescing: bool = false,
    coalesce_dirty: bool = false,
    last_sync_ms: i64 = 0,
    post_resize_until_ms: i64 = 0,
    post_resize_bytes: usize = 0,
    read_buf: ipc.SocketBuffer,
    write_buf: std.ArrayList(u8),

    pub fn deinit(self: *Client) void {
        posix.close(self.socket_fd);
        self.read_buf.deinit();
        self.write_buf.deinit(self.alloc);
    }
};

/// Cfg is zmx's configuration container.
///
/// The purpose of this container is to hold anything that can be modified by the user.
const Cfg = struct {
    socket_dir: []const u8,
    log_dir: []const u8,
    max_scrollback: usize = 10_000_000,
    dir_mode: u32 = 0o750,
    log_mode: u32 = 0o640,

    pub fn init(alloc: std.mem.Allocator) !Cfg {
        const socket_dir = try socketDir(alloc);
        const log_dir = try std.fmt.allocPrint(alloc, "{s}/logs", .{socket_dir});
        errdefer alloc.free(log_dir);

        const dir_mode = if (std.posix.getenv("ZMX_DIR_MODE")) |m|
            std.fmt.parseInt(u32, m, 8) catch 0o750
        else
            0o750;

        const log_mode = if (std.posix.getenv("ZMX_LOG_MODE")) |m|
            std.fmt.parseInt(u32, m, 8) catch 0o640
        else
            0o640;

        var cfg = Cfg{
            .socket_dir = socket_dir,
            .log_dir = log_dir,
            .dir_mode = dir_mode,
            .log_mode = log_mode,
        };

        try cfg.mkdir();

        return cfg;
    }

    fn socketDir(alloc: std.mem.Allocator) ![]const u8 {
        const tmpdir = std.mem.trimRight(u8, posix.getenv("TMPDIR") orelse "/tmp", "/");
        const uid = posix.getuid();

        const socket_dir: []const u8 = if (posix.getenv("ZMX_DIR")) |zmxdir|
            try alloc.dupe(u8, zmxdir)
        else if (posix.getenv("XDG_RUNTIME_DIR")) |xdg_runtime|
            try std.fmt.allocPrint(alloc, "{s}/zmx", .{xdg_runtime})
        else
            try std.fmt.allocPrint(alloc, "{s}/zmx-{d}", .{ tmpdir, uid });
        errdefer alloc.free(socket_dir);

        return socket_dir;
    }

    pub fn deinit(self: *Cfg, alloc: std.mem.Allocator) void {
        if (self.socket_dir.len > 0) alloc.free(self.socket_dir);
        if (self.log_dir.len > 0) alloc.free(self.log_dir);
    }

    pub fn mkdir(self: *Cfg) !void {
        posix.mkdirat(posix.AT.FDCWD, self.socket_dir, @intCast(self.dir_mode)) catch |err| switch (err) {
            error.PathAlreadyExists => {},
            else => return err,
        };

        posix.mkdirat(posix.AT.FDCWD, self.log_dir, @intCast(self.dir_mode)) catch |err| switch (err) {
            error.PathAlreadyExists => {},
            else => return err,
        };
    }
};

test "Cfg.init uses default modes when env vars are not set" {
    const alloc = std.testing.allocator;

    // Ensure they are not set
    _ = cross.c.unsetenv("ZMX_DIR_MODE");
    _ = cross.c.unsetenv("ZMX_LOG_MODE");

    var cfg = try Cfg.init(alloc);
    defer cfg.deinit(alloc);

    try std.testing.expectEqual(@as(u32, 0o750), cfg.dir_mode);
    try std.testing.expectEqual(@as(u32, 0o640), cfg.log_mode);
}

test "Cfg.init uses custom modes from env vars" {
    const alloc = std.testing.allocator;

    // Set custom octal values
    _ = cross.c.setenv("ZMX_DIR_MODE", "770", 1);
    _ = cross.c.setenv("ZMX_LOG_MODE", "660", 1);
    defer {
        _ = cross.c.unsetenv("ZMX_DIR_MODE");
        _ = cross.c.unsetenv("ZMX_LOG_MODE");
    }

    var cfg = try Cfg.init(alloc);
    defer cfg.deinit(alloc);

    try std.testing.expectEqual(@as(u32, 0o770), cfg.dir_mode);
    try std.testing.expectEqual(@as(u32, 0o660), cfg.log_mode);
}

/// Transient daemon-side burst/resize tracking for mirror coalescing.
/// Excluded from hot-upgrade checkpoint metadata (reinitialized on restore).
const SyncRuntime = struct {
    last_resize_ms: i64 = 0,
    bytes_since_resize: usize = 0,
    last_pty_output_ms: i64 = 0,
    burst_window_start_ms: i64 = 0,
    burst_window_bytes: usize = 0,
};

/// Daemon is responsible for managing a zmx session.
///
/// It holds all the state for a running session.  Instead of a single daemon for all sessions, we
/// create a daemon for every session.  This has some benefits. The ipc communication between
/// session clients and the daemon doesn't need to be tagged with the session name.  If a daemon
/// crashes for one session won't crash all the other sessions.
///
/// Conceptually it's also much simpler to reason about.
const Daemon = struct {
    cfg: *Cfg,
    alloc: std.mem.Allocator,
    clients: std.ArrayList(*Client),
    // This control which client is the leader.  The leader controls terminal state and
    // cols/rows of session.
    leader_client_fd: ?i32,
    session_name: []const u8,
    socket_path: []const u8,
    running: bool,
    pid: i32,
    command: ?[]const []const u8 = null,
    cwd: []const u8 = "",
    has_pty_output: bool = false,
    output_sequence: u64 = 0,
    has_had_client: bool = false,
    has_terminal_client: bool = false, // true only after a real attach (.Init received)
    created_at: u64, // unix timestamp (ns)
    is_task_mode: bool = false, // flag for when session is run as a task
    task_exit_code: ?u8 = null, // null = running or n/a, set when task completes
    task_ended_at: ?u64 = null, // timestamp when task exited
    pty_fd: i32 = -1, // set by daemonLoop so handleRun can probe the foreground process
    pty_write_buf: std.ArrayList(u8) = .empty,
    // View-bound lifetime (zmx attach --bind): once an owner (non-mirror)
    // client has attached, the daemon shuts down - SIGHUPing the child -
    // when the last owner disconnects. Mirror clients don't keep it alive.
    view_bound: bool = false,
    has_had_owner: bool = false,
    // Raw broadcast stream, kept so a client that was attached before can be
    // handed exactly what it missed (HomeAttach). The terminal snapshot answers
    // "what does the screen look like now", which costs the whole scrollback
    // every time; this answers "what happened since byte N", which is the only
    // thing that lets a phone continue a session instead of reloading it.
    resume_ring: []u8 = &.{},
    resume_len: usize = 0,
    resume_head: usize = 0,
    /// Total bytes ever broadcast; equivalently, the offset of the next byte.
    output_bytes: u64 = 0,
    /// Identifies this daemon incarnation to resuming clients. Not [created_at]:
    /// that has second resolution, and a session killed and recreated inside the
    /// same second would hand a client an epoch that matches while the stream
    /// behind it is a different terminal entirely. Set once the daemon starts
    /// serving; a client holding epoch 0 has nothing to resume.
    epoch: u64 = 0,
    history_store: history_pages.Store = .{},
    upgrade_journal: ?upgrade_journal.Journal = null,
    sync_state: SyncRuntime = .{},

    /// How much raw output stays resumable. Two minutes of a chatty build at
    /// 20KB/s, or a whole day of an idle shell - past that a client is better
    /// served by a fresh picture than by replaying history it cannot use.
    pub const RESUME_RING_BYTES: usize = 2 * 1024 * 1024;

    /// Chunked so one resume cannot hand the client a single multi-megabyte
    /// message to buffer whole.
    const RESUME_CHUNK_BYTES: usize = 64 * 1024;

    const EnsureSessionResult = struct {
        created: bool,
        is_daemon: bool,
    };

    pub fn deinit(self: *Daemon) void {
        self.clients.deinit(self.alloc);
        self.pty_write_buf.deinit(self.alloc);
        if (self.resume_ring.len > 0) self.alloc.free(self.resume_ring);
        self.alloc.free(self.socket_path);
    }

    /// The oldest offset still resumable.
    fn resumeStart(self: *const Daemon) u64 {
        return self.output_bytes - self.resume_len;
    }

    /// Remember what was just broadcast. Allocation failure costs resumability,
    /// never output: a client that cannot be continued is simply handed a
    /// snapshot instead, so the ring is best-effort by design.
    fn recordOutput(self: *Daemon, data: []const u8) void {
        defer self.output_bytes +%= data.len;
        if (self.resume_ring.len == 0) {
            self.resume_ring = self.alloc.alloc(u8, RESUME_RING_BYTES) catch return;
        }
        const cap = self.resume_ring.len;
        if (data.len >= cap) {
            @memcpy(self.resume_ring, data[data.len - cap ..]);
            self.resume_len = cap;
            self.resume_head = 0;
            return;
        }
        var written: usize = 0;
        while (written < data.len) {
            const chunk = @min(cap - self.resume_head, data.len - written);
            @memcpy(self.resume_ring[self.resume_head..][0..chunk], data[written..][0..chunk]);
            self.resume_head = (self.resume_head + chunk) % cap;
            written += chunk;
        }
        self.resume_len = @min(cap, self.resume_len + data.len);
    }

    /// Whether [from, output_bytes) is still held in full.
    fn canResumeFrom(self: *const Daemon, from: u64) bool {
        return from <= self.output_bytes and from >= self.resumeStart();
    }

    /// Queues everything the client missed since [from]. Caller must have
    /// checked [canResumeFrom]; a partial range would splice a hole into the
    /// client's terminal, which is worse than starting it over.
    fn appendResume(self: *Daemon, client: *Client, from: u64) !void {
        var missing: usize = @intCast(self.output_bytes - from);
        if (missing == 0) return;
        const cap = self.resume_ring.len;
        var pos = (self.resume_head + cap - missing) % cap;
        while (missing > 0) {
            const span = @min(@min(missing, cap - pos), RESUME_CHUNK_BYTES);
            try ipc.appendMessage(self.alloc, &client.write_buf, .Output, self.resume_ring[pos..][0..span]);
            pos = (pos + span) % cap;
            missing -= span;
        }
    }

    pub fn shutdown(self: *Daemon) void {
        std.log.info("shutting down daemon session={s}", .{self.session_name});
        self.running = false;

        for (self.clients.items) |client| {
            client.deinit();
            self.alloc.destroy(client);
        }
        self.clients.clearRetainingCapacity();
    }

    pub fn closeClient(self: *Daemon, client: *Client, i: usize, shutdown_on_last: bool) bool {
        const fd = client.socket_fd;
        // leader is disconnected, remove ref and let another client claim leader on input
        if (self.leader_client_fd == client.socket_fd) {
            std.log.info(
                "unsetting leader session={s} fd={d}",
                .{ self.session_name, client.socket_fd },
            );
            self.leader_client_fd = null;
        }
        client.deinit();
        self.alloc.destroy(client);
        _ = self.clients.orderedRemove(i);
        std.log.info("client disconnected fd={d} remaining={d}", .{ fd, self.clients.items.len });
        if (self.view_bound and self.has_had_owner and self.countOwners() == 0) {
            std.log.info(
                "view-bound: last owner left, ending session={s}",
                .{self.session_name},
            );
            self.shutdown();
            return true;
        }
        if (shutdown_on_last and self.clients.items.len == 0) {
            self.shutdown();
            return true;
        }
        return false;
    }

    /// Attached non-mirror clients - the "views" a view-bound session's
    /// lifetime follows.
    fn countOwners(self: *Daemon) usize {
        var owners: usize = 0;
        for (self.clients.items) |q| {
            if (q.did_init and !q.is_mirror) owners += 1;
        }
        return owners;
    }

    fn setLeader(self: *Daemon, client: *Client) !void {
        std.log.info("setting new leader client_fd={d}", .{client.socket_fd});
        self.leader_client_fd = client.socket_fd;
        // Send a resize message to the client so it can send us back their window size
        // so we can resize the pty and ghostty state.
        try ipc.appendMessage(self.alloc, &client.write_buf, .Resize, "");
        client.has_pending_output = true;
    }

    /// Runs in the forked child. Either execs or returns an error (caller
    /// must exit on error -- returning would fall through to parent code).
    fn execChild(self: *Daemon) !noreturn {
        const alloc = std.heap.c_allocator;

        // main() set SIGPIPE to SIG_IGN, which (unlike handlers) survives
        // exec. Restore the default so the shell and its children behave
        // normally (e.g. `yes | head` should exit 141 via SIGPIPE).
        const dfl: posix.Sigaction = .{
            .handler = .{ .handler = posix.SIG.DFL },
            .mask = posix.sigemptyset(),
            .flags = 0,
        };
        posix.sigaction(posix.SIG.PIPE, &dfl, null);

        const session_env = try std.fmt.allocPrintSentinel(
            alloc,
            "ZMX_SESSION={s}",
            .{self.session_name},
            0,
        );
        _ = cross.c.putenv(session_env.ptr);

        if (self.command) |cmd_args| {
            const argv = try alloc.allocSentinel(?[*:0]const u8, cmd_args.len, null);
            for (cmd_args, 0..) |arg, i| {
                argv[i] = try alloc.dupeZ(u8, arg);
            }
            const err = std.posix.execvpeZ(argv[0].?, argv.ptr, std.c.environ);
            std.log.err("execvpe failed: cmd={s} err={s}", .{ cmd_args[0], @errorName(err) });
            std.posix.exit(1);
        }

        const shell: [:0]const u8 = if (self.is_task_mode) "bash" else util.detectShell();
        // Use "-shellname" as argv[0] to signal login shell (traditional method)
        const login_shell = try std.fmt.allocPrintSentinel(
            alloc,
            "-{s}",
            .{std.fs.path.basename(shell)},
            0,
        );
        const argv = [_:null]?[*:0]const u8{ login_shell, null };
        const err = std.posix.execvpeZ(shell, &argv, std.c.environ);
        std.log.err("execvpe failed: shell={s} err={s}", .{ shell, @errorName(err) });
        std.posix.exit(1);
    }

    /// spawnPty runs forkpty() and executes the shell or shell command the user provides.
    fn spawnPty(self: *Daemon) !c_int {
        const size = ipc.getTerminalSize(posix.STDOUT_FILENO);
        var ws: cross.c.struct_winsize = .{
            .ws_row = size.rows,
            .ws_col = size.cols,
            .ws_xpixel = size.xpixel,
            .ws_ypixel = size.ypixel,
        };

        var master_fd: c_int = undefined;
        const pid = cross.forkpty(&master_fd, null, null, &ws);
        if (pid < 0) {
            return error.ForkPtyFailed;
        }

        if (pid == 0) { // child pid code path
            // In the forked child, ANY error must exit rather than propagate:
            // a returned error falls through to the parent code path below,
            // running a second daemon on the same socket (or worse, hitting
            // errdefers that delete the parent's socket file).
            execChild(self) catch |err| {
                std.log.err("child setup failed: {s}", .{@errorName(err)});
                std.posix.exit(1);
            };
            unreachable; // execChild either execs or exits, never returns ok
        }
        // master pid code path
        self.pid = pid;
        std.log.info("pty spawned session={s} pid={d}", .{ self.session_name, pid });

        // make pty non-blocking
        const flags = try posix.fcntl(master_fd, posix.F.GETFL, 0);
        _ = try posix.fcntl(master_fd, posix.F.SETFL, flags | O_NONBLOCK);
        return master_fd;
    }

    /// ensureSession "upserts" a session by checking if the unix socket exists already.
    /// If not it creates one and spawns the daemon.
    fn ensureSession(self: *Daemon) !EnsureSessionResult {
        var dir = try std.fs.openDirAbsolute(self.cfg.socket_dir, .{});
        defer dir.close();

        const exists = try socket.sessionExists(dir, self.session_name);
        var should_create = !exists;

        if (exists) {
            if (ipc.connectSession(self.socket_path)) |fd| {
                posix.close(fd);
                if (self.command != null) {
                    std.log.warn(
                        "session already exists, ignoring command session={s}",
                        .{self.session_name},
                    );
                }
            } else |err| switch (err) {
                // Daemon is definitively gone: safe to replace.
                error.ConnectionRefused => {
                    socket.cleanupStaleSocket(dir, self.session_name);
                    should_create = true;
                },
                // Connect failed for an unusual reason. The check is only to
                // decide create-vs-attach; the socket file exists, so proceed
                // to attach rather than fail or orphan.
                else => {
                    std.log.warn(
                        "connect failed ({s}), proceeding to attach session={s}",
                        .{ @errorName(err), self.session_name },
                    );
                },
            }
        }

        if (should_create) {
            std.log.info("creating session={s}", .{self.session_name});
            const server_sock_fd = try socket.createSocket(self.socket_path);

            // creates the daemon
            const pid = try posix.fork();
            if (pid == 0) { // child (daemon)
                // becomes the session leader and detaches process from its controlling terminal
                _ = try posix.setsid();

                log_system.deinit();

                // Redirect stdin/stdout/stderr to /dev/null. The daemon
                // communicates via its unix socket, not stdio. Without
                // this, any pipe on FDs 0-2 (e.g. from bats' `run`
                // keyword) stays open for the daemon's lifetime, causing
                // the caller to hang waiting for EOF.
                {
                    const devnull = std.posix.open(
                        "/dev/null",
                        .{ .ACCMODE = .RDWR },
                        0,
                    ) catch |err| {
                        std.log.warn("failed to open /dev/null: {s}", .{@errorName(err)});
                        return err;
                    };
                    inline for (.{ posix.STDIN_FILENO, posix.STDOUT_FILENO, posix.STDERR_FILENO }) |fd| {
                        _ = posix.dup2(devnull, fd) catch |err| {
                            std.log.warn("dup2 /dev/null -> {d}: {s}", .{ fd, @errorName(err) });
                            return err;
                        };
                    }
                    if (devnull > 2) posix.close(devnull);
                }

                // Close file descriptors inherited from the parent that the
                // daemon doesn't need. This prevents test harnesses (like
                // bats) from hanging -- they wait for their internal FDs (3+)
                // to close before exiting.
                //
                // Must run BEFORE log_system.init() otherwise the new log
                // FD gets closed, and spawnPty() reuses that FD number for
                // the PTY master, causing log writes to leak into the terminal.
                //
                // Skip server_sock_fd (needed for IPC) and dir.fd (needed to
                // delete the socket file on shutdown).
                {
                    const dir_fd = @as(i32, @intCast(dir.fd));
                    var fd: i32 = 3;
                    while (fd < 64) : (fd += 1) {
                        if (fd == server_sock_fd or fd == dir_fd) continue;
                        _ = std.c.close(fd);
                    }
                }

                const session_log_name = try std.fmt.allocPrint(
                    self.alloc,
                    "{s}.log",
                    .{self.session_name},
                );
                defer self.alloc.free(session_log_name);
                const session_log_path = try std.fs.path.join(
                    self.alloc,
                    &.{ self.cfg.log_dir, session_log_name },
                );
                defer self.alloc.free(session_log_path);
                try log_system.init(self.alloc, session_log_path, self.cfg.log_mode);

                // If spawnPty fails, clean up here. Once it succeeds,
                // the inner block's defer takes ownership of cleanup to
                // avoid double-closing server_sock_fd on daemonLoop error.
                const pty_fd = self.spawnPty() catch |err| {
                    posix.close(server_sock_fd);
                    dir.deleteFile(self.session_name) catch {};
                    return err;
                };

                defer {
                    self.handleKill();
                    self.deinit();
                    posix.close(pty_fd);
                    _ = posix.waitpid(self.pid, 0);
                    posix.close(server_sock_fd);
                    std.log.info("deleting socket file session={s}", .{self.session_name});
                    dir.deleteFile(self.session_name) catch |err| {
                        std.log.warn("failed to delete socket file err={s}", .{@errorName(err)});
                    };
                }

                try daemonLoop(self, server_sock_fd, pty_fd, null);
                return .{ .created = true, .is_daemon = true };
            }
            posix.close(server_sock_fd);
            // The attaching process does not wait for session daemons.
            const reap_children: posix.Sigaction = .{
                .handler = .{ .handler = posix.SIG.IGN },
                .mask = posix.sigemptyset(),
                .flags = 0,
            };
            posix.sigaction(posix.SIG.CHLD, &reap_children, null);
            std.Thread.sleep(10 * std.time.ns_per_ms);
            return .{ .created = true, .is_daemon = false };
        }

        return .{ .created = false, .is_daemon = false };
    }

    const PTY_WRITE_BUF_MAX = 256 * 1024;

    /// Queue bytes for the PTY's stdin. Flushed by daemonLoop on POLLOUT.
    /// Drops the payload if the buffer is over cap -- same failure mode as
    /// the old direct-write ptyWrite (drop on EAGAIN), just at a 64x higher
    /// threshold. Capping avoids OOM when the shell stops reading; dropping
    /// new (not old) bytes avoids tearing a partially-accepted sequence.
    fn queuePtyInput(self: *Daemon, data: []const u8) void {
        if (data.len == 0) return;
        if (self.pty_write_buf.items.len + data.len > PTY_WRITE_BUF_MAX) {
            std.log.warn(
                "pty input dropped {d} bytes (buffer full, shell not reading)",
                .{data.len},
            );
            return;
        }
        std.log.debug("buffering pty input data={x}", .{data});
        self.pty_write_buf.appendSlice(self.alloc, data) catch |err| {
            std.log.warn(
                "pty input dropped {d} bytes: {s}",
                .{ data.len, @errorName(err) },
            );
        };
    }

    pub fn handleInput(self: *Daemon, client: *Client, payload: []const u8) !void {
        std.log.debug("buffering pty input data={x}", .{payload});
        // Mirrors may type but never claim leadership, and their terminal's
        // auto-replies (cursor/DA reports) are dropped - the leader's
        // terminal already answers the child's queries, and a second reply
        // would corrupt the child's input stream.
        if (client.is_mirror) {
            if (!util.isTerminalReply(payload)) self.queuePtyInput(payload);
            return;
        }

        // client is leader, send entire payload (ansi escape codes + text)
        if (self.leader_client_fd == client.socket_fd) {
            self.queuePtyInput(payload);
            return;
        }

        // check if leader needs to be updated by detecting any user input
        if (util.isUserInput(payload)) {
            try self.setLeader(client);
            self.queuePtyInput(payload);
        }
    }

    pub fn handleSwitch(self: *Daemon, session_name: []const u8) !void {
        for (self.clients.items) |client| {
            if (self.leader_client_fd == client.socket_fd) {
                ipc.appendMessage(
                    self.alloc,
                    &client.write_buf,
                    .Switch,
                    session_name,
                ) catch |err| {
                    std.log.warn(
                        "failed to buffer terminal state for client err={s}",
                        .{@errorName(err)},
                    );
                };
                client.has_pending_output = true;
                return;
            }
        }
        return error.NoLeaderFound;
    }

    /// Queues the picture a client with nothing needs: the daemon's tracked
    /// terminal state, serialized.
    ///
    /// Serialized BEFORE any resize, to capture the correct cursor position -
    /// resizing triggers reflow which can move the cursor, and the shell's
    /// SIGWINCH-driven redraw runs after this. Only on re-attach
    /// ([has_had_client]), never on the first one, so it cannot interfere with
    /// shell initialization (DA1 queries and friends).
    ///
    /// [tail_rows] caps the scrollback it carries; 0 means everything the
    /// daemon holds, which for a long-lived session is megabytes.
    fn appendSnapshot(
        self: *Daemon,
        client: *Client,
        term: *ghostty_vt.Terminal,
        tail_rows: u32,
    ) void {
        const snapshot = self.buildSnapshot(term, tail_rows) orelse return;
        defer self.alloc.free(snapshot);
        self.appendBytes(client, snapshot);
    }

    /// The terminal picture as bytes, owned by the caller, or null when there is
    /// nothing to send. Separate from sending it because a resuming client is
    /// told how many bytes are coming before they arrive.
    fn buildSnapshot(
        self: *Daemon,
        term: *ghostty_vt.Terminal,
        tail_rows: u32,
    ) ?[]const u8 {
        if (!(self.has_pty_output and self.has_had_client)) return null;
        const cursor = &term.screens.active.cursor;
        std.log.debug(
            "cursor before serialize: x={d} y={d} pending_wrap={}",
            .{ cursor.x, cursor.y, cursor.pending_wrap },
        );
        const term_output = util.serializeTerminalState(self.alloc, term, tail_rows) orelse return null;
        std.log.debug("serialize terminal state tail_rows={d}", .{tail_rows});
        // Rewrite OSC 133;A to include redraw=0 so the outer terminal does not
        // clear prompt lines on resize (issue #111).
        const restore_data = util.rewritePromptRedraw(self.alloc, term_output) orelse return term_output;
        self.alloc.free(term_output);
        return restore_data;
    }

    fn buildViewportSnapshot(
        self: *Daemon,
        term: *ghostty_vt.Terminal,
    ) ?[]const u8 {
        if (!self.has_pty_output) return null;
        const term_output = util.serializeTerminalViewport(self.alloc, term) orelse return null;
        const restore_data = util.rewritePromptRedraw(self.alloc, term_output) orelse return term_output;
        self.alloc.free(term_output);
        return restore_data;
    }

    fn noteResize(self: *Daemon) void {
        const now_ms = std.time.milliTimestamp();
        self.sync_state.last_resize_ms = now_ms;
        self.sync_state.bytes_since_resize = 0;
        for (self.clients.items) |c| {
            if (c.coalesce_sync) {
                c.post_resize_until_ms = now_ms + 600;
                c.post_resize_bytes = 0;
            }
        }
    }

    fn appendBytes(self: *Daemon, client: *Client, data: []const u8) void {
        ipc.appendMessage(self.alloc, &client.write_buf, .Output, data) catch |err| {
            std.log.warn("failed to buffer terminal state for client err={s}", .{@errorName(err)});
            return;
        };
        client.has_pending_output = true;
    }

    /// A mirror that already holds this session's earlier output.
    ///
    /// Continues its stream when the ring still has everything it missed, and
    /// starts its picture over otherwise. That is the whole difference between
    /// reopening the app costing a few kilobytes and costing the session's
    /// entire scrollback, every session, every time.
    pub fn handleInitResume(
        self: *Daemon,
        client: *Client,
        term: *ghostty_vt.Terminal,
        payload: []const u8,
        history_enabled: bool,
    ) !void {
        if (payload.len != @sizeOf(ipc.ResumeInit)) return;
        const req = std.mem.bytesToValue(ipc.ResumeInit, payload);

        client.did_init = true;
        client.is_mirror = true;
        client.subscribed_output = true;
        client.coalescing = false;
        client.coalesce_dirty = false;
        if ((req.flags & ipc.RESUME_FLAG_COALESCE_SYNC) != 0) {
            client.coalesce_sync = true;
            client.coalesce_history = history_enabled;
            client.coalesce_tail_rows = if (req.tail_rows > 0) req.tail_rows else 200;
            const now_ms = std.time.milliTimestamp();
            if (self.sync_state.last_resize_ms > 0 and now_ms - self.sync_state.last_resize_ms < 600) {
                client.post_resize_until_ms = now_ms + 600;
                client.post_resize_bytes = 0;
            }
        }

        // A client is added to the broadcast list when it connects, which is one
        // or more loop iterations before its init arrives - so output produced in
        // that window is already queued for it. Everything that follows accounts
        // for those bytes: a snapshot is a picture taken after them, and a resume
        // replays from a cursor that precedes them. Leaving them queued would
        // print them ahead of a snapshot that then clears the screen (the line
        // vanishes) or ahead of a replay that repeats them.
        client.write_buf.clearRetainingCapacity();

        const continued = req.epoch != 0 and req.epoch == self.epoch and
            self.has_pty_output and
            self.canResumeFrom(req.offset);

        // Built before the status is sent, because the status has to say how
        // many bytes are coming - see [ipc.ResumeStatus.replay_bytes].
        const snapshot: ?[]const u8 = if (continued)
            null
        else
            self.buildSnapshot(term, req.tail_rows);
        defer if (snapshot) |data| self.alloc.free(data);

        const replay_bytes: u64 = if (continued)
            self.output_bytes - req.offset
        else if (snapshot) |data| data.len else 0;

        // Status first: it says whether the bytes that follow continue the
        // client's screen or replace it, so it has to arrive before them.
        const status = ipc.ResumeStatus{
            .mode = if (continued) ipc.RESUME_CONTINUED else ipc.RESUME_SNAPSHOT,
            .epoch = self.epoch,
            .offset = self.output_bytes,
            .replay_bytes = replay_bytes,
        };
        if (history_enabled) {
            const metadata = if (!continued and snapshot != null)
                try self.history_store.capture(term, req.tail_rows)
            else
                history_pages.Metadata{ .columns = term.cols };
            const paged_status = ipc.PagedResumeStatus{ .status = status, .history = metadata };
            try ipc.appendMessage(self.alloc, &client.write_buf, .PagedResumeInfo, std.mem.asBytes(&paged_status));
        } else {
            try ipc.appendMessage(self.alloc, &client.write_buf, .ResumeInfo, std.mem.asBytes(&status));
        }
        client.has_pending_output = true;

        if (continued) {
            std.log.info(
                "mirror resumed session={s} from={d} to={d}",
                .{ self.session_name, req.offset, self.output_bytes },
            );
            try self.appendResume(client, req.offset);
        } else {
            std.log.info(
                "mirror snapshot session={s} asked={d} held=[{d},{d}] bytes={d}",
                .{ self.session_name, req.offset, self.resumeStart(), self.output_bytes, replay_bytes },
            );
            if (snapshot) |data| self.appendBytes(client, data);
        }
    }

    pub fn handleInit(
        self: *Daemon,
        client: *Client,
        pty_fd: i32,
        term: *ghostty_vt.Terminal,
        payload: []const u8,
        mirror: bool,
    ) !void {
        if (payload.len != @sizeOf(ipc.Resize)) return;

        self.appendSnapshot(client, term, 0);

        client.did_init = true;
        if (mirror) {
            // Mirrors get the state snapshot above and the live stream, but
            // never leadership, never resize the pty, and don't count as a
            // "real" terminal client for query-answering purposes.
            client.is_mirror = true;
            return;
        }
        self.has_had_owner = true;

        // no leader is set so set one
        if (self.leader_client_fd == null) {
            try self.setLeader(client);
        }

        // only resize if leader
        if (self.leader_client_fd == client.socket_fd) {
            const resize = std.mem.bytesToValue(ipc.Resize, payload);
            var ws: cross.c.struct_winsize = .{
                .ws_row = resize.rows,
                .ws_col = resize.cols,
                .ws_xpixel = resize.xpixel,
                .ws_ypixel = resize.ypixel,
            };
            _ = cross.c.ioctl(pty_fd, cross.c.TIOCSWINSZ, &ws);
            // Disable prompt_redraw before resize. The daemon's internal terminal
            // would otherwise clear prompt lines expecting the shell to redraw them,
            // but the shell's redraw goes to the PTY (forwarded to clients), not to
            // this daemon terminal. The clearing corrupts the daemon's snapshot state.
            const saved_prompt_redraw = term.flags.shell_redraws_prompt;
            term.flags.shell_redraws_prompt = .false;
            defer term.flags.shell_redraws_prompt = saved_prompt_redraw;
            self.history_store.clear();
            try term.resize(self.alloc, resize.cols, resize.rows);
            if (self.upgrade_journal) |*journal| journal.recordResize(resize.cols, resize.rows);

            // Mark that we've had a client init, so subsequent clients get terminal state
            self.has_had_client = true;
            self.has_terminal_client = true;

            std.log.debug("init resize rows={d} cols={d}", .{ resize.rows, resize.cols });
        }
    }

    pub fn handleResize(
        self: *Daemon,
        client: *Client,
        pty_fd: i32,
        term: *ghostty_vt.Terminal,
        payload: []const u8,
    ) !void {
        if (payload.len != @sizeOf(ipc.Resize)) return;
        // A mirror's local window size is its own rendering concern; it must
        // never resize the pty nor grab a vacant leadership.
        if (client.is_mirror) return;
        if (self.leader_client_fd == null) {
            try self.setLeader(client);
        }
        // only leader can resize
        if (self.leader_client_fd != client.socket_fd) return;

        const resize = std.mem.bytesToValue(ipc.Resize, payload);
        if (resize.cols == 0 or resize.rows == 0) return;

        const current = ipc.getTerminalSize(pty_fd);
        if (current.cols == resize.cols and current.rows == resize.rows and
            term.cols == resize.cols and term.rows == resize.rows)
        {
            std.log.debug("resize unchanged rows={d} cols={d}", .{ resize.rows, resize.cols });
            return;
        }

        var ws: cross.c.struct_winsize = .{
            .ws_row = resize.rows,
            .ws_col = resize.cols,
            .ws_xpixel = resize.xpixel,
            .ws_ypixel = resize.ypixel,
        };
        _ = cross.c.ioctl(pty_fd, cross.c.TIOCSWINSZ, &ws);
        // Disable prompt_redraw before resize (same rationale as handleInit).
        const saved_prompt_redraw = term.flags.shell_redraws_prompt;
        term.flags.shell_redraws_prompt = .false;
        defer term.flags.shell_redraws_prompt = saved_prompt_redraw;
        self.history_store.clear();
        try term.resize(self.alloc, resize.cols, resize.rows);
        if (self.upgrade_journal) |*journal| journal.recordResize(resize.cols, resize.rows);
        self.noteResize();
        std.log.debug("resize rows={d} cols={d}", .{ resize.rows, resize.cols });
    }

    pub fn handleDetach(self: *Daemon, client: *Client, i: usize) void {
        std.log.info("client detach session={s} fd={d}", .{ self.session_name, client.socket_fd });
        _ = self.closeClient(client, i, false);
    }

    pub fn handleDetachAll(self: *Daemon) void {
        std.log.info("detach all clients={d}", .{self.clients.items.len});
        for (self.clients.items) |client_to_close| {
            client_to_close.deinit();
            self.alloc.destroy(client_to_close);
        }
        self.clients.clearRetainingCapacity();
        // Detaching every client removes every owner: a view-bound session
        // has no view left to live for.
        if (self.view_bound and self.has_had_owner) self.running = false;
    }

    /// External focus grant (`zmx claim <session> <cols> <rows>`): resize
    /// the pty to the given size and leave leadership vacant. The size
    /// change SIGWINCHes the child, so full-screen TUIs repaint at the new
    /// size. The next owner that types claims leadership (and its size)
    /// back automatically.
    pub fn handleClaim(
        self: *Daemon,
        pty_fd: i32,
        term: *ghostty_vt.Terminal,
        payload: []const u8,
    ) !void {
        if (payload.len != @sizeOf(ipc.Resize)) return;
        self.leader_client_fd = null;
        const resize = std.mem.bytesToValue(ipc.Resize, payload);
        if (resize.cols == 0 or resize.rows == 0) return;

        const current = ipc.getTerminalSize(pty_fd);
        if (current.cols == resize.cols and current.rows == resize.rows and
            term.cols == resize.cols and term.rows == resize.rows)
        {
            std.log.debug("external claim unchanged rows={d} cols={d}", .{ resize.rows, resize.cols });
            return;
        }

        var ws: cross.c.struct_winsize = .{
            .ws_row = resize.rows,
            .ws_col = resize.cols,
            .ws_xpixel = resize.xpixel,
            .ws_ypixel = resize.ypixel,
        };
        _ = cross.c.ioctl(pty_fd, cross.c.TIOCSWINSZ, &ws);
        // Disable prompt_redraw before resize (same rationale as handleInit).
        const saved_prompt_redraw = term.flags.shell_redraws_prompt;
        term.flags.shell_redraws_prompt = .false;
        defer term.flags.shell_redraws_prompt = saved_prompt_redraw;
        self.history_store.clear();
        try term.resize(self.alloc, resize.cols, resize.rows);
        if (self.upgrade_journal) |*journal| journal.recordResize(resize.cols, resize.rows);
        self.noteResize();
        std.log.info("external claim rows={d} cols={d}", .{ resize.rows, resize.cols });
    }

    /// `zmx release <session>`: hand the pty size back to the first attached
    /// owner client. setLeader asks that client for its window size; the
    /// reply lands in handleResize which resizes the pty.
    pub fn handleRelease(self: *Daemon) !void {
        self.leader_client_fd = null;
        for (self.clients.items) |q| {
            if (q.did_init and !q.is_mirror) {
                std.log.info("release: returning size to fd={d}", .{q.socket_fd});
                try self.setLeader(q);
                return;
            }
        }
        std.log.info("release: no owner attached to return size to", .{});
    }

    pub fn handleHistoryPage(self: *Daemon, client: *Client, payload: []const u8) !void {
        if (client.did_init or payload.len != @sizeOf(history_pages.Request)) return;
        const request = std.mem.bytesToValue(history_pages.Request, payload);
        client.write_buf.clearRetainingCapacity();
        const response = try self.history_store.respond(self.alloc, request);
        defer self.alloc.free(response);
        try ipc.appendMessage(self.alloc, &client.write_buf, .HistoryPage, response);
        client.has_pending_output = true;
    }

    /// `zmx stat <session>`: one shell-parseable status line.
    pub fn handleStat(self: *Daemon, client: *Client, pty_fd: i32) !void {
        var owners: usize = 0;
        var mirrors: usize = 0;
        for (self.clients.items) |q| {
            if (!q.did_init) continue;
            if (q.is_mirror) mirrors += 1 else owners += 1;
        }
        const size = ipc.getTerminalSize(pty_fd);
        var buf: [512]u8 = undefined;
        const line = try std.fmt.bufPrint(
            &buf,
            "pid={d} cols={d} rows={d} owners={d} mirrors={d} bound={d} output_seq={d}" ++
                " epoch={d} stream_start={d} stream_end={d} history_pages=1 hot_upgrade=1 daemon_pid={d} upgrade_ready={d} sync_frames=1\n",
            .{
                self.pid,
                size.cols,
                size.rows,
                owners,
                mirrors,
                @intFromBool(self.view_bound),
                self.output_sequence,
                // What a resuming client needs to know before it asks: which
                // daemon these offsets belong to, and the window still held.
                self.epoch,
                self.resumeStart(),
                self.output_bytes,
                cross.c.getpid(),
                @intFromBool(self.upgrade_journal != null and self.upgrade_journal.?.available),
            },
        );
        try ipc.appendMessage(self.alloc, &client.write_buf, .Stat, line);
        client.has_pending_output = true;
    }

    pub fn handleKill(self: *Daemon) void {
        std.log.info("kill received session={s}", .{self.session_name});
        self.shutdown();
        // gracefully shutdown shell processes, shells tend to ignore SIGTERM so we send SIGHUP
        // instead
        //   https://www.gnu.org/software/bash/manual/html_node/Signals.html
        // negative pid means kill process and children
        std.log.info("sending SIGHUP session={s} pid={d}", .{ self.session_name, self.pid });
        posix.kill(-self.pid, posix.SIG.HUP) catch |err| {
            std.log.warn("failed to send SIGHUP to pty child err={s}", .{@errorName(err)});
        };
        std.Thread.sleep(500 * std.time.ns_per_ms);
        posix.kill(-self.pid, posix.SIG.KILL) catch |err| {
            std.log.warn("failed to send SIGKILL to pty child err={s}", .{@errorName(err)});
        };
    }

    pub fn handleInfo(self: *Daemon, client: *Client) !void {
        // zeroes() so asBytes() doesn't ship struct padding + unused cmd/cwd
        // tail bytes (daemon stack contents) to clients.
        var info = std.mem.zeroes(ipc.Info);
        info.clients_len = self.clients.items.len - 1;
        info.pid = self.pid;
        info.created_at = self.created_at;
        info.task_ended_at = self.task_ended_at orelse 0;
        info.task_exit_code = self.task_exit_code orelse 0;

        // Build command string from args, re-quoting args that contain
        // shell-special characters so the displayed command is copy-pasteable.
        const cur_cmd = self.command;
        if (cur_cmd) |args| {
            for (args, 0..) |arg, i| {
                const quoted = if (util.shellNeedsQuoting(arg))
                    util.shellQuote(self.alloc, arg) catch null
                else
                    null;
                defer if (quoted) |q| self.alloc.free(q);
                const src = quoted orelse arg;

                const need = src.len + @as(usize, if (i > 0) 1 else 0);
                if (info.cmd_len + need > ipc.MAX_CMD_LEN) {
                    const ellipsis = "...";
                    if (info.cmd_len + ellipsis.len <= ipc.MAX_CMD_LEN) {
                        @memcpy(info.cmd[info.cmd_len..][0..ellipsis.len], ellipsis);
                        info.cmd_len += ellipsis.len;
                    }
                    break;
                }

                if (i > 0) {
                    info.cmd[info.cmd_len] = ' ';
                    info.cmd_len += 1;
                }
                @memcpy(info.cmd[info.cmd_len..][0..src.len], src);
                info.cmd_len += @intCast(src.len);
            }
        }

        info.cwd_len = @intCast(@min(self.cwd.len, ipc.MAX_CWD_LEN));
        @memcpy(info.cwd[0..info.cwd_len], self.cwd[0..info.cwd_len]);

        try ipc.appendMessage(self.alloc, &client.write_buf, .Info, std.mem.asBytes(&info));
        client.has_pending_output = true;
    }

    pub fn handleHistory(
        self: *Daemon,
        client: *Client,
        term: *ghostty_vt.Terminal,
        payload: []const u8,
    ) !void {
        const format: util.HistoryFormat = if (payload.len > 0)
            std.meta.intToEnum(util.HistoryFormat, payload[0]) catch .plain
        else
            .plain;
        if (util.serializeTerminal(self.alloc, term, format)) |output| {
            defer self.alloc.free(output);
            try ipc.appendMessage(self.alloc, &client.write_buf, .History, output);
            client.has_pending_output = true;
        } else {
            try ipc.appendMessage(self.alloc, &client.write_buf, .History, "");
            client.has_pending_output = true;
        }
    }

    pub fn handleRun(self: *Daemon, client: *Client, payload: []const u8) !void {
        // Reset task tracking so the new command's exit marker is detected.
        // Without this, a second `zmx run` on the same session is ignored
        // because task_exit_code is still set from the first run.
        self.task_exit_code = null;
        self.task_ended_at = null;
        self.is_task_mode = true;

        if (payload.len == 0) return;

        const cmd = payload;

        // Chain the exit marker with `;` on the same line. `$?` captures the
        // exit code of the command (not the `;`). The sole exception is when
        // the command contains a heredoc (`<<`), the delimiter must be alone
        // on its line, so the marker goes on the next line instead.
        const single_line_marker = "; echo ZMX_TASK_COMPLETED:$?\r";
        const heredoc_marker = "\r\necho ZMX_TASK_COMPLETED:$?\r";
        const uses_heredoc = std.mem.indexOf(u8, cmd, "<<") != null;

        if (cmd.len > 0 and cmd[cmd.len - 1] == '\r') {
            self.queuePtyInput(cmd[0 .. cmd.len - 1]);
        } else {
            self.queuePtyInput(cmd);
        }
        self.queuePtyInput(if (uses_heredoc) heredoc_marker else single_line_marker);

        try ipc.appendMessage(self.alloc, &client.write_buf, .Ack, "");
        client.has_pending_output = true;
        self.has_had_client = true;
        std.log.debug("run command len={d}", .{payload.len});
    }

    pub fn handleOutput(self: *Daemon, payload: []const u8, vt_stream: anytype) !void {
        if (self.upgrade_journal) |*journal| journal.recordOutput(payload);
        vt_stream.nextSlice(payload);
        self.has_pty_output = true;
        for (self.clients.items) |client| {
            if (!client.subscribed_output) continue;
            if (client.coalesce_sync and client.coalescing) {
                client.coalesce_dirty = true;
                self.sync_state.last_pty_output_ms = std.time.milliTimestamp();
                continue;
            }
            try ipc.appendMessage(self.alloc, &client.write_buf, .Output, payload);
            client.has_pending_output = true;
        }
        if (self.clients.items.len > 0) {
            posix.kill(self.pid, posix.SIG.WINCH) catch |err| {
                std.log.warn("failed to send SIGWINCH err={s}", .{@errorName(err)});
            };
        }
    }

    pub fn handleWrite(self: *Daemon, client: *Client, payload: []const u8) !void {
        // Wire format: [u32 path len][path bytes][file content]
        if (payload.len < @sizeOf(u32)) return error.InvalidPayload;
        const path_len = std.mem.bytesToValue(u32, payload[0..@sizeOf(u32)]);
        if (payload.len < @sizeOf(u32) + path_len) return error.InvalidPayload;
        const file_path = payload[@sizeOf(u32)..][0..path_len];
        const file_content = payload[@sizeOf(u32) + path_len ..];

        // Inject file creation through the PTY so it works over SSH.
        // Base64-encode content and pipe through printf | base64 -d > file.
        // Chunk large files to stay under command-line length limits.
        // 48000 is divisible by 3 (clean base64 boundaries) and encodes
        // to ~64KB, well under typical ARG_MAX.
        const chunk_size = 48000;
        var offset: usize = 0;
        var is_first = true;

        while (offset < file_content.len or is_first) {
            const end = @min(offset + chunk_size, file_content.len);
            const chunk = file_content[offset..end];

            const encoded_len = std.base64.standard.Encoder.calcSize(chunk.len);
            const encoded = try self.alloc.alloc(u8, encoded_len);
            defer self.alloc.free(encoded);
            _ = std.base64.standard.Encoder.encode(encoded, chunk);

            self.queuePtyInput("printf '%s' '");
            self.queuePtyInput(encoded);
            if (is_first) {
                self.queuePtyInput("' | base64 -d > '");
            } else {
                self.queuePtyInput("' | base64 -d >> '");
            }
            self.queuePtyInput(file_path);
            self.queuePtyInput("'");
            self.queuePtyInput("\r");

            offset = end;
            is_first = false;
        }

        try ipc.appendMessage(self.alloc, &client.write_buf, .Ack, "");
        client.has_pending_output = true;
        self.has_had_client = true;
        std.log.debug(
            "write command len={d} file_path={s}",
            .{ file_content.len, file_path },
        );
    }
};

fn printVersion(cfg: *Cfg) !void {
    var buf: [256]u8 = undefined;
    var w = std.fs.File.stdout().writer(&buf);
    try w.interface.print(
        "zmx\t\t{s}\nghostty_vt\t{s}\nsocket_dir\t{s}\nlog_dir\t\t{s}\n",
        .{ version, ghostty_version, cfg.socket_dir, cfg.log_dir },
    );
    try w.interface.flush();
}

fn printCompletions(shell: completions.Shell) !void {
    const script = shell.getCompletionScript();
    var buf: [8192]u8 = undefined;
    var w = std.fs.File.stdout().writer(&buf);
    try w.interface.print("{s}\n", .{script});
    try w.interface.flush();
}

fn help() !void {
    const help_text =
        \\zmx - session persistence for terminal processes
        \\
        \\Usage: zmx <command> [args...]
        \\
        \\Commands:
        \\  [a]ttach [--bind] [--mirror] <name> [command...]
        \\                                           Attach to session, creating if needed
        \\                                           --bind: session dies with its last owner client
        \\                                           --mirror: view/type without owning the pty size
        \\                                           --history-pages: provide history cursor (mirror only)
        \\                                           --framed: framed stdout + burst coalescing (mirror only)
        \\  history-page <name> <anchor> <before> <limit>  Fetch older physical rows as JSON
        \\  upgrade <name> <absolute-binary>         Replace daemon while preserving session processes
        \\  claim <name> <cols> <rows>               Resize the pty externally (focus grant)
        \\  release <name>                           Return the pty size to the first owner client
        \\  stat <name>                              Print one key=value status line
        \\  [r]un <name> [-d] [command...]           Send command without attaching
        \\  [s]end <name> <text...>                  Send raw input to session PTY
        \\  [p]rint <name> <text...>                 Inject text into session display
        \\  [wr]ite <name> <file_path>               Write stdin to file_path through the session
        \\  [d]etach                                 Detach all clients (ctrl+\\ for current client)
        \\  [l]ist|ls [--short]                      List active sessions
        \\  [k]ill <name>... [--force]               Kill session and all attached clients
        \\  [hi]story <name> [--vt|--html]           Output session scrollback
        \\  [w]ait <name>...                         Wait for session tasks to complete
        \\  [t]ail <name>...                         Follow session output
        \\  [c]ompletions <shell>                    Shell completions (bash, zsh, fish, nu)
        \\  [v]ersion                                Show version and metadata (socket dir, log dir)
        \\  [h]elp                                   Show this help
        \\
        \\Attach:
        \\  This will spawn a login $SHELL with a PTY.  You can provide a
        \\  command instead of creating a shell.
        \\
        \\  Examples:
        \\    zmx attach dev
        \\    zmx attach dev vim
        \\
        \\History:
        \\  This should generally be used with `tail` to print the last lines
        \\  of the session's scrollback history.
        \\
        \\  Examples:
        \\    zmx history <session> | tail -100
        \\
        \\Run:
        \\  Commands run inside a PTY using bash
        \\  Commands are passed as-is: do not wrap in quotes.
        \\  Commands run sequentially: do not send multiple in parallel.
        \\  Stdin is redirected from /dev/null to prevent interactive programs
        \\  (pagers, editors, prompts) from blocking. Use `zmx send` for
        \\  commands that need user input, or pipe data directly:
        \\    echo "data" | zmx run dev cat
        \\
        \\  `-d` will detach from the calling terminal. Use `wait` to track
        \\  its status.
        \\
        \\  Examples:
        \\    zmx run dev ls
        \\    zmx run dev zig build
        \\    zmx run dev grep -r TODO src
        \\    zmx run dev git log --oneline          # pager won't block
        \\    echo "hello" | zmx run dev cat         # piped stdin still works
        \\
        \\    # heredoc
        \\    printf "cat << 'EOF'\r\nHello $USER\r\nToday is $(date).\r\nEOF" | zmx run dev
        \\
        \\    # non-blocking
        \\    zmx run dev -d sleep 10
        \\    zmx wait dev
        \\
        \\Send:
        \\  Sends raw text to the session's PTY input (fire-and-forget).
        \\  Unlike `run`, no completion marker is appended and no exit code
        \\  is tracked.  Useful for TUI applications, interactive prompts,
        \\  or any program that reads stdin directly.
        \\
        \\  Text is sent byte-for-byte with no automatic carriage return.
        \\  Append \r yourself when you want the shell to execute a command.
        \\
        \\  Text can also be piped via stdin:
        \\    printf 'ls -la\r' | zmx send dev
        \\
        \\  Examples:
        \\    printf 'echo hello\r' | zmx send dev
        \\    zmx send dev $(printf '\x03')
        \\    zmx send dev /compact
        \\
        \\Print:
        \\  Injects text directly into the session display and scrollback.
        \\  Never touches the PTY input -- the shell sees nothing.
        \\  Caller is responsible for newlines (\\r\\n).
        \\
        \\  Examples:
        \\    printf '\\r\\nhello\\r\\n' | zmx print dev
        \\    zmx print dev "$(printf '\\r\\nalert\\r\\n')"
        \\
        \\Write:
        \\  Writes stdin to file_path inside the session. Works over SSH.
        \\  file_path can be absolute or relative to the session shell's cwd.
        \\  Requires base64 and printf in the remote environment.
        \\  Large files are chunked automatically (~48KB per chunk).
        \\  File path must not contain single quotes.
        \\
        \\  Examples:
        \\    echo "hello" | zmx write dev /tmp/hello.txt
        \\    cat main.zig | zmx write dev src/main.zig
        \\
        \\Wait:
        \\  Used with a detached run task to track its status.  Multiple
        \\  sessions can be provided.
        \\
        \\  Examples:
        \\    zmx run -d dev sleep 10
        \\    zmx wait dev
        \\    zmx wait dev other
        \\
        \\Environment variables:
        \\  SHELL                Default shell for new sessions
        \\  ZMX_DIR              Socket directory (priority 1)
        \\  XDG_RUNTIME_DIR      Socket directory (priority 2)
        \\  TMPDIR               Socket directory (priority 3)
        \\  ZMX_SESSION          Session name (injected automatically)
        \\  ZMX_SESSION_PREFIX   Prefix added to all session names
        \\  ZMX_DIR_MODE         Sets mode for socket and log directories (octal, defaults to 0750)
        \\  ZMX_LOG_MODE         Sets mode for log files (octal, defaults to 0640)
        \\
    ;
    var buf: [8192]u8 = undefined;
    var w = std.fs.File.stdout().writer(&buf);
    try w.interface.print(help_text, .{});
    try w.interface.flush();
}

fn tail(client_socket_fds: std.ArrayList(i32), detached: bool, is_run_cmd: bool) !u8 {
    var gpa = std.heap.GeneralPurposeAllocator(.{}){};
    defer _ = gpa.deinit();
    const alloc = gpa.allocator();

    var poll_fds = try std.ArrayList(posix.pollfd).initCapacity(alloc, 4);
    defer poll_fds.deinit(alloc);

    var read_buf = try ipc.SocketBuffer.init(alloc);
    defer read_buf.deinit();

    var stdout_buf = try std.ArrayList(u8).initCapacity(alloc, 4096);
    defer stdout_buf.deinit(alloc);

    var is_first_line = true;
    var task_complete_code: ?u8 = null;

    while (true) {
        poll_fds.clearRetainingCapacity();

        // Poll socket for read
        for (client_socket_fds.items) |client_sock_fd| {
            try poll_fds.append(alloc, .{
                .fd = client_sock_fd,
                .events = posix.POLL.IN,
                .revents = 0,
            });
        }

        // Poll for write if we have pending data
        if (stdout_buf.items.len > 0) {
            try poll_fds.append(alloc, .{
                .fd = posix.STDOUT_FILENO,
                .events = posix.POLL.OUT,
                .revents = 0,
            });
        }

        _ = posix.poll(poll_fds.items, -1) catch |err| {
            if (err == error.Interrupted) continue; // EINTR from signal, loop again
            return err;
        };

        // Handle socket read (incoming Output messages from daemon)
        for (poll_fds.items) |*poll_fd| {
            if (poll_fd.revents & posix.POLL.IN != 0) {
                const n = read_buf.read(poll_fd.fd) catch |err| {
                    if (err == error.WouldBlock) continue;
                    if (err == error.ConnectionResetByPeer or err == error.BrokenPipe) {
                        return 1;
                    }
                    std.log.err("daemon read err={s}", .{@errorName(err)});
                    return err;
                };
                if (n == 0) {
                    // Server closed connection
                    return 0;
                }

                while (read_buf.next()) |msg| {
                    switch (msg.header.tag) {
                        .Ack => {
                            if (detached) {
                                _ = posix.write(posix.STDOUT_FILENO, "command sent!\n") catch |err| blk: {
                                    if (err == error.WouldBlock) break :blk 0;
                                    return err;
                                };
                                return 0;
                            }
                        },
                        .Output => {
                            if (msg.payload.len > 0) {
                                // Strip the first line (command echo) for run mode.
                                var payload = msg.payload;
                                if (!detached and is_run_cmd and is_first_line) {
                                    if (std.mem.indexOfScalar(u8, payload, '\n')) |nl| {
                                        is_first_line = false;
                                        payload = payload[nl + 1 ..];
                                    } else {
                                        is_first_line = false;
                                        payload = payload[payload.len..]; // consume entire echo line
                                    }
                                }

                                if (payload.len > 0) {
                                    // Strip ANSI escape sequences to produce plain text.
                                    // This prevents shell prompts, colors, cursor movements,
                                    // and other VT sequences from corrupting the caller's terminal.
                                    const plain = util.stripAnsi(alloc, payload) catch |err| {
                                        std.log.warn("stripAnsi failed: {s}", .{@errorName(err)});
                                        continue;
                                    };
                                    defer alloc.free(plain);
                                    if (plain.len > 0) {
                                        try stdout_buf.appendSlice(alloc, plain);
                                    }
                                }
                            }
                        },
                        .TaskComplete => {
                            task_complete_code = if (msg.payload.len > 0) msg.payload[0] else 0;
                        },
                        else => {},
                    }
                }
            }
        }

        if (stdout_buf.items.len > 0) {
            const n = posix.write(posix.STDOUT_FILENO, stdout_buf.items) catch |err| blk: {
                if (err == error.WouldBlock) break :blk 0;
                return err;
            };
            if (task_complete_code) |exit_code| {
                return exit_code;
            }
            if (n > 0) {
                try stdout_buf.replaceRange(alloc, 0, n, &[_]u8{});
            }
        }

        // Check for HUP/ERR on any socket
        for (poll_fds.items) |poll_fd| {
            if (poll_fd.revents & (posix.POLL.HUP | posix.POLL.ERR | posix.POLL.NVAL) != 0) {
                return 0;
            }
        }
    }
}

fn wait(cfg: *Cfg, matchers: std.ArrayList(SessionMatch)) !void {
    var gpa = std.heap.GeneralPurposeAllocator(.{}){};
    defer _ = gpa.deinit();
    const alloc = gpa.allocator();

    var stdout_buffer: [1024]u8 = undefined;
    var stdout_writer = std.fs.File.stdout().writer(&stdout_buffer);
    const stdout = &stdout_writer.interface;

    var stderr_buffer: [1024]u8 = undefined;
    var stderr_writer = std.fs.File.stderr().writer(&stderr_buffer);
    const stderr = &stderr_writer.interface;

    // Highest match count seen so far. Lets us distinguish "sessions haven't
    // appeared yet" (keep polling) from "sessions we were tracking
    // disappeared" (fail -- daemon crashed or was killed).
    var max_seen: i32 = 0;
    var zero_match_iters: u32 = 0;

    var agg_exit_code: u8 = 0;
    var last_print: i64 = 0;
    var prev_done: i32 = 0;
    while (true) {
        agg_exit_code = 0;
        var sessions = try util.get_session_entries(alloc, cfg.socket_dir);
        var total: i32 = 0;
        var done: i32 = 0;

        for (sessions.items) |session| {
            var found = false;
            for (matchers.items) |m| {
                if (m.matches(session.name)) {
                    found = true;
                    break;
                }
            }
            if (!found) {
                continue;
            }

            total += 1;
            if (session.is_error) {
                // Daemon unreachable (probe timed out). On Timeout the socket
                // is no longer deleted, so this session would otherwise
                // persist as task_ended_at==0 forever → infinite "still
                // waiting". Count it as done+failed so wait terminates.
                try stderr.print(
                    "[{d}] task unreachable: {s} ({s})\n",
                    .{ std.time.timestamp(), session.name, session.error_name orelse "unknown" },
                );
                try stderr.flush();
                agg_exit_code = 1;
                done += 1;
                continue;
            }
            if (session.task_ended_at == 0) {
                const now = std.time.timestamp();
                if (now - last_print >= 5) {
                    try stdout.print(
                        "[{d}] waiting task={s}\n",
                        .{ now, session.name },
                    );
                    try stdout.flush();
                    last_print = now;
                }
                continue;
            }
            if (done >= prev_done) {
                // Newly completed — print immediately
                try stdout.print(
                    "[{d}] completed task={s} exit_code={d}\n",
                    .{ session.task_ended_at.?, session.name, session.task_exit_code.? },
                );
                try stdout.flush();
            }
            if (session.task_exit_code != 0) {
                agg_exit_code = session.task_exit_code orelse 0;
            }
            done += 1;
        }

        for (sessions.items) |session| {
            session.deinit(alloc);
        }
        sessions.deinit(alloc);

        // Check disappearance BEFORE completion: if one of N sessions
        // crashed and the remaining N-1 happen to be done, total==done
        // would be a false success.
        if (total < max_seen) {
            try stderr.print(
                "error: {d} session(s) disappeared before completing\n",
                .{max_seen - total},
            );
            try stderr.flush();
            std.process.exit(1);
            return;
        }
        max_seen = total;

        if (total > 0 and total == done) {
            break;
        }

        if (max_seen == 0) {
            // `zmx run foo && zmx wait foo` is essentially sequential, so
            // matching sessions should be visible from the first poll. If
            // nothing appears after a few iterations it's almost certainly a
            // typo, not a slow start.
            zero_match_iters += 1;
            if (zero_match_iters >= 3) {
                try stderr.print("error: no matching sessions found\n", .{});
                try stderr.flush();
                std.process.exit(2);
                return;
            }
        }

        prev_done = done;
        std.Thread.sleep(1000 * std.time.ns_per_ms);
    }

    if (agg_exit_code == 0) {
        try stdout.print("task(s) completed!\n", .{});
    } else {
        try stdout.print("task(s) failed!\n", .{});
    }
    try stdout.flush();

    const sessions = try util.get_session_entries(alloc, cfg.socket_dir);
    for (sessions.items) |session| {
        var found = false;
        for (matchers.items) |m| {
            if (m.matches(session.name)) {
                found = true;
                break;
            }
        }
        if (!found) {
            continue;
        }
        if (session.task_exit_code.? > 0) {
            try stdout.print("---\n", .{});
            try stdout.print("[{d}] failed task={s} exit_status={d}\n", .{
                session.task_ended_at.?,
                session.name,
                session.task_exit_code.?,
            });

            // Fetch and print the last 20 lines of history for debugging
            const history_lines: usize = 20;
            const history_text = fetchHistory(alloc, cfg, session.name) catch null;
            if (history_text) |text| {
                defer alloc.free(text);
                try stdout.print("\nLast {d} lines of {s} history:\n", .{ history_lines, session.name });

                // Count lines and find the start of the last N lines
                var total_lines: usize = 0;
                var it = std.mem.splitScalar(u8, text, '\n');
                while (it.next()) |_| {
                    total_lines += 1;
                }

                const skip = if (total_lines > history_lines) total_lines - history_lines else 0;
                var current: usize = 0;
                it = std.mem.splitScalar(u8, text, '\n');
                while (it.next()) |line| {
                    if (current >= skip) {
                        try stdout.print("{s}\n", .{line});
                    }
                    current += 1;
                }
            }

            try stdout.print("\nSee the logs:\nzmx history {s}\nzmx attach {s}\n", .{ session.name, session.name });
            try stdout.flush();
        }
    }

    std.process.exit(agg_exit_code);
}

fn list(cfg: *Cfg, short: bool) !void {
    var gpa = std.heap.GeneralPurposeAllocator(.{}){};
    defer _ = gpa.deinit();
    const alloc = gpa.allocator();

    const current_session = socket.getSeshNameFromEnv();
    var buf: [4096]u8 = undefined;
    var stdout = std.fs.File.stdout().writer(&buf);

    var sessions = try util.get_session_entries(alloc, cfg.socket_dir);
    defer {
        for (sessions.items) |session| {
            session.deinit(alloc);
        }
        sessions.deinit(alloc);
    }

    if (sessions.items.len == 0) {
        if (short) return;
        var errbuf: [4096]u8 = undefined;
        var stderr = std.fs.File.stderr().writer(&errbuf);
        try stderr.interface.print("no sessions found in {s}\n", .{cfg.socket_dir});
        try stderr.interface.flush();
        return;
    }

    std.mem.sort(util.SessionEntry, sessions.items, {}, util.SessionEntry.lessThan);

    for (sessions.items) |session| {
        try util.writeSessionLine(&stdout.interface, session, short, current_session);
        try stdout.interface.flush();
    }
}

fn detachAll(cfg: *Cfg) !void {
    var gpa = std.heap.GeneralPurposeAllocator(.{}){};
    defer _ = gpa.deinit();
    const alloc = gpa.allocator();
    const session_name = socket.getSeshNameFromEnv();
    if (session_name.len == 0) {
        std.log.err("ZMX_SESSION env var not found: are you inside a zmx session?", .{});
        return;
    }

    var dir = try std.fs.openDirAbsolute(cfg.socket_dir, .{});
    defer dir.close();

    const socket_path = socket.getSocketPath(alloc, cfg.socket_dir, session_name) catch |err| switch (err) {
        error.NameTooLong => return socket.printSessionNameTooLong(session_name, cfg.socket_dir),
        error.OutOfMemory => return err,
    };
    defer alloc.free(socket_path);
    const fd = ipc.connectSession(socket_path) catch |err| {
        std.log.err("session unresponsive: {s}", .{@errorName(err)});
        if (err == error.ConnectionRefused) socket.cleanupStaleSocket(dir, session_name);
        return;
    };
    defer posix.close(fd);
    ipc.send(fd, .DetachAll, "") catch |err| switch (err) {
        error.BrokenPipe, error.ConnectionResetByPeer => return,
        else => return err,
    };
}

fn kill(cfg: *Cfg, session_name: []const u8, force: bool) !void {
    var gpa = std.heap.GeneralPurposeAllocator(.{}){};
    defer _ = gpa.deinit();
    const alloc = gpa.allocator();

    const socket_path = socket.getSocketPath(alloc, cfg.socket_dir, session_name) catch |err| switch (err) {
        error.NameTooLong => return socket.printSessionNameTooLong(session_name, cfg.socket_dir),
        error.OutOfMemory => return err,
    };
    defer alloc.free(socket_path);

    var dir = try std.fs.openDirAbsolute(cfg.socket_dir, .{});
    defer dir.close();

    const exists = try socket.sessionExists(dir, session_name);
    if (!exists) {
        var buf: [4096]u8 = undefined;
        var w = std.fs.File.stderr().writer(&buf);
        w.interface.print("error: session \"{s}\" does not exist\n", .{session_name}) catch {};
        w.interface.flush() catch {};
        return error.SessionNotFound;
    }
    const fd = ipc.connectSession(socket_path) catch |err| {
        std.log.err("session unresponsive: {s}", .{@errorName(err)});
        var buf: [4096]u8 = undefined;
        var w = std.fs.File.stdout().writer(&buf);
        if (force or err == error.ConnectionRefused) {
            socket.cleanupStaleSocket(dir, session_name);
            w.interface.print("cleaned up stale session {s}\n", .{session_name}) catch {};
        } else {
            w.interface.print(
                "session {s} is unresponsive ({s})\ndaemon may be busy: try again, add `--force` flag, or kill the process directly\n",
                .{ session_name, @errorName(err) },
            ) catch {};
        }
        w.interface.flush() catch {};
        return;
    };

    defer posix.close(fd);
    ipc.send(fd, .Kill, "") catch |err| switch (err) {
        error.BrokenPipe, error.ConnectionResetByPeer => return,
        else => return err,
    };

    var buf: [100]u8 = undefined;
    var w = std.fs.File.stdout().writer(&buf);
    try w.interface.print("killed session {s}\n", .{session_name});
    try w.interface.flush();
}

/// Fetch terminal history from a session socket, returning it as an allocated
/// string. Caller owns the returned memory and must free it.
fn fetchHistory(
    alloc: std.mem.Allocator,
    cfg: *Cfg,
    session_name: []const u8,
) ![]const u8 {
    const socket_path = socket.getSocketPath(alloc, cfg.socket_dir, session_name) catch |err| switch (err) {
        error.NameTooLong => {
            socket.printSessionNameTooLong(session_name, cfg.socket_dir);
            return error.NameTooLong;
        },
        error.OutOfMemory => return err,
    };
    defer alloc.free(socket_path);

    var dir = try std.fs.openDirAbsolute(cfg.socket_dir, .{});
    defer dir.close();

    const exists = try socket.sessionExists(dir, session_name);
    if (!exists) {
        return error.SessionNotFound;
    }

    const fd = ipc.connectSession(socket_path) catch |err| {
        if (err == error.ConnectionRefused) socket.cleanupStaleSocket(dir, session_name);
        return err;
    };
    defer posix.close(fd);

    const format_byte: u8 = @intFromEnum(util.HistoryFormat.plain);
    const payload = [_]u8{format_byte};
    ipc.send(fd, .History, &payload) catch |err| switch (err) {
        error.BrokenPipe, error.ConnectionResetByPeer => return error.SessionUnresponsive,
        else => return err,
    };

    var sb = try ipc.SocketBuffer.init(alloc);
    defer sb.deinit();

    var result = std.ArrayList(u8).initCapacity(alloc, 4096) catch return error.OutOfMemory;
    errdefer result.deinit(alloc);

    while (true) {
        var poll_fds = [_]posix.pollfd{.{ .fd = fd, .events = posix.POLL.IN, .revents = 0 }};
        const poll_result = posix.poll(&poll_fds, 5000) catch return error.Timeout;
        if (poll_result == 0) {
            return error.Timeout;
        }

        const n = sb.read(fd) catch return error.ReadFailed;
        if (n == 0) break;

        while (sb.next()) |msg| {
            if (msg.header.tag == .History) {
                try result.appendSlice(alloc, msg.payload);
                return result.toOwnedSlice(alloc);
            }
        }
    }

    return error.NoHistoryResponse;
}

fn requestUpgrade(configuration: *Cfg, session: []const u8, executable: []const u8) !void {
    if (!std.fs.path.isAbsolute(executable)) return error.AbsoluteExecutableRequired;
    const allocator = std.heap.c_allocator;
    const status = try statLine(allocator, configuration, session);
    defer allocator.free(status);
    if (std.mem.indexOf(u8, status, " hot_upgrade=1 ") == null) return error.UpgradeUnsupported;
    const location = try socket.getSocketPath(allocator, configuration.socket_dir, session);
    defer allocator.free(location);
    const connection = try ipc.connectSession(location);
    defer posix.close(connection);
    try ipc.send(connection, .Upgrade, executable);
    var incoming = try ipc.SocketBuffer.init(allocator);
    defer incoming.deinit();
    const deadline = std.time.milliTimestamp() + 25_000;
    while (std.time.milliTimestamp() < deadline) {
        var watching = [_]posix.pollfd{.{ .fd = connection, .events = posix.POLL.IN, .revents = 0 }};
        if (try posix.poll(&watching, 100) == 0) continue;
        if (try incoming.read(connection) == 0) return error.ConnectionClosed;
        while (incoming.next()) |message| {
            if (message.header.tag != .Upgrade) continue;
            if (!std.mem.eql(u8, message.payload, "ok\n")) {
                try std.fs.File.stderr().writeAll(message.payload);
                try std.fs.File.stderr().writeAll("\n");
                return error.UpgradeRejected;
            }
            try std.fs.File.stdout().writeAll("upgraded; session processes and connections preserved\n");
            return;
        }
    }
    return error.UpgradeTimeout;
}

fn historyPage(configuration: *Cfg, session: []const u8, request: history_pages.Request) !void {
    const allocator = std.heap.page_allocator;
    const socket_path = try socket.getSocketPath(allocator, configuration.socket_dir, session);
    defer allocator.free(socket_path);
    const connection = try ipc.connectSession(socket_path);
    defer posix.close(connection);
    try ipc.send(connection, .HistoryPage, std.mem.asBytes(&request));
    var incoming = try ipc.SocketBuffer.init(allocator);
    defer incoming.deinit();
    const deadline = std.time.milliTimestamp() + 3000;
    while (std.time.milliTimestamp() < deadline) {
        var descriptors = [_]posix.pollfd{.{ .fd = connection, .events = posix.POLL.IN, .revents = 0 }};
        if (try posix.poll(&descriptors, 100) == 0) continue;
        if (try incoming.read(connection) == 0) return error.ConnectionClosed;
        while (incoming.next()) |message| {
            if (message.header.tag == .HistoryPage) {
                try std.fs.File.stdout().writeAll(message.payload);
                return;
            }
        }
    }
    const response = try history_pages.emptyResponse(allocator, request, "unsupported");
    defer allocator.free(response);
    try std.fs.File.stdout().writeAll(response);
}

fn history(cfg: *Cfg, session_name: []const u8, format: util.HistoryFormat) !void {
    var gpa = std.heap.GeneralPurposeAllocator(.{}){};
    defer _ = gpa.deinit();
    const alloc = gpa.allocator();

    const socket_path = socket.getSocketPath(alloc, cfg.socket_dir, session_name) catch |err| switch (err) {
        error.NameTooLong => return socket.printSessionNameTooLong(session_name, cfg.socket_dir),
        error.OutOfMemory => return err,
    };
    defer alloc.free(socket_path);

    var dir = try std.fs.openDirAbsolute(cfg.socket_dir, .{});
    defer dir.close();

    const exists = try socket.sessionExists(dir, session_name);
    if (!exists) {
        var buf: [4096]u8 = undefined;
        var w = std.fs.File.stderr().writer(&buf);
        w.interface.print("error: session \"{s}\" does not exist\n", .{session_name}) catch {};
        w.interface.flush() catch {};
        return error.SessionNotFound;
    }
    const fd = ipc.connectSession(socket_path) catch |err| {
        std.log.err("session unresponsive: {s}", .{@errorName(err)});
        if (err == error.ConnectionRefused) socket.cleanupStaleSocket(dir, session_name);
        return;
    };
    defer posix.close(fd);

    const format_byte = [_]u8{@intFromEnum(format)};
    ipc.send(fd, .History, &format_byte) catch |err| switch (err) {
        error.BrokenPipe, error.ConnectionResetByPeer => return,
        else => return err,
    };

    var sb = try ipc.SocketBuffer.init(alloc);
    defer sb.deinit();

    while (true) {
        var poll_fds = [_]posix.pollfd{.{ .fd = fd, .events = posix.POLL.IN, .revents = 0 }};
        const poll_result = posix.poll(&poll_fds, 5000) catch return;
        if (poll_result == 0) {
            std.log.err("timeout waiting for history response", .{});
            return;
        }

        const n = sb.read(fd) catch return;
        if (n == 0) return;

        while (sb.next()) |msg| {
            if (msg.header.tag == .History) {
                _ = posix.write(posix.STDOUT_FILENO, msg.payload) catch return;
                return;
            }
        }
    }
}

fn switchSesh(daemon: *Daemon, current_sesh: []const u8) !void {
    // we want daemon.session_name because that's the session name the user provided during zmx attach
    // instead of the name of the session they are currently inside of.
    const next_session = daemon.session_name;

    const socket_path = socket.getSocketPath(daemon.alloc, daemon.cfg.socket_dir, current_sesh) catch |err| switch (err) {
        error.NameTooLong => return socket.printSessionNameTooLong(current_sesh, daemon.cfg.socket_dir),
        error.OutOfMemory => return err,
    };
    defer daemon.alloc.free(socket_path);

    var dir = try std.fs.openDirAbsolute(daemon.cfg.socket_dir, .{});
    defer dir.close();

    const exists = try socket.sessionExists(dir, current_sesh);
    if (!exists) {
        var buf: [4096]u8 = undefined;
        var w = std.fs.File.stderr().writer(&buf);
        w.interface.print("error: session \"{s}\" does not exist\n", .{current_sesh}) catch {};
        w.interface.flush() catch {};
        return error.SessionNotFound;
    }
    const fd = ipc.connectSession(socket_path) catch |err| {
        std.log.err("session unresponsive: {s}", .{@errorName(err)});
        if (err == error.ConnectionRefused) socket.cleanupStaleSocket(dir, current_sesh);
        return;
    };
    defer posix.close(fd);

    ipc.send(fd, .Switch, next_session) catch |err| switch (err) {
        error.BrokenPipe, error.ConnectionResetByPeer => return,
        else => return err,
    };
}

fn attach(daemon: *Daemon, mirror: bool, resume_req: ?ipc.ResumeInit, history_enabled: bool, framed: bool) !void {
    const sesh = socket.getSeshNameFromEnv();
    if (sesh.len > 0) {
        return switchSesh(daemon, sesh);
    }

    const result = try daemon.ensureSession();
    if (result.is_daemon) return;

    const client_sock = try socket.sessionConnect(daemon.socket_path);
    std.log.info("attached session={s}", .{daemon.session_name});
    //  This is typically used with tcsetattr() to modify terminal settings.
    //      - you first get the current settings with tcgetattr()
    //      - modify the desired attributes in the termios structure
    //      - then apply the changes with tcsetattr().
    //  This prevents unintended side effects by preserving other settings.
    // restore stdin fd to its original state after exiting.
    // Use TCSAFLUSH to discard any unread input, preventing stale input after detach.
    //
    // tcgetattr fails when stdin is not a TTY (e.g. piped). In that case,
    // skip terminal setup entirely rather than applying undefined stack bytes
    // via tcsetattr.
    var orig_termios: cross.c.termios = undefined;
    const stdin_is_tty = cross.c.tcgetattr(posix.STDIN_FILENO, &orig_termios) == 0;

    defer {
        if (stdin_is_tty) {
            _ = cross.c.tcsetattr(posix.STDIN_FILENO, cross.c.TCSAFLUSH, &orig_termios);
        }
        // Reset terminal modes on detach — but never for a mirror. A mirror's
        // stdout is not a terminal the user owns, it is HomeAttach's byte pipe
        // to a phone that keeps the session on screen across the detach. RIS
        // there resets the phone's emulator: scrollback, cursor and modes all
        // gone, every time the radio drops.
        if (!mirror) {
            const restore_seq = "\x1bc";
            _ = posix.write(posix.STDOUT_FILENO, restore_seq) catch {};
        }
    }

    if (stdin_is_tty) {
        var raw_termios = orig_termios;
        //  set raw mode after successful connection.
        //      disables canonical mode (line buffering), input echoing, signal generation from
        //      control characters (like Ctrl+C), and flow control.
        cross.c.cfmakeraw(&raw_termios);

        // Additional granular raw mode settings for precise control
        // (matches what abduco and shpool do)
        raw_termios.c_cc[cross.c.VLNEXT] = cross.c._POSIX_VDISABLE; // Disable literal-next (Ctrl-V)
        // We want to intercept Ctrl+\ (SIGQUIT) so we can use it as a detach key
        raw_termios.c_cc[cross.c.VQUIT] = cross.c._POSIX_VDISABLE; // Disable SIGQUIT (Ctrl+\)
        raw_termios.c_cc[cross.c.VMIN] = 1; // Minimum chars to read: return after 1 byte
        raw_termios.c_cc[cross.c.VTIME] = 0; // Read timeout: no timeout, return immediately

        _ = cross.c.tcsetattr(posix.STDIN_FILENO, cross.c.TCSANOW, &raw_termios);
    }

    // Clear screen before attaching. This provides a clean slate before
    // the session restore.
    //
    // Not for a mirror: the state snapshot that follows repaints the screen by
    // itself, so the clear buys a local terminal a clean slate and costs a
    // remote one everything above the fold. On the phone it is what turns every
    // re-attach — and every reconnect after a radio gap — into a wiped
    // scrollback and a full repaint instead of the session simply resuming.
    if (!mirror) {
        const clear_seq = "\x1b[2J\x1b[H";
        _ = try posix.write(posix.STDOUT_FILENO, clear_seq);
    }

    const looper = try clientLoop(client_sock, mirror, resume_req, history_enabled, framed);
    switch (looper.kind) {
        .detach => return,
        .switch_session => {
            if (looper.session_name) |session_name| {
                var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
                const cwd = std.posix.getcwd(&cwd_buf) catch "";
                const target_path = socket.getSocketPath(
                    daemon.alloc,
                    daemon.cfg.socket_dir,
                    session_name,
                ) catch |err| switch (err) {
                    error.NameTooLong => return socket.printSessionNameTooLong(
                        session_name,
                        daemon.cfg.socket_dir,
                    ),
                    error.OutOfMemory => return err,
                };

                const clients = try std.ArrayList(*Client).initCapacity(daemon.alloc, 10);
                var target_daemon = Daemon{
                    .running = true,
                    .cfg = daemon.cfg,
                    .alloc = daemon.alloc,
                    .clients = clients,
                    .session_name = session_name,
                    .socket_path = target_path,
                    .pid = undefined,
                    .cwd = cwd,
                    .created_at = @intCast(std.time.timestamp()),
                    .leader_client_fd = null,
                };
                const next_resume: ?ipc.ResumeInit = if (framed) .{
                    .rows = 0,
                    .cols = 0,
                    .tail_rows = if (history_enabled) 200 else 0,
                    .flags = ipc.RESUME_FLAG_COALESCE_SYNC,
                } else null;
                return attach(&target_daemon, mirror, next_resume, history_enabled, framed);
            }
        },
    }
}

fn writeFile(daemon: *Daemon, file_path: []const u8) !void {
    var buf: [4096]u8 = undefined;
    var w = std.fs.File.stdout().writer(&buf);
    const sesh_result = try daemon.ensureSession();
    if (sesh_result.is_daemon) return;

    if (sesh_result.created) {
        try w.interface.print("session \"{s}\" created\n", .{daemon.session_name});
        try w.interface.flush();
    }
    const stdin_fd = posix.STDIN_FILENO;
    var stdin_buf = try std.ArrayList(u8).initCapacity(daemon.alloc, 4096);
    defer stdin_buf.deinit(daemon.alloc);

    while (true) {
        var tmp: [4096]u8 = undefined;
        const n = posix.read(stdin_fd, &tmp) catch |err| {
            if (err == error.WouldBlock) break;
            return err;
        };
        if (n == 0) break;
        try stdin_buf.appendSlice(daemon.alloc, tmp[0..n]);
    }

    const socket_path = socket.getSocketPath(
        daemon.alloc,
        daemon.cfg.socket_dir,
        daemon.session_name,
    ) catch |err| switch (err) {
        error.NameTooLong => return socket.printSessionNameTooLong(
            daemon.session_name,
            daemon.cfg.socket_dir,
        ),
        error.OutOfMemory => return err,
    };
    var dir = try std.fs.openDirAbsolute(daemon.cfg.socket_dir, .{});
    defer dir.close();

    const result = ipc.probeSession(daemon.alloc, socket_path) catch |err| {
        std.log.err("session unresponsive: {s}", .{@errorName(err)});
        if (err == error.ConnectionRefused) {
            socket.cleanupStaleSocket(dir, daemon.session_name);
            w.interface.print("cleaned up stale session {s}\n", .{daemon.session_name}) catch {};
        } else {
            w.interface.print(
                "session {s} is unresponsive ({s})\ndaemon may be busy: try again\n",
                .{ daemon.session_name, @errorName(err) },
            ) catch {};
        }
        w.interface.flush() catch {};
        return;
    };

    defer posix.close(result.fd);

    // Build wire payload: [u32 path len][path bytes][file content]
    var wire_buf = try std.ArrayList(u8).initCapacity(
        daemon.alloc,
        @sizeOf(u32) + file_path.len + stdin_buf.items.len,
    );
    defer wire_buf.deinit(daemon.alloc);
    const path_len: u32 = @intCast(file_path.len);
    try wire_buf.appendSlice(daemon.alloc, std.mem.asBytes(&path_len));
    try wire_buf.appendSlice(daemon.alloc, file_path);
    try wire_buf.appendSlice(daemon.alloc, stdin_buf.items);

    ipc.send(result.fd, .Write, wire_buf.items) catch |err| switch (err) {
        error.BrokenPipe, error.ConnectionResetByPeer => return,
        else => return err,
    };

    var sb = try ipc.SocketBuffer.init(daemon.alloc);
    defer sb.deinit();

    const n = sb.read(result.fd) catch return error.ReadFailed;
    if (n == 0) return error.ConnectionClosed;

    while (sb.next()) |msg| {
        if (msg.header.tag == .Ack) {
            try w.interface.print("file created {s}\n", .{file_path});
            try w.interface.flush();
            return;
        }
    }

    return error.NoAckReceived;
}

fn send(cfg: *Cfg, session_name: []const u8, socket_path: []const u8, text_parts: [][]const u8, tag: ipc.Tag) !void {
    const alloc = std.heap.c_allocator;
    var buf: [4096]u8 = undefined;
    var w = std.fs.File.stdout().writer(&buf);

    var payload = std.ArrayList(u8).empty;
    defer payload.deinit(alloc);

    if (text_parts.len > 0) {
        for (text_parts, 0..) |part, i| {
            if (i > 0) try payload.append(alloc, ' ');
            try payload.appendSlice(alloc, part);
        }
    } else {
        // Read from stdin when no text arguments provided.
        const stdin_fd = posix.STDIN_FILENO;
        if (!std.posix.isatty(stdin_fd)) {
            while (true) {
                var tmp: [4096]u8 = undefined;
                const n = posix.read(stdin_fd, &tmp) catch |err| {
                    if (err == error.WouldBlock) break;
                    return err;
                };
                if (n == 0) break;
                try payload.appendSlice(alloc, tmp[0..n]);
            }
            // Strip trailing newline from piped input; the caller is
            // responsible for including \r when submission is desired.
            // For .Output the caller controls exact bytes, so don't strip.
            if (tag != .Output and payload.items.len > 0 and payload.items[payload.items.len - 1] == '\n') {
                _ = payload.pop();
            }
        }
    }

    if (payload.items.len == 0) return error.TextRequired;

    var dir = try std.fs.openDirAbsolute(cfg.socket_dir, .{});
    defer dir.close();

    const probe_result = ipc.probeSession(alloc, socket_path) catch |err| {
        std.log.err("session unresponsive: {s}", .{@errorName(err)});
        if (err == error.ConnectionRefused) {
            socket.cleanupStaleSocket(dir, session_name);
            try w.interface.print("cleaned up stale session {s}\n", .{session_name});
        } else {
            try w.interface.print(
                "session {s} is unresponsive ({s})\ndaemon may be busy: try again\n",
                .{ session_name, @errorName(err) },
            );
        }
        try w.interface.flush();
        return;
    };
    defer posix.close(probe_result.fd);

    ipc.send(probe_result.fd, tag, payload.items) catch |err| switch (err) {
        error.ConnectionResetByPeer, error.BrokenPipe => return,
        else => return err,
    };
}

fn run(daemon: *Daemon, detached: bool, command_args: [][]const u8) !void {
    const alloc = daemon.alloc;
    var buf: [4096]u8 = undefined;
    var w = std.fs.File.stdout().writer(&buf);

    var cmd_to_send: ?[]const u8 = null;
    var allocated_cmd: ?[]u8 = null;
    defer if (allocated_cmd) |cmd| alloc.free(cmd);

    const result = try daemon.ensureSession();
    if (result.is_daemon) return;

    if (result.created) {
        try w.interface.print("session \"{s}\" created\n", .{daemon.session_name});
        try w.interface.flush();
    }

    if (command_args.len > 0) {
        var cmd_list = std.ArrayList(u8).empty;
        defer cmd_list.deinit(alloc);

        for (command_args, 0..) |arg, i| {
            if (i > 0) try cmd_list.append(alloc, ' ');
            if (util.shellNeedsQuoting(arg)) {
                const quoted = try util.shellQuote(alloc, arg);
                defer alloc.free(quoted);
                try cmd_list.appendSlice(alloc, quoted);
            } else {
                try cmd_list.appendSlice(alloc, arg);
            }
        }

        // \r, not \n: once the shell is at the readline prompt the PTY is in
        // raw mode; readline's accept-line binds to CR. The first-ever run
        // works with \n only because it arrives during shell startup while
        // the line discipline is still canonical.
        try cmd_list.append(alloc, '\r');

        cmd_to_send = try cmd_list.toOwnedSlice(alloc);
        allocated_cmd = @constCast(cmd_to_send.?);
    } else {
        const stdin_fd = posix.STDIN_FILENO;
        if (!std.posix.isatty(stdin_fd)) {
            var stdin_buf = try std.ArrayList(u8).initCapacity(alloc, 4096);
            defer stdin_buf.deinit(alloc);

            while (true) {
                var tmp: [4096]u8 = undefined;
                const n = posix.read(stdin_fd, &tmp) catch |err| {
                    if (err == error.WouldBlock) break;
                    return err;
                };
                if (n == 0) break;
                try stdin_buf.appendSlice(alloc, tmp[0..n]);
            }

            if (stdin_buf.items.len > 0) {
                // Normalize any trailing newline to CR so readline (raw mode)
                // accepts each line.
                if (stdin_buf.items[stdin_buf.items.len - 1] == '\n') {
                    stdin_buf.items[stdin_buf.items.len - 1] = '\r';
                } else {
                    try stdin_buf.append(alloc, '\r');
                }

                cmd_to_send = try alloc.dupe(u8, stdin_buf.items);
                allocated_cmd = @constCast(cmd_to_send.?);
            }
        }
    }

    if (cmd_to_send == null) {
        return error.CommandRequired;
    }

    const client_sock = ipc.connectSession(daemon.socket_path) catch |err| {
        std.log.err("session not ready: {s}", .{@errorName(err)});
        return error.SessionNotReady;
    };
    defer posix.close(client_sock);

    var fds = try std.ArrayList(i32).initCapacity(alloc, 1);
    defer fds.deinit(alloc);
    try fds.append(alloc, client_sock);

    ipc.send(client_sock, .Run, cmd_to_send.?) catch |err| switch (err) {
        error.ConnectionResetByPeer, error.BrokenPipe => return,
        else => return err,
    };

    const exit_code = try tail(fds, detached, true);
    posix.exit(exit_code);
}

const ClientResult = struct {
    kind: enum {
        detach,
        switch_session,
    },
    session_name: ?[]const u8,
};

fn appendFramed(
    alloc: std.mem.Allocator,
    buf: *std.ArrayList(u8),
    tag: u8,
    payload: []const u8,
) !void {
    var hdr: [5]u8 = undefined;
    hdr[0] = tag;
    std.mem.writeInt(u32, hdr[1..5], @intCast(payload.len), .big);
    try buf.ensureTotalCapacity(alloc, buf.items.len + hdr.len + payload.len);
    buf.appendSliceAssumeCapacity(&hdr);
    if (payload.len > 0) {
        buf.appendSliceAssumeCapacity(payload);
    }
}

/// Big-endian 36-byte status payload matching Python `struct.Struct(">BQQQQHB")`.
fn packFramedStatus(
    mode: u8,
    epoch: u64,
    offset: u64,
    replay_bytes: u64,
    anchor: u64,
    cols: u16,
    more: u8,
) [36]u8 {
    var out: [36]u8 = undefined;
    out[0] = mode;
    std.mem.writeInt(u64, out[1..9], epoch, .big);
    std.mem.writeInt(u64, out[9..17], offset, .big);
    std.mem.writeInt(u64, out[17..25], replay_bytes, .big);
    std.mem.writeInt(u64, out[25..33], anchor, .big);
    std.mem.writeInt(u16, out[33..35], cols, .big);
    out[35] = more;
    return out;
}

/// clientLoop sends ipc commands to its corresponding daemon.  It uses poll() as its non-blocking
/// mechanism. It will send stdin to the daemon and receive stdout from the daemon.
fn clientLoop(client_sock_fd: i32, mirror: bool, resume_req: ?ipc.ResumeInit, history_enabled: bool, framed: bool) !ClientResult {
    // use c_allocator to avoid "reached unreachable code" panic in DebugAllocator when forking
    const alloc = std.heap.c_allocator;
    defer posix.close(client_sock_fd);

    try openSignalPipe();
    installWakeHandler(posix.SIG.WINCH);

    // Make socket non-blocking to avoid blocking on writes
    var sock_flags = try posix.fcntl(client_sock_fd, posix.F.GETFL, 0);
    sock_flags |= O_NONBLOCK;
    _ = try posix.fcntl(client_sock_fd, posix.F.SETFL, sock_flags);

    // Buffer for outgoing socket writes
    var sock_write_buf = try std.ArrayList(u8).initCapacity(alloc, 4096);
    defer sock_write_buf.deinit(alloc);

    // Send init message with terminal size (buffered)
    const size = ipc.getTerminalSize(posix.STDOUT_FILENO);
    if (resume_req) |req| {
        // A mirror that may already hold this session's earlier output. The
        // daemon answers on .ResumeInfo with what it did, which this client
        // reports on stderr - stdout is the terminal stream and nothing that is
        // not session output may appear in it.
        var full = req;
        full.rows = size.rows;
        full.cols = size.cols;
        full.xpixel = size.xpixel;
        full.ypixel = size.ypixel;
        try ipc.appendMessage(alloc, &sock_write_buf, if (history_enabled) .InitPagedResume else .InitResume, std.mem.asBytes(&full));
    } else {
        const init_tag: ipc.Tag = if (mirror) .InitMirror else .Init;
        try ipc.appendMessage(alloc, &sock_write_buf, init_tag, std.mem.asBytes(&size));
    }

    var poll_fds = try std.ArrayList(posix.pollfd).initCapacity(alloc, 4);
    defer poll_fds.deinit(alloc);

    var read_buf = try ipc.SocketBuffer.init(alloc);
    defer read_buf.deinit();

    var stdout_buf = try std.ArrayList(u8).initCapacity(alloc, 4096);
    defer stdout_buf.deinit(alloc);

    var saw_resume_info: bool = (resume_req == null);

    const stdin_fd = posix.STDIN_FILENO;

    // Make stdin non-blocking. O_NONBLOCK is set on the open file description,
    // which is shared with the parent shell; restore on exit to avoid
    // corrupting the parent's stdin.
    const stdin_orig_flags = try posix.fcntl(stdin_fd, posix.F.GETFL, 0);
    _ = try posix.fcntl(stdin_fd, posix.F.SETFL, stdin_orig_flags | O_NONBLOCK);
    defer _ = posix.fcntl(stdin_fd, posix.F.SETFL, stdin_orig_flags) catch {};

    while (true) {
        poll_fds.clearRetainingCapacity();

        try poll_fds.append(alloc, .{
            .fd = stdin_fd,
            .events = posix.POLL.IN,
            .revents = 0,
        });

        // Poll socket for read, and also for write if we have pending data
        var sock_events: i16 = posix.POLL.IN;
        if (sock_write_buf.items.len > 0) {
            sock_events |= posix.POLL.OUT;
        }
        try poll_fds.append(alloc, .{
            .fd = client_sock_fd,
            .events = sock_events,
            .revents = 0,
        });

        try poll_fds.append(alloc, .{ .fd = sig_pipe[0], .events = posix.POLL.IN, .revents = 0 });

        if (stdout_buf.items.len > 0) {
            try poll_fds.append(alloc, .{
                .fd = posix.STDOUT_FILENO,
                .events = posix.POLL.OUT,
                .revents = 0,
            });
        }

        _ = try posix.poll(poll_fds.items, -1);

        if (poll_fds.items[2].revents & posix.POLL.IN != 0) {
            drainSignalPipe();
            const next_size = ipc.getTerminalSize(posix.STDOUT_FILENO);
            try ipc.appendMessage(alloc, &sock_write_buf, .Resize, std.mem.asBytes(&next_size));
        }

        // Handle stdin -> socket (Input)
        const inp_flags = (posix.POLL.IN | posix.POLL.HUP | posix.POLL.ERR | posix.POLL.NVAL);
        if (poll_fds.items[0].revents & inp_flags != 0) {
            var buf: [4096]u8 = undefined;
            const n_opt: ?usize = posix.read(stdin_fd, &buf) catch |err| blk: {
                if (err == error.WouldBlock) break :blk null;
                return err;
            };

            if (n_opt) |n| {
                if (n > 0) {
                    // Check for detach sequences (ctrl+\ as first byte or Kitty escape sequence)
                    if (util.isCtrlBackslash(buf[0..n])) {
                        try ipc.appendMessage(alloc, &sock_write_buf, .Detach, "");
                    } else {
                        try ipc.appendMessage(alloc, &sock_write_buf, .Input, buf[0..n]);
                    }
                } else {
                    // EOF on stdin
                    return ClientResult{ .kind = .detach, .session_name = null };
                }
            }
        }

        // Handle socket read (incoming Output messages from daemon)
        if (poll_fds.items[1].revents & posix.POLL.IN != 0) {
            const n = read_buf.read(client_sock_fd) catch |err| {
                if (err == error.WouldBlock) continue;
                if (err == error.ConnectionResetByPeer or err == error.BrokenPipe) {
                    return ClientResult{ .kind = .detach, .session_name = null };
                }
                std.log.err("daemon read err={s}", .{@errorName(err)});
                return err;
            };
            if (n == 0) {
                // Server closed connection
                return ClientResult{ .kind = .detach, .session_name = null };
            }

            while (read_buf.next()) |msg| {
                switch (msg.header.tag) {
                    .Output => {
                        if (!saw_resume_info) continue;
                        if (msg.payload.len > 0) {
                            if (framed) {
                                const chunk_max: usize = 65536;
                                var off: usize = 0;
                                while (off < msg.payload.len) {
                                    const end = @min(off + chunk_max, msg.payload.len);
                                    try appendFramed(alloc, &stdout_buf, 0x03, msg.payload[off..end]);
                                    off = end;
                                }
                            } else {
                                try stdout_buf.appendSlice(alloc, msg.payload);
                            }
                        }
                    },
                    .Resize => {
                        // daemon is asking for the client's window size usually in response
                        // to this client being set as leader.
                        const next_size = ipc.getTerminalSize(posix.STDOUT_FILENO);
                        try ipc.appendMessage(
                            alloc,
                            &sock_write_buf,
                            .Resize,
                            std.mem.asBytes(&next_size),
                        );
                    },
                    .Switch => {
                        return ClientResult{ .kind = .switch_session, .session_name = try alloc.dupe(u8, msg.payload) };
                    },
                    .PagedResumeInfo => {
                        if (msg.payload.len == @sizeOf(ipc.PagedResumeStatus)) {
                            saw_resume_info = true;
                            const status = std.mem.bytesToValue(ipc.PagedResumeStatus, msg.payload);
                            if (framed) {
                                const packed_status = packFramedStatus(
                                    status.status.mode,
                                    status.status.epoch,
                                    status.status.offset,
                                    status.status.replay_bytes,
                                    status.history.anchor,
                                    @intCast(@min(status.history.columns, std.math.maxInt(u16))),
                                    if (status.history.remaining != 0) 1 else 0,
                                );
                                try appendFramed(alloc, &stdout_buf, 0x01, &packed_status);
                            } else {
                                var buffer: [256]u8 = undefined;
                                const message = try std.fmt.bufPrint(&buffer, "zmx-resume mode={s} epoch={d} offset={d} bytes={d} history={d} more={d} columns={d}\n", .{ if (status.status.mode == ipc.RESUME_CONTINUED) "continued" else "snapshot", status.status.epoch, status.status.offset, status.status.replay_bytes, status.history.anchor, status.history.remaining, status.history.columns });
                                _ = posix.write(posix.STDERR_FILENO, message) catch {};
                            }
                        }
                    },
                    .ResumeInfo => {
                        if (msg.payload.len == @sizeOf(ipc.ResumeStatus)) {
                            saw_resume_info = true;
                            const st = std.mem.bytesToValue(ipc.ResumeStatus, msg.payload);
                            if (framed) {
                                const packed_status = packFramedStatus(
                                    st.mode,
                                    st.epoch,
                                    st.offset,
                                    st.replay_bytes,
                                    0,
                                    0,
                                    0,
                                );
                                try appendFramed(alloc, &stdout_buf, 0x01, &packed_status);
                            } else {
                                var line: [96]u8 = undefined;
                                const text = std.fmt.bufPrint(
                                    &line,
                                    "zmx-resume mode={s} epoch={d} offset={d} bytes={d}\n",
                                    .{
                                        if (st.mode == ipc.RESUME_CONTINUED) "continued" else "snapshot",
                                        st.epoch,
                                        st.offset,
                                        st.replay_bytes,
                                    },
                                ) catch break;
                                _ = posix.write(posix.STDERR_FILENO, text) catch {};
                            }
                        }
                    },
                    .SyncFrame => {
                        if (msg.payload.len == @sizeOf(ipc.PagedResumeStatus)) {
                            const status = std.mem.bytesToValue(ipc.PagedResumeStatus, msg.payload);
                            if (framed) {
                                const packed_status = packFramedStatus(
                                    ipc.RESUME_SYNC,
                                    status.status.epoch,
                                    status.status.offset,
                                    status.status.replay_bytes,
                                    status.history.anchor,
                                    @intCast(@min(status.history.columns, std.math.maxInt(u16))),
                                    if (status.history.remaining != 0) 1 else 0,
                                );
                                try appendFramed(alloc, &stdout_buf, 0x02, &packed_status);
                            }
                        }
                    },
                    else => {},
                }
            }
        }

        // Handle socket write (flush buffered messages to daemon)
        if (poll_fds.items[1].revents & posix.POLL.OUT != 0) {
            if (sock_write_buf.items.len > 0) {
                const n = posix.write(client_sock_fd, sock_write_buf.items) catch |err| blk: {
                    if (err == error.WouldBlock) break :blk 0;
                    if (err == error.ConnectionResetByPeer or err == error.BrokenPipe) {
                        return ClientResult{ .kind = .detach, .session_name = null };
                    }
                    return err;
                };
                if (n > 0) {
                    try sock_write_buf.replaceRange(alloc, 0, n, &[_]u8{});
                }
            }
        }

        if (stdout_buf.items.len > 0) {
            const n = posix.write(posix.STDOUT_FILENO, stdout_buf.items) catch |err| blk: {
                if (err == error.WouldBlock) break :blk 0;
                return err;
            };
            if (n > 0) {
                try stdout_buf.replaceRange(alloc, 0, n, &[_]u8{});
            }
        }

        if (poll_fds.items[1].revents & (posix.POLL.HUP | posix.POLL.ERR | posix.POLL.NVAL) != 0) {
            return ClientResult{ .kind = .detach, .session_name = null };
        }
    }
}

/// dameonLoop is what the daemon runs to send and receive ipc commands from its corresponding
/// clients.  It uses poll() as its non-blocking mechanism.
fn daemonLoop(daemon: *Daemon, server_sock_fd: i32, pty_fd: i32, activation: ?upgrade_handoff.Activation) anyerror!void {
    if (activation != null) {
        const log_path = try std.fmt.allocPrint(daemon.alloc, "{s}/{s}.log", .{ daemon.cfg.log_dir, daemon.session_name });
        defer daemon.alloc.free(log_path);
        try log_system.init(daemon.alloc, log_path, daemon.cfg.log_mode);
    }
    std.log.info("daemon started session={s} pty_fd={d}", .{ daemon.session_name, pty_fd });
    daemon.pty_fd = pty_fd;
    // The identity a client's saved byte offset is only valid against.
    if (activation == null) daemon.epoch = std.crypto.random.int(u64);
    try openSignalPipe();
    installWakeHandler(posix.SIG.TERM);
    var poll_fds = try std.ArrayList(posix.pollfd).initCapacity(daemon.alloc, 8);
    defer poll_fds.deinit(daemon.alloc);

    const init_size = ipc.getTerminalSize(pty_fd);
    if (activation == null) {
        daemon.upgrade_journal = upgrade_journal.Journal.createForSession(daemon.alloc, init_size.cols, init_size.rows) catch null;
    }
    defer if (daemon.upgrade_journal) |*journal| journal.deinit();
    const initial_geometry = if (activation != null)
        try upgrade_journal.Journal.inspect(daemon.upgrade_journal.?.descriptor, daemon.upgrade_journal.?.bytes_written)
    else
        upgrade_journal.Geometry{ .columns = init_size.cols, .rows = init_size.rows };
    var term = try ghostty_vt.Terminal.init(daemon.alloc, .{
        .cols = initial_geometry.columns,
        .rows = initial_geometry.rows,
        .max_scrollback = daemon.cfg.max_scrollback,
    });
    defer term.deinit(daemon.alloc);
    defer daemon.history_store.clear();
    var vt_stream = term.vtStream();
    defer vt_stream.deinit();

    if (activation) |handover| {
        try daemon.upgrade_journal.?.replay(daemon.alloc, &term, &vt_stream);
        if (term.cols != init_size.cols or term.rows != init_size.rows) return error.RestoredGeometryMismatch;
        // Prepare the acknowledgement before commitment, while failure remains reversible.
        for (daemon.clients.items) |client| {
            if (client.socket_fd == handover.requester) {
                try ipc.appendMessage(daemon.alloc, &client.write_buf, .Upgrade, "ok\n");
                client.has_pending_output = true;
            }
        }
        try upgrade_handoff.sendByte(handover.outgoing, 'R');
        try upgrade_handoff.waitByte(handover.incoming, 'C', upgrade_handoff.timeout_milliseconds);
        const previous_mask = try upgrade_handoff.prepareCommit(sig_pipe[0]);
        defer posix.sigprocmask(posix.SIG.SETMASK, &previous_mask, null);
        try upgrade_handoff.sendByte(handover.outgoing, 'A');
        try upgrade_handoff.waitForCommit(handover.incoming);
        handover.active.* = true;
        posix.close(handover.incoming);
        posix.close(handover.outgoing);
    }

    daemon_loop: while (daemon.running) {
        poll_fds.clearRetainingCapacity();

        try poll_fds.append(daemon.alloc, .{
            .fd = server_sock_fd,
            .events = posix.POLL.IN,
            .revents = 0,
        });

        var pty_events: i16 = posix.POLL.IN;
        if (daemon.pty_write_buf.items.len > 0) {
            pty_events |= posix.POLL.OUT;
        }
        try poll_fds.append(daemon.alloc, .{
            .fd = pty_fd,
            .events = pty_events,
            .revents = 0,
        });

        try poll_fds.append(daemon.alloc, .{ .fd = sig_pipe[0], .events = posix.POLL.IN, .revents = 0 });

        for (daemon.clients.items) |client| {
            var events: i16 = posix.POLL.IN;
            if (client.has_pending_output) {
                events |= posix.POLL.OUT;
            }
            try poll_fds.append(daemon.alloc, .{
                .fd = client.socket_fd,
                .events = events,
                .revents = 0,
            });
        }

        var poll_timeout: i32 = -1;
        for (daemon.clients.items) |client| {
            if (client.read_buf.hasMessage()) {
                poll_timeout = 0;
                break;
            }
            if (!client.saw_first_msg) {
                poll_timeout = if (poll_timeout < 0) 15 else @min(poll_timeout, 15);
            }
            if (client.coalescing) {
                poll_timeout = if (poll_timeout < 0) 25 else @min(poll_timeout, 25);
            }
        }
        _ = try posix.poll(poll_fds.items, poll_timeout);

        if (poll_fds.items[2].revents & posix.POLL.IN != 0) {
            drainSignalPipe();
            std.log.info(
                "SIGTERM received, shutting down gracefully session={s}",
                .{daemon.session_name},
            );
            break :daemon_loop;
        }

        if (poll_fds.items[0].revents & (posix.POLL.ERR | posix.POLL.HUP | posix.POLL.NVAL) != 0) {
            std.log.err("server socket error revents={d}", .{poll_fds.items[0].revents});
            break :daemon_loop;
        } else if (poll_fds.items[0].revents & posix.POLL.IN != 0) {
            const client_fd = try posix.accept(
                server_sock_fd,
                null,
                null,
                posix.SOCK.NONBLOCK | posix.SOCK.CLOEXEC,
            );
            const client = try daemon.alloc.create(Client);
            client.* = Client{
                .alloc = daemon.alloc,
                .socket_fd = client_fd,
                .connected_at_ms = std.time.milliTimestamp(),
                .read_buf = try ipc.SocketBuffer.init(daemon.alloc),
                .write_buf = undefined,
            };
            // 64KB initial capacity lets ~15 broadcast cycles (N_TTY_BUF_SIZE reads
            // * header) accumulate before the first ArrayList growth. The write
            // buffer is userspace-only: it drains via POLLOUT to the client socket,
            // which has no corresponding kernel-imposed per-write limit.
            client.write_buf = try std.ArrayList(u8).initCapacity(client.alloc, 65536);
            try daemon.clients.append(daemon.alloc, client);
            std.log.info(
                "client connected fd={d} total={d}",
                .{ client_fd, daemon.clients.items.len },
            );
        }

        const inp_flags = posix.POLL.IN | posix.POLL.HUP | posix.POLL.ERR | posix.POLL.NVAL;
        if (poll_fds.items[1].revents & inp_flags != 0) {
            // Read from PTY. Buffer is sized to N_TTY_BUF_SIZE (4096): the hard
            // kernel limit for the N_TTY line discipline. A larger buffer doesn't
            // help: each read() from a PTY master returns at most 4096 bytes
            // regardless of the userspace buffer size.
            var buf: [4096]u8 = undefined;
            const n_opt: ?usize = posix.read(pty_fd, &buf) catch |err| blk: {
                if (err == error.WouldBlock) break :blk null;
                break :blk 0;
            };

            if (n_opt) |n| {
                if (n == 0) {
                    // EOF: Shell exited
                    std.log.info("shell exited pty_fd={d}", .{pty_fd});
                    break :daemon_loop;
                } else {
                    // Feed PTY output to terminal emulator for state tracking
                    if (daemon.upgrade_journal) |*journal| journal.recordOutput(buf[0..n]);
                    vt_stream.nextSlice(buf[0..n]);
                    daemon.has_pty_output = true;
                    daemon.output_sequence +%= 1;

                    // When no real terminal client has attached yet, respond to
                    // terminal queries (e.g. DA1/DA2) on behalf of the terminal.
                    // This prevents fish from waiting 10s for unanswered queries.
                    // `has_terminal_client` is only set when a client sends .Init
                    // (a real zmx attach), not when a `zmx run` tail-only client
                    // connects.
                    if (!daemon.has_terminal_client and
                        daemon.pty_write_buf.items.len < Daemon.PTY_WRITE_BUF_MAX)
                    {
                        util.respondToDeviceAttributes(daemon.alloc, &daemon.pty_write_buf, buf[0..n]);
                    }

                    // In run mode, scan output for exit code marker
                    if (daemon.is_task_mode and daemon.task_exit_code == null) {
                        if (util.findTaskExitMarker(buf[0..n])) |exit_code| {
                            daemon.task_exit_code = exit_code;
                            daemon.task_ended_at = @intCast(std.time.timestamp());

                            std.log.info("task completed exit_code={d}", .{exit_code});

                            // Notify connected output-subscribed clients
                            for (daemon.clients.items) |c| {
                                if (!c.subscribed_output) continue;
                                ipc.appendMessage(daemon.alloc, &c.write_buf, .TaskComplete, &[_]u8{exit_code}) catch {};
                                c.has_pending_output = true;
                            }
                        }
                    }

                    // Broadcast data to subscribed clients.
                    // Rewrite OSC 133;A to include redraw=0 so the outer terminal
                    // does not clear prompt lines on resize (issue #111).
                    const broadcast_data = util.rewritePromptRedraw(daemon.alloc, buf[0..n]) orelse buf[0..n];
                    defer if (broadcast_data.ptr != buf[0..n].ptr) daemon.alloc.free(broadcast_data);
                    // Recorded here, not at the read above: what a resuming
                    // client must be handed is byte-for-byte what the other
                    // clients got, rewrites included.
                    daemon.recordOutput(broadcast_data);

                    const pty_now_ms = std.time.milliTimestamp();
                    daemon.sync_state.last_pty_output_ms = pty_now_ms;
                    if (daemon.sync_state.burst_window_start_ms == 0 or
                        pty_now_ms - daemon.sync_state.burst_window_start_ms > 150)
                    {
                        daemon.sync_state.burst_window_start_ms = pty_now_ms;
                        daemon.sync_state.burst_window_bytes = 0;
                    }
                    daemon.sync_state.burst_window_bytes += broadcast_data.len;
                    if (daemon.sync_state.last_resize_ms > 0 and pty_now_ms - daemon.sync_state.last_resize_ms <= 600) {
                        daemon.sync_state.bytes_since_resize += broadcast_data.len;
                    }

                    for (daemon.clients.items) |client| {
                        if (!client.subscribed_output) continue;
                        if (client.coalesce_sync) {
                            if (pty_now_ms <= client.post_resize_until_ms) {
                                client.post_resize_bytes += broadcast_data.len;
                            }
                            if (!client.coalescing) {
                                const backlog_hit = client.write_buf.items.len >= 128 * 1024;
                                const burst_hit = daemon.sync_state.burst_window_bytes >= 128 * 1024;
                                const post_resize_hit = pty_now_ms <= client.post_resize_until_ms and
                                    client.post_resize_bytes >= 16 * 1024;
                                if (backlog_hit or burst_hit or post_resize_hit) {
                                    client.coalescing = true;
                                    client.coalesce_dirty = true;
                                    client.last_sync_ms = pty_now_ms;
                                    std.log.debug(
                                        "mirror entering coalesce session={s} fd={d} backlog={d} burst={d} post_resize={d}",
                                        .{
                                            daemon.session_name,
                                            client.socket_fd,
                                            client.write_buf.items.len,
                                            daemon.sync_state.burst_window_bytes,
                                            client.post_resize_bytes,
                                        },
                                    );
                                }
                            }
                            if (client.coalescing) {
                                client.coalesce_dirty = true;
                                continue;
                            }
                        }
                        ipc.appendMessage(daemon.alloc, &client.write_buf, .Output, broadcast_data) catch |err| {
                            std.log.warn(
                                "failed to buffer output for client err={s}",
                                .{@errorName(err)},
                            );
                            continue;
                        };
                        client.has_pending_output = true;
                    }
                }
            }
        }

        if (poll_fds.items[1].revents & posix.POLL.OUT != 0) {
            while (daemon.pty_write_buf.items.len > 0) {
                const n = posix.write(pty_fd, daemon.pty_write_buf.items) catch |err| {
                    if (err != error.WouldBlock) {
                        std.log.warn("pty write failed: {s}", .{@errorName(err)});
                        daemon.pty_write_buf.clearRetainingCapacity();
                    }
                    break;
                };
                if (n == 0) break;
                daemon.pty_write_buf.replaceRange(daemon.alloc, 0, n, &[_]u8{}) catch unreachable;
            }
        }

        var i: usize = daemon.clients.items.len;
        // Only iterate over clients that were present when poll_fds was constructed
        // poll_fds contains [server, pty, sig_pipe, client0, client1, ...]
        // So number of clients in poll_fds is poll_fds.items.len - 3
        const num_polled_clients = poll_fds.items.len - 3;
        if (i > num_polled_clients) {
            // If we have more clients than polled (i.e. we just accepted one), start from the
            // polled ones
            i = num_polled_clients;
        }

        clients_loop: while (i > 0) {
            i -= 1;
            const client = daemon.clients.items[i];
            const revents = poll_fds.items[i + 3].revents;

            if (revents & posix.POLL.IN != 0 and !client.read_buf.hasMessage()) {
                const n = client.read_buf.read(client.socket_fd) catch |err| {
                    if (err == error.WouldBlock) continue;
                    std.log.debug(
                        "client read err={s} fd={d}",
                        .{ @errorName(err), client.socket_fd },
                    );
                    const last = daemon.closeClient(client, i, false);
                    if (last) break :daemon_loop;
                    continue;
                };

                if (n == 0) {
                    // Client closed connection
                    const last = daemon.closeClient(client, i, false);
                    if (last) break :daemon_loop;
                    continue;
                }
            }

            {
                while (client.read_buf.next()) |msg| {
                    client.saw_first_msg = true;
                    switch (msg.header.tag) {
                        .Init, .InitMirror, .InitResume, .InitPagedResume, .Run => {
                            client.subscribed_output = true;
                        },
                        else => {},
                    }
                    switch (msg.header.tag) {
                        .Input => try daemon.handleInput(client, msg.payload),
                        .Output => try daemon.handleOutput(msg.payload, &vt_stream),
                        .Init => try daemon.handleInit(client, pty_fd, &term, msg.payload, false),
                        .InitMirror => try daemon.handleInit(client, pty_fd, &term, msg.payload, true),
                        .InitResume => try daemon.handleInitResume(client, &term, msg.payload, false),
                        .InitPagedResume => try daemon.handleInitResume(client, &term, msg.payload, true),
                        .HistoryPage => try daemon.handleHistoryPage(client, msg.payload),
                        .Upgrade => {
                            if (client.did_init) continue;
                            upgrades.begin(daemon, server_sock_fd, client.socket_fd, msg.payload, sig_pipe[0]) catch |failure| {
                                try ipc.appendMessage(daemon.alloc, &client.write_buf, .Upgrade, @errorName(failure));
                                client.has_pending_output = true;
                            };
                        },
                        // Daemon -> client only; a client sending it is noise.
                        .ResumeInfo, .PagedResumeInfo, .SyncFrame => {},
                        .Claim => try daemon.handleClaim(pty_fd, &term, msg.payload),
                        .Release => try daemon.handleRelease(),
                        .Stat => try daemon.handleStat(client, pty_fd),
                        .Switch => try daemon.handleSwitch(msg.payload),
                        .Resize => try daemon.handleResize(client, pty_fd, &term, msg.payload),
                        .Detach => {
                            daemon.handleDetach(client, i);
                            break :clients_loop;
                        },
                        .DetachAll => {
                            daemon.handleDetachAll();
                            break :clients_loop;
                        },
                        .Kill => {
                            break :daemon_loop;
                        },
                        .Info => try daemon.handleInfo(client),
                        .History => try daemon.handleHistory(client, &term, msg.payload),
                        .Run => try daemon.handleRun(client, msg.payload),
                        .Ack, .TaskComplete => {},
                        .Write => try daemon.handleWrite(client, msg.payload),
                        _ => std.log.warn(
                            "ignoring unknown IPC tag={d}",
                            .{@intFromEnum(msg.header.tag)},
                        ),
                    }
                }
            }

            if (revents & posix.POLL.OUT != 0) {
                // Flush pending output buffers
                const n = posix.write(client.socket_fd, client.write_buf.items) catch |err| blk: {
                    if (err == error.WouldBlock) break :blk 0;
                    // Error on write, close client
                    const last = daemon.closeClient(client, i, false);
                    if (last) break :daemon_loop;
                    continue;
                };

                if (n > 0) {
                    client.write_buf.replaceRange(daemon.alloc, 0, n, &[_]u8{}) catch unreachable;
                }

                if (client.write_buf.items.len == 0) {
                    client.has_pending_output = false;
                }
            }

            if (revents & (posix.POLL.ERR | posix.POLL.NVAL) != 0 or
                (revents & posix.POLL.HUP != 0 and revents & posix.POLL.IN == 0))
            {
                const last = daemon.closeClient(client, i, false);
                if (last) break :daemon_loop;
            }
        }

        // Legacy `zmx tail` connects and sends no init message at all. Promote
        // silent connections to output-subscribed after 30ms so control probes
        // (stat/info/claim/etc.) and resuming mirrors never receive pre-init output.
        const post_now_ms = std.time.milliTimestamp();
        for (daemon.clients.items) |client| {
            if (!client.saw_first_msg and post_now_ms - client.connected_at_ms >= 30) {
                client.saw_first_msg = true;
                client.subscribed_output = true;
            }
        }

        // Flush coalesced .SyncFrame snapshots for synced mirrors.
        for (daemon.clients.items) |client| {
            if (!client.coalescing) continue;
            // CRITICAL IPC FRAMING SAFETY: only emit when write_buf is completely
            // drained so we never corrupt a partially-written IPC message.
            if (client.write_buf.items.len > 0) continue;

            const quiet_ms = post_now_ms - daemon.sync_state.last_pty_output_ms;
            if (quiet_ms >= 80) {
                // Case A (Settled): burst finished; emit bounded snapshot + fresh history anchor.
                const snapshot = daemon.buildSnapshot(&term, client.coalesce_tail_rows);
                defer if (snapshot) |data| daemon.alloc.free(data);

                const replay_bytes: u64 = if (snapshot) |data| data.len else 0;
                const metadata = if (client.coalesce_history and snapshot != null)
                    daemon.history_store.capture(&term, client.coalesce_tail_rows) catch
                        history_pages.Metadata{ .columns = term.cols }
                else
                    history_pages.Metadata{ .columns = term.cols };

                const paged_status = ipc.PagedResumeStatus{
                    .status = .{
                        .mode = ipc.RESUME_SYNC,
                        .epoch = daemon.epoch,
                        .offset = daemon.output_bytes,
                        .replay_bytes = replay_bytes,
                    },
                    .history = metadata,
                };
                ipc.appendMessage(daemon.alloc, &client.write_buf, .SyncFrame, std.mem.asBytes(&paged_status)) catch |err| {
                    std.log.warn("failed to buffer SyncFrame err={s}", .{@errorName(err)});
                    continue;
                };
                if (snapshot) |data| {
                    ipc.appendMessage(daemon.alloc, &client.write_buf, .Output, data) catch |err| {
                        std.log.warn("failed to buffer SyncFrame snapshot err={s}", .{@errorName(err)});
                        client.write_buf.clearRetainingCapacity();
                        continue;
                    };
                }
                client.has_pending_output = true;
                client.coalescing = false;
                client.coalesce_dirty = false;
                client.post_resize_until_ms = 0;
                client.post_resize_bytes = 0;
                client.last_sync_ms = post_now_ms;
                std.log.info(
                    "mirror sync settled session={s} offset={d} bytes={d}",
                    .{ daemon.session_name, daemon.output_bytes, replay_bytes },
                );
            } else if (client.coalesce_dirty and post_now_ms - client.last_sync_ms >= 250) {
                // Case B (Still bursting): emit lightweight viewport-only preview.
                const snapshot = daemon.buildViewportSnapshot(&term);
                defer if (snapshot) |data| daemon.alloc.free(data);
                const data = snapshot orelse continue;

                const paged_status = ipc.PagedResumeStatus{
                    .status = .{
                        .mode = ipc.RESUME_SYNC,
                        .epoch = daemon.epoch,
                        .offset = daemon.output_bytes,
                        .replay_bytes = data.len,
                    },
                    .history = .{ .anchor = 0, .columns = term.cols, .remaining = 0 },
                };
                ipc.appendMessage(daemon.alloc, &client.write_buf, .SyncFrame, std.mem.asBytes(&paged_status)) catch |err| {
                    std.log.warn("failed to buffer preview SyncFrame err={s}", .{@errorName(err)});
                    continue;
                };
                ipc.appendMessage(daemon.alloc, &client.write_buf, .Output, data) catch |err| {
                    std.log.warn("failed to buffer preview snapshot err={s}", .{@errorName(err)});
                    client.write_buf.clearRetainingCapacity();
                    continue;
                };
                client.has_pending_output = true;
                client.coalesce_dirty = false;
                client.last_sync_ms = post_now_ms;
                std.log.debug(
                    "mirror sync preview session={s} offset={d} bytes={d}",
                    .{ daemon.session_name, daemon.output_bytes, data.len },
                );
            }
        }
    }
}

fn wakeSignalPipe(_: i32, _: *const posix.siginfo_t, _: ?*anyopaque) callconv(.c) void {
    const saved = std.c._errno().*;
    _ = std.c.write(sig_pipe[1], "x", 1);
    std.c._errno().* = saved;
}

// std.posix.poll retries EINTR internally, so SA_RESTART is moot -- neither
// setting wakes the loop. The handler writes to sig_pipe instead; poll()
// wakes on its read end.
fn installWakeHandler(sig: u6) void {
    const act: posix.Sigaction = .{
        .handler = .{ .sigaction = wakeSignalPipe },
        .mask = posix.sigemptyset(),
        .flags = posix.SA.SIGINFO,
    };
    posix.sigaction(sig, &act, null);
}

fn ignoreSigpipe() void {
    const act: posix.Sigaction = .{
        .handler = .{ .handler = posix.SIG.IGN },
        .mask = posix.sigemptyset(),
        .flags = 0,
    };
    posix.sigaction(posix.SIG.PIPE, &act, null);
}

test "packFramedStatus and appendFramed produce exact big-endian frames" {
    const alloc = std.testing.allocator;
    const packed_status = packFramedStatus(
        ipc.RESUME_SYNC,
        0x0102030405060708,
        0x1112131415161718,
        0x2122232425262728,
        0x3132333435363738,
        0x4142,
        1,
    );
    try std.testing.expectEqual(@as(usize, 36), packed_status.len);
    try std.testing.expectEqual(@as(u8, ipc.RESUME_SYNC), packed_status[0]);
    try std.testing.expectEqual(@as(u64, 0x0102030405060708), std.mem.readInt(u64, packed_status[1..9], .big));
    try std.testing.expectEqual(@as(u64, 0x1112131415161718), std.mem.readInt(u64, packed_status[9..17], .big));
    try std.testing.expectEqual(@as(u64, 0x2122232425262728), std.mem.readInt(u64, packed_status[17..25], .big));
    try std.testing.expectEqual(@as(u64, 0x3132333435363738), std.mem.readInt(u64, packed_status[25..33], .big));
    try std.testing.expectEqual(@as(u16, 0x4142), std.mem.readInt(u16, packed_status[33..35], .big));
    try std.testing.expectEqual(@as(u8, 1), packed_status[35]);

    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(alloc);
    try appendFramed(alloc, &buf, 0x02, &packed_status);
    try std.testing.expectEqual(@as(usize, 5 + 36), buf.items.len);
    try std.testing.expectEqual(@as(u8, 0x02), buf.items[0]);
    try std.testing.expectEqual(@as(u32, 36), std.mem.readInt(u32, buf.items[1..5], .big));
    try std.testing.expectEqualSlices(u8, &packed_status, buf.items[5..]);
}
