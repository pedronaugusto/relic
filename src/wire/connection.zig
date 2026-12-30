//! A conversation with a remote git service: `git-upload-pack` for a fetch,
//! `git-receive-pack` for a push.
//!
//! Every transport comes down to three things: the first message the server
//! sends unprompted, a request the client writes, and the response the
//! server writes back. Over a pipe — `ssh`, or a service run on this machine
//! — the three are one stream in each direction and the server remembers
//! the conversation. Over HTTP each request is a separate `POST` and the
//! server remembers nothing, which is what `stateless` says, and the
//! protocol above writes each request whole for that reason. Nothing above
//! this interface knows which it is talking to.

const ErrorNamespace = @This();
const Self = @This();

const std = @import("std");
const expect = @import("shakedown").expect;
const aegis = @import("aegis");
const conduit = @import("conduit");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const program = @import("../process.zig").program;
const warning = @import("../report.zig").warning;
const pkt_line = @import("../codec.zig").pkt_line;
const progress = @import("../report.zig").progress;
const input = @import("input.zig");

/// Which service is asked for.
pub const Service = enum {
    upload_pack,
    receive_pack,
    /// `git archive --remote`'s.
    upload_archive,

    /// The program's name, which is also what the HTTP path and the
    /// `service` parameter carry.
    pub fn name(service: Service) []const u8 {
        return switch (service) {
            .upload_pack => "git-upload-pack",
            .receive_pack => "git-receive-pack",
            .upload_archive => "git-upload-archive",
        };
    }
};

/// Errors from a conversation with a remote service.
pub const Error = error{
    /// The server closed the conversation before the message was over.
    RemoteHungUp,
    /// The server wrote something that is not the protocol: a length that
    /// is not one, a line where a flush belongs.
    ProtocolError,
    /// The server's own words, `ERR <message>`, in place of an answer.
    /// `Connection.message` holds them.
    RemoteError,
    /// Reading or writing the conversation failed below the protocol: a
    /// broken pipe, a reset connection. `Connection.message` may say more.
    ConnectionFailed,
    /// The program that carries the conversation — `ssh`, or the service
    /// itself — exited with a failure. `Connection.message` holds what it
    /// said, when it was captured.
    TransportProgramFailed,
    /// The other side said more in one message than the limit on it lets it:
    /// `max_message_bytes` in the options the remote was reached, or the
    /// server was made, with. A pack is not counted in it.
    MessageTooLarge,
} || Allocator.Error || Io.Cancelable;

/// The last thing said about a failure, kept by the caller of an operation,
/// whose conversation is over by the time it fails.
pub const Message = struct {
    buffer: [256]u8 = undefined,
    len: usize = 0,

    /// An HTTP status or the server's own words, or what the transport found
    /// wrong; empty when nothing was said.
    pub fn text(m: *const Message) []const u8 {
        return m.buffer[0..m.len];
    }
};

/// What a message of a server's may come to unless the caller says
/// otherwise: a listing of some ten million refs.
pub const default_max_message_bytes: aegis.units.Bytes(u64) = .literal("1GiB");

/// A conversation, open.
pub const Connection = struct {
    pub const Error = ErrorNamespace.Error;

    context: *anyopaque,
    vtable: *const VTable,
    /// Whether the server forgets everything between two requests.
    stateless: bool,
    /// The last thing the far side said about a failure, for a message:
    /// an `ERR` line's text, a side-band's last words, an HTTP status.
    message_buffer: [256]u8 = undefined,
    message_len: usize = 0,
    /// Where the caller keeps the same words past the conversation's end.
    message_to: ?*Message = null,
    /// What one message of the server's may come to, its first or an answer,
    /// up to the pack where it has one: `limitMessages` sets it. `null` for
    /// a protocol that keeps limits of its own.
    message_limit: ?pkt_line.Budget = .{ .most = default_max_message_bytes },
    /// This connection, as `requestEnd`'s end reaches it to ask for the
    /// cause of a failed write: set by `requestEnd` each time it hands one
    /// out, so it is the connection where the end is used.
    cause_target: CauseTarget = .{},

    /// What `requestEnd`'s end holds to find its connection.
    pub const CauseTarget = struct { connection: ?*Connection = null };

    /// What each transport supplies.
    pub const VTable = struct {
        /// The server's first message. Called once, first.
        advertisement: *const fn (context: *anyopaque, connection: *Connection) ErrorNamespace.Error!*Io.Reader,
        /// Where the next request is written.
        request: *const fn (context: *anyopaque, connection: *Connection) ErrorNamespace.Error!*Io.Writer,
        /// Send the request written so far and hand back its response.
        response: *const fn (context: *anyopaque, connection: *Connection) ErrorNamespace.Error!*Io.Reader,
        /// Why the last read or write through this connection failed, when
        /// the reader or writer it handed out said only that it did.
        failure: *const fn (context: *anyopaque, connection: *Connection) ErrorNamespace.Error,
        /// End the conversation and release everything. After a failure it
        /// is still called, and still releases everything.
        deinit: *const fn (io: Io, context: *anyopaque) void,
    };

    /// What the far side last said about a failure.
    pub fn message(c: *const Connection) []const u8 {
        return c.message_buffer[0..c.message_len];
    }

    /// Keep `text` as the failure's message, cut to fit.
    pub fn setMessage(c: *Connection, text: []const u8) void {
        const trimmed = std.mem.trim(u8, text, " \t\r\n");
        // The other side's words, kept for a person to read: none of its
        // control characters is kept with them.
        c.message_len = progress.sanitize(trimmed, .none, &c.message_buffer).written;
        c.hand();
    }

    /// Nothing is known of the failure: what was said before is not of it.
    pub fn clearMessage(c: *Connection) void {
        c.message_len = 0;
        c.hand();
    }

    fn hand(c: *const Connection) void {
        const to = c.message_to orelse return;
        @memcpy(to.buffer[0..c.message_len], c.message());
        to.len = c.message_len;
    }

    /// Take at most `most` bytes of each message.
    pub fn limitMessages(c: *Connection, most: ?aegis.units.Bytes(u64)) void {
        c.message_limit = if (most) |bytes| .{ .most = bytes } else null;
    }

    /// The reader for the server's first message.
    pub fn advertisement(c: *Connection) Self.Error!*Io.Reader {
        if (c.message_limit) |*budget| budget.taken = 0;
        return c.vtable.advertisement(c.context, c);
    }

    /// The writer for the next request.
    pub fn request(c: *Connection) Self.Error!*Io.Writer {
        return c.vtable.request(c.context, c);
    }

    /// The writer for the next request, with the connection's `failure`
    /// as the cause of a failed write.
    pub fn requestEnd(c: *Connection) Self.Error!aegis.io.WriteEnd {
        const writer = try c.request();
        c.cause_target = .{ .connection = c };
        return .init(writer, &c.cause_target, causeOf);
    }

    fn causeOf(context: *const anyopaque) ?anyerror {
        // requestEnd passes its connection's `cause_target`, which it set;
        // `failure` may keep the far side's message in the connection.
        const target: *const CauseTarget = @ptrCast(@alignCast(context));
        const c = target.connection orelse aegis.assert.never("requestEnd sets the target before it hands its end out");
        return c.failure();
    }

    /// Send the request and hand back the reader for its response.
    pub fn response(c: *Connection) Self.Error!*Io.Reader {
        if (c.message_limit) |*budget| budget.taken = 0;
        return c.vtable.response(c.context, c);
    }

    /// The specific error behind a `ReadFailed` or `WriteFailed`.
    pub fn failure(c: *Connection) Self.Error {
        return c.vtable.failure(c.context, c);
    }

    /// End the conversation. The connection is released with it and is
    /// not used again.
    pub fn deinit(c: *Connection, io: Io) void {
        const context = c.context;
        const vtable = c.vtable;
        // Closing may free this connection's embedded storage.
        defer vtable.deinit(io, context);
        c.* = undefined;
    }

    /// Read one pkt-line, turning a transport failure into its own error
    /// and the end of the stream into `error.RemoteHungUp`. It counts toward
    /// the message's limit.
    pub fn readPacket(c: *Connection, r: *Io.Reader) Self.Error!pkt_line.Packet {
        const read: pkt_line.BudgetError!pkt_line.Packet = if (c.message_limit) |*budget| budget.read(r) else pkt_line.read(r);
        return read catch |err| switch (err) {
            error.BadPacket => error.ProtocolError,
            error.EndOfStream => error.RemoteHungUp,
            error.ReadFailed => c.failure(),
            error.MessageTooLarge => c.tooLarge(),
        };
    }

    /// The server's message went past its limit, which is named.
    pub fn tooLarge(c: *Connection) error{MessageTooLarge} {
        var buf: [96]u8 = undefined;
        if (c.message_limit) |budget| c.setMessage(std.mem.print(&buf, "the server said more than {d} bytes in one message", .{budget.most.raw()}) catch aegis.assert.never("a sentence and twenty digits fit"));
        return error.MessageTooLarge;
    }

    /// Map a writer's failure to the connection's own error.
    pub fn writeFailed(c: *Connection, err: anyerror) Self.Error {
        return switch (err) {
            error.PacketTooLong => error.ProtocolError,
            error.OutOfMemory => error.OutOfMemory,
            else => c.failure(),
        };
    }
};

/// The last four kilobytes a program wrote on its standard error, read by
/// a task beside the conversation. A caller only reads it.
pub const Tail = struct {
    buffer: [4096]u8 = undefined,
    len: usize = 0,
    task: ?Io.Future(void) = null,
    /// The read end, taken from the child, whose own clean-up would
    /// close it under the reading task.
    file: ?conduit.OwnedFile = null,
    /// The read end, lent to the reading task once the program runs:
    /// `file` keeps it and closes it.
    handed: aegis.BlockingGuarded(?aegis.own.Unowned(Io.File)) = .init(null),
    handed_set: aegis.Condition = .init(),
    /// Why the reading task stopped, once it has: the pipe's end, a failed
    /// read, or a cancel, which alone leaves something for `finish`.
    stopped: ?DrainError = null,

    const DrainError = aegis.Condition.WaitError || Io.File.ReadStreamingError;

    /// Wait for the program's standard error, then read it to its end,
    /// keeping the last of it. The task begins before the program, so a
    /// program that writes there always has a reader.
    fn drain(tail: *Tail, io: Io) void {
        const file = tail.wait(io) catch |err| return tail.stop(err);
        var chunk: [1024]u8 = undefined;
        while (true) {
            const n = input.programError(file, io, &chunk) catch |err| return tail.stop(err);
            tail.keep(chunk[0..n]);
        }
    }

    fn stop(tail: *Tail, why: DrainError) void {
        tail.stopped = why;
    }

    fn wait(tail: *Tail, io: Io) aegis.Condition.WaitError!Io.File {
        var held = try tail.handed.acquire(io);
        defer held.deinit(io);
        while (true) {
            if (held.value().*) |file| return file.get();
            try held.wait(&tail.handed_set, io, .none);
        }
    }

    /// Lend the reading task `file`.
    fn hand(tail: *Tail, io: Io, file: Io.File) void {
        var held = tail.handed.acquireUncancelable(io);
        held.value().* = .of(file);
        held.deinit(io);
        tail.handed_set.signal(io);
    }

    /// Stop reading once the program has ended. All it wrote is in
    /// the pipe by then, but whatever it started may still hold the
    /// pipe open — an ssh ControlMaster, a credential daemon — and the
    /// reading task would wait for that to end too. So the task stops,
    /// and what it had not reached is read here, without waiting for
    /// more. A read that fails otherwise ends what is kept there.
    fn finish(tail: *Tail, io: Io) Io.Cancelable!void {
        if (tail.task) |*task| task.cancel(io);
        tail.task = null;
        // A task that met the pipe's end, or a read that failed, left
        // nothing more to read: only a cancel stops it short.
        if (tail.stopped) |why| if (why != error.Canceled) return;
        const owned = if (tail.file) |*owned| owned else return;
        const file = owned.borrow().*;
        var chunk: [1024]u8 = undefined;
        while (true) {
            const n = program.readAvailable(io, file, &chunk) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                else => return,
            };
            if (n == 0) return;
            tail.keep(chunk[0..n]);
        }
    }

    fn keep(tail: *Tail, bytes: []const u8) void {
        if (bytes.len >= tail.buffer.len) {
            @memcpy(&tail.buffer, bytes[bytes.len - tail.buffer.len ..]);
            tail.len = tail.buffer.len;
            return;
        }
        const room = tail.buffer.len - tail.len;
        if (bytes.len > room) {
            const drop = bytes.len - room;
            @memmove(tail.buffer[0 .. tail.len - drop], tail.buffer[drop..tail.len]);
            tail.len -= drop;
        }
        @memcpy(tail.buffer[tail.len..][0..bytes.len], bytes);
        tail.len += bytes.len;
        aegis.assert.invariant(tail.len <= tail.buffer.len, "what is kept fits the tail's buffer");
    }
};

/// A conversation over a program's standard input and output: `ssh`
/// running the service on another machine, or the service itself on this
/// one.
///
/// What the program says on its standard error — `Permission denied
/// (publickey).`, `ERROR: Repository not found.` — is, with
/// `Invocation.stderr = .capture`, read beside the conversation by a task
/// on the caller's `Io`, and its last four kilobytes kept for `diagnose`,
/// so a failure can say what the far side said rather than only that it
/// hung up. Where the caller's `Io` cannot run a second task, the program's
/// standard error is the caller's own instead, because an unread pipe is a
/// program that stops when it fills.
pub const Process = struct {
    gpa: Allocator,
    running: program.Running,
    read_buffer: []u8,
    write_buffer: []u8,
    reader: Io.File.Reader,
    writer: Io.File.Writer,
    connection: Connection,
    exited: bool = false,
    term: ?program.Term = null,
    /// A wait for the program was cancelled: the conversation is over
    /// for the caller, whatever the program is doing.
    wait_canceled: bool = false,
    /// The captured standard error, when it is captured.
    stderr: ?*Tail = null,
    /// Where what the program said goes when the conversation ends without
    /// `diagnose` having been asked: `warning.Warning.ssh_said`, in the
    /// slot `sayTo` kept for it.
    said_to: ?Said = null,
    /// When the program is to have ended, set by `endWithin`: whatever waits
    /// for it afterwards stops one still running then. An ssh has all the
    /// time it takes.
    ends_by: Io.Timeout = .none,

    /// A warning's place kept in a sink: its index there, and room in the
    /// sink's arena for as much as a tail keeps, so that filling it as the
    /// conversation closes, which returns nothing, cannot fail.
    pub const Said = struct {
        sink: *warning.Warnings,
        index: usize,
        room: []u8,

        /// Fill the slot with `said`, or give it up when there is nothing.
        fn give(s: Said, said: []const u8) void {
            if (said.len == 0) return s.withdraw();
            const kept = s.room[0..said.len];
            @memcpy(kept, said);
            s.sink.items.items[s.index] = .{ .ssh_said = kept };
        }

        /// Give the slot up: nothing is said there.
        fn withdraw(s: Said) void {
            _ = s.sink.items.orderedRemove(s.index);
        }
    };

    const vtable: Connection.VTable = .{
        .advertisement = advertisement,
        .request = request,
        .response = response,
        .failure = failure,
        .deinit = deinit,
    };

    /// Errors from `start`.
    pub const StartError = Error || program.Error;

    /// Start `invocation` with its standard input and output as the
    /// conversation. The result is the caller's, released by its
    /// connection's `deinit`.
    pub fn start(
        gpa: Allocator,
        io: Io,
        programs: program.Programs,
        invocation: program.Invocation,
    ) StartError!*Connection {
        const p = try gpa.create(Process);
        errdefer gpa.destroy(p);
        const read_buffer = try gpa.alloc(u8, pkt_line.max_line + 4);
        errdefer gpa.free(read_buffer);
        const write_buffer = try gpa.alloc(u8, 64 * 1024);
        errdefer gpa.free(write_buffer);

        // The reader of a captured standard error starts first, waiting
        // for the pipe: where `io` runs no task beside this one, the
        // program's standard error is this process's, as git leaves it.
        var effective = invocation;
        var tail: ?*Tail = null;
        errdefer if (tail) |t| {
            if (t.task) |*task| task.cancel(io);
            gpa.destroy(t);
        };
        if (invocation.stderr == .capture) {
            const t = try gpa.create(Tail);
            t.* = .{};
            if (io.concurrent(Tail.drain, .{ t, io })) |task| {
                t.task = task;
                tail = t;
                effective.stderr_on_own_task = true;
            } else |_| {
                gpa.destroy(t);
                effective.stderr = .inherit;
            }
        }
        var running = try program.start(gpa, io, programs, effective);
        errdefer running.deinit(io);
        if (tail) |t| {
            t.file = running.child.takeStderr().?;
            t.hand(io, t.file.?.borrow().*);
        }
        p.* = .{
            .gpa = gpa,
            .running = running,
            .read_buffer = read_buffer,
            .write_buffer = write_buffer,
            .reader = input.programOutput(running.child.stdoutFile().?, io, read_buffer),
            .writer = running.child.stdinFile().?.writerStreaming(io, write_buffer),
            .connection = .{ .context = undefined, .vtable = &vtable, .stateless = false },
            .stderr = tail,
        };
        p.connection.context = p;
        return &p.connection;
    }

    fn advertisement(context: *anyopaque, _: *Connection) Error!*Io.Reader {
        const p: *Process = @ptrCast(@alignCast(context)); // this vtable's context, a Process, from start
        try p.speaking();
        return &p.reader.interface;
    }

    /// The program is not waited for yet: from then on its input and output
    /// are closed, and their numbers may be other files'.
    fn speaking(p: *const Process) error{ConnectionFailed}!void {
        if (p.exited) return error.ConnectionFailed;
    }

    fn request(context: *anyopaque, _: *Connection) Error!*Io.Writer {
        const p: *Process = @ptrCast(@alignCast(context)); // this vtable's context, a Process, from start
        try p.speaking();
        return &p.writer.interface;
    }

    fn response(context: *anyopaque, c: *Connection) Error!*Io.Reader {
        const p: *Process = @ptrCast(@alignCast(context)); // this vtable's context, a Process, from start
        try p.speaking();
        p.writer.interface.flush() catch return failure(context, c);
        return &p.reader.interface;
    }

    /// Whether the conversation was cancelled: a read, a write or a wait
    /// of it answered `Canceled`.
    fn canceled(p: *Process) bool {
        if (p.wait_canceled) return true;
        if (p.readEnd().settle(error.ReadFailed) == error.Canceled) return true;
        if (p.writeEnd().settle(error.WriteFailed) == error.Canceled) return true;
        return false;
    }

    /// The program's output, with its reader's own cause.
    fn readEnd(p: *Process) aegis.io.ReadEnd {
        return .fromFile(&p.reader);
    }

    /// The program's input, with its writer's own cause.
    fn writeEnd(p: *Process) aegis.io.WriteEnd {
        return .fromFile(&p.writer);
    }

    fn failure(context: *anyopaque, c: *Connection) Error {
        const p: *Process = @ptrCast(@alignCast(context)); // this vtable's context, a Process, from start
        if (p.readEnd().settle(error.ReadFailed) == error.Canceled) return error.Canceled;
        if (p.writeEnd().settle(error.WriteFailed) == error.Canceled) return error.Canceled;
        c.clearMessage();
        return error.ConnectionFailed;
    }

    fn deinit(io: Io, context: *anyopaque) void {
        const p: *Process = @ptrCast(@alignCast(context)); // this vtable's context, a Process, from start
        p.writer.io = io;
        // A cancel that lands while the conversation closes is put back for
        // the caller's next cancelation point once it has closed, where
        // closing, which returns nothing, would lose it.
        var put_back = false;
        if (!p.exited) {
            // The end of the conversation: the program's input ends, and so
            // does this side's interest in its output, so a program still
            // writing — after a refusal half way through a pack — stops at
            // a closed pipe rather than waiting on one nobody reads. A
            // program that stopped reading has nothing more to hear.
            p.writer.interface.flush() catch |err| {
                if (p.writeEnd().settle(err) == error.Canceled) put_back = true;
            };
            if (p.running.child.takeStdout()) |stdout| {
                var owned = stdout;
                owned.deinit(io);
            }
            p.exited = true;
            if (canceled(p)) {
                // cancelled: nobody is left for the program's answer, and
                // one that never ends — an ssh whose remote never answers —
                // would hold whoever cancelled until it did
                p.running.kill(io);
            } else {
                // Closing has no one to tell how the program ended;
                // `finish` is where that is asked.
                _ = p.awaitEnd(io) catch |err| switch (err) {
                    error.Canceled => {
                        put_back = true;
                        p.running.kill(io);
                    },
                    else => {},
                };
            }
        }
        if (p.stderr) |tail| {
            tail.finish(io) catch {
                put_back = true;
            };
            if (tail.file) |*file| file.deinit(io);
            if (p.said_to) |slot| slot.give(std.mem.trim(u8, tail.buffer[0..tail.len], " \t\r\n"));
            p.gpa.destroy(tail);
        }
        p.running.deinit(io);
        p.gpa.free(p.read_buffer);
        p.gpa.free(p.write_buffer);
        p.gpa.destroy(p);
        if (put_back) io.recancel();
    }

    /// Wait for the program's end: how it ended, or `null` for one stopped
    /// because it had not by `ends_by`.
    fn awaitEnd(p: *Process, io: Io) (conduit.Child.WaitError || conduit.Child.WaitTimeoutError)!?program.Term {
        if (p.ends_by == .none) return try p.running.wait(io);
        if (try p.running.waitTimeout(io, p.ends_by)) |term| return term;
        p.running.kill(io);
        return null;
    }

    /// Say that nothing more is asked of the program and that it has
    /// `limit` from now to end in: its input is closed, and `finish`,
    /// `diagnose` and `deinit` stop it if it still runs when that has
    /// passed. This itself waits for nothing, so several programs may be
    /// told together and share the time. The first limit given stands.
    pub fn endWithin(c: *Connection, io: Io, limit: Io.Duration) void {
        const p = of(c) orelse return;
        if (p.exited or p.ends_by != .none) return;
        p.ends_by = (Io.Timeout{ .duration = .{ .raw = limit, .clock = .awake } }).toDeadline(io);
        // Bytes a write left unsent are still tried by whoever waits.
        if (p.writer.interface.buffered().len == 0) p.running.child.closeStdin(io);
    }

    /// The program behind `c`, or `null` when `c` is another transport's
    /// conversation: these three are public, and a connection is a
    /// `Process` only when it carries its vtable.
    fn of(c: *Connection) ?*Process {
        if (c.vtable != &vtable) return null;
        return @ptrCast(@alignCast(c.context)); // the vtable is this type's, which only start installs, beside a Process
    }

    /// Borrow a native process's buffered streams for one exclusive operation.
    /// Buffer contents survive between operations, while reads and writes use
    /// this operation's Io. The caller serializes the entire borrow, including
    /// consumption of any returned bytes. A foreign transport is refused, and
    /// so is a program already waited for.
    pub fn streams(c: *Connection, io: Io) Self.Error!struct { reader: *Io.Reader, writer: *Io.Writer } {
        const p = of(c) orelse return error.ConnectionFailed;
        try p.speaking();
        p.reader.io = io;
        p.writer.io = io;
        return .{ .reader = &p.reader.interface, .writer = &p.writer.interface };
    }

    /// Have what the program writes on its standard error handed to `sink`
    /// as `ssh_said` when the conversation ends well. Its place among the
    /// warnings is taken now, where the program starts, as ssh's words come
    /// before what follows them, and the room for them with it.
    pub fn sayTo(c: *Connection, sink: ?*warning.Warnings) Allocator.Error!void {
        const p = of(c) orelse return;
        const w = sink orelse return;
        // Nothing captured has nothing to say.
        if (p.stderr == null or p.said_to != null) return;
        const a = w.arena.allocator();
        const room = try a.alloc(u8, @sizeOf(@FieldType(Tail, "buffer")));
        try w.items.append(a, .{ .ssh_said = room[0..0] });
        p.said_to = .{ .sink = w, .index = w.items.items.len - 1, .room = room };
    }

    /// Close the program's input and output and wait for it: whether it
    /// succeeded, which one stopped by `endWithin`'s limit did not. One that
    /// is still writing stops at the closed pipe, as after git's
    /// `finish_connect`. The connection stays open for `deinit`.
    pub fn finish(c: *Connection, io: Io) Self.Error!void {
        const p = of(c) orelse return;
        if (p.exited) return;
        p.writer.io = io;
        // A program that stopped reading has ended or will; its exit
        // status, waited for next, is the answer. A cancel is returned,
        // and `deinit` stops the program, where the wait would hold the
        // caller until it ended.
        p.writer.interface.flush() catch |err| {
            if (p.writeEnd().settle(err) == error.Canceled) return error.Canceled;
        };
        p.exited = true;
        if (p.running.child.takeStdout()) |stdout| {
            var owned = stdout;
            owned.deinit(io);
        }
        const term = (p.awaitEnd(io) catch |err| switch (err) {
            error.Canceled => {
                p.wait_canceled = true;
                return error.Canceled;
            },
            else => return error.TransportProgramFailed,
        }) orelse return error.TransportProgramFailed;
        p.term = term;
        switch (term) {
            .exited => |code| if (code != 0) return error.TransportProgramFailed,
            else => return error.TransportProgramFailed,
        }
    }

    /// How a program that ended the conversation early ended: its exit
    /// code, `null` when it was killed or could not be waited for, and the
    /// last of what it wrote on its standard error, empty when that was not
    /// captured. The program's input and output are closed and it is waited
    /// for: one that is writing still stops at the closed pipe.
    pub fn diagnose(c: *Connection, io: Io) Io.Cancelable!struct { code: ?u32, stderr: []const u8 } {
        const p = of(c) orelse return .{ .code = null, .stderr = "" };
        // What it said is the failure's now, not a warning.
        if (p.said_to) |slot| slot.withdraw();
        p.said_to = null;
        if (!p.exited) {
            p.exited = true;
            if (canceled(p)) {
                // as `deinit`: a cancelled conversation's program is stopped
                p.running.kill(io);
                return error.Canceled;
            }
            if (p.running.child.takeStdout()) |stdout| {
                var owned = stdout;
                owned.deinit(io);
            }
            p.term = p.awaitEnd(io) catch |err| switch (err) {
                error.Canceled => {
                    p.wait_canceled = true;
                    return error.Canceled;
                },
                else => null,
            };
        }
        var said: []const u8 = "";
        if (p.stderr) |tail| {
            try tail.finish(io);
            said = tail.buffer[0..tail.len];
        }
        const code: ?u32 = if (p.term) |term| switch (term) {
            .exited => |value| value,
            else => null,
        } else null;
        return .{ .code = code, .stderr = said };
    }
};

test "the last of a program's standard error is what is kept" {
    var tail: Tail = .{};
    tail.keep("first line\n");
    try std.testing.expectEqualStrings("first line\n", tail.buffer[0..tail.len]);
    var big: [5000]u8 = undefined;
    @memset(&big, 'x');
    big[big.len - 1] = '!';
    tail.keep(&big);
    try expect.equal(@as(usize, 4096), tail.len);
    try expect.equal(@as(u8, '!'), tail.buffer[tail.len - 1]);
    tail.len = 4000;
    tail.keep("0123456789abcdefghijklmnopqrstuvwxyz0123456789abcdefghijklmnopqrstuvwxyz0123456789abcdefghijklmnopqrstuvwxyz0123456789");
    try expect.equal(@as(usize, 4096), tail.len);
    try std.testing.expect(std.mem.endsWith(u8, tail.buffer[0..tail.len], "6789"));
}

test "a conversation that is not a program's is not read as one" {
    // Another transport's context, as large as a Process would be.
    var other: [@sizeOf(Process)]u8 align(@alignOf(Process)) = @splat(0xaa);
    const vtable: Connection.VTable = .{
        .advertisement = undefined,
        .request = undefined,
        .response = undefined,
        .failure = undefined,
        .deinit = undefined,
    };
    var c: Connection = .{ .context = &other, .vtable = &vtable, .stateless = false };
    try expect.failure(error.ConnectionFailed, Process.streams(&c, std.testing.io));
    try Process.sayTo(&c, null);
    for (other) |byte| try expect.equal(0xaa, byte);
    try Process.finish(&c, std.testing.io);
    const ended = try Process.diagnose(&c, std.testing.io);
    try expect.equal(null, ended.code);
    try std.testing.expectEqualStrings("", ended.stderr);
    for (other) |byte| try expect.equal(0xaa, byte);
}

const builtin = @import("builtin");
const testing_io = @import("../testing/io.zig");
const testremote = @import("../testing/remote.zig");

test "a program's standard error is read from its first byte, and stays its own where no task can read it" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest; // `sh` is the program
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var env = try testremote.environ(gpa);
    defer env.deinit();
    {
        const c = try Process.start(gpa, io, .{ .environ = &env }, .{ .argv = &.{ "sh", "-c", "printf said >&2" }, .stderr = .capture });
        defer c.deinit(io);
        const ended = try Process.diagnose(c, io);
        try std.testing.expectEqualStrings("said", ended.stderr);
        try expect.equal(@as(?u32, 0), ended.code);
    }
    // An `Io` that runs no task beside the caller's: nothing is captured,
    // and the program starts as it would with its standard error left alone.
    var threaded: Io.Threaded = .init(gpa, .{ .async_limit = .nothing, .concurrent_limit = .nothing });
    defer threaded.deinit();
    const alone = threaded.io();
    const c = try Process.start(gpa, alone, .{ .environ = &env }, .{ .argv = &.{"true"}, .stderr = .capture });
    defer c.deinit(alone);
    const ended = try Process.diagnose(c, alone);
    try std.testing.expectEqualStrings("", ended.stderr);
    try expect.equal(@as(?u32, 0), ended.code);
}

test "a program that never stops writing ends when it is asked whether it succeeded" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest; // `yes` is the program
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var env = try testremote.environ(gpa);
    defer env.deinit();
    const c = try Process.start(gpa, io, .{ .environ = &env }, .{ .argv = &.{"yes"}, .stderr = .capture });
    defer c.deinit(io);
    var asking: testing_io.Watched(Process.finish) = .{ .io = io };
    try asking.start(.{ c, io });
    asking.wait(.fromNow(io, .{ .raw = .fromSeconds(60), .clock = .awake })) catch |err| {
        std.debug.print("`yes` was still running 60 s after it was asked whether it succeeded\n", .{});
        asking.cancel() catch {}; // what the wait came to no longer matters
        return err;
    };
    try expect.failure(error.TransportProgramFailed, asking.finish());
}

test "a program that never stops writing ends when it is asked how it ended, and is neither read nor written after" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest; // `yes` is the program
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var env = try testremote.environ(gpa);
    defer env.deinit();
    const c = try Process.start(gpa, io, .{ .environ = &env }, .{ .argv = &.{"yes"}, .stderr = .capture });
    defer c.deinit(io);
    var asking: testing_io.Watched(Process.diagnose) = .{ .io = io };
    try asking.start(.{ c, io });
    asking.wait(.fromNow(io, .{ .raw = .fromSeconds(60), .clock = .awake })) catch |err| {
        std.debug.print("`yes` was still running 60 s after it was asked how it ended\n", .{});
        _ = asking.cancel() catch {}; // what the wait came to no longer matters
        return err;
    };
    const ended = try asking.finish();
    try std.testing.expect(ended.code == null or ended.code.? != 0);
    try expect.failure(error.ConnectionFailed, Process.streams(c, io));
    try expect.failure(error.ConnectionFailed, c.advertisement());
    try expect.failure(error.ConnectionFailed, c.request());
    try expect.failure(error.ConnectionFailed, c.response());
}

test "a standard error read on a task of its own is read to its last byte once the program has ended, on every system" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var env = try testremote.environ(gpa);
    defer env.deinit();
    // git, the one program every system here runs, says why it refused.
    var running = try program.start(gpa, io, .{ .environ = &env }, .{ .argv = &.{ "git", "frobnicate" }, .stderr = .capture, .stderr_on_own_task = true });
    defer running.deinit(io);
    var file = running.child.takeStderr().?;
    defer file.deinit(io);
    _ = try running.wait(io);
    // What `Tail.finish` reads once its task is cancelled: on Windows an
    // end for overlapped reads answered nothing, and what ssh said was lost.
    var said: [4096]u8 = undefined;
    var got: usize = 0;
    while (true) {
        const n = try program.readAvailable(io, file.borrow().*, said[got..]);
        if (n == 0) break;
        got += n;
    }
    try std.testing.expect(std.mem.find(u8, said[0..got], "frobnicate") != null);
}

fn closeThenSleep(io: Io, c: *Connection) Io.Cancelable!void {
    c.deinit(io);
    try io.sleep(aegis.units.Duration(.second, i64).literal("2s").toIoDuration(), .awake);
}

test "a cancel that lands while a conversation closes is put back for the caller, not lost" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest; // `sleep` is the program
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var env = try testremote.environ(gpa);
    defer env.deinit();
    // A program that does not end when its input does: closing waits for it.
    const c = try Process.start(gpa, io, .{ .environ = &env }, .{ .argv = &.{ "sleep", "30" }, .stderr = .ignore });
    var closing = try io.concurrent(closeThenSleep, .{ io, c });
    try expect.failure(error.Canceled, closing.cancel(io));
}

test {
    _ = input;
}
