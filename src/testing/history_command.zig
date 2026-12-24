//! `history` against git 2.56's `git history`: `fixup`, `reword`, `split`
//! and `drop` each leave the same commits, refs and logs, print the same
//! updates on a dry run, and refuse what git refuses; `drop` leaves the
//! same index and working tree too.
//!
//! One script builds both copies with git's dates fixed. git's editor is a
//! fixture that copies a message from a file; this package is handed the
//! same message. For `split`, git's `add -p` is answered on its standard
//! input, and this package is handed the tree that leaves.

const std = @import("std");
const expect = @import("shakedown").expect;
const Io = std.Io;
const Allocator = std.mem.Allocator;

const testgit = @import("git.zig");
const testremote = @import("remote.zig");
const suite = @import("helpers.zig");
const history = @import("history.zig");
const replay_test = @import("replay.zig");
const replay = @import("../commit/replay.zig");
const rewrite = @import("../commit/history.zig");
const hash = @import("../hash/hash.zig");
const program = @import("../process.zig").program;

const Pair = history.Pair;
const who = history.who;

/// `main`: base, `two` changing `a` and `b`, `three`; `side` on `two` with
/// `four`; `main` checked out.
fn script(io: Io, repo: *testgit.Repo) anyerror!void {
    try repo.writeFile(io, "a", "1\n2\n3\n");
    try repo.writeFile(io, "b", "x\ny\nz\n");
    try repo.exec(io, &.{ "add", "-A" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "base" });
    try repo.writeFile(io, "a", "1\n2\nthree\n");
    try repo.writeFile(io, "b", "x\ny\nzed\n");
    try repo.exec(io, &.{ "commit", "-q", "-am", "two", "-m", "Two's body." });
    try repo.exec(io, &.{ "branch", "side" });
    try repo.writeFile(io, "c", "c\n");
    try repo.exec(io, &.{ "add", "-A" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "three" });
    try repo.exec(io, &.{ "checkout", "-q", "side" });
    try repo.writeFile(io, "d", "d\n");
    try repo.exec(io, &.{ "add", "-A" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "four" });
    try repo.exec(io, &.{ "checkout", "-q", "main" });
}

const message = "Reworded\n\n# not kept\nWith a body.\n\n\n";

/// git's editor writes `message`.
fn useMessage(pair: *Pair, io: Io) !void {
    try pair.git.writeFile(io, ".git/relic-message", message);
    const editor = try testgit.fixtureCommand(pair.gpa, suite.path(.process_fixture), "copy-file .git/relic-message");
    defer pair.gpa.free(editor);
    try pair.env.put("GIT_EDITOR", editor);
}

fn same(pair: *Pair, io: Io, args: []const []const u8) !void {
    const gpa = pair.gpa;
    const left = try pair.git.run(io, args);
    defer gpa.free(left);
    const right = try pair.ours.run(io, args);
    defer gpa.free(right);
    std.testing.expectEqualStrings(left, right) catch |err| {
        std.debug.print("git {s} differs\n", .{args[0]});
        return err;
    };
}

/// Every ref, everything they reach, the index and the logs that move.
fn expectSame(pair: *Pair, io: Io) !void {
    try pair.ours.exec(io, &.{ "fsck", "--strict", "--no-progress", "--no-dangling" });
    try same(pair, io, &.{ "for-each-ref", "--format=%(refname) %(objectname)" });
    try same(pair, io, &.{ "rev-parse", "HEAD" });
    try same(pair, io, &.{ "ls-files", "--stage" });
    try same(pair, io, &.{ "log", "--all", "--topo-order", "--format=%H %P%n%an <%ae> %ad%n%cn <%ce> %cd%n%B", "--date=raw" });
    for ([_][]const u8{ "HEAD", "refs/heads/main", "refs/heads/side" }) |name| {
        try same(pair, io, &.{ "reflog", "show", "--format=%H %gn <%ge> %gd %gs", "--date=raw", name, "--" });
    }
}

fn printed(gpa: Allocator, updates: []const replay.Update) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    for (updates) |u| {
        var new: [64]u8 = undefined;
        var old: [64]u8 = undefined;
        try out.print(gpa, "update {s} {s} {s}\n", .{ u.ref, u.new.hex(&new), u.old.hex(&old) });
    }
    return out.toOwnedSlice(gpa);
}

test "history reword rewrites a message and moves the branches on and above it, or HEAD alone" {
    try testgit.eachRefFormat(struct {
        fn f(format: testgit.RefFormat) !void {
            const gpa = std.testing.allocator;
            const io = std.testing.io;
            var pair: Pair = undefined;
            try Pair.init(gpa, io, &pair, format, script);
            defer pair.deinit();
            try useMessage(&pair, io);
            var repo = try pair.open(io);
            defer repo.deinit(io);

            // A dry run first: nothing moves.
            const want = try pair.git.run(io, &.{ "history", "reword", "--dry-run", "main~1" });
            defer gpa.free(want);
            var dry = try rewrite.reword(gpa, io, &repo, .{ .commit = "main~1", .message = message }, .{ .who = who, .dry_run = true, .grants = .none });
            defer dry.deinit();
            const got = try printed(gpa, dry.updates);
            defer gpa.free(got);
            try std.testing.expectEqualStrings(want, got);
            try std.testing.expect(!dry.updated);

            try pair.git.exec(io, &.{ "history", "reword", "--update-refs=head", "main~1" });
            var head = try rewrite.reword(gpa, io, &repo, .{ .commit = "main~1", .message = message }, .{ .who = who, .update_refs = .head, .grants = .none });
            defer head.deinit();
            try expectSame(&pair, io);

            try pair.git.exec(io, &.{ "history", "reword", "side" });
            var branches = try rewrite.reword(gpa, io, &repo, .{ .commit = "side", .message = message }, .{ .who = who, .grants = .none });
            defer branches.deinit();
            try expectSame(&pair, io);

            try expect.failure(error.NotAncestorOfHead, rewrite.reword(gpa, io, &repo, .{ .commit = "side", .message = message }, .{ .who = who, .update_refs = .head, .grants = .none }));
            try expect.failure(error.EmptyMessage, rewrite.reword(gpa, io, &repo, .{ .commit = "side", .message = "# only a comment\n\n" }, .{ .who = who, .grants = .none }));
        }
    }.f);
}

test "history reword of the commit a shallow repository ends at leaves it a root commit, as git's" {
    try testgit.eachRefFormat(struct {
        fn f(format: testgit.RefFormat) !void {
            const gpa = std.testing.allocator;
            const io = std.testing.io;
            var pair: Pair = undefined;
            try Pair.init(gpa, io, &pair, format, script);
            defer pair.deinit();
            try useMessage(&pair, io);
            const boundary = try pair.git.run(io, &.{ "rev-parse", "main~1" });
            defer gpa.free(boundary);
            for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| try r.writeFile(io, ".git/shallow", boundary);
            try pair.git.exec(io, &.{ "history", "reword", "main~1" });
            var repo = try pair.open(io);
            defer repo.deinit(io);
            var outcome = try rewrite.reword(gpa, io, &repo, .{ .commit = "main~1", .message = message }, .{ .who = who, .grants = .none });
            defer outcome.deinit();
            try expectSame(&pair, io);
        }
    }.f);
}

test "history fixup merges what is staged into a commit, and drops one it leaves empty" {
    try testgit.eachRefFormat(struct {
        fn f(format: testgit.RefFormat) !void {
            const gpa = std.testing.allocator;
            const io = std.testing.io;
            var pair: Pair = undefined;
            try Pair.init(gpa, io, &pair, format, script);
            defer pair.deinit();
            try useMessage(&pair, io);
            var repo = try pair.open(io);
            defer repo.deinit(io);
            const both = [_]*testgit.Repo{ &pair.git, &pair.ours };

            try expect.failure(error.NothingStaged, rewrite.fixup(gpa, io, &repo, .{ .commit = "main~1" }, .{ .who = who, .grants = .none }));

            // `b`'s first line, which `two` did not touch, fixed in `two`,
            // with the message edited.
            for (both) |r| {
                try r.writeFile(io, "b", "X\ny\nzed\n");
                try r.exec(io, &.{ "add", "b" });
            }
            try pair.git.exec(io, &.{ "history", "fixup", "--reedit-message", "main~1" });
            var fixed = try rewrite.fixup(gpa, io, &repo, .{ .commit = "main~1", .message = message }, .{ .who = who, .grants = .none });
            defer fixed.deinit();
            try expectSame(&pair, io);

            // `a`'s change in `two` undone: `two` is left empty and dropped.
            for (both) |r| {
                try r.writeFile(io, "a", "1\n2\n3\n");
                try r.writeFile(io, "b", "x\ny\nz\n");
                try r.exec(io, &.{ "add", "a", "b" });
            }
            try pair.git.exec(io, &.{ "history", "fixup", "main~1" });
            var dropped = try rewrite.fixup(gpa, io, &repo, .{ .commit = "main~1" }, .{ .who = who, .grants = .none });
            defer dropped.deinit();
            try expectSame(&pair, io);

            // A staged change the commit conflicts with.
            for (both) |r| {
                try r.writeFile(io, "c", "see\n");
                try r.exec(io, &.{ "add", "c" });
            }
            try expect.failure(error.FixupConflicts, rewrite.fixup(gpa, io, &repo, .{ .commit = "main~1" }, .{ .who = who, .grants = .none }));
            pair.git.report_failures = false;
            try expect.failure(error.GitFailed, pair.git.exec(io, &.{ "history", "fixup", "main~1" }));
        }
    }.f);
}

test "history split makes a commit two, the picked changes first" {
    try testgit.eachRefFormat(struct {
        fn f(format: testgit.RefFormat) !void {
            const gpa = std.testing.allocator;
            const io = std.testing.io;
            var pair: Pair = undefined;
            try Pair.init(gpa, io, &pair, format, script);
            defer pair.deinit();
            try useMessage(&pair, io);
            var repo = try pair.open(io);
            defer repo.deinit(io);

            // `a`'s hunk picked, `b`'s left.
            const out = try testremote.gitInputEnv(gpa, io, pair.git.dir, &pair.env, &.{ "history", "split", "main~1" }, "y\nn\n", true);
            gpa.free(out);
            const tree_hex = try pair.git.run(io, &.{ "rev-parse", "main~2^{tree}" });
            defer gpa.free(tree_hex);
            const raw = try pair.git.run(io, &.{ "cat-file", "tree", std.mem.trimEnd(u8, tree_hex, "\n") });
            defer gpa.free(raw);
            const written = try testremote.gitInput(gpa, io, pair.ours.dir, &.{ "hash-object", "-t", "tree", "-w", "--stdin" }, raw);
            defer gpa.free(written);
            const first = try hash.Oid.parse(.sha1, std.mem.trimEnd(u8, written, "\n"));
            for ([_]struct { []const u8, anyerror }{ .{ "main~2^{tree}", error.SplitCommitEmpty }, .{ "main~1^{tree}", error.SplitMatchesOriginal } }) |case| {
                const hex = try pair.ours.run(io, &.{ "rev-parse", case[0] });
                defer gpa.free(hex);
                const tree = try hash.Oid.parse(.sha1, std.mem.trimEnd(u8, hex, "\n"));
                try expect.failure(case[1], rewrite.split(gpa, io, &repo, .{ .commit = "main~1", .first = tree, .messages = .{ message, message } }, .{ .who = who, .grants = .none }));
            }
            var split = try rewrite.split(gpa, io, &repo, .{ .commit = "main~1", .first = first, .messages = .{ message, message } }, .{ .who = who, .grants = .none });
            defer split.deinit();
            try expectSame(&pair, io);
        }
    }.f);
}

test "history refuses a merge among what it would replay" {
    try testgit.eachRefFormat(struct {
        fn f(format: testgit.RefFormat) !void {
            const gpa = std.testing.allocator;
            const io = std.testing.io;
            var pair: Pair = undefined;
            try Pair.init(gpa, io, &pair, format, script);
            defer pair.deinit();
            try useMessage(&pair, io);
            for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| try r.exec(io, &.{ "merge", "-q", "--no-edit", "side" });
            var repo = try pair.open(io);
            defer repo.deinit(io);
            try expect.failure(error.MergeCommit, rewrite.reword(gpa, io, &repo, .{ .commit = "main~2", .message = message }, .{ .who = who, .grants = .none }));
            pair.git.report_failures = false;
            try expect.failure(error.GitFailed, pair.git.exec(io, &.{ "history", "reword", "main~2" }));
            try expectSame(&pair, io);
        }
    }.f);
}

test "history drop takes a commit out, its descendants replayed onto its parent and the working tree following HEAD, as git 2.56's" {
    try testgit.eachRefFormat(struct {
        fn f(format: testgit.RefFormat) !void {
            const gpa = std.testing.allocator;
            const io = std.testing.io;
            var pair: Pair = undefined;
            try Pair.init(gpa, io, &pair, format, script);
            defer pair.deinit();
            var repo = try pair.open(io);
            defer repo.deinit(io);
            pair.git.report_failures = false;

            // A change in the way of the working tree's move refuses it
            // all, before any ref moves.
            for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| try r.writeFile(io, "a", "1\n2\nthree, edited\n");
            try expect.failure(error.GitFailed, pair.git.exec(io, &.{ "history", "drop", "main~1" }));
            if (rewrite.drop(gpa, io, &repo, .{ .commit = "main~1" }, .{ .who = who, .grants = .none })) |refused| {
                var outcome = refused;
                outcome.deinit();
                return error.TestUnexpectedResult;
            } else |_| {}
            try expectSame(&pair, io);
            for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| try r.exec(io, &.{ "checkout", "--", "a" });

            // A root has no parent to replay onto; a merge is refused.
            try expect.failure(error.GitFailed, pair.git.exec(io, &.{ "history", "drop", "main~2" }));
            try expect.failure(error.CannotDropRoot, rewrite.drop(gpa, io, &repo, .{ .commit = "main~2" }, .{ .who = who, .grants = .none }));

            // A dry run prints what would move and moves nothing.
            const want = try pair.git.run(io, &.{ "history", "drop", "--dry-run", "main~1" });
            defer gpa.free(want);
            var dry = try rewrite.drop(gpa, io, &repo, .{ .commit = "main~1" }, .{ .who = who, .dry_run = true, .grants = .none });
            defer dry.deinit();
            const got = try printed(gpa, dry.updates);
            defer gpa.free(got);
            try std.testing.expectEqualStrings(want, got);
            try std.testing.expect(!dry.updated);
            try expectSame(&pair, io);

            try pair.git.exec(io, &.{ "history", "drop", "main~1" });
            var dropped = try rewrite.drop(gpa, io, &repo, .{ .commit = "main~1" }, .{ .who = who, .grants = .none });
            defer dropped.deinit();
            try expectSame(&pair, io);
            try same(&pair, io, &.{ "status", "--porcelain=v1", "--untracked-files=all" });
            for ([_][]const u8{ "a", "b", "c" }) |path| try same(&pair, io, &.{ "hash-object", path });

            for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| try r.exec(io, &.{ "merge", "-q", "--no-edit", "side" });
            try expect.failure(error.GitFailed, pair.git.exec(io, &.{ "history", "drop", "main" }));
            try expect.failure(error.MergeCommit, rewrite.drop(gpa, io, &repo, .{ .commit = "main" }, .{ .who = who, .grants = .none }));
        }
    }.f);
}

test "history drop of the tip moving HEAD alone leaves the dropped change staged, as git 2.56's" {
    try testgit.eachRefFormat(struct {
        fn f(format: testgit.RefFormat) !void {
            const gpa = std.testing.allocator;
            const io = std.testing.io;
            for ([_]bool{ false, true }) |detached| {
                var pair: Pair = undefined;
                try Pair.init(gpa, io, &pair, format, script);
                defer pair.deinit();
                if (detached) for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| try r.exec(io, &.{ "checkout", "-q", "--detach" });
                var repo = try pair.open(io);
                defer repo.deinit(io);
                try pair.git.exec(io, &.{ "history", "drop", "--update-refs=head", "HEAD" });
                var dropped = try rewrite.drop(gpa, io, &repo, .{ .commit = "HEAD" }, .{ .who = who, .update_refs = .head, .grants = .none });
                defer dropped.deinit();
                try std.testing.expect(dropped.updated);
                try expectSame(&pair, io);
                try same(&pair, io, &.{ "status", "--porcelain=v1", "--untracked-files=all" });
            }
        }
    }.f);
}

/// `main`: a filtered file as its filter stores it, `two` changing it,
/// `three`.
fn filteredScript(io: Io, repo: *testgit.Repo) anyerror!void {
    try repo.writeFile(io, ".gitattributes", "*.up filter=up\n");
    try repo.writeFile(io, "a.up", "ONE\n");
    try repo.exec(io, &.{ "add", "-A" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "base" });
    try repo.writeFile(io, "a.up", "TWO\n");
    try repo.exec(io, &.{ "commit", "-q", "-am", "two" });
    try repo.exec(io, &.{ "branch", "side" });
    try repo.writeFile(io, "c", "c\n");
    try repo.exec(io, &.{ "add", "-A" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "three" });
}

test "history drop writes the working tree through its required filter, as git 2.56's, and moves no ref where that cannot run" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const clean = try testgit.fixtureCommand(gpa, suite.path(.process_fixture), "upper");
    defer gpa.free(clean);
    const smudge = try testgit.fixtureCommand(gpa, suite.path(.process_fixture), "lower");
    defer gpa.free(smudge);
    var pair: Pair = undefined;
    try Pair.init(gpa, io, &pair, .files, filteredScript);
    defer pair.deinit();
    for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| {
        try r.setConfig(io, "filter.up.clean", clean);
        try r.setConfig(io, "filter.up.smudge", smudge);
        try r.setConfig(io, "filter.up.required", "true");
    }
    var repo = try pair.open(io);
    defer repo.deinit(io);
    try expect.failure(error.UnsupportedAttribute, rewrite.drop(gpa, io, &repo, .{ .commit = "main~1" }, .{ .who = who, .grants = .none }));
    try expectSame(&pair, io);

    var drivers = try repo.loadFilters(io, .{});
    defer drivers.deinit(io);
    const programs: program.Programs = .{ .environ = &pair.env };
    var dropped = try rewrite.drop(gpa, io, &repo, .{ .commit = "main~1" }, .{ .who = who, .grants = .{ .programs = programs, .hooks = null, .filters = .{ .drivers = &drivers } } });
    defer dropped.deinit();
    try pair.git.exec(io, &.{ "history", "drop", "main~1" });
    try expectSame(&pair, io);
    try same(&pair, io, &.{ "status", "--porcelain=v1", "--untracked-files=all" });
    try same(&pair, io, &.{ "hash-object", "--no-filters", "a.up" });
}

/// `replay_test.storedBeforeFilter`, with a change to `f` staged as the
/// filter stores it.
fn stagedScript(io: Io, repo: *testgit.Repo) anyerror!void {
    try replay_test.storedBeforeFilter(io, repo);
    try repo.exec(io, &.{ "branch", "side" });
    try repo.writeFile(io, "f", "ONE\nTWO, STAGED\nTHREE\nFOUR\nFIVE\nSIX\n");
    try repo.exec(io, &.{ "add", "f" });
}

test "history fixup with merge.renormalize merges the staged change and the descendants through the filters, as git 2.56.1's does, and not without it" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    for ([_]bool{ false, true }) |renormalize| {
        var pair: Pair = undefined;
        try Pair.init(gpa, io, &pair, .files, stagedScript);
        defer pair.deinit();
        for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| try replay_test.filterAndRenormalize(io, r, renormalize);
        // git 2.56.1 honours the setting here: without it the fixup would
        // conflict. A git that says otherwise fails this line.
        pair.git.report_failures = false;
        var ran = try pair.git.capture(io, &.{ "history", "fixup", "main~1" });
        defer ran.deinit(gpa);
        try expect.equal(renormalize, ran.code == 0);

        var repo = try pair.open(io);
        defer repo.deinit(io);
        var drivers = try repo.loadFilters(io, .{});
        defer drivers.deinit(io);
        const options: rewrite.Options = .{ .who = who, .grants = .{ .programs = .{ .environ = &pair.env }, .hooks = null, .filters = .{ .drivers = &drivers } } };
        if (renormalize) {
            var fixed = try rewrite.fixup(gpa, io, &repo, .{ .commit = "main~1" }, options);
            defer fixed.deinit();
            try expect.equal(null, fixed.stopped);
        } else try expect.failure(error.FixupConflicts, rewrite.fixup(gpa, io, &repo, .{ .commit = "main~1" }, options));
        try expectSame(&pair, io);
    }
}
