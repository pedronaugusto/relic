//! How a merge ends when something stops it part of the way, against git's:
//! the same merge in two copies of one repository, the same thing in its
//! way in both, and what each leaves for whoever finishes it.

const std = @import("std");
const builtin = @import("builtin");
const shakedown = @import("shakedown");
const expect = shakedown.expect;
const Io = std.Io;

const hash = @import("../hash/hash.zig");
const history = @import("../testing/history.zig");
const suite = @import("../testing/helpers.zig");
const testgit = @import("../testing/git.zig");
const testing_io = @import("../testing/io.zig");
const settle = @import("../testing/every_cancel.zig").settle;
const program = @import("../process.zig").program;
const three_way = @import("../merge/three_way.zig");
const put_back = @import("../merge/put_back.zig");
const Repository = @import("../repo/repo.zig").Repository;
const rebase = @import("../rebase/rebase.zig");
const merging = @import("merging.zig");
const sequencer = @import("sequencer.zig");
const stash = @import("stash.zig");
const bisect = @import("../rev_walk/bisect.zig");

const Pair = history.Pair;
const who = history.who;

const merge_state = [_][]const u8{ "MERGE_HEAD", "MERGE_MSG", "MERGE_MODE", "ORIG_HEAD", "AUTO_MERGE", "MERGE_AUTOSTASH" };
const main_logs = [_][]const u8{ "HEAD", "refs/heads/main", "refs/stash" };

/// `main` and `topic` each with a commit of its own, which merge cleanly;
/// `b` as the base has it on both.
fn cleanScript(io: Io, repo: *testgit.Repo) anyerror!void {
    try repo.writeFile(io, "b", "b\n");
    try repo.exec(io, &.{ "add", "-A" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "base" });
    try repo.exec(io, &.{ "checkout", "-q", "-b", "topic" });
    try repo.writeFile(io, "t", "t\n");
    try repo.exec(io, &.{ "add", "-A" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "topic" });
    try repo.exec(io, &.{ "checkout", "-q", "main" });
    try repo.writeFile(io, "m", "m\n");
    try repo.exec(io, &.{ "add", "-A" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "main" });
}

/// git's side of a command, with the hooks on: the harness turns them off.
/// What it exits with is not asked.
fn gitWithHooks(pair: *Pair, io: Io, args: []const []const u8) !void {
    const full = try std.mem.concat(pair.gpa, []const u8, &.{ &.{ "-c", "core.hooksPath=.git/hooks" }, args });
    defer pair.gpa.free(full);
    try history.gitMayFail(io, &pair.git, full);
}

/// The same hook in both copies.
fn bothHook(pair: *Pair, io: Io, comptime name: []const u8, action: []const u8, data: []const u8) !void {
    for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| try testgit.fixtureHook(pair.gpa, io, r.dir, ".git/hooks/" ++ name, action, data);
}

test "a clean merge that cannot be committed is left to be concluded or aborted, its autostash with it, as git leaves it" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const Stopped = enum { signing, pre_merge_commit, commit_msg, empty_message };
    const cases = [_]struct { by: Stopped, args: []const []const u8, options: merging.Options, err: anyerror }{
        .{ .by = .signing, .args = &.{ "--no-ff", "--signoff", "-S" }, .options = .{ .who = who, .fast_forward = .never, .signoff = true, .signing = .{ .sign = .always, .programs = null }, .grants = .none }, .err = error.SigningRequiresPrograms },
        .{ .by = .pre_merge_commit, .args = &.{ "--no-ff", "--signoff" }, .options = .{ .who = who, .fast_forward = .never, .signoff = true, .grants = .none }, .err = error.HookRejected },
        .{ .by = .commit_msg, .args = &.{"--signoff"}, .options = .{ .who = who, .signoff = true, .grants = .none }, .err = error.HookRejected },
        .{ .by = .empty_message, .args = &.{ "-m", "" }, .options = .{ .who = who, .message = "", .grants = .none }, .err = error.EmptyMessage },
    };
    for (cases) |case| {
        errdefer std.debug.print("stopped by {t}\n", .{case.by});
        var pair: Pair = undefined;
        try Pair.init(gpa, io, &pair, .files, cleanScript);
        defer pair.deinit();
        for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| try r.writeFile(io, "b", "dirty\n");
        switch (case.by) {
            .signing => try pair.git.setConfig(io, "gpg.program", "no-such-program"),
            .pre_merge_commit => try bothHook(&pair, io, "pre-merge-commit", "status", "1\n"),
            .commit_msg => try bothHook(&pair, io, "commit-msg", "status", "1\n"),
            .empty_message => {},
        }

        const args = try std.mem.concat(gpa, []const u8, &.{ &.{ "merge", "--no-edit", "--autostash" }, case.args, &.{"topic"} });
        defer gpa.free(args);
        try gitWithHooks(&pair, io, args);
        var repo = try pair.open(io);
        defer repo.deinit(io);
        var runner = try repo.hookRunner(io, .{ .environ = &pair.env }, .{ .output = .ignore });
        defer runner.deinit();
        var options = case.options;
        options.autostash = true;
        if (case.by == .pre_merge_commit or case.by == .commit_msg) options.grants.hooks = &runner;
        const target = try merging.resolve(gpa, io, &repo, "topic");
        try expect.failure(case.err, merging.start(gpa, io, &repo, target, options));
        try std.testing.expect(try merging.inProgress(io, &repo));
        try history.expectSameState(&pair, io, &merge_state, &main_logs);

        try pair.git.exec(io, &.{ "merge", "--abort" });
        _ = try merging.abort(gpa, io, &repo, .{ .who = who, .grants = .none });
        try history.expectSameState(&pair, io, &merge_state, &main_logs);
    }
}

/// Whether `AUTO_MERGE` is there.
fn hasAutoMerge(io: Io, repo: *testgit.Repo) !bool {
    var told = try repo.capture(io, &.{ "rev-parse", "--verify", "-q", "AUTO_MERGE" });
    defer told.deinit(repo.gpa);
    return told.code == 0;
}

test "AUTO_MERGE left by a merge goes where git removes it, with no hook to be told" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const Step = enum { merge_up_to_date, stash_a_path, stash_nothing, stash_all, bisect_reset };
    for (std.enums.values(Step)) |step| {
        errdefer std.debug.print("{t}\n", .{step});
        var pair: Pair = undefined;
        try Pair.init(gpa, io, &pair, .files, cleanScript);
        defer pair.deinit();
        for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| {
            if (step == .bisect_reset) try r.exec(io, &.{ "bisect", "start", "main", "main~1" });
            if (step == .stash_a_path or step == .stash_all) try r.writeFile(io, "b", "changed\n");
            try r.exec(io, &.{ "update-ref", "AUTO_MERGE", "HEAD^{tree}" });
        }
        try pair.git.exec(io, switch (step) {
            .merge_up_to_date => &.{ "merge", "-q", "main~1" },
            .stash_a_path => &.{ "stash", "push", "-q", "--", "b" },
            .stash_nothing => &.{ "stash", "push", "-q" },
            .stash_all => &.{ "stash", "push", "-q" },
            .bisect_reset => &.{ "bisect", "reset" },
        });
        var repo = try pair.open(io);
        defer repo.deinit(io);
        switch (step) {
            .merge_up_to_date => {
                // `resolve` takes names and object names, not `~`.
                const before = try pair.ours.run(io, &.{ "rev-parse", "main~1" });
                defer gpa.free(before);
                const target = try merging.resolve(gpa, io, &repo, std.mem.trimEnd(u8, before, "\n"));
                var outcome = try merging.start(gpa, io, &repo, target, .{ .who = who, .grants = .none });
                defer outcome.deinit();
                try expect.equal(.up_to_date, outcome.result);
            },
            .stash_a_path => try std.testing.expect(try stash.push(io, &repo, .{ .who = who, .paths = &.{"b"}, .grants = .none }) != null),
            .stash_nothing => try std.testing.expect(try stash.push(io, &repo, .{ .who = who, .grants = .none }) == null),
            .stash_all => try std.testing.expect(try stash.push(io, &repo, .{ .who = who, .grants = .none }) != null),
            .bisect_reset => {
                var report = try bisect.reset(gpa, io, &repo, null, .{ .who = who, .grants = .none });
                defer report.deinit();
            },
        }
        const left = try hasAutoMerge(io, &pair.git);
        try expect.equal(step == .stash_a_path or step == .stash_nothing, left);
        try expect.equal(left, try hasAutoMerge(io, &pair.ours));
    }
}

/// `cleanScript`, with `f` changed on both sides, which conflicts.
fn conflictScript(io: Io, repo: *testgit.Repo) anyerror!void {
    try cleanScript(io, repo);
    try repo.exec(io, &.{ "checkout", "-q", "topic" });
    try repo.writeFile(io, "f", "topic\n");
    try repo.exec(io, &.{ "add", "f" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "topic f" });
    try repo.exec(io, &.{ "checkout", "-q", "main" });
    try repo.writeFile(io, "f", "main\n");
    try repo.exec(io, &.{ "add", "f" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "main f" });
}

/// A stop whose conflict is resolved and staged, gone on with in a copy for
/// each run.
const CanceledCommit = struct {
    /// `fixup`: a rebase's chain whose last fixup failed and is skipped, so
    /// that `HEAD` is committed again with its message cleaned.
    const Op = enum { merge, pick, rebase, fixup };

    stopped: *testgit.Repo,
    op: Op,
    before: hash.Oid,
    copy: ?testgit.Repo = null,

    pub fn setUp(c: *CanceledCommit, _: *shakedown.FaultIo) !void {
        c.copy = try testgit.Repo.copyOfUnrefreshed(std.testing.allocator, std.testing.io, c.stopped);
        try settle(std.testing.io, &c.copy.?);
    }

    pub fn tearDown(c: *CanceledCommit) void {
        if (c.copy) |*copy| copy.deinit();
        c.copy = null;
    }

    pub fn run(c: *CanceledCommit, io: Io) !void {
        const gpa = std.testing.allocator;
        var repo = try Repository.open(gpa, io, c.copy.?.dir, .{});
        defer repo.deinit(io);
        var unwritable: testing_io.Unwritable = .init(std.testing.io, .{});
        _ = try repo.timestampResolution(unwritable.io());
        switch (c.op) {
            .merge => _ = try merging.conclude(gpa, io, &repo, .{ .who = who, .grants = .none }),
            .pick => {
                var out = try sequencer.proceed(gpa, io, &repo, .{ .who = who, .grants = .none });
                out.deinit();
            },
            .rebase, .fixup => {
                var out = try rebase.proceed(gpa, io, &repo, .{ .who = who, .grants = .none });
                out.deinit();
            },
        }
    }

    pub fn check(c: *CanceledCommit, run_io: Io, result: anyerror!void, injected: ?shakedown.Injected) !void {
        const gpa = std.testing.allocator;
        const io = std.testing.io;
        try testing_io.cancelKept(run_io, result, injected);
        var repo = try Repository.open(gpa, io, c.copy.?.dir, .{});
        defer repo.deinit(io);
        const head = (try repo.head(io)) orelse return error.TestExpectedEqual;
        defer gpa.free(head.name);
        if (head.oid.eql(c.before)) {
            if (result) |_| return error.TestExpectedEqual else |_| return;
        }
        const store = repo.refStore();
        try std.testing.expect(!try store.special().exists(io, .merge_head));
        try std.testing.expect(!try store.root().exists(gpa, io, .cherry_pick_head));
        for ([_][]const u8{ ".git/MERGE_MSG", ".git/rebase-merge/amend" }) |path| {
            errdefer std.debug.print("{s} is there\n", .{path});
            try expect.failure(error.FileNotFound, c.copy.?.dir.access(io, path, .{}));
        }
    }
};

/// Stop a rebase of `topic` at the last fixup of a chain of two, taken back.
fn stopAtFixup(gpa: std.mem.Allocator, io: Io, repo: *testgit.Repo) !void {
    try repo.exec(io, &.{ "checkout", "-q", "topic" });
    try repo.writeFile(io, "more", "more\n");
    try repo.exec(io, &.{ "add", "more" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "more" });
    var sheet: std.ArrayList(u8) = .empty;
    defer sheet.deinit(gpa);
    for ([_][2][]const u8{ .{ "pick", "topic~2" }, .{ "fixup", "topic" }, .{ "fixup", "topic~1" } }) |line| {
        const oid = try history.oidOf(gpa, io, repo, line[1]);
        var hex: [hash.max_hex_len]u8 = undefined;
        try sheet.print(gpa, "{s} {s}\n", .{ line[0], oid.hex(&hex) });
    }
    {
        var env = try repo.environMap().clone(gpa);
        defer env.deinit();
        repo.environ = &env;
        defer repo.environ = null;
        try history.gitRebaseInteractive(io, repo, sheet.items, &.{"main"});
    }
    try repo.dir.access(io, ".git/rebase-merge/amend", .{});
    try repo.exec(io, &.{ "checkout", "-q", "HEAD", "--", "f" });
}

/// `op`'s stop, resolved, gone on with and canceled at each step of `range`,
/// in each ref format.
fn cancelCommit(comptime op: CanceledCommit.Op, range: shakedown.Shard) !void {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    for (try testgit.refFormats(gpa, io)) |format| {
        // The longest two, and the same commits in either format.
        if ((op == .rebase or op == .fixup) and format == .reftable) continue;
        errdefer std.debug.print("in the {t} ref format\n", .{format});
        var stopped = try testgit.Repo.init(gpa, io, format.initArgs());
        defer stopped.deinit();
        try conflictScript(io, &stopped);
        if (op == .rebase) try stopped.exec(io, &.{ "checkout", "-q", "topic" });
        switch (op) {
            .merge => try history.gitMayFail(io, &stopped, &.{ "merge", "topic" }),
            .pick => try history.gitMayFail(io, &stopped, &.{ "cherry-pick", "topic" }),
            .rebase => try history.gitMayFail(io, &stopped, &.{ "rebase", "main" }),
            .fixup => try stopAtFixup(gpa, io, &stopped),
        }
        if (op != .fixup) {
            try stopped.writeFile(io, "f", "both\n");
            try stopped.exec(io, &.{ "add", "f" });
        }
        try stopped.slim(io);
        var canceled: CanceledCommit = .{ .stopped = &stopped, .op = op, .before = try history.oidOf(gpa, io, &stopped, "HEAD") };
        try testing_io.everyCancelIn(gpa, io, &canceled, range);
    }
}

test "a commit that ends a merge, canceled at any step, leaves nothing to commit once HEAD has moved, 1 of 4" {
    try cancelCommit(.merge, try testing_io.rangeOf(@src(), @embedFile("merging_test.zig")));
}

test "a commit that ends a merge, canceled at any step, leaves nothing to commit once HEAD has moved, 2 of 4" {
    try cancelCommit(.merge, try testing_io.rangeOf(@src(), @embedFile("merging_test.zig")));
}

test "a commit that ends a merge, canceled at any step, leaves nothing to commit once HEAD has moved, 3 of 4" {
    try cancelCommit(.merge, try testing_io.rangeOf(@src(), @embedFile("merging_test.zig")));
}

test "a commit that ends a merge, canceled at any step, leaves nothing to commit once HEAD has moved, 4 of 4" {
    try cancelCommit(.merge, try testing_io.rangeOf(@src(), @embedFile("merging_test.zig")));
}

test "a commit that ends a pick, canceled at any step, leaves nothing to commit once HEAD has moved, 1 of 6" {
    try cancelCommit(.pick, try testing_io.rangeOf(@src(), @embedFile("merging_test.zig")));
}

test "a commit that ends a pick, canceled at any step, leaves nothing to commit once HEAD has moved, 2 of 6" {
    try cancelCommit(.pick, try testing_io.rangeOf(@src(), @embedFile("merging_test.zig")));
}

test "a commit that ends a pick, canceled at any step, leaves nothing to commit once HEAD has moved, 3 of 6" {
    try cancelCommit(.pick, try testing_io.rangeOf(@src(), @embedFile("merging_test.zig")));
}

test "a commit that ends a pick, canceled at any step, leaves nothing to commit once HEAD has moved, 4 of 6" {
    try cancelCommit(.pick, try testing_io.rangeOf(@src(), @embedFile("merging_test.zig")));
}

test "a commit that ends a pick, canceled at any step, leaves nothing to commit once HEAD has moved, 5 of 6" {
    try cancelCommit(.pick, try testing_io.rangeOf(@src(), @embedFile("merging_test.zig")));
}

test "a commit that ends a pick, canceled at any step, leaves nothing to commit once HEAD has moved, 6 of 6" {
    try cancelCommit(.pick, try testing_io.rangeOf(@src(), @embedFile("merging_test.zig")));
}

test "a commit that ends a rebase's stop, canceled at any step, leaves nothing to commit once HEAD has moved, 1 of 3" {
    try cancelCommit(.rebase, try testing_io.rangeOf(@src(), @embedFile("merging_test.zig")));
}

test "a commit that ends a rebase's stop, canceled at any step, leaves nothing to commit once HEAD has moved, 2 of 3" {
    try cancelCommit(.rebase, try testing_io.rangeOf(@src(), @embedFile("merging_test.zig")));
}

test "a commit that ends a rebase's stop, canceled at any step, leaves nothing to commit once HEAD has moved, 3 of 3" {
    try cancelCommit(.rebase, try testing_io.rangeOf(@src(), @embedFile("merging_test.zig")));
}

test "a commit made again at a rebase's skipped fixup, canceled at any step, leaves nothing to commit once HEAD has moved, 1 of 3" {
    try cancelCommit(.fixup, try testing_io.rangeOf(@src(), @embedFile("merging_test.zig")));
}

test "a commit made again at a rebase's skipped fixup, canceled at any step, leaves nothing to commit once HEAD has moved, 2 of 3" {
    try cancelCommit(.fixup, try testing_io.rangeOf(@src(), @embedFile("merging_test.zig")));
}

test "a commit made again at a rebase's skipped fixup, canceled at any step, leaves nothing to commit once HEAD has moved, 3 of 3" {
    try cancelCommit(.fixup, try testing_io.rangeOf(@src(), @embedFile("merging_test.zig")));
}

/// What a stash finds under way.
const UnderWay = enum {
    pick,
    /// The first of two picks, and the last.
    pick_first,
    pick_last,
    /// A pick onto a detached `HEAD`, whose log a reset to itself adds
    /// nothing to.
    pick_detached,
    revert,
    revert_first,
    merge,
    merge_autostash,
    squash,
    rebase,

    /// Stop `repo`, made by `conflictScript`, with it under way and its
    /// conflict in `f` resolved and staged; `b` has a change not staged.
    fn stop(op: UnderWay, io: Io, repo: *testgit.Repo) !void {
        try repo.setConfig(io, "rerere.enabled", "true");
        switch (op) {
            .pick_detached => try repo.exec(io, &.{ "checkout", "-q", "--detach" }),
            .revert, .revert_first => {
                try repo.writeFile(io, "f", "later\n");
                try repo.exec(io, &.{ "commit", "-q", "-am", "later f" });
            },
            .merge_autostash => try repo.writeFile(io, "b", "put aside\n"),
            .rebase => try repo.exec(io, &.{ "checkout", "-q", "topic" }),
            else => {},
        }
        try history.gitMayFail(io, repo, switch (op) {
            .pick, .pick_detached => &.{ "cherry-pick", "topic" },
            .pick_first => &.{ "cherry-pick", "topic", "topic~1" },
            .pick_last => &.{ "cherry-pick", "topic~1", "topic" },
            .revert => &.{ "revert", "--no-edit", "HEAD~1" },
            .revert_first => &.{ "revert", "--no-edit", "HEAD~1", "HEAD~2" },
            .merge => &.{ "merge", "-q", "topic" },
            .merge_autostash => &.{ "merge", "-q", "--autostash", "topic" },
            .squash => &.{ "merge", "-q", "--squash", "topic" },
            .rebase => &.{ "rebase", "-q", "main" },
        });
        try repo.dir.access(io, ".git/MERGE_MSG", .{});
        try repo.writeFile(io, "f", "resolved\n");
        try repo.exec(io, &.{ "add", "f" });
        try repo.writeFile(io, "b", "changed\n");
        try repo.writeFile(io, "new", "new\n");
    }
};

/// How the stash is made: git's arguments and this package's options.
const Pushing = enum {
    everything,
    keep_index,
    untracked,
    changed_path,
    resolved_path,

    fn args(how: Pushing) []const []const u8 {
        return switch (how) {
            .everything => &.{ "stash", "push", "-q" },
            .keep_index => &.{ "stash", "push", "-q", "--keep-index" },
            .untracked => &.{ "stash", "push", "-q", "--include-untracked" },
            .changed_path => &.{ "stash", "push", "-q", "--", "b" },
            .resolved_path => &.{ "stash", "push", "-q", "--", "f" },
        };
    }

    fn options(how: Pushing) stash.PushOptions {
        return .{
            .who = who,
            .keep_index = how == .keep_index,
            .untracked = if (how == .untracked) .include else .none,
            .paths = switch (how) {
                .changed_path => &.{"b"},
                .resolved_path => &.{"f"},
                else => &.{},
            },
            .grants = .none,
        };
    }

    fn whole(how: Pushing) bool {
        return how != .changed_path and how != .resolved_path;
    }
};

/// Every ref and file git keeps of what `UnderWay` names.
const under_way_state = [_][]const u8{
    "CHERRY_PICK_HEAD",         "REVERT_HEAD",    "MERGE_HEAD", "MERGE_MSG",       "MERGE_MODE",             "MERGE_RR",
    "SQUASH_MSG",               "AUTO_MERGE",     "ORIG_HEAD",  "MERGE_AUTOSTASH", "sequencer/todo",         "sequencer/head",
    "sequencer/abort-safety",   "sequencer/opts", "sequencer",  "rebase-merge",    "rebase-merge/head-name", "rebase-merge/git-rebase-todo",
    "rebase-merge/stopped-sha",
};

fn expectSameStash(format: testgit.RefFormat, op: UnderWay, how: Pushing) !void {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    errdefer std.debug.print("{t}, {t}\n", .{ op, how });
    var pair: Pair = undefined;
    try Pair.init(gpa, io, &pair, format, conflictScript);
    defer pair.deinit();
    for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| try op.stop(io, r);
    try pair.git.exec(io, how.args());
    const made = blk: {
        var repo = try pair.open(io);
        defer repo.deinit(io);
        break :blk (try stash.push(io, &repo, how.options())).?;
    };
    try history.expectSameState(&pair, io, &under_way_state, &main_logs);

    // The merge's autostash goes on the list above the stash just made.
    const at = if (op == .merge_autostash and how.whole()) "stash@{1}" else "stash@{0}";
    const listed = try pair.ours.line(io, &.{ "rev-parse", at });
    defer gpa.free(listed);
    var hex: [hash.max_hex_len]u8 = undefined;
    try std.testing.expectEqualStrings(listed, made.hex(&hex));
}

test "a stash of everything ends the pick, revert or merge under way, the staged kept or not, and a stash of a path leaves it, as git's does" {
    try testgit.inRefFormat(.files, struct {
        fn inFormat(format: testgit.RefFormat) !void {
            for (std.enums.values(UnderWay)) |op| {
                for ([_]Pushing{ .everything, .keep_index, .changed_path }) |how| try expectSameStash(format, op, how);
            }
            for ([_]UnderWay{ .pick, .merge_autostash }) |op| {
                for ([_]Pushing{ .untracked, .resolved_path }) |how| try expectSameStash(format, op, how);
            }
        }
    }.inFormat);
}

test "a stash of everything ends the pick, revert or merge under way in a reftable repository, as git's does" {
    try testgit.inRefFormat(.reftable, struct {
        fn inFormat(format: testgit.RefFormat) !void {
            for ([_]UnderWay{ .pick_first, .pick_detached, .revert, .merge, .merge_autostash }) |op| {
                for ([_]Pushing{ .everything, .changed_path }) |how| try expectSameStash(format, op, how);
            }
        }
    }.inFormat);
}

test "an abort that fails part of the way still names the autostashed work, and the next one brings it back" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    // What each holds another git's lock on: `ORIG_HEAD`'s write, then
    // `AUTO_MERGE`'s removal, each after the index is reset.
    for ([_][]const u8{ ".git/ORIG_HEAD.lock", ".git/AUTO_MERGE.lock" }) |held| {
        errdefer std.debug.print("held: {s}\n", .{held});
        var pair: Pair = undefined;
        try Pair.init(gpa, io, &pair, .files, conflictScript);
        defer pair.deinit();
        for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| {
            try r.writeFile(io, "b", "dirty\n");
            try history.gitMayFail(io, r, &.{ "merge", "-q", "--autostash", "topic" });
        }
        const stashed = try pair.ours.line(io, &.{ "rev-parse", "--verify", "MERGE_AUTOSTASH" });
        defer gpa.free(stashed);

        var repo = try pair.open(io);
        defer repo.deinit(io);
        try pair.ours.writeFile(io, held, "");
        try expect.failure(error.LockHeld, merging.abort(gpa, io, &repo, .{ .who = who, .grants = .none }));
        try pair.ours.dir.deleteFile(io, held);
        const named = try pair.ours.line(io, &.{ "rev-parse", "--verify", "MERGE_AUTOSTASH" });
        defer gpa.free(named);
        try std.testing.expectEqualStrings(stashed, named);

        try pair.git.exec(io, &.{ "merge", "--abort" });
        try expect.equal(stash.Restored.applied, (try merging.abort(gpa, io, &repo, .{ .who = who, .grants = .none })).?);
        try history.expectSameState(&pair, io, &merge_state, &.{"refs/stash"});
        const b = try pair.ours.readFile(io, "b");
        defer gpa.free(b);
        try std.testing.expectEqualStrings("dirty\n", b);
    }
}

test "what pre-commit stages is in the commit that concludes a merge or a pick, as it is in git commit's" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    for ([_][]const u8{ "merge", "cherry-pick" }) |operation| {
        errdefer std.debug.print("{s}\n", .{operation});
        var pair: Pair = undefined;
        try Pair.init(gpa, io, &pair, .files, conflictScript);
        defer pair.deinit();
        for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| {
            try history.gitMayFail(io, r, &.{ operation, "topic" });
            try r.writeFile(io, "f", "resolved\n");
            try r.exec(io, &.{ "add", "f" });
        }
        try bothHook(&pair, io, "pre-commit", "commit_record", "stage");

        const merges = std.mem.eql(u8, operation, "merge");
        try gitWithHooks(&pair, io, if (merges) &.{ "commit", "-q", "--no-edit" } else &.{ "cherry-pick", "--continue" });
        var repo = try pair.open(io);
        defer repo.deinit(io);
        var runner = try repo.hookRunner(io, .{ .environ = &pair.env }, .{ .output = .ignore });
        defer runner.deinit();
        if (merges) {
            // `--no-edit` keeps the list of conflicts, a comment.
            _ = try merging.conclude(gpa, io, &repo, .{ .who = who, .grants = .{ .programs = null, .hooks = &runner, .filters = .none }, .cleanup = .whitespace });
        } else {
            var outcome = try sequencer.proceed(gpa, io, &repo, .{ .who = who, .grants = .{ .programs = null, .hooks = &runner, .filters = .none } });
            defer outcome.deinit();
            try std.testing.expect(outcome.stopped == null);
        }
        const generated = try pair.ours.line(io, &.{ "show", "HEAD:gen.txt" });
        defer gpa.free(generated);
        try std.testing.expectEqualStrings("generated", generated);
        try history.expectSameState(&pair, io, &merge_state, &main_logs);
    }
}

test "a conflict left in the index refuses the conclusion before pre-commit runs, and a pick's names the path" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    for ([_][]const u8{ "merge", "cherry-pick" }) |operation| {
        errdefer std.debug.print("{s}\n", .{operation});
        var pair: Pair = undefined;
        try Pair.init(gpa, io, &pair, .files, conflictScript);
        defer pair.deinit();
        for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| try history.gitMayFail(io, r, &.{ operation, "topic" });
        try bothHook(&pair, io, "pre-commit", "commit_record", "stage");

        const merges = std.mem.eql(u8, operation, "merge");
        try gitWithHooks(&pair, io, if (merges) &.{ "commit", "-q", "--no-edit" } else &.{ "cherry-pick", "--continue" });
        var repo = try pair.open(io);
        defer repo.deinit(io);
        var runner = try repo.hookRunner(io, .{ .environ = &pair.env }, .{ .output = .ignore });
        defer runner.deinit();
        if (merges) {
            try expect.failure(error.UnresolvedConflicts, merging.conclude(gpa, io, &repo, .{ .who = who, .grants = .{ .programs = null, .hooks = &runner, .filters = .none } }));
        } else {
            var blocked: three_way.Blocked = .{};
            try expect.failure(error.UnresolvedConflicts, sequencer.proceed(gpa, io, &repo, .{ .who = who, .grants = .{ .programs = null, .hooks = &runner, .filters = .none }, .blocked = &blocked }));
            try std.testing.expectEqualStrings("f", blocked.path());
        }
        for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| try std.testing.expect(try r.readOptional(io, "gen.txt") == null);
        try history.expectSameState(&pair, io, &merge_state, &main_logs);
    }
}

test "a short name a commit and a blob begin with is refused for a merge and an instruction, as git refuses it, and is the commit's where git looks one up" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var pair: Pair = undefined;
    try Pair.init(gpa, io, &pair, .files, cleanScript);
    defer pair.deinit();
    const topic = try pair.ours.line(io, &.{ "rev-parse", "topic" });
    defer gpa.free(topic);
    var buffer: [32]u8 = undefined;
    const twin = try testgit.textNamed(&buffer, "", topic[0..4]);

    var repo = try pair.open(io);
    defer repo.deinit(io);
    _ = try repo.objectDatabase().write(io, .blob, twin);
    try expect.failure(error.AmbiguousPrefix, repo.objectDatabase().findPrefix(io, topic[0..4]));
    const named: hash.Oid = try .parse(.sha1, topic);
    try expect.failure(error.NotACommit, merging.resolve(gpa, io, &repo, topic[0..4]));
    try expect.equal(named, (try merging.resolve(gpa, io, &repo, topic)).oid);
    var sheet: sequencer.ResolverContext = .{ .repo = &repo, .io = io };
    try std.testing.expect(try sheet.resolve(topic[0..4]) == null);
    var looked_up: sequencer.ResolverContext = .{ .repo = &repo, .io = io, .shared = .commit };
    try expect.equal(named, (try looked_up.resolve(topic[0..4])).?.oid);
    try std.testing.expect(try looked_up.resolve(topic[0..3]) == null);
    // Too few digits name nothing.
    try expect.failure(error.NotACommit, merging.resolve(gpa, io, &repo, topic[0..3]));
    try std.testing.expect(try sheet.resolve(topic[0..3]) == null);
}

test "a stop concluded with a message of nothing but sign-offs is refused, as git commit refuses it" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    for ([_][]const u8{ "merge", "cherry-pick" }) |operation| {
        errdefer std.debug.print("{s}\n", .{operation});
        var pair: Pair = undefined;
        try Pair.init(gpa, io, &pair, .files, conflictScript);
        defer pair.deinit();
        for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| {
            try history.gitMayFail(io, r, &.{ operation, "topic" });
            try r.writeFile(io, "f", "resolved\n");
            try r.exec(io, &.{ "add", "f" });
            try r.writeFile(io, ".git/MERGE_MSG", "Signed-off-by: Fixture <fixture@example.com>\n");
        }
        const merges = std.mem.eql(u8, operation, "merge");
        pair.git.report_failures = false;
        try expect.failure(error.GitFailed, pair.git.exec(io, if (merges) &.{ "commit", "-q", "--no-edit" } else &.{ "cherry-pick", "--continue" }));
        pair.git.report_failures = true;
        var repo = try pair.open(io);
        defer repo.deinit(io);
        if (merges) {
            try expect.failure(error.EmptyMessage, merging.conclude(gpa, io, &repo, .{ .who = who, .grants = .none }));
        } else {
            try expect.failure(error.EmptyMessage, sequencer.proceed(gpa, io, &repo, .{ .who = who, .grants = .none }));
        }
        try history.expectSameState(&pair, io, &merge_state, &main_logs);
    }
}

/// `topic` one commit ahead of `main`, changing and adding a file with a
/// filter; every blob is as the filter cleans it.
fn filteredAheadScript(io: Io, repo: *testgit.Repo) anyerror!void {
    try repo.writeFile(io, ".gitattributes", "*.up filter=up\n");
    try repo.writeFile(io, "a.up", "HELLO\n");
    try repo.exec(io, &.{ "add", "-A" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "base" });
    try repo.exec(io, &.{ "checkout", "-q", "-b", "topic" });
    try repo.writeFile(io, "a.up", "TOPIC\n");
    try repo.writeFile(io, "new.up", "NEW\n");
    try repo.exec(io, &.{ "add", "-A" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "topic" });
    try repo.exec(io, &.{ "checkout", "-q", "main" });
}

test "a fast-forward writes files through their required filter, in a merge, a pick and a rebase, and changes nothing where it cannot run" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const clean = try testgit.fixtureCommand(gpa, suite.path(.process_fixture), "upper");
    defer gpa.free(clean);
    const smudge = try testgit.fixtureCommand(gpa, suite.path(.process_fixture), "lower");
    defer gpa.free(smudge);
    const Operation = enum { merge, pick, rebase };
    for ([_]Operation{ .merge, .pick, .rebase }) |operation| {
        errdefer std.debug.print("{t}\n", .{operation});
        var pair: Pair = undefined;
        try Pair.init(gpa, io, &pair, .files, filteredAheadScript);
        defer pair.deinit();
        for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| {
            try r.setConfig(io, "filter.up.clean", clean);
            try r.setConfig(io, "filter.up.smudge", smudge);
            try r.setConfig(io, "filter.up.required", "true");
        }
        var repo = try pair.open(io);
        defer repo.deinit(io);
        var drivers = try repo.loadFilters(io, .{});
        defer drivers.deinit(io);
        const programs: program.Programs = .{ .environ = &pair.env };
        const topic = try merging.resolve(gpa, io, &repo, "topic");
        switch (operation) {
            .merge => {
                try expect.failure(error.UnsupportedAttribute, merging.start(gpa, io, &repo, topic, .{ .who = who, .grants = .none }));
                try expectHello(io, &pair);
                try pair.git.exec(io, &.{ "merge", "-q", "topic" });
                var outcome = try merging.start(gpa, io, &repo, topic, .{ .who = who, .grants = .{ .programs = programs, .hooks = null, .filters = .{ .drivers = &drivers } } });
                defer outcome.deinit();
                try expect.equal(merging.Outcome.Result.fast_forward, outcome.result);
            },
            .pick => {
                try expect.failure(error.UnsupportedAttribute, sequencer.pick(gpa, io, &repo, &.{topic.oid}, .{ .who = who, .allow_ff = true, .grants = .none }));
                try expectHello(io, &pair);
                try pair.git.exec(io, &.{ "cherry-pick", "--ff", "topic" });
                var outcome = try sequencer.pick(gpa, io, &repo, &.{topic.oid}, .{ .who = who, .allow_ff = true, .grants = .{ .programs = programs, .hooks = null, .filters = .{ .drivers = &drivers } } });
                defer outcome.deinit();
            },
            .rebase => {
                try pair.git.exec(io, &.{ "rebase", "-q", "topic" });
                var outcome = try rebase.start(gpa, io, &repo, topic.oid, .{ .who = who, .onto_name = "topic", .grants = .{ .programs = programs, .hooks = null, .filters = .{ .drivers = &drivers } } });
                defer outcome.deinit();
            },
        }
        const written = try pair.ours.readFile(io, "new.up");
        defer gpa.free(written);
        try std.testing.expectEqualStrings("new\n", written);
        try history.expectSameState(&pair, io, &merge_state, &main_logs);
    }
}

/// `filteredAheadScript`'s `main` as it was, nothing of `topic`'s there.
fn expectHello(io: Io, pair: *Pair) !void {
    const a = try pair.ours.readFile(io, "a.up");
    defer pair.gpa.free(a);
    try std.testing.expectEqualStrings("HELLO\n", a);
    try std.testing.expect(try pair.ours.readOptional(io, "new.up") == null);
}

test "branch.<name>.mergeOptions decides the autostash and the signature check over merge's settings, and the caller over both" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const cases = [_]struct { setting: []const u8, config: []const u8, args: []const []const u8 = &.{}, given: ?bool = null, stashes: bool }{
        .{ .setting = "--autostash", .config = "false", .stashes = true },
        .{ .setting = "--no-autostash", .config = "true", .stashes = false },
        .{ .setting = "--no-autostash", .config = "false", .args = &.{"--autostash"}, .given = true, .stashes = true },
    };
    for (cases) |case| {
        errdefer std.debug.print("{s} over {s}\n", .{ case.setting, case.config });
        var pair: Pair = undefined;
        try Pair.init(gpa, io, &pair, .files, conflictScript);
        defer pair.deinit();
        for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| {
            try r.setConfig(io, "merge.autoStash", case.config);
            try r.setConfig(io, "branch.main.mergeOptions", case.setting);
            try r.writeFile(io, "b", "dirty\n");
        }
        const args = try std.mem.concat(gpa, []const u8, &.{ &.{"merge"}, case.args, &.{"topic"} });
        defer gpa.free(args);
        try history.gitMayFail(io, &pair.git, args);
        var repo = try pair.open(io);
        defer repo.deinit(io);
        const target = try merging.resolve(gpa, io, &repo, "topic");
        var outcome = try merging.start(gpa, io, &repo, target, .{ .who = who, .autostash = case.given, .grants = .none });
        defer outcome.deinit();
        try expect.equal(case.stashes, outcome.autostash != null);
        try history.expectSameState(&pair, io, &merge_state, &main_logs);
    }

    var pair: Pair = undefined;
    try Pair.init(gpa, io, &pair, .files, cleanScript);
    defer pair.deinit();
    for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| try r.setConfig(io, "branch.main.mergeOptions", "--verify-signatures");
    pair.git.report_failures = false;
    try expect.failure(error.GitFailed, pair.git.exec(io, &.{ "merge", "--no-edit", "topic" }));
    pair.git.report_failures = true;
    var repo = try pair.open(io);
    defer repo.deinit(io);
    const target = try merging.resolve(gpa, io, &repo, "topic");
    try expect.failure(error.SigningRequiresPrograms, merging.start(gpa, io, &repo, target, .{ .who = who, .grants = .none }));
    const programs: program.Programs = .{ .environ = &pair.env };
    try expect.failure(error.MissingSignature, merging.start(gpa, io, &repo, target, .{ .who = who, .signing = .{ .programs = programs }, .grants = .none }));
    try history.expectSameState(&pair, io, &.{ "MERGE_HEAD", "MERGE_MSG", "MERGE_MODE", "MERGE_AUTOSTASH" }, &main_logs);
}

/// `main` and `topic` each with a commit of its own; topic changes `b`,
/// removes `gone`, brings `new/t`, and has a file where main's
/// `.gitignore` ignores one.
fn overIgnoredScript(io: Io, repo: *testgit.Repo) anyerror!void {
    try repo.writeFile(io, "b", "b\n");
    try repo.writeFile(io, "gone", "gone\n");
    try repo.writeFile(io, ".gitignore", "kept\n");
    try repo.exec(io, &.{ "add", "-A" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "base" });
    try repo.exec(io, &.{ "checkout", "-q", "-b", "topic" });
    try repo.writeFile(io, "b", "topic's\n");
    try repo.writeFile(io, "new/t", "t\n");
    try repo.writeFile(io, "kept", "topic's\n");
    try repo.exec(io, &.{ "add", "-Af", "." });
    try repo.exec(io, &.{ "rm", "-q", "gone" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "topic" });
    try repo.exec(io, &.{ "checkout", "-q", "main" });
    try repo.writeFile(io, "m", "m\n");
    try repo.exec(io, &.{ "add", "-A" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "main" });
    try repo.writeFile(io, "kept", "mine\n");
    try repo.writeFile(io, "m", "changed\n");
}

test "a merge that fails before its index is written puts its files back, and names the ignored one it cannot" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var pair: Pair = undefined;
    try Pair.init(gpa, io, &pair, .files, overIgnoredScript);
    defer pair.deinit();
    // The one write between the files and the index has a directory in its way.
    try pair.ours.writeFile(io, ".git/AUTO_MERGE/in-the-way", "");
    var repo = try pair.open(io);
    defer repo.deinit(io);
    const topic = try merging.resolve(gpa, io, &repo, "topic");
    var left: three_way.NotPutBack = .init(gpa);
    defer left.deinit();
    if (merging.start(gpa, io, &repo, topic, .{ .who = who, .grants = .none, .not_put_back = &left })) |made| {
        var outcome = made;
        outcome.deinit();
        return error.NothingStoppedIt;
    } else |err| {
        errdefer std.debug.print("stopped by {t}\n", .{err});
        try expect.equal(1, left.paths.items.len);
    }
    try expect.equalSlices(u8, "kept", left.paths.items[0]);
    const dir = pair.ours.dir;
    for ([_][2][]const u8{ .{ "b", "b\n" }, .{ "gone", "gone\n" }, .{ "m", "changed\n" } }) |file| {
        const holds = try dir.readFileAlloc(io, file[0], gpa, .unlimited);
        defer gpa.free(holds);
        try expect.equalSlices(u8, file[1], holds);
    }
    try expect.failure(error.FileNotFound, dir.access(io, "new", .{}));
    try expect.equal(false, try merging.inProgress(io, &repo));
}

/// `topic` changes `.gitattributes` at the top and below it, brings one and
/// takes one away, and changes a file under each. `main` has a commit of its
/// own.
fn attributesScript(io: Io, repo: *testgit.Repo) anyerror!void {
    for ([_][2][]const u8{
        .{ ".gitattributes", "# none\n" },
        .{ "sub/.gitattributes", "# none\n" },
        .{ "gone/.gitattributes", "* text eol=crlf\n" },
        .{ "sub/c", "c\n" },
        .{ "new/b", "b\n" },
        .{ "gone/d", "d\n" },
    }) |file| try repo.writeFile(io, file[0], file[1]);
    try repo.exec(io, &.{ "add", "-A" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "base" });
    try repo.exec(io, &.{ "checkout", "-q", "-b", "topic" });
    for ([_][2][]const u8{
        .{ ".gitattributes", "* text eol=crlf\n" },
        .{ "sub/.gitattributes", "# topic\n" },
        .{ "new/.gitattributes", "b text eol=crlf\n" },
        .{ "sub/c", "topic's\n" },
        .{ "new/b", "topic's\n" },
        .{ "gone/d", "topic's\n" },
    }) |file| try repo.writeFile(io, file[0], file[1]);
    try repo.dir.deleteFile(io, "gone/.gitattributes");
    try repo.exec(io, &.{ "add", "-A" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "topic" });
    try repo.exec(io, &.{ "checkout", "-q", "main" });
    try repo.writeFile(io, "m", "m\n");
    try repo.exec(io, &.{ "add", "-A" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "main" });
}

test "a stopped merge puts its files back by the attributes from before it" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var pair: Pair = undefined;
    try Pair.init(gpa, io, &pair, .files, attributesScript);
    defer pair.deinit();
    // The one write between the files and the index has a directory in its way.
    try pair.ours.writeFile(io, ".git/AUTO_MERGE/in-the-way", "");
    var repo = try pair.open(io);
    defer repo.deinit(io);
    const topic = try merging.resolve(gpa, io, &repo, "topic");
    var left: three_way.NotPutBack = .init(gpa);
    defer left.deinit();
    if (merging.start(gpa, io, &repo, topic, .{ .who = who, .grants = .none, .not_put_back = &left })) |made| {
        var outcome = made;
        outcome.deinit();
        return error.NothingStoppedIt;
    } else |err| {
        errdefer std.debug.print("stopped by {t}, {d} left\n", .{ err, left.paths.items.len });
        try expect.equal(0, left.paths.items.len);
    }
    // As git's checkout of `main` wrote them, `gone/` with its own endings.
    for ([_][2][]const u8{
        .{ ".gitattributes", "# none\n" },
        .{ "sub/.gitattributes", "# none\n" },
        .{ "gone/.gitattributes", "* text eol=crlf\r\n" },
        .{ "sub/c", "c\n" },
        .{ "new/b", "b\n" },
        .{ "gone/d", "d\r\n" },
    }) |file| {
        errdefer std.debug.print("{s}\n", .{file[0]});
        for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |git| {
            const holds = try git.readFile(io, file[0]);
            defer gpa.free(holds);
            try expect.equalSlices(u8, file[1], holds);
        }
    }
    try expect.failure(error.FileNotFound, pair.ours.dir.access(io, "new/.gitattributes", .{}));
}

/// `topic` brings a submodule under a directory of its own, and has one
/// where `main` has the file `was`.
fn submodulesScript(io: Io, repo: *testgit.Repo) anyerror!void {
    try repo.writeFile(io, "was", "a file\n");
    try repo.exec(io, &.{ "add", "-A" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "base" });
    try repo.exec(io, &.{ "checkout", "-q", "-b", "topic" });
    try repo.exec(io, &.{ "rm", "-q", "was" });
    for ([_][]const u8{ "libs/deep/one", "was" }) |path| {
        var buf: [96]u8 = undefined;
        try repo.exec(io, &.{ "update-index", "--add", "--cacheinfo", try std.mem.print(&buf, "160000,1234567890123456789012345678901234567890,{s}", .{path}) });
    }
    try repo.exec(io, &.{ "commit", "-q", "-m", "topic" });
    try repo.exec(io, &.{ "checkout", "-q", "main" });
    try repo.writeFile(io, "m", "m\n");
    try repo.exec(io, &.{ "add", "-A" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "main" });
}

test "a stopped merge takes the directories it made for submodules away again, and the file one replaced comes back" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var pair: Pair = undefined;
    try Pair.init(gpa, io, &pair, .files, submodulesScript);
    defer pair.deinit();
    // The one write between the files and the index has a directory in its way.
    try pair.ours.writeFile(io, ".git/AUTO_MERGE/in-the-way", "");
    var repo = try pair.open(io);
    defer repo.deinit(io);
    const topic = try merging.resolve(gpa, io, &repo, "topic");
    var left: three_way.NotPutBack = .init(gpa);
    defer left.deinit();
    if (merging.start(gpa, io, &repo, topic, .{ .who = who, .grants = .none, .not_put_back = &left })) |made| {
        var outcome = made;
        outcome.deinit();
        return error.NothingStoppedIt;
    } else |err| {
        errdefer std.debug.print("stopped by {t}, {d} left\n", .{ err, left.paths.items.len });
        try expect.equal(0, left.paths.items.len);
    }
    try expect.failure(error.FileNotFound, pair.ours.dir.access(io, "libs", .{}));
    const holds = try pair.ours.dir.readFileAlloc(io, "was", gpa, .unlimited);
    defer gpa.free(holds);
    try expect.equalSlices(u8, "a file\n", holds);
}

test "a submodule's directory with something in it by the time the merge is stopped stays, and is named" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    try git.writeFile(io, "libs/full/kept", "someone's\n");
    try git.dir.createDirPath(io, "libs/empty");
    var repo = try Repository.open(gpa, io, git.dir, .{});
    defer repo.deinit(io);
    var touched: put_back.Touched = .init(gpa);
    defer touched.deinit();
    for ([_][]const u8{ "libs/full", "libs/empty", "libs/never" }) |path| try touched.note(path, .no_submodule);
    var left: three_way.NotPutBack = .init(gpa);
    defer left.deinit();
    touched.putBack(io, &repo, .none, &left);
    try expect.equal(1, left.paths.items.len);
    try expect.equalSlices(u8, "libs/full", left.paths.items[0]);
    try git.dir.access(io, "libs/full/kept", .{});
    try expect.failure(error.FileNotFound, git.dir.access(io, "libs/empty", .{}));
}

test "a file written again by the rules of a merge whose .gitattributes will not go is named with it" {
    // A directory that takes no change stops neither Windows nor root.
    if (builtin.target.os.tag == .windows or std.c.getuid() == 0) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    const names = [_][]const u8{ "a.txt", "shut/in/a.txt", "shut/.gitattributes", "shutter/a.txt" };
    for (names) |name| try git.writeFile(io, name, if (std.mem.endsWith(u8, name, ".txt")) "ours\n" else "*.txt text eol=lf\n");
    try git.exec(io, &.{ "add", "-A" });
    try git.exec(io, &.{ "commit", "-q", "-m", "base" });
    for (names) |name| try git.writeFile(io, name, if (std.mem.endsWith(u8, name, ".txt")) "theirs\n" else "*.txt text eol=crlf\n");
    var repo = try Repository.open(gpa, io, git.dir, .{});
    defer repo.deinit(io);
    var touched: put_back.Touched = .init(gpa);
    defer touched.deinit();
    {
        var index = try repo.openIndex(io);
        defer index.deinit();
        for (names) |name| {
            const entry = index.find(name).?;
            try touched.note(name, .{ .entry = .{ .mode = entry.mode, .oid = entry.oid } });
        }
    }
    try git.dir.setFilePermissions(io, "shut", .fromMode(0o555), .{});
    defer git.dir.setFilePermissions(io, "shut", .fromMode(0o755), .{}) catch {};
    var left: three_way.NotPutBack = .init(gpa);
    defer left.deinit();
    touched.putBack(io, &repo, .none, &left);
    try expect.equal(2, left.paths.items.len);
    try expect.equalSlices(u8, "shut/.gitattributes", left.paths.items[0]);
    try expect.equalSlices(u8, "shut/in/a.txt", left.paths.items[1]);
    for ([_][]const u8{ "a.txt", "shutter/a.txt" }) |name| {
        const holds = try git.readFile(io, name);
        defer gpa.free(holds);
        try expect.equalSlices(u8, "ours\n", holds);
    }
}
