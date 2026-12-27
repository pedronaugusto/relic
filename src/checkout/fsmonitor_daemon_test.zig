//! git's own file monitor daemon against git: a stand-in daemon listens
//! where git's does and answers git and this package alike, and what each
//! asked, what status reports, what the index vouches for and the token it
//! keeps are compared; then git's real daemon, where git has one.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const testgit = @import("../testing/git.zig");
const repo_mod = @import("../repo/repo.zig");
const worktree = @import("checkout.zig");
const index_mod = @import("../index/index.zig");
const fsmonitor = @import("fsmonitor.zig");
const fs = @import("../fs/fs.zig");
const pkt_line = @import("../codec.zig").pkt_line;

/// testgit's settings without its `core.fsmonitor=`, so the repository's
/// own decides.
const settings = blk: {
    var out: []const []const u8 = &.{};
    var i: usize = 0;
    while (i < testgit.default_settings.len) : (i += 2) {
        if (std.mem.startsWith(u8, testgit.default_settings[i + 1], "core.fsmonitor=")) continue;
        out = out ++ testgit.default_settings[i..][0..2];
    }
    break :blk out;
};

/// A daemon that answers every question with `reply`, raw bytes, and
/// keeps each question it was asked. It listens on the repository's
/// `.git/fsmonitor--daemon.ipc`, where git looks for its own: a Unix
/// socket, or on Windows the named pipe git for Windows' daemon serves.
const FakeDaemon = struct {
    gpa: Allocator,
    io: Io,
    listener: Listener,
    path: []u8,
    task: Io.Future(void),
    stopping: std.atomic.Value(bool) = .init(false),
    mutex: Io.Mutex = .init,
    /// The bytes written back, pkt-lines and all; borrowed.
    reply: []const u8 = "",
    /// Each question, one per line.
    asked: std.ArrayList(u8) = .empty,

    const Listener = if (builtin.target.os.tag == .windows) Pipe else Io.net.Server;

    fn start(gpa: Allocator, io: Io, r: *testgit.Repo) !*FakeDaemon {
        const top = try r.dir.realPathFileAlloc(io, ".", gpa);
        defer gpa.free(top);
        const absolute = try std.Io.Dir.path.join(gpa, &.{ top, ".git", "fsmonitor--daemon.ipc" });
        defer gpa.free(absolute);
        var path: []u8 = undefined;
        var listener: Listener = undefined;
        if (builtin.target.os.tag == .windows) {
            // git for Windows' name: `\\.\pipe\` and the path, the drive's
            // `:` as `_`.
            path = try std.mem.concat(gpa, u8, &.{ "\\\\.\\pipe\\", absolute });
            errdefer gpa.free(path);
            const drive = path["\\\\.\\pipe\\".len..];
            if (drive.len >= 2 and drive[1] == ':') drive[1] = '_';
            listener = try Pipe.listen(gpa, path);
        } else {
            if (!Io.net.has_unix_sockets) return error.SkipZigTest;
            // As git names it, from the working directory, where the absolute
            // name is past what a socket address holds.
            const cwd = try std.process.currentPathAlloc(io, gpa);
            defer gpa.free(cwd);
            path = try std.Io.Dir.path.relativeAllocPosix(gpa, cwd, cwd, absolute);
            errdefer gpa.free(path);
            if (path.len >= @typeInfo(@FieldType(std.posix.sockaddr.un, "path")).array.len) return error.SkipZigTest;
            const address: Io.net.UnixAddress = .{ .path = path };
            listener = try address.listen(io, .{});
        }
        errdefer gpa.free(path);
        errdefer listener.deinit(io);
        const d = try gpa.create(FakeDaemon);
        errdefer gpa.destroy(d);
        d.* = .{ .gpa = gpa, .io = io, .listener = listener, .path = path, .task = undefined };
        d.task = io.concurrent(serve, .{d}) catch return error.SkipZigTest;
        return d;
    }

    fn stop(d: *FakeDaemon) void {
        const io = d.io;
        d.stopping.store(true, .release);
        // A client of its own wakes the daemon from its wait.
        if (builtin.target.os.tag == .windows) {
            if (Io.Dir.openFileAbsolute(io, d.path, .{ .mode = .read_write })) |pipe| pipe.close(io) else |_| {}
        } else {
            const address: Io.net.UnixAddress = .{ .path = d.path };
            if (address.connect(io)) |stream| stream.close(io) else |_| {}
        }
        d.task.await(io);
        d.listener.deinit(io);
        d.asked.deinit(d.gpa);
        d.gpa.free(d.path);
        d.gpa.destroy(d);
    }

    fn answer(d: *FakeDaemon, reply: []const u8) void {
        d.mutex.lockUncancelable(d.io);
        defer d.mutex.unlock(d.io);
        d.reply = reply;
    }

    /// The questions so far, the caller's.
    fn questions(d: *FakeDaemon, gpa: Allocator) ![]u8 {
        d.mutex.lockUncancelable(d.io);
        defer d.mutex.unlock(d.io);
        return gpa.dupe(u8, d.asked.items);
    }

    fn serve(d: *FakeDaemon) void {
        const io = d.io;
        while (!d.stopping.load(.acquire)) {
            const read_buffer = d.gpa.alloc(u8, pkt_line.max_line) catch return;
            defer d.gpa.free(read_buffer);
            var write_buffer: [256]u8 = undefined;
            if (builtin.target.os.tag == .windows) {
                const pipe = d.listener.accept() catch return;
                defer Pipe.hangUp(io, pipe);
                if (d.stopping.load(.acquire)) return;
                var reader = pipe.readerStreaming(io, read_buffer);
                var writer = pipe.writerStreaming(io, &write_buffer);
                d.handle(&reader.interface, &writer.interface) catch {};
            } else {
                const stream = testing_io.accept(&d.listener, io) orelse return;
                defer stream.close(io);
                if (d.stopping.load(.acquire)) return;
                var reader = unix_socket.unixSocket(stream, io, read_buffer);
                var writer = stream.writer(io, &write_buffer);
                d.handle(&reader.interface, &writer.interface) catch {};
            }
        }
    }

    fn handle(d: *FakeDaemon, reader: *Io.Reader, writer: *Io.Writer) !void {
        const io = d.io;
        var question: std.ArrayList(u8) = .empty;
        defer question.deinit(d.gpa);
        while (true) switch (try pkt_line.read(reader)) {
            .data => |data| try question.appendSlice(d.gpa, data.readForParse()),
            else => break,
        };
        d.mutex.lockUncancelable(io);
        defer d.mutex.unlock(io);
        // A time is the first question's, git's and this package's alike.
        const timed = question.items.len != 0 and for (question.items) |c| {
            if (!std.ascii.isDigit(c)) break false;
        } else true;
        try d.asked.print(d.gpa, "{s}\n", .{if (timed) "<time>" else question.items});
        try writer.writeAll(d.reply);
        try writer.flush();
    }
};

/// A named pipe served as git for Windows' simple-ipc serves its daemon's:
/// a byte pipe of unlimited instances, and the next instance made as soon
/// as a client takes the waiting one, so a client never finds no pipe.
const Pipe = struct {
    gpa: Allocator,
    name: [:0]u16,
    /// The instance the next client connects to.
    waiting: windows.HANDLE,

    const windows = std.os.windows;
    const access_duplex = 3;
    const unlimited_instances = 255;
    extern "kernel32" fn CreateNamedPipeW(name: [*:0]const u16, open_mode: u32, pipe_mode: u32, instances: u32, out_size: u32, in_size: u32, timeout: u32, security: ?*windows.SECURITY_ATTRIBUTES) callconv(.winapi) windows.HANDLE;
    extern "kernel32" fn ConnectNamedPipe(pipe: windows.HANDLE, overlapped: ?*anyopaque) callconv(.winapi) windows.BOOL;
    extern "kernel32" fn FlushFileBuffers(file: windows.HANDLE) callconv(.winapi) windows.BOOL;

    fn listen(gpa: Allocator, name: []const u8) !Pipe {
        const wide = try std.unicode.wtf8ToWtf16LeAllocZ(gpa, name);
        errdefer gpa.free(wide);
        return .{ .gpa = gpa, .name = wide, .waiting = try instance(wide) };
    }

    fn instance(name: [:0]const u16) error{Unexpected}!windows.HANDLE {
        const pipe = CreateNamedPipeW(name, access_duplex, 0, unlimited_instances, 4096, 4096, 0, null);
        if (pipe == windows.INVALID_HANDLE_VALUE) return error.Unexpected;
        return pipe;
    }

    /// The next client's connection, the caller's to hang up.
    fn accept(p: *Pipe) error{Unexpected}!Io.File {
        // A client that came before the wait is connected already.
        if (!ConnectNamedPipe(p.waiting, null).toBool() and windows.GetLastError() != .PIPE_CONNECTED) return error.Unexpected;
        const connected = p.waiting;
        p.waiting = instance(p.name) catch |err| {
            windows.CloseHandle(connected);
            return err;
        };
        return .{ .handle = connected, .flags = .{ .nonblocking = false } };
    }

    /// Waits for the client to read what was written, as git's server
    /// does, then closes the connection.
    fn hangUp(io: Io, pipe: Io.File) void {
        _ = FlushFileBuffers(pipe.handle);
        pipe.close(io);
    }

    fn deinit(p: *Pipe, io: Io) void {
        _ = io;
        windows.CloseHandle(p.waiting);
        p.gpa.free(p.name);
    }
};

/// One repository for git and one for this package, each with
/// `core.fsmonitor=true` and a stand-in daemon.
const Pair = struct {
    gpa: Allocator,
    git: testgit.Repo,
    ours: testgit.Repo,
    git_daemon: *FakeDaemon,
    our_daemon: *FakeDaemon,
    written: i96 = 1_000_000_000,

    fn init(gpa: Allocator, io: Io, pair: *Pair, value: ?[]const u8) !void {
        pair.gpa = gpa;
        pair.written = 1_000_000_000;
        pair.git = try testgit.Repo.init(gpa, io, &.{});
        errdefer pair.git.deinit();
        pair.ours = try testgit.Repo.init(gpa, io, &.{});
        errdefer pair.ours.deinit();
        try pair.writeBoth(io, "a", "a\n");
        try pair.writeBoth(io, "b", "b\n");
        try pair.writeBoth(io, "d/c", "c\n");
        for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| {
            r.defaults = settings;
            try r.exec(io, &.{ "add", "-A" });
            try r.exec(io, &.{ "commit", "-q", "-m", "base" });
            if (value) |v| {
                try r.exec(io, &.{ "config", "core.fsmonitor", v });
            } else {
                // A bare name: no `=`.
                const config = try r.readFile(io, ".git/config");
                defer gpa.free(config);
                const bare = try std.mem.concat(gpa, u8, &.{ config, "[core]\n\tfsmonitor\n" });
                defer gpa.free(bare);
                try r.writeFile(io, ".git/config", bare);
            }
        }
        pair.git_daemon = try FakeDaemon.start(gpa, io, &pair.git);
        errdefer pair.git_daemon.stop();
        pair.our_daemon = try FakeDaemon.start(gpa, io, &pair.ours);
    }

    fn deinit(pair: *Pair) void {
        pair.our_daemon.stop();
        pair.git_daemon.stop();
        pair.ours.deinit();
        pair.git.deinit();
        pair.* = undefined;
    }

    fn answer(pair: *Pair, reply: []const u8) void {
        pair.git_daemon.answer(reply);
        pair.our_daemon.answer(reply);
    }

    fn writeBoth(pair: *Pair, io: Io, path: []const u8, bytes: []const u8) !void {
        pair.written += 1;
        const when: Io.File.SetTimestampsOptions = .{ .modify_timestamp = .{ .new = .{ .nanoseconds = pair.written * std.time.ns_per_s } } };
        for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| {
            try r.writeFile(io, path, bytes);
            try fs.setTimestamps(io, r.dir, path, when);
        }
    }

    /// git's status in its repository and this package's in ours, each
    /// writing its index, then the report, what each index vouches for,
    /// its token and the daemons' questions compared.
    fn status(pair: *Pair, io: Io) !void {
        const gpa = pair.gpa;
        const want = try pair.git.run(io, &.{ "status", "--porcelain", "--untracked-files=no" });
        defer gpa.free(want);
        const got = try ourStatus(gpa, io, &pair.ours);
        defer gpa.free(got);
        try std.testing.expectEqualStrings(want, got);
        const want_valid = try pair.git.run(io, &.{ "ls-files", "-f" });
        defer gpa.free(want_valid);
        const got_valid = try pair.ours.run(io, &.{ "ls-files", "-f" });
        defer gpa.free(got_valid);
        try std.testing.expectEqualStrings(want_valid, got_valid);
        const want_token = try tokenOf(gpa, io, &pair.git);
        defer if (want_token) |t| gpa.free(t);
        const got_token = try tokenOf(gpa, io, &pair.ours);
        defer if (got_token) |t| gpa.free(t);
        try std.testing.expectEqualStrings(want_token orelse "(none)", got_token orelse "(none)");
        const want_asked = try pair.git_daemon.questions(gpa);
        defer gpa.free(want_asked);
        const got_asked = try pair.our_daemon.questions(gpa);
        defer gpa.free(got_asked);
        try std.testing.expectEqualStrings(want_asked, got_asked);
    }
};

/// This package's status in `r`, with the monitor the repository
/// configures, the index written when the monitor's state changed, as
/// git's status writes it.
fn ourStatus(gpa: Allocator, io: Io, r: *testgit.Repo) ![]u8 {
    var repo = try repo_mod.Repository.open(gpa, io, r.dir, .{});
    defer repo.deinit(io);
    var locked_index = try repo.lockIndex(io);
    defer locked_index.deinit(io);
    const index = &locked_index.index;
    var env = try testgit.programEnviron(gpa);
    defer env.deinit();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const source = try fsmonitor.configured(arena.allocator(), io, repo.configuration(), .{ .git_dir = .of(repo.gitDirectory()), .work_tree = .of(repo.workDirectory().?) }, .{ .environ = &env });
    var state = try repo.loadWorktree(io, .{ .filters = .none });
    defer state.deinit(io);
    var result = try worktree.status(gpa, io, repo.workDirectory().?, .{ .index = index, .db = repo.objectDatabase() }, .{
        .rules = state.rules(),
        .head_tree = try repo.headTree(io),
        .untracked = .no,
        .fsmonitor = source,
        .programs = null,
    });
    defer result.deinit();
    if (index.fsmonitor_changed) try locked_index.commit(io);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    for (result.entries) |e| try out.print(gpa, "{c}{c} {s}\n", .{ code(e.staged), code(e.unstaged), e.path });
    return out.toOwnedSlice(gpa);
}

/// How long the control in `missed` waits for git's daemon to record its
/// sentinel, and `delivering` for it to be heard from.
const control_ms = 10_000;

/// A change git's daemon left out of its answer. git's daemon on macOS
/// hears of changes through FSEvents, which a loaded machine's fseventsd
/// can hold back for seconds; the daemon then answers from what it has
/// heard. So the control writes a sentinel and asks the daemon after it,
/// as this package asks, the answer not kept: when the daemon has not
/// recorded it either within `control_ms`, the failure names the system,
/// not the daemon's answer or this package's reading of it. Never a pass.
fn missed(gpa: Allocator, io: Io, r: *testgit.Repo) error{FsEventsBackedUp}!void {
    switch (control(gpa, io, r) catch |err| {
        std.debug.print("git's daemon could not be asked after a control sentinel ({t}); the change was not reported\n", .{err});
        return;
    }) {
        .recorded => |recorded_ms| std.debug.print("git's daemon recorded a control sentinel in {d} ms; the change was not reported\n", .{recorded_ms}),
        .silent => {
            std.debug.print("the system's FSEvents delivered nothing for {d} s (fseventsd backed up): git's daemon did not record a control sentinel written after the change\n", .{control_ms / 1000});
            return error.FsEventsBackedUp;
        },
    }
}

/// What the control measured: its sentinel recorded after so many
/// milliseconds, or nothing within `control_ms`.
const Control = union(enum) { recorded: i64, silent };

/// The sentinel written, then `heard` for it.
fn control(gpa: Allocator, io: Io, r: *testgit.Repo) !Control {
    const start = Io.Clock.awake.now(io);
    try r.writeFile(io, "control", "written\n");
    return heard(gpa, io, r, "control", start);
}

/// git's daemon asked from the index's token, the answer not kept, until it
/// names `path` and vouches for `a`, which no one changed: an answer from
/// what it heard, not the trivial one it gives when it has not heard its
/// own cookie file; `.silent` when none does within `control_ms` of `start`.
fn heard(gpa: Allocator, io: Io, r: *testgit.Repo, path: []const u8, start: Io.Timestamp) !Control {
    var env = try testgit.programEnviron(gpa);
    defer env.deinit();
    while (start.durationTo(Io.Clock.awake.now(io)).toMilliseconds() < control_ms) {
        var repo = try repo_mod.Repository.open(gpa, io, r.dir, .{});
        defer repo.deinit(io);
        var locked_index = try repo.lockIndex(io);
        defer locked_index.deinit(io);
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const source = (try fsmonitor.configured(arena.allocator(), io, repo.configuration(), .{ .git_dir = .of(repo.gitDirectory()), .work_tree = .of(repo.workDirectory().?) }, .{ .environ = &env })).?;
        const index = &locked_index.index;
        try fsmonitor.refresh(gpa, io, repo.workDirectory().?, index, source);
        if (!index.find(path).?.fsmonitor_valid and index.find("a").?.fsmonitor_valid)
            return .{ .recorded = start.durationTo(Io.Clock.awake.now(io)).toMilliseconds() };
        try io.sleep(.fromMilliseconds(100), .awake);
    }
    return .silent;
}

/// Whether git's daemon is heard from within `control_ms`: this package's
/// status run, its answer kept with the index, then the daemon asked from
/// that index's token until an answer leaves `a`, which no one changed,
/// vouched for. git's daemon gives its trivial answer, every path, while it
/// has not seen its own cookie file for the query (`with_lock__wait_for_cookie`
/// in builtin/fsmonitor--daemon.c), so such an answer is one from FSEvents.
fn delivering(gpa: Allocator, io: Io, r: *testgit.Repo) !bool {
    var env = try testgit.programEnviron(gpa);
    defer env.deinit();
    const start = Io.Clock.awake.now(io);
    while (start.durationTo(Io.Clock.awake.now(io)).toMilliseconds() < control_ms) {
        gpa.free(try ourStatus(gpa, io, r));
        var repo = try repo_mod.Repository.open(gpa, io, r.dir, .{});
        defer repo.deinit(io);
        var locked_index = try repo.lockIndex(io);
        defer locked_index.deinit(io);
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const source = (try fsmonitor.configured(arena.allocator(), io, repo.configuration(), .{ .git_dir = .of(repo.gitDirectory()), .work_tree = .of(repo.workDirectory().?) }, .{ .environ = &env })).?;
        const index = &locked_index.index;
        if (!index.find("a").?.fsmonitor_valid) continue;
        try fsmonitor.refresh(gpa, io, repo.workDirectory().?, index, source);
        if (index.find("a").?.fsmonitor_valid) return true;
    }
    return false;
}

fn code(change: worktree.Change) u8 {
    return switch (change) {
        .unmodified => ' ',
        .added => 'A',
        .modified => 'M',
        .deleted => 'D',
        .type_changed => 'T',
        .untracked => '?',
        .ignored => '!',
        .renamed => 'R',
        .copied => 'C',
    };
}

fn tokenOf(gpa: Allocator, io: Io, r: *testgit.Repo) !?[]u8 {
    const git_dir = try r.gitDir(io);
    defer git_dir.close(io);
    var index = try index_mod.Index.read(gpa, io, git_dir, "index", .{ .git_dir = .of(git_dir), .kind = .sha1, .timestamp_resolution = .nanosecond });
    defer index.deinit();
    const t = index.fsmonitor_token orelse return null;
    // A first token is a time, git's and this package's alike.
    for (t) |c| {
        if (!std.ascii.isDigit(c)) break;
    } else if (t.len != 0) return try gpa.dupe(u8, "<time>");
    return try gpa.dupe(u8, t);
}

/// `reply` as the daemon writes it: one data line and a flush.
fn line(comptime data: []const u8) []const u8 {
    return std.fmt.comptimePrint("{x:0>4}", .{data.len + 4}) ++ data ++ "0000";
}

test "git's daemon answers as git takes its answers: tokens, paths, directories, the trivial answer" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var pair: Pair = undefined;
    try Pair.init(gpa, io, &pair, "true");
    defer pair.deinit();

    // The first question is asked with a time, and the answer vouches for
    // everything status then looks at.
    pair.answer(line("t1\x00"));
    try pair.status(io);

    // Two files change and the daemon names one: the other is not seen.
    try pair.writeBoth(io, "a", "a changed\n");
    try pair.writeBoth(io, "d/c", "c changed\n");
    pair.answer(line("t2\x00a\x00"));
    try pair.status(io);

    // A directory, and a last path with no NUL after it.
    pair.answer(line("t3\x00d/\x00b"));
    try pair.status(io);

    // A lone `/`: everything is looked at.
    try pair.writeBoth(io, "b", "b changed\n");
    pair.answer(line("t4\x00/\x00"));
    try pair.status(io);

    // The answer spread over lines, and ended by a delim.
    pair.answer("0007t5\x00" ++ "0006a\x00" ++ "0001");
    try pair.status(io);

    // An empty line ends the answer before the rest.
    try pair.writeBoth(io, "a", "a again\n");
    pair.answer("0007t6\x00" ++ "0004" ++ "0006a\x000000");
    try pair.status(io);
}

test "a daemon that breaks off its answer is no answer: everything looked at, builtin:fake kept" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var pair: Pair = undefined;
    try Pair.init(gpa, io, &pair, "true");
    defer pair.deinit();
    pair.answer(line("t1\x00"));
    try pair.status(io);
    const broken = [_][]const u8{
        // The end of the stream before a flush.
        "0007t2\x00",
        // A length that is not hexadecimal, and `0003`.
        "00x7t2\x000000",
        "0003",
        // Nothing at all.
        "",
    };
    for (broken, 0..) |reply, i| {
        var content: [16]u8 = undefined;
        try pair.writeBoth(io, "b", try std.mem.print(&content, "b {d}\n", .{i}));
        pair.answer(reply);
        try pair.status(io);
        pair.answer(line("again\x00"));
        try pair.status(io);
    }
}

test "core.fsmonitor turns the daemon on and off as git reads it" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const values = [_]?[]const u8{ "true", "TRUE", "yes", "on", "1", "2", "-1", "1k", null, "false", "no", "off", "0", "" };
    for (values) |value| {
        var pair: Pair = undefined;
        try Pair.init(gpa, io, &pair, value);
        defer pair.deinit();
        pair.answer(line("t1\x00"));
        try pair.status(io);
        try pair.writeBoth(io, "a", "a changed\n");
        pair.answer(line("t2\x00a\x00"));
        try pair.status(io);
    }
}

test "with no daemon listening every file is looked at and builtin:fake is kept" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var r = try testgit.Repo.init(gpa, io, &.{});
    defer r.deinit();
    r.defaults = settings;
    try r.writeFile(io, "a", "a\n");
    try r.exec(io, &.{ "add", "-A" });
    try r.exec(io, &.{ "commit", "-q", "-m", "base" });
    try r.exec(io, &.{ "config", "core.fsmonitor", "true" });
    try r.writeFile(io, "a", "a changed\n");
    const report = try ourStatus(gpa, io, &r);
    defer gpa.free(report);
    try std.testing.expectEqualStrings(" M a\n", report);
    const token = (try tokenOf(gpa, io, &r)).?;
    defer gpa.free(token);
    try std.testing.expectEqualStrings("builtin:fake", token);
}

test "with a socket path no daemon can listen on, of any length, every file is looked at" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var r = try testgit.Repo.init(gpa, io, &.{});
    defer r.deinit();
    r.defaults = settings;
    try r.writeFile(io, "a", "a\n");
    try r.exec(io, &.{ "add", "-A" });
    try r.exec(io, &.{ "commit", "-q", "-m", "base" });
    try r.exec(io, &.{ "config", "core.fsmonitor", "true" });
    gpa.free(try ourStatus(gpa, io, &r));
    var repo = try repo_mod.Repository.open(gpa, io, r.dir, .{});
    defer repo.deinit(io);
    var locked_index = try repo.lockIndex(io);
    defer locked_index.deinit(io);
    const index = &locked_index.index;
    // The first length with no room for the zero that ends it, the longest
    // std lets by on every system, and one far past both.
    const room = @typeInfo(@FieldType(std.posix.sockaddr.un, "path")).array.len;
    var path: [200]u8 = @splat('d');
    path[0] = '/';
    for ([_]usize{ room, Io.net.UnixAddress.max_len, path.len }) |length| {
        errdefer std.debug.print("a path of {d}\n", .{length});
        index.find("a").?.fsmonitor_valid = true;
        // An index asks once: each length is a question of its own.
        index.fsmonitor_refreshed = false;
        try fsmonitor.refresh(gpa, io, repo.workDirectory().?, index, .{ .daemon = .{ .git_dir = .of(repo.gitDirectory()), .socket = path[0..length] } });
        try std.testing.expect(!index.find("a").?.fsmonitor_valid);
    }
}

test "git's own daemon, where git has one, answers this package as it answers git" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var r = try testgit.Repo.init(gpa, io, &.{});
    defer r.deinit();
    r.defaults = settings;
    try r.writeFile(io, "a", "a\n");
    try r.writeFile(io, "d/b", "b\n");
    // The sentinel `missed` writes when a change went unreported.
    try r.writeFile(io, "control", "\n");
    try r.exec(io, &.{ "add", "-A" });
    try r.exec(io, &.{ "commit", "-q", "-m", "base" });
    try r.exec(io, &.{ "config", "core.fsmonitor", "true" });
    r.report_failures = false;
    // The daemon keeps its own account of what it saw and answered, in the
    // git directory, where it takes no change of its own as the working
    // tree's: a failure below prints it.
    const top = try r.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(top);
    const trace = try std.Io.Dir.path.join(gpa, &.{ top, ".git", "fsmonitor-trace" });
    defer gpa.free(trace);
    try r.isolated.?.put("GIT_TRACE_FSMONITOR", trace);
    // A git built without the daemon says so, and the test has nothing to
    // hold this package to.
    var started = try r.capture(io, &.{ "fsmonitor--daemon", "start" });
    _ = r.isolated.?.swapRemove("GIT_TRACE_FSMONITOR");
    const running = started.code == 0;
    started.deinit(gpa);
    if (!running) return error.SkipZigTest;
    defer if (r.capture(io, &.{ "fsmonitor--daemon", "stop" })) |stopped| {
        var s = stopped;
        s.deinit(gpa);
    } else |_| {};
    r.report_failures = true;
    errdefer if (r.dir.readFileAlloc(io, ".git/fsmonitor-trace", gpa, .limited(1 << 20))) |text| {
        defer gpa.free(text);
        std.debug.print("git's daemon traced:\n{s}\n", .{text});
    } else |_| {};

    const first = try ourStatus(gpa, io, &r);
    defer gpa.free(first);
    try std.testing.expectEqualStrings("", first);
    const token = (try tokenOf(gpa, io, &r)).?;
    defer gpa.free(token);
    try std.testing.expect(std.mem.startsWith(u8, token, "builtin:") and !std.mem.eql(u8, token, "builtin:fake"));

    // git's `fsmonitor--daemon start` returns once its IPC answers, not
    // once FSEvents delivers to it: a change made before that is never
    // heard (its first cookie unseen, then d/b's write lost; a gate of
    // 30c95bdc). The daemon answers trivially, every path in doubt, until
    // it has seen its own cookie file, made for the query; an answer that
    // vouches for what no one changed proves it delivers before the change.
    if (!try delivering(gpa, io, &r)) {
        std.debug.print("the system's FSEvents delivered nothing for {d} s (fseventsd backed up): git's daemon saw no cookie of its own before the change\n", .{control_ms / 1000});
        return error.FsEventsBackedUp;
    }

    // A change the daemon sees, by this package and then by git reading
    // this package's index. On a loaded Mac FSEvents can hand the daemon a
    // change after the cookie of a query made after it, and the daemon then
    // answers without it (in a run of this test beside a gate, the cookie
    // of the query after d/b's write reached it 3 ms before the write did):
    // the daemon is asked until it names the change, the answer not kept,
    // before either status asks it.
    const changed = Io.Clock.awake.now(io);
    try r.writeFile(io, "d/b", "b changed\n");
    switch (try heard(gpa, io, &r, "d/b", changed)) {
        .recorded => {},
        .silent => {
            std.debug.print("the system's FSEvents delivered nothing for {d} s (fseventsd backed up): git's daemon did not name the change\n", .{control_ms / 1000});
            return error.FsEventsBackedUp;
        },
    }
    // The daemon answers a query once it has seen its own cookie file,
    // made for that query: every change before it is seen by then.
    const report = try ourStatus(gpa, io, &r);
    defer gpa.free(report);
    if (!std.mem.eql(u8, report, " M d/b\n")) try missed(gpa, io, &r);
    try std.testing.expectEqualStrings(" M d/b\n", report);
    const git_report = try r.run(io, &.{ "status", "--porcelain", "--untracked-files=no" });
    defer gpa.free(git_report);
    try std.testing.expectEqualStrings(report, git_report);
}

test "a cancel that lands in the conversation with the daemon is returned, not taken for no answer" {
    // Windows talks to its daemon through a named pipe's file reads and writes.
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    // Where git has no daemon of its own (no `FSMONITOR_DAEMON_BACKEND`, as on
    // FreeBSD) neither git nor this asks one: there is no conversation to cancel.
    if (builtin.target.os.tag != .linux and !builtin.target.os.tag.isDarwin()) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var pair: Pair = undefined;
    try Pair.init(gpa, io, &pair, "true");
    defer pair.deinit();
    pair.answer(line("t1\x00"));
    const Ask = struct {
        pair: *Pair,
        pub fn run(a: *@This(), run_io: Io) !void {
            const report = try ourStatus(std.testing.allocator, run_io, &a.pair.ours);
            std.testing.allocator.free(report);
        }
    };
    var ask: Ask = .{ .pair = &pair };
    try testing_io.eachCallCanceled(gpa, io, &ask, .net_write);
    try testing_io.eachCallCanceled(gpa, io, &ask, .net_read);
}

const testing_io = @import("../testing/io.zig");
const unix_socket = @import("../fs/unix_socket.zig");
