//! A native stand-in for ssh in the test suite. It records the original
//! arguments, answers git's configuration probe, and runs the remote command
//! locally with its standard streams inherited.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const conduit = @import("conduit");
const testprogram = @import("program.zig");

/// Answer an SSH probe or run the requested Git service locally.
pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len == 0) return error.MissingProgramName;
    // The grandchild `refuse-held` leaves behind: it holds the standard
    // error it inherited until the test connects to the socket named
    // after it, and its end closes that connection.
    if (args.len == 3 and std.mem.eql(u8, args[1], "--hold-stderr")) return holdStderr(io, args[2]);
    const executable = try std.process.executablePathAlloc(io, arena);
    const fixture = try Fixture.read(arena, io, executable);
    try logInvocation(arena, io, init.environ_map, executable, args, fixture);
    try act(io, executable, fixture);
    // `hang`: an ssh that refuses OpenSSH's `-G` probe and then never
    // answers, for half a minute, as a host that accepts and says nothing.
    if (fixture.is("hang")) {
        for (args[1..]) |arg| if (std.mem.eql(u8, arg, "-G")) std.process.exit(1);
        try io.sleep(.fromSeconds(30), .awake);
        return;
    }

    if (fixture.is("daemon")) return serveDaemon(arena, io, init.environ_map, executable, fixture.message);

    const at = commandStart(args) orelse return;
    const control = try Control.of(arena, io, args);
    var line: std.ArrayList(u8) = .empty;
    for (args[at..], 0..) |arg, i| {
        if (i != 0) try line.append(arena, ' ');
        try line.appendSlice(arena, arg);
    }
    const words = try parseWords(arena, line.items);
    if (words.len == 0) return;
    const command = try localCommand(arena, io, init.environ_map, executable, words);
    try run(arena, io, init.environ_map, executable, command);
    if (control) |c| if (c.master) try c.outlast(arena, io, executable);
}

/// The session several of these share, as OpenSSH's `ControlMaster` has it:
/// the master carries the others, and ends after its own command only once
/// they have. Each of the others holds a shared lock on
/// `<ControlPath>.sharers` for as long as it runs.
const Control = struct {
    master: bool,
    sharers: Io.File,

    /// What the arguments ask for; null when they share nothing.
    fn of(arena: Allocator, io: Io, args: []const []const u8) !?Control {
        var master: ?bool = null;
        var path: ?[]const u8 = null;
        for (args[1..]) |arg| {
            if (std.mem.eql(u8, arg, "-oControlMaster=yes")) master = true;
            if (std.mem.eql(u8, arg, "-oControlMaster=no")) master = false;
            if (std.mem.startsWith(u8, arg, "-oControlPath=")) path = arg["-oControlPath=".len..];
        }
        const is_master = master orelse return null;
        const name = try arena.print("{s}.sharers", .{path orelse return null});
        const file = try Io.Dir.cwd().createFile(io, name, .{ .truncate = false, .read = true });
        if (!is_master) try file.lock(io, .shared);
        return .{ .master = is_master, .sharers = file };
    }

    /// Wait for the others to end. A master nobody lets go of gives up after
    /// ten seconds and leaves `<executable>.outlived` to say so, where ssh
    /// would wait on.
    fn outlast(c: Control, arena: Allocator, io: Io, executable: []const u8) !void {
        for (0..200) |_| {
            if (try c.sharers.tryLock(io, .exclusive)) return;
            try io.sleep(.fromMilliseconds(50), .awake);
        }
        try Io.Dir.cwd().writeFile(io, .{ .sub_path = try arena.print("{s}.outlived", .{executable}), .data = "" });
    }
};

/// What the test asked of this run, from `<executable>.fixture`: a mode on
/// the first line, the message to say on the second (for `daemon`, the
/// base path), and for `refuse-held` the file that releases its grandchild
/// on the third. No file is the plain mode.
const Fixture = struct {
    mode: []const u8,
    message: []const u8,
    release: []const u8,

    fn read(arena: Allocator, io: Io, executable: []const u8) !Fixture {
        const fixture_path = try arena.print("{s}.fixture", .{executable});
        const fixture = Io.Dir.cwd().readFileAlloc(io, fixture_path, arena, .limited(4096)) catch |err| switch (err) {
            error.FileNotFound => "",
            else => return err,
        };
        const mode = std.mem.sliceTo(fixture, '\n');
        var lines = std.mem.splitScalar(u8, if (mode.len < fixture.len) fixture[mode.len + 1 ..] else "", '\n');
        const message = std.mem.trimEnd(u8, lines.next() orelse "", "\r");
        const release = std.mem.trimEnd(u8, lines.next() orelse "", "\r");
        return .{ .mode = mode, .message = message, .release = release };
    }

    fn is(f: Fixture, mode: []const u8) bool {
        return std.mem.eql(u8, f.mode, mode);
    }
};

/// Append the arguments to `<stem>.log`, each in brackets, with the agent
/// and home this saw when the mode is about authentication.
fn logInvocation(arena: Allocator, io: Io, environ: *const std.process.Environ.Map, executable: []const u8, args: []const []const u8, fixture: Fixture) !void {
    const stem = if (std.ascii.endsWithIgnoreCase(executable, ".exe")) executable[0 .. executable.len - 4] else executable;
    const log_name = try arena.print("{s}.log", .{stem});
    const log = try Io.Dir.cwd().createFile(io, log_name, .{ .truncate = false, .read = true });
    defer log.close(io);
    var entry: std.ArrayList(u8) = .empty;
    for (args[1..]) |arg| try entry.print(arena, "[{s}]", .{arg});
    if (fixture.is("auth") or fixture.is("refuse") or fixture.is("refuse-held")) {
        try entry.print(arena, " agent={s} home={s}", .{
            environ.get("SSH_AUTH_SOCK") orelse "",
            environ.get("HOME") orelse "",
        });
    }
    try entry.append(arena, '\n');
    try log.writePositionalAll(io, entry.items, try log.length(io));
}

/// Say the fixture's message for `warn`, `refuse` and `refuse-held`, and
/// end here, as ssh refusing the connection, for the last two.
fn act(io: Io, executable: []const u8, fixture: Fixture) !void {
    const held = fixture.is("refuse-held");
    if (!(fixture.is("warn") or fixture.is("refuse") or held)) return;
    var stderr_buf: [4096]u8 = undefined;
    var stderr = Io.File.stderr().writerStreaming(io, &stderr_buf);
    try stderr.interface.print("{s}\n", .{fixture.message});
    try stderr.interface.flush();
    if (held) {
        // As an ssh ControlMaster does: something started here keeps
        // the standard error open after this program has ended. It
        // leaves the conversation's two pipes alone, as the master
        // does; a Windows child would otherwise inherit them too.
        if (builtin.target.os.tag == .windows) {
            _ = SetHandleInformation(Io.File.stdin().handle, handle_flag_inherit, 0);
            _ = SetHandleInformation(Io.File.stdout().handle, handle_flag_inherit, 0);
        }
        // std's spawn, where the rest of this is conduit's: this program
        // ends first, and on Windows the job conduit holds a child in
        // ends one that was not waited for.
        var grandchild = try std.process.spawn(io, .{
            .argv = &.{ executable, "--hold-stderr", fixture.release },
            .stdin = .ignore,
            .stdout = .pipe,
            .stderr = .inherit,
        });
        // Ended only once it listens, so the test's release finds it.
        var ready_buf: [16]u8 = undefined;
        var ready = grandchild.stdout.?.readerStreaming(io, &ready_buf);
        // A grandchild that failed to listen ends the pipe unsaid; the
        // test then finds no one to release.
        _ = ready.interface.takeDelimiterExclusive('\n') catch null;
    }
    if (fixture.is("refuse") or held) std.process.exit(255);
}

/// Where the remote command starts in ssh's arguments, past the options
/// and the host; null for git's `-G` probe or when there is no command.
fn commandStart(args: []const []const u8) ?usize {
    var at: usize = 1;
    while (at < args.len) {
        const arg = args[at];
        if (std.mem.eql(u8, arg, "-G")) return null;
        if (std.mem.eql(u8, arg, "-o") or std.mem.eql(u8, arg, "-p") or std.mem.eql(u8, arg, "-P") or
            std.mem.eql(u8, arg, "-i") or std.mem.eql(u8, arg, "-J") or std.mem.eql(u8, arg, "-F"))
        {
            at += 2;
        } else if (std.mem.startsWith(u8, arg, "-")) {
            at += 1;
        } else break;
    }
    if (at >= args.len) return null;
    at += 1; // The host is deliberately ignored.
    if (at >= args.len) return null;
    std.debug.assert(at >= 2);
    std.debug.assert(at < args.len);
    return at;
}

/// The local program and arguments for the remote command's `words`: a
/// `git-<service>` runs as `git <service>`, a Windows drive path loses the
/// leading slash, and `git-lfs-transfer` is the helper beside this one when
/// there is one.
fn localCommand(arena: Allocator, io: Io, environ: *const std.process.Environ.Map, executable: []const u8, words: []const []const u8) ![]const []const u8 {
    var command: std.ArrayList([]const u8) = .empty;
    if (std.mem.startsWith(u8, words[0], "git-") and
        (std.mem.eql(u8, words[0], "git-upload-pack") or
            std.mem.eql(u8, words[0], "git-receive-pack") or
            std.mem.eql(u8, words[0], "git-upload-archive")))
    {
        try command.appendSlice(arena, &.{ try testprogram.path(arena, io, environ, "git"), words[0]["git-".len..] });
        try command.appendSlice(arena, words[1..]);
    } else try command.appendSlice(arena, words);
    if (builtin.target.os.tag == .windows and command.items.len > 1) {
        const last = command.items.len - 1;
        const remote_path = command.items[last];
        if (remote_path.len >= 3 and remote_path[0] == '/' and std.ascii.isAlphabetic(remote_path[1]) and remote_path[2] == ':')
            command.items[last] = remote_path[1..];
    }
    if (std.mem.eql(u8, words[0], "git-lfs-transfer")) {
        const sibling = try std.Io.Dir.path.join(arena, &.{ std.Io.Dir.path.dirname(executable) orelse ".", if (builtin.target.os.tag == .windows) "git-lfs-transfer.exe" else "git-lfs-transfer" });
        if (Io.Dir.cwd().openFile(io, sibling, .{})) |file| {
            file.close(io);
            command.items[0] = sibling;
        } else |_| {}
    }
    command.items[0] = try testprogram.path(arena, io, environ, command.items[0]);
    return command.items;
}

/// Run `command` with this program's streams, its standard input copied to
/// `<executable>.capture` when that file names where, and end with its
/// status: 127 when it cannot be found, 255 when it did not exit.
fn run(arena: Allocator, io: Io, environ: *const std.process.Environ.Map, executable: []const u8, command: []const []const u8) !void {
    const capture_sidecar = try arena.print("{s}.capture", .{executable});
    const capture = Io.Dir.cwd().readFileAlloc(io, capture_sidecar, arena, .limited(4096)) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };
    var child = conduit.Child.spawn(arena, io, .{
        .argv = command,
        .environ = environ,
        .stdio = .{ .streams = .{ .stdin = if (capture == null) .inherit else .pipe } },
    }) catch |err| {
        if (err == error.FileNotFound) std.process.exit(127);
        return err;
    };
    defer child.deinit(io);
    var feeding: ?Io.Future(void) = null;
    if (capture) |path| feeding = try io.concurrent(teeStdin, .{ io, child.takeStdin().?, path });
    defer if (feeding) |*task| task.cancel(io);
    const status = testprogram.status(try child.wait(io));
    if (feeding) |*task| task.await(io);
    if (status != 0) std.process.exit(status);
}

/// `daemon`: a `core.gitProxy` program, run with the host and the port,
/// which serves the conversation on its standard streams with
/// `git daemon --inetd` under `base`, and ends with its status. What the
/// daemon logs goes to `<executable>.daemon`, the last run's alone, never
/// to the test's standard error.
fn serveDaemon(arena: Allocator, io: Io, environ: *const std.process.Environ.Map, executable: []const u8, base: []const u8) !void {
    const log = try Io.Dir.cwd().createFile(io, try arena.print("{s}.daemon", .{executable}), .{});
    defer log.close(io);
    const git = try testprogram.path(arena, io, environ, "git");
    var child = try conduit.Child.spawn(arena, io, .{
        .argv = &.{ git, "daemon", "--inetd", "--verbose", "--export-all", try arena.print("--base-path={s}", .{base}) },
        .environ = environ,
        .stderr_to = .of(log),
    });
    defer child.deinit(io);
    const status = testprogram.status(try child.wait(io));
    if (status != 0) std.process.exit(status);
}

const handle_flag_inherit: std.os.windows.DWORD = 1;
extern "kernel32" fn SetHandleInformation(handle: std.os.windows.HANDLE, mask: std.os.windows.DWORD, flags: std.os.windows.DWORD) callconv(.winapi) std.os.windows.BOOL;

/// Hold the inherited standard error until the test connects to the
/// socket at `release`, saying on standard output once it listens; the
/// connection closes when this process has ended, which the test waits for.
fn holdStderr(io: Io, release: []const u8) !void {
    const address = try Io.net.UnixAddress.init(release);
    var server = try address.listen(io, .{});
    var ready = Io.File.stdout().writerStreaming(io, &.{});
    try ready.interface.writeAll("ready\n");
    Io.File.stdout().close(io);
    _ = try server.accept(io);
    Io.Dir.cwd().deleteFile(io, release) catch {};
    std.process.exit(0);
}

fn teeStdin(io: Io, owned_pipe: conduit.OwnedFile, path: []const u8) void {
    var pipe = owned_pipe;
    defer pipe.deinit(io);
    const log = Io.Dir.cwd().createFile(io, path, .{ .truncate = false, .read = true }) catch return;
    defer log.close(io);
    var input_buf: [8192]u8 = undefined;
    var input = Io.File.stdin().readerStreaming(io, &input_buf);
    var pipe_buf: [8192]u8 = undefined;
    var output = pipe.borrow().writerStreaming(io, &pipe_buf);
    while (true) {
        input.interface.fillMore() catch break;
        const chunk = input.interface.buffered();
        if (chunk.len == 0) break;
        log.writePositionalAll(io, chunk, log.length(io) catch return) catch return;
        output.interface.writeAll(chunk) catch return;
        output.interface.flush() catch return;
        input.interface.tossBuffered();
    }
}

fn parseWords(arena: Allocator, line: []const u8) ![]const []const u8 {
    var words: std.ArrayList([]const u8) = .empty;
    var word: std.ArrayList(u8) = .empty;
    const Quote = enum { none, single, double };
    var quote: Quote = .none;
    var began = false;
    var i: usize = 0;
    while (i < line.len) : (i += 1) {
        const c = line[i];
        if (quote == .none and (c == ' ' or c == '\t')) {
            if (began) {
                try words.append(arena, try word.toOwnedSlice(arena));
                began = false;
            }
            continue;
        }
        if (c == '\'' and quote != .double) {
            quote = if (quote == .single) .none else .single;
            began = true;
            continue;
        }
        if (c == '"' and quote != .single) {
            quote = if (quote == .double) .none else .double;
            began = true;
            continue;
        }
        if (c == '\\' and quote != .single and i + 1 < line.len and
            (line[i + 1] == '\\' or line[i + 1] == '\'' or line[i + 1] == '"' or line[i + 1] == ' '))
        {
            i += 1;
            try word.append(arena, line[i]);
            began = true;
            continue;
        }
        try word.append(arena, c);
        began = true;
    }
    if (quote != .none) return error.UnclosedQuote;
    if (began) try words.append(arena, try word.toOwnedSlice(arena));
    return words.toOwnedSlice(arena);
}
