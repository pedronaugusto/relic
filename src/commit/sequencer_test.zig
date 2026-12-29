//! What a sequence of picks costs, and that it is git's all the same.

const std = @import("std");
const shakedown = @import("shakedown");
const expect = shakedown.expect;
const Io = std.Io;

const hash = @import("../hash/hash.zig");
const history = @import("../testing/history.zig");
const testgit = @import("../testing/git.zig");
const testing_io = @import("../testing/io.zig");
const fs = @import("../fs/fs.zig");
const Repository = @import("../repo/repo.zig").Repository;
const sequencer = @import("sequencer.zig");
const under_way = @import("../repo/under_way.zig");
const object = @import("../object/object.zig");
const three_way = @import("../merge/three_way.zig");

const Oid = hash.Oid;
const Pair = history.Pair;
const who = history.who;

/// How many commits `topic` has over `main`, and how long each message is.
const picks = 100;
const subject_len = 1000;

/// `topic`: `picks` commits after the base, each changing `f` and with a
/// long subject. `main` has a commit of its own.
fn longScript(io: Io, repo: *testgit.Repo) anyerror!void {
    try repo.writeFile(io, "f", "0\n");
    try repo.exec(io, &.{ "add", "f" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "base" });
    var stream: std.Io.Writer.Allocating = .init(repo.gpa);
    defer stream.deinit();
    const w = &stream.writer;
    for (1..picks + 1) |n| {
        try w.writeAll("commit refs/heads/topic\ncommitter Fixture <fixture@example.com> 1700000000 +0000\n");
        try w.print("data {d}\n", .{subject_len});
        try w.print("{d:0>4} ", .{n});
        try w.splatByteAll('s', subject_len - 6);
        try w.writeAll("\n\n");
        if (n == 1) try w.writeAll("from refs/heads/main^0\n");
        try w.writeAll("M 100644 inline f\ndata 4\n");
        try w.print("{d:0>3}\n\n", .{n});
    }
    repo.gpa.free(try repo.runInput(io, &.{ "fast-import", "--quiet" }, stream.written()));
    try repo.writeFile(io, "m", "m\n");
    try repo.exec(io, &.{ "add", "m" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "main" });
}

test "a sequence of picks holds its sheet once, not what is left of it at every step" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var pair: Pair = undefined;
    try Pair.init(gpa, io, &pair, .files, longScript);
    defer pair.deinit();
    const listed = try pair.ours.run(io, &.{ "rev-list", "--reverse", "main..topic" });
    defer gpa.free(listed);
    var commits: std.ArrayList(Oid) = .empty;
    defer commits.deinit(gpa);
    var lines = std.mem.tokenizeScalar(u8, listed, '\n');
    while (lines.next()) |line| try commits.append(gpa, try Oid.parse(.sha1, line));
    try expect.equal(@as(usize, picks), commits.items.len);

    try pair.git.exec(io, &.{ "cherry-pick", "main..topic" });
    var repo = try pair.open(io);
    defer repo.deinit(io);
    var outcome = try sequencer.pick(gpa, io, &repo, commits.items, .{ .who = who, .grants = .none });
    defer outcome.deinit();
    try std.testing.expect(outcome.stopped == null);
    try history.expectSameState(&pair, io, &.{ "sequencer/todo", "CHERRY_PICK_HEAD", "MERGE_MSG" }, &.{ "HEAD", "refs/heads/main" });

    // What the sheets add up to when each step has its own.
    const all_sheets = picks * (picks + 1) / 2 * subject_len;
    try std.testing.expect(outcome.arena.promote(gpa).queryCapacity() < all_sheets);
}

/// `topic`: two commits on `main`'s.
fn aheadScript(io: Io, repo: *testgit.Repo) anyerror!void {
    try repo.writeFile(io, "f", "base\n");
    try repo.exec(io, &.{ "add", "f" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "base" });
    try repo.exec(io, &.{ "checkout", "-q", "-b", "topic" });
    for ([_][]const u8{ "one", "two" }) |name| {
        try repo.writeFile(io, name, name);
        try repo.exec(io, &.{ "add", name });
        try repo.exec(io, &.{ "commit", "-q", "-m", name });
    }
    try repo.exec(io, &.{ "checkout", "-q", "main" });
}

test "a pick that could fast-forward is refused with anything staged, as git's is, and HEAD stays" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    for ([_]bool{ false, true }) |both| {
        var pair: Pair = undefined;
        try Pair.init(gpa, io, &pair, .files, aheadScript);
        defer pair.deinit();
        for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| {
            try r.writeFile(io, "notes.txt", "staged\n");
            try r.exec(io, &.{ "add", "notes.txt" });
        }
        const args: []const []const u8 = &.{ "cherry-pick", "--ff", "topic~1", "topic" };
        try history.gitMayFail(io, &pair.git, if (both) args else args[0..3]);
        var repo = try pair.open(io);
        defer repo.deinit(io);
        const commits = [_]Oid{ try history.oidOf(gpa, io, &pair.ours, "topic~1"), try history.oidOf(gpa, io, &pair.ours, "topic") };
        var blocked: three_way.Blocked = .{};
        try expect.failure(error.DirtyIndex, sequencer.pick(gpa, io, &repo, if (both) &commits else commits[0..1], .{ .who = who, .allow_ff = true, .blocked = &blocked, .grants = .none }));
        try std.testing.expectEqualStrings("notes.txt", blocked.path());
        try history.expectSameState(&pair, io, &.{ "sequencer/todo", "sequencer/head", "sequencer/abort-safety", "sequencer/opts", "CHERRY_PICK_HEAD", "MERGE_MSG" }, &.{ "HEAD", "refs/heads/main" });
    }
}

test "a conflicted pick or revert canceled anywhere has no conflict in the index that abort does not know of" {
    const gpa = std.testing.allocator;
    const Sweep = struct {
        source: testgit.Repo,
        commit: Oid,
        reverts: bool,
        copy: ?testgit.Repo = null,

        pub fn setUp(s: *@This(), _: *shakedown.FaultIo) !void {
            const io = std.testing.io;
            s.copy = try testgit.Repo.copyOfUnrefreshed(gpa, io, &s.source);
            // One time for each run, the index after its files.
            const at: Io.Timestamp = .{ .nanoseconds = @as(i96, testgit.fixture_date) * std.time.ns_per_s };
            try fs.setTimestamps(io, s.copy.?.dir, "f", .{ .modify_timestamp = .{ .new = at } });
            try fs.setTimestamps(io, s.copy.?.dir, ".git/index", .{ .modify_timestamp = .{ .new = .{ .nanoseconds = at.nanoseconds + 10 * std.time.ns_per_s } } });
        }
        pub fn tearDown(s: *@This()) void {
            if (s.copy) |*c| c.deinit();
            s.copy = null;
        }
        pub fn run(s: *@This(), io: Io) !void {
            var repo = try Repository.open(gpa, io, s.copy.?.dir, .{});
            defer repo.deinit(io);
            var unwritable: testing_io.Unwritable = .init(std.testing.io, .{});
            _ = try repo.timestampResolution(unwritable.io());
            const options: sequencer.Options = .{ .who = who, .grants = .none };
            var outcome = try (if (s.reverts) sequencer.revert(gpa, io, &repo, &.{s.commit}, options) else sequencer.pick(gpa, io, &repo, &.{s.commit}, options));
            defer outcome.deinit();
            try expect.equal(sequencer.Stop.conflict, outcome.stopped.?);
        }
        pub fn check(s: *@This(), run_io: Io, result: anyerror!void, injected: ?shakedown.Injected) !void {
            const io = std.testing.io;
            var repo = try Repository.open(gpa, io, s.copy.?.dir, .{});
            defer repo.deinit(io);
            const unmerged = blk: {
                var index = try repo.openIndex(io);
                defer index.deinit();
                for (index.entries.items) |entry| if (entry.stage != 0) break :blk true;
                break :blk false;
            };
            if (unmerged) {
                try expect.equal(@as(?sequencer.Action, if (s.reverts) .revert else .pick), try sequencer.inProgress(io, &repo));
                try sequencer.abort(gpa, io, &repo, .{ .who = who, .grants = .none });
                const left = try s.copy.?.run(io, &.{ "status", "--porcelain" });
                defer gpa.free(left);
                try std.testing.expectEqualStrings("", left);
            }
            try testing_io.cancelKept(run_io, result, injected);
        }
    };
    const io = std.testing.io;
    var pair: Pair = undefined;
    try Pair.init(gpa, io, &pair, .files, struct {
        fn script(i: Io, repo: *testgit.Repo) anyerror!void {
            for ([_][]const u8{ "base", "first", "second" }) |text| {
                try repo.writeFile(i, "f", text);
                try repo.exec(i, &.{ "add", "f" });
                try repo.exec(i, &.{ "commit", "-q", "-m", text });
            }
            try repo.exec(i, &.{ "branch", "topic" });
            try repo.exec(i, &.{ "reset", "-q", "--hard", "HEAD~2" });
            try repo.exec(i, &.{ "checkout", "-q", "topic" });
        }
    }.script);
    defer pair.deinit();
    // `first` taken back from under `second`.
    var revert: Sweep = .{ .source = pair.ours, .commit = try history.oidOf(gpa, io, &pair.ours, "topic~1"), .reverts = true };
    try testing_io.everyCancel(gpa, io, &revert);
    // `second` on `base`, without `first`.
    try pair.ours.exec(io, &.{ "checkout", "-q", "main" });
    var pick: Sweep = .{ .source = pair.ours, .commit = try history.oidOf(gpa, io, &pair.ours, "topic"), .reverts = false };
    try testing_io.everyCancel(gpa, io, &pick);
}

test "no memory to read CHERRY_PICK_HEAD or REVERT_HEAD is an error, not neither of them there" {
    const io = std.testing.io;
    var git = try testgit.Repo.init(std.testing.allocator, io, &.{});
    defer git.deinit();
    try git.writeFile(io, "f", "1\n");
    try git.exec(io, &.{ "add", "f" });
    try git.exec(io, &.{ "commit", "-q", "-m", "one" });
    for ([_][]const u8{ "CHERRY_PICK_HEAD", "REVERT_HEAD" }) |name| {
        try git.exec(io, &.{ "update-ref", name, "HEAD" });
        var failing: std.testing.FailingAllocator = .init(std.testing.allocator, .{});
        var repo = try Repository.open(failing.allocator(), io, git.dir, .{});
        defer repo.deinit(io);
        const before = failing.alloc_index;
        try std.testing.expect(try under_way.isPicking(io, &repo));
        const last = failing.alloc_index;
        try std.testing.expect(last > before);
        for (0..last - before) |at| {
            failing.fail_index = failing.alloc_index + at;
            try expect.failure(error.OutOfMemory, under_way.isPicking(io, &repo));
            failing.fail_index = std.math.maxInt(usize);
        }
        try git.exec(io, &.{ "update-ref", "-d", name });
    }
}

/// A pick under way and, of its sequence, the files of `kept`.
fn plantPick(git: *testgit.Repo, oid: []const u8, todo: []const u8, kept: []const []const u8) !void {
    const io = std.testing.io;
    try git.dir.deleteTree(io, ".git/sequencer");
    try git.writeFile(io, ".git/CHERRY_PICK_HEAD", oid);
    for (kept) |name| {
        const path = try std.testing.allocator.print(".git/sequencer/{s}", .{name});
        defer std.testing.allocator.free(path);
        try git.writeFile(io, path, if (std.mem.eql(u8, name, "todo")) todo else oid);
    }
}

fn expectNoPick(git: *testgit.Repo) !void {
    for ([_][]const u8{ ".git/sequencer", ".git/CHERRY_PICK_HEAD" }) |path| {
        errdefer std.debug.print("{s}\n", .{path});
        try expect.failure(error.FileNotFound, git.dir.access(std.testing.io, path, .{}));
    }
}

test "the end of a sequence's last pick canceled anywhere is finished by the next one" {
    const gpa = std.testing.allocator;
    const Sweep = struct {
        git: *testgit.Repo,
        oid: []const u8,

        pub fn setUp(s: *@This(), _: *shakedown.FaultIo) !void {
            try plantPick(s.git, s.oid, "pick one\n", &.{ "todo", "head", "abort-safety", "opts" });
        }
        pub fn tearDown(_: *@This()) void {}
        pub fn run(s: *@This(), io: Io) !void {
            var repo = try Repository.open(gpa, io, s.git.dir, .{});
            defer repo.deinit(io);
            try under_way.endLastPick(io, &repo, null);
        }
        pub fn check(s: *@This(), run_io: Io, result: anyerror!void, injected: ?shakedown.Injected) !void {
            const io = std.testing.io;
            if (result) |_| try expectNoPick(s.git) else |_| {
                var repo = try Repository.open(gpa, io, s.git.dir, .{});
                defer repo.deinit(io);
                try under_way.endLastPick(io, &repo, null);
                try expectNoPick(s.git);
            }
            try testing_io.cancelKept(run_io, result, injected);
        }
    };
    const io = std.testing.io;
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    try git.writeFile(io, "f", "one\n");
    try git.exec(io, &.{ "add", "-A" });
    try git.exec(io, &.{ "commit", "-q", "-m", "one" });
    const oid = try git.run(io, &.{ "rev-parse", "HEAD" });
    defer gpa.free(oid);
    var sweep: Sweep = .{ .git = &git, .oid = oid };
    try testing_io.everyCancel(gpa, io, &sweep);
}

test "a sequence with no instructions goes with its pick, and one with more to do stays" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    try git.writeFile(io, "f", "one\n");
    try git.exec(io, &.{ "add", "-A" });
    try git.exec(io, &.{ "commit", "-q", "-m", "one" });
    const oid = try git.run(io, &.{ "rev-parse", "HEAD" });
    defer gpa.free(oid);
    var repo = try Repository.open(gpa, io, git.dir, .{});
    defer repo.deinit(io);
    // What a crash in the middle of taking the directory away leaves.
    try plantPick(&git, oid, "", &.{ "head", "opts" });
    try under_way.endLastPick(io, &repo, null);
    try expectNoPick(&git);
    try plantPick(&git, oid, "pick one\npick two\n", &.{ "todo", "head" });
    try under_way.endLastPick(io, &repo, null);
    try expect.failure(error.FileNotFound, git.dir.access(io, ".git/CHERRY_PICK_HEAD", .{}));
    try git.dir.access(io, ".git/sequencer/todo", .{});
}

test "a commit that cannot be built for want of memory is OutOfMemory" {
    const Check = struct {
        fn run(gpa: std.mem.Allocator) !void {
            const zero: Oid = .zero(.sha1);
            const bytes = try object.Commit.build(gpa, .sha1, .{ .tree = zero, .parents = &.{zero}, .author = who, .committer = who, .message = "m\n" });
            gpa.free(bytes);
        }
    };
    var no_resize: shakedown.alloc.NoResize = .init(std.testing.allocator);
    try std.testing.checkAllAllocationFailures(no_resize.allocator(), Check.run, .{});
}
