//! Locks against the in-test server, relic beside git-lfs: the locks one
//! takes the other lists, the owner is the one the server names, a lock
//! someone else holds is refused unless forced, the cache is where and what
//! git-lfs keeps, and lockable files end up with the permission bits git-lfs
//! gives them.
//!
//! Two people share the server: relic works as `ada`, git-lfs as `bob`, each
//! with a stand-in helper of their own. Everything runs from the fixture's
//! environment, so no helper, keychain or agent of the person running the
//! suite is reached.

const std = @import("std");
const aegis = @import("aegis");
const expect = @import("shakedown").expect;
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const testing = std.testing;

const core = @import("relic_core");
const repo_mod = core.repo;
const lfsapi = @import("api.zig");
const lfslocks = @import("locks.zig");
const testlfs = @import("../testing/lfs.zig");
const lt = @import("transfer_test.zig");
const lfs = @import("lfs.zig");
const hash = core.hash;
const fs = core.fs.engine;

const Fixture = lt.Fixture;

const lockable_attributes = "*.bin filter=lfs diff=lfs merge=lfs -text lockable\n";

/// A remote with three files, cloned twice: `ours` for relic as ada, and
/// `theirs` for git-lfs as bob.
const Pair = struct {
    fx: *Fixture,
    ours: Io.Dir,
    theirs: Io.Dir,

    fn init(gpa: Allocator, io: Io) !Pair {
        const fx = try Fixture.init(gpa, io, .{ .users = &.{
            .{ .name = "ada", .password = "secret" },
            .{ .name = "bob", .password = "hunter2" },
        } });
        errdefer fx.deinit();
        const ada = try testlfs.credentialHelper(gpa, io, fx.tools, "ada-helper", "ada", "secret");
        defer gpa.free(ada);
        const bob = try testlfs.credentialHelper(gpa, io, fx.tools, "bob-helper", "bob", "hunter2");
        defer gpa.free(bob);
        var seed = try fx.workRepo("seed", bob);
        defer seed.close(io);
        try seed.writeFile(io, .{ .sub_path = ".gitattributes", .data = lockable_attributes });
        try seed.writeFile(io, .{ .sub_path = "x.bin", .data = "x content\n" });
        try seed.writeFile(io, .{ .sub_path = "y.bin", .data = "y content\n" });
        try seed.writeFile(io, .{ .sub_path = "plain.txt", .data = "not lockable\n" });
        try fx.gitIn(seed, &.{ "add", "-A" });
        try fx.gitIn(seed, &.{ "commit", "-q", "-m", "seed" });
        try fx.gitIn(seed, &.{ "lfs", "push", "origin", "main" });
        try fx.gitIn(seed, &.{ "push", "-q", "--no-verify", "origin", "main" });
        var ours = try fx.cloneRepo("ours", ada);
        errdefer ours.close(io);
        var theirs = try fx.cloneRepo("theirs", bob);
        errdefer theirs.close(io);
        for ([_]Io.Dir{ ours, theirs }) |d| try fx.gitIn(d, &.{ "lfs", "pull" });
        return .{ .fx = fx, .ours = ours, .theirs = theirs };
    }

    fn deinit(p: *Pair) void {
        p.ours.close(p.fx.io);
        p.theirs.close(p.fx.io);
        p.fx.deinit();
        p.* = undefined;
    }

    fn open(p: *Pair, repo: *repo_mod.Repository) !*lfsapi.Server {
        return lfsapi.Server.open(p.fx.gpa, p.fx.io, repo, "origin", .{ .means = .{ .programs = p.fx.programs(), .network = &testlfs.network } });
    }
};

/// What git-lfs changes on a lockable file: its permission bits, or on
/// Windows its read-only attribute.
/// The first directory of a Windows `PATH` holding every one of `names`.
fn directoryHolding(io: Io, path: []const u8, names: []const []const u8) ![]const u8 {
    var dirs = std.mem.tokenizeScalar(u8, path, ';');
    next: while (dirs.next()) |dir| {
        for (names) |name| {
            var buf: [Io.Dir.max_path_bytes]u8 = undefined;
            const candidate = std.mem.print(&buf, "{s}\\{s}", .{ dir, name }) catch continue :next;
            if (!Io.Dir.path.isAbsolute(candidate)) continue :next;
            Io.Dir.accessAbsolute(io, candidate, .{}) catch continue :next;
        }
        return dir;
    }
    return error.FileNotFound;
}

fn mode(io: Io, d: Io.Dir, path: []const u8) !u32 {
    // On Windows the read-only attribute, which `std.Io`'s stat does not
    // report there.
    const found = (try fs.permissionsAt(io, d, path)) orelse return error.FileNotFound;
    if (builtin.target.os.tag == .windows) return @as(u32, @intCast(@backingInt(found.permissions))) & file_attribute_readonly;
    return @intCast(found.permissions.toMode() & 0o777);
}

/// `FILE_ATTRIBUTE_READONLY`.
const file_attribute_readonly: u32 = 1;

/// Whether git-lfs left the file writable.
fn writable(io: Io, d: Io.Dir, path: []const u8) !bool {
    const m = try mode(io, d, path);
    if (builtin.target.os.tag == .windows) return m & file_attribute_readonly == 0;
    return m & 0o200 != 0;
}

test "locks relic takes git lfs locks lists, and the other way round, with the owner the server names" {
    const gpa = testing.allocator;
    const io = testing.io;
    var pair = try Pair.init(gpa, io);
    defer pair.deinit();
    const fx = pair.fx;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var repo = try repo_mod.Repository.open(gpa, io, pair.ours, .{});
    defer repo.deinit(io);
    const server = try pair.open(&repo);
    defer server.deinit(io);

    const taken = try lfslocks.lock(arena, io, server, &repo, .{ .path = "x.bin", .request = .{} });
    try testing.expectEqualStrings("ada", taken.locked.owner.?);
    try fx.gitIn(pair.theirs, &.{ "lfs", "lock", "y.bin" });

    // git-lfs lists both, with their owners.
    const listed = try fx.gitOut(pair.theirs, &.{ "lfs", "locks" });
    defer gpa.free(listed);
    try testing.expect(std.mem.find(u8, listed, "x.bin\tada\tID:1") != null);
    try testing.expect(std.mem.find(u8, listed, "y.bin\tbob\tID:2") != null);

    // relic lists both, and the server's split says whose is whose.
    var all = try lfslocks.list(io, server, &repo, .{}, .{});
    defer all.deinit();
    try expect.equal(@as(usize, 2), all.locks.len);
    var split = try lfslocks.verify(io, server, &repo, .{});
    defer split.deinit();
    var table = try lfslocks.Table.fromVerified(gpa, split.ours, split.theirs);
    defer table.deinit();
    try testing.expectEqualStrings("bob", table.find("y.bin").?.owner.?);
    try expect.equal(@as(?bool, false), table.find("y.bin").?.ours);
    try expect.equal(@as(?bool, true), table.find("x.bin").?.ours);
    try testing.expect(table.find("plain.txt") == null);

    // A lock someone holds is theirs: taking it says who, and giving it
    // back is refused unless forced.
    const held = try lfslocks.lock(arena, io, server, &repo, .{ .path = "y.bin", .request = .{} });
    try testing.expectEqualStrings("bob", held.held.owner.?);
    try expect.failure(error.LockOwnedByOther, lfslocks.unlockPath(arena, io, server, &repo, .{ .path = "y.bin", .request = .{ .force = false } }));
    if (testlfs.git(gpa, io, pair.theirs, &fx.env, &.{ "lfs", "unlock", "x.bin" }, false)) |out| {
        gpa.free(out);
        return error.TestUnexpectedResult;
    } else |_| {}

    const broken = try lfslocks.unlockPath(arena, io, server, &repo, .{ .path = "y.bin", .request = .{ .force = true } });
    try testing.expectEqualStrings("y.bin", broken.path);
    try fx.gitIn(pair.theirs, &.{ "lfs", "unlock", "--force", "x.bin" });
    const after = try fx.server.lockListing(gpa);
    defer gpa.free(after);
    try testing.expectEqualStrings("", after);
    try expect.failure(error.LockNotFound, lfslocks.unlockPath(arena, io, server, &repo, .{ .path = "x.bin", .request = .{ .force = false } }));
}

test "the lock cache is where git-lfs keeps it and what git-lfs writes, read both ways" {
    const gpa = testing.allocator;
    const io = testing.io;
    var pair = try Pair.init(gpa, io);
    defer pair.deinit();
    const fx = pair.fx;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try fx.server.addLock("y.bin", "bob");

    var repo = try repo_mod.Repository.open(gpa, io, pair.ours, .{});
    defer repo.deinit(io);
    const server = try pair.open(&repo);
    defer server.deinit(io);
    _ = try lfslocks.lock(arena, io, server, &repo, .{ .path = "x.bin", .request = .{} });
    var all = try lfslocks.list(io, server, &repo, .{}, .{});
    all.deinit();
    var split = try lfslocks.verify(io, server, &repo, .{});
    split.deinit();

    // git-lfs reads relic's cache, and says what it says live.
    for ([_][]const []const u8{ &.{ "lfs", "locks" }, &.{ "lfs", "locks", "--verify" } }) |args| {
        const live = try fx.gitOut(pair.ours, args);
        defer gpa.free(live);
        var cached_args: std.ArrayList([]const u8) = .empty;
        defer cached_args.deinit(gpa);
        try cached_args.appendSlice(gpa, args);
        try cached_args.append(gpa, "--cached");
        const cached = try fx.gitOut(pair.ours, cached_args.items);
        defer gpa.free(cached);
        try testing.expectEqualStrings(live, cached);
    }

    // relic reads git-lfs's cache, with no server.
    const listed = try fx.gitOut(pair.theirs, &.{ "lfs", "locks", "--verify" });
    gpa.free(listed);
    var theirs_repo = try repo_mod.Repository.open(gpa, io, pair.theirs, .{});
    defer theirs_repo.deinit(io);
    const store: lfs.Store = .{ .base = .of(theirs_repo.commonDirectory()), .root = "lfs" };
    var table = try lfslocks.Table.cached(gpa, io, &store, "refs/heads/main");
    defer table.deinit();
    try testing.expectEqualStrings("ada", table.find("x.bin").?.owner.?);
    try expect.equal(@as(?bool, false), table.find("x.bin").?.ours);
    try expect.equal(@as(?bool, true), table.find("y.bin").?.ours);
}

test "lockable files are read-only unless the person holds the lock, with git-lfs's bits" {
    const gpa = testing.allocator;
    const io = testing.io;
    var pair = try Pair.init(gpa, io);
    defer pair.deinit();
    const fx = pair.fx;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const zero = "0000000000000000000000000000000000000000";

    var repo = try repo_mod.Repository.open(gpa, io, pair.ours, .{});
    defer repo.deinit(io);
    const server = try pair.open(&repo);
    defer server.deinit(io);

    // After a checkout, with no locks: every lockable file read-only.
    _ = try lfslocks.fixWriteFlags(gpa, io, &repo, .{ .environ = &fx.env });
    try fx.gitIn(pair.theirs, &.{ "lfs", "post-checkout", zero, "HEAD", "1" });
    for ([_][]const u8{ "x.bin", "y.bin", "plain.txt", ".gitattributes" }) |p| {
        try expect.equal(try mode(io, pair.theirs, p), try mode(io, pair.ours, p));
    }
    try testing.expect(!try writable(io, pair.ours, "x.bin"));

    // Each takes a lock on a different file: the holder's file writable,
    // the other's still read-only.
    _ = try lfslocks.lock(arena, io, server, &repo, .{ .path = "x.bin", .request = .{} });
    try fx.gitIn(pair.theirs, &.{ "lfs", "lock", "y.bin" });
    try expect.equal(try mode(io, pair.theirs, "y.bin"), try mode(io, pair.ours, "x.bin"));
    try expect.equal(try mode(io, pair.theirs, "x.bin"), try mode(io, pair.ours, "y.bin"));
    try testing.expect(try writable(io, pair.ours, "x.bin"));

    // A checkout keeps it so, from the cache alone.
    var split = try lfslocks.verify(io, server, &repo, .{});
    split.deinit();
    _ = try lfslocks.fixWriteFlags(gpa, io, &repo, .{ .environ = &fx.env });
    try fx.gitIn(pair.theirs, &.{ "lfs", "post-checkout", zero, "HEAD", "1" });
    try expect.equal(try mode(io, pair.theirs, "y.bin"), try mode(io, pair.ours, "x.bin"));
    try expect.equal(try mode(io, pair.theirs, "x.bin"), try mode(io, pair.ours, "y.bin"));

    // Giving the lock back makes the file read-only again.
    _ = try lfslocks.unlockPath(arena, io, server, &repo, .{ .path = "x.bin", .request = .{ .force = false } });
    try fx.gitIn(pair.theirs, &.{ "lfs", "unlock", "y.bin" });
    try expect.equal(try mode(io, pair.theirs, "y.bin"), try mode(io, pair.ours, "x.bin"));
    try testing.expect(!try writable(io, pair.ours, "x.bin"));
}

test "GIT_LFS_SET_LOCKABLE_READONLY false leaves lockable files as they are, as git-lfs's post-checkout does" {
    const gpa = testing.allocator;
    const io = testing.io;
    var pair = try Pair.init(gpa, io);
    defer pair.deinit();
    const fx = pair.fx;
    const zero = "0000000000000000000000000000000000000000";

    var repo = try repo_mod.Repository.open(gpa, io, pair.ours, .{});
    defer repo.deinit(io);
    var off = try fx.env.clone(gpa);
    defer off.deinit();
    try off.put("GIT_LFS_SET_LOCKABLE_READONLY", "0");

    // A lockable file written again, so writable, in each clone.
    for ([_]Io.Dir{ pair.ours, pair.theirs }) |dir| {
        try dir.deleteFile(io, "x.bin");
        try dir.writeFile(io, .{ .sub_path = "x.bin", .data = "changed\n" });
        try testing.expect(try writable(io, dir, "x.bin"));
    }
    const fixed = try lfslocks.fixWriteFlags(gpa, io, &repo, .{ .environ = &off });
    try expect.equal(@as(u32, 0), fixed.read_only);
    try testing.expect(try writable(io, pair.ours, "x.bin"));
    gpa.free(try testlfs.git(gpa, io, pair.theirs, &off, &.{ "lfs", "post-checkout", zero, "HEAD", "1" }, true));
    try testing.expect(try writable(io, pair.theirs, "x.bin"));

    // Unset, it is read-only again, in both.
    _ = try lfslocks.fixWriteFlags(gpa, io, &repo, .{ .environ = &fx.env });
    try testing.expect(!try writable(io, pair.ours, "x.bin"));
    try fx.gitIn(pair.theirs, &.{ "lfs", "post-checkout", zero, "HEAD", "1" });
    try testing.expect(!try writable(io, pair.theirs, "x.bin"));
}

test "a lock's file is the one asked about, and a path the server answers with outside the tree is never touched" {
    const gpa = testing.allocator;
    const io = testing.io;
    var pair = try Pair.init(gpa, io);
    defer pair.deinit();
    const fx = pair.fx;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var repo = try repo_mod.Repository.open(gpa, io, pair.ours, .{});
    defer repo.deinit(io);
    const server = try pair.open(&repo);
    defer server.deinit(io);
    _ = try lfslocks.fixWriteFlags(gpa, io, &repo, .{ .environ = &fx.env });
    try testing.expect(!try writable(io, pair.ours, "y.bin"));

    // The server says the lock is on y.bin: x.bin, asked for, is the one
    // made writable, as git-lfs makes the path it asked about writable.
    fx.server.answerLocksWith("y.bin");
    const taken = try lfslocks.lock(arena, io, server, &repo, .{ .path = "x.bin", .request = .{} });
    try testing.expect(try writable(io, pair.ours, "x.bin"));
    try testing.expect(!try writable(io, pair.ours, "y.bin"));

    // Given back by id, the server naming a file in the other clone: that
    // file keeps its bits.
    try pair.theirs.writeFile(io, .{ .sub_path = "outside.bin", .data = "not ours\n" });
    const outside_before = try mode(io, pair.theirs, "outside.bin");
    try testing.expect(try writable(io, pair.theirs, "outside.bin"));
    fx.server.answerLocksWith("../theirs/outside.bin");
    _ = try lfslocks.unlock(arena, io, server, &repo, .{ .id = taken.locked.id, .request = .{ .force = false } });
    try expect.equal(outside_before, try mode(io, pair.theirs, "outside.bin"));
    fx.server.answerLocksWith(null);
}

test "a server with no locking API is named" {
    const gpa = testing.allocator;
    const io = testing.io;
    const fx = try Fixture.init(gpa, io, .{ .locking = false });
    defer fx.deinit();
    const nobody = try testlfs.credentialHelper(gpa, io, fx.tools, "nobody", "no", "no");
    defer gpa.free(nobody);
    var d = try fx.workRepo("ours", nobody);
    defer d.close(io);
    var repo = try repo_mod.Repository.open(gpa, io, d, .{});
    defer repo.deinit(io);
    const server = try lfsapi.Server.open(gpa, io, &repo, "origin", .{ .means = .{ .programs = fx.programs(), .network = &testlfs.network } });
    defer server.deinit(io);
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    try expect.failure(error.LockingUnsupported, lfslocks.lock(arena_state.allocator(), io, server, &repo, .{ .path = "a.bin", .request = .{ .ref = "refs/heads/main" } }));
    try expect.failure(error.LockingUnsupported, lfslocks.verify(io, server, &repo, .{ .ref = "refs/heads/main" }));
    try expect.failure(error.LockingUnsupported, lfslocks.list(io, server, &repo, .{}, .{ .ref = "refs/heads/main" }));
}

test "a repository with git-lfs's hooks works on a machine without git-lfs" {
    const gpa = testing.allocator;
    const io = testing.io;
    const hooks = core.hooks;
    const lfshooks = @import("hooks.zig");
    var pair = try Pair.init(gpa, io);
    defer pair.deinit();
    const fx = pair.fx;

    // The hooks are the ones `git lfs install` writes, and relic knows each.
    try fx.gitIn(pair.theirs, &.{ "lfs", "install", "--local" });
    var home_hooks = try fx.tmp.dir.openDir(io, "home/hooks", .{});
    defer home_hooks.close(io);
    try pair.ours.createDirPath(io, ".git/hooks");
    for (hooks.git_lfs_events) |event| {
        const text = try home_hooks.readFileAlloc(io, event, gpa, .limited(4096));
        defer gpa.free(text);
        try testing.expect(hooks.isGitLfsHook(event, text));
        var path_buf: [64]u8 = undefined;
        const path = try std.mem.print(&path_buf, ".git/hooks/{s}", .{event});
        try pair.ours.writeFile(io, .{ .sub_path = path, .data = text });
        const file = try pair.ours.openFile(io, path, .{});
        defer file.close(io);
        if (Io.File.Permissions.has_executable_bit) try file.setPermissions(io, .fromMode(0o755));
    }

    // No git-lfs anywhere on the path the hooks are run with. On Windows
    // that path keeps the directory `sh` is in: git for Windows starts a
    // `#!/bin/sh` hook through the interpreter's name on `PATH`, as relic
    // does, so without it the hook could not start at all. That `sh` is
    // MSYS's own, beside its runtime: Git for Windows' `bin\sh.exe` only
    // redirects to it, and first puts `mingw64\bin` -- git-lfs's directory
    // -- on the path it starts it with, so a hook run through the
    // redirector finds git-lfs (push run 44642088256, the hosted image's
    // `PATH` naming `Git\bin` before `Git\usr\bin`).
    try fx.tmp.dir.createDirPath(io, "empty-path");
    const empty = try fx.path("empty-path");
    defer gpa.free(empty);
    var bare_env = try fx.env.clone(gpa);
    defer bare_env.deinit();
    if (builtin.target.os.tag == .windows) {
        const sh_dir = try directoryHolding(io, fx.env.get("PATH") orelse "", &.{ "sh.exe", "msys-2.0.dll" });
        var lfs_buf: [Io.Dir.max_path_bytes]u8 = undefined;
        const beside = try std.mem.print(&lfs_buf, "{s}\\git-lfs.exe", .{sh_dir});
        // The test means nothing where git-lfs sits beside `sh`.
        try expect.failure(error.FileNotFound, Io.Dir.accessAbsolute(io, beside, .{}));
        const both = try std.mem.concat(gpa, u8, &.{ empty, ";", sh_dir });
        defer gpa.free(both);
        try bare_env.put("PATH", both);
    } else try bare_env.put("PATH", empty);

    var repo = try repo_mod.Repository.open(gpa, io, pair.ours, .{});
    defer repo.deinit(io);
    const head = (try repo.head(io)).?;
    defer gpa.free(head.name);
    const zero = hash.Oid.zero(repo.objectFormat());
    const place: hooks.Place = .{ .config = repo.configuration(), .git_dir = .of(repo.gitDirectory()), .common_dir = .of(repo.commonDirectory()), .work_dir = if (repo.workDirectory()) |work| .of(work) else null };

    // Run as they are, they stop: git-lfs was not found.
    {
        var runner = try hooks.Runner.init(gpa, io, place, .{ .environ = &bare_env }, .{ .output = .capture });
        defer runner.deinit();
        const ran = try runner.postCheckout(io, zero, head.oid, .branch);
        try expect.equal(@as(?u32, 2), ran.failure.?.status());
        try testing.expect(std.mem.find(u8, runner.captured.items, "'git-lfs' was not found") != null);
    }
    // Handed to relic, they do git-lfs's work and succeed, whatever
    // allocator that is given beside the repository's own.
    var native_memory: std.heap.ArenaAllocator = .init(gpa);
    defer native_memory.deinit();
    var native: lfshooks.Native = .{ .gpa = native_memory.allocator(), .repo = &repo };
    var runner = try hooks.Runner.init(gpa, io, place, .{ .environ = &bare_env }, .{ .output = .capture, .lfs = native.lfsHooks() });
    defer runner.deinit();
    for ([_]hooks.Ran{
        try runner.postCheckout(io, zero, head.oid, .branch),
        try runner.postMerge(io, .{ .squash = false }),
        try runner.prePush(io, "origin", "http://unused.invalid/", &.{}),
    }) |ran| {
        try testing.expect(ran.succeeded());
        try testing.expect(ran.lfs_native);
    }
    try testing.expect(!try writable(io, pair.ours, "x.bin"));
    try testing.expect(try writable(io, pair.ours, "plain.txt"));

    // After a commit, the files it changed are set as git-lfs sets them.
    try pair.ours.deleteFile(io, "y.bin");
    try pair.ours.writeFile(io, .{ .sub_path = "y.bin", .data = "changed\n" });
    try fx.gitIn(pair.ours, &.{ "-c", "core.hooksPath=/nonexistent", "commit", "-q", "-am", "change y" });
    try testing.expect(try writable(io, pair.ours, "y.bin"));
    const index_path = try fx.path("ours/.git/index");
    defer gpa.free(index_path);
    const ran = try runner.postCommit(io, .{ .index_path = index_path });
    try testing.expect(ran.lfs_native and ran.succeeded());
    try testing.expect(!try writable(io, pair.ours, "y.bin"));
    try testing.expectEqualStrings("", runner.captured.items);
}

test "LFS HTTP pagination ends or fails without publishing partial caches" {
    const scripts = [_][]const ?[]const u8{
        &.{null},       &.{""},              &.{ "a", null }, &.{ "a", "" },
        &.{ "a", "a" }, &.{ "a", "b", "a" },
    };
    for (scripts, 0..) |cursors, i| {
        for ([_]bool{ false, true }) |verify| {
            const fx = try Fixture.init(testing.allocator, testing.io, .{ .lock_cursors = cursors });
            defer fx.deinit();
            const helper = try testlfs.credentialHelper(fx.gpa, fx.io, fx.tools, "nobody", "no", "no");
            defer fx.gpa.free(helper);
            var d = try fx.workRepo("ours", helper);
            defer d.close(fx.io);
            var repo = try repo_mod.Repository.open(fx.gpa, fx.io, d, .{});
            defer repo.deinit(fx.io);
            const server = try lfsapi.Server.open(fx.gpa, fx.io, &repo, "origin", .{ .means = .{ .programs = fx.programs(), .network = &testlfs.network } });
            defer server.deinit(fx.io);
            try fx.server.addLock("a.bin", "anonymous");
            const cache_path = "lfs/cache/locks/refs/heads/main";
            const remote_bytes = "[{\"id\":\"old\",\"path\":\"old.bin\"}]\n";
            const verify_bytes = "{\"ours\":[{\"id\":\"old\",\"path\":\"old.bin\"}],\"theirs\":[]}\n";
            if (i >= 4) {
                try repo.commonDirectory().createDirPath(fx.io, cache_path);
                try repo.commonDirectory().writeFile(fx.io, .{ .sub_path = cache_path ++ "/remote", .data = remote_bytes });
                try repo.commonDirectory().writeFile(fx.io, .{ .sub_path = cache_path ++ "/verifiable", .data = verify_bytes });
            }
            if (verify) {
                if (i >= 4) {
                    try expect.failure(error.MalformedResponse, lfslocks.verify(std.testing.io, server, &repo, .{ .ref = "refs/heads/main" }));
                } else {
                    var result = try lfslocks.verify(std.testing.io, server, &repo, .{ .ref = "refs/heads/main" });
                    defer result.deinit();
                    try testing.expect(result.ours.len + result.theirs.len != 0);
                }
            } else {
                if (i >= 4) {
                    try expect.failure(error.MalformedResponse, lfslocks.list(std.testing.io, server, &repo, .{}, .{ .ref = "refs/heads/main" }));
                } else {
                    var result = try lfslocks.list(std.testing.io, server, &repo, .{}, .{ .ref = "refs/heads/main" });
                    defer result.deinit();
                    try testing.expect(result.locks.len != 0);
                }
            }
            const store: lfs.Store = .{ .base = .of(repo.commonDirectory()), .root = "lfs" };
            var cached = try lfslocks.Table.cached(fx.gpa, fx.io, &store, "refs/heads/main");
            defer cached.deinit();
            try expect.equal(i < 4, cached.find("a.bin") != null);
            if (i >= 4) {
                try testing.expect(cached.find("old.bin") != null);
                for ([_][2][]const u8{ .{ "remote", remote_bytes }, .{ "verifiable", verify_bytes } }) |file| {
                    const path = try fx.gpa.print("{s}/{s}", .{ cache_path, file[0] });
                    defer fx.gpa.free(path);
                    const actual = try repo.commonDirectory().readFileAlloc(fx.io, path, fx.gpa, .limited(1024));
                    defer fx.gpa.free(actual);
                    try testing.expectEqualStrings(file[1], actual);
                }
            }

            try expect.equal(cursors.len, fx.server.lock_page);
        }
    }
}

test "a listing ends after a hundred pages running that bring no lock, and past max_message_bytes over HTTP" {
    const gpa = testing.allocator;
    const io = testing.io;
    // One lock, on every page; each cursor new.
    var names: [150][3]u8 = undefined;
    var cursors: [names.len]?[]const u8 = undefined;
    for (&names, &cursors, 0..) |*name, *cursor, i| cursor.* = std.mem.print(name, "{d:0>3}", .{i}) catch unreachable;
    for ([_]bool{ false, true }) |verify| {
        const fx = try Fixture.init(gpa, io, .{ .lock_cursors = &cursors });
        defer fx.deinit();
        const helper = try testlfs.credentialHelper(gpa, io, fx.tools, "nobody", "no", "no");
        defer gpa.free(helper);
        var d = try fx.workRepo("ours", helper);
        defer d.close(io);
        var repo = try repo_mod.Repository.open(gpa, io, d, .{});
        defer repo.deinit(io);
        const server = try lfsapi.Server.open(gpa, io, &repo, "origin", .{ .means = .{ .programs = fx.programs(), .network = &testlfs.network } });
        defer server.deinit(io);
        try fx.server.addLock("a.bin", "anonymous");
        const Asked = struct { most: aegis.units.Bytes(u64), failure: anyerror, pages: usize };
        for ([_]Asked{
            .{ .most = .literal("1MiB"), .failure = error.MalformedResponse, .pages = 101 },
            .{ .most = .fromRaw(1), .failure = error.MessageTooLarge, .pages = 1 },
        }) |asked| {
            fx.server.lock_page = 0;
            const options: lfslocks.Options = .{ .ref = "refs/heads/main", .max_message_bytes = asked.most };
            if (verify) {
                try testing.expectError(asked.failure, lfslocks.verify(io, server, &repo, options));
            } else try testing.expectError(asked.failure, lfslocks.list(io, server, &repo, .{}, options));
            try testing.expectEqual(asked.pages, fx.server.lock_page);
        }
    }
}

test "a cancel that lands in a native hook's work is returned, not taken for the hook's answer" {
    const shakedown = @import("shakedown");
    const testing_io = @import("../testing/io.zig");
    const lfshooks = @import("hooks.zig");
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var made = try repo_mod.Repository.create(gpa, testing.io, tmp.dir, .{ .default_branch = "main" });
    made.deinit(testing.io);
    var environ: std.process.Environ.Map = .init(gpa);
    defer environ.deinit();
    const Merge = struct {
        dir: Io.Dir,
        repo: repo_mod.Repository = undefined,
        environ: *const std.process.Environ.Map,
        // A repository opened afresh for each run, so each run asks
        // what the first did.
        pub fn setUp(m: *@This(), _: *shakedown.FaultIo) !void {
            m.repo = try repo_mod.Repository.open(testing.allocator, testing.io, m.dir, .{});
        }
        pub fn run(m: *@This(), io: Io) !void {
            var native: lfshooks.Native = .{ .gpa = testing.allocator, .repo = &m.repo };
            _ = try native.lfsHooks().run(io, "post-merge", .{ .args = &.{}, .input = "", .environ = m.environ });
        }
        // Returned, never only put back: the hook's caller has an error
        // to return it with.
        pub fn check(_: *@This(), _: Io, result: anyerror!void, injected: ?shakedown.Injected) !void {
            const at = injected orelse return result;
            if (at.fault == .cancel) try expect.failure(error.Canceled, result);
        }
        pub fn tearDown(m: *@This()) void {
            m.repo.deinit(testing.io);
        }
    };
    var merge: Merge = .{ .dir = tmp.dir, .environ = &environ };
    try testing_io.everyCancel(gpa, testing.io, &merge);
}

test "the write bits of named files are set without reading the index" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var made = try repo_mod.Repository.create(gpa, io, tmp.dir, .{ .default_branch = "main" });
    made.deinit(io);
    try tmp.dir.writeFile(io, .{ .sub_path = ".gitattributes", .data = lockable_attributes });
    // Read from the working tree, where git-lfs looks before the index.
    try tmp.dir.writeFile(io, .{ .sub_path = ".lfsconfig", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "x.bin", .data = "x\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = ".git/index", .data = "no index at all" });
    var environ: std.process.Environ.Map = .init(gpa);
    defer environ.deinit();
    var repo = try repo_mod.Repository.open(gpa, io, tmp.dir, .{ .discover = false });
    defer repo.deinit(io);
    const fixed = try lfslocks.fixWriteFlags(gpa, io, &repo, .{ .paths = &.{ "x.bin", ".gitattributes" }, .environ = &environ });
    try expect.equal(@as(u32, 1), fixed.read_only);
    try testing.expect(!try writable(io, tmp.dir, "x.bin"));
    try testing.expect(try writable(io, tmp.dir, ".gitattributes"));
}

test "the write bits of a file behind a symbolic link are not the working tree's to change" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "tree", .default_dir);
    try tmp.dir.createDir(io, "elsewhere", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "elsewhere/x.bin", .data = "x\n" });
    var tree = try tmp.dir.openDir(io, "tree", .{});
    defer tree.close(io);
    var made = try repo_mod.Repository.create(gpa, io, tree, .{ .default_branch = "main" });
    made.deinit(io);
    try tree.writeFile(io, .{ .sub_path = ".gitattributes", .data = lockable_attributes });
    tree.symLink(io, "../elsewhere", "assets", .{ .is_directory = true }) catch |err| switch (err) {
        // Windows gives links to those who may make them.
        error.AccessDenied, error.PermissionDenied => return error.SkipZigTest,
        else => |e| return e,
    };
    var environ: std.process.Environ.Map = .init(gpa);
    defer environ.deinit();
    var repo = try repo_mod.Repository.open(gpa, io, tree, .{ .discover = false });
    defer repo.deinit(io);
    const fixed = try lfslocks.fixWriteFlags(gpa, io, &repo, .{ .paths = &.{"assets/x.bin"}, .environ = &environ });
    try expect.equal(@as(u32, 0), fixed.read_only);
    try testing.expect(try writable(io, tmp.dir, "elsewhere/x.bin"));
}

test "a lock is held whatever branch is checked out, until it is given back from any" {
    const gpa = testing.allocator;
    const io = testing.io;
    const hooks = core.hooks;
    const lfshooks = @import("hooks.zig");
    var pair = try Pair.init(gpa, io);
    defer pair.deinit();
    const fx = pair.fx;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // A branch where both lockable files are others than main's.
    try fx.gitIn(pair.ours, &.{ "checkout", "-q", "-b", "topic" });
    for ([_][]const u8{ "x.bin", "y.bin" }) |name| {
        try pair.ours.deleteFile(io, name);
        try pair.ours.writeFile(io, .{ .sub_path = name, .data = "topic's\n" });
    }
    try fx.gitIn(pair.ours, &.{ "-c", "core.hooksPath=/nonexistent", "commit", "-q", "-am", "topic" });
    try fx.gitIn(pair.ours, &.{ "checkout", "-q", "main" });

    // `split` says whether the server's split was asked for on main first,
    // which is where the lock is then kept.
    for ([_]bool{ false, true }) |split| {
        var repo = try repo_mod.Repository.open(gpa, io, pair.ours, .{});
        defer repo.deinit(io);
        try repo.commonDirectory().deleteTree(io, "lfs/cache/locks");
        const server = try pair.open(&repo);
        defer server.deinit(io);
        if (split) {
            var verified = try lfslocks.verify(io, server, &repo, .{});
            verified.deinit();
        }
        const taken = try lfslocks.lock(arena, io, server, &repo, .{ .path = "x.bin", .request = .{} });

        const main = (try repo.head(io)).?;
        defer gpa.free(main.name);
        try fx.gitIn(pair.ours, &.{ "-c", "core.hooksPath=/nonexistent", "checkout", "-q", "topic" });
        const topic = (try repo.head(io)).?;
        defer gpa.free(topic.name);
        try testing.expectEqualStrings("refs/heads/topic", topic.name);
        var native: lfshooks.Native = .{ .gpa = gpa, .repo = &repo };
        const old = try gpa.print("{f}", .{main.oid});
        defer gpa.free(old);
        const new = try gpa.print("{f}", .{topic.oid});
        defer gpa.free(new);
        const after: hooks.LfsHooks.Handed = .{ .args = &.{ old, new, "1" }, .input = "", .environ = &fx.env };
        try testing.expect(try native.lfsHooks().run(io, "post-checkout", after));
        try testing.expectEqual(@as(?[]const u8, null), native.failure);
        try testing.expect(try writable(io, pair.ours, "x.bin"));
        try testing.expect(!try writable(io, pair.ours, "y.bin"));

        // Given back on this branch, it is held on neither.
        _ = try lfslocks.unlock(arena, io, server, &repo, .{ .id = taken.locked.id, .request = .{} });
        try testing.expect(!try writable(io, pair.ours, "x.bin"));
        const store: lfs.Store = .{ .base = .of(repo.commonDirectory()), .root = "lfs" };
        var table = try lfslocks.Table.cached(gpa, io, &store, "refs/heads/main");
        defer table.deinit();
        try testing.expect(table.find("x.bin") == null);
        try fx.gitIn(pair.ours, &.{ "-c", "core.hooksPath=/nonexistent", "checkout", "-q", "main" });
        const back: hooks.LfsHooks.Handed = .{ .args = &.{ new, old, "1" }, .input = "", .environ = &fx.env };
        try testing.expect(try native.lfsHooks().run(io, "post-checkout", back));
        try testing.expect(!try writable(io, pair.ours, "x.bin"));
    }
}

test "taking a lock leaves what is cached of other people's, and is no listing by itself" {
    const gpa = testing.allocator;
    const io = testing.io;
    var pair = try Pair.init(gpa, io);
    defer pair.deinit();
    const fx = pair.fx;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try fx.server.addLock("y.bin", "bob");
    var repo = try repo_mod.Repository.open(gpa, io, pair.ours, .{});
    defer repo.deinit(io);
    const server = try pair.open(&repo);
    defer server.deinit(io);
    const store: lfs.Store = .{ .base = .of(repo.commonDirectory()), .root = "lfs" };
    const cache_path = "lfs/cache/locks/refs/heads/main";

    // Nothing was asked: the lock is known, and no file says the server
    // has only it.
    _ = try lfslocks.lock(arena, io, server, &repo, .{ .path = "x.bin", .request = .{} });
    for ([_][]const u8{ "/remote", "/verifiable" }) |name| {
        const path = try arena.print("{s}{s}", .{ cache_path, name });
        try expect.failure(error.FileNotFound, repo.commonDirectory().access(io, path, .{}));
    }
    {
        var table = try lfslocks.Table.cached(gpa, io, &store, "refs/heads/main");
        defer table.deinit();
        try expect.equal(@as(?bool, true), table.find("x.bin").?.ours);
        try testing.expect(table.find("y.bin") == null);
    }
    _ = try lfslocks.unlockPath(arena, io, server, &repo, .{ .path = "x.bin", .request = .{} });

    // A listing, then a lock: bob's is still there, whose it is unsaid.
    var all = try lfslocks.list(io, server, &repo, .{}, .{});
    all.deinit();
    _ = try lfslocks.lock(arena, io, server, &repo, .{ .path = "x.bin", .request = .{} });
    {
        var table = try lfslocks.Table.cached(gpa, io, &store, "refs/heads/main");
        defer table.deinit();
        try testing.expectEqualStrings("bob", table.find("y.bin").?.owner.?);
        try expect.equal(@as(?bool, null), table.find("y.bin").?.ours);
        try expect.equal(@as(?bool, true), table.find("x.bin").?.ours);
    }
    // git-lfs shows offline what it shows when it asks.
    {
        const cached = try fx.gitOut(pair.ours, &.{ "lfs", "locks", "--cached" });
        defer gpa.free(cached);
        const live = try fx.gitOut(pair.ours, &.{ "lfs", "locks" });
        defer gpa.free(live);
        try testing.expectEqualStrings(live, cached);
    }

    // The split says whose each is, and takes the lock over.
    var split = try lfslocks.verify(io, server, &repo, .{});
    split.deinit();
    try expect.failure(error.FileNotFound, repo.commonDirectory().access(io, cache_path ++ "/taken", .{}));
    var table = try lfslocks.Table.cached(gpa, io, &store, "refs/heads/main");
    defer table.deinit();
    try expect.equal(@as(?bool, false), table.find("y.bin").?.ours);
    try expect.equal(@as(?bool, true), table.find("x.bin").?.ours);
}

test "a lock names the branch the current one pushes to, as git-lfs names it" {
    const gpa = testing.allocator;
    const io = testing.io;
    var pair = try Pair.init(gpa, io);
    defer pair.deinit();
    const fx = pair.fx;
    try fx.gitIn(pair.ours, &.{ "remote", "add", "other", "https://example.invalid/other.git" });
    try fx.gitIn(pair.ours, &.{ "checkout", "-q", "-b", "work", "origin/main" });
    const Case = struct { settings: []const [2][]const u8, ref: []const u8 };
    const cases = [_]Case{
        .{ .settings = &.{}, .ref = "refs/heads/main" },
        .{ .settings = &.{.{ "push.default", "upstream" }}, .ref = "refs/heads/main" },
        .{ .settings = &.{.{ "push.default", "current" }}, .ref = "refs/heads/work" },
        // Under simple only the branch's own remote has a branch it tracks.
        .{ .settings = &.{ .{ "push.default", "simple" }, .{ "branch.work.remote", "other" } }, .ref = "refs/heads/work" },
        .{ .settings = &.{.{ "push.default", "tracking" }}, .ref = "refs/heads/main" },
    };
    const caches = "lfs/cache/locks";
    for (cases) |case| {
        for (case.settings) |setting| try fx.gitIn(pair.ours, &.{ "config", setting[0], setting[1] });
        const cached = try gpa.print("{s}/{s}/remote", .{ caches, case.ref });
        defer gpa.free(cached);
        var repo = try repo_mod.Repository.open(gpa, io, pair.ours, .{});
        defer repo.deinit(io);
        const common = repo.commonDirectory();
        // Each keeps its listing under the ref it named.
        try common.deleteTree(io, caches);
        try fx.gitIn(pair.ours, &.{ "lfs", "locks", "--remote", "origin" });
        try common.access(io, cached, .{});
        try common.deleteTree(io, caches);
        const server = try pair.open(&repo);
        defer server.deinit(io);
        var listed = try lfslocks.list(io, server, &repo, .{}, .{});
        listed.deinit();
        try common.access(io, cached, .{});
    }
    try fx.gitIn(pair.ours, &.{ "checkout", "-q", "--detach" });
    var repo = try repo_mod.Repository.open(gpa, io, pair.ours, .{});
    defer repo.deinit(io);
    const server = try pair.open(&repo);
    defer server.deinit(io);
    var listed = try lfslocks.list(io, server, &repo, .{}, .{});
    listed.deinit();
    try repo.commonDirectory().access(io, caches ++ "/HEAD/remote", .{});
}

test "a lock taken while another writer has the cache is kept beside that writer's" {
    const gpa = testing.allocator;
    const io = testing.io;
    var pair = try Pair.init(gpa, io);
    defer pair.deinit();
    const fx = pair.fx;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var repo = try repo_mod.Repository.open(gpa, io, pair.ours, .{});
    defer repo.deinit(io);
    const server = try pair.open(&repo);
    defer server.deinit(io);
    const common = repo.commonDirectory();

    // Another process has taken y.bin and is about to say so.
    try common.createDirPath(io, "lfs/cache/locks/refs/heads/main");
    var other = try fs.LockFile.open(gpa, io, common, .{ .sub_path = "lfs/cache/locks", .buffer = &.{} }, .{ .sync = .none });
    var other_held = true;
    defer if (other_held) other.deinit(io);
    const Taking = struct {
        fn run(a: Allocator, task_io: Io, s: *lfsapi.Server, r: *repo_mod.Repository) lfslocks.Error!lfslocks.Acquired {
            return lfslocks.lock(a, task_io, s, r, .{ .path = "x.bin" });
        }
    };
    var taking = try io.concurrent(Taking.run, .{ arena, io, server, &repo });
    var awaited = false;
    defer if (!awaited) {
        if (taking.cancel(io)) |_| {} else |_| {}
    };
    // Once the server has given x.bin the cache is all that is left to do.
    for (0..2000) |_| {
        const listing = try fx.server.lockListing(gpa);
        defer gpa.free(listing);
        if (std.mem.find(u8, listing, "x.bin ada\n") != null) break;
        try io.sleep(.fromMilliseconds(5), .awake);
    } else return error.TestUnexpectedResult;
    try io.sleep(.fromMilliseconds(50), .awake);
    try common.writeFile(io, .{
        .sub_path = "lfs/cache/locks/refs/heads/main/taken",
        .data = "[{\"id\":\"y\",\"path\":\"y.bin\",\"locked_at\":\"2026-09-24T10:00:00Z\"}]\n",
    });
    other.deinit(io);
    other_held = false;
    const taken = taking.await(io);
    awaited = true;
    try testing.expect((try taken) == .locked);

    var table = try lfslocks.Table.cached(gpa, io, server.store(), "refs/heads/main");
    defer table.deinit();
    try testing.expect(table.find("x.bin") != null);
    try testing.expect(table.find("y.bin") != null);
}
