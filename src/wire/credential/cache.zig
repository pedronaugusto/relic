//! git's `credential-cache`, in process: credentials held in memory by a
//! daemon on a unix socket, for as long as each was stored for.
//!
//! The client is git's `credential-cache`: it connects to the socket,
//! writes `action=<action>` and `timeout=<seconds>` and then the helper's
//! input, shuts its side, and reads what the daemon answers to its end.
//! With no daemon there, `get` and `erase` answer nothing, as git's do; a
//! `store` starts one, which git does by running `git
//! credential-cache--daemon` and which a library cannot do for its caller:
//! the caller names how one starts (`credential.Options.cache_daemon`).
//!
//! The daemon is `cache/daemon.zig`'s.

const Self = @This();

const std = @import("std");
const aegis = @import("aegis");
const fs = @import("../../fs/fs.zig");
const unix_socket = @import("../../fs/unix_socket.zig");
const SecretBytes = aegis.SecretBytes;
const reactor = @import("reactor");
const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const Error = error{
    /// The socket cannot be reached for a reason other than no daemon
    /// listening there: git's "unable to connect to cache daemon".
    CacheUnreachable,
    /// The daemon's conversation broke: git's "unable to write to cache
    /// daemon" or "read error from cache daemon".
    CacheConversationFailed,
} || Allocator.Error || Io.Cancelable;

/// How a daemon starts where a `store` finds none listening. git runs
/// `git credential-cache--daemon <socket>` and waits until it listens;
/// relic leaves it to the caller, which may run `cache/daemon.zig`'s `Daemon`
/// on a task of its own (its `InProcess`) or start a process. A node its
/// owner embeds, found again from the node by `@fieldParentPtr`.
pub const Starter = struct {
    vtable: *const VTable,

    pub const VTable = struct {
        /// Start a daemon at `socket`, an absolute path, returning once it
        /// listens.
        start: *const fn (starter: *Starter, io: Io, socket: []const u8) StartError!void,
    };

    pub fn start(starter: *Starter, io: Io, socket: []const u8) StartError!void {
        return starter.vtable.start(starter, io, socket);
    }
};

pub const StartError = error{
    /// git's "cache daemon did not start".
    CacheDaemonNotStarted,
} || Allocator.Error || Io.Cancelable;

/// What a client asks.
pub const Action = enum { get, store, erase, exit };

/// The seconds a credential is held for when the helper names none:
/// git's `--timeout` default.
pub const default_timeout: i32 = 900;

/// The most a request or an answer may hold; git reads any length.
pub const max_request = 1 << 20;

/// git's `get_socket_path`: `~/.git-credential-cache/socket` when that
/// directory is there, else `$XDG_CACHE_HOME/git/credential/socket`
/// (`~/.cache/git/credential/socket` without it); `null` with no home to
/// name either. `arena`'s.
pub fn defaultSocket(arena: Allocator, io: Io, environ: *const std.process.Environ.Map) (Allocator.Error || Io.Cancelable)!?[]const u8 {
    const home = environ.get("HOME");
    if (home) |h| {
        const old = try fs.beneath(arena, h, ".git-credential-cache");
        if (fs.statFollowing(io, .cwd(), old)) |st| {
            if (st.kind == .directory) return try fs.beneath(arena, old, "socket");
        } else |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => {},
        }
    }
    if (environ.get("XDG_CACHE_HOME")) |xdg| if (xdg.len != 0) {
        return try fs.beneath(arena, xdg, "git/credential/socket");
    };
    const h = home orelse return null;
    return try fs.beneath(arena, h, ".cache/git/credential/socket");
}

/// What a client sends.
pub const Request = struct {
    action: Action,
    /// The seconds to hold a stored credential for.
    timeout: i32 = default_timeout,
    /// The helper's input, as git relays it.
    input: []const u8,
};

/// Whether `text` holds all of a request git's daemon reads: its
/// `read_request` stops at a first line that is no `action=` and a second
/// that is no `timeout=`, and its `credential_read` at a blank line or one
/// with no `=`. A line counts once its newline has come.
pub fn requestEnded(text: []const u8) bool {
    return endFrom(text, 0) != null;
}

/// Where the request that `text` holds from its line `first` on ends, past
/// the line it ends with; `null` where it does not end in `text`.
fn endFrom(text: []const u8, first: usize) ?usize {
    var rest = text;
    var index: usize = first;
    while (std.mem.findScalar(u8, rest, '\n')) |nl| : (index += 1) {
        const line = rest[0..nl];
        rest = rest[nl + 1 ..];
        switch (index) {
            0 => if (!std.mem.startsWith(u8, line, "action=")) return text.len - rest.len,
            1 => if (!std.mem.startsWith(u8, line, "timeout=")) return text.len - rest.len,
            else => {
                const trimmed = std.mem.trimEnd(u8, line, "\r");
                if (trimmed.len == 0 or std.mem.findScalar(u8, trimmed, '=') == null) return text.len - rest.len;
            },
        }
    }
    return null;
}

/// How a request went to the daemon (`writeRequest`).
pub const Sent = enum {
    /// All of it.
    whole,
    /// The daemon closed before all of it went: it read what it would of
    /// it, as git's stops reading at the end of a credential, and its
    /// answer, or none, is there to read.
    closed,
};

/// `req` written to a daemon on `stream`, ending itself where it does not
/// already: a blank line after the last line, the end of a credential,
/// which the daemon's `credential_read` stops at. git's client sends none
/// and ends its request by its shutdown alone; a daemon that never saw that
/// end read on as this read its answer, the two waiting on each other (a
/// hardened-tsan gate of 9c2ce886 on macOS, git 2.56.1's daemon). Nothing
/// goes past the end, whatever the input holds there: a daemon stops reading
/// at the end and closes, a byte sent after it can find the socket closed,
/// and one the daemon leaves unread resets the connection as it closes, which
/// on Windows takes away an answer the client has not read yet.
pub fn writeRequest(io: Io, stream: Io.net.Stream, req: Request) Self.Error!Sent {
    const ends = endFrom(req.input, 2);
    const asked = req.input[0 .. ends orelse req.input.len];
    const end: []const u8 = if (ends != null)
        ""
    else if (req.input.len == 0 or req.input[req.input.len - 1] == '\n')
        "\n"
    else
        "\n\n";
    // No buffer of the writer's, which would hold a copy of the input: the
    // input goes to the daemon from where it is.
    var w = stream.writer(io, &.{});
    const sent: aegis.io.WriteEnd = .fromStream(&w);
    (write: {
        sent.writer().print("action={t}\ntimeout={d}\n", .{ req.action, req.timeout }) catch |e| break :write e;
        sent.writer().writeAll(asked) catch |e| break :write e;
        sent.writer().writeAll(end) catch |e| break :write e;
        sent.writer().flush() catch |e| break :write e;
    }) catch |err| return switch (sent.settle(err)) {
        error.Canceled => error.Canceled,
        error.WriteFailed => if (sent.failure()) |cause| switch (cause) {
            // The daemon gone from its end of the socket: std's EPIPE,
            // reactor's on io_uring, and a reset where it closed with what
            // it did not read.
            error.SocketUnconnected, error.BrokenPipe, error.ConnectionResetByPeer => .closed,
            else => error.CacheConversationFailed,
        } else error.CacheConversationFailed,
    };
    return .whole;
}

/// git's `send_request`: `req` to the daemon at `socket`, and what it
/// answers, `gpa`'s and wiped when it is let go; `null` when no daemon
/// listens there (the socket is not there, or refuses), which git's
/// `do_cache` passes over.
pub fn request(gpa: Allocator, io: Io, socket: []const u8, req: Request) Self.Error!?SecretBytes {
    const address = Io.net.UnixAddress.init(socket) catch return error.CacheUnreachable;
    var stream = reactor.net.connectUnix(io, &address) catch |err| switch (err) {
        // Winsock's ENETDOWN for a directory missing on the way, which git
        // for Windows' `connection_fatally_broken` takes for no daemon, is
        // reactor's FileNotFound.
        error.FileNotFound, error.ConnectionRefused => return null,
        error.Canceled => return error.Canceled,
        else => return error.CacheUnreachable,
    };
    defer stream.deinit(io);
    // A daemon that has read all it will and closed already leaves the
    // socket unconnected, and its answer, or none, is still there to read,
    // as git's `send_request` reads it. Any other failure is the
    // conversation's.
    if (try writeRequest(io, stream.borrow().*, req) == .whole) stream.borrow().shutdown(io, .send) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        error.SocketUnconnected, error.ConnectionResetByPeer => {},
        else => return error.CacheConversationFailed,
    };

    // Room for a usual answer, so it seldom grows.
    var answer = try SecretBytes.init(gpa, 256);
    errdefer answer.deinit(gpa);
    {
        var into = SecretBytes.Writer.init(&answer, gpa);
        // No buffer of the reader's: each read lands in `answer`'s own
        // storage, wiped as it grows and when it is let go. None waits, for
        // a request that did not all go was not shut either.
        var r = unix_socket.unixSocket(stream.borrow().*, io, &.{});
        const answered: aegis.io.ReadEnd = .fromStream(&r);
        // One byte past the most an answer may be says it is longer.
        while (into.interface.end <= max_request) {
            _ = answered.reader().stream(&into.interface, Io.Limit.limited(max_request + 1 - into.interface.end)) catch |err| switch (err) {
                error.EndOfStream => break,
                error.ReadFailed => switch (answered.settle(error.ReadFailed)) {
                    error.Canceled => return error.Canceled,
                    // The daemon closing on its side ends the answer: git's
                    // `connection_closed`. FreeBSD calls the socket
                    // unconnected where the daemon ended before it accepted
                    // this client; git there takes that for a failure.
                    error.ReadFailed => if (answered.failure()) |cause| switch (cause) {
                        error.ConnectionResetByPeer, error.SocketUnconnected => break,
                        else => return error.CacheConversationFailed,
                    } else return error.CacheConversationFailed,
                },
                // The writer fails only for want of memory.
                error.WriteFailed => return error.OutOfMemory,
            };
        } else return error.CacheConversationFailed;
        into.interface.flush() catch return error.OutOfMemory;
    }
    return answer;
}

const builtin = @import("builtin");
const shakedown = @import("shakedown");
const testing_io = @import("../../testing/io.zig");
const expect = @import("shakedown").expect;

/// An `Io` whose reads of a socket fail: std's as `failure`, and on Windows
/// `unix_socket.readUnix`'s that found nothing there, as the driver's `answer`.
const FailedReads = struct {
    failure: Io.Operation.NetRead.Error,
    answer: if (windows) Io.Operation.DeviceIoControl.Result else void,

    const windows = builtin.target.os.tag == .windows;
    const Layer = shakedown.Layer(FailedReads, .{ .operate = operate });

    fn operate(userdata: ?*anyopaque, operation: Io.Operation) Io.Cancelable!Io.Operation.Result {
        const l = Layer.of(userdata);
        if (operation == .net_read) return .{ .net_read = l.state.failure };
        const result = try l.base.vtable.operate(l.base.userdata, operation);
        if (windows) if (result == .device_io_control and result.device_io_control.u.Status == .DEVICE_NOT_READY) return .{ .device_io_control = l.state.answer };
        return result;
    }
};

/// A daemon that lets a client go with no answer.
fn letGo(server: *Io.net.Server, io: Io) anyerror!void {
    const client = try server.accept(io);
    client.close(io);
}

test "a daemon gone before it answered is no answer, whether the read is reset or finds the socket unconnected" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(base);
    const socket = try Io.Dir.path.join(gpa, &.{ base, "sock" });
    defer gpa.free(socket);
    // Its backlog takes the client and the request.
    const address = try Io.net.UnixAddress.init(socket);
    var server = try address.listen(io, .{});
    defer server.deinit(io);
    // Where a read is made only of what is there, the end has to be.
    const lets_go = unix_socket.unix_read_misses_end and !FailedReads.windows;
    for ([_]FailedReads{
        .{ .failure = error.ConnectionResetByPeer, .answer = if (FailedReads.windows) .{ .u = .{ .Status = .CONNECTION_RESET }, .Information = 0 } },
        .{ .failure = error.SocketUnconnected, .answer = if (FailedReads.windows) .{ .u = .{ .Status = .REMOTE_DISCONNECT }, .Information = 0 } },
        .{ .failure = error.NetworkDown, .answer = if (FailedReads.windows) .{ .u = .{ .Status = .IO_TIMEOUT }, .Information = 0 } },
    }) |failed| {
        var layer: FailedReads.Layer = .init(io, failed);
        var daemon: ?Io.Future(anyerror!void) = if (lets_go) try io.concurrent(letGo, .{ &server, io }) else null;
        defer if (daemon) |*d| d.cancel(io) catch {};
        const answered = request(gpa, layer.io(), socket, .{ .action = .get, .input = "protocol=https\nhost=example.com\n" });
        if (failed.failure == error.NetworkDown) {
            try expect.failure(error.CacheConversationFailed, answered);
            continue;
        }
        var answer = (try answered).?;
        defer answer.deinit(gpa);
        try std.testing.expectEqualStrings("", answer.expose());
    }
}

/// A daemon that answers a client before it has read anything of it, and
/// lets it go.
fn answerFirst(server: *Io.net.Server, io: Io) anyerror!void {
    const client = try server.accept(io);
    defer client.close(io);
    var w = client.writer(io, &.{});
    try w.interface.writeAll("username=ada\n");
}

test "a daemon gone before all of a request went is read for the answer it left" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(base);
    const socket = try Io.Dir.path.join(gpa, &.{ base, "sock" });
    defer gpa.free(socket);
    const address = try Io.net.UnixAddress.init(socket);
    var server = try address.listen(io, .{});
    defer server.deinit(io);
    // The client's first write fails, so nothing is left unread as the
    // daemon closes, and its answer is there on every system.
    for ([_]anyerror{ error.SocketUnconnected, error.ConnectionResetByPeer }) |failure| {
        const plan = [_]shakedown.IoPlan.Entry{.{ .at = .{ .nth = .{ .call = .net_write, .n = 1 } }, .fault = .{ .fail = failure }, .times = 1 }};
        const faults = try shakedown.FaultIo.init(gpa, io, .{ .plan = &plan });
        defer faults.deinit();
        var daemon = try io.concurrent(answerFirst, .{ &server, io });
        const answered = request(gpa, faults.io(), socket, .{ .action = .get, .input = "protocol=https\nhost=example.com\n" });
        try daemon.await(io);
        var answer = (try answered).?;
        defer answer.deinit(gpa);
        try std.testing.expectEqualStrings("username=ada\n", answer.expose());
    }
}

test "no read waits for the answer to a request that did not all go, where such a read can miss the end" {
    if (!unix_socket.unix_read_misses_end) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(base);
    const socket = try Io.Dir.path.join(gpa, &.{ base, "sock" });
    defer gpa.free(socket);
    const address = try Io.net.UnixAddress.init(socket);
    var server = try address.listen(io, .{});
    defer server.deinit(io);
    var layer: testing_io.EarlyReads = .init(io, .{});
    const plan = [_]shakedown.IoPlan.Entry{.{ .at = .{ .nth = .{ .call = .net_write, .n = 1 } }, .fault = .{ .fail = error.ConnectionResetByPeer }, .times = 1 }};
    const faults = try shakedown.FaultIo.init(gpa, layer.io(), .{ .plan = &plan });
    defer faults.deinit();
    var daemon = try io.concurrent(testing_io.answerThenClose, .{ &server, io, &layer, "username=ada\n" });
    defer daemon.cancel(io) catch {};
    var answer = (try request(gpa, faults.io(), socket, .{ .action = .get, .input = "protocol=https\nhost=example.com\n" })).?;
    defer answer.deinit(gpa);
    try std.testing.expectEqualStrings("username=ada\n", answer.expose());
    try daemon.await(io);
    try testing_io.expectNoneWaited(&layer);
}

test "a cancel that lands in finding the default socket is returned, not taken for no directory" {
    const gpa = std.testing.allocator;
    var home = std.testing.tmpDir(.{});
    defer home.cleanup();
    try home.dir.createDirPath(std.testing.io, ".git-credential-cache");
    const home_path = try home.dir.realPathFileAlloc(std.testing.io, ".", gpa);
    defer gpa.free(home_path);
    var environ: std.process.Environ.Map = .init(gpa);
    defer environ.deinit();
    try environ.put("HOME", home_path);
    const Find = struct {
        environ: *const std.process.Environ.Map,
        pub fn setUp(_: *@This(), _: *shakedown.FaultIo) !void {}
        pub fn run(f: *@This(), io: Io) !void {
            var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
            defer arena.deinit();
            _ = try defaultSocket(arena.allocator(), io, f.environ);
        }
        pub fn check(_: *@This(), io: Io, result: anyerror!void, injected: ?shakedown.Injected) !void {
            try testing_io.cancelKept(io, result, injected);
        }
        pub fn tearDown(_: *@This()) void {}
    };
    var find: Find = .{ .environ = &environ };
    try testing_io.everyCancel(gpa, std.testing.io, &find);
}
