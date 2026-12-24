//! `rebase` with `rebase_merges` against git 2.55's `git rebase
//! --rebase-merges`: the sheet `plan` writes is the one git gives its
//! editor, and the rebase leaves the commits, refs and logs git's leaves.
//!
//! The branch has the shapes git's sheet has words for: two topics leaving
//! one commit (a `branch-point`), merged under a branch's name and under a
//! message's once the branch is gone, a cousin that left from upstream, an
//! octopus, and a commit upstream already has by patch id.

const std = @import("std");
const expect = @import("shakedown").expect;
const Io = std.Io;

const testgit = @import("git.zig");
const suite = @import("helpers.zig");
const history = @import("history.zig");
const rebase = @import("../rebase/rebase.zig");
const program = @import("../process/program.zig");

const Pair = history.Pair;
const who = history.who;

fn commitFile(io: Io, repo: *testgit.Repo, name: []const u8, subject: []const u8) !void {
    try repo.writeFile(io, name, subject);
    try repo.exec(io, &.{ "add", name });
    try repo.exec(io, &.{ "commit", "-q", "-m", subject });
}

fn script(io: Io, repo: *testgit.Repo) anyerror!void {
    try commitFile(io, repo, "a", "base");
    try commitFile(io, repo, "m1", "main one");
    try repo.exec(io, &.{ "checkout", "-q", "-b", "cousin" });
    try commitFile(io, repo, "c1", "cousin work");
    try repo.exec(io, &.{ "checkout", "-q", "-b", "side", "main~1" });
    try commitFile(io, repo, "s1", "side one");
    try repo.writeFile(io, "dup", "d\n");
    try repo.exec(io, &.{ "add", "dup" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "dup change" });
    for ([_][]const u8{ "topic1", "topic2" }) |topic| {
        try repo.exec(io, &.{ "checkout", "-q", "-b", topic, "side" });
        try commitFile(io, repo, topic, topic);
    }
    try repo.exec(io, &.{ "checkout", "-q", "side" });
    try repo.exec(io, &.{ "merge", "-q", "--no-ff", "--no-edit", "topic1" });
    try repo.exec(io, &.{ "merge", "-q", "--no-ff", "-m", "Bring in the second topic: \xc3\xbcn\xc3\xafcode & co.", "topic2" });
    try repo.exec(io, &.{ "branch", "-D", "topic2" });
    try repo.exec(io, &.{ "merge", "-q", "--no-ff", "--no-edit", "cousin" });
    for ([_][]const u8{ "topic-a", "topic-b" }) |topic| {
        try repo.exec(io, &.{ "checkout", "-q", "-b", topic, "side" });
        try commitFile(io, repo, topic, topic);
    }
    try repo.exec(io, &.{ "checkout", "-q", "side" });
    try repo.exec(io, &.{ "merge", "-q", "--no-ff", "-m", "Octopus", "topic-a", "topic-b" });
    try commitFile(io, repo, "s9", "side last");
    try repo.exec(io, &.{ "checkout", "-q", "main" });
    try repo.writeFile(io, "dup", "d\n");
    try repo.exec(io, &.{ "add", "dup" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "dup on main" });
    try commitFile(io, repo, "m3", "main three");
    try repo.exec(io, &.{ "checkout", "-q", "side" });
}

/// The instructions, without the help after them.
fn instructions(sheet: []const u8) []const u8 {
    return sheet[0 .. std.mem.find(u8, sheet, "\n# Rebase ") orelse sheet.len];
}

fn expectSame(pair: *Pair, io: Io) !void {
    try history.expectSameState(pair, io, &history.rebase_state, &.{ "HEAD", "refs/heads/side" });
    for ([_][]const []const u8{
        &.{ "for-each-ref", "--format=%(refname) %(objectname)" },
        &.{ "log", "--all", "--topo-order", "--format=%H %P%n%an <%ae> %ad%n%cn <%ce> %cd%n%B", "--date=raw" },
        &.{ "reflog", "show", "--format=%H %gs", "HEAD", "--" },
    }) |args| {
        const left = try pair.git.run(io, args);
        defer pair.gpa.free(left);
        const right = try pair.ours.run(io, args);
        defer pair.gpa.free(right);
        std.testing.expectEqualStrings(left, right) catch |err| {
            std.debug.print("git {s} differs\n", .{args[0]});
            return err;
        };
    }
}

test "rebase_merges writes git's sheet, labels and resets and merges, and makes the merges again as git does" {
    try testgit.eachRefFormat(struct {
        fn f(format: testgit.RefFormat) !void {
            const gpa = std.testing.allocator;
            const io = std.testing.io;
            const cases = [_]struct { arg: []const u8, mode: rebase.RebaseMerges, config: []const []const u8 }{
                .{ .arg = "--rebase-merges", .mode = .no_rebase_cousins, .config = &.{} },
                .{ .arg = "--rebase-merges=rebase-cousins", .mode = .rebase_cousins, .config = &.{} },
                .{ .arg = "--rebase-merges", .mode = .no_rebase_cousins, .config = &.{ "rebase.maxLabelLength", "6" } },
            };
            for (cases) |case| {
                var pair: Pair = undefined;
                try Pair.init(gpa, io, &pair, format, script);
                defer pair.deinit();
                if (case.config.len != 0) for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| try r.setConfig(io, case.config[0], case.config[1]);

                const editor = try testgit.fixtureCommand(gpa, suite.path(.process_fixture), "keep-copy .git/relic-sheet");
                defer gpa.free(editor);
                try pair.env.put("GIT_SEQUENCE_EDITOR", editor);
                try pair.git.exec(io, &.{ "rebase", "-i", case.arg, "main" });
                _ = pair.env.swapRemove("GIT_SEQUENCE_EDITOR");
                const theirs = try pair.git.readFile(io, ".git/relic-sheet");
                defer gpa.free(theirs);
                try pair.git.dir.deleteFile(io, ".git/relic-sheet");

                var repo = try pair.open(io);
                defer repo.deinit(io);
                const main = try history.oidOf(gpa, io, &pair.ours, "main");
                const ours = try rebase.plan(gpa, io, &repo, main, .{ .who = who, .rebase_merges = case.mode, .grants = .none });
                defer gpa.free(ours);
                std.testing.expectEqualStrings(instructions(theirs), instructions(ours)) catch |err| {
                    std.debug.print("{s} {s}: the sheets differ\n", .{ case.arg, if (case.config.len != 0) case.config[0] else "" });
                    return err;
                };
                var outcome = try rebase.start(gpa, io, &repo, main, .{ .who = who, .onto_name = "main", .interactive = true, .rebase_merges = case.mode, .grants = .none });
                defer outcome.deinit();
                try expect.equal(rebase.Outcome.Result.done, outcome.result);
                try expectSame(&pair, io);
            }
        }
    }.f);
}

test "rebase.rebaseMerges decides when nothing is given, and a mode git does not know is refused" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const cases = [_]struct { value: []const u8, args: []const []const u8, given: ?rebase.RebaseMerges }{
        .{ .value = "rebase-cousins", .args = &.{ "rebase", "main" }, .given = null },
        .{ .value = "true", .args = &.{ "rebase", "--no-rebase-merges", "main" }, .given = .off },
        .{ .value = "true", .args = &.{ "rebase", "--rebase-merges=rebase-cousins", "main" }, .given = .rebase_cousins },
    };
    for (cases) |case| {
        var pair: Pair = undefined;
        try Pair.init(gpa, io, &pair, .files, script);
        defer pair.deinit();
        for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| try r.setConfig(io, "rebase.rebaseMerges", case.value);
        try pair.git.exec(io, case.args);
        var repo = try pair.open(io);
        defer repo.deinit(io);
        var outcome = try rebase.start(gpa, io, &repo, try history.oidOf(gpa, io, &pair.ours, "main"), .{ .who = who, .onto_name = "main", .rebase_merges = case.given, .grants = .none });
        defer outcome.deinit();
        try expect.equal(rebase.Outcome.Result.done, outcome.result);
        try expectSame(&pair, io);
    }

    var pair: Pair = undefined;
    try Pair.init(gpa, io, &pair, .files, script);
    defer pair.deinit();
    for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| try r.setConfig(io, "rebase.rebaseMerges", "cousins");
    pair.git.report_failures = false;
    try expect.failure(error.GitFailed, pair.git.exec(io, &.{ "rebase", "--rebase-merges", "main" }));
    var repo = try pair.open(io);
    defer repo.deinit(io);
    try expect.failure(error.InvalidRebaseMergesSetting, rebase.start(gpa, io, &repo, try history.oidOf(gpa, io, &pair.ours, "main"), .{ .who = who, .rebase_merges = .no_rebase_cousins, .grants = .none }));
    try expectSame(&pair, io);
}

/// `side` merges `topic`, whose one commit `main` has as well by its change.
fn upstreamTopicScript(io: Io, repo: *testgit.Repo) anyerror!void {
    try commitFile(io, repo, "a", "base");
    try repo.exec(io, &.{ "checkout", "-q", "-b", "topic" });
    try commitFile(io, repo, "t", "topic work");
    try repo.exec(io, &.{ "checkout", "-q", "-b", "side", "main" });
    try commitFile(io, repo, "s", "side work");
    try repo.exec(io, &.{ "merge", "-q", "--no-ff", "-m", "Bring in the topic", "topic" });
    try repo.exec(io, &.{ "notes", "add", "-m", "about the merge" });
    try commitFile(io, repo, "e", "side last");
    try repo.exec(io, &.{ "checkout", "-q", "main" });
    try commitFile(io, repo, "m", "main work");
    try repo.exec(io, &.{ "cherry-pick", "topic" });
    try repo.exec(io, &.{ "checkout", "-q", "side" });
    try repo.setConfig(io, "notes.rewriteRef", "refs/notes/commits");
}

test "a merge with nothing left to bring in became HEAD: its notes go there and post-rewrite is told, as git's does" {
    try testgit.eachRefFormat(struct {
        fn f(format: testgit.RefFormat) !void {
            const gpa = std.testing.allocator;
            const io = std.testing.io;
            var pair: Pair = undefined;
            try Pair.init(gpa, io, &pair, format, upstreamTopicScript);
            defer pair.deinit();
            try history.installRecorders(&pair, io);
            const merged = try history.oidOf(gpa, io, &pair.ours, "side~1");
            try history.gitWithHooks(&pair, io, &.{ "rebase", "--rebase-merges", "main" });
            {
                var repo = try pair.open(io);
                defer repo.deinit(io);
                const programs: program.Programs = .{ .environ = &pair.env };
                var runner = try repo.hookRunner(io, programs, .{ .output = .ignore });
                defer runner.deinit();
                var outcome = try rebase.start(gpa, io, &repo, try history.oidOf(gpa, io, &pair.ours, "main"), .{
                    .who = who,
                    .upstream_name = "main",
                    .onto_name = "main",
                    .rebase_merges = .no_rebase_cousins,
                    .grants = .{ .programs = programs, .hooks = &runner, .filters = .none },
                });
                defer outcome.deinit();
                try expect.equal(rebase.Outcome.Result.done, outcome.result);
                const became = for (outcome.rewritten) |pair_of| {
                    if (pair_of.old.eql(merged)) break pair_of.new;
                } else return error.TestUnexpectedResult;
                try std.testing.expect(became.eql(try history.oidOf(gpa, io, &pair.ours, "side~1")));
            }
            try expectSame(&pair, io);
            try history.expectSameHooks(&pair, io);
            const theirs = try pair.git.run(io, &.{ "notes", "list" });
            defer gpa.free(theirs);
            const ours = try pair.ours.run(io, &.{ "notes", "list" });
            defer gpa.free(ours);
            try std.testing.expectEqualStrings(theirs, ours);
        }
    }.f);
}
