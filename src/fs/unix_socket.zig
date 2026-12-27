//! Reads of a unix socket: the input seam for what a daemon on this machine,
//! or its client, says (git's credential cache, the fsmonitor daemon). It
//! stands in the file layer, beneath every layer that talks to one, and what
//! reads the bytes these hand back parses them as the input they are.
const builtin = @import("builtin");
const std = @import("std");
const expect = @import("shakedown").expect;
const reactor = @import("reactor");
const aegis = @import("aegis");
const testing_io = @import("../testing/io.zig");
const Io = std.Io;

/// Whether a read that begins to wait on a unix socket just as the other end
/// shuts or closes it can miss that, and wait for good: the system's own
/// fault, of Windows (OpenJDK's JDK-8279916) and of macOS. A socket whose own
/// sending side is shut hears it.
pub const unix_read_misses_end = builtin.target.os.tag == .windows or builtin.target.os.tag.isDarwin();

/// Reads what `stream`, a connected unix socket only this caller reads, has
/// for `buffer`, waiting for the first of it; 0 is the other end's end. Any
/// `Io` over the system's sockets.
///
/// Where a read that waits can miss that end, none does: it takes what is
/// there, and with nothing there waits for readiness, asked again every
/// 100 ms, as that wait can miss the end too. On Windows the socket is
/// non-blocking from then on, which std's reads and writes of it, all
/// overlapped, do not heed.
pub fn readUnix(io: Io, stream: Io.net.Stream, buffer: []u8) Io.net.Stream.Reader.Error!usize {
    aegis.assert.invariant(buffer.len > 0, "a read has room for a byte");
    if (!unix_read_misses_end) return readStream(io, stream, buffer);
    const again: aegis.units.Duration(.millisecond, u32) = .literal("100ms");
    if (builtin.target.os.tag == .windows) try neverBlock(io, stream);
    while (true) {
        if (try readNow(io, stream, buffer)) |n| return n;
        reactor.wait(io, .{ .readable = stream.socket.handle }, .{ .duration = .{ .raw = again.toIoDuration(), .clock = .awake } }) catch |err| switch (err) {
            error.Timeout => {},
            error.Canceled => return error.Canceled,
            error.Unsupported, error.Unexpected => return error.Unexpected,
        };
    }
}

/// A reader over `stream`, a connected unix socket only it reads, whose every
/// read is `readUnix`'s: a credential daemon's answer, the fsmonitor
/// daemon's. As std's, it keeps why a read failed in `err`.
pub fn unixSocket(stream: Io.net.Stream, io: Io, buffer: []u8) Io.net.Stream.Reader {
    var r = stream.reader(io, buffer);
    r.interface.vtable = &.{ .stream = streamUnix, .readVec = readVecUnix };
    return r;
}

fn streamUnix(r: *Io.Reader, w: *Io.Writer, limit: Io.Limit) Io.Reader.StreamError!usize {
    var data: [1][]u8 = .{limit.slice(try w.writableSliceGreedy(1))};
    const n = try readVecUnix(r, &data);
    w.advance(n);
    return n;
}

fn readVecUnix(r: *Io.Reader, data: [][]u8) Io.Reader.Error!usize {
    const s: *Io.net.Stream.Reader = @alignCast(@fieldParentPtr("interface", r));
    var rooms: [8][]u8 = undefined;
    const count, const asked = try r.writableVector(&rooms, data);
    aegis.assert.invariant(count > 0, "a read has somewhere to go");
    const n = readUnix(s.io, s.stream, rooms[0]) catch |err| {
        s.err = err;
        return error.ReadFailed;
    };
    if (n == 0) return error.EndOfStream;
    if (n <= asked) return n;
    // Into the reader's own buffer, as nothing else was asked for.
    r.end += n - asked;
    return asked;
}

fn readStream(io: Io, stream: Io.net.Stream, buffer: []u8) Io.net.Stream.Reader.Error!usize {
    var data: [1][]u8 = .{buffer};
    return stream.read(io, &data);
}

/// What `stream` has for `buffer` now, null with nothing there.
fn readNow(io: Io, stream: Io.net.Stream, buffer: []u8) Io.net.Stream.Reader.Error!?usize {
    if (builtin.target.os.tag != .windows) {
        // With bytes there, the end or an error, a read returns at once: no
        // other reader takes them first. Null is an `Io` whose sockets are
        // not the system's, nor its fault theirs.
        if (reactor.net.peek(io, stream.socket.handle) == .idle) return null;
        return try readStream(io, stream, buffer);
    }
    const windows = std.os.windows;
    var into: [1]windows.AFD.WSABUF(.@"var") = .{.{ .len = std.math.lossyCast(u32, buffer.len), .buf = buffer.ptr }};
    // Not overlapped, it is refused on a non-blocking socket where it would wait.
    const receive: windows.AFD.RECV_INFO = .{ .BufferArray = &into, .BufferCount = into.len, .AfdFlags = .{ .NO_FAST_IO = true }, .TdiFlags = .{ .NORMAL = true } };
    const done = try afdControl(io, stream, .{ .nonblocking = true }, windows.IOCTL.AFD.RECEIVE, std.mem.asBytes(&receive));
    return switch (done.u.Status) {
        .SUCCESS => done.Information,
        .DEVICE_NOT_READY => null,
        .INSUFFICIENT_RESOURCES => error.SystemResources,
        .CONNECTION_RESET, .REMOTE_DISCONNECT, .LOCAL_DISCONNECT => error.ConnectionResetByPeer,
        .IO_TIMEOUT => error.ConnectionTimedOut,
        else => |status| windows.unexpectedStatus(status),
    };
}

/// Windows: what `ioctlsocket` does with `FIONBIO`, for a socket Winsock did
/// not make.
fn neverBlock(io: Io, stream: Io.net.Stream) Io.net.Stream.Reader.Error!void {
    const windows = std.os.windows;
    // `AFD_INFORMATION`, its union told by `AFD_NONBLOCKING_MODE`.
    const Information = extern struct { kind: u32, value: extern union { boolean: u8, large: i64 } };
    var mode: Information = .{ .kind = 2, .value = .{ .large = 0 } };
    mode.value.boolean = 1;
    // The driver answers this one within the call, and calls nothing back:
    // asked as for one that may take its time, std would wait for that.
    const done = try afdControl(io, stream, .{ .nonblocking = false }, windows.IOCTL.AFD.SET_INFORMATION, std.mem.asBytes(&mode));
    if (done.u.Status != .SUCCESS) return windows.unexpectedStatus(done.u.Status);
}

fn afdControl(io: Io, stream: Io.net.Stream, flags: Io.File.Flags, code: std.os.windows.CTL_CODE, in: []const u8) Io.Cancelable!std.os.windows.IO_STATUS_BLOCK {
    const done = try io.operate(.{ .device_io_control = .{
        .file = .{ .handle = stream.socket.handle, .flags = flags },
        .code = code,
        .in = in,
    } });
    return done.device_io_control;
}

test "a socket read until its end has its bytes and that end, however late they come" {
    const io = std.testing.io;
    const address = try Io.net.IpAddress.parse("127.0.0.1", 0);
    var listener = try address.listen(io, .{});
    defer listener.deinit(io);
    const stream = try listener.socket.address.connect(io, .{ .mode = .stream });
    defer stream.close(io);
    var layer: testing_io.EarlyReads = .init(io, .{});
    var other = try io.concurrent(testing_io.answerThenClose, .{ &listener, io, &layer, "said\n" });
    defer other.cancel(io) catch {};
    var bytes: [16]u8 = undefined;
    var len: usize = 0;
    while (true) {
        const n = try readUnix(layer.io(), stream, bytes[len..]);
        if (n == 0) break;
        len += n;
    }
    try std.testing.expectEqualStrings("said\n", bytes[0..len]);
    if (unix_read_misses_end) try testing_io.expectNoneWaited(&layer);
}

test "a reader over a unix socket has its lines and its end, and keeps why it failed" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const address = try Io.net.IpAddress.parse("127.0.0.1", 0);
    var listener = try address.listen(io, .{});
    defer listener.deinit(io);
    // Read into its buffer, a line at a time, and past it into the caller's.
    for ([_]usize{ 8, 0 }) |held| {
        const stream = try listener.socket.address.connect(io, .{ .mode = .stream });
        defer stream.close(io);
        var layer: testing_io.EarlyReads = .init(io, .{});
        var other = try io.concurrent(testing_io.answerThenClose, .{ &listener, io, &layer, "one\ntwo\nthree\n" });
        defer other.cancel(io) catch {};
        var buffer: [8]u8 = undefined;
        var r = unixSocket(stream, layer.io(), buffer[0..held]);
        if (held != 0) {
            try std.testing.expectEqualStrings("one\n", try r.interface.takeDelimiterInclusive('\n'));
            try std.testing.expectEqualStrings("two\n", try r.interface.takeDelimiterInclusive('\n'));
        }
        const rest = try r.interface.allocRemaining(gpa, .limited(64));
        defer gpa.free(rest);
        try std.testing.expectEqualStrings(if (held != 0) "three\n" else "one\ntwo\nthree\n", rest);
        try other.await(io);
        if (unix_read_misses_end) try testing_io.expectNoneWaited(&layer);
    }
    const stream = try listener.socket.address.connect(io, .{ .mode = .stream });
    defer stream.close(io);
    var r = unixSocket(stream, io, &.{});
    var asking = try io.concurrent(takeOne, .{&r});
    try expect.failure(error.ReadFailed, asking.cancel(io));
    try expect.equal(@as(?Io.net.Stream.Reader.Error, error.Canceled), r.err);
}

fn takeOne(r: *Io.net.Stream.Reader) Io.Reader.Error!void {
    var byte: [1]u8 = undefined;
    try r.interface.readSliceAll(&byte);
}

test "a cancel ends a read of a socket with nothing to read" {
    const io = std.testing.io;
    const address = try Io.net.IpAddress.parse("127.0.0.1", 0);
    var listener = try address.listen(io, .{});
    defer listener.deinit(io);
    const stream = try listener.socket.address.connect(io, .{ .mode = .stream });
    defer stream.close(io);
    var room: [16]u8 = undefined;
    var layer: testing_io.EarlyReads = .init(io, .{});
    var waiting = try io.concurrent(readUnix, .{ layer.io(), stream, &room });
    testing_io.untilEmpty(&layer, io) catch |err| {
        _ = waiting.cancel(io) catch {};
        return err;
    };
    try expect.failure(error.Canceled, waiting.cancel(io));
    // A receive refused, or a read that waits; on macOS the wait comes
    // before any read.
    const seen = layer.state;
    if (builtin.target.os.tag == .windows) {
        try std.testing.expect(seen.refused != 0);
    } else try expect.equal(@as(usize, if (unix_read_misses_end) 0 else 1), seen.early);
}

test "an answer longer than a socket holds is written whole after a read of it, to a slow reader" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const address = try Io.net.IpAddress.parse("127.0.0.1", 0);
    var listener = try address.listen(io, .{});
    defer listener.deinit(io);
    const client = try listener.socket.address.connect(io, .{ .mode = .stream });
    defer client.close(io);
    const long = try gpa.alloc(u8, 8 * 1024 * 1024);
    defer gpa.free(long);
    for (long, 0..) |*byte, i| byte.* = @truncate(i / 251);
    var answering = try io.concurrent(answerAfterRead, .{ &listener, io, long });
    defer answering.cancel(io) catch {};
    var w = client.writer(io, &.{});
    try w.interface.writeAll("ask\n");
    const a_while: aegis.units.Duration(.millisecond, u32) = .literal("50ms");
    try io.sleep(a_while.toIoDuration(), .awake);
    const got = try gpa.alloc(u8, long.len);
    defer gpa.free(got);
    var r = client.reader(io, &.{});
    try r.interface.readSliceAll(got);
    try answering.await(io);
    try std.testing.expect(std.mem.eql(u8, long, got));
}

fn answerAfterRead(listener: *Io.net.Server, io: Io, answer: []const u8) anyerror!void {
    const stream = try listener.accept(io);
    defer stream.close(io);
    var asked: [16]u8 = undefined;
    _ = try readUnix(io, stream, &asked);
    var w = stream.writer(io, &.{});
    try w.interface.writeAll(answer);
}
