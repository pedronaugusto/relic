//! git-lfs's pure-ssh protocol, proven against git-lfs 3.8's own client.
//!
//! git-lfs does not ship a `git-lfs-transfer` server, so the suite brings
//! one (`lfs_transfer_helper.zig`), run through the same stand-in ssh as
//! the rest of the LFS tests. Each test has git-lfs and relic do the same
//! thing against it, and compares what the server was asked, line by line,
//! and what ssh was handed.

const lfspush = @import("push.zig");
const testremote = @import("../testing/remote.zig");
const core = @import("relic_core");
const object_walk = core.walk.object.walk;
const std = @import("std");
const aegis = @import("aegis");
const expect = @import("shakedown").expect;
const build_options_mod = @import("build_options");
const lfs_mod = @import("lfs.zig");
const shakedown_mod = @import("shakedown");
const Io = std.Io;
const testing = std.testing;

const repo_mod = core.repo;
const lfstransfer = @import("transfer.zig");
const lfslocks = @import("locks.zig");
const testlfs = @import("../testing/lfs.zig");
const lfsapi = @import("api.zig");
const testing_io = @import("../testing/io.zig");
const t = @import("transfer_test.zig");
const builtin = @import("builtin");

const Fixture = t.Fixture;

const ssh_url = "ssh://git@example.invalid:2222/org/repo.git";

/// An ssh remote whose server speaks the pure-ssh protocol: a fixture, the
/// stand-in ssh, and the stand-in `git-lfs-transfer` over a store of its
/// own.
const Ssh = struct {
    fx: *Fixture,
    fake_ssh: []u8,
    nobody: []u8,
    root: []u8,
    logs: Io.Dir,
    logs_path: []u8,

    fn init(extra: ?[]const u8) !Ssh {
        const gpa = testing.allocator;
        const io = testing.io;
        const fx = try Fixture.init(gpa, io, .{ .tokens = &.{.{ .token = "t0k3n", .user = "ada" }} });
        errdefer fx.deinit();
        const fake_ssh = try testremote.fakeSsh(gpa, io, fx.tools);
        const nobody = try testlfs.credentialHelper(gpa, io, fx.tools, "nobody", "no", "no");
        const root = try fx.path("ssh-root");
        var logs = try fx.dir("transfer-logs");
        errdefer logs.close(io);
        const logs_path = try fx.path("transfer-logs");
        // With no `extra`, the server has no git-lfs-transfer at all.
        if (extra) |e| {
            const script = try testlfs.transferScript(gpa, io, fx.tools, root, logs_path, e);
            gpa.free(script);
        }
        return .{ .fx = fx, .fake_ssh = fake_ssh, .nobody = nobody, .root = root, .logs = logs, .logs_path = logs_path };
    }

    fn deinit(s: *Ssh) void {
        const gpa = testing.allocator;
        s.logs.close(testing.io);
        gpa.free(s.fake_ssh);
        gpa.free(s.nobody);
        gpa.free(s.root);
        gpa.free(s.logs_path);
        s.fx.deinit();
        s.* = undefined;
    }

    /// A working repository whose `origin` is the ssh remote.
    fn repo(s: *Ssh, name: []const u8, files: []const [2][]const u8) !Io.Dir {
        const d = try t.committed(s.fx, name, s.nobody, files);
        try s.point(d);
        return d;
    }

    fn point(s: *Ssh, d: Io.Dir) !void {
        try s.fx.gitIn(d, &.{ "remote", "set-url", "origin", ssh_url });
        try s.fx.gitIn(d, &.{ "config", "core.sshCommand", s.fake_ssh });
        try s.fx.gitIn(d, &.{ "config", "lfs.concurrenttransfers", "1" });
    }

    /// What the server was asked and what ssh was handed since the last
    /// call, the ssh socket's directory named the same whatever it was.
    fn take(s: *Ssh) ![2][]u8 {
        const gpa = testing.allocator;
        const io = testing.io;
        const asked = try testlfs.transferLog(gpa, io, s.logs);
        errdefer gpa.free(asked);
        var it = s.logs.iterate();
        var names: std.ArrayList([]u8) = .empty;
        defer {
            for (names.items) |n| gpa.free(n);
            names.deinit(gpa);
        }
        while (try it.next(io)) |e| try names.append(gpa, try gpa.dupe(u8, e.name));
        for (names.items) |n| try s.logs.deleteFile(io, n);
        const raw = s.fx.tools.readFileAlloc(io, "fake-ssh.log", gpa, .unlimited) catch |err| switch (err) {
            error.FileNotFound => try gpa.dupe(u8, ""),
            else => |e| return e,
        };
        defer gpa.free(raw);
        s.fx.tools.deleteFile(io, "fake-ssh.log") catch |err| if (err != error.FileNotFound) return err;
        // Only git-lfs's own conversations: `git lfs push` also asks git
        // for the remote's refs, which relic's push already knows.
        var lfs_only: std.ArrayList(u8) = .empty;
        defer lfs_only.deinit(gpa);
        var lines = std.mem.splitScalar(u8, raw, '\n');
        while (lines.next()) |line| {
            if (std.mem.find(u8, line, "[git-lfs-") == null) continue;
            try lfs_only.appendSlice(gpa, line);
            try lfs_only.append(gpa, '\n');
        }
        return .{ asked, try sockNamed(gpa, lfs_only.items) };
    }
};

/// `text` with every `sock-<anything>/` directory named `sock-X/`.
fn sockNamed(gpa: std.mem.Allocator, text: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var at: usize = 0;
    while (std.mem.findPos(u8, text, at, "sock-")) |i| {
        try out.appendSlice(gpa, text[at..i]);
        try out.appendSlice(gpa, "sock-X");
        at = i;
        while (at < text.len and text[at] != '/' and text[at] != '\\') : (at += 1) {}
    }
    try out.appendSlice(gpa, text[at..]);
    return out.toOwnedSlice(gpa);
}

fn expectSame(a: [2][]u8, b: [2][]u8) !void {
    try testing.expectEqualStrings(a[0], b[0]);
    try testing.expectEqualStrings(a[1], b[1]);
}

fn free(pair: [2][]u8) void {
    testing.allocator.free(pair[0]);
    testing.allocator.free(pair[1]);
}

/// What relic's push does before it sends a ref, as git-lfs's pre-push
/// hook and `git lfs push` do: the locks checked, then the objects sent.
fn relicPrePush(fx: *Fixture, d: Io.Dir) !void {
    const gpa = testing.allocator;
    const io = testing.io;
    var repo = try repo_mod.Repository.open(gpa, io, d, .{});
    defer repo.deinit(io);
    const head = (try repo.head(io)).?;
    defer gpa.free(head.name);
    var collected = try object_walk.missing(gpa, io, repo.objectDatabase(), &.{head.oid}, .{ .exclude = &.{} });
    defer collected.deinit();
    var report: lfspush.Report = .init(gpa);
    defer report.deinit();
    try lfspush.beforePush(gpa, io, &repo, .{ .remote = "origin", .remote_refs = &.{"refs/heads/main"}, .pushed = collected.entries, .reach = .{ .means = .{ .programs = fx.programs(), .network = &testlfs.network } } }, .{ .report = &report });
    for (report.uploads) |r| try testing.expect(!r.isFailure());
}

test "objects go up and come down over git-lfs-transfer, asked for as git-lfs asks for them" {
    const gpa = testing.allocator;
    const io = testing.io;
    var s = try Ssh.init("");
    defer s.deinit();
    const big = try t.noise(gpa, 200 * 1024, 41);
    defer gpa.free(big);
    const files = [_][2][]const u8{ .{ "a.bin", "small over ssh\n" }, .{ "b.bin", big } };

    // Up: git-lfs pushes into one store, relic into another, the same
    // objects.
    var up: [2][2][]u8 = undefined;
    for ([_][]const u8{ "up-git", "up-relic" }, 0..) |name, i| {
        var d = try s.repo(name, &files);
        defer d.close(io);
        if (i == 0) {
            try s.fx.gitIn(d, &.{ "lfs", "push", "origin", "main" });
        } else try relicPrePush(s.fx, d);
        up[i] = try s.take();
        // Each starts from an empty store.
        if (i == 0) try Io.Dir.cwd().deleteTree(io, s.root);
    }
    defer for (up) |p| free(p);
    try expectSame(up[0], up[1]);
    try testing.expect(std.mem.find(u8, up[1][0], "> put-object ") != null);
    try testing.expect(std.mem.find(u8, up[1][0], "> verify-object ") != null);
    if (builtin.target.os.tag == .windows) {
        // Git LFS leaves SSH multiplexing off by default on Windows.
        try testing.expect(std.mem.find(u8, up[1][1], "[-oControlMaster=") == null);
    } else {
        try testing.expect(std.mem.find(u8, up[1][1], "[-oControlMaster=yes][-oControlPath=") != null);
        try testing.expect(std.mem.find(u8, up[1][1], "/home/sock-X/lfs.sock]") != null);
    }

    // Down: each fetches what relic put there.
    var down: [2][2][]u8 = undefined;
    for ([_][]const u8{ "down-git", "down-relic" }, 0..) |name, i| {
        var d = try s.repo(name, &files);
        defer d.close(io);
        try t.emptyStore(s.fx, d);
        if (i == 0) {
            try s.fx.gitIn(d, &.{ "lfs", "fetch" });
        } else {
            var repo = try repo_mod.Repository.open(gpa, io, d, .{});
            defer repo.deinit(io);
            const server = try t.openServer(s.fx, &repo);
            defer server.deinit(io);
            var fetched = try lfstransfer.fetch(io, server, &repo, .{});
            defer fetched.deinit();
            try t.expectNoFailures(&fetched);
        }
        const listing = try t.storeListing(s.fx, d);
        defer gpa.free(listing);
        try testing.expect(std.mem.find(u8, listing, &testlfs.sha256Hex(big)) != null);
        down[i] = try s.take();
    }
    defer for (down) |p| free(p);
    try expectSame(down[0], down[1]);
    try testing.expect(std.mem.find(u8, down[1][0], "> get-object ") != null);
    try testing.expect(std.mem.find(u8, down[1][0], "refname=refs/heads/main") != null);
}

test "without git-lfs-transfer, or with one that will not speak version 1, git-lfs-authenticate and HTTP are used, as git-lfs falls back" {
    const gpa = testing.allocator;
    const io = testing.io;
    for ([_]?[]const u8{ null, "--no-version" }) |extra| {
        var s = try Ssh.init(extra);
        defer s.deinit();
        const href = try s.fx.server.url(gpa, "repo.git/info/lfs");
        defer gpa.free(href);
        const auth = try testlfs.authenticateScript(gpa, io, s.fx.tools, href, "t0k3n");
        gpa.free(auth);
        const content = "reached over HTTP after all\n";
        try s.fx.server.putObject(&testlfs.sha256Hex(content), content);
        var logs: [2][2][]u8 = undefined;
        for ([_][]const u8{ "by-git", "by-relic" }, 0..) |name, i| {
            var d = try s.repo(name, &.{.{ "a.bin", content }});
            defer d.close(io);
            try t.emptyStore(s.fx, d);
            if (i == 0) {
                try s.fx.gitIn(d, &.{ "lfs", "fetch" });
            } else {
                var repo = try repo_mod.Repository.open(gpa, io, d, .{});
                defer repo.deinit(io);
                const server = try t.openServer(s.fx, &repo);
                defer server.deinit(io);
                var fetched = try lfstransfer.fetch(io, server, &repo, .{});
                defer fetched.deinit();
                try t.expectNoFailures(&fetched);
            }
            logs[i] = try s.take();
        }
        defer for (logs) |p| free(p);
        try expectSame(logs[0], logs[1]);
        // Tried, then git-lfs-authenticate.
        try testing.expect(std.mem.find(u8, logs[1][1], "[git-lfs-transfer /org/repo.git download]\n") != null);
        try testing.expect(std.mem.find(u8, logs[1][1], "[git-lfs-authenticate /org/repo.git download]\n") != null);
    }
}

test "lfs.sshtransfer=always is the pure-ssh protocol or nothing, and never is git-lfs-authenticate alone, as git-lfs reads them" {
    const gpa = testing.allocator;
    const io = testing.io;
    var s = try Ssh.init(null);
    defer s.deinit();
    const href = try s.fx.server.url(gpa, "repo.git/info/lfs");
    defer gpa.free(href);
    const auth = try testlfs.authenticateScript(gpa, io, s.fx.tools, href, "t0k3n");
    gpa.free(auth);
    const content = "only if asked the right way\n";
    try s.fx.server.putObject(&testlfs.sha256Hex(content), content);
    for ([_][]const u8{ "always", "never" }) |mode| {
        var logs: [2][2][]u8 = undefined;
        for ([_][]const u8{ "by-git", "by-relic" }, 0..) |base, i| {
            var name_buf: [32]u8 = undefined;
            const name = try std.mem.print(&name_buf, "{s}-{s}", .{ base, mode });
            var d = try s.repo(name, &.{.{ "a.bin", content }});
            defer d.close(io);
            try t.emptyStore(s.fx, d);
            try s.fx.gitIn(d, &.{ "config", "lfs.sshtransfer", mode });
            const refused = std.mem.eql(u8, mode, "always");
            if (i == 0) {
                const run = testlfs.git(gpa, io, d, &s.fx.env, &.{ "lfs", "fetch" }, false);
                if (refused) try expect.failure(error.GitFailed, run) else gpa.free(try run);
            } else {
                var repo = try repo_mod.Repository.open(gpa, io, d, .{});
                defer repo.deinit(io);
                const server = try t.openServer(s.fx, &repo);
                defer server.deinit(io);
                if (refused) {
                    try expect.failure(error.LfsAuthenticateDisabled, lfstransfer.fetch(io, server, &repo, .{}));
                    const said = try server.client.message(io, gpa);
                    defer gpa.free(said);
                    try testing.expect(std.mem.startsWith(u8, said, "git-lfs-authenticate has been disabled by request (lfs.sshtransfer=always)"));
                } else {
                    var fetched = try lfstransfer.fetch(io, server, &repo, .{});
                    defer fetched.deinit();
                    try t.expectNoFailures(&fetched);
                }
            }
            logs[i] = try s.take();
        }
        defer for (logs) |p| free(p);
        try expectSame(logs[0], logs[1]);
    }
}

test "locks are taken, listed, verified and given back over git-lfs-transfer, as git-lfs asks for them" {
    const gpa = testing.allocator;
    const io = testing.io;
    var s = try Ssh.init("");
    defer s.deinit();
    var logs: [2][2][]u8 = undefined;
    for ([_][]const u8{ "by-git", "by-relic" }, 0..) |name, i| {
        var d = try s.repo(name, &.{ .{ "a.bin", "lock me\n" }, .{ "b.bin", "and me\n" } });
        defer d.close(io);
        // Someone else holds b.bin already.
        try Io.Dir.cwd().createDirPath(io, s.root);
        var root = try Io.Dir.cwd().openDir(io, s.root, .{});
        defer root.close(io);
        try root.createDirPath(io, "org/repo.git/lfs");
        try root.writeFile(io, .{ .sub_path = "org/repo.git/lfs/locks.json", .data = "[{\"id\":\"7\",\"path\":\"b.bin\",\"locked_at\":\"2026-09-24T10:00:00Z\",\"owner\":{\"name\":\"bob\"}}]\n" });
        if (i == 0) {
            try s.fx.gitIn(d, &.{ "lfs", "lock", "a.bin" });
            try s.fx.gitIn(d, &.{ "lfs", "locks" });
            try s.fx.gitIn(d, &.{ "lfs", "locks", "--verify" });
            try expect.failure(error.GitFailed, testlfs.git(gpa, io, d, &s.fx.env, &.{ "lfs", "lock", "b.bin" }, false));
            try s.fx.gitIn(d, &.{ "lfs", "unlock", "a.bin" });
        } else {
            var arena_state: std.heap.ArenaAllocator = .init(gpa);
            defer arena_state.deinit();
            const arena = arena_state.allocator();
            var repo = try repo_mod.Repository.open(gpa, io, d, .{});
            defer repo.deinit(io);
            {
                const server = try t.openServer(s.fx, &repo);
                defer server.deinit(io);
                const got = try lfslocks.lock(arena, io, server, &repo, .{ .path = "a.bin", .request = .{} });
                try testing.expectEqualStrings("ada", got.locked.owner.?);
            }
            {
                const server = try t.openServer(s.fx, &repo);
                defer server.deinit(io);
                var listed = try lfslocks.list(io, server, &repo, .{}, .{});
                defer listed.deinit();
                try expect.equal(@as(usize, 2), listed.locks.len);
            }
            {
                const server = try t.openServer(s.fx, &repo);
                defer server.deinit(io);
                var verified = try lfslocks.verify(io, server, &repo, .{});
                defer verified.deinit();
                try expect.equal(@as(usize, 1), verified.ours.len);
                try testing.expectEqualStrings("b.bin", verified.theirs[0].path);
            }
            {
                const server = try t.openServer(s.fx, &repo);
                defer server.deinit(io);
                const held = try lfslocks.lock(arena, io, server, &repo, .{ .path = "b.bin", .request = .{} });
                try testing.expectEqualStrings("bob", held.held.owner.?);
            }
            {
                const server = try t.openServer(s.fx, &repo);
                defer server.deinit(io);
                const released = try lfslocks.unlockPath(arena, io, server, &repo, .{ .path = "a.bin", .request = .{ .force = false } });
                try testing.expectEqualStrings("a.bin", released.path);
            }
        }
        logs[i] = try s.take();
        try Io.Dir.cwd().deleteTree(io, s.root);
    }
    defer for (logs) |p| free(p);
    try expectSame(logs[0], logs[1]);
    try testing.expect(std.mem.find(u8, logs[1][0], "> lock\n") != null);
    try testing.expect(std.mem.find(u8, logs[1][0], "> unlock <id>\n") != null);
}

test "each transfer worker has its own git-lfs-transfer, sharing the first's ssh session, as git-lfs's do" {
    const gpa = testing.allocator;
    const io = testing.io;
    var s = try Ssh.init("");
    defer s.deinit();
    var files: [6][2][]const u8 = undefined;
    var names: [6][8]u8 = undefined;
    var contents: [6][32]u8 = undefined;
    for (&files, 0..) |*f, i| {
        f[0] = try std.mem.print(&names[i], "f{d}.bin", .{i});
        f[1] = try std.mem.print(&contents[i], "worker object {d}\n", .{i});
    }
    {
        var d = try s.repo("seed", &files);
        defer d.close(io);
        try s.fx.gitIn(d, &.{ "lfs", "push", "origin", "main" });
        free(try s.take());
    }
    var listings: [2][]u8 = .{ &.{}, &.{} };
    defer for (listings) |l| gpa.free(l);
    var ssh_log: []u8 = &.{};
    defer gpa.free(ssh_log);
    for ([_][]const u8{ "by-git", "by-relic" }, 0..) |name, i| {
        var d = try s.repo(name, &files);
        defer d.close(io);
        try t.emptyStore(s.fx, d);
        try s.fx.gitIn(d, &.{ "config", "lfs.concurrenttransfers", "3" });
        try s.fx.gitIn(d, &.{ "config", "lfs.ssh.automultiplex", "true" });
        if (i == 0) {
            try s.fx.gitIn(d, &.{ "lfs", "fetch" });
        } else {
            var repo = try repo_mod.Repository.open(gpa, io, d, .{});
            defer repo.deinit(io);
            const server = try t.openServer(s.fx, &repo);
            defer server.deinit(io);
            var fetched = try lfstransfer.fetch(io, server, &repo, .{});
            defer fetched.deinit();
            try t.expectNoFailures(&fetched);
            try expect.equal(@as(usize, 6), fetched.results.len);
        }
        listings[i] = try t.storeListing(s.fx, d);
        const taken = try s.take();
        gpa.free(taken[0]);
        if (i == 1) ssh_log = taken[1] else gpa.free(taken[1]);
    }
    try testing.expectEqualStrings(listings[0], listings[1]);
    // The first connection is the master; any other shares its socket.
    try expect.equal(@as(usize, 1), std.mem.count(u8, ssh_log, "[-oControlMaster=yes]"));
    const lines = std.mem.count(u8, ssh_log, "\n");
    try expect.equal(lines - 1, std.mem.count(u8, ssh_log, "[-oControlMaster=no]"));
}

test "the ssh session the other connections share is closed after them, and one started in its place waits for none" {
    const gpa = testing.allocator;
    const io = testing.io;
    for ([_]bool{ false, true }) |broken| {
        var s = try Ssh.init("");
        defer s.deinit();
        var d = try s.repo("ours", &.{});
        defer d.close(io);
        try s.fx.gitIn(d, &.{ "config", "lfs.ssh.automultiplex", "true" });
        const outlived = try gpa.print("{s}.outlived", .{s.fake_ssh});
        defer gpa.free(outlived);
        var repo = try repo_mod.Repository.open(gpa, io, d, .{});
        defer repo.deinit(io);
        {
            const server = try t.openServer(s.fx, &repo);
            defer server.deinit(io);
            const transfer = (try server.client.sshTransfer(io, .download)).?;
            for (0..3) |n| {
                var line = try transfer.connection(io, n);
                line.deinit(io);
            }
            if (broken) {
                {
                    var line = try transfer.connection(io, 0);
                    defer line.deinit(io);
                    line.value().ended = true;
                }
                var line = try transfer.connection(io, 0);
                defer line.deinit(io);
                try testing.expect(!line.value().ended);
                try expect.failure(error.FileNotFound, Io.Dir.cwd().access(io, outlived, .{}));
            }
        }
        try expect.failure(error.FileNotFound, Io.Dir.cwd().access(io, outlived, .{}));
        const taken = try s.take();
        defer free(taken);
        // The one in the first's place asks to share nothing.
        try expect.equal(@as(usize, 1), std.mem.count(u8, taken[1], "[-oControlMaster=yes]"));
        try expect.equal(@as(usize, 2), std.mem.count(u8, taken[1], "[-oControlMaster=no]"));
        try expect.equal(@as(usize, if (broken) 4 else 3), std.mem.count(u8, taken[1], "\n"));
    }
}

test "a first connection that breaks again and again holds the files of two, however often" {
    // The lowest free descriptor says about how many are open.
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var s = try Ssh.init("");
    defer s.deinit();
    var d = try s.repo("ours", &.{});
    defer d.close(io);
    try s.fx.gitIn(d, &.{ "config", "lfs.ssh.automultiplex", "true" });
    var repo = try repo_mod.Repository.open(gpa, io, d, .{});
    defer repo.deinit(io);
    const server = try t.openServer(s.fx, &repo);
    defer server.deinit(io);
    const transfer = (try server.client.sshTransfer(io, .download)).?;
    var free_after_one: Io.File.Handle = undefined;
    for (0..12) |i| {
        {
            var line = try transfer.connection(io, 0);
            defer line.deinit(io);
            line.value().ended = true;
        }
        if (i != 1 and i != 11) continue;
        const probe = try d.openFile(io, ".git/config", .{});
        defer probe.close(io);
        // Ten conversations kept open would hold thirty pipes; the holes
        // one leaves are fewer than twelve.
        if (i == 1) free_after_one = probe.handle else try testing.expect(probe.handle < free_after_one + 12);
    }
}

test "the directory of the shared ssh session's socket goes with a transfer that memory runs out for" {
    const gpa = testing.allocator;
    const io = testing.io;
    var s = try Ssh.init("");
    defer s.deinit();
    var d = try s.repo("ours", &.{});
    defer d.close(io);
    try s.fx.gitIn(d, &.{ "config", "lfs.ssh.automultiplex", "true" });
    var repo = try repo_mod.Repository.open(gpa, io, d, .{});
    defer repo.deinit(io);
    var home = try s.fx.tmp.dir.openDir(io, "home", .{ .iterate = true });
    defer home.close(io);
    var refused: usize = 0;
    while (true) : (refused += 1) {
        errdefer std.debug.print("memory for {d} allocations\n", .{refused});
        var failing = testing.FailingAllocator.init(gpa, .{});
        {
            const server = try lfsapi.Server.open(failing.allocator(), io, &repo, "origin", .{ .means = .{ .programs = s.fx.programs(), .network = &testlfs.network } });
            defer server.deinit(io);
            failing.fail_index = failing.alloc_index + refused;
            if (server.client.sshTransfer(io, .download)) |transfer| {
                if (!failing.has_induced_failure) try testing.expect(transfer != null);
            } else |err| try expect.equal(error.OutOfMemory, err);
        }
        var it = home.iterate();
        while (try it.next(io)) |entry| try testing.expect(!std.mem.startsWith(u8, entry.name, "sock-"));
        if (!failing.has_induced_failure) break;
    }
    try testing.expect(refused > 0);
}

test "a batch refused with a reason longer than a message says its status and the start of the reason" {
    const gpa = testing.allocator;
    const io = testing.io;
    var s = try Ssh.init("--refuse-batch=600");
    defer s.deinit();
    var d = try s.repo("ours", &.{.{ "a.bin", "refused\n" }});
    defer d.close(io);
    var repo = try repo_mod.Repository.open(gpa, io, d, .{});
    defer repo.deinit(io);
    const server = try t.openServer(s.fx, &repo);
    defer server.deinit(io);
    const object: lfstransfer.Object = .{ .oid = testlfs.sha256Hex("refused\n"), .size = "refused\n".len };
    var outcome = try lfstransfer.upload(io, server, &.{object}, .{});
    defer outcome.deinit();
    const said = try server.client.message(io, gpa);
    defer gpa.free(said);
    try testing.expect(std.mem.startsWith(u8, said, "batch response: status 403 from server (rrrr"));
    try testing.expect(std.mem.startsWith(u8, outcome.results[0].message.?, "batch response: status 403 from server (rrrr"));
}

test "an object longer than its pointer says is refused over git-lfs-transfer as it comes, with nothing kept" {
    const gpa = testing.allocator;
    const io = testing.io;
    var s = try Ssh.init("--long-object=1048576");
    defer s.deinit();
    const contents = [_][]const u8{ "the first of two\n", "the second of two\n" };
    var d = try s.repo("ours", &.{ .{ "a.bin", contents[0] }, .{ "b.bin", contents[1] } });
    defer d.close(io);
    var repo = try repo_mod.Repository.open(gpa, io, d, .{});
    defer repo.deinit(io);
    {
        const server = try t.openServer(s.fx, &repo);
        defer server.deinit(io);
        var objects: [contents.len]lfstransfer.Object = undefined;
        for (contents, &objects) |content, *o| o.* = .{ .oid = testlfs.sha256Hex(content), .size = content.len };
        var uploaded = try lfstransfer.upload(io, server, &objects, .{});
        defer uploaded.deinit();
        try t.expectNoFailures(&uploaded);
    }
    try t.emptyStore(s.fx, d);
    free(try s.take());
    {
        const server = try t.openServer(s.fx, &repo);
        defer server.deinit(io);
        var fetched = try lfstransfer.fetch(io, server, &repo, .{});
        defer fetched.deinit();
        try expect.equal(@as(usize, contents.len), fetched.failures());
        for (fetched.results) |r| try testing.expectEqualStrings("the server sent more than the object's size", r.message.?);
    }
    // The second is asked for at once on a conversation of its own: on the
    // first one's it would fail, and be tried again with a batch more.
    const down = try s.take();
    defer free(down);
    try expect.equal(@as(usize, 1), std.mem.count(u8, down[0], "> batch\n"));
    try expect.equal(@as(usize, contents.len), std.mem.count(u8, down[0], "> get-object "));
    const listing = try t.storeListing(s.fx, d);
    defer gpa.free(listing);
    try testing.expectEqualStrings("", listing);
}

test "an answer with more arguments or lines than a client keeps ends the conversation" {
    const gpa = testing.allocator;
    const io = testing.io;
    for ([_]struct { extra: []const u8, head: bool }{
        .{ .extra = "--long-answer=args", .head = false },
        .{ .extra = "--long-answer=lines", .head = false },
        .{ .extra = "--long-answer=args", .head = true },
    }) |case| {
        var s = try Ssh.init(case.extra);
        defer s.deinit();
        var d = try s.repo("ours", &.{});
        defer d.close(io);
        var repo = try repo_mod.Repository.open(gpa, io, d, .{});
        defer repo.deinit(io);
        const server = try t.openServer(s.fx, &repo);
        defer server.deinit(io);
        const transfer = (try server.client.sshTransfer(io, .download)).?;
        var line = try transfer.connection(io, 0);
        defer line.deinit(io);
        const conn = line.value();
        try conn.send(io, "list-lock", &.{});
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        if (case.head) {
            try expect.failure(error.LfsSshProtocolError, conn.readHead(arena.allocator(), io));
        } else try expect.failure(error.LfsSshProtocolError, conn.readAnswer(arena.allocator(), io));
        try testing.expect(conn.ended);
    }
}

test "a server whose first answer is longer than a client keeps is closed, and its transfer protocol not used" {
    const gpa = testing.allocator;
    const io = testing.io;
    var s = try Ssh.init("--long-answer=version");
    defer s.deinit();
    var d = try s.repo("ours", &.{});
    defer d.close(io);
    var repo = try repo_mod.Repository.open(gpa, io, d, .{});
    defer repo.deinit(io);
    const server = try t.openServer(s.fx, &repo);
    defer server.deinit(io);
    try testing.expect(try server.client.sshTransfer(io, .download) == null);
}

test "against a real git-lfs-transfer server, what git-lfs puts there relic gets, what relic puts there git-lfs gets, and the locks are shared" {
    const server_program = build_options_mod.lfs_transfer_server;
    if (server_program.len == 0) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    const fx = try Fixture.init(gpa, io, .{});
    defer fx.deinit();
    const fake_ssh = try testremote.fakeSsh(gpa, io, fx.tools);
    defer gpa.free(fake_ssh);
    const nobody = try testlfs.credentialHelper(gpa, io, fx.tools, "nobody", "no", "no");
    defer gpa.free(nobody);
    gpa.free(try testlfs.installProgram(gpa, io, fx.tools, "git-lfs-transfer", server_program));
    const remote_path = try fx.path("served/repo.git");
    defer gpa.free(remote_path);
    const url = try gpa.print("ssh://git@example.invalid:2222{s}{s}", .{ if (builtin.target.os.tag == .windows) "/" else "", remote_path });
    defer gpa.free(url);
    const Point = struct {
        fn at(f: *Fixture, d: Io.Dir, u: []const u8, ssh: []const u8) !void {
            try f.gitIn(d, &.{ "remote", "set-url", "origin", u });
            try f.gitIn(d, &.{ "config", "core.sshCommand", ssh });
        }
    };

    // git-lfs puts two objects there; relic fetches them.
    const first = "put there by git-lfs\n";
    const second = try t.noise(gpa, 150 * 1024, 51);
    defer gpa.free(second);
    {
        var d = try t.committed(fx, "by-git", nobody, &.{ .{ "a.bin", first }, .{ "b.bin", second } });
        defer d.close(io);
        try Point.at(fx, d, url, fake_ssh);
        try fx.gitIn(d, &.{ "lfs", "push", "origin", "main" });
    }
    {
        var d = try t.committed(fx, "relic-fetches", nobody, &.{ .{ "a.bin", first }, .{ "b.bin", second } });
        defer d.close(io);
        try Point.at(fx, d, url, fake_ssh);
        try t.emptyStore(fx, d);
        var repo = try repo_mod.Repository.open(gpa, io, d, .{});
        defer repo.deinit(io);
        const server = try t.openServer(fx, &repo);
        defer server.close();
        var fetched = try lfstransfer.fetch(io, server, &repo, .{});
        defer fetched.deinit();
        try t.expectNoFailures(&fetched);
        // Over the pure-ssh protocol, not a fallback.
        try testing.expect(try server.client.sshTransfer(io, .download) != null);
        for ([_][]const u8{ first, second }) |c| try testing.expect((try server.store().contains(io, &.{ .oid = testlfs.sha256Hex(c), .size = c.len })));
    }

    // relic puts a third; git-lfs fetches it.
    const third = "put there by relic\n";
    {
        var d = try t.committed(fx, "by-relic", nobody, &.{.{ "c.bin", third }});
        defer d.close(io);
        try Point.at(fx, d, url, fake_ssh);
        try relicPrePush(fx, d);
    }
    {
        var d = try t.committed(fx, "git-fetches", nobody, &.{.{ "c.bin", third }});
        defer d.close(io);
        try Point.at(fx, d, url, fake_ssh);
        try t.emptyStore(fx, d);
        try fx.gitIn(d, &.{ "lfs", "fetch" });
        const oid = testlfs.sha256Hex(third);
        var path_buf: [128]u8 = undefined;
        try t.expectFile(fx, d, try std.mem.print(&path_buf, ".git/lfs/objects/{s}/{s}/{s}", .{ oid[0..2], oid[2..4], &oid }), third);
    }

    // A lock relic takes git-lfs lists, and one git-lfs takes relic
    // verifies as the person's own.
    var d = try t.committed(fx, "locks", nobody, &.{ .{ "a.bin", first }, .{ "b.bin", "b\n" } });
    defer d.close(io);
    try Point.at(fx, d, url, fake_ssh);
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var repo = try repo_mod.Repository.open(gpa, io, d, .{});
    defer repo.deinit(io);
    {
        const server = try t.openServer(fx, &repo);
        defer server.close();
        _ = (try lfslocks.lock(arena, io, server, &repo, .{ .path = "a.bin", .request = .{} })).locked;
    }
    const listed = try fx.gitOut(d, &.{ "lfs", "locks" });
    defer gpa.free(listed);
    try testing.expect(std.mem.find(u8, listed, "a.bin") != null);
    try fx.gitIn(d, &.{ "lfs", "lock", "b.bin" });
    {
        const server = try t.openServer(fx, &repo);
        defer server.close();
        var verified = try lfslocks.verify(io, server, &repo, .{});
        defer verified.deinit();
        try expect.equal(@as(usize, 2), verified.ours.len);
    }
    {
        const server = try t.openServer(fx, &repo);
        defer server.close();
        _ = try lfslocks.unlockPath(arena, io, server, &repo, .{ .path = "b.bin", .request = .{ .force = false } });
    }
    try fx.gitIn(d, &.{ "lfs", "unlock", "a.bin" });
    {
        const server = try t.openServer(fx, &repo);
        defer server.close();
        var none = try lfslocks.list(io, server, &repo, .{}, .{});
        defer none.deinit();
        try expect.equal(@as(usize, 0), none.locks.len);
    }
}

test "a listing over ssh ends after a hundred pages running that bring no lock, and past max_message_bytes; an object's bytes are not counted" {
    const gpa = testing.allocator;
    const io = testing.io;
    var extra: std.ArrayList(u8) = .empty;
    defer extra.deinit(gpa);
    try extra.appendSlice(gpa, "--lock-cursors=0");
    for (1..150) |i| try extra.print(gpa, ",{d}", .{i});
    var s = try Ssh.init(extra.items);
    defer s.deinit();
    var d = try s.repo("ours", &.{});
    defer d.close(io);
    var repo = try repo_mod.Repository.open(gpa, io, d, .{});
    defer repo.deinit(io);
    for ([_]aegis.units.Bytes(u64){ .literal("1MiB"), .fromRaw(1) }, [_]anyerror{ error.MalformedResponse, error.MessageTooLarge }) |most, failure| {
        for ([_]bool{ false, true }) |verify| {
            const server = try t.openServer(s.fx, &repo);
            defer server.deinit(io);
            const options: lfslocks.Options = .{ .ref = "refs/heads/main", .max_message_bytes = most };
            if (verify) {
                try testing.expectError(failure, lfslocks.verify(io, server, &repo, options));
            } else try testing.expectError(failure, lfslocks.list(io, server, &repo, .{}, options));
            const transfer = (try server.client.sshTransfer(io, .download)).?;
            var line = try transfer.connection(io, 0);
            defer line.deinit(io);
            try testing.expect(line.value().conn.message_limit == null);
        }
    }
}

test "LFS SSH pagination ends or explicitly refuses a repeated cursor" {
    for ([_][]const u8{ "null", "", "a,null", "a,", "a,a", "a,b,a" }, 0..) |script, i| {
        for ([_]bool{ false, true }) |verify| {
            const extra = try testing.allocator.print("--lock-cursors={s}", .{script});
            defer testing.allocator.free(extra);
            var s = try Ssh.init(extra);
            defer s.deinit();
            var d = try s.repo("ours", &.{});
            defer d.close(testing.io);
            var repo = try repo_mod.Repository.open(testing.allocator, testing.io, d, .{});
            defer repo.deinit(testing.io);
            const server = try t.openServer(s.fx, &repo);
            defer server.deinit(testing.io);
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            _ = try lfslocks.lock(arena.allocator(), std.testing.io, server, &repo, .{ .path = "a.bin", .request = .{ .ref = "refs/heads/main" } });
            try repo.commonDirectory().deleteTree(testing.io, "lfs/cache/locks");
            const cache_path = "lfs/cache/locks/refs/heads/main";
            const remote_bytes = "[{\"id\":\"old\",\"path\":\"old.bin\"}]\n";
            const verify_bytes = "{\"ours\":[{\"id\":\"old\",\"path\":\"old.bin\"}],\"theirs\":[]}\n";
            if (i >= 4) {
                try repo.commonDirectory().createDirPath(testing.io, cache_path);
                try repo.commonDirectory().writeFile(testing.io, .{ .sub_path = cache_path ++ "/remote", .data = remote_bytes });
                try repo.commonDirectory().writeFile(testing.io, .{ .sub_path = cache_path ++ "/verifiable", .data = verify_bytes });
            }
            if (verify) {
                if (i >= 4) {
                    try expect.failure(error.MalformedResponse, lfslocks.verify(std.testing.io, server, &repo, .{ .ref = "refs/heads/main" }));
                } else {
                    var result = try lfslocks.verify(std.testing.io, server, &repo, .{ .ref = "refs/heads/main" });
                    result.deinit();
                }
            } else {
                if (i >= 4) {
                    try expect.failure(error.MalformedResponse, lfslocks.list(std.testing.io, server, &repo, .{}, .{ .ref = "refs/heads/main" }));
                } else {
                    var result = try lfslocks.list(std.testing.io, server, &repo, .{}, .{ .ref = "refs/heads/main" });
                    result.deinit();
                }
            }
            const store: lfs_mod.Store = .{ .base = .of(repo.commonDirectory()), .root = "lfs" };
            var cached = try lfslocks.Table.cached(testing.allocator, testing.io, &store, "refs/heads/main");
            defer cached.deinit();
            try expect.equal(i < 4, cached.find("a.bin") != null);
            if (i >= 4) {
                try testing.expect(cached.find("old.bin") != null);
                for ([_][2][]const u8{ .{ "remote", remote_bytes }, .{ "verifiable", verify_bytes } }) |file| {
                    const path = try testing.allocator.print("{s}/{s}", .{ cache_path, file[0] });
                    defer testing.allocator.free(path);
                    const actual = try repo.commonDirectory().readFileAlloc(testing.io, path, testing.allocator, .limited(1024));
                    defer testing.allocator.free(actual);
                    try testing.expectEqualStrings(file[1], actual);
                }
            }
        }
    }
}

test "cached SSH lock connection uses the request Io for pipe reads and writes" {
    const gpa = testing.allocator;
    const io = testing.io;
    var s = try Ssh.init("");
    defer s.deinit();
    var d = try s.repo("ours", &.{});
    defer d.close(io);
    var repo = try repo_mod.Repository.open(gpa, io, d, .{});
    defer repo.deinit(io);
    const server = try t.openServer(s.fx, &repo);
    defer server.deinit(io);
    var warm = try lfslocks.list(io, server, &repo, .{}, .{});
    warm.deinit();
    const faults = try shakedown_mod.FaultIo.init(gpa, io, .{});
    defer faults.deinit();
    var result = try lfslocks.list(faults.io(), server, &repo, .{}, .{});
    defer result.deinit();
    try expect.equal(@as(usize, 0), result.locks.len);
    try testing.expect(faults.count(.file_read_streaming) > 0);
    try testing.expect(faults.count(.file_write_streaming) > 0);
}

test "cached SSH lock connection refuses pipe failure and cancellation without replacing its cache" {
    const shakedown = shakedown_mod;
    const gpa = testing.allocator;
    const io = testing.io;
    const cases = [_]struct { call: shakedown.IoCall, fault: error{ InputOutput, Canceled }, expected: lfslocks.Error }{
        .{ .call = .file_read_streaming, .fault = error.InputOutput, .expected = error.ConnectionFailed },
        .{ .call = .file_write_streaming, .fault = error.InputOutput, .expected = error.ConnectionFailed },
        .{ .call = .file_read_streaming, .fault = error.Canceled, .expected = error.Canceled },
        .{ .call = .file_write_streaming, .fault = error.Canceled, .expected = error.Canceled },
    };
    for (cases) |case| {
        var s = try Ssh.init("");
        defer s.deinit();
        var d = try s.repo("ours", &.{});
        defer d.close(io);
        var repo = try repo_mod.Repository.open(gpa, io, d, .{});
        defer repo.deinit(io);
        const server = try t.openServer(s.fx, &repo);
        defer server.deinit(io);
        var warm = try lfslocks.list(io, server, &repo, .{}, .{ .ref = "refs/heads/main" });
        warm.deinit();
        const path = "lfs/cache/locks/refs/heads/main/remote";
        const previous = "[{\"id\":\"old\",\"path\":\"old.bin\"}]\n";
        try repo.commonDirectory().writeFile(io, .{ .sub_path = path, .data = previous });
        // The cache is read before the connection is.
        const cache_calls = blk: {
            const counted = try shakedown.FaultIo.init(gpa, io, .{});
            defer counted.deinit();
            var arena: std.heap.ArenaAllocator = .init(gpa);
            defer arena.deinit();
            _ = try lfslocks.Cache.read(arena.allocator(), counted.io(), server.store(), "refs/heads/main");
            break :blk counted.count(case.call);
        };
        const plan = [_]shakedown.FaultIo.IoPlan.Entry{.{ .at = .{ .nth = .{ .call = case.call, .n = @intCast(cache_calls + 1) } }, .fault = .{ .fail = case.fault } }};
        const faults = try shakedown.FaultIo.init(gpa, io, .{ .plan = &plan });
        defer faults.deinit();
        try expect.failure(case.expected, lfslocks.list(faults.io(), server, &repo, .{}, .{ .ref = "refs/heads/main" }));
        try testing.expect(faults.count(case.call) > cache_calls);
        const after = try repo.commonDirectory().readFileAlloc(io, path, gpa, .unlimited);
        defer gpa.free(after);
        try testing.expectEqualStrings(previous, after);
    }
}

test "a cancel that stops a read of an object going up over git-lfs-transfer, or a write to ssh, is Canceled, not a failed object" {
    const gpa = testing.allocator;
    const io = testing.io;
    var s = try Ssh.init("");
    defer s.deinit();
    const big = try t.noise(gpa, 200 * 1024, 43);
    defer gpa.free(big);
    var d = try s.repo("canceled", &.{.{ "b.bin", big }});
    defer d.close(io);
    const Up = struct {
        s: *Ssh,
        d: Io.Dir,
        object: lfstransfer.Object,
        // Each run starts from an empty store on the server's side.
        pub fn run(u: *const @This(), run_io: Io) !void {
            try Io.Dir.cwd().deleteTree(io, u.s.root);
            var repo = try repo_mod.Repository.open(gpa, run_io, u.d, .{});
            defer repo.deinit(run_io);
            const server = try lfsapi.Server.open(gpa, run_io, &repo, "origin", .{ .means = .{ .programs = u.s.fx.programs(), .network = &testlfs.network } });
            defer server.deinit(run_io);
            var uploaded = try lfstransfer.upload(run_io, server, &.{u.object}, .{});
            defer uploaded.deinit();
            try t.expectNoFailures(&uploaded);
        }
    };
    const up: Up = .{ .s = &s, .d = d, .object = .{ .oid = testlfs.sha256Hex(big), .size = big.len, .name = "b.bin" } };
    // The calls only the upload's own task makes: the object's reads and
    // the writes to ssh, `quit` among them. ssh's pipes are also read by
    // the task draining its standard error, which only the upload cancels.
    for ([_]shakedown_mod.IoCall{ .fileReadPositional, .file_write_streaming }) |call| {
        try testing_io.eachCallCanceled(gpa, io, &up, call);
    }
}

test "an object that cannot be read while it goes up over git-lfs-transfer costs the next one no attempt" {
    const gpa = testing.allocator;
    const io = testing.io;
    var s = try Ssh.init("");
    defer s.deinit();
    const first = "cannot be read\n";
    const second = "goes up at once\n";
    var d = try s.repo("ours", &.{ .{ "a.bin", first }, .{ "b.bin", second } });
    defer d.close(io);
    const objects = [_]lfstransfer.Object{
        .{ .oid = testlfs.sha256Hex(first), .size = first.len, .name = "a.bin" },
        .{ .oid = testlfs.sha256Hex(second), .size = second.len, .name = "b.bin" },
    };
    const plan = [_]shakedown_mod.IoPlan.Entry{.{ .at = .{ .nth = .{ .call = .fileReadPositional, .n = 1, .path = .{ .contains = &objects[0].oid } } }, .fault = .{ .fail = error.InputOutput } }};
    const faults = try shakedown_mod.FaultIo.init(gpa, io, .{ .plan = &plan });
    defer faults.deinit();
    const fio = faults.io();
    {
        var repo = try repo_mod.Repository.open(gpa, fio, d, .{});
        defer repo.deinit(fio);
        const server = try lfsapi.Server.open(gpa, fio, &repo, "origin", .{ .means = .{ .programs = s.fx.programs(), .network = &testlfs.network } });
        defer server.deinit(fio);
        var uploaded = try lfstransfer.upload(fio, server, &objects, .{});
        defer uploaded.deinit();
        try expect.equal(@as(usize, 1), faults.fired().len);
        try expect.equal(lfstransfer.Result.Status.failed, uploaded.results[0].status);
        try expect.equal(lfstransfer.Result.Status.transferred, uploaded.results[1].status);
    }
    const asked = try s.take();
    defer free(asked);
    // An object tried again is asked about in a batch of its own.
    try expect.equal(@as(usize, 1), std.mem.count(u8, asked[0], "> batch"));
}

test "a download over git-lfs-transfer that cannot be stored, or is canceled as it is stored, reads no more of the object" {
    const gpa = testing.allocator;
    const io = testing.io;
    var s = try Ssh.init("");
    defer s.deinit();
    // The first write takes 128 KiB, and what is read ahead of it is one
    // packet more. How many reads that is, the system says, and what the
    // other end writes to its standard error as the pipe closes is read too.
    const big = try t.noise(gpa, 8 << 20, 44);
    defer gpa.free(big);
    var d = try s.repo("ours", &.{.{ "b.bin", big }});
    defer d.close(io);
    try relicPrePush(s.fx, d);
    for ([_]error{ NoSpaceLeft, Canceled }{ error.NoSpaceLeft, error.Canceled }) |failure| {
        try t.emptyStore(s.fx, d);
        const plan = [_]shakedown_mod.IoPlan.Entry{.{ .at = .{ .nth = .{ .call = .fileWritePositional, .n = 1, .path = .{ .contains = "lfs/tmp/" } } }, .fault = .{ .fail = failure } }};
        const faults = try shakedown_mod.FaultIo.init(gpa, io, .{ .plan = &plan, .trace = .all });
        defer faults.deinit();
        const fio = faults.io();
        {
            var repo = try repo_mod.Repository.open(gpa, fio, d, .{});
            defer repo.deinit(fio);
            const server = try lfsapi.Server.open(gpa, fio, &repo, "origin", .{ .means = .{ .programs = s.fx.programs(), .network = &testlfs.network } });
            defer server.deinit(fio);
            try expect.failure(failure, lfstransfer.fetch(fio, server, &repo, .{}));
        }
        try expect.equal(@as(usize, 1), faults.fired().len);
        const read = testing_io.moved(faults, .file_read_streaming);
        errdefer std.debug.print("{t}: {d} bytes read\n", .{ failure, read });
        try testing.expect(read < 512 << 10);
    }
}
