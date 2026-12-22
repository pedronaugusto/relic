//! The HTTP engine beside servers that answer as a test writes them: what
//! no `git http-backend` says, and what a client does with it.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const testing = std.testing;

const config_mod = @import("../config/config.zig");
const expect = @import("../testing/expect.zig");
const testing_io = @import("../testing/io.zig");
const auth = @import("auth.zig");
const connection = @import("connection.zig");
const smart_http = @import("smart_http.zig");
const url_mod = @import("url.zig");

/// An HTTP/1.1 server on 127.0.0.1 that answers every request as `answer`
/// does, each connection served on its own.
const Scripted = struct {
    gpa: Allocator,
    io: Io,
    listener: Io.net.Server,
    port: u16,
    answer: *const Answer,
    /// One line per request: `<method> <target>`.
    log: std.ArrayList(u8) = .empty,
    log_mutex: Io.Mutex = .init,
    /// How many bytes of the bodies `pour` writes the connections took.
    poured: std.atomic.Value(usize) = .init(0),
    task: Io.Future(void) = undefined,
    handlers: Io.Group = .init,
    stopping: std.atomic.Value(bool) = .init(false),

    const Answer = fn (s: *Scripted, request: *std.http.Server.Request) anyerror!void;

    fn start(gpa: Allocator, io: Io, answer: *const Answer) !*Scripted {
        const s = try gpa.create(Scripted);
        errdefer gpa.destroy(s);
        const address = try Io.net.IpAddress.parse("127.0.0.1", 0);
        var listener = try address.listen(io, .{ .reuse_address = true });
        errdefer listener.deinit(io);
        s.* = .{ .gpa = gpa, .io = io, .listener = listener, .port = listener.socket.address.getPort(), .answer = answer };
        s.task = io.concurrent(serve, .{s}) catch return error.SkipZigTest;
        return s;
    }

    fn stop(s: *Scripted) void {
        const io = s.io;
        s.stopping.store(true, .release);
        // Wake the accept with a connection of its own.
        const address = Io.net.IpAddress.parse("127.0.0.1", s.port) catch unreachable;
        if (address.connect(io, .{ .mode = .stream })) |stream| stream.close(io) else |_| {}
        s.task.await(io);
        s.listener.deinit(io);
        s.handlers.cancel(io);
        s.log.deinit(s.gpa);
        s.gpa.destroy(s);
    }

    /// `http://127.0.0.1:<port>/<path>`. The result is the caller's.
    fn url(s: *const Scripted, gpa: Allocator, path: []const u8) ![]u8 {
        return gpa.print("http://127.0.0.1:{d}/{s}", .{ s.port, path });
    }

    /// The requests seen so far. The result is the caller's.
    fn requests(s: *Scripted, gpa: Allocator) ![]u8 {
        s.log_mutex.lockUncancelable(s.io);
        defer s.log_mutex.unlock(s.io);
        return gpa.dupe(u8, s.log.items);
    }

    fn serve(s: *Scripted) void {
        while (!s.stopping.load(.acquire)) {
            const stream = testing_io.accept(&s.listener, s.io) orelse return;
            if (s.stopping.load(.acquire)) return stream.close(s.io);
            s.handlers.concurrent(s.io, serveConnection, .{ s, stream }) catch stream.close(s.io);
        }
    }

    fn serveConnection(s: *Scripted, stream: Io.net.Stream) void {
        defer stream.close(s.io);
        // A client that hangs up ends its connection's service.
        s.handle(stream) catch {};
    }

    fn handle(s: *Scripted, stream: Io.net.Stream) !void {
        var read_buffer: [16 * 1024]u8 = undefined;
        var write_buffer: [16 * 1024]u8 = undefined;
        var reader = stream.reader(s.io, &read_buffer);
        var writer = stream.writer(s.io, &write_buffer);
        var server = std.http.Server.init(&reader.interface, &writer.interface);
        while (true) {
            var request = server.receiveHead() catch return;
            {
                s.log_mutex.lockUncancelable(s.io);
                defer s.log_mutex.unlock(s.io);
                try s.log.print(s.gpa, "{s} {s}\n", .{ @tagName(request.head.method), request.head.target });
            }
            try s.answer(s, &request);
        }
    }

    /// Answer with `poured_whole` bytes, more than a connection holds, as
    /// far as the client takes them.
    fn pour(s: *Scripted, request: *std.http.Server.Request, status: std.http.Status, content_type: []const u8) !void {
        var buffer: [1024]u8 = undefined;
        var body = try request.respondStreaming(&buffer, .{ .respond_options = .{
            .status = status,
            .extra_headers = &.{.{ .name = "Content-Type", .value = content_type }},
        } });
        const block: [16 * 1024]u8 = @splat('x');
        while (s.poured.load(.monotonic) < poured_whole) {
            try body.writer.writeAll(&block);
            _ = s.poured.fetchAdd(block.len, .monotonic);
        }
        try body.end();
    }

    const poured_whole = 64 << 20;
};

test "a transfer whose caller stops taking it ends at once, the rest of its body left unread" {
    const gpa = testing.allocator;
    const io = testing.io;
    const server = try Scripted.start(gpa, io, struct {
        fn answer(s: *Scripted, request: *std.http.Server.Request) anyerror!void {
            return s.pour(request, .ok, "application/octet-stream");
        }
    }.answer);
    defer server.stop();
    const text = try server.url(gpa, "all.bundle");
    defer gpa.free(text);
    var room: [1024]u8 = undefined;
    var full: Io.Writer = .fixed(&room);
    try expect.failure(error.WriteFailed, smart_http.download(gpa, io, &full, try url_mod.Url.parse(text), .{}));
    // What the sockets held went out; the body did not.
    try testing.expect(server.poured.load(.monotonic) < Scripted.poured_whole / 2);
}

test "a refusal's text is read to 4 KiB, however long the server goes on" {
    const gpa = testing.allocator;
    const io = testing.io;
    const server = try Scripted.start(gpa, io, struct {
        fn answer(s: *Scripted, request: *std.http.Server.Request) anyerror!void {
            return s.pour(request, .forbidden, "text/plain; charset=utf-8");
        }
    }.answer);
    defer server.stop();
    const text = try server.url(gpa, "repo.git");
    defer gpa.free(text);
    var failure: auth.Failure = .{};
    defer failure.deinit();
    try expect.failure(error.AuthenticationFailed, smart_http.connect(gpa, io, try url_mod.Url.parse(text), .upload_pack, .{ .auth_failure = &failure }));
    try expect.equal(auth.Failure.Reason.forbidden, failure.reason);
    try expect.equal(@as(usize, 4096), failure.server_message.len);
    try testing.expect(server.poured.load(.monotonic) < Scripted.poured_whole / 2);
}

test "a redirect to a path whose query names a URL stays on its host" {
    const gpa = testing.allocator;
    const io = testing.io;
    const server = try Scripted.start(gpa, io, struct {
        fn answer(_: *Scripted, request: *std.http.Server.Request) anyerror!void {
            const location: std.http.Header = .{ .name = "Location", .value = "/there?from=http://elsewhere.invalid/" };
            if (std.mem.eql(u8, request.head.target, "/file")) return request.respond("", .{ .status = .found, .extra_headers = &.{location} });
            return request.respond("found", .{});
        }
    }.answer);
    defer server.stop();
    const text = try server.url(gpa, "file");
    defer gpa.free(text);
    var config = try config_mod.Config.parseText(gpa, "[http]\n\tfollowRedirects = true\n", .local);
    defer config.deinit();
    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try smart_http.download(gpa, io, &out.writer, try url_mod.Url.parse(text), .{ .config = &config });
    try testing.expectEqualStrings("found", out.written());
}

test "the words an HTTP server fails the first request with are the caller's to read, and its status where it has none" {
    const gpa = testing.allocator;
    const io = testing.io;
    const server = try Scripted.start(gpa, io, struct {
        fn answer(_: *Scripted, request: *std.http.Server.Request) anyerror!void {
            const plain: std.http.Header = .{ .name = "Content-Type", .value = "text/plain" };
            const said: []const std.http.Header = if (std.mem.startsWith(u8, request.head.target, "/told.git/")) &.{plain} else &.{};
            return request.respond("down until noon\n", .{ .status = .service_unavailable, .extra_headers = said });
        }
    }.answer);
    defer server.stop();
    for ([_][2][]const u8{ .{ "told.git", "down until noon" }, .{ "untold.git", "HTTP 503" } }) |case| {
        const text = try server.url(gpa, case[0]);
        defer gpa.free(text);
        const url = try url_mod.Url.parse(text);
        var message: connection.Message = .{};
        try expect.failure(error.HttpStatus, smart_http.connect(gpa, io, url, .upload_pack, .{ .message = &message }));
        try testing.expectEqualStrings(case[1], message.text());
    }
    // A file's download keeps its status.
    const text = try server.url(gpa, "file");
    defer gpa.free(text);
    var message: connection.Message = .{};
    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try expect.failure(error.HttpStatus, smart_http.download(gpa, io, &out.writer, try url_mod.Url.parse(text), .{ .message = &message }));
    try testing.expectEqualStrings("HTTP 503", message.text());
}
