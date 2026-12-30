//! What is left of a pick, a revert or a merge under way once a command has
//! moved the whole working tree, against git's `remove_branch_state`: the
//! same refs and files put into two copies of one repository, the command
//! run by git in one and by this package in the other.

const std = @import("std");
const expect = @import("shakedown").expect;
const Io = std.Io;

const testgit = @import("git.zig");
const history = @import("history.zig");
const am = @import("../patch/am.zig");
const bisect = @import("../rev_walk/bisect.zig");
const merging = @import("../commit/merging.zig");
const rebase = @import("../rebase/rebase.zig");
const sequencer = @import("../commit/sequencer.zig");
const submodule = @import("../submodule/submodule.zig");
const Repository = @import("../repo/repo.zig").Repository;

const Pair = history.Pair;
const who = history.who;
const gpa = std.testing.allocator;
const io = std.testing.io;

/// The refs and files that say what is under way.
const state = [_][]const u8{
    "CHERRY_PICK_HEAD",       "REVERT_HEAD", "AUTO_MERGE",     "MERGE_AUTOSTASH", "MERGE_HEAD", "MERGE_MSG",  "MERGE_MODE", "MERGE_RR",
    "SQUASH_MSG",             "ORIG_HEAD",   "sequencer/todo", "sequencer/head",  "sequencer",  "BISECT_LOG", "refs/stash", "rebase-apply",
    "sequencer/abort-safety",
};

/// What is under way when the command comes.
const UnderWay = enum {
    /// A pick, and a revert with it: every ref and file of either.
    pick,
    /// The last pick of a sequence, and one before the last.
    last_of_sequence,
    first_of_sequence,
    /// A sequence between two picks.
    sequence_alone,
    /// A merge with work put aside.
    merge,
    squash,

    /// Put it into the repository at `at` below `repo`, its git directory
    /// `git_dir`, which has the tag `aside`, a stash commit.
    fn plant(op: UnderWay, repo: *testgit.Repo, at: []const u8, comptime git_dir: []const u8) !void {
        const refs: []const [2][]const u8 = switch (op) {
            .pick => &.{ .{ "CHERRY_PICK_HEAD", "HEAD~1" }, .{ "REVERT_HEAD", "HEAD~1" }, .{ "AUTO_MERGE", "HEAD^{tree}" } },
            .last_of_sequence, .first_of_sequence => &.{.{ "CHERRY_PICK_HEAD", "HEAD~1" }},
            .sequence_alone, .squash => &.{},
            .merge => &.{ .{ "AUTO_MERGE", "HEAD^{tree}" }, .{ "MERGE_AUTOSTASH", "aside" } },
        };
        for (refs) |ref| try repo.exec(io, &.{ "-C", at, "update-ref", ref[0], ref[1] });
        const head = try repo.run(io, &.{ "-C", at, "rev-parse", "HEAD~1" });
        defer gpa.free(head);
        if (op == .merge) {
            try repo.writeFile(io, git_dir ++ "/MERGE_HEAD", head);
            try repo.writeFile(io, git_dir ++ "/MERGE_MODE", "no-ff");
        }
        if (op == .pick or op == .squash) try repo.writeFile(io, git_dir ++ "/SQUASH_MSG", "squashed\n");
        if (op == .pick or op == .merge) try repo.writeFile(io, git_dir ++ "/MERGE_RR", "");
        if (op != .sequence_alone) try repo.writeFile(io, git_dir ++ "/MERGE_MSG", "a message\n");
        const picks: usize = switch (op) {
            .last_of_sequence, .sequence_alone => 1,
            .first_of_sequence => 2,
            else => return,
        };
        try repo.writeFile(io, git_dir ++ "/sequencer/head", head);
        try repo.writeFile(io, git_dir ++ "/sequencer/abort-safety", head);
        const line = try gpa.print("pick {s} a commit\n", .{std.mem.trimEnd(u8, head, "\n")});
        defer gpa.free(line);
        const todo = try std.mem.concat(gpa, u8, ([_][]const u8{ line, line })[0..picks]);
        defer gpa.free(todo);
        try repo.writeFile(io, git_dir ++ "/sequencer/todo", todo);
    }
};

/// `main` with five commits, each changing `n`; `side`, off the third, whose
/// one commit changes `n` too; that commit as the mail `.git/mail`; and the
/// tags `before`, the fourth commit, and `aside`, a stash of a change to `f`.
fn script(_: Io, repo: *testgit.Repo) anyerror!void {
    try repo.writeFile(io, "f", "f\n");
    for ([_][]const u8{ "1\n", "2\n", "3\n", "4\n", "5\n" }) |n| {
        try repo.writeFile(io, "n", n);
        try repo.exec(io, &.{ "add", "-A" });
        try repo.exec(io, &.{ "commit", "-q", "-m", n });
    }
    try repo.exec(io, &.{ "checkout", "-q", "-b", "side", "HEAD~2" });
    try repo.writeFile(io, "n", "side\n");
    try repo.exec(io, &.{ "commit", "-q", "-am", "side" });
    const mail = try repo.run(io, &.{ "format-patch", "-1", "--stdout" });
    defer repo.gpa.free(mail);
    try repo.writeFile(io, ".git/mail", mail);
    try repo.exec(io, &.{ "checkout", "-q", "main" });
    try repo.exec(io, &.{ "tag", "before", "HEAD~1" });
    try putAside(repo, ".", "f");
}

/// The tag `aside`, a stash of a change to `file`, which is put back.
fn putAside(repo: *testgit.Repo, comptime at: []const u8, comptime file: []const u8) !void {
    try repo.writeFile(io, at ++ "/" ++ file, "put aside\n");
    const made = try repo.line(io, &.{ "-C", at, "stash", "create" });
    defer repo.gpa.free(made);
    try repo.exec(io, &.{ "-C", at, "tag", "aside", made });
    try repo.exec(io, &.{ "-C", at, "checkout", "-q", "--", file });
}

/// A command that moves the whole working tree, or, to show the difference,
/// one that does not.
const Mover = enum {
    bisect_start,
    bisect_good,
    bisect_reset,
    bisect_start_no_checkout,
    am_skip,
    am_abort,
    am_quit,
    reset_merge,
    merge_abort,
    rebase_skip,
    rebase_abort,
    rebase_quit,
    rebase_apply_skip,
    rebase_apply_abort,

    /// What each is one of: a test's worth of them.
    const Family = enum { bisect, am, merge, rebase };

    fn family(mover: Mover) Family {
        return switch (mover) {
            .bisect_start, .bisect_good, .bisect_reset, .bisect_start_no_checkout => .bisect,
            .am_skip, .am_abort, .am_quit => .am,
            .reset_merge, .merge_abort => .merge,
            .rebase_skip, .rebase_abort, .rebase_quit, .rebase_apply_skip, .rebase_apply_abort => .rebase,
        };
    }

    /// What git does in both copies before anything is planted. It may
    /// stop: at a conflict, for the most part.
    fn before(mover: Mover) []const []const []const u8 {
        return switch (mover) {
            .bisect_start, .bisect_start_no_checkout, .reset_merge, .merge_abort => &.{},
            .bisect_good, .bisect_reset => &.{&.{ "bisect", "start", "main", "main~4" }},
            .am_skip, .am_abort, .am_quit => &.{&.{ "am", ".git/mail" }},
            .rebase_skip, .rebase_abort, .rebase_quit => &.{ &.{ "checkout", "-q", "side" }, &.{ "rebase", "main" } },
            .rebase_apply_skip, .rebase_apply_abort => &.{ &.{ "checkout", "-q", "side" }, &.{ "rebase", "--apply", "main" } },
        };
    }

    fn args(mover: Mover) []const []const u8 {
        return switch (mover) {
            .bisect_start => &.{ "bisect", "start", "main", "main~4" },
            .bisect_good => &.{ "bisect", "good" },
            .bisect_reset => &.{ "bisect", "reset" },
            .bisect_start_no_checkout => &.{ "bisect", "start", "--no-checkout", "main", "main~4" },
            .am_skip => &.{ "am", "--skip" },
            .am_abort => &.{ "am", "--abort" },
            .am_quit => &.{ "am", "--quit" },
            .reset_merge => &.{ "reset", "-q", "--merge", "HEAD~1" },
            .merge_abort => &.{ "merge", "--abort" },
            .rebase_skip, .rebase_apply_skip => &.{ "rebase", "--skip" },
            .rebase_abort, .rebase_apply_abort => &.{ "rebase", "--abort" },
            .rebase_quit => &.{ "rebase", "--quit" },
        };
    }

    fn run(mover: Mover, repo: *Repository) !void {
        const going: bisect.Options = .{ .who = who, .grants = .none };
        const mails: am.Options = .{ .committer = who, .grants = .none };
        switch (mover) {
            .bisect_start, .bisect_start_no_checkout, .bisect_good, .bisect_reset => {
                var report = switch (mover) {
                    .bisect_good => try bisect.mark(gpa, io, repo, .{ .state = "good", .revs = &.{} }, going),
                    .bisect_reset => try bisect.reset(gpa, io, repo, null, going),
                    else => try bisect.start(gpa, io, repo, mover.args()[2..], going),
                };
                report.deinit();
            },
            .am_skip => {
                var outcome = try am.skip(gpa, io, repo, mails);
                outcome.deinit();
            },
            .am_abort => try am.abort(gpa, io, repo, mails),
            .am_quit => try am.quit(io, repo),
            .reset_merge => {
                const to = (try repo.refStore().readOid(gpa, io, "refs/tags/before")).?;
                try sequencer.resetMerge(gpa, io, repo, to, .{ .who = who, .grants = .none, .target_name = "HEAD~1" });
            },
            .merge_abort => _ = try merging.abort(gpa, io, repo, .{ .who = who, .grants = .none }),
            .rebase_skip, .rebase_apply_skip => {
                var outcome = try rebase.skip(gpa, io, repo, .{ .who = who, .grants = .none });
                outcome.deinit();
            },
            .rebase_abort, .rebase_apply_abort => _ = try rebase.abort(gpa, io, repo, .{ .who = who, .grants = .none }),
            .rebase_quit => _ = try rebase.quit(gpa, io, repo, .{ .who = who, .grants = .none }),
        }
    }
};

fn expectSameEnd(format: testgit.RefFormat, mover: Mover, op: UnderWay) !void {
    errdefer std.debug.print("{t} with {t}, {t}\n", .{ mover, op, format });
    var pair: Pair = undefined;
    try Pair.init(gpa, io, &pair, format, script);
    defer pair.deinit();
    for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| {
        for (mover.before()) |args| try history.gitMayFail(io, r, args);
        try op.plant(r, ".", ".git");
    }
    try pair.git.exec(io, mover.args());
    {
        var repo = try pair.open(io);
        defer repo.deinit(io);
        try mover.run(&repo);
    }
    try history.expectSameState(&pair, io, &state, &.{ "HEAD", "refs/heads/main", "refs/stash" });
}

fn expectSameEnds(comptime family: Mover.Family) !void {
    try testgit.inRefFormat(.files, struct {
        fn inFormat(format: testgit.RefFormat) !void {
            for (std.enums.values(Mover)) |mover| for (std.enums.values(UnderWay)) |op| {
                if (mover.family() != family) continue;
                // `merge --abort` is refused without a merge.
                if (mover == .merge_abort and op != .merge) continue;
                try expectSameEnd(format, mover, op);
            };
        }
    }.inFormat);
}

test "a bisection that moves the whole working tree ends the pick, revert or merge under way, and one that moves none leaves it, as git's does" {
    try expectSameEnds(.bisect);
}

test "an am that moves the whole working tree ends the pick, revert or merge under way, and one that moves none leaves it, as git's does" {
    try expectSameEnds(.am);
}

test "a reset or a merge taken back that moves the whole working tree ends the pick, revert or merge under way, as git's does" {
    try expectSameEnds(.merge);
}

test "a rebase that moves the whole working tree ends the pick, revert or merge under way, and one that moves none leaves it, as git's does" {
    try expectSameEnds(.rebase);
}

test "a command that moves the whole working tree ends the pick or merge under way in a reftable repository, as git's does" {
    try testgit.inRefFormat(.reftable, struct {
        fn inFormat(format: testgit.RefFormat) !void {
            for ([_]Mover{ .bisect_start, .bisect_reset, .am_skip, .am_abort, .rebase_apply_skip }) |mover| {
                for ([_]UnderWay{ .pick, .merge }) |op| try expectSameEnd(format, mover, op);
            }
        }
    }.inFormat);
}

/// `.git/modules/lib`'s part of `state`, and its stash list.
const module_state = blk: {
    var names: [state.len + 1][]const u8 = undefined;
    for (state, names[0..state.len]) |name, *out| out.* = "modules/lib/" ++ name;
    names[state.len] = "modules/lib/logs/refs/stash";
    break :blk names;
};

/// A superproject with the submodule `lib`, checked out a commit behind the
/// one recorded, with the tag `aside` in it.
fn submoduleScript(_: Io, repo: *testgit.Repo) anyerror!void {
    try repo.writeFile(io, ".git/info/exclude", "/up/\n");
    try repo.exec(io, &.{ "init", "-q", "-b", "main", "up" });
    for ([_][]const u8{ "1\n", "2\n", "3\n" }) |n| {
        try repo.writeFile(io, "up/n", n);
        try repo.exec(io, &.{ "-C", "up", "add", "n" });
        try repo.exec(io, &.{ "-C", "up", "commit", "-q", "-m", n });
    }
    try repo.exec(io, &.{ "submodule", "--quiet", "add", "./up", "lib" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "lib" });
    try repo.exec(io, &.{ "-C", "lib", "checkout", "-q", "HEAD~1" });
    try putAside(repo, "lib", "n");
}

test "a submodule brought to its commit has the pick or merge under way in it ended, as git's update ends it" {
    for ([_]UnderWay{ .pick, .last_of_sequence, .first_of_sequence, .merge }) |op| for ([_]bool{ false, true }) |force| {
        errdefer std.debug.print("{t}, force {}\n", .{ op, force });
        var pair: Pair = undefined;
        try Pair.init(gpa, io, &pair, .files, submoduleScript);
        defer pair.deinit();
        for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| try op.plant(r, "lib", ".git/modules/lib");
        try pair.git.exec(io, if (force) &.{ "submodule", "--quiet", "update", "--force" } else &.{ "submodule", "--quiet", "update" });
        var repo = try pair.open(io);
        defer repo.deinit(io);
        _ = try submodule.update(gpa, io, &repo, .{ .who = who, .force = force, .programs = null, .hooks = null });
        try history.expectSameState(&pair, io, &module_state, &.{"HEAD"});
    };
}

test "a submodule brought to its commit by nobody keeps the work a merge put aside where the merge put it" {
    var pair: Pair = undefined;
    try Pair.init(gpa, io, &pair, .files, submoduleScript);
    defer pair.deinit();
    try UnderWay.merge.plant(&pair.ours, "lib", ".git/modules/lib");
    var repo = try pair.open(io);
    defer repo.deinit(io);
    _ = try submodule.update(gpa, io, &repo, .{ .programs = null, .hooks = null });
    const kept = try pair.ours.line(io, &.{ "-C", "lib", "rev-parse", "MERGE_AUTOSTASH" });
    defer gpa.free(kept);
    const aside = try pair.ours.line(io, &.{ "-C", "lib", "rev-parse", "aside" });
    defer gpa.free(aside);
    try std.testing.expectEqualStrings(aside, kept);
    try expect.failure(error.FileNotFound, pair.ours.dir.access(io, ".git/modules/lib/MERGE_HEAD", .{}));
}
