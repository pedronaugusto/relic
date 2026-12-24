//! `core.sharedRepository` against git's: the same operations in two
//! repositories with the same setting, and the permissions of what each
//! wrote compared kind by kind — loose objects and their directories,
//! packs and their indexes, the commit-graph, refs, logs and their
//! directories, `packed-refs`, the index and the configuration.

const std = @import("std");
const expect = @import("shakedown").expect;
const Allocator = std.mem.Allocator;
const Io = std.Io;

const relic = @import("../relic.zig");
/// relic_lfs's root.
const relic_lfs = @import("../lfs.zig");
const testgit = @import("git.zig");
const platstat = @import("../fs/stat.zig");

const Repository = relic.repo.Repository;

const who: relic.object.Signature = .{ .name = "Fixture", .email = "fixture@example.com", .when_secs = testgit.fixture_date, .offset_minutes = 0 };

/// What kind of thing a path under `.git` is, for comparing permissions.
fn kindOf(path: []const u8) ?[]const u8 {
    const kinds = [_]struct { []const u8, []const u8 }{
        .{ "objects/pack/", "pack file" },
        .{ "objects/info/commit-graph", "commit-graph" },
        .{ "refs/heads/", "ref" },
        .{ "logs/refs/heads/", "log" },
    };
    if (std.mem.eql(u8, path, "index")) return "index";
    if (std.mem.eql(u8, path, "config")) return "config";
    if (std.mem.eql(u8, path, "packed-refs")) return "packed-refs";
    if (std.mem.eql(u8, path, "logs/HEAD")) return "log";
    if (path.len == "objects/xx/".len + 38 and std.mem.startsWith(u8, path, "objects/") and path[10] == '/') return "loose object";
    for (kinds) |k| if (std.mem.startsWith(u8, path, k[0])) return k[1];
    return null;
}

fn dirKindOf(path: []const u8) ?[]const u8 {
    if (path.len == "objects/xx".len and std.mem.startsWith(u8, path, "objects/")) return "fan-out directory";
    if (std.mem.eql(u8, path, "objects/pack")) return "pack directory";
    if (std.mem.startsWith(u8, path, "refs/heads/")) return "ref directory";
    if (std.mem.startsWith(u8, path, "logs/refs")) return "log directory";
    return null;
}

/// Every kind found under `dir`, with the permission bits each has.
fn modes(gpa: Allocator, io: Io, dir: Io.Dir) !std.array_hash_map.String(std.ArrayList(u32)) {
    var out: std.array_hash_map.String(std.ArrayList(u32)) = .empty;
    var walker = try dir.walk(gpa);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        const path = try gpa.dupe(u8, entry.path);
        defer gpa.free(path);
        std.mem.replaceScalar(u8, path, '\\', '/');
        const kind = if (entry.kind == .directory) dirKindOf(path) else kindOf(path);
        const k = kind orelse continue;
        const found = switch (platstat.full(io, dir, entry.path)) {
            .found => |f| f,
            else => continue,
        };
        const gop = try out.getOrPut(gpa, k);
        if (!gop.found_existing) gop.value_ptr.* = .empty;
        const mode = found.mode & 0o7777;
        for (gop.value_ptr.items) |m| {
            if (m == mode) break;
        } else try gop.value_ptr.append(gpa, mode);
    }
    return out;
}

fn freeModes(gpa: Allocator, m: *std.array_hash_map.String(std.ArrayList(u32))) void {
    for (m.values()) |*list| list.deinit(gpa);
    m.deinit(gpa);
}

/// git's side: a commit, a branch, refs packed and one loose again, a
/// repack, a loose object, a configuration edit and a commit-graph.
fn byGit(io: Io, git: *testgit.Repo) !void {
    try git.writeFile(io, "a.txt", "a\n");
    try git.writeFile(io, "dir/b.txt", "b\n");
    try git.exec(io, &.{ "add", "-A" });
    try git.exec(io, &.{ "commit", "-q", "-m", "first" });
    try git.exec(io, &.{ "update-ref", "-m", "branch", "refs/heads/topic/one", "HEAD" });
    try git.exec(io, &.{ "pack-refs", "--all" });
    try git.exec(io, &.{ "update-ref", "-m", "loose", "refs/heads/loose", "HEAD" });
    try git.exec(io, &.{ "repack", "-a", "-d", "-q" });
    try git.exec(io, &.{ "hash-object", "-w", "--stdin" });
    try git.exec(io, &.{ "config", "fixture.value", "set" });
    try git.exec(io, &.{ "commit-graph", "write", "--reachable" });
}

/// The same through relic.
fn byRelic(gpa: Allocator, io: Io, git: *testgit.Repo) !void {
    try git.writeFile(io, "a.txt", "a\n");
    try git.writeFile(io, "dir/b.txt", "b\n");
    var repo = try Repository.open(gpa, io, git.dir, .{});
    defer repo.deinit(io);
    var locked_index = try repo.lockIndex(io);
    defer locked_index.deinit(io);
    const index = &locked_index.index;
    var state = try repo.loadWorktree(io, .{ .filters = .none });
    defer state.deinit(io);
    _ = try relic.worktree.engine.addAll(gpa, io, git.dir, .{ .index = index, .db = repo.objectDatabase() }, .{ .rules = state.rules(), .programs = null });
    const tree = try relic.worktree.engine.writeTree(gpa, io, index, repo.objectDatabase());
    try locked_index.commit(io);
    const commit = try repo.writeCommit(io, .{ .tree = tree, .author = who, .committer = who, .message = "first\n" }, .{});
    {
        var tx = repo.beginRefs(null);
        defer tx.deinit(io);
        try tx.update("refs/heads/main", .{ .direct = commit }, .any);
        try tx.commit(io, .{ .who = who, .message = "commit (initial): first" });
    }
    {
        var tx = repo.beginRefs(null);
        defer tx.deinit(io);
        try tx.update("refs/heads/topic/one", .{ .direct = commit }, .must_not_exist);
        try tx.commit(io, .{ .who = who, .message = "branch" });
    }
    const store = repo.refStore();
    try store.writePacked(io, &.{
        .{ .name = "refs/heads/main", .oid = commit, .peeled = null },
        .{ .name = "refs/heads/topic/one", .oid = commit, .peeled = null },
    });
    try repo.gitDirectory().deleteFile(io, "refs/heads/main");
    try repo.gitDirectory().deleteFile(io, "refs/heads/topic/one");
    {
        var tx = repo.beginRefs(null);
        defer tx.deinit(io);
        try tx.update("refs/heads/loose", .{ .direct = commit }, .must_not_exist);
        try tx.commit(io, .{ .who = who, .message = "loose" });
    }
    _ = try repo.objectDatabase().repack(io, .{ .remove_packs = true });
    _ = try repo.objectDatabase().write(io, .blob, "");
    _ = try repo.writeConfig(io, .local, &.{.{ .set = .{ .name = "fixture.value", .value = "set" } }}, .{});
    _ = try relic.maintenance.writeCommitGraph(gpa, io, repo.objectDatabase(), &.{commit}, .{});
}

test "core.sharedRepository gives what is written git's permissions" {
    if (!std.Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    for ([_]?[]const u8{ null, "umask", "group", "true", "all", "0640", "0660", "0600", "0644" }) |setting| {
        var a = try testgit.Repo.init(gpa, io, &.{});
        defer a.deinit();
        var b = try testgit.Repo.init(gpa, io, &.{});
        defer b.deinit();
        if (setting) |value| {
            try a.exec(io, &.{ "config", "core.sharedRepository", value });
            try b.exec(io, &.{ "config", "core.sharedRepository", value });
        }
        try byGit(io, &a);
        try byRelic(gpa, io, &b);
        var a_git = try a.gitDir(io);
        defer a_git.close(io);
        var b_git = try b.gitDir(io);
        defer b_git.close(io);
        var theirs = try modes(gpa, io, a_git);
        defer freeModes(gpa, &theirs);
        var ours = try modes(gpa, io, b_git);
        defer freeModes(gpa, &ours);
        for (theirs.keys(), theirs.values()) |kind, git_modes| {
            const relic_modes = ours.get(kind) orelse {
                std.debug.print("{?s}: relic wrote no {s}\n", .{ setting, kind });
                return error.TestUnexpectedResult;
            };
            std.mem.sortUnstable(u32, git_modes.items, {}, std.sort.asc(u32));
            std.mem.sortUnstable(u32, relic_modes.items, {}, std.sort.asc(u32));
            expect.equalSlices(u32, git_modes.items, relic_modes.items) catch |err| {
                std.debug.print("{?s}: {s}: git {any} relic {any}\n", .{ setting, kind, git_modes.items, relic_modes.items });
                return err;
            };
        }
    }
}

test "a core.sharedRepository mode the owner cannot read and write refuses the repository" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    try git.exec(io, &.{ "config", "core.sharedRepository", "0440" });
    try expect.failure(error.InvalidSharedMode, Repository.open(gpa, io, git.dir, .{}));
    try expect.equal(relic.repo.fs.Shared{ .mode = 0o640 }, try relic.repo.fs.Shared.parse("0640"));
    try expect.equal(relic.repo.fs.Shared.group, try relic.repo.fs.Shared.parse("1"));
    try expect.equal(relic.repo.fs.Shared.everybody, try relic.repo.fs.Shared.parse("2"));
    try expect.equal(relic.repo.fs.Shared.umask, try relic.repo.fs.Shared.parse("false"));
    try expect.equal(relic.repo.fs.Shared{ .mode = 0o666 }, try relic.repo.fs.Shared.parse("0666"));
}

/// The permission bits of `path` under `dir`.
fn modeOf(io: Io, dir: Io.Dir, path: []const u8) !u32 {
    return switch (platstat.full(io, dir, path)) {
        .found => |f| f.mode & 0o7777,
        else => error.FileNotFound,
    };
}

test "core.sharedRepository reaches the shallow file, MERGE_RR, and LFS objects and their directories, as git's index and fan-out" {
    if (!std.Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    for ([_][]const u8{ "umask", "group", "all", "0640", "0660" }) |setting| {
        var r = try testgit.Repo.init(gpa, io, &.{});
        defer r.deinit();
        try r.exec(io, &.{ "config", "core.sharedRepository", setting });
        try r.exec(io, &.{ "config", "rerere.enabled", "true" });
        try r.writeFile(io, "a.txt", "a\n");
        try r.exec(io, &.{ "add", "a.txt" });
        try r.exec(io, &.{ "commit", "-q", "-m", "one" });
        var git_dir = try r.gitDir(io);
        defer git_dir.close(io);
        const file_mode = try modeOf(io, git_dir, "index");

        var repo = try Repository.open(gpa, io, r.dir, .{});
        defer repo.deinit(io);
        const head = (try repo.refStore().resolve(gpa, io, "HEAD")).?;
        defer gpa.free(head.name);
        // The fan-out directory git made for the commit, after the setting.
        var hex: [relic.hash.max_hex_len]u8 = undefined;
        var fan_out_buf: [16]u8 = undefined;
        const dir_mode = try modeOf(io, git_dir, try std.mem.print(&fan_out_buf, "objects/{s}", .{head.oid.hex(&hex)[0..2]}));
        try repo.objectDatabase().shallow.put(gpa, head.oid, {});
        try repo.writeShallow(io);
        try expect.equal(file_mode, try modeOf(io, git_dir, "shallow"));

        var locked = try repo.lockIndex(io);
        defer locked.deinit(io);
        var outcome = try relic.merge.rerere.run(gpa, io, &repo, &locked.index, .{ .grants = .none });
        outcome.deinit();
        try expect.equal(file_mode, try modeOf(io, git_dir, "MERGE_RR"));
        // `info`, made where there was none.
        try git_dir.deleteTree(io, "info");
        try relic.maintenance.updateServerInfo(gpa, io, &repo);
        try expect.equal(dir_mode, try modeOf(io, git_dir, "info"));

        var lfs = try relic_lfs.Lfs.load(gpa, &.{ .gpa = gpa, .config = repo.configuration() }, .{ .common_dir = .of(repo.commonDirectory()), .shared = repo.sharedPermissions() });
        defer lfs.deinit();
        var source: Io.Reader = .fixed("object\n");
        const pointer = try lfs.store.install(io, &source, null);
        var path_buf: [relic_lfs.Store.max_path]u8 = undefined;
        const object_path = try lfs.store.objectPath(&path_buf, &pointer.oid);
        try expect.equal(file_mode & 0o666, try modeOf(io, git_dir, object_path) & 0o666);
        try expect.equal(dir_mode, try modeOf(io, git_dir, std.Io.Dir.path.dirnamePosix(object_path).?));
    }
}

test "core.sharedRepository reaches the resolutions rerere records, as git's do" {
    if (!std.Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var source = try testgit.Repo.init(gpa, io, &.{});
    defer source.deinit();
    try source.writeFile(io, "f", "a\nbase\nc\n");
    try source.exec(io, &.{ "add", "-A" });
    try source.exec(io, &.{ "commit", "-q", "-m", "base" });
    try source.exec(io, &.{ "checkout", "-q", "-b", "side" });
    try source.writeFile(io, "f", "a\ntheirs\nc\n");
    try source.exec(io, &.{ "commit", "-q", "-am", "theirs" });
    try source.exec(io, &.{ "checkout", "-q", "main" });
    try source.writeFile(io, "f", "a\nours\nc\n");
    try source.exec(io, &.{ "commit", "-q", "-am", "ours" });
    for ([_][]const u8{ "umask", "group", "all", "0640", "0660" }) |setting| {
        var git = try testgit.Repo.copyOf(gpa, io, &source);
        defer git.deinit();
        var ours = try testgit.Repo.copyOf(gpa, io, &source);
        defer ours.deinit();
        for ([_]*testgit.Repo{ &git, &ours }) |r| {
            try r.exec(io, &.{ "config", "core.sharedRepository", setting });
            r.report_failures = false;
            try expect.failure(error.GitFailed, r.exec(io, &.{ "merge", "-q", "side" }));
            r.report_failures = true;
            try r.exec(io, &.{ "config", "rerere.enabled", "true" });
        }
        var repo = try Repository.open(gpa, io, ours.dir, .{});
        defer repo.deinit(io);
        for ([_]bool{ false, true }) |resolved| {
            if (resolved) for ([_]*testgit.Repo{ &git, &ours }) |r| try r.writeFile(io, "f", "a\nboth\nc\n");
            try git.exec(io, &.{"rerere"});
            var locked = try repo.lockIndex(io);
            defer locked.deinit(io);
            var outcome = try relic.merge.rerere.run(gpa, io, &repo, &locked.index, .{ .grants = .none });
            outcome.deinit();
        }
        var cache = try git.dir.openDir(io, ".git/rr-cache", .{ .iterate = true });
        defer cache.close(io);
        var our_cache = try ours.dir.openDir(io, ".git/rr-cache", .{});
        defer our_cache.close(io);
        try expect.equal(try modeOf(io, git.dir, ".git/rr-cache"), try modeOf(io, ours.dir, ".git/rr-cache"));
        var walker = try cache.walk(gpa);
        defer walker.deinit();
        // The conflict's directory, its preimage and its postimage.
        var seen: usize = 0;
        while (try walker.next(io)) |entry| : (seen += 1) try expect.equal(try modeOf(io, cache, entry.path), try modeOf(io, our_cache, entry.path));
        try expect.equal(3, seen);
    }
}
