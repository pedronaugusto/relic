//! git's `credential-cache--daemon`: credentials held in memory, on a
//! unix socket of the daemon's own, for as long as each was stored for.
//!
//! `Daemon.listen` makes the socket's directory, readable by its owner
//! alone, refused when it is looser, and binds the socket; `Daemon.run`
//! answers clients one at a time until it is told `exit` or has held
//! nothing for thirty seconds, and however it ends closes the socket and
//! wipes what it holds. It keeps time by the `Io` it runs on.
//! `InProcess` runs daemons on tasks of this process, as the `Starter` the
//! credential options take.

const std = @import("std");
const expect = @import("shakedown").expect;
const builtin = @import("builtin");
const aegis = @import("aegis");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const parts_mod = @import("../parts.zig");
const cache = @import("../cache.zig");
const unix_socket = @import("../../../fs/unix_socket.zig");
const credential = @import("../../credential.zig");
const decimal = @import("../../../text.zig").decimal;
const date = @import("../../../text.zig").date;
const fs = @import("../../../fs/fs.zig");

const Session = credential.Session;
const Action = cache.Action;
const max_request = cache.max_request;

pub const Error = ListenError || RunError;

/// How a running daemon ends other than as it should: a request git's
/// daemon dies on, as `error.InvalidCredentialAnswer`, or no second task
/// to wait for a client beside its clock.
pub const RunError = Allocator.Error || Io.Cancelable || Io.ConcurrentError || error{InvalidCredentialAnswer};

pub const ListenError = error{
    /// git's "socket directory must be an absolute path".
    SocketPathNotAbsolute,
    /// The socket's directory is readable or writable by others: git's
    /// "The permissions on your socket directory are too loose".
    SocketDirectoryTooOpen,
    /// git's "unable to bind to '<path>'", the path too long among the
    /// reasons.
    CacheSocketUnbound,
} || Allocator.Error || Io.Cancelable || Io.Dir.CreateDirPathError || Io.Dir.StatFileError;

/// The seconds a daemon holding nothing waits for one before it ends, and
/// waits again whenever a credential leaves it.
const grace_seconds: i64 = 30;

/// Whether a directory has a mode its owner alone may read: not on
/// Windows, where git's own check sees no such bits.
const owner_only = builtin.target.os.tag != .windows;

/// The socket's directory as git makes it, its owner's alone.
const private_dir: Io.File.Permissions = if (owner_only) .fromMode(0o700) else .default_dir;

/// One credential the daemon holds: git's `credential_cache_entry`.
const Entry = struct {
    item: Session,
    /// Seconds since the epoch; zero once erased.
    expiration: i64,
};

/// git's `credential-cache--daemon`, on a socket of its own.
pub const Daemon = struct {
    pub const Error = ListenError || RunError;

    gpa: Allocator,
    io: Io,
    server: fs.OwnedServer,
    /// Whether `server` is still open: until `run` ends, or `deinit`.
    listening: bool = true,
    socket_path: []u8,
    entries: std.ArrayList(Entry) = .empty,
    /// git's `wait_for_entry_until`: when a daemon holding nothing ends.
    wait_until: ?i64 = null,

    /// git's `init_socket_directory` and `unix_stream_listen`: the socket's
    /// directory made, readable by its owner alone, or refused when it is
    /// there and looser; a socket file left there replaced; the socket
    /// bound. `socket_path` is copied.
    pub fn listen(gpa: Allocator, io: Io, socket_path: []const u8) ListenError!Daemon {
        if (!Io.Dir.path.isAbsolute(socket_path)) return error.SocketPathNotAbsolute;
        if (!reactor.net.unixPathFits(socket_path)) return error.CacheSocketUnbound;
        const dir = Io.Dir.path.dirname(socket_path) orelse return error.SocketPathNotAbsolute;
        if (!try heldPrivate(io, dir)) {
            if (Io.Dir.path.dirname(dir)) |parent| try Io.Dir.cwd().createDirPath(io, parent);
            Io.Dir.cwd().createDir(io, dir, private_dir) catch |e| switch (e) {
                // Made since, by another daemon or by anyone: what is there
                // is judged as if it had been there all along.
                error.PathAlreadyExists => if (!try heldPrivate(io, dir)) return error.CacheSocketUnbound,
                error.Canceled => return error.Canceled,
                else => return error.CacheSocketUnbound,
            };
        }
        removeSocket(io, socket_path);
        const address = Io.net.UnixAddress.init(socket_path) catch return error.CacheSocketUnbound;
        var server = address.listen(io, .{}) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => return error.CacheSocketUnbound,
        };
        errdefer server.deinit(io);
        const path = try gpa.dupe(u8, socket_path);
        return .{ .gpa = gpa, .io = io, .server = .init(server), .socket_path = path };
    }

    /// Whether the socket's directory is there, refused when anyone but its
    /// owner can use it.
    fn heldPrivate(io: Io, dir: []const u8) ListenError!bool {
        const st = Io.Dir.cwd().statFile(io, dir, .{}) catch |err| switch (err) {
            error.FileNotFound => return false,
            else => |e| return e,
        };
        if (owner_only and st.permissions.toMode() & 0o077 != 0) return error.SocketDirectoryTooOpen;
        return true;
    }

    /// The socket removed and closed, where `run` has not ended and done it
    /// already, and every credential forgotten, its secrets wiped.
    pub fn deinit(d: *Daemon) void {
        d.end();
        d.gpa.free(d.socket_path);
        d.* = undefined;
    }

    /// What git's daemon leaves when its process is gone: no socket, and no
    /// credential in memory. Nothing where it has ended already.
    fn end(d: *Daemon) void {
        d.stopListening();
        for (d.entries.items) |*e| e.item.deinit();
        d.entries.clearAndFree(d.gpa);
    }

    /// The socket's file removed, then the socket closed, which lets go of
    /// every client still waiting to be accepted. Once only: a daemon
    /// started since at the same path keeps its file.
    fn stopListening(d: *Daemon) void {
        if (!d.listening) return;
        d.listening = false;
        removeSocket(d.io, d.socket_path);
        d.server.deinit(d.io);
    }

    /// git's `serve_cache` loop: a client at a time, until one says `exit`
    /// or nothing has been held for the grace period. A request git's
    /// daemon dies on -- a boolean or a URL it cannot read -- ends it too,
    /// as `error.InvalidCredentialAnswer`. A daemon runs once: when this
    /// returns its socket is removed and closed, and every credential
    /// forgotten, its secrets wiped.
    pub fn run(d: *Daemon) RunError!void {
        // However it ends, its socket goes, as git's tempfile does and its
        // process's sockets do: a client it never accepted reads the end.
        // What it holds goes with it, as a process's memory does.
        defer d.end();
        var pending: Pending = .{};
        defer pending.end(d.io);
        while (true) {
            const wait = d.checkExpirations() orelse return;
            var stream = (try d.acceptWithin(&pending, wait)) orelse continue;
            defer stream.deinit(d.io);
            if (try d.serveOne(stream.borrow().*) == .exit) {
                // The socket and what is held go before the client hears
                // the end, as git's daemon removes the one at exit and only
                // then closes.
                d.end();
                return;
            }
        }
    }

    fn now(d: *const Daemon) i64 {
        return date.seconds(Io.Clock.real.now(d.io));
    }

    /// git's `check_expirations`: each credential past its time let go,
    /// and the seconds until the next one is, or until a daemon holding
    /// nothing ends; `null` when it ends now.
    fn checkExpirations(d: *Daemon) ?i64 {
        const now_s = d.now();
        if (d.wait_until == null) d.wait_until = now_s + grace_seconds;
        var next: i64 = std.math.maxInt(i64);
        var i: usize = 0;
        while (i < d.entries.items.len) {
            const e = &d.entries.items[i];
            if (e.expiration <= now_s) {
                e.item.deinit();
                // git moves the last into the gap, so the order a lookup
                // sees is its.
                _ = d.entries.swapRemove(i);
                d.wait_until = now_s + grace_seconds;
            } else {
                next = @min(next, e.expiration);
                i += 1;
            }
        }
        if (d.entries.items.len == 0) {
            if (d.wait_until.? <= now_s) return null;
            next = d.wait_until.?;
        }
        return next - now_s;
    }

    /// The accept a running daemon keeps waiting for its next client, over as
    /// many waits as pass without one. Only the daemon's end cancels it: a
    /// cancel can meet an accept that has its client, and on Windows the
    /// client is lost with it. It must not move while an accept is pending.
    const Pending = struct {
        ended: aegis.Signal(void) = .init(),
        task: ?Io.Future(Io.net.Server.AcceptError!fs.OwnedStream) = null,

        fn start(p: *Pending, server: *Io.net.Server, io: Io) Io.ConcurrentError!void {
            p.* = .{};
            p.task = try io.concurrent(accept, .{ p, server, io });
        }

        /// A client accepted on `server`, its stream owned from the start.
        fn accept(p: *Pending, server: *Io.net.Server, io: Io) Io.net.Server.AcceptError!fs.OwnedStream {
            defer _ = p.ended.set(io, {});
            return .init(try server.accept(io));
        }

        /// The client of an accept that ended; `null` where it failed, which
        /// is passed over, as git's "accept failed".
        fn take(p: *Pending, io: Io) ?fs.OwnedStream {
            var task = p.task orelse return null;
            p.task = null;
            return task.await(io) catch null;
        }

        /// The accept canceled, and a client it had all the same let go with
        /// those the daemon never accepted.
        fn end(p: *Pending, io: Io) void {
            var task = p.task orelse return;
            p.task = null;
            // glint-ignore: Z026 -- an accept canceled or failed has no client to let go, and the daemon is ending
            var stream = task.cancel(io) catch return;
            stream.deinit(io);
        }
    };

    /// A client, or `null` when `seconds` pass with none, `pending` left
    /// waiting for it.
    fn acceptWithin(d: *Daemon, pending: *Pending, seconds: i64) RunError!?fs.OwnedStream {
        // Concurrently: `async` runs inline once the `Io`'s async threads are
        // taken, and nothing would keep the daemon's time.
        if (pending.task == null) try pending.start(d.server.borrowMut(), d.io);
        const wait = aegis.units.Duration(.second, i64).fromRaw(seconds).toIoDuration();
        _ = pending.ended.waitTimeout(d.io, .{ .duration = .{ .raw = wait, .clock = .real } }) catch |err| switch (err) {
            error.Timeout => return null,
            error.Canceled => return error.Canceled,
        };
        const client = pending.take(d.io);
        // What expired while it was waited for is gone before it asks.
        if (client != null) _ = d.checkExpirations();
        return client;
    }

    const Served = enum { served, exit };

    /// git's `serve_one_client`.
    fn serveOne(d: *Daemon, stream: Io.net.Stream) RunError!Served {
        // Room for a usual request, so it seldom grows.
        var text = try aegis.SecretBytes.init(d.gpa, 1024);
        defer text.deinit(d.gpa);
        {
            var into = aegis.SecretBytes.Writer.init(&text, d.gpa);
            // One byte past the most a request may be says it is longer.
            // The request ends where git's daemon stops reading it, else at
            // the client's shutdown, all that ends one of git's client's.
            // Each read lands in `text`'s own storage, wiped as it grows and
            // when it is let go.
            while (into.interface.end <= max_request) {
                if (cache.requestEnded(into.interface.buffered())) break;
                // The writer fails only for want of memory.
                const room = into.interface.writableSliceGreedy(1) catch return error.OutOfMemory;
                const most = @min(room.len, max_request + 1 - into.interface.end);
                const n = unix_socket.readUnix(d.io, stream, room[0..most]) catch |err| switch (err) {
                    error.Canceled => return error.Canceled,
                    else => return .served,
                };
                if (n == 0) break;
                into.interface.advance(n);
            } else return .served;
            into.interface.flush() catch return error.OutOfMemory;
        }
        var req = (try readRequest(d.gpa, text.expose())) orelse return .served;
        defer req.session.deinit();
        switch (req.action) {
            .get => if (d.lookup(&req.session)) |e| {
                try sendAnswer(d.gpa, d.io, stream, &e.item, req.session.capa_authtype.helper);
            },
            .exit => return .exit,
            .erase => d.remove(&req.session, true),
            .store => {
                const c = &req.session;
                const whole = (c.username != null and c.password != null) or c.authtype != null or c.credential != null;
                // git warns of a missing timeout, a partial credential and
                // an ephemeral one, to a standard error that is gone.
                if (req.timeout >= 0 and whole and !c.ephemeral) {
                    d.remove(c, false);
                    try d.entries.append(d.gpa, .{ .item = c.*, .expiration = d.now() + req.timeout });
                    req.session = Session.forRequest(d.gpa);
                }
            },
        }
        return .served;
    }

    /// git's `lookup_credential`: the first held that matches.
    fn lookup(d: *Daemon, want: *const Session) ?*Entry {
        for (d.entries.items) |*e| {
            if (parts_mod.credentialMatch(want, &e.item, false)) return e;
        }
        return null;
    }

    /// git's `remove_credential`: each match let go at the next check.
    fn remove(d: *Daemon, want: *const Session, match_password: bool) void {
        for (d.entries.items) |*e| {
            if (parts_mod.credentialMatch(want, &e.item, match_password)) e.expiration = 0;
        }
    }
};

/// What a client sent: its action, the seconds it named, and the
/// credential, read as git's `credential_read` reads a helper's input.
const Request = struct {
    action: Action,
    timeout: i64,
    session: Session,
};

/// git's `read_request`: `action=` and `timeout=` lines -- the timeout as
/// C's `atoi` reads it -- then the credential; `null` for a request git
/// passes over (a first line that is no action, a second that is no
/// timeout, an action it does not know, a credential line with no `=`).
fn readRequest(gpa: Allocator, text: []const u8) (Allocator.Error || error{InvalidCredentialAnswer})!?Request {
    var rest = text;
    const action_line = nextLine(&rest);
    const timeout_line = nextLine(&rest);
    if (!std.mem.startsWith(u8, action_line, "action=")) return null;
    if (!std.mem.startsWith(u8, timeout_line, "timeout=")) return null;
    // git warns of an action it does not know and does nothing.
    const action = std.meta.stringToEnum(Action, action_line["action=".len..]) orelse return null;
    const read = decimal.strtol(timeout_line["timeout=".len..], 10, 32);
    // `credential_read` gives up at a line with no `=`, and the daemon
    // with it.
    var lines = rest;
    while (lines.len != 0) {
        const line = std.mem.trimEnd(u8, nextLine(&lines), "\r");
        if (line.len == 0) break;
        if (std.mem.findScalar(u8, line, '=') == null) return null;
    }
    var session = Session.forRequest(gpa);
    errdefer session.deinit();
    _ = session.readAnswer(rest) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidCredentialAnswer,
    };
    return .{ .action = action, .timeout = @intCast(read.value), .session = session };
}

/// The text to the next newline, which is taken: git's
/// `strbuf_getline_lf`.
fn nextLine(rest: *[]const u8) []const u8 {
    const nl = std.mem.findScalar(u8, rest.*, '\n') orelse {
        const line = rest.*;
        rest.* = "";
        return line;
    };
    const line = rest.*[0..nl];
    rest.* = rest.*[nl + 1 ..];
    return line;
}

/// The answer written and sent; a client gone before it is git's write to
/// a closed socket, which the daemon goes on from. A cancel is the
/// daemon's own end, and is returned.
/// `answer`, built in storage that is wiped when it is let go and sent
/// whole, so the credential in it is held nowhere else.
fn sendAnswer(gpa: Allocator, io: Io, stream: Io.net.Stream, e: *const Session, authtype_asked: bool) (Allocator.Error || Io.Cancelable)!void {
    var text = try aegis.SecretBytes.init(gpa, 256);
    defer text.deinit(gpa);
    {
        var into = aegis.SecretBytes.Writer.init(&text, gpa);
        // The writer fails only for want of memory.
        answer(&into.interface, e, authtype_asked) catch return error.OutOfMemory;
        into.interface.flush() catch return error.OutOfMemory;
    }
    var w = stream.writer(io, &.{});
    const told: aegis.io.WriteEnd = .fromStream(&w);
    // A client that left has nothing waiting for this answer.
    told.writer().writeAll(text.expose()) catch |err| {
        if (told.settle(err) == error.Canceled) return error.Canceled;
    };
}

/// The socket file removed: one already gone is what was wanted.
fn removeSocket(io: Io, path: []const u8) void {
    fs.removeLeftover(io, Io.Dir.cwd(), path);
}

/// git's answer to `get` for a credential it holds: the `authtype`
/// capability, then what it holds, `authtype` and `credential` only to a
/// client that announced the capability.
fn answer(w: *Io.Writer, e: *const Session, authtype_asked: bool) Io.Writer.Error!void {
    try w.writeAll("capability[]=authtype\n");
    if (e.username) |v| try w.print("username={s}\n", .{v});
    if (e.password) |*v| try w.print("password={s}\n", .{v.expose()});
    if (authtype_asked) {
        if (e.authtype) |v| try w.print("authtype={s}\n", .{v});
        if (e.credential) |*v| try w.print("credential={s}\n", .{v.expose()});
    }
    if (e.password_expiry_utc != std.math.maxInt(u64)) try w.print("password_expiry_utc={d}\n", .{e.password_expiry_utc});
    if (e.oauth_refresh_token) |*v| try w.print("oauth_refresh_token={s}\n", .{v.expose()});
}

/// Daemons on tasks of this process, for as long as it runs: the
/// `cache.Starter` that serves a caller with no daemon process of its own.
/// A daemon that ends -- `exit`, nothing held, a request git's dies on --
/// removes and closes its socket, wipes what it holds, and stays listed,
/// empty, until `deinit`.
pub const InProcess = struct {
    pub const Error = cache.StartError;

    gpa: Allocator,
    io: Io,
    group: Io.Group = .init,
    daemons: Daemons = Daemons.init(.empty),
    interface: cache.Starter = .{ .vtable = &.{ .start = start } },

    const Daemons = aegis.BlockingGuarded(std.ArrayList(*Daemon));

    pub fn init(gpa: Allocator, io: Io) InProcess {
        return .{ .gpa = gpa, .io = io };
    }

    /// Every daemon stopped and forgotten, its secrets wiped.
    pub fn deinit(p: *InProcess) void {
        p.group.cancel(p.io);
        const daemons = p.daemons.teardown();
        for (daemons.items) |d| {
            d.deinit();
            p.gpa.destroy(d);
        }
        daemons.deinit(p.gpa);
        p.* = undefined;
    }

    pub fn starter(p: *InProcess) *cache.Starter {
        return &p.interface;
    }

    fn start(seam: *cache.Starter, io: Io, socket: []const u8) cache.StartError!void {
        const p: *InProcess = @fieldParentPtr("interface", seam);
        const d = try p.gpa.create(Daemon);
        d.* = Daemon.listen(p.gpa, io, socket) catch |err| {
            p.gpa.destroy(d);
            return switch (err) {
                error.Canceled => error.Canceled,
                error.OutOfMemory => error.OutOfMemory,
                else => error.CacheDaemonNotStarted,
            };
        };
        {
            var guard = p.daemons.acquire(io) catch |err| {
                d.deinit();
                p.gpa.destroy(d);
                return err;
            };
            defer guard.deinit(io);
            guard.value().append(p.gpa, d) catch |err| {
                d.deinit();
                p.gpa.destroy(d);
                return err;
            };
        }
        p.group.concurrent(io, serve, .{d}) catch {
            // Listening with no one to answer: no socket, rather, and a
            // client already on it is let go.
            d.stopListening();
            return error.CacheDaemonNotStarted;
        };
    }

    /// The daemon run until it ends. A cancel is the group's, handed back
    /// to it; any other end is the daemon's own, as git's daemon dies: its
    /// socket is gone (`run` sees to it), so a client finds no cache.
    fn serve(d: *Daemon) Io.Cancelable!void {
        d.run() catch |err| if (err == error.Canceled) return error.Canceled;
    }
};

const shakedown = @import("shakedown");
const reactor = @import("reactor");
const testing_io = @import("../../../testing/io.zig");
const url_mod = @import("../../url.zig");

/// `<tmp>/run/sock`, the caller's: a socket for a daemon to make.
fn testSocket(gpa: Allocator, io: Io, tmp: Io.Dir) ![]u8 {
    const base = try tmp.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(base);
    return Io.Dir.path.join(gpa, &.{ base, "run", "sock" });
}

/// How long a test waits for the daemon's end of a connection.
const answer_limit: aegis.units.Duration(.second, i64) = .fromRaw(10);

/// The daemon's end of `client` is gone and it said nothing: the read ends,
/// or is reset. A client left waiting is `error.Timeout`, not a hang.
fn expectLetGo(io: Io, client: Io.net.Stream) !void {
    var heard: testing_io.Heard = .{ .io = io, .stream = .of(client) };
    try heard.readBy(.fromNow(io, .{ .raw = answer_limit.toIoDuration(), .clock = .awake }));
    try std.testing.expectEqualStrings("", heard.said());
}

test "a daemon that ends lets go of a client it never accepted, whether its time was up, it was told exit or it died on a request" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const socket = try testSocket(gpa, io, tmp.dir);
    defer gpa.free(socket);
    const address = try Io.net.UnixAddress.init(socket);
    const Case = struct {
        /// What the first client asks; none, and the daemon's time is up.
        asked: ?[]const u8 = null,
        dies: bool = false,
    };
    for ([_]Case{
        .{},
        .{ .asked = "action=exit\ntimeout=0\n\n" },
        .{ .asked = "action=get\ntimeout=0\nephemeral=maybe\n\n", .dies = true },
    }) |case| {
        var d = try Daemon.listen(gpa, io, socket);
        defer d.deinit();
        var first = try reactor.net.connectUnix(io, &address);
        defer first.deinit(io);
        var second = try reactor.net.connectUnix(io, &address);
        defer second.deinit(io);
        if (case.asked) |text| {
            var buf: [64]u8 = undefined;
            var w = first.borrow().writer(io, &buf);
            try w.interface.writeAll(text);
            try w.interface.flush();
        } else d.wait_until = 0;
        if (case.dies) {
            try expect.failure(error.InvalidCredentialAnswer, d.run());
        } else try d.run();
        try expectLetGo(io, second.borrow().*);
    }
}

test "a daemon that ends holds no credential, whether it was told exit, it died on a request or it was canceled" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const socket = try testSocket(gpa, io, tmp.dir);
    defer gpa.free(socket);
    const address = try Io.net.UnixAddress.init(socket);
    const Case = struct {
        /// What a client asks; none, and the daemon is canceled.
        asked: ?[]const u8 = null,
        failure: ?RunError = null,
    };
    for ([_]Case{
        .{ .asked = "action=exit\ntimeout=0\n\n" },
        .{ .asked = "action=get\ntimeout=0\nephemeral=maybe\n\n", .failure = error.InvalidCredentialAnswer },
        .{ .failure = error.Canceled },
    }) |case| {
        var d = try Daemon.listen(gpa, io, socket);
        defer d.deinit();
        try d.entries.ensureUnusedCapacity(gpa, 1);
        const held = (try readRequest(gpa, "action=store\ntimeout=60\nprotocol=https\nhost=h.example\nusername=u\npassword=p\n\n")) orelse return error.TestRequestPassedOver;
        d.entries.appendAssumeCapacity(.{ .item = held.session, .expiration = d.now() + 3600 });
        const ended = if (case.asked) |text| ended: {
            var client = try reactor.net.connectUnix(io, &address);
            defer client.deinit(io);
            var buf: [64]u8 = undefined;
            var w = client.borrow().writer(io, &buf);
            try w.interface.writeAll(text);
            try w.interface.flush();
            break :ended d.run();
        } else ended: {
            var running = try io.concurrent(Daemon.run, .{&d});
            break :ended running.cancel(io);
        };
        if (case.failure) |want| try expect.failure(want, ended) else try ended;
        try expect.equal(@as(usize, 0), d.entries.items.len);
    }
}

test "a daemon that has no memory to start says so, and is started once there is some" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const socket = try testSocket(gpa, io, tmp.dir);
    defer gpa.free(socket);
    for (0..16) |at| {
        var failing: std.testing.FailingAllocator = .init(gpa, .{ .fail_index = at });
        var daemons: InProcess = .init(failing.allocator(), io);
        defer daemons.deinit();
        const started = daemons.starter().start(io, socket);
        if (!failing.has_induced_failure) {
            try std.testing.expect(at != 0);
            break try started;
        }
        try expect.failure(error.OutOfMemory, started);
        failing.fail_index = std.math.maxInt(usize);
        try daemons.starter().start(io, socket);
    } else return error.TestUnexpectedResult;
}

test "a daemon that ended leaves alone the socket of one started since at its path" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const socket = try testSocket(gpa, io, tmp.dir);
    defer gpa.free(socket);
    var next = next: {
        var ended = try Daemon.listen(gpa, io, socket);
        defer ended.deinit();
        ended.wait_until = 0;
        try ended.run();
        break :next try Daemon.listen(gpa, io, socket);
    };
    defer next.deinit();
    const address = try Io.net.UnixAddress.init(socket);
    var client = try reactor.net.connectUnix(io, &address);
    client.deinit(io);
}

/// An `Io` with no task for a group, which connects a client to `address`
/// as it is asked for one: between a daemon's listening and its failure to
/// start.
const NoTask = struct {
    address: Io.net.UnixAddress,
    client: ?fs.OwnedStream = null,

    const Layer = shakedown.Layer(NoTask, .{ .groupConcurrent = groupConcurrent });

    fn groupConcurrent(userdata: ?*anyopaque, _: *Io.Group, _: []const u8, _: std.mem.Alignment, _: *const fn (*const anyopaque) void) Io.ConcurrentError!void {
        const l = Layer.of(userdata);
        var connected = reactor.net.connectUnix(l.base, &l.state.address) catch return error.ConcurrencyUnavailable;
        var stream: Io.net.Stream = undefined;
        connected.take(&stream);
        l.state.client = .init(stream);
        return error.ConcurrencyUnavailable;
    }
};

test "a daemon with no task to run on lets go of a client that found it listening" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const socket = try testSocket(gpa, io, tmp.dir);
    defer gpa.free(socket);
    var layer: NoTask.Layer = .init(io, .{ .address = try .init(socket) });
    defer if (layer.state.client) |*held| held.deinit(io);
    var daemons: InProcess = .init(gpa, io);
    defer daemons.deinit();
    try expect.failure(error.CacheDaemonNotStarted, daemons.starter().start(layer.io(), socket));
    const client = if (layer.state.client) |*c| c.borrow().* else return error.TestClientNotConnected;
    try expectLetGo(io, client);
}

/// An `Io` whose accept takes its client only once it is let, or once a task
/// or a group is being canceled, and takes it all the same: a client that is
/// accepted before the cancel reaches the accept.
const HeldAccept = struct {
    let: aegis.Signal(void) = .init(),
    /// Accepts begun, and cancels asked for.
    accepts: aegis.Atomic(Calls) = .init(.fromRaw(0)),
    cancels: aegis.Atomic(Calls) = .init(.fromRaw(0)),

    const Calls = aegis.units.Count(HeldAccept, u32);

    const Layer = shakedown.Layer(HeldAccept, .{ .netAccept = netAccept, .cancel = cancel, .groupCancel = groupCancel });

    fn netAccept(userdata: ?*anyopaque, server: Io.net.Socket.Handle, options: Io.net.Server.AcceptOptions) Io.net.Server.AcceptError!Io.net.Socket {
        const l = Layer.of(userdata);
        _ = l.state.accepts.fetchAddWrapping(.fromRaw(1), .monotonic);
        const was = l.base.swapCancelProtection(.blocked);
        defer _ = l.base.swapCancelProtection(was);
        _ = l.state.let.waitUncancelable(l.base);
        return l.base.vtable.netAccept(l.base.userdata, server, options);
    }

    fn cancel(userdata: ?*anyopaque, future: *Io.AnyFuture, result: []u8, alignment: std.mem.Alignment) void {
        const l = Layer.of(userdata);
        l.state.canceling(l.base);
        l.base.vtable.cancel(l.base.userdata, future, result, alignment);
    }

    fn groupCancel(userdata: ?*anyopaque, group: *Io.Group, token: *anyopaque) void {
        const l = Layer.of(userdata);
        l.state.canceling(l.base);
        l.base.vtable.groupCancel(l.base.userdata, group, token);
    }

    fn canceling(held: *HeldAccept, io: Io) void {
        _ = held.cancels.fetchAddWrapping(.fromRaw(1), .monotonic);
        // One let already finds it set.
        _ = held.let.set(io, {});
    }
};

test "a daemon's wait that ends leaves its accept waiting, and the client that comes after is served, but not with a credential that expired by then" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const socket = try testSocket(gpa, io, tmp.dir);
    defer gpa.free(socket);
    var layer: HeldAccept.Layer = .init(io, .{});
    var d = try Daemon.listen(gpa, layer.io(), socket);
    defer d.deinit();
    var pending: Daemon.Pending = .{};
    defer pending.end(layer.io());
    for (0..3) |_| {
        var early = (try d.acceptWithin(&pending, 0)) orelse continue;
        early.deinit(io);
        return error.TestClientAcceptedEarly;
    }
    try expect.equal(@as(u32, 0), layer.state.cancels.load(.monotonic).raw());
    // The first a lookup would find has expired.
    for ([_][]const u8{ "old", "new" }, [_]i64{ 0, d.now() + 3600 }) |username, expiration| {
        const text = try gpa.print("action=store\ntimeout=60\nprotocol=https\nhost=h.example\nusername={s}\npassword=p\n\n", .{username});
        defer gpa.free(text);
        try d.entries.ensureUnusedCapacity(gpa, 1);
        const held = (try readRequest(gpa, text)) orelse return error.TestRequestPassedOver;
        d.entries.appendAssumeCapacity(.{ .item = held.session, .expiration = expiration });
    }
    const address = try Io.net.UnixAddress.init(socket);
    var client = try reactor.net.connectUnix(io, &address);
    defer client.deinit(io);
    var buf: [128]u8 = undefined;
    var w = client.borrow().writer(io, &buf);
    try w.interface.writeAll("action=get\ntimeout=60\nprotocol=https\nhost=h.example\n\n");
    try w.interface.flush();
    try expect.equal(true, layer.state.let.set(io, {}));
    {
        var accepted = (try d.acceptWithin(&pending, 30)) orelse return error.TestClientNotServed;
        defer accepted.deinit(io);
        try std.testing.expectEqual(Daemon.Served.served, try d.serveOne(accepted.borrow().*));
    }
    var heard: testing_io.Heard = .{ .io = io, .stream = .of(client.borrow().*) };
    try heard.readBy(.fromNow(io, .{ .raw = answer_limit.toIoDuration(), .clock = .awake }));
    try std.testing.expectEqualStrings("capability[]=authtype\nusername=new\npassword=p\n", heard.said());
    // The accept that took it is the one begun before the first wait.
    try expect.equal(@as(u32, 1), layer.state.accepts.load(.monotonic).raw());
    try expect.equal(@as(u32, 0), layer.state.cancels.load(.monotonic).raw());
}

test "a client accepted as the daemon ends is let go, not left waiting" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const socket = try testSocket(gpa, io, tmp.dir);
    defer gpa.free(socket);
    var layer: HeldAccept.Layer = .init(io, .{});
    var d = try Daemon.listen(gpa, layer.io(), socket);
    defer d.deinit();
    var pending: Daemon.Pending = .{};
    defer pending.end(layer.io());
    const address = try Io.net.UnixAddress.init(socket);
    var client = try reactor.net.connectUnix(io, &address);
    defer client.deinit(io);
    try expect.equal(true, try d.acceptWithin(&pending, 0) == null);
    pending.end(layer.io());
    try expect.equal(@as(u32, 1), layer.state.accepts.load(.monotonic).raw());
    // The daemon still listens: it is the accepted end that is closed.
    try expectLetGo(io, client.borrow().*);
}

test "a cancel that lands in sending an answer is the daemon's end, not lost with the client" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const address = try Io.net.IpAddress.parse("127.0.0.1", 0);
    var listener = try address.listen(io, .{});
    defer listener.deinit(io);
    const client = try listener.socket.address.connect(io, .{ .mode = .stream });
    defer client.close(io);
    const served = try listener.accept(io);
    defer served.close(io);
    var e: Session = .{ .gpa = gpa, .url = try url_mod.Url.parse("https://example.com/r") };
    defer e.deinit();
    const plan = [_]shakedown.IoPlan.Entry{.{ .at = .{ .nth = .{ .call = .net_write, .n = 1 } }, .fault = .cancel, .times = 1 }};
    const faults = try shakedown.FaultIo.init(gpa, io, .{ .plan = &plan });
    defer faults.deinit();
    try expect.failure(error.Canceled, sendAnswer(gpa, faults.io(), served, &e, false));
}

test "a cancel that stops the read of a request is the daemon's end, not a client served" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const address = try Io.net.IpAddress.parse("127.0.0.1", 0);
    var listener = try address.listen(io, .{});
    defer listener.deinit(io);
    const client = try listener.socket.address.connect(io, .{ .mode = .stream });
    defer client.close(io);
    const served = try listener.accept(io);
    defer served.close(io);
    var buf: [64]u8 = undefined;
    var w = client.writer(io, &buf);
    try w.interface.writeAll("action=get\nprotocol=https\nhost=example.com\n\n");
    try w.interface.flush();
    // What `unix_socket.readUnix` asks of the `Io` before it has a byte: on Windows
    // the driver, twice, that the socket never block and for what is there;
    // elsewhere a read. Each is canceled before it takes anything.
    const windows = builtin.target.os.tag == .windows;
    const call: shakedown.IoCall = if (windows) .device_io_control else .net_read;
    for (1..if (windows) 3 else 2) |n| {
        const plan = [_]shakedown.IoPlan.Entry{.{ .at = .{ .nth = .{ .call = call, .n = @intCast(n) } }, .fault = .cancel, .times = 1 }};
        const faults = try shakedown.FaultIo.init(gpa, io, .{ .plan = &plan });
        defer faults.deinit();
        // `serveOne` reads and answers; the listening socket is not its.
        var d: Daemon = .{ .gpa = gpa, .io = faults.io(), .server = undefined, .socket_path = &.{} };
        defer d.entries.deinit(gpa);
        const result = d.serveOne(served);
        try expect.equal(@as(usize, 1), faults.fired().len);
        try expect.failure(error.Canceled, result);
    }
}

test "a request is whole where git's daemon stops reading it: a blank line, a line with no =, or a first or second line that is no action or timeout" {
    try std.testing.expect(!cache.requestEnded(""));
    try std.testing.expect(!cache.requestEnded("action=get\ntimeout=60\nprotocol=https\n"));
    try std.testing.expect(!cache.requestEnded("action=get\ntimeout=60\nprotocol=https\nhost=example.com"));
    try std.testing.expect(cache.requestEnded("action=get\ntimeout=60\nprotocol=https\n\n"));
    try std.testing.expect(cache.requestEnded("action=get\ntimeout=60\n\r\n"));
    try std.testing.expect(cache.requestEnded("action=get\ntimeout=60\nno equals\n"));
    try std.testing.expect(cache.requestEnded("get\n"));
    try std.testing.expect(cache.requestEnded("action=get\n60\n"));
}

test "a request that ends itself is served while its client's sending side stays open, as git's daemon serves it" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const address = try Io.net.IpAddress.parse("127.0.0.1", 0);
    var listener = try address.listen(io, .{});
    defer listener.deinit(io);
    const client = try listener.socket.address.connect(io, .{ .mode = .stream });
    defer client.close(io);
    const served = try listener.accept(io);
    defer served.close(io);
    var buf: [64]u8 = undefined;
    var w = client.writer(io, &buf);
    // No shutdown: a daemon that read on to the end of the stream would
    // wait for good.
    try w.interface.writeAll("action=get\ntimeout=60\nprotocol=https\nhost=example.com\n\n");
    try w.interface.flush();
    var d: Daemon = .{ .gpa = gpa, .io = io, .server = undefined, .socket_path = &.{} };
    defer d.entries.deinit(gpa);
    try std.testing.expectEqual(Daemon.Served.served, try d.serveOne(served));
}

test "no read of a request waits where such a read can miss the end" {
    if (!unix_socket.unix_read_misses_end) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const address = try Io.net.IpAddress.parse("127.0.0.1", 0);
    var listener = try address.listen(io, .{});
    defer listener.deinit(io);
    const client = try listener.socket.address.connect(io, .{ .mode = .stream });
    defer client.close(io);
    const served = try listener.accept(io);
    defer served.close(io);
    var layer: testing_io.EarlyReads = .init(io, .{});
    var d: Daemon = .{ .gpa = gpa, .io = layer.io(), .server = undefined, .socket_path = &.{} };
    defer d.entries.deinit(gpa);
    var serving = try io.concurrent(Daemon.serveOne, .{ &d, served });
    defer _ = serving.cancel(io) catch {};
    // As git's client asks: its shutdown alone ends the request, a while
    // after the last of it.
    try testing_io.untilEmpty(&layer, io);
    var w = client.writer(io, &.{});
    try w.interface.writeAll("action=get\ntimeout=60\nprotocol=https\nhost=example.com\n");
    const a_while: aegis.units.Duration(.millisecond, u32) = .literal("50ms");
    try io.sleep(a_while.toIoDuration(), .awake);
    try client.shutdown(io, .send);
    try std.testing.expectEqual(Daemon.Served.served, try serving.await(io));
    try testing_io.expectNoneWaited(&layer);
}

/// An `Io` in which a socket's directory is made, open to everyone or to its
/// owner alone, just after it was found missing.
const MadeSince = struct {
    mode: Io.File.Permissions,
    done: bool = false,

    const Layer = shakedown.Layer(MadeSince, .{ .dirStatFile = statFile });

    fn statFile(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, options: Io.Dir.StatFileOptions) Io.Dir.StatFileError!Io.File.Stat {
        const l = Layer.of(userdata);
        return dir.statFile(l.base, path, options) catch |err| {
            if (err == error.FileNotFound and !l.state.done and std.mem.eql(u8, Io.Dir.path.basename(path), "run")) {
                l.state.done = true;
                dir.createDir(l.base, path, .default_dir) catch return error.Unexpected;
                dir.setFilePermissions(l.base, path, l.state.mode, .{}) catch return error.Unexpected;
            }
            return err;
        };
    }
};

test "a socket's directory made by another between the look and the making is judged as one that was there" {
    if (!owner_only) return error.SkipZigTest; // no mode to judge
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    for ([_]struct { std.posix.mode_t, bool }{ .{ 0o777, false }, .{ 0o700, true } }) |case| {
        const mode, const taken = case;
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const base = try tmp.dir.realPathFileAlloc(io, ".", gpa);
        defer gpa.free(base);
        const socket = try Io.Dir.path.join(gpa, &.{ base, "run", "sock" });
        defer gpa.free(socket);
        var layer: MadeSince.Layer = .init(io, .{ .mode = .fromMode(mode) });
        if (Daemon.listen(gpa, layer.io(), socket)) |listening| {
            var d = listening;
            d.deinit();
            try std.testing.expect(taken);
        } else |err| {
            try std.testing.expect(!taken);
            try std.testing.expect(err == error.SocketDirectoryTooOpen);
        }
        try std.testing.expect(layer.state.done);
    }
}

test "a cancel that lands in making the socket's directory is returned, not taken for a socket unbound" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(std.testing.io, ".", gpa);
    defer gpa.free(base);
    const socket = try Io.Dir.path.join(gpa, &.{ base, "run", "sock" });
    defer gpa.free(socket);
    const Listen = struct {
        dir: Io.Dir,
        socket: []const u8,
        pub fn setUp(l: *@This(), _: *shakedown.FaultIo) !void {
            // Each run makes the directory afresh.
            try l.dir.deleteTree(std.testing.io, "run");
        }
        pub fn run(l: *@This(), io: Io) !void {
            var d = try Daemon.listen(std.testing.allocator, io, l.socket);
            d.deinit();
        }
        pub fn check(_: *@This(), io: Io, result: anyerror!void, injected: ?shakedown.Injected) !void {
            try testing_io.cancelKept(io, result, injected);
        }
        pub fn tearDown(_: *@This()) void {}
    };
    var listen: Listen = .{ .dir = tmp.dir, .socket = socket };
    try testing_io.everyCancel(gpa, std.testing.io, &listen);
}
