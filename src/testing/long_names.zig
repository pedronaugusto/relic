//! Names of 256 bytes and more, which no file system here holds, where one
//! comes from outside: a ref's, a tree's, a setting's, an argument's. git
//! hears "File name too long" from the system and refuses or passes over;
//! relic does what git does, on Linux too, where std's `Dir.statFile` takes
//! such a name for the caller's bug (`testing/io.zig`'s `LongNames`).

const std = @import("std");
const builtin = @import("builtin");
const expect = @import("shakedown").expect;
const Io = std.Io;
const Allocator = std.mem.Allocator;

const testgit = @import("git.zig");
const testing_io = @import("io.zig");
const history = @import("history.zig");
const branch = @import("../commit/branch.zig");
const cache = @import("../wire/credential/cache.zig");
const mailmap = @import("../rev_walk/mailmap.zig");
const program = @import("../process/program.zig");
const rev_parse = @import("../repo/rev_parse.zig");
const worktree = @import("../checkout/checkout.zig");
const worktrees = @import("../checkout/worktrees.zig");
const Repository = @import("../repo/repo.zig").Repository;
const clone = @import("../transport/clone.zig");
const fetch = @import("../transport/fetch.zig");
const Means = @import("../transport/transport.zig").Means;
const Index = @import("../index/index.zig").Index;

const LongNames = testing_io.LongNames;
const long = testing_io.long_component;
const Pair = history.Pair;
const who = history.who;

fn topicScript(io: Io, repo: *testgit.Repo) anyerror!void {
    try repo.writeFile(io, "a", "a\n");
    try repo.exec(io, &.{ "add", "a" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "one" });
    try repo.exec(io, &.{ "branch", "topic" });
}

const operations = struct {
    fn set(gpa: Allocator, io: Io, repo: *Repository, name: []const u8) !void {
        const main = (try repo.refStore().resolve(gpa, io, "refs/heads/main")).?;
        defer gpa.free(main.name);
        var tx = repo.beginRefs(null);
        defer tx.deinit(io);
        try tx.update(name, .{ .direct = main.oid }, .any);
        try tx.commit(io, .{ .who = who, .message = "set" });
    }

    fn setLong(gpa: Allocator, io: Io, repo: *Repository) anyerror!void {
        try set(gpa, io, repo, "refs/heads/" ++ long);
    }

    fn setBelow(gpa: Allocator, io: Io, repo: *Repository) anyerror!void {
        try set(gpa, io, repo, "refs/heads/" ++ long ++ "/x");
    }

    fn rename(gpa: Allocator, io: Io, repo: *Repository) anyerror!void {
        _ = try branch.rename(gpa, io, repo, .{ .old = "topic", .new = long }, .{ .hooks = null, .who = who });
    }

    fn copy(gpa: Allocator, io: Io, repo: *Repository) anyerror!void {
        _ = try branch.copy(gpa, io, repo, .{ .old = "topic", .new = long }, .{ .hooks = null, .who = who });
    }
};

const Step = struct {
    git: []const []const u8,
    ours: *const fn (Allocator, Io, *Repository) anyerror!void,
};

test "a ref with a component too long for a file is refused where refs are files and kept in a reftable, as git's is, and no other ref moves" {
    try testgit.eachRefFormat(struct {
        fn inFormat(format: testgit.RefFormat) !void {
            const gpa = std.testing.allocator;
            const io = std.testing.io;
            for ([_]Step{
                .{ .git = &.{ "update-ref", "refs/heads/" ++ long, "main" }, .ours = operations.setLong },
                .{ .git = &.{ "update-ref", "refs/heads/" ++ long ++ "/x", "main" }, .ours = operations.setBelow },
                .{ .git = &.{ "branch", "-m", "topic", long }, .ours = operations.rename },
                .{ .git = &.{ "branch", "-c", "topic", long }, .ours = operations.copy },
            }) |step| {
                errdefer std.debug.print("at `git {s} {s}`\n", .{ step.git[0], step.git[1] });
                var pair: Pair = undefined;
                try Pair.init(gpa, io, &pair, format, topicScript);
                defer pair.deinit();
                var theirs = try pair.git.capture(io, step.git);
                defer theirs.deinit(gpa);
                try expect.equal(format == .reftable, theirs.code == 0);

                var layer: LongNames = .init(io, .{});
                {
                    var repo = try Repository.open(gpa, layer.io(), pair.ours.dir, .{});
                    defer repo.deinit(layer.io());
                    const result = step.ours(gpa, layer.io(), &repo);
                    if (theirs.code == 0) {
                        try result;
                    } else if (builtin.target.os.tag == .windows) {
                        try std.testing.expect(std.meta.isError(result));
                    } else try expect.failure(error.NameTooLong, result);
                    // Whether each name has a log, as `git reflog exists` says.
                    for ([_][]const u8{ "refs/heads/" ++ long, "refs/heads/" ++ long ++ "/x", "refs/heads/topic", "refs/heads/main" }) |name| {
                        var said = try pair.git.capture(io, &.{ "reflog", "exists", name });
                        defer said.deinit(gpa);
                        try expect.equal(said.code == 0, try repo.refStore().logExists(gpa, layer.io(), name));
                    }
                }
                try expect.equal(@as(usize, 0), layer.state.met);

                const list = [_][]const u8{ "for-each-ref", "--format=%(refname) %(objectname)" };
                const git_refs = try pair.git.run(io, &list);
                defer gpa.free(git_refs);
                const our_refs = try pair.ours.run(io, &list);
                defer gpa.free(our_refs);
                try std.testing.expectEqualStrings(git_refs, our_refs);
            }
        }
    }.inFormat);
}

/// The entries of a working tree but `.git`, sorted.
fn listing(arena: Allocator, io: Io, dir: Io.Dir) ![]const []const u8 {
    var names: std.ArrayList([]const u8) = .empty;
    var it = dir.iterate();
    while (try it.next(io)) |entry| if (!std.mem.eql(u8, entry.name, ".git")) try names.append(arena, try arena.dupe(u8, entry.name));
    std.mem.sort([]const u8, names.items, {}, struct {
        fn before(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.lessThan(u8, x, y);
        }
    }.before);
    return names.items;
}

test "a switch to a tree with an entry too long for a file is refused and touches nothing, as git's is" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    for ([_][]const u8{ long, long ++ "/x" }) |path| {
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var git = try testgit.Repo.init(gpa, io, &.{});
        defer git.deinit();
        try topicScript(io, &git);
        const blob = try git.line(io, &.{ "rev-parse", "HEAD:a" });
        defer gpa.free(blob);
        // Beside it one entry that could be written, before it in the index.
        for ([_][]const u8{ "b", path }) |name| try git.exec(io, &.{ "update-index", "--add", "--cacheinfo", try arena.print("100644,{s},{s}", .{ blob, name }) });
        const tree = try git.line(io, &.{"write-tree"});
        defer gpa.free(tree);
        const commit = try git.line(io, &.{ "commit-tree", tree, "-p", "HEAD", "-m", "long" });
        defer gpa.free(commit);
        try git.exec(io, &.{ "branch", "long", commit });
        try git.exec(io, &.{ "read-tree", "HEAD" });
        try git.exec(io, &.{ "update-index", "--refresh" });
        var ours = try testgit.Repo.copyOf(gpa, io, &git);
        defer ours.deinit();

        var theirs = try git.capture(io, &.{ "checkout", "-q", "long" });
        defer theirs.deinit(gpa);
        try std.testing.expect(theirs.code != 0);

        var layer: LongNames = .init(io, .{});
        {
            const long_io = layer.io();
            var repo = try Repository.open(gpa, long_io, ours.dir, .{});
            defer repo.deinit(long_io);
            var locked = try repo.lockIndex(long_io);
            defer locked.deinit(long_io);
            const from = try rev_parse.resolve(gpa, long_io, repo.revisionSource(), "HEAD^{tree}", .{});
            const to = try rev_parse.resolve(gpa, long_io, repo.revisionSource(), "long^{tree}", .{});
            var state = try repo.loadWorktree(long_io, .{ .filters = .none });
            defer state.deinit(long_io);
            const result = worktree.checkout(gpa, long_io, ours.dir, .{ .index = &locked.index, .db = repo.objectDatabase(), .tree = to, .mode = .{ .switch_from = from } }, .{ .rules = state.rules(), .programs = null });
            if (builtin.target.os.tag == .windows) try std.testing.expect(std.meta.isError(result)) else try expect.failure(error.NameTooLong, result);
        }
        try expect.equal(@as(usize, 0), layer.state.met);
        try std.testing.expectEqualDeep(try listing(arena, io, git.dir), try listing(arena, io, ours.dir));
        const status = [_][]const u8{ "status", "--porcelain", "--branch" };
        const git_status = try git.run(io, &status);
        defer gpa.free(git_status);
        const our_status = try ours.run(io, &status);
        defer gpa.free(our_status);
        try std.testing.expectEqualStrings(git_status, our_status);
    }
}

test "a mailmap, a program on PATH and a home with a name too long for a file are ones that are not there" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var layer: LongNames = .init(std.testing.io, .{});
    const io = layer.io();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const base = try tmp.dir.realPathFileAlloc(std.testing.io, ".", arena);

    for ([_]bool{ false, true }) |follow| {
        var m: mailmap.Mailmap = .init(gpa);
        defer m.deinit();
        try m.addFileAt(io, tmp.dir, long, .{ .follow_symlinks = follow });
        try m.addFileAt(io, tmp.dir, long ++ "/x", .{ .follow_symlinks = follow });
        try std.testing.expect(m.lookup("n", "a@x") == null);
    }

    try std.testing.expect(try program.lookupOnPath(gpa, io, base, long) == null);
    try std.testing.expect(try program.lookupOnPath(gpa, io, try Io.Dir.path.join(arena, &.{ base, long }), "git") == null);

    var environ: std.process.Environ.Map = .init(gpa);
    defer environ.deinit();
    const home = try Io.Dir.path.join(arena, &.{ base, long });
    try environ.put("HOME", home);
    const socket = (try cache.defaultSocket(arena, io, &environ)).?;
    try std.testing.expect(std.mem.endsWith(u8, socket, ".cache/git/credential/socket"));
    try expect.equal(@as(usize, 0), layer.state.met);
}

fn refsIn(arena: Allocator, io: Io, repo: *testgit.Repo, sub: []const u8) ![]const u8 {
    const said = try repo.run(io, &.{ "-C", sub, "for-each-ref", "--format=%(refname)" });
    defer std.testing.allocator.free(said);
    return arena.dupe(u8, said);
}

/// What stands in a repository that took a source offering `main` and
/// `offered`, or the error it stopped with.
fn tookWith(arena: Allocator, io: Io, how: enum { clone, fetch }, offered: []const u8) ![]const u8 {
    const gpa = std.testing.allocator;
    var src = try testgit.Repo.init(gpa, io, &.{});
    defer src.deinit();
    try topicScript(io, &src);
    try src.exec(io, &.{ "bundle", "create", "-q", "plain.bundle", "HEAD", "main" });
    const plain = try src.dir.readFileAlloc(io, "plain.bundle", arena, .limited(1 << 20));
    // The header is lines up to an empty one; the name goes in as its last.
    const end = std.mem.find(u8, plain, "\n\n").? + 1;
    const oid = plain[std.mem.findScalar(u8, plain, '\n').? + 1 ..][0..40];
    try src.dir.writeFile(io, .{ .sub_path = "source.bundle", .data = try std.mem.concat(arena, u8, &.{ plain[0..end], oid, " ", offered, "\n", plain[end..] }) });
    const path = try src.dir.realPathFileAlloc(io, "source.bundle", arena);
    const means: Means = .{ .programs = .{ .environ = src.environMap() }, .network = null };
    var into = try testgit.Repo.init(gpa, io, &.{});
    defer into.deinit();
    switch (how) {
        .clone => {
            try into.dir.createDirPath(io, "taken");
            var dir = try into.dir.openDir(io, "taken", .{});
            defer dir.close(io);
            var cloned = clone.clone(gpa, io, path, dir, .{ .hooks = null, .who = who, .means = means }) catch |err| return @errorName(err);
            cloned.deinit(io);
            return refsIn(arena, io, &into, "taken");
        },
        .fetch => {
            var repo = try Repository.open(gpa, io, into.dir, .{});
            defer repo.deinit(io);
            var outcome = fetch.fetch(gpa, io, &repo, path, .{ .hooks = null, .who = who, .means = means, .refspecs = &.{"+refs/heads/*:refs/remotes/o/*"} }) catch |err| return @errorName(err);
            outcome.deinit();
            return refsIn(arena, io, &into, ".");
        },
    }
}

test "a ref a source offers with a name longer than a path is taken as one with a bad name is on Windows" {
    const io = std.testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_]@typeInfo(@TypeOf(tookWith)).@"fn".param_types[2].?{ .clone, .fetch }) |how| {
        const bad = try tookWith(arena, io, how, "refs/heads/a..b");
        const longer = try tookWith(arena, io, how, "refs/heads/" ++ @as([40_000]u8, @splat('a')));
        if (builtin.target.os.tag == .windows) try std.testing.expectEqualStrings(bad, longer);
    }
}

test "a tree's path longer than a path is, and a link's target longer than a link's, are not written, and an index with such a path opens as git's does, its file not read on Windows" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const windows = builtin.target.os.tag == .windows;
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    try topicScript(io, &git);
    var repo = try Repository.open(gpa, io, git.dir, .{});
    defer repo.deinit(io);
    const db = repo.objectDatabase();
    const name: [40_000]u8 = @splat('a');
    const target: [5000]u8 = @splat('t');
    const blob = try db.write(io, .blob, &target);
    const from = try rev_parse.resolve(gpa, io, repo.revisionSource(), "HEAD^{tree}", .{});
    var state = try repo.loadWorktree(io, .{ .filters = .none });
    defer state.deinit(io);
    var rules = state.rules();
    rules.symlinks = true;
    const entries = struct {
        fn tree(database: anytype, on: Io, comptime head: []const u8, oid: @TypeOf(blob)) !@TypeOf(blob) {
            var bytes: [head.len + 1 + 20]u8 = undefined;
            bytes[0..head.len].* = head[0..head.len].*;
            bytes[head.len] = 0;
            @memcpy(bytes[head.len + 1 ..], oid.raw());
            return database.write(on, .tree, &bytes);
        }
    };
    var locked = try repo.lockIndex(io);
    defer locked.deinit(io);
    const wide = try entries.tree(db, io, "100644 " ++ name, blob);
    const result = worktree.checkout(gpa, io, git.dir, .{ .index = &locked.index, .db = db, .tree = wide, .mode = .{ .switch_from = from } }, .{ .rules = rules, .programs = null });
    try expect.failure(if (windows) error.UnsafePath else error.NameTooLong, result);
    const linked = try entries.tree(db, io, "120000 link", blob);
    const done = try worktree.checkout(gpa, io, git.dir, .{ .index = &locked.index, .db = db, .tree = linked, .mode = .{ .switch_from = from } }, .{ .rules = rules, .programs = null });
    // As where the disk makes no links: a file that holds the target.
    try expect.equal(@as(u32, 1), done.symlinks_as_files);
    const held = try git.dir.readFileAlloc(io, "link", gpa, .limited(1 << 20));
    defer gpa.free(held);
    try std.testing.expectEqualStrings(&target, held);

    // One entry of version 2: the stat, the mode and the object, then a
    // length that says "longer than this field", the path, the padding and
    // the trailer `index.skipHash` writes.
    var file: std.ArrayList(u8) = .empty;
    defer file.deinit(gpa);
    try file.appendSlice(gpa, "DIRC\x00\x00\x00\x02\x00\x00\x00\x01");
    try file.appendNTimes(gpa, 0, 24);
    try file.appendSlice(gpa, "\x00\x00\x81\xa4");
    try file.appendNTimes(gpa, 0, 12);
    try file.appendSlice(gpa, blob.raw());
    try file.appendSlice(gpa, "\x0f\xff" ++ name);
    try file.appendNTimes(gpa, 0, 8 - (62 + name.len) % 8);
    try file.appendNTimes(gpa, 0, 20);
    var read = try Index.parse(gpa, .sha1, file.items);
    defer read.deinit();
    const path = read.entries.items[0].path;
    try std.testing.expectEqualStrings(&name, path);
    if (windows) try expect.failure(error.UnsafePath, worktree.readable(path, .{})) else _ = try worktree.readable(path, .{});
}

test "a file or a setting of a repository that names a path longer than one is, is refused, and a worktree there is gone" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const name: [40_000]u8 = @splat('a');
    const absolute = (if (builtin.target.os.tag == .windows) "C:/" else "/") ++ name;
    for ([_]struct { file: []const u8, text: []const u8 }{
        .{ .file = ".git/config", .text = "[core]\n\trepositoryformatversion = 0\n[include]\n\tpath = " ++ absolute ++ "\n" },
        .{ .file = ".git/commondir", .text = absolute ++ "\n" },
        .{ .file = ".git/commondir", .text = &name },
        .{ .file = ".git/objects/info/alternates", .text = absolute ++ "\n" },
        .{ .file = "linked/.git", .text = "gitdir: " ++ absolute ++ "\n" },
    }) |case| {
        errdefer std.debug.print("at {s}\n", .{case.file});
        var git = try testgit.Repo.init(gpa, io, &.{});
        defer git.deinit();
        try topicScript(io, &git);
        const linked = std.mem.startsWith(u8, case.file, "linked/");
        if (linked) try git.dir.createDirPath(io, "linked");
        try git.dir.createDirPath(io, ".git/objects/info");
        try git.dir.writeFile(io, .{ .sub_path = case.file, .data = case.text });
        var dir = try git.dir.openDir(io, if (linked) "linked" else ".", .{ .iterate = true });
        defer dir.close(io);
        var repo = Repository.open(gpa, io, dir, .{ .discover = false }) catch |err| {
            try std.testing.expect(err != error.OutOfMemory and err != error.Canceled);
            continue;
        };
        defer repo.deinit(io);
        // Objects lent by a directory that cannot be are only not there.
        try std.testing.expect(std.mem.endsWith(u8, case.file, "alternates"));
    }

    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    try topicScript(io, &git);
    try git.exec(io, &.{ "worktree", "add", "-q", "wt", "topic" });
    try git.dir.writeFile(io, .{ .sub_path = ".git/worktrees/wt/gitdir", .data = absolute ++ "/.git\n" });
    var repo = try Repository.open(gpa, io, git.dir, .{});
    defer repo.deinit(io);
    var listing_of = try worktrees.list(gpa, io, repo.refStore());
    defer listing_of.deinit();
    for (listing_of.entries) |entry| if (std.mem.endsWith(u8, entry.path, &name)) try std.testing.expect(entry.prunable);
    var gone = try worktrees.prune(gpa, io, repo.refStore(), .{});
    defer gone.deinit();
    try expect.equal(@as(usize, 1), gone.pruned.len);
}
