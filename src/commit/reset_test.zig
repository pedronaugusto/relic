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
const rebase = @import("../rebase/rebase.zig");
const stash = @import("stash.zig");
const reset = @import("../worktree/reset.zig");
const sparse_checkout = @import("../worktree/sparse_checkout.zig");
const worktree = @import("../checkout/checkout.zig");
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
        // The log says it as the person did: by the commit's name, and then
        // by a branch's, which it is on already.
        for ([_]?[]const u8{ null, "topic" }) |name| {
            try pair.git.exec(io, &.{ "reset", "-q", "--merge", name orelse topic });
            {
                var repo = try pair.open(io);
                defer repo.deinit(io);
                try sequencer.resetMerge(gpa, io, &repo, try hash.Oid.parse(.sha1, topic), .{ .who = history.who, .grants = .none, .target_name = name });
            }
            try history.expectSameState(&pair, io, &.{"ORIG_HEAD"}, &main_logs);
        }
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

/// `topic` changes `a/f` and `main` `top`; `b` is outside the cone `a`.
fn beyondScript(io: Io, repo: *testgit.Repo) anyerror!void {
    for ([_][]const u8{ "top", "a/f", "a/back", "b/x", "b/y" }) |path| try repo.writeFile(io, path, "1\n");
    try repo.exec(io, &.{ "add", "-A" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "base" });
    try repo.exec(io, &.{ "checkout", "-q", "-b", "topic" });
    try repo.writeFile(io, "a/f", "topic\n");
    try repo.exec(io, &.{ "commit", "-q", "-am", "topic" });
    try repo.exec(io, &.{ "checkout", "-q", "main" });
    try repo.writeFile(io, "top", "main\n");
    try repo.exec(io, &.{ "commit", "-q", "-am", "main" });
}

/// What moves the index and the working tree to another tree.
const Mover = enum {
    reset,
    forced,
    change,
    merge,
    pick,
    rebase,
    stash,

    fn typed(m: Mover) []const []const u8 {
        return switch (m) {
            .reset => &.{ "reset", "-q", "--hard" },
            .forced => &.{ "checkout", "-q", "-f", "topic" },
            .change => &.{ "checkout", "-q", "topic" },
            .merge => &.{ "merge", "-q", "--no-edit", "topic" },
            .pick => &.{ "cherry-pick", "topic" },
            .rebase => &.{ "rebase", "-q", "topic" },
            .stash => &.{ "stash", "push", "-q" },
        };
    }

    /// The same by relic. Whether it named `path` among what it left
    /// despite the patterns, null where it does not say.
    fn run(m: Mover, pair: *Pair, io: Io, path: []const u8) !?bool {
        const gpa = pair.gpa;
        var repo = try pair.open(io);
        defer repo.deinit(io);
        const topic = try history.oidOf(gpa, io, &pair.ours, "topic");
        switch (m) {
            .reset, .forced, .change => {
                const head = (try repo.headTree(io)).?;
                const to = if (m == .reset) head else try repo.commitTree(io, topic);
                var locked = try repo.lockIndex(io);
                defer locked.deinit(io);
                const named = if (m == .change) named: {
                    var outcome = try three_way.fastForward(gpa, io, &repo, .{ .index = &locked.index, .old = head, .new = to }, .{ .grants = .none });
                    defer outcome.deinit();
                    break :named names(outcome.despite_patterns, path);
                } else named: {
                    var left: worktree.Obstructions = .init(gpa);
                    defer left.deinit();
                    try reset.toTree(gpa, io, &repo, .{ .index = &locked.index, .tree = to, .mode = .hard, .obstructions = &left, .grants = .none });
                    break :named names(left.despite_patterns.items, path);
                };
                try locked.commit(io);
                if (m != .reset) try pair.ours.exec(io, &.{ "symbolic-ref", "HEAD", "refs/heads/topic" });
                return named;
            },
            .merge => {
                const target = try merging.resolve(gpa, io, &repo, "topic");
                var outcome = try merging.start(gpa, io, &repo, target, .{ .who = history.who, .grants = .none });
                defer outcome.deinit();
                return names(outcome.despite_patterns, path);
            },
            .pick => {
                var outcome = try sequencer.pick(gpa, io, &repo, &.{topic}, .{ .who = history.who, .grants = .none });
                defer outcome.deinit();
                return names(outcome.despite_patterns, path);
            },
            .rebase => {
                var outcome = try rebase.start(gpa, io, &repo, topic, .{ .who = history.who, .onto_name = "topic", .grants = .none });
                defer outcome.deinit();
                return null;
            },
            .stash => {
                _ = (try stash.push(io, &repo, .{ .who = history.who, .grants = .none })).?;
                return null;
            },
        }
    }

    fn names(paths: []const []const u8, path: []const u8) bool {
        for (paths) |each| if (std.mem.eql(u8, each, path)) return true;
        return false;
    }
};

fn expectSameLines(pair: *Pair, io: Io, args: []const []const u8) !void {
    const theirs = try pair.git.run(io, args);
    defer pair.gpa.free(theirs);
    const ours = try pair.ours.run(io, args);
    defer pair.gpa.free(ours);
    try std.testing.expectEqualStrings(theirs, ours);
}

test "a move to another tree applies the sparse patterns to every path, and names a changed file it leaves, as git does" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const Case = struct { kind: []const u8, edited: bool, expected: bool };
    for ([_]Case{
        .{ .kind = "--no-sparse-index", .edited = false, .expected = false },
        .{ .kind = "--no-sparse-index", .edited = true, .expected = false },
        .{ .kind = "--sparse-index", .edited = false, .expected = false },
        .{ .kind = "--sparse-index", .edited = true, .expected = false },
        // The mark `b/x` lost by hand comes back; `b/y` is left alone.
        .{ .kind = "--no-sparse-index", .edited = false, .expected = true },
    }) |case| for (std.enums.values(Mover)) |mover| {
        // git and relic both refuse a rebase over a changed file.
        if (mover == .rebase and case.edited) continue;
        errdefer std.debug.print("{t} with {s}, edited {}, files expected {}\n", .{ mover, case.kind, case.edited, case.expected });
        var pair: Pair = undefined;
        try Pair.init(gpa, io, &pair, .files, beyondScript);
        defer pair.deinit();
        for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| {
            try r.exec(io, &.{ "sparse-checkout", "set", "--cone", case.kind, "a" });
            // A path of the cone that is out of the working tree comes back.
            try r.exec(io, &.{ "update-index", "--skip-worktree", "a/back" });
            try r.dir.deleteFile(io, "a/back");
            try r.writeFile(io, "b/x", if (case.edited) "mine\n" else "1\n");
            if (case.expected) {
                try r.exec(io, &.{ "update-index", "--no-skip-worktree", "b/x" });
                try r.exec(io, &.{ "config", "sparse.expectFilesOutsideOfPatterns", "true" });
                try r.writeFile(io, "b/y", "mine\n");
            }
            if (mover == .stash) try r.writeFile(io, "a/f", "mine\n");
        }
        pair.git.report_failures = false;
        try pair.git.exec(io, mover.typed());
        const named = try mover.run(&pair, io, "b/x");

        try expectSameLines(&pair, io, &.{ "ls-files", "-v", "-s" });
        try expectSameLines(&pair, io, &.{ "status", "--porcelain", "--untracked-files=all" });
        const kept = case.edited and switch (mover) {
            .reset, .forced, .stash => false,
            .change, .merge, .pick, .rebase => true,
        };
        for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| {
            const found = try r.readOptional(io, "b/x");
            defer if (found) |bytes| gpa.free(bytes);
            try std.testing.expectEqualStrings(if (kept) "mine\n" else "(absent)", found orelse "(absent)");
            if (case.expected) try expectFile(io, r, "b/y", "mine\n");
            try expectFile(io, r, "a/back", "1\n");
        }
        if (named) |yes| try expect.equal(kept, yes);
    };
}

test "a file standing above a path of the sparse patterns stops neither a move nor a reapply, as in git" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    for ([_]bool{ false, true }) |reapplied| {
        var pair: Pair = undefined;
        try Pair.init(gpa, io, &pair, .files, beyondScript);
        defer pair.deinit();
        for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| {
            try r.exec(io, &.{ "sparse-checkout", "set", "--cone", "b" });
            try r.exec(io, &.{ "update-index", "--skip-worktree", "b/x", "b/y" });
            try r.dir.deleteTree(io, "b");
            try r.writeFile(io, "b", "mine\n");
        }
        if (reapplied) {
            try pair.git.exec(io, &.{ "sparse-checkout", "reapply" });
            var repo = try pair.open(io);
            defer repo.deinit(io);
            const outcome = try sparse_checkout.reapply(io, &repo, .{ .grants = .none });
            try expect.equal(@as(u32, 2), outcome.update.already_present);
        } else {
            try pair.git.exec(io, Mover.change.typed());
            try expect.equal(@as(?bool, true), try Mover.change.run(&pair, io, "b/x"));
        }
        try expectSameLines(&pair, io, &.{ "ls-files", "-v", "-s" });
        try expectFile(io, &pair.ours, "b", "mine\n");
    }
}

test "a hard reset refuses to lose what a file marked assume-unchanged or skip-worktree has where it changes the path, as git's does" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const Disk = enum { as_indexed, gone, changed, executable, directory };
    for ([_][]const u8{ "--assume-unchanged", "--skip-worktree" }) |mark| for ([_][]const u8{ "topic", "HEAD" }) |to| for (std.enums.values(Disk)) |disk| {
        if (disk == .executable and !Io.File.Permissions.has_executable_bit) continue;
        errdefer std.debug.print("{s}, to {s}, the file {t}\n", .{ mark, to, disk });
        var pair: Pair = undefined;
        try Pair.init(gpa, io, &pair, .files, beyondScript);
        defer pair.deinit();
        for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| {
            // What `HEAD` has is asked about only where something else is
            // staged; `topic` changes the path.
            if (std.mem.eql(u8, to, "HEAD")) {
                try r.writeFile(io, "a/f", "staged\n");
                try r.exec(io, &.{ "add", "a/f" });
            }
            try r.exec(io, &.{ "update-index", mark, "a/f", "b/x" });
            try r.writeFile(io, "b/x", "mine\n");
            switch (disk) {
                .as_indexed => {},
                .gone => try r.dir.deleteFile(io, "a/f"),
                .changed => try r.writeFile(io, "a/f", "mine\n"),
                .executable => if (Io.File.Permissions.has_executable_bit) try r.dir.setFilePermissions(io, "a/f", .fromMode(0o755), .{}),
                .directory => {
                    try r.dir.deleteFile(io, "a/f");
                    try r.dir.createDirPath(io, "a/f");
                },
            }
        }
        const refused = disk != .as_indexed and disk != .gone;
        var theirs = try pair.git.capture(io, &.{ "reset", "-q", "--hard", to });
        defer theirs.deinit(gpa);
        try expect.equal(refused, theirs.code != 0);
        {
            const target = try history.oidOf(gpa, io, &pair.ours, to);
            var repo = try pair.open(io);
            defer repo.deinit(io);
            var locked = try repo.lockIndex(io);
            defer locked.deinit(io);
            const tree = try repo.commitTree(io, target);
            var blocked: three_way.Blocked = .{};
            const done = reset.toTree(gpa, io, &repo, .{ .index = &locked.index, .tree = tree, .mode = .hard, .blocked = &blocked, .grants = .none });
            if (refused) {
                try expect.failure(error.LocalChangesWouldBeOverwritten, done);
                try std.testing.expectEqualStrings("a/f", blocked.path());
            } else {
                try done;
                try locked.commit(io);
            }
        }
        try expectSameLines(&pair, io, &.{ "ls-files", "-v", "-s" });
        // The path it leaves alone: written again under the one mark, and
        // not under the other.
        const rewritten = !refused and std.mem.eql(u8, mark, "--assume-unchanged");
        for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| {
            try expectFile(io, r, "b/x", if (rewritten) "1\n" else "mine\n");
            switch (disk) {
                .as_indexed, .gone => try expectFile(io, r, "a/f", if (std.mem.eql(u8, to, "HEAD")) "1\n" else "topic\n"),
                .changed => try expectFile(io, r, "a/f", "mine\n"),
                .executable => if (Io.File.Permissions.has_executable_bit) try std.testing.expect((try r.dir.statFile(io, "a/f", .{})).permissions.toMode() & 0o100 != 0),
                .directory => try expect.equal(Io.File.Kind.directory, (try r.dir.statFile(io, "a/f", .{})).kind),
            }
        }
    };
}

/// Two commits on `main`: `a` changed, `d` gone and `e`, `new/f` new in the
/// second, `b` and `c` the same in both.
fn keepScript(io: Io, repo: *testgit.Repo) anyerror!void {
    for ([_][]const u8{ "a", "b", "c", "d" }) |path| try repo.writeFile(io, path, "1\n");
    try repo.exec(io, &.{ "add", "-A" });
    try repo.exec(io, &.{ "commit", "-qm", "one" });
    try repo.exec(io, &.{ "rm", "-q", "d" });
    for ([_][]const u8{ "a", "e", "new/f" }) |path| try repo.writeFile(io, path, "2\n");
    try repo.exec(io, &.{ "add", "-A" });
    try repo.exec(io, &.{ "commit", "-qm", "two" });
    try repo.exec(io, &.{ "branch", "two" });
}

test "a keep reset takes the changes made along, and refuses where one is in the way, as git's does" {
    const Step = union(enum) { write: []const u8, git: []const []const u8, remove: []const u8 };
    const Case = struct {
        steps: []const Step = &.{},
        /// How it is refused, and by which path where one is told.
        err: ?anyerror = null,
        blocked: []const u8 = "",
    };
    const cases = [_]Case{
        .{},
        // changed, staged, removed and new where the two commits agree
        .{ .steps = &.{ .{ .write = "b" }, .{ .write = "n" }, .{ .git = &.{ "add", "n" } }, .{ .git = &.{ "rm", "-q", "--cached", "c" } }, .{ .write = "c" } } },
        .{ .steps = &.{ .{ .write = "b" }, .{ .git = &.{ "add", "b" } }, .{ .git = &.{ "rm", "-q", "c" } } } },
        .{ .steps = &.{.{ .remove = "b" }} },
        // staged just as the commit gone to has it
        .{ .steps = &.{.{ .git = &.{ "checkout", "-q", "HEAD~1", "--", "a" } }} },
        // changed, staged or untracked where they do not
        .{ .steps = &.{.{ .write = "a" }}, .err = error.LocalChangesWouldBeOverwritten, .blocked = "a" },
        .{ .steps = &.{ .{ .write = "a" }, .{ .git = &.{ "add", "a" } } }, .err = error.DirtyIndex, .blocked = "a" },
        .{ .steps = &.{.{ .write = "e" }}, .err = error.LocalChangesWouldBeOverwritten, .blocked = "e" },
        .{ .steps = &.{.{ .write = "d" }}, .err = error.UntrackedWouldBeOverwritten, .blocked = "d" },
        // a file of no commit beside one that goes
        .{ .steps = &.{.{ .write = "new/mine" }} },
    };
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    for (cases, 0..) |case, i| {
        errdefer std.debug.print("case {d}\n", .{i});
        var pair: Pair = undefined;
        try Pair.init(gpa, io, &pair, .files, keepScript);
        defer pair.deinit();
        for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| for (case.steps) |step| switch (step) {
            .write => |path| try r.writeFile(io, path, "mine\n"),
            .git => |args| try r.exec(io, args),
            .remove => |path| try r.dir.deleteFile(io, path),
        };
        var theirs = try pair.git.capture(io, &.{ "reset", "-q", "--keep", "HEAD~1" });
        defer theirs.deinit(gpa);
        try expect.equal(case.err != null, theirs.code != 0);
        const target = try history.oidOf(gpa, io, &pair.ours, "HEAD~1");
        {
            var repo = try pair.open(io);
            defer repo.deinit(io);
            var locked = try repo.lockIndex(io);
            defer locked.deinit(io);
            var blocked: three_way.Blocked = .{};
            const done = reset.keep(gpa, io, &repo, .{ .index = &locked.index, .tree = try repo.commitTree(io, target), .blocked = &blocked, .grants = .none });
            if (case.err) |err| {
                try expect.failure(err, done);
                try std.testing.expectEqualStrings(case.blocked, blocked.path());
            } else {
                try done;
                try locked.commit(io);
            }
        }
        // `HEAD` is the caller's to move.
        if (case.err == null) try pair.ours.exec(io, &.{ "reset", "-q", "--soft", "HEAD~1" });
        try expectSameLines(&pair, io, &.{ "ls-files", "-s" });
        try expectSameLines(&pair, io, &.{ "status", "--porcelain", "-uall" });
        try expectSameLines(&pair, io, &.{ "diff", "--no-ext-diff" });
    }
}

test "a keep reset is refused with a merge in progress and with a conflict left" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var pair: Pair = undefined;
    try Pair.init(gpa, io, &pair, .files, returningScript);
    defer pair.deinit();
    try stopMerge(&pair, io);
    const target = try history.oidOf(gpa, io, &pair.ours, "HEAD~1");
    for ([_]anyerror{ error.MergeInProgress, error.UnmergedIndex }) |err| {
        {
            var repo = try pair.open(io);
            defer repo.deinit(io);
            var locked = try repo.lockIndex(io);
            defer locked.deinit(io);
            try expect.failure(err, reset.keep(gpa, io, &repo, .{ .index = &locked.index, .tree = try repo.commitTree(io, target), .grants = .none }));
        }
        var theirs = try pair.git.capture(io, &.{ "reset", "-q", "--keep", "HEAD~1" });
        defer theirs.deinit(gpa);
        try std.testing.expect(theirs.code != 0);
        try expectSameLines(&pair, io, &.{ "status", "--porcelain", "-uall" });
        // The conflict without the merge that made it.
        for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| r.dir.deleteFile(io, ".git/MERGE_HEAD") catch |gone| switch (gone) {
            error.FileNotFound => {},
            else => |e| return e,
        };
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
