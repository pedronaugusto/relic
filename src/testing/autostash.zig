//! The autostash against git's: `merge --autostash` and `rebase
//! --autostash`, with `stash create` and `stash store` under them.
//!
//! Each test builds its fixture twice, as `history.zig` does, leaves the
//! same changes in both working trees, and runs git in one copy and this
//! package in the other. The stash an operation makes is the same commit on
//! both sides, so what is compared is everything git reads back, the stash
//! list among it. Where an operation stops, each side finishes the other's.

const std = @import("std");
const expect = @import("shakedown").expect;
const Io = std.Io;
const Allocator = std.mem.Allocator;

const testgit = @import("git.zig");
const history = @import("history.zig");
const hash = @import("../hash/hash.zig");
const repo_mod = @import("../repo/repo.zig");
const merging = @import("../commit/merging.zig");
const rebase = @import("../rebase/rebase.zig");
const stash = @import("../commit/stash.zig");
const commit_mod = @import("../commit/commit.zig");

const Oid = hash.Oid;
const Pair = history.Pair;
const who = history.who;
const expectSameState = history.expectSameState;
const gitMayFail = history.gitMayFail;

/// `a`, `b` and `c` from one base. `topic` changes `a`'s last line; `main`
/// changes `a`'s first line and `c`; `clash` changes `c` as `main` does
/// not. `behind` stays at the base.
fn script(io: Io, repo: *testgit.Repo) anyerror!void {
    try repo.writeFile(io, "a", "1\n2\n3\n");
    try repo.writeFile(io, "b", "b\n");
    try repo.writeFile(io, "c", "c\n");
    try repo.exec(io, &.{ "add", "-A" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "base" });
    try repo.exec(io, &.{ "branch", "behind" });
    try repo.exec(io, &.{ "checkout", "-q", "-b", "topic" });
    try repo.writeFile(io, "a", "1\n2\nthree\n");
    try repo.exec(io, &.{ "commit", "-q", "-am", "topic a" });
    try repo.exec(io, &.{ "checkout", "-q", "-b", "clash", "main" });
    try repo.writeFile(io, "c", "clash\n");
    try repo.exec(io, &.{ "commit", "-q", "-am", "clash c" });
    try repo.exec(io, &.{ "checkout", "-q", "main" });
    try repo.writeFile(io, "a", "one\n2\n3\n");
    try repo.writeFile(io, "c", "main\n");
    try repo.exec(io, &.{ "commit", "-q", "-am", "main a c" });
}

const merge_state = [_][]const u8{ "MERGE_HEAD", "MERGE_MSG", "MERGE_MODE", "ORIG_HEAD", "AUTO_MERGE", "MERGE_AUTOSTASH" };

const rebase_state = [_][]const u8{
    "rebase-merge/autostash",      "rebase-merge/done", "rebase-merge/git-rebase-todo",
    "rebase-merge/head-name",      "rebase-merge/onto", "rebase-merge/orig-head",
    "rebase-merge/stopped-sha",    "REBASE_HEAD",       "ORIG_HEAD",
    "rebase-merge/rewritten-list", "MERGE_AUTOSTASH",
};

/// The same edits in both working trees.
fn bothWrite(pair: *Pair, io: Io, path: []const u8, bytes: []const u8) !void {
    for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| try r.writeFile(io, path, bytes);
}

fn both(pair: *Pair, io: Io, args: []const []const u8) !void {
    for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| try r.exec(io, args);
}

fn oidOf(gpa: Allocator, io: Io, repo: *testgit.Repo, rev: []const u8) !Oid {
    const text = try repo.line(io, &.{ "rev-parse", rev });
    defer gpa.free(text);
    return Oid.parse(.sha1, text);
}

/// Merge `name` here, with the autostash asked for.
fn mergeHere(pair: *Pair, io: Io, name: []const u8, options: merging.Options) !merging.Outcome {
    var repo = try pair.open(io);
    defer repo.deinit(io);
    const target = try merging.resolve(pair.gpa, io, &repo, name);
    return merging.start(pair.gpa, io, &repo, target, options);
}

fn rebaseHere(pair: *Pair, io: Io, upstream: []const u8, options: rebase.Options) !rebase.Outcome {
    var repo = try pair.open(io);
    defer repo.deinit(io);
    var given = options;
    given.onto_name = upstream;
    return rebase.start(pair.gpa, io, &repo, try oidOf(pair.gpa, io, &pair.ours, upstream), given);
}

test "a merge puts the changes in its way aside and brings them back, applied or kept on the list, as git's does" {
    try testgit.eachRefFormat(struct {
        fn inFormat(format: testgit.RefFormat) !void {
            const gpa = std.testing.allocator;
            const io = std.testing.io;
            var pair: Pair = undefined;
            try Pair.init(gpa, io, &pair, format, script);
            defer pair.deinit();
            const logs = [_][]const u8{ "HEAD", "refs/heads/main", "refs/stash" };

            // A change the merge does not touch, and a staged one: both come
            // back, the staged one unstaged as `git stash apply` leaves it.
            try bothWrite(&pair, io, "b", "dirty\n");
            try bothWrite(&pair, io, "c", "staged\n");
            try both(&pair, io, &.{ "add", "c" });
            try pair.git.exec(io, &.{ "merge", "--autostash", "--no-edit", "topic" });
            {
                var outcome = try mergeHere(&pair, io, "topic", .{ .who = who, .autostash = true, .grants = .none });
                defer outcome.deinit();
                try expect.equal(merging.Outcome.Result.merged, outcome.result);
                try std.testing.expect(outcome.autostash != null);
                try expect.equal(stash.Restored.applied, outcome.restored.?);
            }
            try expectSameState(&pair, io, &merge_state, &logs);

            // One that conflicts with what the merge brought: kept on the
            // list, its conflict in the working tree.
            try both(&pair, io, &.{ "reset", "-q", "--hard", "main~1" });
            try bothWrite(&pair, io, "a", "one\n2\nmine\n");
            try pair.git.exec(io, &.{ "merge", "--autostash", "--no-edit", "topic" });
            {
                var outcome = try mergeHere(&pair, io, "topic", .{ .who = who, .autostash = true, .grants = .none });
                defer outcome.deinit();
                try expect.equal(stash.Restored.conflicted, outcome.restored.?);
            }
            try expectSameState(&pair, io, &merge_state, &logs);

            // A fast-forward, by `merge.autoStash`.
            try both(&pair, io, &.{ "reset", "-q", "--hard" });
            try both(&pair, io, &.{ "checkout", "-q", "behind" });
            try both(&pair, io, &.{ "config", "merge.autoStash", "true" });
            try bothWrite(&pair, io, "b", "dirty again\n");
            try pair.git.exec(io, &.{ "merge", "topic" });
            {
                var outcome = try mergeHere(&pair, io, "topic", .{ .who = who, .grants = .none });
                defer outcome.deinit();
                try expect.equal(merging.Outcome.Result.fast_forward, outcome.result);
                try expect.equal(stash.Restored.applied, outcome.restored.?);
            }
            try expectSameState(&pair, io, &merge_state, &.{ "HEAD", "refs/heads/behind", "refs/stash" });

            // Nothing to merge: nothing put aside.
            try pair.git.exec(io, &.{ "merge", "topic" });
            {
                var outcome = try mergeHere(&pair, io, "topic", .{ .who = who, .grants = .none });
                defer outcome.deinit();
                try expect.equal(merging.Outcome.Result.up_to_date, outcome.result);
                try std.testing.expect(outcome.autostash == null);
            }
            try expectSameState(&pair, io, &merge_state, &.{ "HEAD", "refs/heads/behind", "refs/stash" });

            // A value that is no boolean: git dies, and nothing moves.
            try both(&pair, io, &.{ "config", "merge.autoStash", "maybe" });
            try gitMayFail(io, &pair.git, &.{ "merge", "main" });
            try expect.failure(error.NotABoolean, mergeHere(&pair, io, "main", .{ .who = who, .grants = .none }));
            try expectSameState(&pair, io, &merge_state, &.{ "HEAD", "refs/heads/behind", "refs/stash" });
        }
    }.inFormat);
}

/// `d/b/f` and `e` in `main`; `topic` changes `z` and adds `n`.
fn turningScript(io: Io, repo: *testgit.Repo) anyerror!void {
    for ([_][]const u8{ "d/b/f", "e", "z" }) |path| try repo.writeFile(io, path, "head\n");
    try repo.exec(io, &.{ "add", "-A" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "base" });
    try repo.exec(io, &.{ "checkout", "-q", "-b", "topic" });
    try repo.writeFile(io, "z", "topic\n");
    try repo.writeFile(io, "n", "topic\n");
    try repo.exec(io, &.{ "add", "-A" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "topic" });
    try repo.exec(io, &.{ "checkout", "-q", "main" });
}

test "an autostash with a file staged where a directory was, and the other way round, comes back into an index that holds one of them, as git's does" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const Ends = enum { merged, conflicted, refused };
    for (std.enums.values(Ends)) |ends| {
        errdefer std.debug.print("{t}\n", .{ends});
        var pair: Pair = undefined;
        try Pair.init(gpa, io, &pair, .files, turningScript);
        defer pair.deinit();
        for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| {
            try r.dir.deleteTree(io, "d/b");
            try r.dir.deleteFile(io, "e");
            try r.writeFile(io, "d/b", "own\n");
            try r.writeFile(io, "e/f", "own\n");
            try r.exec(io, &.{ "add", "-A" });
            // Not the stash's: the merge is refused for it.
            if (ends == .refused) try r.writeFile(io, "n", "mine\n");
            if (ends == .conflicted) try r.writeFile(io, "z", "mine\n");
        }
        const args = [_][]const u8{ "merge", "--autostash", "--no-edit", "topic" };
        if (ends == .refused) try gitMayFail(io, &pair.git, &args) else try pair.git.exec(io, &args);
        const options: merging.Options = .{ .who = who, .autostash = true, .grants = .none };
        if (ends == .refused) {
            try expect.failure(error.UntrackedWouldBeOverwritten, mergeHere(&pair, io, "topic", options));
        } else {
            var outcome = try mergeHere(&pair, io, "topic", options);
            defer outcome.deinit();
            try expect.equal(if (ends == .merged) stash.Restored.applied else .conflicted, outcome.restored.?);
        }
        try expectSameState(&pair, io, &.{}, &.{ "HEAD", "refs/heads/main" });
    }
}

/// Nothing is on `ours`' list but an autostash whose index has `staged` at
/// `b`; it is dropped, so that the list is as git left its own.
fn expectKeptOnce(io: Io, ours: *testgit.Repo, staged: []const u8) !void {
    const gpa = std.testing.allocator;
    const listed = try ours.run(io, &.{ "stash", "list", "--format=%gs" });
    defer gpa.free(listed);
    try std.testing.expectEqualStrings("autostash\n", listed);
    const held = try ours.run(io, &.{ "show", "stash@{0}^2:b" });
    defer gpa.free(held);
    try std.testing.expectEqualStrings(staged, held);
    try ours.exec(io, &.{ "stash", "drop", "-q" });
}

test "an autostash whose index has a content nothing else has comes back as git's does and stays on the list, and any other goes" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const End = enum { merged, forwarded, refused, aborted, squashed, rebased };
    const Work = struct { staged: []const u8, file: ?[]const u8, kept: bool };
    for (std.enums.values(End)) |end| for ([_]Work{
        .{ .staged = "staged\n", .file = "mine\n", .kept = true },
        .{ .staged = "staged\n", .file = "b\n", .kept = true },
        .{ .staged = "staged\n", .file = null, .kept = true },
        .{ .staged = "staged\n", .file = "staged\n", .kept = false },
        .{ .staged = "b\n", .file = "mine\n", .kept = false },
        // `HEAD` has it, in `c`.
        .{ .staged = "main\n", .file = "mine\n", .kept = false },
    }) |work| {
        if (end == .forwarded and std.mem.eql(u8, work.staged, "main\n")) continue;
        errdefer std.debug.print("{t}: {s} staged, {s} in the file\n", .{ end, work.staged, work.file orelse "(gone)" });
        var pair: Pair = undefined;
        try Pair.init(gpa, io, &pair, .files, script);
        defer pair.deinit();
        const target = if (end == .aborted) "clash" else "topic";
        for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| {
            if (end == .forwarded) try r.exec(io, &.{ "checkout", "-q", "behind" });
            if (end == .rebased) try r.exec(io, &.{ "checkout", "-q", "topic" });
            if (end == .refused) {
                // Not the stash's, and in the merge's way.
                try r.exec(io, &.{ "checkout", "-q", "topic" });
                try r.writeFile(io, "n", "topic\n");
                try r.exec(io, &.{ "add", "n" });
                try r.exec(io, &.{ "commit", "-q", "-m", "topic n" });
                try r.exec(io, &.{ "checkout", "-q", "main" });
                try r.writeFile(io, "n", "untracked\n");
            }
            try r.writeFile(io, "b", work.staged);
            try r.exec(io, &.{ "add", "b" });
            if (work.file) |bytes| try r.writeFile(io, "b", bytes) else try r.dir.deleteFile(io, "b");
        }

        const options: merging.Options = .{ .who = who, .autostash = true, .grants = .none };
        const restored: ?stash.Restored = switch (end) {
            .merged, .forwarded => done: {
                try pair.git.exec(io, &.{ "merge", "--autostash", "--no-edit", target });
                var outcome = try mergeHere(&pair, io, target, options);
                defer outcome.deinit();
                break :done outcome.restored.?;
            },
            .refused => done: {
                try gitMayFail(io, &pair.git, &.{ "merge", "--autostash", "--no-edit", target });
                try expect.failure(error.UntrackedWouldBeOverwritten, mergeHere(&pair, io, target, options));
                break :done null;
            },
            .aborted => done: {
                try gitMayFail(io, &pair.git, &.{ "merge", "--autostash", "--no-edit", target });
                var outcome = try mergeHere(&pair, io, target, options);
                defer outcome.deinit();
                try expect.equal(merging.Outcome.Result.conflicted, outcome.result);
                try pair.git.exec(io, &.{ "merge", "--abort" });
                var repo = try pair.open(io);
                defer repo.deinit(io);
                break :done (try merging.abort(gpa, io, &repo, .{ .who = who, .grants = .none })).?;
            },
            .squashed => done: {
                try both(&pair, io, &.{ "merge", "-q", "--squash", "--autostash", target });
                try pair.git.exec(io, &.{ "commit", "-q", "-m", "squashed" });
                var repo = try pair.open(io);
                defer repo.deinit(io);
                break :done (try commit_mod.commit(io, &repo, .{ .author = who, .committer = who, .message = "squashed" }, .{ .grants = .none })).restored.?;
            },
            .rebased => done: {
                try pair.git.exec(io, &.{ "rebase", "--autostash", "main" });
                var outcome = try rebaseHere(&pair, io, "main", .{ .who = who, .autostash = true, .grants = .none });
                defer outcome.deinit();
                break :done outcome.restored.?;
            },
        };
        if (restored) |what| try expect.equal(if (work.kept) stash.Restored.applied_and_stored else .applied, what);
        if (work.kept) try expectKeptOnce(io, &pair.ours, work.staged);
        // Before it refuses, git writes `ORIG_HEAD`.
        const state: []const []const u8 = if (end == .refused) &.{"MERGE_AUTOSTASH"} else &(merge_state ++ .{"SQUASH_MSG"});
        try expectSameState(&pair, io, state, &.{ "HEAD", "refs/heads/main", "refs/stash" });
    };
}

// On purpose not git's, and in the README: git's own reset, in the
// `stash apply --index` it runs here, makes `ORIG_HEAD` the new head and,
// after a merge, leaves the autostash on the list too.
test "an autostash that comes back with its index leaves ORIG_HEAD where the merge or rebase began, HEAD's log and the stash list alone" {
    try testgit.eachRefFormat(struct {
        fn inFormat(format: testgit.RefFormat) !void {
            const gpa = std.testing.allocator;
            const io = std.testing.io;
            for ([_]enum { merged, forwarded, rebased }{ .merged, .forwarded, .rebased }) |end| {
                errdefer std.debug.print("{t}\n", .{end});
                var pair: Pair = undefined;
                try Pair.init(gpa, io, &pair, format, script);
                defer pair.deinit();
                const ours = &pair.ours;
                switch (end) {
                    .merged => {},
                    .forwarded => try ours.exec(io, &.{ "checkout", "-q", "behind" }),
                    .rebased => try ours.exec(io, &.{ "checkout", "-q", "topic" }),
                }
                try ours.exec(io, &.{ "config", "stash.index", "true" });
                const before = try oidOf(gpa, io, ours, "HEAD");
                try ours.writeFile(io, "b", "staged\n");
                try ours.exec(io, &.{ "add", "b" });
                switch (end) {
                    .merged, .forwarded => {
                        var outcome = try mergeHere(&pair, io, "topic", .{ .who = who, .autostash = true, .grants = .none });
                        defer outcome.deinit();
                        try expect.equal(stash.Restored.applied, outcome.restored.?);
                    },
                    .rebased => {
                        var outcome = try rebaseHere(&pair, io, "main", .{ .who = who, .autostash = true, .grants = .none });
                        defer outcome.deinit();
                        try expect.equal(stash.Restored.applied, outcome.restored.?);
                    },
                }
                // Staged again: it did come back with its index.
                const staged = try ours.run(io, &.{ "diff", "--cached", "--name-only" });
                defer gpa.free(staged);
                try std.testing.expectEqualStrings("b\n", staged);
                try std.testing.expect(!before.eql(try oidOf(gpa, io, ours, "HEAD")));
                try std.testing.expect(before.eql(try oidOf(gpa, io, ours, "ORIG_HEAD")));
                const logged = try ours.line(io, &.{ "log", "-g", "-1", "--format=%gs", "HEAD" });
                defer gpa.free(logged);
                try std.testing.expect(std.mem.startsWith(u8, logged, if (end == .rebased) "rebase (finish)" else "merge topic"));
                const listed = try ours.run(io, &.{ "stash", "list" });
                defer gpa.free(listed);
                try std.testing.expectEqualStrings("", listed);
            }
        }
    }.inFormat);
}

test "a stopped merge keeps its autostash in MERGE_AUTOSTASH until either side commits or aborts it" {
    try testgit.eachRefFormat(struct {
        fn inFormat(format: testgit.RefFormat) !void {
            const gpa = std.testing.allocator;
            const io = std.testing.io;
            var pair: Pair = undefined;
            try Pair.init(gpa, io, &pair, format, script);
            defer pair.deinit();
            const logs = [_][]const u8{ "HEAD", "refs/heads/main", "refs/stash" };
            const start = try pair.git.line(io, &.{ "rev-parse", "main" });
            defer gpa.free(start);

            for ([_]bool{ false, true }) |aborting| {
                try bothWrite(&pair, io, "b", "dirty\n");
                try gitMayFail(io, &pair.git, &.{ "merge", "--autostash", "clash" });
                {
                    var outcome = try mergeHere(&pair, io, "clash", .{ .who = who, .autostash = true, .grants = .none });
                    defer outcome.deinit();
                    try expect.equal(merging.Outcome.Result.conflicted, outcome.result);
                    try std.testing.expect(outcome.restored == null);
                }
                try expectSameState(&pair, io, &merge_state, &logs);

                // Each side finishes the merge the other started.
                if (aborting) {
                    try pair.ours.exec(io, &.{ "merge", "--abort" });
                    var repo = try repo_mod.Repository.open(gpa, io, pair.git.dir, .{});
                    defer repo.deinit(io);
                    try expect.equal(stash.Restored.applied, (try merging.abort(gpa, io, &repo, .{ .who = who, .grants = .none })).?);
                } else {
                    try bothWrite(&pair, io, "c", "resolved\n");
                    try both(&pair, io, &.{ "add", "c" });
                    try pair.ours.exec(io, &.{ "commit", "-q", "--no-edit" });
                    var repo = try repo_mod.Repository.open(gpa, io, pair.git.dir, .{});
                    defer repo.deinit(io);
                    const concluded = try merging.conclude(gpa, io, &repo, .{ .who = who, .cleanup = .whitespace, .grants = .none });
                    try expect.equal(stash.Restored.applied, concluded.restored.?);
                }
                try expectSameState(&pair, io, &merge_state, &logs);
                try both(&pair, io, &.{ "reset", "-q", "--hard", start });
            }
        }
    }.inFormat);
}

test "a rebase puts the changes in its way aside and brings them back where git's does" {
    try testgit.eachRefFormat(struct {
        fn inFormat(format: testgit.RefFormat) !void {
            const gpa = std.testing.allocator;
            const io = std.testing.io;
            var pair: Pair = undefined;
            try Pair.init(gpa, io, &pair, format, script);
            defer pair.deinit();
            const logs = [_][]const u8{ "HEAD", "refs/heads/topic", "refs/stash" };
            try both(&pair, io, &.{ "checkout", "-q", "topic" });
            const start = try pair.git.line(io, &.{ "rev-parse", "topic" });
            defer gpa.free(start);

            // Applied at the end.
            try bothWrite(&pair, io, "b", "dirty\n");
            try pair.git.exec(io, &.{ "rebase", "--autostash", "main" });
            {
                var outcome = try rebaseHere(&pair, io, "main", .{ .who = who, .autostash = true, .grants = .none });
                defer outcome.deinit();
                try expect.equal(rebase.Outcome.Result.done, outcome.result);
                try std.testing.expect(outcome.autostash != null);
                try expect.equal(stash.Restored.applied, outcome.restored.?);
            }
            try expectSameState(&pair, io, &rebase_state, &logs);

            // Already there, by `rebase.autoStash`: put aside and given back.
            try both(&pair, io, &.{ "config", "rebase.autoStash", "true" });
            try pair.git.exec(io, &.{ "rebase", "main" });
            {
                var outcome = try rebaseHere(&pair, io, "main", .{ .who = who, .grants = .none });
                defer outcome.deinit();
                try expect.equal(rebase.Outcome.Result.up_to_date, outcome.result);
                try expect.equal(stash.Restored.applied, outcome.restored.?);
            }
            try expectSameState(&pair, io, &rebase_state, &logs);

            // A change the replayed commits conflict with: kept on the list.
            try both(&pair, io, &.{ "reset", "-q", "--hard", start });
            try bothWrite(&pair, io, "a", "uno\n2\nthree\n");
            try pair.git.exec(io, &.{ "rebase", "main" });
            {
                var outcome = try rebaseHere(&pair, io, "main", .{ .who = who, .grants = .none });
                defer outcome.deinit();
                try expect.equal(stash.Restored.conflicted, outcome.restored.?);
            }
            try expectSameState(&pair, io, &rebase_state, &logs);

            // A sheet left empty: nothing to do, the work given back, and no
            // state left.
            try both(&pair, io, &.{ "reset", "-q", "--hard", start });
            try bothWrite(&pair, io, "b", "dirty\n");
            try history.gitRebaseInteractive(io, &pair.git, "", &.{ "--autostash", "main" });
            try expect.failure(error.NothingToDo, rebaseHere(&pair, io, "main", .{ .who = who, .autostash = true, .todo = "", .grants = .none }));
            try expectSameState(&pair, io, &rebase_state, &logs);

            // A value that is no boolean: git dies before anything is put
            // aside.
            try both(&pair, io, &.{ "reset", "-q", "--hard", start });
            try bothWrite(&pair, io, "b", "dirty\n");
            try both(&pair, io, &.{ "config", "rebase.autoStash", "maybe" });
            try gitMayFail(io, &pair.git, &.{ "rebase", "main" });
            try expect.failure(error.NotABoolean, rebaseHere(&pair, io, "main", .{ .who = who, .grants = .none }));
            try expectSameState(&pair, io, &rebase_state, &logs);
        }
    }.inFormat);
}

test "a stopped rebase keeps its autostash in rebase-merge until either side continues, aborts or quits it" {
    try testgit.eachRefFormat(struct {
        fn inFormat(format: testgit.RefFormat) !void {
            const gpa = std.testing.allocator;
            const io = std.testing.io;
            var pair: Pair = undefined;
            try Pair.init(gpa, io, &pair, format, script);
            defer pair.deinit();
            const logs = [_][]const u8{ "HEAD", "refs/heads/clash", "refs/stash" };
            try both(&pair, io, &.{ "checkout", "-q", "clash" });
            const start = try pair.git.line(io, &.{ "rev-parse", "clash" });
            defer gpa.free(start);

            for ([_][]const u8{ "--continue", "--abort", "--quit" }) |how| {
                try bothWrite(&pair, io, "b", "dirty\n");
                try gitMayFail(io, &pair.git, &.{ "rebase", "--autostash", "main" });
                {
                    var outcome = try rebaseHere(&pair, io, "main", .{ .who = who, .autostash = true, .grants = .none });
                    defer outcome.deinit();
                    try expect.equal(rebase.Stop.conflict, outcome.stopped.?);
                }
                try expectSameState(&pair, io, &rebase_state, &logs);

                // Each side finishes the rebase the other started.
                var repo = try repo_mod.Repository.open(gpa, io, pair.git.dir, .{});
                defer repo.deinit(io);
                if (std.mem.eql(u8, how, "--continue")) {
                    try bothWrite(&pair, io, "c", "resolved\n");
                    try both(&pair, io, &.{ "add", "c" });
                    try pair.ours.exec(io, &.{ "rebase", "--continue" });
                    var outcome = try rebase.proceed(gpa, io, &repo, .{ .who = who, .grants = .none });
                    defer outcome.deinit();
                    try expect.equal(stash.Restored.applied, outcome.restored.?);
                } else if (std.mem.eql(u8, how, "--abort")) {
                    try pair.ours.exec(io, &.{ "rebase", "--abort" });
                    try expect.equal(stash.Restored.applied, (try rebase.abort(gpa, io, &repo, .{ .who = who, .grants = .none })).?);
                } else {
                    try pair.ours.exec(io, &.{ "rebase", "--quit" });
                    try expect.equal(stash.Restored.stored, (try rebase.quit(gpa, io, &repo, .{ .who = who, .grants = .none })).?);
                }
                try expectSameState(&pair, io, &rebase_state, &logs);
                try both(&pair, io, &.{ "reset", "-q", "--hard", start });
            }
        }
    }.inFormat);
}

test "stash create and store make and list what git's do, and store refuses a commit that is no stash" {
    try testgit.eachRefFormat(struct {
        fn inFormat(format: testgit.RefFormat) !void {
            const gpa = std.testing.allocator;
            const io = std.testing.io;
            var pair: Pair = undefined;
            try Pair.init(gpa, io, &pair, format, script);
            defer pair.deinit();

            try bothWrite(&pair, io, "b", "dirty\n");
            const by_git = try pair.git.line(io, &.{ "stash", "create", "kept for later" });
            defer gpa.free(by_git);
            try pair.git.exec(io, &.{ "stash", "store", "-m", "kept", by_git });
            {
                var repo = try pair.open(io);
                defer repo.deinit(io);
                const made = (try stash.create(io, &repo, .{ .who = who, .message = "kept for later", .grants = .none })).?;
                var hex: [hash.max_hex_len]u8 = undefined;
                try std.testing.expectEqualStrings(by_git, made.hex(&hex));
                try stash.store(io, &repo, made, .{ .who = who, .message = "kept", .hooks = null });
                const head = try oidOf(gpa, io, &pair.ours, "HEAD");
                try expect.failure(error.NotAStash, stash.store(io, &repo, head, .{ .who = who, .hooks = null }));
            }
            // `create` leaves the working tree as it was.
            try expectSameState(&pair, io, &.{}, &.{"refs/stash"});
        }
    }.inFormat);
}

test "a commit brings back the MERGE_AUTOSTASH a squashed merge left, as git commit does" {
    try testgit.eachRefFormat(struct {
        fn inFormat(format: testgit.RefFormat) !void {
            const gpa = std.testing.allocator;
            const io = std.testing.io;
            var pair: Pair = undefined;
            try Pair.init(gpa, io, &pair, format, script);
            defer pair.deinit();

            try bothWrite(&pair, io, "b", "dirty\n");
            try both(&pair, io, &.{ "merge", "-q", "--squash", "--autostash", "topic" });
            try pair.git.exec(io, &.{ "commit", "-q", "-m", "squashed" });
            {
                var repo = try pair.open(io);
                defer repo.deinit(io);
                const outcome = try commit_mod.commit(io, &repo, .{ .author = who, .committer = who, .message = "squashed" }, .{ .grants = .none });
                try expect.equal(stash.Restored.applied, outcome.restored.?);
            }
            try expectSameState(&pair, io, &(merge_state ++ .{"SQUASH_MSG"}), &.{ "HEAD", "refs/heads/main", "refs/stash" });
        }
    }.inFormat);
}
