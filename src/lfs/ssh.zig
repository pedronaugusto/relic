//! git-lfs's pure-ssh protocol: `ssh <host> git-lfs-transfer <path>
//! <operation>`, and the objects and locks it moves without HTTP.
//!
//! The server speaks first, with its capabilities in pkt-lines ended by a
//! flush; `version=1` has to be among them, and the client answers
//! `version 1` and reads `status 200`. From then on every request is a
//! command line, its `key=value` arguments, and for some a delimiter and
//! lines or data, ended by a flush; every answer is a `status <code>` line,
//! arguments, and for some a delimiter and lines or data, ended by a flush.
//! `quit` ends the conversation. Text lines end in a newline, which is
//! taken off; data is sent as it is.
//!
//! git-lfs runs one connection per transfer worker, each started when its
//! worker first needs it, the batch requests and locks on the first. With
//! OpenSSH it asks the first to be a control master
//! (`-oControlMaster=yes -oControlPath=<dir>/lfs.sock`) and the rest to
//! share it (`-oControlMaster=no`), so one ssh session carries them all;
//! `Transfer` does the same with the two invocations `lfsapi` hands it, and
//! removes the directory the socket was in when it closes, which git-lfs
//! leaves behind. An ssh that is a control master ends when the last session
//! that shares it has, so the first connection is closed after the rest, as
//! git-lfs closes it. One started in its place, when its conversation broke,
//! has an ssh session of its own and is closed as soon as it breaks too.
//!
//! What ssh says on its standard error is kept beside the conversation, as
//! `connection.Process` keeps it, for the message when a connection does
//! not start.

const ErrorNamespace = @This();
const Self = @This();

const std = @import("std");
const aegis = @import("aegis");
const core = @import("relic_core");
const decimal = core.text.decimal;
const fs = core.fs.engine;
const Allocator = std.mem.Allocator;
const Io = std.Io;

const program = core.process.program;
const pkt_line = core.codec.pkt_line;
const connection = core.wire.connection;

/// Errors from the protocol.
pub const Error = error{
    /// The server wrote something that is not this protocol: no status
    /// line where one belongs, a status that is not a number, a delimiter
    /// twice, more arguments and lines than `max_answer`.
    LfsSshProtocolError,
    /// The server does not offer `version=1`, or refused it.
    LfsSshVersionRefused,
} || connection.Error || program.Error;

/// The most memory one answer's arguments and lines take before it is
/// refused: what a page of locks over HTTP may be. An object's data is not
/// among them.
const max_answer = 64 << 20;

/// An answer's arguments, or its lines, copied as they are read.
const Collected = struct {
    items: std.ArrayList([]const u8) = .empty,

    /// Copy `line` into `arena`, `held` being what the answer has taken so
    /// far.
    fn add(c: *Collected, arena: Allocator, held: *usize, line: []const u8) (Allocator.Error || error{LfsSshProtocolError})!void {
        // The sum stays far below a usize: `held` is at most the limit,
        // and a line one packet's.
        const with = held.* + line.len + @sizeOf([]const u8);
        if (with > max_answer) return error.LfsSshProtocolError;
        held.* = with;
        try c.items.append(arena, try arena.dupe(u8, line));
    }
};

/// The head of an answer whose data follows: its status and arguments,
/// with the data read by `Connection.nextData`.
pub const Head = struct {
    code: u16,
    args: []const []const u8,
};

/// An answer's lines after its delimiter, as the server sent them.
pub const Lines = aegis.input.Untrusted([]const []const u8);

/// One answer: its status, its arguments, and its lines.
pub const Status = struct {
    code: u16,
    args: []const []const u8,
    lines: Lines,

    /// The first line, which a refusal carries as its message, or `null`.
    pub fn message(s: Status) ?[]const u8 {
        const lines = s.lines.readForParse();
        return if (lines.len != 0) lines[0] else null;
    }

    /// The value of the argument `key`, or `null`.
    pub fn arg(s: Status, key: []const u8) ?[]const u8 {
        return argValue(s.args, key);
    }

    /// Whether the status is a success.
    pub fn ok(s: Status) bool {
        return s.code >= 200 and s.code <= 299;
    }
};

/// The value of `key` among `key=value` arguments, or `null`.
pub fn argValue(args: []const []const u8, key: []const u8) ?[]const u8 {
    for (args) |a| {
        if (a.len > key.len and std.mem.startsWith(u8, a, key) and a[key.len] == '=') return a[key.len + 1 ..];
    }
    return null;
}

/// One conversation with `git-lfs-transfer`. It is used by one task at a
/// time: its `Transfer.Line` is held for a request and its answer.
pub const Connection = struct {
    pub const Error = ErrorNamespace.Error;

    gpa: Allocator,
    conn: *connection.Connection,
    /// The conversation is over: said `quit`, or broken by a request that
    /// failed part way, which leaves the two sides out of step.
    ended: bool = false,

    /// Start `invocation` and agree on version 1. A server that does not
    /// start, or does not speak it, is an error, and `message` holds what
    /// ssh said; nothing when the server broke the protocol.
    pub fn open(gpa: Allocator, io: Io, programs: program.Programs, invocation: program.Invocation, message: *std.ArrayList(u8)) Self.Error!Connection {
        // `message` belongs to `gpa`.
        const conn = try connection.Process.start(gpa, io, programs, invocation);
        errdefer conn.deinit(io);
        // An answer carries an object's bytes. What is kept of one is held
        // to `max_answer`.
        conn.limitMessages(null);
        var c: Connection = .{
            .gpa = gpa,
            .conn = conn,
        };
        c.negotiate(io) catch |err| {
            message.clearRetainingCapacity();
            // The server's answer is what is wrong, not ssh.
            if (err == error.LfsSshProtocolError) return err;
            const said = try connection.Process.diagnose(conn, io);
            try message.appendSlice(gpa, std.mem.trim(u8, said.stderr, " \t\r\n"));
            return err;
        };
        return c;
    }

    fn negotiate(c: *Connection, io: Io) ErrorNamespace.Error!void {
        var scratch: std.heap.ArenaAllocator = .init(c.gpa);
        defer scratch.deinit();
        var version = false;
        while (true) {
            switch (try c.conn.readPacket((try connection.Process.streams(c.conn, io)).reader)) {
                .flush => break,
                .data => |unparsed| {
                    const d = unparsed.readForParse();
                    if (std.mem.eql(u8, text(d), "version=1")) version = true;
                },
                else => return error.LfsSshProtocolError,
            }
        }
        if (!version) return error.LfsSshVersionRefused;
        try c.send(io, "version 1", &.{});
        const status = try c.readAnswer(scratch.allocator(), io);
        if (status.code != 200) return error.LfsSshVersionRefused;
    }

    /// Send `command` and its arguments.
    pub fn send(c: *Connection, io: Io, command: []const u8, args: []const []const u8) Self.Error!void {
        errdefer c.ended = true;
        try c.writeHead(io, command, args);
        pkt_line.flush((try connection.Process.streams(c.conn, io)).writer) catch |err| return c.conn.writeFailed(err);
    }

    /// Send `command`, its arguments, a delimiter, and `lines`.
    pub fn sendLines(c: *Connection, io: Io, command: []const u8, args: []const []const u8, lines: []const []const u8) Self.Error!void {
        errdefer c.ended = true;
        try c.writeHead(io, command, args);
        pkt_line.delim((try connection.Process.streams(c.conn, io)).writer) catch |err| return c.conn.writeFailed(err);
        for (lines) |line| pkt_line.print((try connection.Process.streams(c.conn, io)).writer, "{s}\n", .{line}) catch |err| return c.conn.writeFailed(err);
        pkt_line.flush((try connection.Process.streams(c.conn, io)).writer) catch |err| return c.conn.writeFailed(err);
    }

    /// Start `command` with its arguments and a delimiter; the data follows
    /// through `writeData` and ends with `endData`.
    pub fn beginData(c: *Connection, io: Io, command: []const u8, args: []const []const u8) Self.Error!void {
        errdefer c.ended = true;
        try c.writeHead(io, command, args);
        pkt_line.delim((try connection.Process.streams(c.conn, io)).writer) catch |err| return c.conn.writeFailed(err);
    }

    /// A piece of data, in lines of at most `pktline.max_data` bytes.
    pub fn writeData(c: *Connection, io: Io, bytes: []const u8) Self.Error!void {
        errdefer c.ended = true;
        var rest = bytes;
        while (rest.len != 0) {
            const n = @min(rest.len, pkt_line.max_data);
            pkt_line.write((try connection.Process.streams(c.conn, io)).writer, rest[0..n]) catch |err| return c.conn.writeFailed(err);
            rest = rest[n..];
        }
    }

    /// The end of the data.
    pub fn endData(c: *Connection, io: Io) Self.Error!void {
        errdefer c.ended = true;
        pkt_line.flush((try connection.Process.streams(c.conn, io)).writer) catch |err| return c.conn.writeFailed(err);
    }

    fn writeHead(c: *Connection, io: Io, command: []const u8, args: []const []const u8) ErrorNamespace.Error!void {
        pkt_line.print((try connection.Process.streams(c.conn, io)).writer, "{s}\n", .{command}) catch |err| return c.conn.writeFailed(err);
        for (args) |a| pkt_line.print((try connection.Process.streams(c.conn, io)).writer, "{s}\n", .{a}) catch |err| return c.conn.writeFailed(err);
    }

    fn flushOut(c: *Connection, io: Io) ErrorNamespace.Error!void {
        const w = (try connection.Process.streams(c.conn, io)).writer;
        w.flush() catch return c.conn.failure();
    }

    /// Read an answer made of a status, arguments, and lines after a
    /// delimiter, to its flush. Everything is copied into `arena`, and an
    /// answer past `max_answer` ends the conversation.
    pub fn readAnswer(c: *Connection, arena: Allocator, io: Io) Self.Error!Status {
        errdefer c.ended = true;
        try c.flushOut(io);
        var args: Collected = .{};
        var lines: Collected = .{};
        var held: usize = 0;
        var code: ?u16 = null;
        var delimited = false;
        while (true) {
            switch (try c.conn.readPacket((try connection.Process.streams(c.conn, io)).reader)) {
                .flush => return .{ .code = code orelse return error.LfsSshProtocolError, .args = args.items.items, .lines = .init(lines.items.items) },
                .delim => {
                    if (code == null or delimited) return error.LfsSshProtocolError;
                    delimited = true;
                },
                .response_end => return error.LfsSshProtocolError,
                .data => |unparsed| {
                    const d = unparsed.readForParse();
                    const line = text(d);
                    if (code == null) {
                        code = parseStatus(line) orelse return error.LfsSshProtocolError;
                    } else if (delimited) {
                        try lines.add(arena, &held, line);
                    } else try args.add(arena, &held, line);
                },
            }
        }
    }

    /// Read the head of an answer that carries data after its delimiter;
    /// the data is then read with `nextData`.
    pub fn readHead(c: *Connection, arena: Allocator, io: Io) Self.Error!Head {
        errdefer c.ended = true;
        try c.flushOut(io);
        var args: Collected = .{};
        var held: usize = 0;
        var code: ?u16 = null;
        while (true) {
            switch (try c.conn.readPacket((try connection.Process.streams(c.conn, io)).reader)) {
                .flush, .response_end => return error.LfsSshProtocolError,
                .delim => {
                    if (code == null) return error.LfsSshProtocolError;
                    return .{ .code = code.?, .args = args.items.items };
                },
                .data => |unparsed| {
                    const d = unparsed.readForParse();
                    const line = text(d);
                    if (code == null) {
                        code = parseStatus(line) orelse return error.LfsSshProtocolError;
                    } else try args.add(arena, &held, line);
                },
            }
        }
    }

    /// The next piece of an answer's data, valid until the next read, or
    /// `null` at its end.
    pub fn nextData(c: *Connection, io: Io) Self.Error!?[]const u8 {
        errdefer c.ended = true;
        return switch (try c.conn.readPacket((try connection.Process.streams(c.conn, io)).reader)) {
            .flush => null,
            .data => |d| d.readForParse(),
            else => error.LfsSshProtocolError,
        };
    }

    /// Read the rest of an answer's data and let it go.
    pub fn skipData(c: *Connection, io: Io) Self.Error!void {
        while (try c.nextData(io)) |_| {}
    }

    fn sayQuit(c: *Connection, arena: Allocator, io: Io) ErrorNamespace.Error!void {
        try c.send(io, "quit", &.{});
        _ = try c.readAnswer(arena, io);
    }

    /// Say `quit`, read its answer, and close the connection. A connection
    /// that already failed is only closed.
    pub fn deinit(c: *Connection, io: Io) void {
        if (!c.ended) {
            c.ended = true;
            var scratch: std.heap.ArenaAllocator = .init(c.gpa);
            defer scratch.deinit();
            // quit is a courtesy; the connection is closed next whether or
            // not the server answered, and a cancel stays for the caller's
            // next cancelation point.
            c.sayQuit(scratch.allocator(), io) catch |err| if (err == error.Canceled) io.recancel();
        }
        c.conn.deinit(io);
        c.* = undefined;
    }
};

fn text(data: []const u8) []const u8 {
    return if (data.len != 0 and data[data.len - 1] == '\n') data[0 .. data.len - 1] else data;
}

fn parseStatus(line: []const u8) ?u16 {
    if (!std.mem.startsWith(u8, line, "status ")) return null;
    return decimal.goInt(u16, line["status ".len..]);
}

/// The connections of one operation to one remote.
pub const Transfer = struct {
    pub const Error = ErrorNamespace.Error;

    gpa: Allocator,
    programs: program.Programs,
    /// How the first connection is started, how one in its place is, and
    /// how every other one is.
    first: program.Invocation,
    again: program.Invocation,
    rest: program.Invocation,
    /// The directory the control socket is in, removed on `close`.
    control_dir: ?[]const u8,
    arena: std.heap.ArenaAllocator,
    held: aegis.BlockingGuarded(Held) = .init(.{}),

    /// A connection, held by one task for a request and its answer.
    pub const Line = aegis.BlockingGuarded(Connection);

    /// What `held` guards.
    const Held = struct {
        lines: std.ArrayList(?*Line) = .empty,
        /// The connection `first` started, once its conversation has broken
        /// and others may share its ssh session: closed once those have
        /// been. No other is ever shared.
        retired: ?Connection = null,
        /// What ssh said when a connection would not start.
        message: std.ArrayList(u8) = .empty,
    };

    /// What `open` starts connections with.
    pub const OpenOptions = struct {
        /// The first connection, whose ssh session `rest`'s may share.
        first: program.Invocation,
        /// One in the first's place when its conversation broke, whose
        /// session no other shares.
        again: program.Invocation,
        /// Every other one.
        rest: program.Invocation,
        /// The directory the shared session's socket is in, removed on
        /// `deinit`; null when nothing is shared.
        control_dir: ?[]const u8 = null,
        /// What ssh said when the first connection does not start.
        failure: *std.ArrayList(u8),
    };

    /// Start the first connection. The invocations and `control_dir` are
    /// copied. When it does not start, `failure` holds what ssh said.
    pub fn open(gpa: Allocator, io: Io, programs: program.Programs, options: OpenOptions) Self.Error!*Transfer {
        const first = options.first;
        const control_dir = options.control_dir;
        const said = options.failure;
        const t = try gpa.create(Transfer);
        errdefer gpa.destroy(t);
        t.* = .{
            .gpa = gpa,
            .programs = programs,
            .first = undefined,
            .again = undefined,
            .rest = undefined,
            .control_dir = null,
            .arena = .init(gpa),
        };
        errdefer t.arena.deinit();
        const a = t.arena.allocator();
        t.first = try copyInvocation(a, first);
        t.again = try copyInvocation(a, options.again);
        t.rest = try copyInvocation(a, options.rest);
        if (control_dir) |d| t.control_dir = try a.dupe(u8, d);
        errdefer t.removeControlDir(io);
        const line = try gpa.create(Line);
        errdefer gpa.destroy(line);
        line.* = .init(try Connection.open(gpa, io, programs, t.first, said));
        errdefer line.teardown().deinit(io);
        var lines: std.ArrayList(?*Line) = .empty;
        try lines.append(gpa, line);
        t.held = .init(.{ .lines = lines });
        return t;
    }

    fn copyInvocation(a: Allocator, inv: program.Invocation) Allocator.Error!program.Invocation {
        var out = inv;
        const argv = try a.alloc([]const u8, inv.argv.len);
        for (inv.argv, argv) |from, *to| to.* = try a.dupe(u8, from);
        out.argv = argv;
        return out;
    }

    /// Connection `n`, held for a request and its answer: started the
    /// first time it is asked for, and again when a request broke the
    /// conversation it had. When it does not start, `failure` says what ssh
    /// said.
    pub fn connection(t: *Transfer, io: Io, n: usize) Self.Error!Line.Guard {
        var held = try (try t.lineOf(io, n)).acquire(io);
        errdefer held.deinit(io);
        const c = held.value();
        if (c.ended) try t.restart(io, n, c);
        return held;
    }

    /// Connection `n`'s line, the connection started the first time.
    fn lineOf(t: *Transfer, io: Io, n: usize) Self.Error!*Line {
        var guard = try t.held.acquire(io);
        defer guard.deinit(io);
        const h = guard.value();
        while (h.lines.items.len <= n) try h.lines.append(t.gpa, null);
        if (h.lines.items[n]) |line| return line;
        const line = try t.gpa.create(Line);
        errdefer t.gpa.destroy(line);
        line.* = .init(try Connection.open(t.gpa, io, t.programs, if (n == 0) t.first else t.rest, &h.message));
        h.lines.items[n] = line;
        return line;
    }

    /// A new conversation for connection `n`, in place of the one in `c`,
    /// which is closed: at once, or with the transfer when it is the ssh
    /// session the other connections share, which would not end before them.
    /// That is the very first connection alone.
    fn restart(t: *Transfer, io: Io, n: usize, c: *Connection) ErrorNamespace.Error!void {
        var old = c.*;
        {
            var guard = try t.held.acquire(io);
            defer guard.deinit(io);
            const h = guard.value();
            c.* = try Connection.open(t.gpa, io, t.programs, if (n == 0) t.again else t.rest, &h.message);
            if (n == 0 and t.control_dir != null and h.retired == null) {
                h.retired = old;
                return;
            }
        }
        old.deinit(io);
    }

    /// What ssh said when a connection last did not start, copied with
    /// `out`.
    pub fn failure(t: *Transfer, io: Io, out: Allocator) Allocator.Error![]u8 {
        var guard = t.held.acquireUncancelable(io);
        defer guard.deinit(io);
        return out.dupe(u8, guard.value().message.items);
    }

    /// Say `quit` on every connection, close them, the first last, and
    /// release everything.
    pub fn deinit(t: *Transfer, io: Io) void {
        const h = t.held.teardown();
        while (h.lines.pop()) |maybe| if (maybe) |line| {
            line.teardown().deinit(io);
            t.gpa.destroy(line);
        };
        h.lines.deinit(t.gpa);
        if (h.retired) |*retired| retired.deinit(io);
        t.removeControlDir(io);
        h.message.deinit(t.gpa);
        t.arena.deinit();
        t.gpa.destroy(t);
    }

    fn removeControlDir(t: *Transfer, io: Io) void {
        const dir = t.control_dir orelse return;
        fs.removeLeftoverTree(io, Io.Dir.cwd(), dir);
        t.control_dir = null;
    }
};

const testing = std.testing;

test "an answer's arguments are found by key" {
    const args = [_][]const u8{ "size=12", "id=", "token=a=b" };
    try testing.expectEqualStrings("12", argValue(&args, "size").?);
    try testing.expectEqualStrings("", argValue(&args, "id").?);
    try testing.expectEqualStrings("a=b", argValue(&args, "token").?);
    try testing.expect(argValue(&args, "siz") == null);
    try testing.expectEqual(@as(?u16, 404), parseStatus("status 404"));
    try testing.expect(parseStatus("status x") == null);
}
