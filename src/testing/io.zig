//! Count submissions through the caller's Io, regardless of where the
//! executor runs them: a layer whose state is the counts, so each test
//! holds its own. Await every submitted task before reading them.
const std = @import("std");
const builtin = @import("builtin");
const expect = @import("shakedown").expect;
const aegis = @import("aegis");
const reactor = @import("reactor");
const Io = std.Io;
const shakedown = @import("shakedown");
const hash = @import("../hash/hash.zig");
const Oid = hash.Oid;

pub const Counts = struct {
    /// Resolve nonblocking group work inline too: a single-threaded executor
    /// ordinarily refuses concurrent submissions. Forward them as async work
    /// so all requested tasks run, with the same group lifetime and awaits.
    inline_groups: bool = false,
    async_count: std.atomic.Value(usize) = .init(0),
    concurrent_count: std.atomic.Value(usize) = .init(0),
    group_async: std.atomic.Value(usize) = .init(0),
    group_concurrent: std.atomic.Value(usize) = .init(0),

    pub fn expectSettled(c: *const Counts, async_groups: usize, concurrent_groups: usize) !void {
        try expect.equal(@as(usize, 0), c.async_count.load(.monotonic));
        try expect.equal(@as(usize, 0), c.concurrent_count.load(.monotonic));
        try expect.equal(async_groups, c.group_async.load(.monotonic));
        try expect.equal(concurrent_groups, c.group_concurrent.load(.monotonic));
    }
};

pub const Tasks = shakedown.Layer(Counts, .{
    .async = async,
    .concurrent = concurrent,
    .groupAsync = groupAsync,
    .groupConcurrent = groupConcurrent,
});

fn async(userdata: ?*anyopaque, result: []u8, result_alignment: std.mem.Alignment, context: []const u8, context_alignment: std.mem.Alignment, start: *const fn (*const anyopaque, *anyopaque) void) ?*Io.AnyFuture {
    const l = Tasks.of(userdata);
    _ = l.state.async_count.fetchAdd(1, .monotonic);
    return l.base.vtable.async(l.base.userdata, result, result_alignment, context, context_alignment, start);
}

fn concurrent(userdata: ?*anyopaque, result_len: usize, result_alignment: std.mem.Alignment, context: []const u8, context_alignment: std.mem.Alignment, start: *const fn (*const anyopaque, *anyopaque) void) Io.ConcurrentError!*Io.AnyFuture {
    const l = Tasks.of(userdata);
    _ = l.state.concurrent_count.fetchAdd(1, .monotonic);
    return l.base.vtable.concurrent(l.base.userdata, result_len, result_alignment, context, context_alignment, start);
}

fn groupAsync(userdata: ?*anyopaque, group: *Io.Group, context: []const u8, context_alignment: std.mem.Alignment, start: *const fn (*const anyopaque) void) void {
    const l = Tasks.of(userdata);
    _ = l.state.group_async.fetchAdd(1, .monotonic);
    l.base.vtable.groupAsync(l.base.userdata, group, context, context_alignment, start);
}

fn groupConcurrent(userdata: ?*anyopaque, group: *Io.Group, context: []const u8, context_alignment: std.mem.Alignment, start: *const fn (*const anyopaque) void) Io.ConcurrentError!void {
    const l = Tasks.of(userdata);
    _ = l.state.group_concurrent.fetchAdd(1, .monotonic);
    if (l.state.inline_groups) return l.base.vtable.groupAsync(l.base.userdata, group, context, context_alignment, start);
    return l.base.vtable.groupConcurrent(l.base.userdata, group, context, context_alignment, start);
}

/// The base's directory listings with every entry's kind unknown, as a
/// filesystem that keeps no kind beside a name gives them; `hidden` counts
/// the entries.
pub const UnknownKinds = shakedown.Layer(struct { hidden: usize = 0 }, .{ .dirRead = readUnknown });

fn readUnknown(userdata: ?*anyopaque, reader: *Io.Dir.Reader, entries: []Io.Dir.Entry) Io.Dir.Reader.Error!usize {
    const l = UnknownKinds.of(userdata);
    const n = try l.base.vtable.dirRead(l.base.userdata, reader, entries);
    for (entries[0..n]) |*entry| entry.kind = .unknown;
    l.state.hidden += n;
    return n;
}

/// The base, in which no file can be created. `timestampResolution` asked
/// through it takes the repository's directory as exact and keeps that, so
/// what a test then stops at every call, or counts, never measures the
/// real disk's clock, which no two runs share.
pub const Unwritable = shakedown.Layer(struct { unused: u8 = 0 }, .{ .dirCreateFile = refuseCreate });

fn refuseCreate(_: ?*anyopaque, _: Io.Dir, _: []const u8, _: Io.Dir.CreateFileOptions) Io.File.OpenError!Io.File {
    return error.AccessDenied;
}

/// The base, in which each file written says it was at a time the test
/// chooses. A file and the index written within one tick of a disk's clock
/// have one time in one run and two in the next, and relic reads a file as
/// old as its index once more, as git does: what a test stops at every call
/// needs every run to be the same run. The time is set on the file after each
/// write, so that a stat made past the `Io` finds it too.
pub const WriteTimes = shakedown.Layer(struct {
    /// The first write's.
    from: Io.Timestamp,
    order: Order,
    writes: std.atomic.Value(u32) = .init(0),

    pub const Order = enum {
        /// Each write a millisecond after the one before.
        apart,
        /// Every write at the first one's time.
        together,
    };
}, .{
    .operate = timedOperate,
    .dirCreateFile = timedCreate,
    .fileWritePositional = timedWrite,
    .fileWriteFileStreaming = timedCopy,
    .fileWriteFilePositional = timedCopyAt,
    .fileSetLength = timedSetLength,
});

fn stampWrite(l: *WriteTimes, file: Io.File) void {
    // A pipe or a terminal keeps no such time.
    if (file.stat(l.base)) |written| {
        if (written.kind != .file) return;
    } else |err| switch (err) {
        // Windows tells nothing of a file opened only to write, and lets its
        // time be set. It does tell of a pipe.
        error.AccessDenied => {},
        else => std.debug.panic("a written file's kind cannot be read: {t}", .{err}),
    }
    const before: i96 = l.state.writes.fetchAdd(1, .monotonic);
    const late = if (l.state.order == .apart) before * std.time.ns_per_ms else 0;
    file.setTimestamps(l.base, .{ .modify_timestamp = .{ .new = .{ .nanoseconds = l.state.from.nanoseconds + late } } }) catch |err|
        std.debug.panic("a written file's time cannot be set: {t}", .{err});
}

/// `base` for a sweep, which holds each of its runs to the calls of the
/// first: every file a run writes is of one time, an hour from now and so
/// after every file that was there. relic then reads what it wrote beside an
/// index as old once more in every run, and those calls are stopped at too.
pub fn sweepTimes(base: Io) WriteTimes {
    // Never a whole second, which a file system that keeps no less would give.
    const from = (Io.Clock.real.now(base).toSeconds() + std.time.s_per_hour) * @as(i96, std.time.ns_per_s) + std.time.ns_per_us;
    return .init(base, .{ .from = .{ .nanoseconds = from }, .order = .together });
}

fn timedOperate(userdata: ?*anyopaque, operation: Io.Operation) Io.Cancelable!Io.Operation.Result {
    const l = WriteTimes.of(userdata);
    const result = try l.base.vtable.operate(l.base.userdata, operation);
    switch (operation) {
        .file_write_streaming => |write| if (result.file_write_streaming) |_| stampWrite(l, write.file) else |_| {},
        else => {},
    }
    return result;
}

fn timedCreate(userdata: ?*anyopaque, dir: Io.Dir, sub_path: []const u8, options: Io.Dir.CreateFileOptions) Io.File.OpenError!Io.File {
    const l = WriteTimes.of(userdata);
    const file = try l.base.vtable.dirCreateFile(l.base.userdata, dir, sub_path, options);
    // Opened without either, a file that was there keeps its time.
    if (options.truncate or options.exclusive) stampWrite(l, file);
    return file;
}

fn timedWrite(userdata: ?*anyopaque, file: Io.File, header: []const u8, data: []const []const u8, splat: usize, offset: u64) Io.File.WritePositionalError!usize {
    const l = WriteTimes.of(userdata);
    const n = try l.base.vtable.fileWritePositional(l.base.userdata, file, header, data, splat, offset);
    stampWrite(l, file);
    return n;
}

fn timedCopy(userdata: ?*anyopaque, file: Io.File, header: []const u8, reader: *Io.File.Reader, limit: Io.Limit) Io.File.Writer.WriteFileError!usize {
    const l = WriteTimes.of(userdata);
    const n = try l.base.vtable.fileWriteFileStreaming(l.base.userdata, file, header, reader, limit);
    stampWrite(l, file);
    return n;
}

fn timedCopyAt(userdata: ?*anyopaque, file: Io.File, header: []const u8, reader: *Io.File.Reader, limit: Io.Limit, offset: u64) Io.File.WriteFilePositionalError!usize {
    const l = WriteTimes.of(userdata);
    const n = try l.base.vtable.fileWriteFilePositional(l.base.userdata, file, header, reader, limit, offset);
    stampWrite(l, file);
    return n;
}

fn timedSetLength(userdata: ?*anyopaque, file: Io.File, length: u64) Io.File.SetLengthError!void {
    const l = WriteTimes.of(userdata);
    try l.base.vtable.fileSetLength(l.base.userdata, file, length);
    stampWrite(l, file);
}

/// The next client of a test's server, the caller's to close, or `null`
/// where the server's loop is to end: its task canceled, or an accept that
/// failed, which is said, since every client after it waits unanswered. A
/// client gone before it was accepted is passed over.
///
/// The server listens on port 0, which gives it a port of its own, so it
/// asks for no `reuse_address`. Its loop is ended by a cancel, not by a
/// connection made to wake it: were that refused, nothing would end it.
pub fn accept(server: *Io.net.Server, io: Io) ?Io.net.Stream {
    while (true) return server.accept(io) catch |err| switch (err) {
        error.ConnectionAborted => continue,
        error.Canceled => null,
        else => {
            std.debug.print("a test's server accepts no more clients: {t}\n", .{err});
            return null;
        },
    };
}

/// `function` run on a task of its own, so a test can stop waiting for it
/// and say so: `start`, then `wait` to a deadline, then `finish`, or
/// `cancel` where the deadline came first. It must not move once started.
pub fn Watched(comptime function: anytype) type {
    return struct {
        const Self = @This();
        const Args = std.meta.ArgsTuple(@TypeOf(function));
        const Result = @typeInfo(@TypeOf(function)).@"fn".return_type.?;

        io: Io,
        ended: Io.Event = .unset,
        task: Io.Future(Result) = undefined,

        pub fn start(w: *Self, args: Args) Io.ConcurrentError!void {
            w.task = try w.io.concurrent(run, .{ w, args });
        }

        fn run(w: *Self, args: Args) Result {
            defer w.ended.set(w.io);
            return @call(.auto, function, args);
        }

        /// Whether `function` ended by `deadline`: `error.Timeout`, and it
        /// runs on, when it did not.
        pub fn wait(w: *Self, deadline: Io.Clock.Timestamp) Io.Event.WaitTimeoutError!void {
            return w.ended.waitTimeout(w.io, .{ .deadline = deadline });
        }

        pub fn finish(w: *Self) Result {
            return w.task.await(w.io);
        }

        pub fn cancel(w: *Self) Result {
            return w.task.cancel(w.io);
        }
    };
}

/// What a socket's other end sends, to its end: what came before a read
/// that never ended is still there to print.
pub const Heard = struct {
    io: Io,
    /// The caller's, who closes it.
    stream: aegis.own.Unowned(Io.net.Stream),
    bytes: [256]u8 = undefined,
    len: usize = 0,
    /// Whether the other end's close came as a failed read: a reset, or on
    /// FreeBSD, where it never accepted this one, a socket unconnected.
    reset: bool = false,

    /// Read until the other end closes or resets; more than `bytes` holds
    /// is `error.StreamTooLong`.
    pub fn read(h: *Heard) (Io.net.Stream.Reader.Error || error{StreamTooLong})!void {
        const stream = h.stream.get();
        while (h.len < h.bytes.len) {
            // The sending side may still be open: by a read of std's, about
            // one exchange in 3,000 never ended on Windows, and one in
            // 28,000 on macOS. So read, none in 139,567 on the one, and none
            // in 5,406,672 on the other.
            const n = reactor.net.readUnix(h.io, stream, h.bytes[h.len..], .none) catch |err| switch (err) {
                error.ConnectionResetByPeer, error.SocketUnconnected => {
                    h.reset = true;
                    return;
                },
                error.Timeout, error.ConcurrencyUnavailable => unreachable, // unreachable: a read with no time to keep has neither
                else => |e| return e,
            };
            if (n == 0) return;
            h.len += n;
        }
        return error.StreamTooLong;
    }

    /// `read`, or `error.Timeout` when `deadline` comes first.
    pub fn readBy(h: *Heard, deadline: Io.Clock.Timestamp) !void {
        var reading: Watched(read) = .{ .io = h.io };
        try reading.start(.{h});
        reading.wait(deadline) catch |err| {
            // What the read came to no longer matters: it is over.
            reading.cancel() catch {};
            return err;
        };
        return reading.finish();
    }

    pub fn said(h: *const Heard) []const u8 {
        return h.bytes[0..h.len];
    }
};

/// Whether `reactor.net.readUnix` makes no read that waits: where the system's
/// own, begun just as the other end shuts or closes the socket, can miss that
/// and wait for good, on Windows (OpenJDK's JDK-8279916) and on macOS.
pub const unix_read_misses_end = builtin.target.os.tag == .windows or builtin.target.os.tag.isDarwin();

/// An `Io` that counts the reads of a socket: all of std's, those of them
/// begun with nothing there yet, neither bytes nor the end, each of which
/// waits, and on Windows the receives the driver refused for that instead.
pub const EarlyReads = shakedown.Layer(struct {
    reads: usize = 0,
    early: usize = 0,
    refused: usize = 0,
    /// Set at the first `early` or `refused`.
    empty: Io.Event = .unset,
}, .{ .operate = countEarly });

fn countEarly(userdata: ?*anyopaque, operation: Io.Operation) Io.Cancelable!Io.Operation.Result {
    const l = EarlyReads.of(userdata);
    if (operation == .net_read) {
        l.state.reads += 1;
        reactor.wait(l.base, .{ .readable = operation.net_read.socket_handle }, .{ .duration = .{ .raw = .zero, .clock = .awake } }) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            error.Timeout => {
                l.state.early += 1;
                l.state.empty.set(l.base);
            },
            error.Unsupported, error.Unexpected => {},
        };
    }
    const result = try l.base.vtable.operate(l.base.userdata, operation);
    if (builtin.target.os.tag == .windows) if (result == .device_io_control and result.device_io_control.u.Status == .DEVICE_NOT_READY) {
        l.state.refused += 1;
        l.state.empty.set(l.base);
    };
    return result;
}

/// Returns once a read through `layer` has found nothing there, so what comes
/// next comes late, however late that read began; `error.Timeout` when none
/// does. On macOS `reactor.net.readUnix` waits outside the `Io`, before any read,
/// and is given a while instead.
pub fn untilEmpty(layer: *EarlyReads, io: Io) Io.Event.WaitTimeoutError!void {
    if (builtin.target.os.tag.isDarwin()) {
        const a_while: aegis.units.Duration(.millisecond, u32) = .literal("50ms");
        return io.sleep(a_while.toIoDuration(), .awake);
    }
    const limit: aegis.units.Duration(.second, i64) = .fromRaw(30);
    try layer.state.empty.waitTimeout(io, .{ .duration = .{ .raw = limit.toIoDuration(), .clock = .awake } });
}

/// No read counted by `layer`, over a socket `untilEmpty` saw empty, waited,
/// and one was made: on Windows one the driver refused, elsewhere one
/// of std's.
pub fn expectNoneWaited(layer: *const EarlyReads) !void {
    try expect.equal(@as(usize, 0), layer.state.early);
    try std.testing.expect(0 != if (builtin.target.os.tag == .windows) layer.state.refused else layer.state.reads);
}

/// One client of `server`, told `answer` once its read through `layer` found
/// nothing there, and let go a while after that.
pub fn answerThenClose(server: *Io.net.Server, io: Io, layer: *EarlyReads, answer: []const u8) anyerror!void {
    const client = try server.accept(io);
    defer client.close(io);
    try untilEmpty(layer, io);
    var w = client.writer(io, &.{});
    try w.interface.writeAll(answer);
    const a_while: aegis.units.Duration(.millisecond, u32) = .literal("50ms");
    try io.sleep(a_while.toIoDuration(), .awake);
}

/// The bytes the calls named `call` moved, by `faults`' trace, which must
/// keep every record.
pub fn moved(faults: *shakedown.FaultIo, call: shakedown.IoCall) u64 {
    var bytes: u64 = 0;
    for (faults.trace().records()) |record| if (record.event.call == call) switch (record.event.outcome) {
        .ok => |n| bytes += n,
        .err => {},
    };
    return bytes;
}

/// How many times a file whose path ends in `end` was opened, by `faults`'
/// trace, which must keep every record and the paths.
pub fn opens(faults: *shakedown.FaultIo, end: []const u8) usize {
    var count: usize = 0;
    for (faults.trace().records()) |record| {
        if (record.event.call != .dirOpenFile) continue;
        const path = record.event.subject.path orelse continue;
        if (std.mem.endsWith(u8, path, end)) count += 1;
    }
    return count;
}

/// How many times the loose object `oid` was opened.
pub fn objectOpens(faults: *shakedown.FaultIo, oid: Oid) usize {
    var hex: [hash.max_hex_len]u8 = undefined;
    return opens(faults, oid.hex(&hex)[2..]);
}

/// `shakedown.everyFault` with a cancel at each cancelation point of the
/// operation `ctx` describes, and no other fault: each run's `check` can
/// hand its result to `cancelKept`.
pub fn everyCancel(gpa: std.mem.Allocator, io: Io, ctx: anytype) !void {
    return everyCancelIn(gpa, io, ctx, .{});
}

/// `everyCancel` at the steps of one range of the run, for a sweep too long
/// for one test (`rangeOf`). The ranges are together every step.
pub fn everyCancelIn(gpa: std.mem.Allocator, io: Io, ctx: anytype, range: shakedown.Shard) !void {
    var failed: shakedown.EveryFaultReport = .{};
    defer failed.deinit();
    var times = sweepTimes(io);
    var report = shakedown.everyFault(gpa, times.io(), ctx, .{ .errors = &.{}, .short = false, .alloc = false, .shard = range, .trace = .all, .diagnostics = &failed }) catch |err| {
        if (failed.failure) |f| std.debug.print("{t} at {?any} (first difference {?d}):\n{s}\n", .{ f.err, f.injected, f.difference, f.trace });
        return err;
    };
    defer report.deinit();
    // More tests than steps would leave one with nothing to try.
    const tried = range.range(report.steps);
    try std.testing.expect(tried.first < tried.end);
}

/// The range of a sweep that the test at `at` makes, which its own name ends
/// in: `2 of 4`. The file's text, `source`, has to hold a test for each of
/// the others, so that none can be taken out and its steps go untried.
pub fn rangeOf(at: std.lang.SourceLocation, source: []const u8) !shakedown.Shard {
    const name = std.mem.cutPrefix(u8, at.fn_name, "test.") orelse at.fn_name;
    const stem_end = std.mem.findScalarLast(u8, name, ',') orelse return error.NoRange;
    const stem = name[0..stem_end];
    const index, const count = std.mem.cut(u8, name[stem_end + 2 ..], " of ") orelse return error.NoRange;
    const range: shakedown.Shard = .{ .index = try std.fmt.parseInt(u32, index, 10) - 1, .count = try std.fmt.parseInt(u32, count, 10) };
    try std.testing.expect(range.valid());
    for (1..range.count + 1) |other| {
        const line = try std.testing.allocator.print("\ntest \"{s}, {d} of {d}\" {{\n", .{ stem, other, range.count });
        defer std.testing.allocator.free(line);
        errdefer std.debug.print("no{s}", .{line});
        try std.testing.expectEqual(1, std.mem.count(u8, source, line));
    }
    return range;
}

/// For `everyFault`'s `check`: a cancel that landed comes back as
/// `error.Canceled`, or, where the operation went on to an outcome of its
/// own, waits at the task's next cancelation point. It is never lost.
pub fn cancelKept(io: Io, result: anyerror!void, injected: ?shakedown.Injected) !void {
    const at = injected orelse return result;
    if (at.fault != .cancel) return;
    if (result) |_| {
        io.checkCancel() catch return;
    } else |err| if (err == error.Canceled) return;
    std.debug.print("a cancel at step {d} ({t}) was lost\n", .{ at.step, at.call });
    return error.CancelLost;
}

/// Cancel each call of `call` that `ctx.run(io)` makes, one run per call,
/// and expect every cancel kept: handed back as `error.Canceled`, or put
/// back for the task's next cancelation point. A read or write that a
/// cancel stops is never to be taken for the other end failing. A run
/// that makes fewer such calls than the first, as a socket's reads may
/// vary, is passed over.
pub fn eachCallCanceled(gpa: std.mem.Allocator, io: Io, ctx: anytype, call: shakedown.IoCall) !void {
    const made = made: {
        const faults = try shakedown.FaultIo.init(gpa, io, .{});
        defer faults.deinit();
        try ctx.run(faults.io());
        break :made faults.count(call);
    };
    try std.testing.expect(made != 0);
    var n: u32 = 1;
    while (n <= made) : (n += 1) {
        const plan = [_]shakedown.IoPlan.Entry{.{ .at = .{ .nth = .{ .call = call, .n = n } }, .fault = .cancel, .times = 1 }};
        const faults = try shakedown.FaultIo.init(gpa, io, .{ .plan = &plan, .trace = .all });
        defer faults.deinit();
        const result = ctx.run(faults.io());
        if (faults.fired().len == 0) continue;
        if (result) |_| {
            faults.io().checkCancel() catch continue;
        } else |err| if (err == error.Canceled) continue;
        std.debug.print("a cancel at {t} {d} of {d} was lost: {any}\n{f}", .{ call, n, made, result, faults.trace() });
        return error.CancelLost;
    }
}

/// An `Io` whose stat takes a name's component of 256 bytes or more for the
/// caller's bug, as std's does on Linux (`Dir.statFile`; a safe build panics
/// there, the others return this `error.Unexpected`), and counts them: a name
/// from outside goes to `fs.statAt` or `fs.statFollowing`, so a test expects
/// none on every system.
pub const LongNames = shakedown.Layer(struct { met: usize = 0 }, .{ .dirStatFile = statNoLongName });

/// A component one byte longer than the longest a file system here holds.
pub const long_component: *const [256]u8 = &@splat('n');

fn statNoLongName(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, options: Io.Dir.StatFileOptions) Io.Dir.StatFileError!Io.File.Stat {
    const l = LongNames.of(userdata);
    var parts = std.mem.tokenizeScalar(u8, path, '/');
    while (parts.next()) |part| if (part.len >= long_component.len) {
        l.state.met += 1;
        return error.Unexpected;
    };
    return dir.statFile(l.base, path, options);
}
