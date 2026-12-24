//! What a reset puts back and what it refuses to lose, against git's: a
//! merge stopped in two copies of one repository, something of a person's
//! own put in the way in both, and the merge aborted in each.

const std = @import("std");
const expect = @import("shakedown").expect;
const Io = std.Io;

const history = @import("../testing/history.zig");
const suite = @import("../testing/helpers.zig");
const testgit = @import("../testing/git.zig");
const merging = @import("merging.zig");
const sequencer = @import("sequencer.zig");
const reset = @import("../worktree/reset.zig");
const hash = @import("../hash/hash.zig");
const fs = @import("../fs/fs.zig");
const repo_mod = @import("../repo/repo.zig");
const airlock_testing = @import("airlock.testing");
const three_way = @import("../merge/three_way.zig");

const Pair = history.Pair;

const merge_state = [_][]const u8{ "MERGE_HEAD", "MERGE_MSG", "MERGE_MODE", "ORIG_HEAD", "AUTO_MERGE" };
const stopped_state = merge_state ++ .{"CHERRY_PICK_HEAD"};
const main_logs = [_][]const u8{ "HEAD", "refs/heads/main" };

/// Stop a merge of `topic` in both copies.
fn stopMerge(pair: *Pair, io: Io) !void {
    try history.gitMayFail(io, &pair.git, &.{ "merge", "topic" });
    var repo = try pair.open(io);
    defer repo.deinit(io);
    const target = try merging.resolve(pair.gpa, io, &repo, "topic");
    var outcome = try merging.start(pair.gpa, io, &repo, target, .{ .who = history.who, .grants = .none });
    defer outcome.deinit();
    try expect.equal(merging.Outcome.Result.conflicted, outcome.result);
}

/// Abort it in both, and both agree on what is left.
fn abortMerge(pair: *Pair, io: Io) !void {
    try pair.git.exec(io, &.{ "merge", "--abort" });
    {
        var repo = try pair.open(io);
        defer repo.deinit(io);
        _ = try merging.abort(pair.gpa, io, &repo, .{ .who = history.who, .grants = .none });
    }
    try history.expectSameState(pair, io, &merge_state, &main_logs);
}

fn expectFile(io: Io, repo: *testgit.Repo, path: []const u8, bytes: []const u8) !void {
    const found = try repo.readFile(io, path);
    defer repo.gpa.free(found);
    try std.testing.expectEqualStrings(bytes, found);
}

/// `topic` takes `out` and `old.log` away, puts a directory where `x` was
/// and changes `d/clean`, and conflicts with `main` in `f`.
fn returningScript(io: Io, repo: *testgit.Repo) anyerror!void {
    try repo.writeFile(io, ".gitignore", "*.log\n");
    try repo.writeFile(io, "f", "a\nb\nc\n");
    try repo.writeFile(io, "out", "out\n");
    try repo.writeFile(io, "old.log", "tracked\n");
    try repo.writeFile(io, "x", "x\n");
    try repo.writeFile(io, "d/clean", "1\n");
    try repo.exec(io, &.{ "add", "-A", "-f" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "base" });
    try repo.exec(io, &.{ "checkout", "-q", "-b", "topic" });
    try repo.exec(io, &.{ "rm", "-q", "out", "old.log", "x" });
    try repo.writeFile(io, "x/a", "a\n");
    try repo.writeFile(io, "d/clean", "2\n");
    try repo.writeFile(io, "f", "a\nT\nc\n");
    try repo.exec(io, &.{ "add", "-A" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "topic" });
    try repo.exec(io, &.{ "checkout", "-q", "main" });
    try repo.writeFile(io, "f", "a\nM\nc\n");
    try repo.exec(io, &.{ "commit", "-q", "-am", "main" });
}

test "an aborted merge refuses to lose what stands where a file goes back, as git's does" {
    const Case = struct {
        /// Removed first, a file or a directory of files.
        without: ?[]const u8 = null,
        /// The file a person makes, and what is in its way once it is gone.
        made: []const u8,
        blocked: []const u8,
        err: anyerror = error.UntrackedWouldBeOverwritten,
    };
    const cases = [_]Case{
        // a directory where a file the merge took away returns
        .{ .made = "out/keep", .blocked = "out" },
        .{ .made = "out/deep/keep", .blocked = "out" },
        .{ .made = "out", .blocked = "out" },
        // beside the merge's own file, in the directory it made
        .{ .made = "x/notes", .blocked = "x" },
        // where the conflict was
        .{ .without = "f", .made = "f/keep", .blocked = "f" },
        // a file where a directory of tracked files was
        .{ .without = "d", .made = "d", .blocked = "d/clean", .err = error.LocalChangesWouldBeOverwritten },
        // and above a file the merge brought, which goes
        .{ .without = "x", .made = "x", .blocked = "x/a", .err = error.LocalChangesWouldBeOverwritten },
        // a directory where a tracked file was, one that changes and one that goes
        .{ .without = "d/clean", .made = "d/clean/keep", .blocked = "d/clean", .err = error.LocalChangesWouldBeOverwritten },
        .{ .without = "x/a", .made = "x/a/keep", .blocked = "x/a", .err = error.LocalChangesWouldBeOverwritten },
    };
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    for (cases) |case| {
        errdefer std.debug.print("{s} in the way\n", .{case.made});
        var pair: Pair = undefined;
        try Pair.init(gpa, io, &pair, .files, returningScript);
        defer pair.deinit();
        try stopMerge(&pair, io);
        for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| {
            if (case.without) |path| try r.dir.deleteTree(io, path);
            try r.writeFile(io, case.made, "mine\n");
        }

        var theirs = try pair.git.capture(io, &.{ "merge", "--abort" });
        defer theirs.deinit(gpa);
        try std.testing.expect(theirs.code != 0);
        {
            var repo = try pair.open(io);
            defer repo.deinit(io);
            var blocked: three_way.Blocked = .{};
            try expect.failure(case.err, merging.abort(gpa, io, &repo, .{ .who = history.who, .blocked = &blocked, .grants = .none }));
            try std.testing.expectEqualStrings(case.blocked, blocked.path());
        }
        try expectFile(io, &pair.ours, case.made, "mine\n");
        try history.expectSameState(&pair, io, &merge_state, &main_logs);

        // Out of the way, the merge aborts.
        for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| {
            if (case.without) |path| {
                try r.dir.deleteTree(io, path);
            } else try r.dir.deleteFile(io, case.made);
        }
        try abortMerge(&pair, io);
    }
}

test "an aborted merge puts back a file marked skip-worktree that the merge changed, and refuses to lose one edited since, as git's does" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    for ([_]bool{ false, true }) |edited| {
        errdefer std.debug.print("edited since the merge: {}\n", .{edited});
        var pair: Pair = undefined;
        try Pair.init(gpa, io, &pair, .files, returningScript);
        defer pair.deinit();
        for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| try r.exec(io, &.{ "update-index", "--skip-worktree", "d/clean" });
        try stopMerge(&pair, io);
        for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| {
            try expectFile(io, r, "d/clean", "2\n");
            if (edited) try r.writeFile(io, "d/clean", "mine\n");
        }
        if (edited) {
            var theirs = try pair.git.capture(io, &.{ "merge", "--abort" });
            defer theirs.deinit(gpa);
            try std.testing.expect(theirs.code != 0);
            var repo = try pair.open(io);
            defer repo.deinit(io);
            var blocked: three_way.Blocked = .{};
            try expect.failure(error.LocalChangesWouldBeOverwritten, merging.abort(gpa, io, &repo, .{ .who = history.who, .blocked = &blocked, .grants = .none }));
            try std.testing.expectEqualStrings("d/clean", blocked.path());
        } else try abortMerge(&pair, io);
        for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| {
            try expectFile(io, r, "d/clean", if (edited) "mine\n" else "1\n");
            const entry = try r.line(io, &.{ "ls-files", "-t", "d/clean" });
            defer gpa.free(entry);
            try std.testing.expectEqualStrings("S d/clean", entry);
        }
    }
}

test "an aborted merge replaces ignored files standing where a tracked one goes back, at its path or in a directory there, as git's does" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var pair: Pair = undefined;
    try Pair.init(gpa, io, &pair, .files, returningScript);
    defer pair.deinit();
    try stopMerge(&pair, io);
    for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| {
        try r.writeFile(io, "old.log", "built\n");
        try r.writeFile(io, "x/deep/built.log", "built\n");
    }
    try abortMerge(&pair, io);
    try expectFile(io, &pair.ours, "old.log", "tracked\n");
    try expectFile(io, &pair.ours, "x", "x\n");
}

test "an aborted merge leaves the checkout of a submodule in conflict as git's does" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var pair: Pair = undefined;
    try Pair.init(gpa, io, &pair, .files, history.divergedSubmoduleScript);
    defer pair.deinit();
    try stopMerge(&pair, io);
    for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| {
        try r.writeFile(io, "sub/s", "edited\n");
        try r.writeFile(io, "sub/notes", "mine\n");
    }
    try abortMerge(&pair, io);
    try expectFile(io, &pair.ours, "sub/s", "edited\n");
    try expectFile(io, &pair.ours, "sub/notes", "mine\n");
    // The submodule's own repository is in its checkout.
    try pair.ours.exec(io, &.{ "-C", "sub", "rev-parse", "-q", "--verify", "joined" });
}

/// `lib` is a file on one side and a submodule on the other, `HEAD`'s being
/// a submodule where `submodule_first`; `f` conflicts.
fn submoduleAndFileScript(comptime submodule_first: bool) *const fn (Io, *testgit.Repo) anyerror!void {
    return struct {
        const link = "160000,1111111111111111111111111111111111111111,lib";

        fn put(io: Io, repo: *testgit.Repo, as_submodule: bool) !void {
            if (as_submodule) {
                try repo.exec(io, &.{ "update-index", "--add", "--cacheinfo", link });
                try repo.dir.createDir(io, "lib", .default_dir);
            } else {
                try repo.writeFile(io, "lib", "file\n");
                try repo.exec(io, &.{ "add", "lib" });
            }
        }

        fn script(io: Io, repo: *testgit.Repo) anyerror!void {
            try repo.writeFile(io, "f", "a\nb\nc\n");
            try repo.exec(io, &.{ "add", "f" });
            try put(io, repo, submodule_first);
            try repo.exec(io, &.{ "commit", "-q", "-m", "base" });
            try repo.exec(io, &.{ "checkout", "-q", "-b", "topic" });
            try repo.exec(io, &.{ "rm", "-q", "--cached", "lib" });
            try repo.dir.deleteTree(io, "lib");
            try put(io, repo, !submodule_first);
            try repo.writeFile(io, "f", "a\nT\nc\n");
            try repo.exec(io, &.{ "add", "f" });
            try repo.exec(io, &.{ "commit", "-q", "-m", "topic" });
            try repo.exec(io, &.{ "checkout", "-q", "main" });
            try repo.writeFile(io, "f", "a\nM\nc\n");
            try repo.exec(io, &.{ "add", "f" });
            try repo.exec(io, &.{ "commit", "-q", "-m", "main" });
        }
    }.script;
}

test "an aborted merge makes a submodule's directory where the merge left a file" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var pair: Pair = undefined;
    try Pair.init(gpa, io, &pair, .files, submoduleAndFileScript(true));
    defer pair.deinit();
    try stopMerge(&pair, io);

    // A directory of a person's own in the file's place is not the submodule's.
    for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| {
        try r.dir.deleteFile(io, "lib");
        try r.writeFile(io, "lib/keep", "mine\n");
    }
    var theirs = try pair.git.capture(io, &.{ "merge", "--abort" });
    defer theirs.deinit(gpa);
    try std.testing.expect(theirs.code != 0);
    {
        var repo = try pair.open(io);
        defer repo.deinit(io);
        var blocked: three_way.Blocked = .{};
        try expect.failure(error.LocalChangesWouldBeOverwritten, merging.abort(gpa, io, &repo, .{ .who = history.who, .blocked = &blocked, .grants = .none }));
        try std.testing.expectEqualStrings("lib", blocked.path());
    }
    for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| {
        try expectFile(io, r, "lib/keep", "mine\n");
        try r.dir.deleteTree(io, "lib");
    }
    try abortMerge(&pair, io);
    try expect.equal(Io.File.Kind.directory, (try pair.ours.dir.statFile(io, "lib", .{ .follow_symlinks = false })).kind);
}

// git's `reset --merge` removes the checkout, with whatever only it holds.
test "an aborted merge refuses to put a file back over a submodule's checkout" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var pair: Pair = undefined;
    try Pair.init(gpa, io, &pair, .files, submoduleAndFileScript(false));
    defer pair.deinit();
    try history.gitMayFail(io, &pair.ours, &.{ "merge", "topic" });
    try pair.ours.writeFile(io, "lib/notes", "mine\n");
    var repo = try pair.open(io);
    defer repo.deinit(io);
    var blocked: three_way.Blocked = .{};
    try expect.failure(error.LocalChangesWouldBeOverwritten, merging.abort(gpa, io, &repo, .{ .who = history.who, .blocked = &blocked, .grants = .none }));
    try std.testing.expectEqualStrings("lib", blocked.path());
    try expectFile(io, &pair.ours, "lib/notes", "mine\n");
}

/// `topic` changes `a.up`, which goes through a filter, takes `gone.up`
/// away, and conflicts with `main` in `f`. The blobs are what the filter
/// stores.
fn filteredScript(io: Io, repo: *testgit.Repo) anyerror!void {
    try repo.writeFile(io, ".gitattributes", "*.up filter=up\n");
    try repo.writeFile(io, "a.up", "HELLO\n");
    try repo.writeFile(io, "gone.up", "GONE\n");
    try repo.writeFile(io, "f", "a\nb\nc\n");
    try repo.exec(io, &.{ "add", "-A" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "base" });
    try repo.exec(io, &.{ "checkout", "-q", "-b", "topic" });
    try repo.exec(io, &.{ "rm", "-q", "gone.up" });
    try repo.writeFile(io, "a.up", "TOPIC\n");
    try repo.writeFile(io, "new", "new\n");
    try repo.writeFile(io, "f", "a\nT\nc\n");
    try repo.exec(io, &.{ "add", "-A" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "topic" });
    try repo.exec(io, &.{ "checkout", "-q", "main" });
    try repo.writeFile(io, "f", "a\nM\nc\n");
    try repo.exec(io, &.{ "commit", "-q", "-am", "main" });
}

test "an aborted merge or cherry-pick writes files through their required filter, and changes nothing where it cannot run" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const clean = try testgit.fixtureCommand(gpa, suite.path(.process_fixture), "upper");
    defer gpa.free(clean);
    const smudge = try testgit.fixtureCommand(gpa, suite.path(.process_fixture), "lower");
    defer gpa.free(smudge);
    const Operation = enum {
        merge,
        @"cherry-pick",

        fn abort(operation: @This(), repo: *repo_mod.Repository, options: sequencer.ResetOptions) !void {
            switch (operation) {
                .merge => _ = try merging.abort(std.testing.allocator, std.testing.io, repo, .{ .who = options.who, .grants = options.grants }),
                .@"cherry-pick" => try sequencer.abort(std.testing.allocator, std.testing.io, repo, options),
            }
        }
    };
    for (std.enums.values(Operation)) |operation| {
        errdefer std.debug.print("{t}\n", .{operation});
        var pair: Pair = undefined;
        try Pair.init(gpa, io, &pair, .files, filteredScript);
        defer pair.deinit();
        for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| {
            try r.setConfig(io, "filter.up.clean", clean);
            try r.setConfig(io, "filter.up.smudge", smudge);
            try r.setConfig(io, "filter.up.required", "true");
            try history.gitMayFail(io, r, &.{ @tagName(operation), "topic" });
        }

        var repo = try pair.open(io);
        defer repo.deinit(io);
        var drivers = try repo.loadFilters(io, .{});
        defer drivers.deinit(io);
        // No drivers, then drivers and no permission to run them.
        try expect.failure(error.UnsupportedAttribute, operation.abort(&repo, .{ .who = history.who, .grants = .none }));
        try expect.failure(error.UnsupportedAttribute, operation.abort(&repo, .{ .who = history.who, .grants = .{ .programs = null, .hooks = null, .filters = .{ .drivers = &drivers } } }));
        try history.expectSameState(&pair, io, &stopped_state, &main_logs);
        try expectFile(io, &pair.ours, "new", "new\n");
        try expectFile(io, &pair.ours, "a.up", "topic\n");

        try operation.abort(&repo, .{ .who = history.who, .grants = .{ .programs = .{ .environ = &pair.env }, .hooks = null, .filters = .{ .drivers = &drivers } } });
        try pair.git.exec(io, &.{ @tagName(operation), "--abort" });
        try history.expectSameState(&pair, io, &stopped_state, &main_logs);
        try expectFile(io, &pair.ours, "a.up", "hello\n");
        try expectFile(io, &pair.ours, "gone.up", "gone\n");
    }
}

/// `topic` changes `b/x` and `b/sub/y` and adds `a/new` and `b/new`, and
/// conflicts with `main` in `a/f`.
fn coneScript(io: Io, repo: *testgit.Repo) anyerror!void {
    try repo.writeFile(io, "top", "top\n");
    try repo.writeFile(io, "a/f", "a\nb\nc\n");
    try repo.writeFile(io, "b/x", "1\n");
    try repo.writeFile(io, "b/gone", "gone\n");
    try repo.writeFile(io, "b/sub/y", "1\n");
    try repo.exec(io, &.{ "add", "-A" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "base" });
    try repo.exec(io, &.{ "checkout", "-q", "-b", "topic" });
    try repo.writeFile(io, "a/f", "a\nT\nc\n");
    try repo.writeFile(io, "a/new", "new\n");
    try repo.writeFile(io, "b/x", "2\n");
    try repo.writeFile(io, "b/new", "new\n");
    try repo.writeFile(io, "b/sub/y", "2\n");
    try repo.exec(io, &.{ "rm", "-q", "b/gone" });
    try repo.exec(io, &.{ "add", "-A" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "topic" });
    try repo.exec(io, &.{ "checkout", "-q", "main" });
    try repo.writeFile(io, "a/f", "a\nM\nc\n");
    try repo.exec(io, &.{ "commit", "-q", "-am", "main" });
}

test "a reset in a sparse checkout keeps what is outside the cone off the disk, with a full index and a sparse one" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    for ([_][]const u8{ "--no-sparse-index", "--sparse-index" }) |kind| {
        var pair: Pair = undefined;
        try Pair.init(gpa, io, &pair, .files, coneScript);
        defer pair.deinit();
        for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| {
            try r.exec(io, &.{ "sparse-checkout", "set", "--cone", kind, "a" });
            try history.gitMayFail(io, r, &.{ "merge", "topic" });
        }
        try abortMerge(&pair, io);
        try expect.failure(error.FileNotFound, pair.ours.dir.statFile(io, "b", .{}));

        // To a commit whose changes are on both sides of the cone.
        const topic = try pair.ours.line(io, &.{ "rev-parse", "topic" });
        defer gpa.free(topic);
        try pair.git.exec(io, &.{ "reset", "-q", "--merge", topic });
        {
            var repo = try pair.open(io);
            defer repo.deinit(io);
            try sequencer.resetMerge(gpa, io, &repo, try hash.Oid.parse(.sha1, topic), .{ .who = history.who, .grants = .none });
        }
        try history.expectSameState(&pair, io, &.{"ORIG_HEAD"}, &main_logs);
        try expect.failure(error.FileNotFound, pair.ours.dir.statFile(io, "b", .{}));
        try expectFile(io, &pair.ours, "a/new", "new\n");
    }
}

test "a reset and a merge leave a file outside the cone alone where such files are expected, as git's do" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    for ([_][]const u8{ "--no-sparse-index", "--sparse-index" }) |kind| {
        errdefer std.log.err("with {s}", .{kind});
        var pair: Pair = undefined;
        try Pair.init(gpa, io, &pair, .files, coneScript);
        defer pair.deinit();
        for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| {
            try r.exec(io, &.{ "sparse-checkout", "set", "--cone", kind, "a" });
            try r.exec(io, &.{ "config", "sparse.expectFilesOutsideOfPatterns", "true" });
            // Both are marked: one `topic` changes, and one it adds.
            try r.writeFile(io, "b/x", "mine\n");
            try r.writeFile(io, "b/new", "mine too\n");
            try r.writeFile(io, "a/f", "changed\n");
        }
        // What `git reset --hard` does to the index and the files.
        try pair.git.exec(io, &.{ "read-tree", "-u", "--reset", "HEAD" });
        {
            var repo = try pair.open(io);
            defer repo.deinit(io);
            var locked = try repo.lockIndex(io);
            defer locked.deinit(io);
            try reset.toTree(gpa, io, &repo, .{ .index = &locked.index, .tree = (try repo.headTree(io)).?, .mode = .hard, .grants = .none });
            try locked.commit(io);
        }
        try history.expectSameState(&pair, io, &.{}, &main_logs);
        try expectFile(io, &pair.ours, "b/x", "mine\n");

        // A merge that changes both, stopped elsewhere, and its abort.
        try stopMerge(&pair, io);
        try history.expectSameState(&pair, io, &merge_state, &main_logs);
        try expectFile(io, &pair.ours, "b/x", "mine\n");
        try abortMerge(&pair, io);
        try expectFile(io, &pair.ours, "b/x", "mine\n");

        const topic = try pair.ours.line(io, &.{ "rev-parse", "topic" });
        defer gpa.free(topic);
        try pair.git.exec(io, &.{ "reset", "-q", "--merge", topic });
        {
            var repo = try pair.open(io);
            defer repo.deinit(io);
            try sequencer.resetMerge(gpa, io, &repo, try hash.Oid.parse(.sha1, topic), .{ .who = history.who, .grants = .none });
        }
        try history.expectSameState(&pair, io, &.{"ORIG_HEAD"}, &main_logs);
        try expectFile(io, &pair.ours, "b/x", "mine\n");
        try expectFile(io, &pair.ours, "b/new", "mine too\n");
    }
}

/// How many paths a hard reset to `HEAD` stats with `files` tracked files,
/// every one as the index has it.
fn statsOfHardReset(gpa: std.mem.Allocator, io: Io, files: usize) !usize {
    var fixture = try testgit.Repo.init(gpa, io, &.{});
    defer fixture.deinit();
    for (0..files) |i| {
        var buf: [16]u8 = undefined;
        const path = try std.mem.print(&buf, "f{d}", .{i});
        try fixture.writeFile(io, path, "text\n");
        // Older than the index, so that the stat alone settles it.
        try fs.setTimestamps(io, fixture.dir, path, .{
            .modify_timestamp = .{ .new = .{ .nanoseconds = 1_000_000_000 * std.time.ns_per_s } },
        });
    }
    try fixture.exec(io, &.{ "add", "-A" });
    try fixture.exec(io, &.{ "commit", "-q", "-m", "files" });
    const seam = try airlock_testing.Seam.create(gpa, io, .{});
    defer seam.destroy();
    var repo = try repo_mod.Repository.open(gpa, io, fixture.dir, .{});
    defer repo.deinit(io);
    var index = try repo.openIndex(io);
    defer index.deinit();
    const tree = (try repo.headTree(io)).?;
    try reset.toTree(gpa, seam.io(), &repo, .{ .index = &index, .tree = tree, .mode = .hard, .grants = .none });
    return seam.count(.stat);
}

test "a hard reset stats each tracked file once" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const few = try statsOfHardReset(gpa, io, 4);
    const many = try statsOfHardReset(gpa, io, 24);
    try expect.equal(@as(usize, 20), many - few);
}
