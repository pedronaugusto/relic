//! The wire layer's input seam: where bytes from outside enter it. What a
//! server, a helper program or a credential daemon says, and the files the
//! wire reads (a cookie jar, a credential store, a pinned key), come in
//! through the functions here and nowhere else in the layer; everything
//! else parses what these hand back as the untrusted input it is. A whole
//! file is held to a limit named here; a reader made here is read through
//! the parser above it, which holds each read to its own bound (a pkt-line's
//! length, a request's most, a credential's).
const builtin = @import("builtin");
const std = @import("std");
const expect = @import("shakedown").expect;
const reactor = @import("reactor");
const aegis = @import("aegis");
const testing_io = @import("../testing/io.zig");
const Io = std.Io;

/// How much of a whole file a read takes: each read names the file it is.
pub const Limit = enum {
    /// `http.pinnedPubkey`'s file: curl's `MAX_PINNED_PUBKEY_SIZE`, past
    /// which the file matches nothing.
    pinned_key,

    fn bytes(limit: Limit) aegis.units.Bytes(u64) {
        return switch (limit) {
            .pinned_key => .literal("1MiB"),
        };
    }
};

/// The file at `path` under `dir`, at most `limit`'s bytes, owned by the
/// caller; one longer is `error.StreamTooLong`.
pub fn wholeFile(io: Io, dir: Io.Dir, path: []const u8, gpa: std.mem.Allocator, limit: Limit) aegis.own.ReadFileError![]u8 {
    return aegis.own.readFile(io, dir, path, gpa, limit.bytes());
}

/// A reader over a file the wire reads whole, a line at a time or into
/// wiped storage: a cookie jar, a credential store's file.
pub fn file(opened: Io.File, io: Io, buffer: []u8) Io.File.Reader {
    return opened.reader(io, buffer);
}

/// A reader over what a program the conversation runs writes on its
/// standard output: `ssh`, a service run on this machine, a proxy command.
pub fn programOutput(output: Io.File, io: Io, buffer: []u8) Io.File.Reader {
    return output.readerStreaming(io, buffer);
}

/// What a program wrote on its standard error, as much as `buffer` holds
/// and is there: `error.EndOfStream` once it is all read.
pub fn programError(stderr: Io.File, io: Io, buffer: []u8) Io.File.ReadStreamingError!usize {
    return stderr.readStreaming(io, &.{buffer});
}

/// A reader over a socket: a `git://` server, a credential daemon's client,
/// or the daemon answering one.
pub fn socket(stream: Io.net.Stream, io: Io, buffer: []u8) Io.net.Stream.Reader {
    return stream.reader(io, buffer);
}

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

test "a whole file past its limit is refused, and one within it is its bytes" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "small", .data = "key\n" });
    const bytes = try wholeFile(io, tmp.dir, "small", gpa, .pinned_key);
    defer gpa.free(bytes);
    try std.testing.expectEqualStrings("key\n", bytes);
    const big = try gpa.alloc(u8, 1024 * 1024 + 1);
    defer gpa.free(big);
    @memset(big, 'x');
    try tmp.dir.writeFile(io, .{ .sub_path = "big", .data = big });
    try expect.failure(error.StreamTooLong, wholeFile(io, tmp.dir, "big", gpa, .pinned_key));
}
