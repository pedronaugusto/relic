//! The HTTP engine beside servers that answer as a test writes them: what
//! no `git http-backend` says, and what a client does with it.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const testing = std.testing;

const config_mod = @import("../config/config.zig");
const expect = @import("shakedown").expect;
const testing_io = @import("../testing/io.zig");
const auth = @import("auth.zig");
const connection = @import("connection.zig");
const object = @import("../object/object.zig");
const push_mod = @import("../transport/push.zig");
const repo_mod = @import("../repo/repo.zig");
const smart_http = @import("smart_http.zig");
const testgit = @import("../testing/git.zig");
const testlfs = @import("../testing/lfs.zig");
const testnet = @import("../testing/net.zig");
const testhttp = @import("../testing/http.zig");
const Exchange = testhttp.Exchange;
const url_mod = @import("url.zig");

const test_who: object.Signature = .{ .name = "F", .email = "f@example.com", .when_secs = 1, .offset_minutes = 0 };

/// An HTTP/1.1 server on 127.0.0.1 that answers every request as `script`
/// does, each connection served on its own.
const Scripted = struct {
    gpa: Allocator,
    io: Io,
    listener: Io.net.Server,
    port: u16,
    script: *const Answer,
    /// How many bytes of the bodies `pour` writes the connections took.
    poured: std.atomic.Value(usize) = .init(0),
    task: Io.Future(void) = undefined,
    handlers: Io.Group = .init,
    stopping: std.atomic.Value(bool) = .init(false),

    const Answer = fn (s: *Scripted, exchange: *Exchange) anyerror!void;

    fn start(gpa: Allocator, io: Io, script: *const Answer) !*Scripted {
        const s = try gpa.create(Scripted);
        errdefer gpa.destroy(s);
        const address = try Io.net.IpAddress.parse("127.0.0.1", 0);
        var listener = try address.listen(io, .{});
        errdefer listener.deinit(io);
        s.* = .{ .gpa = gpa, .io = io, .listener = listener, .port = listener.socket.address.getPort(), .script = script };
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
        s.gpa.destroy(s);
    }

    /// `http://127.0.0.1:<port>/<path>`. The result is the caller's.
    fn url(s: *const Scripted, gpa: Allocator, path: []const u8) ![]u8 {
        return gpa.print("http://127.0.0.1:{d}/{s}", .{ s.port, path });
    }

    fn serve(s: *Scripted) void {
        while (!s.stopping.load(.acquire)) {
            const stream = testing_io.accept(&s.listener, s.io) orelse return;
            if (s.stopping.load(.acquire)) return stream.close(s.io);
            s.handlers.concurrent(s.io, serveConnection, .{ s, stream }) catch stream.close(s.io);
        }
    }

    fn serveConnection(s: *Scripted, stream: Io.net.Stream) void {
        testhttp.serve(s.gpa, s.io, stream, s);
    }

    /// What `testhttp.serve` asks for each request.
    pub fn answer(s: *Scripted, exchange: *Exchange) anyerror!void {
        return s.script(s, exchange);
    }

    /// Answer with `poured_whole` bytes, more than a connection holds, as
    /// far as the client takes them.
    fn pour(s: *Scripted, exchange: *Exchange, status: std.http.Status, content_type: []const u8) !void {
        const body = try exchange.streaming(.{ .status = status, .headers = &.{.{ .name = "Content-Type", .value = content_type }} });
        const block: [16 * 1024]u8 = @splat('x');
        while (s.poured.load(.monotonic) < poured_whole) {
            try body.writeAll(&block);
            _ = s.poured.fetchAdd(block.len, .monotonic);
        }
    }

    const poured_whole = 64 << 20;

    /// Answer once `before` bytes of the request's body came, and read no
    /// more of it: the connection stays open until the test ends, or for ten
    /// seconds, so a client that goes on sending waits for all of them.
    fn answerEarly(s: *Scripted, exchange: *Exchange, before: usize, status: std.http.Status, headers: []const std.http.Header, text: []const u8) !void {
        try exchange.request.reader(s.io).discardAll(before);
        try exchange.respond(text, .{ .status = status, .keep_alive = false, .headers = headers });
        try s.io.sleep(.fromSeconds(10), .awake);
        return error.AnsweredEarly;
    }
};

/// Answer what a push asks a `git-receive-pack` of a repository with no refs
/// before it sends anything to keep: its advertisement, and the lone flush
/// that asks about a credential. False for the push itself, which is the
/// test's to answer.
fn beforePush(exchange: *Exchange) !bool {
    if (exchange.is(.get)) {
        try exchange.respond("001f# service=git-receive-pack\n0000" ++
            "004b0000000000000000000000000000000000000000 capabilities^{}\x00report-status\n0000", .{
            .headers = &.{.{ .name = "Content-Type", .value = "application/x-git-receive-pack-advertisement" }},
        });
        return true;
    }
    if (exchange.request.length() != 4) return false;
    try exchange.respond("", .{ .headers = &.{receive_pack_result} });
    return true;
}

const receive_pack_result: std.http.Header = .{ .name = "Content-Type", .value = "application/x-git-receive-pack-result" };
const basic_challenge: std.http.Header = .{ .name = "WWW-Authenticate", .value = "Basic realm=\"relic\"" };

fn carriesCredential(exchange: *const Exchange) bool {
    return exchange.request.headers.get("authorization") != null;
}

/// A repository whose `main` holds `size` bytes that do not compress, its
/// `origin` at `url`.
fn toPush(gpa: Allocator, io: Io, size: usize, url: []const u8) !testgit.Repo {
    var r = try testgit.Repo.init(gpa, io, &.{});
    errdefer r.deinit();
    const noise = try gpa.alloc(u8, size);
    defer gpa.free(noise);
    var prng: std.Random.DefaultPrng = .init(size);
    prng.random().bytes(noise);
    try r.writeFile(io, "noise", noise);
    try r.exec(io, &.{ "add", "noise" });
    try r.exec(io, &.{ "commit", "-q", "-m", "noise" });
    try r.addRemote(io, "origin", url);
    return r;
}

test "a transfer whose caller stops taking it ends at once, the rest of its body left unread" {
    const gpa = testing.allocator;
    const io = testing.io;
    const server = try Scripted.start(gpa, io, struct {
        fn answer(s: *Scripted, exchange: *Exchange) anyerror!void {
            return s.pour(exchange, .ok, "application/octet-stream");
        }
    }.answer);
    defer server.stop();
    const text = try server.url(gpa, "all.bundle");
    defer gpa.free(text);
    var room: [1024]u8 = undefined;
    var full: Io.Writer = .fixed(&room);
    try expect.failure(error.WriteFailed, smart_http.download(gpa, io, &full, try url_mod.Url.parse(text), .{ .programs = null }));
    // What the sockets held went out; the body did not.
    try testing.expect(server.poured.load(.monotonic) < Scripted.poured_whole / 2);
}

test "a refusal's text is read to 4 KiB, however long the server goes on" {
    const gpa = testing.allocator;
    const io = testing.io;
    const server = try Scripted.start(gpa, io, struct {
        fn answer(s: *Scripted, exchange: *Exchange) anyerror!void {
            return s.pour(exchange, .forbidden, "text/plain; charset=utf-8");
        }
    }.answer);
    defer server.stop();
    const text = try server.url(gpa, "repo.git");
    defer gpa.free(text);
    var failure: auth.Failure = .{};
    defer failure.deinit();
    try expect.failure(error.AuthenticationFailed, smart_http.connect(gpa, io, try url_mod.Url.parse(text), .upload_pack, .{ .auth_failure = &failure, .programs = null }));
    try expect.equal(auth.Failure.Reason.forbidden, failure.reason);
    try expect.equal(@as(usize, 4096), failure.server_message.len);
    try testing.expect(server.poured.load(.monotonic) < Scripted.poured_whole / 2);
}

test "a redirect to a path whose query names a URL stays on its host" {
    const gpa = testing.allocator;
    const io = testing.io;
    const server = try Scripted.start(gpa, io, struct {
        fn answer(_: *Scripted, exchange: *Exchange) anyerror!void {
            const location: std.http.Header = .{ .name = "Location", .value = "/there?from=http://elsewhere.invalid/" };
            if (std.mem.eql(u8, exchange.request.target, "/file")) return exchange.respond("", .{ .status = .found, .headers = &.{location} });
            return exchange.respond("found", .{});
        }
    }.answer);
    defer server.stop();
    const text = try server.url(gpa, "file");
    defer gpa.free(text);
    var config = try config_mod.Config.parseText(gpa, "[http]\n\tfollowRedirects = true\n", .local);
    defer config.deinit();
    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try smart_http.download(gpa, io, &out.writer, try url_mod.Url.parse(text), .{ .config = &config, .programs = null });
    try testing.expectEqualStrings("found", out.written());
}

test "the words an HTTP server fails the first request with are the caller's to read, and its status where it has none" {
    const gpa = testing.allocator;
    const io = testing.io;
    const server = try Scripted.start(gpa, io, struct {
        fn answer(_: *Scripted, exchange: *Exchange) anyerror!void {
            const plain: std.http.Header = .{ .name = "Content-Type", .value = "text/plain" };
            const said: []const std.http.Header = if (std.mem.startsWith(u8, exchange.request.target, "/told.git/")) &.{plain} else &.{};
            return exchange.respond("down until noon\n", .{ .status = .service_unavailable, .headers = said });
        }
    }.answer);
    defer server.stop();
    for ([_][2][]const u8{ .{ "told.git", "down until noon" }, .{ "untold.git", "HTTP 503" } }) |case| {
        const text = try server.url(gpa, case[0]);
        defer gpa.free(text);
        const url = try url_mod.Url.parse(text);
        var message: connection.Message = .{};
        try expect.failure(error.HttpStatus, smart_http.connect(gpa, io, url, .upload_pack, .{ .message = &message, .programs = null }));
        try testing.expectEqualStrings(case[1], message.text());
    }
    // A file's download keeps its status.
    const text = try server.url(gpa, "file");
    defer gpa.free(text);
    var message: connection.Message = .{};
    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try expect.failure(error.HttpStatus, smart_http.download(gpa, io, &out.writer, try url_mod.Url.parse(text), .{ .message = &message, .programs = null }));
    try testing.expectEqualStrings("HTTP 503", message.text());
}

test "a push the server refuses before the pack is whole ends with the server's status, as git's does, and its words" {
    const gpa = testing.allocator;
    const io = testing.io;
    const server = try Scripted.start(gpa, io, struct {
        fn answer(s: *Scripted, exchange: *Exchange) anyerror!void {
            if (try beforePush(exchange)) return;
            const told = std.mem.startsWith(u8, exchange.request.target, "/told.git/");
            const plain: std.http.Header = .{ .name = "Content-Type", .value = "text/plain" };
            return s.answerEarly(exchange, 1 << 20, .payload_too_large, &.{plain}, if (told) "the pack is over the limit\n" else "");
        }
    }.answer);
    defer server.stop();
    for ([_][2][]const u8{ .{ "untold.git", "RPC failed; HTTP 413" }, .{ "told.git", "RPC failed; HTTP 413: the pack is over the limit" } }) |case| {
        const url = try server.url(gpa, case[0]);
        defer gpa.free(url);
        // Past `http.postBuffer`, so sent in chunks as it is made.
        var r = try toPush(gpa, io, 4 << 20, url);
        defer r.deinit();
        var theirs = try r.capture(io, &.{ "push", "-q", "origin", "main" });
        defer theirs.deinit(gpa);
        try testing.expect(theirs.code != 0);
        try testing.expect(std.mem.find(u8, theirs.stderr, "RPC failed; HTTP 413") != null);

        var repo = try repo_mod.Repository.open(gpa, io, r.dir, .{});
        defer repo.deinit(io);
        var message: connection.Message = .{};
        try expect.failure(error.ConnectionFailed, push_mod.push(gpa, io, &repo, "origin", .{ .means = testnet.means(null), .hooks = null, .who = test_who, .refspecs = &.{"main"}, .message = &message }));
        try testing.expectEqualStrings(case[1], message.text());
    }
}

test "a push asked for a credential before its pack is whole is sent again with one, as git sends it" {
    const gpa = testing.allocator;
    const io = testing.io;
    const server = try Scripted.start(gpa, io, struct {
        fn answer(s: *Scripted, exchange: *Exchange) anyerror!void {
            if (try beforePush(exchange)) return;
            if (!carriesCredential(exchange)) return s.answerEarly(exchange, 100 << 10, .unauthorized, &.{basic_challenge}, "");
            return exchange.respond("000eunpack ok\n0017ok refs/heads/main\n0000", .{ .headers = &.{receive_pack_result} });
        }
    }.answer);
    defer server.stop();
    const url = try server.url(gpa, "repo.git");
    defer gpa.free(url);
    // Within `http.postBuffer`, so sent whole, and past what is written with
    // no look at the answer.
    var r = try toPush(gpa, io, 700 << 10, url);
    defer r.deinit();
    var tools = testing.tmpDir(.{});
    defer tools.cleanup();
    const helper = try testlfs.credentialHelper(gpa, io, tools.dir, "helper", "ada", "secret");
    defer gpa.free(helper);
    try r.setConfig(io, "credential.helper", helper);
    var repo = try repo_mod.Repository.open(gpa, io, r.dir, .{});
    defer repo.deinit(io);
    var outcome = try push_mod.push(gpa, io, &repo, "origin", .{ .means = testnet.means(.{ .environ = r.environMap() }), .hooks = null, .who = test_who, .refspecs = &.{"main"} });
    defer outcome.deinit();
    try expect.equal(push_mod.RefResult.Status.ok, outcome.refs[0].status);
    const asked = try tools.dir.readFileAlloc(io, "helper.log", gpa, .unlimited);
    defer gpa.free(asked);
    try expect.equal(@as(usize, 1), std.mem.count(u8, asked, "== get\n"));
    try expect.equal(@as(usize, 1), std.mem.count(u8, asked, "== store\n"));
    try testing.expect(std.mem.find(u8, asked, "== erase\n") == null);
}

test "a credential the pack itself is refused with is erased, as git erases it" {
    const gpa = testing.allocator;
    const io = testing.io;
    const server = try Scripted.start(gpa, io, struct {
        fn answer(s: *Scripted, exchange: *Exchange) anyerror!void {
            // The lone flush is taken with a credential, the push is not.
            if (exchange.is(.post) and !carriesCredential(exchange)) return exchange.respond("", .{ .status = .unauthorized, .headers = &.{basic_challenge} });
            if (try beforePush(exchange)) return;
            return s.answerEarly(exchange, 1 << 20, .unauthorized, &.{basic_challenge}, "");
        }
    }.answer);
    defer server.stop();
    const url = try server.url(gpa, "repo.git");
    defer gpa.free(url);
    var r = try toPush(gpa, io, 4 << 20, url);
    defer r.deinit();
    var tools = testing.tmpDir(.{});
    defer tools.cleanup();
    const helper = try testlfs.credentialHelper(gpa, io, tools.dir, "helper", "ada", "stale");
    defer gpa.free(helper);
    try r.setConfig(io, "credential.helper", helper);

    var said = try r.capture(io, &.{ "push", "-q", "origin", "main" });
    defer said.deinit(gpa);
    try testing.expect(std.mem.find(u8, said.stderr, "RPC failed; HTTP 401") != null);
    const theirs = try tools.dir.readFileAlloc(io, "helper.log", gpa, .unlimited);
    defer gpa.free(theirs);
    try tools.dir.deleteFile(io, "helper.log");

    var repo = try repo_mod.Repository.open(gpa, io, r.dir, .{});
    defer repo.deinit(io);
    var message: connection.Message = .{};
    var failure: auth.Failure = .{};
    defer failure.deinit();
    try expect.failure(error.ConnectionFailed, push_mod.push(gpa, io, &repo, "origin", .{ .means = testnet.means(.{ .environ = r.environMap() }), .hooks = null, .who = test_who, .refspecs = &.{"main"}, .message = &message, .auth_failure = &failure }));
    try testing.expectEqualStrings("RPC failed; HTTP 401", message.text());
    try expect.equal(auth.Failure.Reason.refused, failure.reason);
    const ours = try tools.dir.readFileAlloc(io, "helper.log", gpa, .unlimited);
    defer gpa.free(ours);
    try testing.expectEqualStrings(theirs, ours);
    try testing.expect(std.mem.find(u8, ours, "== erase\n") != null);
}
