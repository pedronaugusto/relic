//! Custom transfer adapters against git-lfs: the suite's agent handed to
//! git-lfs and to relic as a standalone agent, the lines each sent it
//! compared, and the objects where they should be; how many processes start,
//! and an agent that refuses to start.

const std = @import("std");
const expect = @import("shakedown").expect;
const custom_mod = @import("custom.zig");
const shakedown_mod = @import("shakedown");
const suite = @import("../testing/helpers.zig");
const repeat = @import("shakedown").corpus.repeat;
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const testing = std.testing;

const core = @import("relic_core");
const strand = @import("strand");
const repo_mod = core.repo;
const lfs = @import("lfs.zig");
const lfsapi = @import("api.zig");
const lfstransfer = @import("transfer.zig");
const object_walk = core.walk.object.walk;
const testlfs = @import("../testing/lfs.zig");
const testremote = @import("../testing/remote.zig");
const order = core.text.order;

const Fixture = struct {
    gpa: Allocator,
    io: Io,
    tmp: testing.TmpDir,
    root: []u8,
    env: std.process.Environ.Map,

    fn init(gpa: Allocator, io: Io) !Fixture {
        var tmp = testing.tmpDir(.{ .iterate = true });
        errdefer tmp.cleanup();
        const root = try testremote.absolutePath(gpa, io, tmp.dir);
        errdefer gpa.free(root);
        for ([_][]const u8{ "home", "objects with space" }) |name| try tmp.dir.createDirPath(io, name);
        const home = try gpa.print("{s}/home", .{root});
        defer gpa.free(home);
        var env = try testlfs.environ(gpa, home);
        errdefer env.deinit();
        // git runs in the test's directory, inside the suite's checkout
        try testlfs.requireGitLfs(gpa, io, &env);
        return .{ .gpa = gpa, .io = io, .tmp = tmp, .root = root, .env = env };
    }

    fn deinit(fx: *Fixture) void {
        fx.env.deinit();
        fx.gpa.free(fx.root);
        fx.tmp.cleanup();
        fx.* = undefined;
    }

    fn git(fx: *Fixture, d: Io.Dir, args: []const []const u8) !void {
        fx.gpa.free(try testlfs.git(fx.gpa, fx.io, d, &fx.env, args, true));
    }

    fn path(fx: *Fixture, name: []const u8) ![]u8 {
        return fx.gpa.print("{s}/{s}", .{ fx.root, name });
    }

    /// A repository with two LFS files committed, `origin` a bare
    /// repository beside it — which no git-lfs reaches but through the
    /// agent — and the agent configured, logging to `logs`.
    fn repo(fx: *Fixture, name: []const u8, logs: []const u8, extra: []const [2][]const u8) !Io.Dir {
        try fx.tmp.dir.createDirPath(fx.io, name);
        try fx.tmp.dir.createDirPath(fx.io, logs);
        const d = try fx.tmp.dir.openDir(fx.io, name, .{ .iterate = true });
        try fx.git(d, &.{ "init", "-q", "-b", "main" });
        for ([_][2][]const u8{
            .{ "filter.lfs.clean", "git-lfs clean -- %f" },
            .{ "filter.lfs.smudge", "git-lfs smudge -- %f" },
            .{ "filter.lfs.process", "git-lfs filter-process" },
            .{ "filter.lfs.required", "true" },
            .{ "lfs.locksverify", "false" },
            .{ "lfs.concurrenttransfers", "1" },
            .{ "lfs.standalonetransferagent", "agent" },
        }) |kv| try fx.git(d, &.{ "config", kv[0], kv[1] });
        const agent = suite.path(.lfs_agent);
        try fx.git(d, &.{ "config", "lfs.customtransfer.agent.path", agent });
        const objects = try fx.path("objects with space");
        defer fx.gpa.free(objects);
        const log_dir = try fx.path(logs);
        defer fx.gpa.free(log_dir);
        const args = try fx.gpa.print("'{s}' '{s}'", .{ objects, log_dir });
        defer fx.gpa.free(args);
        try fx.git(d, &.{ "config", "lfs.customtransfer.agent.args", args });
        for (extra) |kv| try fx.git(d, &.{ "config", kv[0], kv[1] });
        const bare = try fx.gpa.print("{s}.git", .{name});
        defer fx.gpa.free(bare);
        try fx.git(fx.tmp.dir, &.{ "init", "-q", "--bare", bare });
        const bare_path = try fx.path(bare);
        defer fx.gpa.free(bare_path);
        try fx.git(d, &.{ "remote", "add", "origin", bare_path });
        try d.writeFile(fx.io, .{ .sub_path = ".gitattributes", .data = "*.bin filter=lfs diff=lfs merge=lfs -text\n" });
        try d.writeFile(fx.io, .{ .sub_path = "a.bin", .data = repeat("the first object\n", 64) });
        try d.writeFile(fx.io, .{ .sub_path = "b.bin", .data = "the second object\n" });
        try fx.git(d, &.{ "add", "-A" });
        try fx.git(d, &.{ "commit", "-q", "-m", "files" });
        return d;
    }

    /// What every agent process was sent, a line to a line, sorted, the
    /// repository's path written `<repo>`.
    fn sent(fx: *Fixture, logs: []const u8, repo_dir: Io.Dir) ![]u8 {
        const repo_path = try repo_dir.realPathFileAlloc(fx.io, ".", fx.gpa);
        defer fx.gpa.free(repo_path);
        if (builtin.target.os.tag == .windows) std.mem.replaceScalar(u8, repo_path, '\\', '/');
        var lines: std.ArrayList([]u8) = .empty;
        defer {
            for (lines.items) |l| fx.gpa.free(l);
            lines.deinit(fx.gpa);
        }
        var dir = try fx.tmp.dir.openDir(fx.io, logs, .{ .iterate = true });
        defer dir.close(fx.io);
        var it = dir.iterate();
        while (try it.next(fx.io)) |entry| {
            const text = try dir.readFileAlloc(fx.io, entry.name, fx.gpa, .unlimited);
            defer fx.gpa.free(text);
            var split = std.mem.splitScalar(u8, text, '\n');
            while (split.next()) |l| {
                if (l.len == 0) continue;
                var arena_state: std.heap.ArenaAllocator = .init(fx.gpa);
                defer arena_state.deinit();
                const arena = arena_state.allocator();
                const message = try strand.json.parseLeaky(strand.json.Value, arena, l, .{});
                // Normalize the decoded filesystem path, leaving URLs and
                // other protocol fields intact. JSON escapes Windows slashes.
                const members = try arena.dupe(strand.core.Pair([]const u8, strand.json.Value), message.object);
                for (members) |*member| {
                    if (!std.mem.eql(u8, member.key, "path") or member.value != .string) continue;
                    const path_text = try arena.dupe(u8, member.value.string);
                    if (builtin.target.os.tag == .windows) std.mem.replaceScalar(u8, path_text, '\\', '/');
                    member.value = .{ .string = try std.mem.replaceOwned(u8, arena, path_text, repo_path, "<repo>") };
                }
                const line = try strand.json.Raw.encode(arena, strand.json.Value{ .object = members }, .{});
                try lines.append(fx.gpa, try fx.gpa.dupe(u8, line.bytes));
            }
        }
        order.bytes([]u8, lines.items);
        return std.mem.join(fx.gpa, "\n", lines.items);
    }

    fn processes(fx: *Fixture, logs: []const u8) !usize {
        var dir = try fx.tmp.dir.openDir(fx.io, logs, .{ .iterate = true });
        defer dir.close(fx.io);
        var it = dir.iterate();
        var n: usize = 0;
        while (try it.next(fx.io)) |_| n += 1;
        return n;
    }
};

fn relicUpload(fx: *Fixture, d: Io.Dir) !lfstransfer.Outcome {
    var repo = try repo_mod.Repository.open(fx.gpa, fx.io, d, .{});
    defer repo.deinit(fx.io);
    const head = (try repo.head(fx.io)).?;
    defer fx.gpa.free(head.name);
    var collected = try object_walk.missing(fx.gpa, fx.io, repo.objectDatabase(), &.{head.oid}, .{ .exclude = &.{} });
    defer collected.deinit();
    const server = try lfsapi.Server.open(fx.gpa, fx.io, &repo, "origin", .{ .means = .{ .programs = .{ .environ = &fx.env }, .network = &testlfs.network } });
    defer server.deinit(fx.io);
    return lfstransfer.pushObjects(std.testing.io, server, repo.objectDatabase(), collected.entries, .{});
}

fn relicFetch(fx: *Fixture, d: Io.Dir) !lfstransfer.Outcome {
    var repo = try repo_mod.Repository.open(fx.gpa, fx.io, d, .{});
    defer repo.deinit(fx.io);
    const server = try lfsapi.Server.open(fx.gpa, fx.io, &repo, "origin", .{ .means = .{ .programs = .{ .environ = &fx.env }, .network = &testlfs.network } });
    defer server.deinit(fx.io);
    return lfstransfer.fetch(std.testing.io, server, &repo, .{});
}

test "a standalone agent is sent what git-lfs sends it, an upload and a download, and the objects arrive" {
    const gpa = testing.allocator;
    const io = testing.io;
    var fx = try Fixture.init(gpa, io);
    defer fx.deinit();

    var theirs = try fx.repo("theirs", "logs-theirs-up", &.{});
    defer theirs.close(io);
    try fx.git(theirs, &.{ "lfs", "push", "origin", "main" });
    var ours = try fx.repo("ours", "logs-ours-up", &.{});
    defer ours.close(io);
    {
        var outcome = try relicUpload(&fx, ours);
        defer outcome.deinit();
        try expect.equal(@as(usize, 0), outcome.failures());
        try expect.equal(@as(usize, 2), outcome.results.len);
    }
    {
        const a = try fx.sent("logs-theirs-up", theirs);
        defer gpa.free(a);
        const b = try fx.sent("logs-ours-up", ours);
        defer gpa.free(b);
        try testing.expectEqualStrings(a, b);
        try testing.expect(std.mem.find(u8, b, "\"event\":\"upload\"") != null);
    }

    // Both stores emptied, each fetches its objects back through the agent.
    for ([_]Io.Dir{ theirs, ours }) |d| try d.deleteTree(io, ".git/lfs/objects");
    try fx.tmp.dir.createDirPath(io, "logs-theirs-down");
    try fx.tmp.dir.createDirPath(io, "logs-ours-down");
    for ([_][2][]const u8{ .{ "theirs", "logs-theirs-down" }, .{ "ours", "logs-ours-down" } }) |pair| {
        const d = try fx.tmp.dir.openDir(io, pair[0], .{});
        defer d.close(io);
        const objects = try fx.path("objects with space");
        defer gpa.free(objects);
        const log_dir = try fx.path(pair[1]);
        defer gpa.free(log_dir);
        const args = try gpa.print("'{s}' '{s}'", .{ objects, log_dir });
        defer gpa.free(args);
        try fx.git(d, &.{ "config", "lfs.customtransfer.agent.args", args });
    }
    try fx.git(theirs, &.{ "lfs", "fetch", "origin", "main" });
    {
        var outcome = try relicFetch(&fx, ours);
        defer outcome.deinit();
        try expect.equal(@as(usize, 0), outcome.failures());
    }
    const a = try fx.sent("logs-theirs-down", theirs);
    defer gpa.free(a);
    const b = try fx.sent("logs-ours-down", ours);
    defer gpa.free(b);
    try testing.expectEqualStrings(a, b);
    var repo = try repo_mod.Repository.open(gpa, io, ours, .{});
    defer repo.deinit(io);
    var store = try lfs.Lfs.load(gpa, &.{ .gpa = gpa, .config = repo.configuration() }, .{
        .common_dir = .of(repo.commonDirectory()),
        .shared = repo.sharedPermissions(),
    });
    defer store.deinit();
    const content = repeat("the first object\n", 64);
    const pointer: lfs.Pointer = .{ .oid = testlfs.sha256Hex(content), .size = content.len };
    try testing.expect(try store.store.contains(io, &pointer));
}

test "a file an agent names is the store's afterwards, one it wrote in the store itself included" {
    const gpa = testing.allocator;
    const io = testing.io;
    var fx = try Fixture.init(gpa, io);
    defer fx.deinit();
    var ours = try fx.repo("ours", "logs", &.{});
    defer ours.close(io);
    {
        var outcome = try relicUpload(&fx, ours);
        defer outcome.deinit();
        try expect.equal(@as(usize, 0), outcome.failures());
    }
    const objects = try fx.path("objects with space");
    defer gpa.free(objects);
    const logs = try fx.path("logs");
    defer gpa.free(logs);
    const held = try fx.path("ours/.git/lfs/objects");
    defer gpa.free(held);
    for ([_]enum { beside, linked, in_store }{ .beside, .linked, .in_store }) |written| {
        if (written == .linked and builtin.target.os.tag == .windows) continue;
        errdefer std.debug.print("written {t}\n", .{written});
        try ours.deleteTree(io, ".git/lfs/objects");
        const args = switch (written) {
            .beside => try gpa.print("'{s}' '{s}'", .{ objects, logs }),
            .linked => try gpa.print("'{s}' '{s}' --linked", .{ objects, logs }),
            .in_store => try gpa.print("'{s}' '{s}' '--into={s}'", .{ objects, logs, held }),
        };
        defer gpa.free(args);
        try fx.git(ours, &.{ "config", "lfs.customtransfer.agent.args", args });
        var outcome = try relicFetch(&fx, ours);
        defer outcome.deinit();
        try expect.equal(@as(usize, 0), outcome.failures());
        for ([_][]const u8{ repeat("the first object\n", 64), "the second object\n" }) |content| {
            const oid = testlfs.sha256Hex(content);
            var name_buf: [128]u8 = undefined;
            const name = try std.mem.print(&name_buf, ".git/lfs/objects/{s}/{s}/{s}", .{ oid[0..2], oid[2..4], &oid });
            const have = try ours.readFileAlloc(io, name, gpa, .unlimited);
            defer gpa.free(have);
            try testing.expectEqualStrings(content, have);
            // The object itself, and no link to what is the agent's.
            try expect.equal(Io.File.Kind.file, (try ours.statFile(io, name, .{ .follow_symlinks = false })).kind);
        }
        // What the agent wrote for relic to take is gone from beside its own.
        var dir = try fx.tmp.dir.openDir(io, "objects with space", .{ .iterate = true });
        defer dir.close(io);
        var it = dir.iterate();
        while (try it.next(io)) |entry| try testing.expect(!std.mem.startsWith(u8, entry.name, "tmp-"));
    }
}

test "agents that take their time to end are waited for, and stopped once the limit they share is up" {
    const gpa = testing.allocator;
    const io = testing.io;
    var fx = try Fixture.init(gpa, io);
    defer fx.deinit();
    var ours = try fx.repo("ours", "logs", &.{});
    defer ours.close(io);
    {
        var outcome = try relicUpload(&fx, ours);
        defer outcome.deinit();
        try expect.equal(@as(usize, 0), outcome.failures());
    }
    try fx.git(ours, &.{ "config", "lfs.concurrenttransfers", "3" });
    const objects = try fx.path("objects with space");
    defer gpa.free(objects);
    const Case = struct { logs: []const u8, linger_ms: u32, limit: Io.Duration, ended: usize };
    for ([_]Case{
        .{ .logs = "logs-soon", .linger_ms = 200, .limit = lfsapi.default_agent_end_limit, .ended = 3 },
        .{ .logs = "logs-late", .linger_ms = 30_000, .limit = .fromMilliseconds(200), .ended = 0 },
    }) |case| {
        errdefer std.debug.print("agents that linger {d} ms\n", .{case.linger_ms});
        try ours.deleteTree(io, ".git/lfs/objects");
        try fx.tmp.dir.createDirPath(io, case.logs);
        const logs = try fx.path(case.logs);
        defer gpa.free(logs);
        const args = try gpa.print("'{s}' '{s}' --linger={d}", .{ objects, logs, case.linger_ms });
        defer gpa.free(args);
        try fx.git(ours, &.{ "config", "lfs.customtransfer.agent.args", args });

        var repo = try repo_mod.Repository.open(gpa, io, ours, .{});
        defer repo.deinit(io);
        const server = try lfsapi.Server.open(gpa, io, &repo, "origin", .{
            .means = .{ .programs = .{ .environ = &fx.env }, .network = &testlfs.network },
            .agent_end_limit = case.limit,
        });
        defer server.deinit(io);
        var outcome = try lfstransfer.fetch(io, server, &repo, .{});
        defer outcome.deinit();
        try expect.equal(@as(usize, 0), outcome.failures());

        try expect.equal(@as(usize, 3), try fx.processes(case.logs));
        const sent = try fx.sent(case.logs, ours);
        defer gpa.free(sent);
        try expect.equal(case.ended, std.mem.count(u8, sent, "\"ended\""));
    }
}

test "concurrent agents start as many as git-lfs starts, one when not concurrent, and one refusing init stops the transfer" {
    const gpa = testing.allocator;
    const io = testing.io;
    var fx = try Fixture.init(gpa, io);
    defer fx.deinit();
    const concurrent = [_][2][]const u8{.{ "lfs.concurrenttransfers", "3" }};
    var theirs = try fx.repo("theirs", "logs-theirs", &concurrent);
    defer theirs.close(io);
    try fx.git(theirs, &.{ "lfs", "push", "origin", "main" });
    var ours = try fx.repo("ours", "logs-ours", &concurrent);
    defer ours.close(io);
    {
        var outcome = try relicUpload(&fx, ours);
        defer outcome.deinit();
        try expect.equal(@as(usize, 0), outcome.failures());
    }
    try expect.equal(try fx.processes("logs-theirs"), try fx.processes("logs-ours"));
    try expect.equal(@as(usize, 3), try fx.processes("logs-ours"));
    {
        const a = try fx.sent("logs-theirs", theirs);
        defer gpa.free(a);
        const b = try fx.sent("logs-ours", ours);
        defer gpa.free(b);
        try testing.expectEqualStrings(a, b);
    }

    var single = try fx.repo("single", "logs-single", &(concurrent ++ [_][2][]const u8{.{ "lfs.customtransfer.agent.concurrent", "false" }}));
    defer single.close(io);
    {
        var outcome = try relicUpload(&fx, single);
        defer outcome.deinit();
    }
    try expect.equal(@as(usize, 1), try fx.processes("logs-single"));
    const sent = try fx.sent("logs-single", single);
    defer gpa.free(sent);
    try testing.expect(std.mem.find(u8, sent, "{\"event\":\"init\",\"operation\":\"upload\",\"remote\":\"origin\",\"concurrent\":false,\"concurrenttransfers\":3}") != null);

    var refusing = try fx.repo("refusing", "logs-refusing", &.{});
    defer refusing.close(io);
    const objects = try fx.path("objects with space");
    defer gpa.free(objects);
    const log_dir = try fx.path("logs-refusing");
    defer gpa.free(log_dir);
    const args = try gpa.print("'{s}' '{s}' refuse-init", .{ objects, log_dir });
    defer gpa.free(args);
    try fx.git(refusing, &.{ "config", "lfs.customtransfer.agent.args", args });
    try expect.failure(error.LfsAdapterInitFailed, relicUpload(&fx, refusing));
}

test "cached custom adapter uses the transfer Io for pipe reads and writes" {
    const custom = custom_mod;
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "objects");
    try tmp.dir.createDirPath(io, "logs");
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    const args = try gpa.print("'{s}/objects' '{s}/logs'", .{ root, root });
    defer gpa.free(args);
    var env = try testlfs.environ(gpa, root);
    defer env.deinit();
    const agent = try custom.Agent.open(gpa, io, .{ .environ = &env }, .{
        .adapter = .{ .name = "agent", .path = suite.path(.lfs_agent), .args = args },
        .init = .{ .operation = .download, .remote = "origin", .concurrent = false, .concurrent_transfers = 1 },
    });
    defer agent.deinit(io);
    const faults = try shakedown_mod.FaultIo.init(gpa, io, .{});
    defer faults.deinit();
    const Progress = struct {
        pub const Self = @This();
        pub fn bytes(_: Self, _: usize) void {}
    };
    const result = try agent.transfer(faults.io(), .{ .operation = .download, .oid = "missing", .size = 1 }, Progress{});
    try testing.expect(result == .failed);
    try expect.equal(@as(i64, 404), result.failed.code);
    try testing.expect(faults.count(.file_read_streaming) > 0);
    try testing.expect(faults.count(.file_write_streaming) > 0);
}

test "cached custom adapter refuses pipe failure and cancellation through the transfer Io" {
    const custom = custom_mod;
    const shakedown = shakedown_mod;
    const gpa = testing.allocator;
    const io = testing.io;
    const cases = [_]struct { call: shakedown.IoCall, fault: error{ InputOutput, Canceled }, expected: custom.Error }{
        .{ .call = .file_read_streaming, .fault = error.InputOutput, .expected = error.ConnectionFailed },
        .{ .call = .file_write_streaming, .fault = error.InputOutput, .expected = error.ConnectionFailed },
        .{ .call = .file_read_streaming, .fault = error.Canceled, .expected = error.Canceled },
        .{ .call = .file_write_streaming, .fault = error.Canceled, .expected = error.Canceled },
    };
    for (cases) |case| {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.createDirPath(io, "objects");
        try tmp.dir.createDirPath(io, "logs");
        const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
        defer gpa.free(root);
        const args = try gpa.print("'{s}/objects' '{s}/logs'", .{ root, root });
        defer gpa.free(args);
        var env = try testlfs.environ(gpa, root);
        defer env.deinit();
        const agent = try custom.Agent.open(gpa, io, .{ .environ = &env }, .{
            .adapter = .{ .name = "agent", .path = suite.path(.lfs_agent), .args = args },
            .init = .{ .operation = .download, .remote = "origin", .concurrent = false, .concurrent_transfers = 1 },
        });
        defer agent.deinit(io);
        const plan = [_]shakedown.FaultIo.IoPlan.Entry{.{ .at = .{ .nth = .{ .call = case.call, .n = 1 } }, .fault = .{ .fail = case.fault } }};
        const faults = try shakedown.FaultIo.init(gpa, io, .{ .plan = &plan });
        defer faults.deinit();
        const Progress = struct {
            pub const Self = @This();
            pub fn bytes(_: Self, _: usize) void {}
        };
        try expect.failure(case.expected, agent.transfer(faults.io(), .{ .operation = .download, .oid = "missing", .size = 1 }, Progress{}));
        try testing.expect(faults.count(case.call) > 0);
    }
}

test "an agent's memory does not grow with the progress lines it is sent" {
    const gpa = testing.allocator;
    const io = testing.io;
    var fx = try Fixture.init(gpa, io);
    defer fx.deinit();
    const content = "moved a byte at a time\n";
    const oid = testlfs.sha256Hex(content);
    var name_buf: [96]u8 = undefined;
    try fx.tmp.dir.writeFile(io, .{ .sub_path = try std.mem.print(&name_buf, "objects with space/{s}", .{&oid}), .data = content });
    try fx.tmp.dir.createDirPath(io, "logs");
    const objects = try fx.path("objects with space");
    defer gpa.free(objects);
    const logs = try fx.path("logs");
    defer gpa.free(logs);
    const Heard = struct {
        total: *u64,
        pub fn bytes(h: @This(), n: u64) void {
            h.total.* += n;
        }
    };
    const pieces = 20_000;
    const args = try gpa.print("'{s}' '{s}' --pieces={d}", .{ objects, logs, pieces });
    defer gpa.free(args);
    const agent = try custom_mod.Agent.open(gpa, io, .{ .environ = &fx.env }, .{
        .adapter = .{ .name = "agent", .path = suite.path(.lfs_agent), .args = args },
        .init = .{ .operation = .download, .remote = "origin", .concurrent = false, .concurrent_transfers = 1 },
    });
    defer agent.deinit(io);
    var total: u64 = 0;
    const ended = try agent.transfer(io, .{ .operation = .download, .oid = &oid, .size = content.len }, Heard{ .total = &total });
    try expect.equal(@as(u64, pieces), total);
    try testing.expect(ended.done != null);
    // The lines came to more than 2 MiB.
    try testing.expect(agent.answer.queryCapacity() + agent.arena_state.queryCapacity() < 64 * 1024);
}
