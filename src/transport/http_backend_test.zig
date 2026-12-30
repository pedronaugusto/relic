//! relic's smart HTTP server held to git: real git clones, fetches and
//! pushes over `http://` to repositories relic serves on uplink's server,
//! in protocol v2 and v0, a fetch's large request compressed as git sends
//! it, and ends where it ends against the same repositories on disk.

const std = @import("std");
const expect = @import("shakedown").expect;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const testing = std.testing;

const cloak = @import("cloak");
const uplink = @import("uplink");
const testremote = @import("../testing/remote.zig");
const testgit = @import("../testing/git.zig");
const http_backend = @import("http_backend.zig");
const repo_mod = @import("../repo/repo.zig");
const fetch_mod = @import("fetch.zig");
const push_mod = @import("push.zig");
const object = @import("../object.zig");
const testnet = @import("../testing/net.zig");
const transport = @import("transport.zig");
const connection = @import("../wire.zig").connection;

/// The backend, with what the requests it saw were sent as.
const Served = struct {
    backend: http_backend.Backend,
    answers: uplink.server.Handler = .{ .handleFn = answer },
    gzipped: std.atomic.Value(u32) = .init(0),
    requests: std.atomic.Value(u32) = .init(0),
    /// The `POST`s of a push: its pack, sent once.
    packs: std.atomic.Value(u32) = .init(0),
    /// Requests that came in HTTP/2.
    h2: std.atomic.Value(u32) = .init(0),

    fn answer(h: *uplink.server.Handler, io: Io, request: *uplink.server.Request, response: *uplink.server.Response) anyerror!void {
        const s: *Served = @alignCast(@fieldParentPtr("answers", h));
        return s.serve(io, request, response);
    }

    fn serve(s: *Served, io: Io, request: *uplink.server.Request, response: *uplink.server.Response) anyerror!void {
        _ = s.requests.fetchAdd(1, .monotonic);
        if (request.method.eql(.post) and std.mem.endsWith(u8, request.path, "/git-receive-pack")) _ = s.packs.fetchAdd(1, .monotonic);
        if (request.version == .h2) _ = s.h2.fetchAdd(1, .monotonic);
        if (request.headers.get("content-encoding")) |coding| {
            if (std.mem.eql(u8, coding, "gzip")) _ = s.gzipped.fetchAdd(1, .monotonic);
        }
        return s.backend.serve(io, request, response);
    }

    const calls: http_backend.Caller.VTable = .{ .user = user, .now = now };

    fn user(_: *http_backend.Caller, _: *uplink.server.Request) ?[]const u8 {
        return "pusher";
    }

    fn now(_: *http_backend.Caller) i64 {
        return 1_700_000_000;
    }
};

fn runServer(server: *uplink.Server, io: Io, listener: *Io.net.Server) void {
    server.serve(io, listener) catch {};
}

test "git clones, fetches and pushes over HTTP against relic's server, in v2 and v0" {
    const gpa = testing.allocator;
    const io = testing.io;
    var root = testing.tmpDir(.{ .iterate = true });
    defer root.cleanup();
    const root_path = try testremote.absolutePath(gpa, io, root.dir);
    defer gpa.free(root_path);
    var env = try testremote.environ(gpa);
    defer env.deinit();

    // The served repository: a history with a branch and tags, pushes
    // taken.
    var source = try testremote.historyRepo(gpa, io, 4);
    defer source.deinit();
    const served_path = try gpa.print("{s}/served.git", .{root_path});
    defer gpa.free(served_path);
    const source_path = try testremote.absolutePath(gpa, io, source.dir);
    defer gpa.free(source_path);
    try git(gpa, io, root.dir, &env, &.{ "clone", "-q", "--bare", source_path, served_path });
    var served_dir = try Io.Dir.cwd().openDir(io, served_path, .{});
    defer served_dir.close(io);
    try git(gpa, io, served_dir, &env, &.{ "config", "http.receivepack", "true" });
    try git(gpa, io, served_dir, &env, &.{ "config", "core.logAllRefUpdates", "true" });
    try served_dir.writeFile(io, .{ .sub_path = "git-daemon-export-ok", .data = "" });

    var caller: http_backend.Caller = .{ .vtable = &Served.calls };
    var served: Served = .{ .backend = .init(gpa, root_path, .{ .programs = null, .caller = &caller }) };
    var server = uplink.Server.init(gpa, &served.answers, .{});
    defer server.deinit(io);
    const address = try Io.net.IpAddress.parse("127.0.0.1", 0);
    var listener = try address.listen(io, .{});
    defer listener.deinit(io);
    var task = try io.concurrent(runServer, .{ &server, io, &listener });
    defer {
        server.shutdown(io);
        task.await(io);
    }
    const url = try gpa.print("http://127.0.0.1:{d}/served.git", .{listener.socket.address.getPort()});
    defer gpa.free(url);

    for ([_][]const u8{ "2", "0" }) |version| {
        const setting = try gpa.print("protocol.version={s}", .{version});
        defer gpa.free(setting);
        const clone_path = try gpa.print("{s}/clone-v{s}", .{ root_path, version });
        defer gpa.free(clone_path);
        try git(gpa, io, root.dir, &env, &.{ "-c", setting, "clone", "-q", url, clone_path });
        var clone = try Io.Dir.cwd().openDir(io, clone_path, .{});
        defer clone.close(io);
        try expectSameRefs(gpa, io, &env, clone, served_dir, "refs/remotes/origin/", "refs/heads/");

        // A push of new commits, a new branch and a tag over HTTP.
        try clone.writeFile(io, .{ .sub_path = "pushed.txt", .data = version });
        try git(gpa, io, clone, &env, &.{ "add", "pushed.txt" });
        try git(gpa, io, clone, &env, &.{ "-c", "user.name=P", "-c", "user.email=p@example.com", "commit", "-qm", "pushed" });
        const branch = try gpa.print("main:refs/heads/from-v{s}", .{version});
        defer gpa.free(branch);
        try git(gpa, io, clone, &env, &.{ "-c", setting, "push", "-q", "origin", "main", branch });
        try git(gpa, io, served_dir, &env, &.{ "fsck", "--strict", "--no-dangling" });
        const theirs = try line(gpa, io, &env, clone, "HEAD");
        defer gpa.free(theirs);
        const ours = try line(gpa, io, &env, served_dir, "refs/heads/main");
        defer gpa.free(ours);
        try testing.expectEqualStrings(theirs, ours);
        // Logged as the user the server authenticated.
        const logged = try testremote.gitInputEnv(gpa, io, served_dir, &env, &.{ "log", "-g", "-1", "--format=%gn <%ge>", "refs/heads/main" }, "", true);
        defer gpa.free(logged);
        try testing.expectEqualStrings("pusher <pusher@http.127.0.0.1>\n", logged);
    }

    // A fetch of many new branches: its request carries enough `want`s for
    // git to compress it.
    const behind_path = try gpa.print("{s}/behind", .{root_path});
    defer gpa.free(behind_path);
    try git(gpa, io, root.dir, &env, &.{ "-c", "protocol.version=0", "clone", "-q", url, behind_path });
    var behind = try Io.Dir.cwd().openDir(io, behind_path, .{});
    defer behind.close(io);
    for (0..40) |i| {
        var msg: [32]u8 = undefined;
        try git(gpa, io, source.dir, &env, &.{ "commit", "-q", "--allow-empty", "-m", try std.mem.print(&msg, "branch {d}", .{i}) });
        var name: [32]u8 = undefined;
        try git(gpa, io, source.dir, &env, &.{ "branch", try std.mem.print(&name, "many-{d}", .{i}) });
    }
    try git(gpa, io, source.dir, &env, &.{ "push", "-q", served_path, "refs/heads/many-*:refs/heads/many-*" });
    const before = served.gzipped.load(.monotonic);
    for ([_][]const u8{ "2", "0" }) |version| {
        const setting = try gpa.print("protocol.version={s}", .{version});
        defer gpa.free(setting);
        try git(gpa, io, behind, &env, &.{ "-c", setting, "fetch", "-q", "origin" });
    }
    try expectSameRefs(gpa, io, &env, behind, served_dir, "refs/remotes/origin/", "refs/heads/");
    try testing.expect(served.gzipped.load(.monotonic) > before);

    // Pushing is refused where the repository does not take it.
    try git(gpa, io, served_dir, &env, &.{ "config", "http.receivepack", "false" });
    try expect.failure(error.GitFailed, testremote.gitInputEnv(gpa, io, behind, &env, &.{ "push", "-q", "origin", "HEAD:refs/heads/refused" }, "", false));
}

test "under http.version=HTTP/2 git and relic ask relic's server to upgrade a plain connection, and fetch over HTTP/2" {
    const gpa = testing.allocator;
    const io = testing.io;
    var root = testing.tmpDir(.{ .iterate = true });
    defer root.cleanup();
    const root_path = try testremote.absolutePath(gpa, io, root.dir);
    defer gpa.free(root_path);
    var env = try testremote.environ(gpa);
    defer env.deinit();
    var source = try testremote.historyRepo(gpa, io, 3);
    defer source.deinit();
    const served_path = try gpa.print("{s}/served.git", .{root_path});
    defer gpa.free(served_path);
    const source_path = try testremote.absolutePath(gpa, io, source.dir);
    defer gpa.free(source_path);
    try git(gpa, io, root.dir, &env, &.{ "clone", "-q", "--bare", source_path, served_path });
    var served_dir = try Io.Dir.cwd().openDir(io, served_path, .{});
    defer served_dir.close(io);
    try served_dir.writeFile(io, .{ .sub_path = "git-daemon-export-ok", .data = "" });

    var caller: http_backend.Caller = .{ .vtable = &Served.calls };
    var served: Served = .{ .backend = .init(gpa, root_path, .{ .programs = null, .caller = &caller }) };
    var server = uplink.Server.init(gpa, &served.answers, .{ .h2c = .alongside_http1 });
    defer server.deinit(io);
    const address = try Io.net.IpAddress.parse("127.0.0.1", 0);
    var listener = try address.listen(io, .{});
    defer listener.deinit(io);
    var task = try io.concurrent(runServer, .{ &server, io, &listener });
    defer {
        server.shutdown(io);
        task.await(io);
    }
    const url = try gpa.print("http://127.0.0.1:{d}/served.git", .{listener.socket.address.getPort()});
    defer gpa.free(url);

    // curl's default asks nothing of a plain server.
    var by_git = try testgit.Repo.init(gpa, io, &.{});
    defer by_git.deinit();
    var by_relic = try testgit.Repo.init(gpa, io, &.{});
    defer by_relic.deinit();
    for ([_]*testgit.Repo{ &by_git, &by_relic }) |r| try r.addRemote(io, "origin", url);
    try git(gpa, io, by_git.dir, &env, &.{ "fetch", "-q", "origin" });
    try expect.equal(@as(u32, 0), served.h2.load(.monotonic));
    // `HTTP/2`: the first request asks to upgrade, the server switches, and
    // the conversation goes on in HTTP/2, for git as for relic.
    for ([_]*testgit.Repo{ &by_git, &by_relic }) |r| try r.setConfig(io, "http.version", "HTTP/2");
    try git(gpa, io, source.dir, &env, &.{ "commit", "-q", "--allow-empty", "-m", "more" });
    try git(gpa, io, source.dir, &env, &.{ "push", "-q", served_path, "HEAD:refs/heads/main" });
    try git(gpa, io, by_git.dir, &env, &.{ "fetch", "-q", "origin" });
    const by_git_h2 = served.h2.load(.monotonic);
    // The comparison needs a git whose libcurl speaks HTTP/2: one that asked
    // for none fails here by name, never passes by not comparing.
    if (by_git_h2 == 0) {
        std.debug.print("the git the tests run asked for no HTTP/2 under http.version=HTTP/2: its libcurl speaks none, and this comparison needs one that does\n", .{});
        return error.GitCurlWithoutHttp2;
    }
    {
        var repo = try repo_mod.Repository.open(gpa, io, by_relic.dir, .{});
        defer repo.deinit(io);
        var outcome = try fetch_mod.fetch(gpa, io, &repo, "origin", .{ .hooks = null, .who = test_who, .means = .{ .programs = .{ .environ = &env }, .network = &testnet.network } });
        outcome.deinit();
    }
    try testing.expect(served.h2.load(.monotonic) > by_git_h2);
    const ours = try testremote.gitInputEnv(gpa, io, by_relic.dir, &env, &.{ "for-each-ref", "refs/remotes/origin/" }, "", true);
    defer gpa.free(ours);
    const theirs = try testremote.gitInputEnv(gpa, io, by_git.dir, &env, &.{ "for-each-ref", "refs/remotes/origin/" }, "", true);
    defer gpa.free(theirs);
    try testing.expectEqualStrings(theirs, ours);
}

/// A `pre-push` hook that ends once the server has closed the connection
/// the refs came over.
const SlowHook = struct {
    io: Io,
    server: *uplink.Server,
    ran: bool = false,
    interface: push_mod.PrePush = .{ .vtable = &.{ .run = run } },

    fn run(hook: *push_mod.PrePush, _: []const u8, _: []const u8, _: []const push_mod.PrePushUpdate) bool {
        const self: *SlowHook = @fieldParentPtr("interface", hook);
        for (0..12_000) |_| {
            if (self.server.stats(self.io).open == 0) {
                self.ran = true;
                return true;
            }
            self.io.sleep(.fromMilliseconds(5), .awake) catch return false;
        }
        return false;
    }
};

test "a push whose pre-push hook outlasts the TLS server's idle connection sends its pack once, on a new one, over HTTP/1.1 and HTTP/2" {
    const gpa = testing.allocator;
    const io = testing.io;
    var root = testing.tmpDir(.{ .iterate = true });
    defer root.cleanup();
    const root_path = try testremote.absolutePath(gpa, io, root.dir);
    defer gpa.free(root_path);
    var env = try testremote.environ(gpa);
    defer env.deinit();
    const served_path = try gpa.print("{s}/served.git", .{root_path});
    defer gpa.free(served_path);
    try git(gpa, io, root.dir, &env, &.{ "init", "-q", "--bare", served_path });
    var served_dir = try Io.Dir.cwd().openDir(io, served_path, .{});
    defer served_dir.close(io);
    try git(gpa, io, served_dir, &env, &.{ "config", "http.receivepack", "true" });
    try served_dir.writeFile(io, .{ .sub_path = "git-daemon-export-ok", .data = "" });

    const key = try cloak.PrivateKey.generate(gpa, io, .p256);
    defer key.deinit();
    var spki: [cloak.PrivateKey.max_public_key_info]u8 = undefined;
    const leaf = try cloak.certificates.issue(gpa, io, &.{
        .subject = .{ .attributes = &.{.{ .common_name = "127.0.0.1" }} },
        .not_before = .fromNanoseconds(@as(i96, 1_735_689_600) * std.time.ns_per_s),
        .not_after = .fromNanoseconds(@as(i96, 2_082_758_400) * std.time.ns_per_s),
        .names = &.{.{ .ip = &.{ 127, 0, 0, 1 } }},
        .key_usage = .{ .digital_signature = true },
        .purposes = &.{.server_auth},
    }, key.publicKeyInfo(&spki), .{ .key = key });
    defer gpa.free(leaf);
    const identity = try cloak.Identity.init(gpa, &.{leaf}, key, .{});
    defer identity.deinit();
    const credentials = [_]cloak.tls.Credential{.{ .identity = identity }};

    for ([_]bool{ false, true }, [_][]const u8{ "over-h1", "over-h2" }) |http2, name| {
        errdefer std.debug.print("the push {s}\n", .{name});
        var caller: http_backend.Caller = .{ .vtable = &Served.calls };
        var served: Served = .{ .backend = .init(gpa, root_path, .{ .programs = null, .caller = &caller }) };
        var server = uplink.Server.init(gpa, &served.answers, .{ .http2 = http2, .tls = .{ .credentials = .{ .fixed = &credentials } }, .timeouts = .{ .idle = .fromMilliseconds(100) } });
        defer server.deinit(io);
        const address = try Io.net.IpAddress.parse("127.0.0.1", 0);
        var listener = try address.listen(io, .{});
        defer listener.deinit(io);
        var task = try io.concurrent(runServer, .{ &server, io, &listener });
        defer {
            server.shutdown(io);
            task.await(io);
        }
        const url = try gpa.print("https://127.0.0.1:{d}/served.git", .{listener.socket.address.getPort()});
        defer gpa.free(url);

        var source = try testremote.historyRepo(gpa, io, 2);
        defer source.deinit();
        try source.setConfig(io, "http.sslVerify", "false");
        const branch = try gpa.print("refs/heads/{s}", .{name});
        defer gpa.free(branch);
        const spec = try gpa.print("HEAD:{s}", .{branch});
        defer gpa.free(spec);
        var hook: SlowHook = .{ .io = io, .server = &server };
        {
            var repo = try repo_mod.Repository.open(gpa, io, source.dir, .{});
            defer repo.deinit(io);
            var outcome = try push_mod.push(gpa, io, &repo, url, .{ .hooks = null, .who = test_who, .refspecs = &.{spec}, .pre_push = &hook.interface, .means = .{ .programs = .{ .environ = &env }, .network = &testnet.network } });
            defer outcome.deinit();
            try expect.equal(push_mod.RefResult.Status.ok, outcome.refs[0].status);
        }
        try testing.expect(hook.ran);
        try expect.equal(@as(u32, 1), served.packs.load(.monotonic));
        try expect.equal(http2, served.h2.load(.monotonic) != 0);
        const pushed = try line(gpa, io, &env, source.dir, "HEAD");
        defer gpa.free(pushed);
        const taken = try line(gpa, io, &env, served_dir, branch);
        defer gpa.free(taken);
        try testing.expectEqualStrings(pushed, taken);
    }
}

const test_who: object.Signature = .{ .name = "F", .email = "f@example.com", .when_secs = 1, .offset_minutes = 0 };

fn git(gpa: Allocator, io: Io, dir: Io.Dir, env: *const std.process.Environ.Map, args: []const []const u8) !void {
    const out = try testremote.gitInputEnv(gpa, io, dir, env, args, "", true);
    gpa.free(out);
}

fn line(gpa: Allocator, io: Io, env: *const std.process.Environ.Map, dir: Io.Dir, rev: []const u8) ![]u8 {
    return testremote.gitInputEnv(gpa, io, dir, env, &.{ "rev-parse", rev }, "", true);
}

/// `ours`'s refs under `ours_prefix` are `theirs`'s under `theirs_prefix`.
fn expectSameRefs(gpa: Allocator, io: Io, env: *const std.process.Environ.Map, ours: Io.Dir, theirs: Io.Dir, ours_prefix: []const u8, theirs_prefix: []const u8) !void {
    const a = try testremote.gitInputEnv(gpa, io, ours, env, &.{ "for-each-ref", "--format=%(refname:lstrip=3) %(objectname)", ours_prefix }, "", true);
    defer gpa.free(a);
    const b = try testremote.gitInputEnv(gpa, io, theirs, env, &.{ "for-each-ref", "--format=%(refname:lstrip=2) %(objectname)", theirs_prefix }, "", true);
    defer gpa.free(b);
    var it = std.mem.tokenizeScalar(u8, b, '\n');
    while (it.next()) |ref| {
        if (std.mem.find(u8, a, ref) == null) {
            std.debug.print("missing {s} in\n{s}\n", .{ ref, a });
            return error.TestExpectedEqual;
        }
    }
}

test "git clones and fetches over the dumb protocol from relic's server, its packs and loose objects, unless http.getanyfile is off" {
    const gpa = testing.allocator;
    const io = testing.io;
    var root = testing.tmpDir(.{ .iterate = true });
    defer root.cleanup();
    const root_path = try testremote.absolutePath(gpa, io, root.dir);
    defer gpa.free(root_path);
    var env = try testremote.environ(gpa);
    defer env.deinit();
    // git's dumb client, not its smart one.
    try env.put("GIT_SMART_HTTP", "0");

    var source = try testremote.historyRepo(gpa, io, 4);
    defer source.deinit();
    const served_path = try gpa.print("{s}/served.git", .{root_path});
    defer gpa.free(served_path);
    const source_path = try testremote.absolutePath(gpa, io, source.dir);
    defer gpa.free(source_path);
    try git(gpa, io, root.dir, &env, &.{ "clone", "-q", "--bare", source_path, served_path });
    var served_dir = try Io.Dir.cwd().openDir(io, served_path, .{});
    defer served_dir.close(io);
    try served_dir.writeFile(io, .{ .sub_path = "git-daemon-export-ok", .data = "" });

    var caller: http_backend.Caller = .{ .vtable = &Served.calls };
    var served: Served = .{ .backend = .init(gpa, root_path, .{ .programs = null, .caller = &caller }) };
    var server = uplink.Server.init(gpa, &served.answers, .{});
    defer server.deinit(io);
    const address = try Io.net.IpAddress.parse("127.0.0.1", 0);
    var listener = try address.listen(io, .{});
    defer listener.deinit(io);
    var task = try io.concurrent(runServer, .{ &server, io, &listener });
    defer {
        server.shutdown(io);
        task.await(io);
    }
    const url = try gpa.print("http://127.0.0.1:{d}/served.git", .{listener.socket.address.getPort()});
    defer gpa.free(url);

    // A clone from the packs.
    const clone_path = try gpa.print("{s}/clone", .{root_path});
    defer gpa.free(clone_path);
    try git(gpa, io, root.dir, &env, &.{ "clone", "-q", url, clone_path });
    var clone = try Io.Dir.cwd().openDir(io, clone_path, .{});
    defer clone.close(io);
    try expectSameRefs(gpa, io, &env, clone, served_dir, "refs/remotes/origin/", "refs/heads/");
    try git(gpa, io, clone, &env, &.{ "fsck", "--strict" });
    // A fetch of loose objects, and of a tag, peeled in info/refs.
    try git(gpa, io, source.dir, &env, &.{ "commit", "-q", "--allow-empty", "-m", "loose" });
    try git(gpa, io, source.dir, &env, &.{ "tag", "-a", "-m", "annotated", "dumb-tag" });
    try git(gpa, io, source.dir, &env, &.{ "-c", "receive.unpackLimit=1000", "push", "-q", served_path, "HEAD:refs/heads/main", "dumb-tag" });
    try git(gpa, io, clone, &env, &.{ "fetch", "-q", "--tags", "origin" });
    try expectSameRefs(gpa, io, &env, clone, served_dir, "refs/remotes/origin/", "refs/heads/");
    try git(gpa, io, clone, &env, &.{ "fsck", "--strict" });
    // Nothing is served with http.getanyfile off.
    try git(gpa, io, served_dir, &env, &.{ "config", "http.getanyfile", "false" });
    const refused_path = try gpa.print("{s}/refused", .{root_path});
    defer gpa.free(refused_path);
    try expect.failure(error.GitFailed, testremote.gitInputEnv(gpa, io, root.dir, &env, &.{ "clone", "-q", url, refused_path }, "", false));
    // Nor with it malformed, which git's http-backend dies on.
    try git(gpa, io, served_dir, &env, &.{ "config", "http.getanyfile", "maybe" });
    try expect.failure(error.GitFailed, testremote.gitInputEnv(gpa, io, root.dir, &env, &.{ "clone", "-q", url, refused_path }, "", false));
}

test "a fetch over HTTP is held to http.maxRequestBuffer or max_message_bytes, and a push's words to max_message_bytes" {
    const gpa = testing.allocator;
    const io = testing.io;
    var root = testing.tmpDir(.{ .iterate = true });
    defer root.cleanup();
    const root_path = try testremote.absolutePath(gpa, io, root.dir);
    defer gpa.free(root_path);
    var env = try testremote.environ(gpa);
    defer env.deinit();
    var source = try testremote.historyRepo(gpa, io, 2);
    defer source.deinit();
    const source_path = try testremote.absolutePath(gpa, io, source.dir);
    defer gpa.free(source_path);
    try git(gpa, io, root.dir, &env, &.{ "clone", "-q", "--bare", source_path, "served.git" });
    var served_dir = try root.dir.openDir(io, "served.git", .{});
    defer served_dir.close(io);
    try git(gpa, io, served_dir, &env, &.{ "config", "http.receivepack", "true" });
    try served_dir.writeFile(io, .{ .sub_path = "git-daemon-export-ok", .data = "" });

    const Case = struct { configured: []const u8, option: ?u64, fetch: bool, push: bool };
    for ([_]Case{
        .{ .configured = "1m", .option = null, .fetch = true, .push = true },
        // The configuration bounds a fetch alone, and the option both.
        .{ .configured = "100", .option = null, .fetch = false, .push = true },
        .{ .configured = "100", .option = 1 << 20, .fetch = true, .push = true },
        .{ .configured = "1m", .option = 100, .fetch = false, .push = false },
    }, 0..) |case, i| {
        try git(gpa, io, served_dir, &env, &.{ "config", "http.maxRequestBuffer", case.configured });
        var caller: http_backend.Caller = .{ .vtable = &Served.calls };
        var served: Served = .{ .backend = .init(gpa, root_path, .{ .programs = null, .caller = &caller, .max_message_bytes = if (case.option) |most| .fromRaw(most) else null }) };
        var server = uplink.Server.init(gpa, &served.answers, .{});
        defer server.deinit(io);
        const address = try Io.net.IpAddress.parse("127.0.0.1", 0);
        var listener = try address.listen(io, .{});
        defer listener.deinit(io);
        var task = try io.concurrent(runServer, .{ &server, io, &listener });
        defer {
            server.shutdown(io);
            task.await(io);
        }
        const url = try gpa.print("http://127.0.0.1:{d}/served.git", .{listener.socket.address.getPort()});
        defer gpa.free(url);
        const means: transport.Means = .{ .programs = .{ .environ = &env }, .network = &testnet.network };

        var target = try testgit.Repo.init(gpa, io, &.{});
        defer target.deinit();
        var into = try repo_mod.Repository.open(gpa, io, target.dir, .{});
        defer into.deinit(io);
        var said: connection.Message = .{};
        if (fetch_mod.fetch(gpa, io, &into, url, .{ .hooks = null, .who = test_who, .refspecs = &.{"refs/heads/main"}, .means = means, .message = &said })) |outcome| {
            var done = outcome;
            done.deinit();
            try testing.expect(case.fetch);
        } else |err| {
            try testing.expect(!case.fetch and err == error.RemoteError);
            try testing.expect(std.mem.find(u8, said.text(), "the request is larger than 100 bytes") != null);
        }

        var from = try repo_mod.Repository.open(gpa, io, source.dir, .{});
        defer from.deinit(io);
        const spec = try gpa.print("main:refs/heads/new{d}", .{i});
        defer gpa.free(spec);
        said = .{};
        if (push_mod.push(gpa, io, &from, url, .{ .hooks = null, .who = test_who, .refspecs = &.{spec}, .means = means, .message = &said })) |outcome| {
            var done = outcome;
            done.deinit();
            try testing.expect(case.push);
        } else |err| try testing.expect(!case.push and err != error.OutOfMemory);
    }
}
