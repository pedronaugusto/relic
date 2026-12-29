//! What a request to an LFS server does between one answer and the next:
//! the credential it goes with, the bytes it says it sent, and the answers it
//! closes, over an engine that answers as a test says, in the order it says.

const std = @import("std");
const aegis = @import("aegis");
const expect = @import("shakedown").expect;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const http = std.http;
const testing = std.testing;

const core = @import("relic_core");
const Config = core.config.Config;
const lfsapi = @import("api.zig");
const Settings = @import("settings.zig").Settings;
const testlfs = @import("../testing/lfs.zig");
const testremote = @import("../testing/remote.zig");

/// A client whose requests `answer` answers in place of a network.
const Scripted = struct {
    client: lfsapi.Client,
    answer: *const fn (s: *Scripted, io: Io, asked: Asked) lfsapi.Error!Answer,
    /// The requests made, those that failed included.
    requests: usize = 0,
    /// The answers not closed yet.
    open: usize = 0,

    const Asked = struct {
        /// Which request this is, from one.
        number: usize,
        request: lfsapi.Client.Request,
        url: []const u8,
        authorization: ?[]const u8,
    };

    const Answer = struct {
        status: http.Status,
        location: ?[]const u8 = null,
        /// The challenges cannot be kept for want of memory.
        challenges_lost: bool = false,
    };

    const Held = struct {
        exchange: lfsapi.Exchange,
        answer: Answer,
    };

    const engine: lfsapi.Engine = .{
        .exchange = exchange,
        .freeTransports = freeTransports,
        .status = status,
        .header = header,
        .challenges = challenges,
        .authenticateOffers = authenticateOffers,
        .failure = failure,
        .decoded = decoded,
        .deinit = close,
    };

    const reach: core.transport.Network = core.wire.engines.network(&engine);

    fn of(c: *lfsapi.Client) *Scripted {
        return @fieldParentPtr("client", c);
    }

    fn held(ex: *const lfsapi.Exchange) *const Held {
        return @fieldParentPtr("exchange", ex);
    }

    fn exchange(c: *lfsapi.Client, io: Io, request: lfsapi.Client.Request, url: []const u8, auth_header: ?[]const u8) lfsapi.Error!*lfsapi.Exchange {
        const s = of(c);
        s.requests += 1;
        const answered = try s.answer(s, io, .{ .number = s.requests, .request = request, .url = url, .authorization = auth_header });
        const h = try c.gpa.create(Held);
        h.* = .{ .exchange = .{ .client = c, .engine = &engine, .arena = .init(c.gpa) }, .answer = answered };
        s.open += 1;
        return &h.exchange;
    }

    fn freeTransports(_: *lfsapi.Client, _: Io) void {}

    fn status(ex: *const lfsapi.Exchange) http.Status {
        return held(ex).answer.status;
    }

    fn header(ex: *const lfsapi.Exchange, name: []const u8) ?[]const u8 {
        return if (std.ascii.eqlIgnoreCase(name, "location")) held(ex).answer.location else null;
    }

    fn challenges(ex: *const lfsapi.Exchange, a: Allocator) Allocator.Error![]const []const u8 {
        if (held(ex).answer.challenges_lost) return error.OutOfMemory;
        return a.dupe([]const u8, &.{"Basic realm=\"lfs\""});
    }

    fn authenticateOffers(_: *const lfsapi.Exchange) lfsapi.Exchange.Offers {
        return .{ .basic = true };
    }

    fn failure(_: *const lfsapi.Exchange) ?anyerror {
        return null;
    }

    fn decoded(_: *lfsapi.Exchange, _: Io, _: aegis.units.Bytes(u64)) lfsapi.Error!*Io.Reader {
        return error.ConnectionFailed;
    }

    fn close(ex: *lfsapi.Exchange, _: Io) void {
        const h: *Held = @fieldParentPtr("exchange", ex);
        const c = ex.client;
        of(c).open -= 1;
        ex.arena.deinit();
        c.gpa.destroy(h);
    }
};

/// A remote at `http://lfs.example/r.git` that wants a credential, and the
/// helpers it is asked of.
const Asking = struct {
    gpa: Allocator,
    io: Io,
    tmp: testing.TmpDir,
    env: std.process.Environ.Map,
    config: *Config,
    settings: *Settings,
    scripted: *Scripted,

    /// The helpers are `<name>` in the test's own directory, each giving ada
    /// and its password; one that is not `kept` forgets it when told to.
    const Helper = struct { name: []const u8, password: []const u8, kept: bool = true };

    /// `more` is configuration beside what the remote and the helpers need.
    fn init(gpa: Allocator, io: Io, helpers: []const Helper, more: []const u8, answer: @FieldType(Scripted, "answer")) !Asking {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const root = try testremote.absolutePath(gpa, io, tmp.dir);
        defer gpa.free(root);
        var env = try testlfs.environ(gpa, root);
        errdefer env.deinit();
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(gpa);
        try text.appendSlice(gpa, "[remote \"origin\"]\n\turl = http://lfs.example/r.git\n");
        for ([_][]const u8{ "lfs.example", "storage.example" }) |host| {
            try text.print(gpa, "[lfs \"http://{s}\"]\n\taccess = basic\n", .{host});
        }
        for (helpers) |h| {
            const path = if (h.kept)
                try testlfs.credentialHelper(gpa, io, tmp.dir, h.name, "ada", h.password)
            else
                try testlfs.removableCredentialHelper(gpa, io, tmp.dir, h.name, "ada", h.password);
            defer gpa.free(path);
            try text.print(gpa, "[credential]\n\thelper = \"{s}\"\n", .{path});
        }
        try text.appendSlice(gpa, more);
        const config = try gpa.create(Config);
        errdefer gpa.destroy(config);
        config.* = try Config.parseText(gpa, text.items, .local);
        errdefer config.deinit();
        const settings = try gpa.create(Settings);
        errdefer gpa.destroy(settings);
        settings.* = .{ .gpa = gpa, .config = config };
        const scripted = try gpa.create(Scripted);
        errdefer gpa.destroy(scripted);
        scripted.* = .{
            .client = try lfsapi.Client.open(gpa, io, settings, .{ .remote = "origin", .where = .{}, .reach = .{ .means = .{ .programs = null, .network = &Scripted.reach } } }),
            .answer = answer,
        };
        return .{ .gpa = gpa, .io = io, .tmp = tmp, .env = env, .config = config, .settings = settings, .scripted = scripted };
    }

    /// Let the client run the helpers, once `a` is where it stays.
    fn grant(a: *Asking) void {
        a.scripted.client.options.means.programs = .{ .environ = &a.env };
    }

    fn deinit(a: *Asking) void {
        a.scripted.client.deinit(a.io);
        a.gpa.destroy(a.scripted);
        a.settings.deinit();
        a.gpa.destroy(a.settings);
        a.config.deinit();
        a.gpa.destroy(a.config);
        a.env.deinit();
        a.tmp.cleanup();
        a.* = undefined;
    }

    /// What the helper `name` was asked, empty when it never was.
    fn log(a: *Asking, name: []const u8) ![]u8 {
        const path = try a.gpa.print("{s}.log", .{name});
        defer a.gpa.free(path);
        return a.tmp.dir.readFileAlloc(a.io, path, a.gpa, .limited(1 << 20)) catch |err| switch (err) {
            error.FileNotFound => try a.gpa.dupe(u8, ""),
            else => |e| return e,
        };
    }
};

test "a request that ends in an error has closed the answer it was given" {
    const gpa = testing.allocator;
    const io = testing.io;
    const Script = struct {
        fn taken(_: *Scripted, _: Io, _: Scripted.Asked) lfsapi.Error!Scripted.Answer {
            return .{ .status = .ok };
        }
        fn refusedShort(_: *Scripted, _: Io, _: Scripted.Asked) lfsapi.Error!Scripted.Answer {
            return .{ .status = .unauthorized, .challenges_lost = true };
        }
    };
    const Case = struct { password: []const u8, answer: @FieldType(Scripted, "answer"), want: lfsapi.Error };
    for ([_]Case{
        // The credential works, and the helpers cannot be told: none is
        // written a value with a carriage return.
        .{ .password = "sec\rret", .answer = Script.taken, .want = error.CredentialValueUnsafe },
        .{ .password = "secret", .answer = Script.refusedShort, .want = error.OutOfMemory },
    }) |case| {
        var a = try Asking.init(gpa, io, &.{.{ .name = "helper", .password = case.password }}, "", case.answer);
        defer a.deinit();
        a.grant();
        try expect.failure(case.want, a.scripted.client.send(io, .{ .method = .GET, .url = "http://lfs.example/r.git/info/lfs/locks" }));
        try expect.equal(@as(usize, 1), a.scripted.requests);
        try expect.equal(@as(usize, 0), a.scripted.open);
    }
}

test "a refusal that comes after its credential was replaced leaves the new one alone" {
    const gpa = testing.allocator;
    const io = testing.io;
    const Script = struct {
        var old: ?[]u8 = null;

        /// The first request is still on its way when a second, sent with
        /// the same password, is refused and goes again with the next; only
        /// then is the first refused.
        fn late(s: *Scripted, inner: Io, asked: Scripted.Asked) lfsapi.Error!Scripted.Answer {
            const sent = asked.authorization orelse return error.HttpStatus;
            if (asked.number == 1) {
                old = try s.client.gpa.dupe(u8, sent);
                const ex = try s.client.send(inner, .{ .method = .GET, .url = "http://lfs.example/r.git/info/lfs/locks" });
                defer ex.deinit(inner);
                if (ex.status() != .ok) return error.HttpStatus;
            }
            return .{ .status = if (std.mem.eql(u8, sent, old.?)) .unauthorized else .ok };
        }
    };
    defer if (Script.old) |bytes| {
        gpa.free(bytes);
        Script.old = null;
    };
    var a = try Asking.init(gpa, io, &.{
        .{ .name = "first", .password = "old", .kept = false },
        .{ .name = "second", .password = "new" },
    }, "", Script.late);
    defer a.deinit();
    a.grant();
    const ex = try a.scripted.client.send(io, .{ .method = .GET, .url = "http://lfs.example/r.git/info/lfs/locks" });
    ex.deinit(io);
    // The first, the second twice, and the first again.
    try expect.equal(@as(usize, 4), a.scripted.requests);
    for ([_][]const u8{ "first", "second" }) |name| {
        const log = try a.log(name);
        defer gpa.free(log);
        const at = std.mem.find(u8, log, "== erase\n") orelse return error.TestUnexpectedResult;
        try expect.equal(@as(usize, 1), std.mem.count(u8, log, "== erase\n"));
        try testing.expect(std.mem.find(u8, log[at..], "password=old\n") != null);
        // The one that works was kept once.
        try expect.equal(@as(usize, 1), std.mem.count(u8, log, "== store\n"));
        try expect.equal(@as(usize, 1), std.mem.count(u8, log[at..], "password=new\n"));
    }
}

test "the helpers are asked once for a host, however many of its URLs an operation reaches, and once a path when told of it" {
    const gpa = testing.allocator;
    const io = testing.io;
    const Script = struct {
        fn allowed(_: *Scripted, _: Io, asked: Scripted.Asked) lfsapi.Error!Scripted.Answer {
            return .{ .status = if (asked.authorization == null) .unauthorized else .ok };
        }
    };
    const urls = [_][]const u8{
        "http://storage.example/objects/a?sig=1",
        "http://storage.example/objects/b?sig=2",
        "http://storage.example/objects/a?sig=3",
    };
    for ([_]struct { config: []const u8, asked: usize }{
        .{ .config = "", .asked = 1 },
        .{ .config = "[credential]\n\tuseHttpPath = true\n", .asked = 2 },
    }) |case| {
        var a = try Asking.init(gpa, io, &.{.{ .name = "helper", .password = "secret" }}, case.config, Script.allowed);
        defer a.deinit();
        a.grant();
        for (urls) |url| {
            const ex = try a.scripted.client.send(io, .{ .method = .GET, .url = url });
            ex.deinit(io);
        }
        const log = try a.log("helper");
        defer gpa.free(log);
        try expect.equal(case.asked, std.mem.count(u8, log, "== get\n"));
        try expect.equal(case.asked, std.mem.count(u8, log, "== store\n"));
        try expect.equal(urls.len, a.scripted.requests);
    }
}

test "what is said of a refused request holds neither the user part of its URL nor its query" {
    const gpa = testing.allocator;
    const io = testing.io;
    const Script = struct {
        fn refused(_: *Scripted, _: Io, _: Scripted.Asked) lfsapi.Error!Scripted.Answer {
            return .{ .status = .unauthorized };
        }
    };
    var a = try Asking.init(gpa, io, &.{}, "[lfs]\n\turl = http://ada:s3cret@lfs.example/r.git/info/lfs\n", Script.refused);
    defer a.deinit();
    a.grant();
    var failure: core.wire.auth.Failure = .{};
    defer failure.deinit();
    a.scripted.client.options.auth_failure = &failure;
    for ([_]struct { url: []const u8, said: []const u8 }{
        // The password is what the server refuses.
        .{ .url = "http://ada:s3cret@lfs.example/r.git/info/lfs/locks?path=s3cret", .said = "HTTP 401 from http://lfs.example/r.git/info/lfs/locks" },
        // A token in the place of the user, and no helper that knows more.
        .{ .url = "http://t0ken@storage.example/objects/a?sig=s3cret", .said = "no credential for http://storage.example/objects/a" },
    }) |case| {
        try expect.failure(error.AuthenticationFailed, a.scripted.client.send(io, .{ .method = .GET, .url = case.url }));
        const said = try a.scripted.client.message(io, gpa);
        defer gpa.free(said);
        try testing.expectEqualStrings(case.said, said);
        try testing.expect(std.mem.endsWith(u8, case.said, failure.url));
    }
}

test "a request the server called authenticated ends at its 401, and nothing is learned of it" {
    const gpa = testing.allocator;
    const io = testing.io;
    const Script = struct {
        fn refused(_: *Scripted, _: Io, asked: Scripted.Asked) lfsapi.Error!Scripted.Answer {
            if (asked.authorization != null) return error.HttpStatus;
            return .{ .status = .unauthorized };
        }
    };
    var a = try Asking.init(gpa, io, &.{.{ .name = "helper", .password = "secret" }}, "", Script.refused);
    defer a.deinit();
    a.grant();
    // One host with basic access already, and one whose access nothing says.
    for ([_][]const u8{ "http://storage.example/objects/a", "http://other.example/objects/a" }, 1..) |url, requests| {
        try expect.failure(error.AuthenticationFailed, a.scripted.client.send(io, .{ .method = .GET, .url = url, .authenticated = true }));
        try expect.equal(requests, a.scripted.requests);
        try expect.equal(@as(usize, 0), a.scripted.open);
    }
    const said = try a.scripted.client.message(io, gpa);
    defer gpa.free(said);
    try testing.expectEqualStrings("HTTP 401 from http://other.example/objects/a", said);
    const log = try a.log("helper");
    defer gpa.free(log);
    try testing.expectEqualStrings("", log);
    var guard = try a.scripted.client.shared.acquire(io);
    defer guard.deinit(io);
    try expect.equal(@as(usize, 0), guard.value().learned.items.len);
}

test "a body that goes out again is counted once" {
    const gpa = testing.allocator;
    const io = testing.io;
    const Script = struct {
        /// Ten bytes go out each time: to a server that refuses them, to one
        /// that sends them elsewhere, into a connection that breaks, and to
        /// the one that keeps them.
        fn fourth(_: *Scripted, _: Io, asked: Scripted.Asked) lfsapi.Error!Scripted.Answer {
            asked.request.sent.?.* += 10;
            asked.request.on_bytes.?.add(10);
            return switch (asked.number) {
                1 => .{ .status = .unauthorized },
                2 => .{ .status = .temporary_redirect, .location = "http://storage.example/a" },
                3 => error.ConnectionFailed,
                else => .{ .status = .ok },
            };
        }
    };
    const Meter = struct {
        const Self = @This();
        total: u64 = 0,
        most: u64 = 0,
        node: lfsapi.Client.BytesSent = .{ .vtable = &.{ .add = add, .takeBack = takeBack } },

        fn add(node: *lfsapi.Client.BytesSent, n: u64) void {
            const m: *Self = @fieldParentPtr("node", node);
            m.total += n;
            m.most = @max(m.most, m.total);
        }

        fn takeBack(node: *lfsapi.Client.BytesSent, n: u64) void {
            const m: *Self = @fieldParentPtr("node", node);
            m.total -= n;
        }
    };
    var a = try Asking.init(gpa, io, &.{.{ .name = "helper", .password = "secret" }}, "", Script.fourth);
    defer a.deinit();
    a.grant();
    var meter: Meter = .{};
    var sent: u64 = 0;
    const ex = try a.scripted.client.send(io, .{
        .method = .PUT,
        .url = "http://lfs.example/objects/a",
        .network_retries = 1,
        .on_bytes = &meter.node,
        .sent = &sent,
    });
    ex.deinit(io);
    try expect.equal(@as(usize, 4), a.scripted.requests);
    try expect.equal(@as(u64, 10), meter.total);
    try expect.equal(@as(u64, 10), meter.most);
    try expect.equal(@as(u64, 10), sent);
}

test "a server for the default remote is opened with another allocator than its repository" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    {
        var made = try core.repo.Repository.create(gpa, io, tmp.dir, .{ .default_branch = "main" });
        made.deinit(io);
    }
    try tmp.dir.writeFile(io, .{ .sub_path = ".git/refs/heads/main", .data = "1111111111111111111111111111111111111111\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = ".git/config", .data = "[core]\n\trepositoryformatversion = 0\n" ++
        "[branch \"main\"]\n\tremote = mine\n[remote \"mine\"]\n\turl = http://lfs.example/r.git\n" });
    // Found here, git-lfs's settings are not looked for in the branch's
    // commit, which is not there.
    try tmp.dir.writeFile(io, .{ .sub_path = ".lfsconfig", .data = "" });
    var repo = try core.repo.Repository.open(gpa, io, tmp.dir, .{ .discover = false });
    defer repo.deinit(io);
    var memory: std.heap.ArenaAllocator = .init(gpa);
    defer memory.deinit();
    const server = try lfsapi.Server.open(memory.allocator(), io, &repo, null, .{ .means = .none });
    defer server.deinit(io);
    try testing.expectEqualStrings("mine", server.remote);
}

test "a request that a kept connection closes under goes once more over another, as git-lfs's does" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "served");
    var served = try tmp.dir.openDir(io, "served", .{});
    defer served.close(io);
    try served.writeFile(io, .{ .sub_path = "object", .data = "its bytes" });
    const server = try testremote.HttpServer.start(gpa, io, served, .{ .files = true, .keep_alive = true, .hang_up = .at_once });
    defer server.stop();
    const url = try server.url(gpa, "files/object");
    defer gpa.free(url);
    var repo = try core.repo.Repository.create(gpa, io, tmp.dir, .{ .default_branch = "main" });
    defer repo.deinit(io);
    const lfs = try lfsapi.Server.open(gpa, io, &repo, url, .{ .means = .{ .programs = null, .network = &testlfs.network } });
    defer lfs.deinit(io);
    for (0..2) |_| {
        const ex = try lfs.client.send(io, .{ .method = .GET, .url = url });
        defer ex.deinit(io);
        try expect.equal(http.Status.ok, ex.status());
        const body = try ex.reader(io, .fromRaw(1024));
        const bytes = try body.reader().allocRemaining(gpa, .limited(1024));
        defer gpa.free(bytes);
        try testing.expectEqualStrings("its bytes", bytes);
    }
    try expect.equal(@as(u32, 1), server.hung_up);
    try expect.equal(@as(u32, 2), server.connectionCount());
}
