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
const Repository = @import("../repo/repo.zig").Repository;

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
