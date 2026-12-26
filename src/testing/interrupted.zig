//! A merge, a cherry-pick, a rebase and a sparse checkout stopped at every
//! point they can be stopped at: by a cancel, and by memory that runs out.
//! Each move `HEAD`, the index and the working tree together, so what a
//! stopped one leaves is the question. It says what stopped it, leaks
//! nothing and holds no lock, and the repository then goes on: what is in
//! progress is aborted, back to where it began, or the operation is made
//! again and ends as the one never stopped did.

const std = @import("std");
const builtin = @import("builtin");
const expect = @import("shakedown").expect;
const shakedown = @import("shakedown");
const Io = std.Io;
const testing = std.testing;

const testgit = @import("git.zig");
const testing_io = @import("io.zig");
const settle = @import("every_cancel.zig").settle;
const repo_mod = @import("../repo/repo.zig");
const Repository = repo_mod.Repository;
const worktree = @import("../checkout/checkout.zig");
const sparse_checkout = @import("../worktree/sparse_checkout.zig");
const reset_mod = @import("../worktree/reset.zig");
const merging = @import("../commit/merging.zig");
const sequencer = @import("../commit/sequencer.zig");
const rebase = @import("../rebase/rebase.zig");
const object = @import("../object/object.zig");
const fs = @import("../fs/fs.zig");
const Oid = @import("../hash/hash.zig").Oid;

const Op = enum { merge, cherry_pick, rebase, sparse };

/// What stops the operation.
const Stopper = enum { cancel, memory };

const who: object.Signature = .{ .name = "Stop", .email = "stop@example.com", .when_secs = testgit.fixture_date, .offset_minutes = 0 };

/// `main` and `topic`, two commits each from one base: both change `both`,
/// apart, so its content is merged, and `topic` adds a file and takes one
/// away. A file git does not track lies beside them.
const Fixture = struct {
    git: testgit.Repo,
    main: Oid,
    topic: [2]Oid,

    fn init(gpa: std.mem.Allocator, io: Io) !Fixture {
        var git = try testgit.Repo.init(gpa, io, &.{});
        errdefer git.deinit();
        try git.writeFile(io, "both", "1\n2\n3\n4\n5\n6\n7\n8\n9\n");
        try git.writeFile(io, "d/kept", "kept\n");
        try git.writeFile(io, "e/gone", "gone\n");
        try git.exec(io, &.{ "add", "-A" });
        try git.exec(io, &.{ "commit", "-q", "-m", "base" });
        try git.exec(io, &.{ "checkout", "-q", "-b", "topic" });
        try git.writeFile(io, "both", "1\n2\n3\n4\n5\n6\n7\n8\nnine\n");
        try git.writeFile(io, "d/new", "new\n");
        try git.exec(io, &.{ "add", "-A" });
        try git.exec(io, &.{ "commit", "-q", "-m", "topic one" });
        try git.exec(io, &.{ "rm", "-q", "e/gone" });
        try git.exec(io, &.{ "commit", "-q", "-m", "topic two" });
        try git.exec(io, &.{ "checkout", "-q", "main" });
        try git.writeFile(io, "both", "one\n2\n3\n4\n5\n6\n7\n8\n9\n");
        try git.exec(io, &.{ "commit", "-q", "-am", "main one" });
        try git.writeFile(io, "d/kept", "kept on main\n");
        try git.exec(io, &.{ "commit", "-q", "-am", "main two" });
        try git.writeFile(io, "untracked", "mine\n");
        return .{
            .main = try named(gpa, io, &git, "main"),
            .topic = .{ try named(gpa, io, &git, "topic~1"), try named(gpa, io, &git, "topic") },
            .git = git,
        };
    }

    fn named(gpa: std.mem.Allocator, io: Io, git: *testgit.Repo, name: []const u8) !Oid {
        const hex = try git.run(io, &.{ "rev-parse", name });
        defer gpa.free(hex);
        return Oid.parse(.sha1, std.mem.trim(u8, hex, "\r\n"));
    }
};

const Stopped = struct {
    fixture: *Fixture,
    op: Op,
    copy: ?testgit.Repo = null,
    fio: ?*shakedown.FaultIo = null,
    gpa: std.mem.Allocator = undefined,
    /// Where the operation ends when nothing stops it.
    end: ?Oid = null,
    /// Runs that went on past what should have stopped them.
    lost: u32 = 0,
    aborted: u32 = 0,
    again: u32 = 0,
    finished: u32 = 0,
    half: u32 = 0,

    pub fn setUp(s: *Stopped, fio: *shakedown.FaultIo) !void {
        s.fio = fio;
        s.gpa = try fio.allocator(testing.allocator);
        s.copy = try testgit.Repo.copyOfUnrefreshed(testing.allocator, testing.io, &s.fixture.git);
        try settle(testing.io, &s.copy.?);
        if (s.op != .sparse) return;
        // A file whose stat is not the index's is one a sparse checkout
        // leaves where it is, as changed.
        try s.copy.?.exec(testing.io, &.{ "update-index", "-q", "--refresh" });
        try fs.setTimestamps(testing.io, s.copy.?.dir, ".git/index", .{ .modify_timestamp = .{ .new = .{ .nanoseconds = @as(i96, testgit.fixture_date + 10) * std.time.ns_per_s } } });
    }

    pub fn tearDown(s: *Stopped) void {
        if (s.copy) |*c| c.deinit();
        s.copy = null;
    }

    pub fn run(s: *Stopped, io: Io) !void {
        var repo = try Repository.open(s.gpa, io, s.copy.?.dir, .{});
        defer repo.deinit(io);
        var unwritable: testing_io.Unwritable = .init(testing.io, .{});
        _ = try repo.timestampResolution(unwritable.io());
        try s.make(s.gpa, io, &repo);
    }

    fn make(s: *Stopped, gpa: std.mem.Allocator, io: Io, repo: *Repository) !void {
        switch (s.op) {
            .merge => {
                var out = try merging.start(gpa, io, repo, .{ .oid = s.fixture.topic[1], .name = "topic", .kind = .branch }, .{ .who = who, .grants = .none });
                defer out.deinit();
                try expect.equal(.merged, out.result);
            },
            .cherry_pick => {
                var out = try sequencer.pick(gpa, io, repo, &s.fixture.topic, .{ .who = who, .grants = .none });
                defer out.deinit();
                try expect.equal(null, out.stopped);
            },
            .rebase => {
                var out = try rebase.start(gpa, io, repo, s.fixture.topic[1], .{ .who = who, .grants = .none });
                defer out.deinit();
                try expect.equal(.done, out.result);
            },
            .sparse => {
                const out = try sparse_checkout.set(io, repo, &.{"d"}, .{ .grants = .none });
                try testing.expect(out.index_written);
            },
        }
    }

    pub fn check(s: *Stopped, _: Io, result: anyerror!void, injected: ?shakedown.Injected) !void {
        const io = testing.io;
        const gpa = testing.allocator;
        const at = injected orelse {
            try result;
            var repo = try Repository.open(gpa, io, s.copy.?.dir, .{});
            defer repo.deinit(io);
            if (s.end == null) s.end = try headOf(io, &repo);
            return s.ended(io, &repo);
        };
        const wanted: anyerror = if (at.fault == .cancel) error.Canceled else error.OutOfMemory;
        if (result) |_| {
            s.lost += 1;
            s.say(at.step, "went on past it");
        } else |err| if (err != wanted) {
            s.say(at.step, @errorName(err));
            return err;
        }
        s.goesOn(io, gpa) catch |err| {
            s.say(at.step, "left what cannot go on");
            return err;
        };
    }

    /// The repository after a run that was stopped: whole again by an abort,
    /// or by the operation made once more.
    fn goesOn(s: *Stopped, io: Io, gpa: std.mem.Allocator) !void {
        var repo = try Repository.open(gpa, io, s.copy.?.dir, .{});
        defer repo.deinit(io);
        const waits = switch (s.op) {
            .merge => try merging.inProgress(io, &repo),
            .cherry_pick => try sequencer.inProgress(io, &repo) != null,
            .rebase => try rebase.inProgress(io, &repo),
            .sparse => false,
        };
        if (waits) {
            switch (s.op) {
                .merge => _ = try merging.abort(gpa, io, &repo, .{ .who = who, .grants = .none }),
                .cherry_pick => try sequencer.abort(gpa, io, &repo, .{ .who = who, .grants = .none }),
                .rebase => _ = try rebase.abort(gpa, io, &repo, .{ .who = who, .grants = .none }),
                .sparse => unreachable, // unreachable: nothing of it waits
            }
            s.aborted += 1;
            try expect.equal(s.fixture.main, try headOf(io, &repo));
            return s.cleanOrReset(io, gpa, &repo);
        }
        if (s.op == .cherry_pick) try expect.failure(error.NoSequencerInProgress, sequencer.abort(gpa, io, &repo, .{ .who = who, .grants = .none }));
        const head = try headOf(io, &repo);
        if (s.op != .sparse and head.eql(s.end.?)) {
            s.finished += 1;
            return s.ended(io, &repo);
        }
        try expect.equal(s.fixture.main, head);
        if (s.op != .sparse) try s.cleanOrReset(io, gpa, &repo);
        s.again += 1;
        try s.make(gpa, io, &repo);
        try s.ended(io, &repo);
    }

    fn cleanOrReset(s: *Stopped, io: Io, gpa: std.mem.Allocator, repo: *Repository) !void {
        s.clean(io, repo) catch |err| switch (err) {
            error.LeftAChange => try s.reset(io, gpa, repo),
            else => |e| return e,
        };
    }

    /// A checkout stopped in the middle leaves the files it moved, and
    /// `HEAD` and the index as they were. A hard reset takes the files back,
    /// but for one the operation made new, which is then one git does not
    /// track: as after git's.
    fn reset(s: *Stopped, io: Io, gpa: std.mem.Allocator, repo: *Repository) !void {
        s.half += 1;
        var locked = try repo.lockIndex(io);
        defer locked.deinit(io);
        try reset_mod.toTree(gpa, io, repo, .{ .index = &locked.index, .tree = (try repo.headTree(io)).?, .mode = .hard, .grants = .none });
        try locked.commit(io);
        const dir = s.copy.?.dir;
        const made: ?[]u8 = dir.readFileAlloc(io, "d/new", gpa, .unlimited) catch |err| switch (err) {
            error.FileNotFound => null,
            else => |e| return e,
        };
        if (made) |bytes| {
            defer gpa.free(bytes);
            try expect.equalSlices(u8, "new\n", bytes);
            try dir.deleteFile(io, "d/new");
        }
        try s.clean(io, repo);
    }

    /// The repository is where the operation ends when nothing stops it.
    fn ended(s: *Stopped, io: Io, repo: *Repository) !void {
        try expect.equal(s.end.?, try headOf(io, repo));
        try s.clean(io, repo);
        const dir = s.copy.?.dir;
        if (s.op != .sparse) return dir.access(io, "d/new", .{});
        try expect.failure(error.FileNotFound, dir.access(io, "e/gone", .{}));
        try dir.access(io, "d/kept", .{});
    }

    /// No change is staged or in the working tree, and what git does not
    /// track is as it was.
    fn clean(s: *Stopped, io: Io, repo: *Repository) !void {
        const gpa = testing.allocator;
        const dir = s.copy.?.dir;
        var index = try repo.openIndex(io);
        defer index.deinit();
        var state = try repo.loadWorktree(io, .{ .filters = .none });
        defer state.deinit(io);
        var status = try worktree.status(gpa, io, dir, .{ .index = &index, .db = repo.objectDatabase() }, .{ .rules = state.rules(), .head_tree = try repo.headTree(io), .programs = null });
        defer status.deinit();
        for (status.entries) |entry| if (!std.mem.eql(u8, entry.path, "untracked")) {
            return error.LeftAChange;
        };
        const mine = try dir.readFileAlloc(io, "untracked", gpa, .unlimited);
        defer gpa.free(mine);
        try expect.equalSlices(u8, "mine\n", mine);
    }

    fn headOf(io: Io, repo: *Repository) !Oid {
        const head = (try repo.head(io)).?;
        defer repo.allocator().free(head.name);
        return head.oid;
    }

    /// Where the run was stopped, and the calls around it.
    fn say(s: *Stopped, step: u64, what: []const u8) void {
        std.debug.print("{t}, stopped at step {d}: {s}:", .{ s.op, step, what });
        const records = s.fio.?.trace().records();
        for (records, 0..) |r, i| if (r.step == step) {
            for (records[i -| 4..@min(records.len, i + 5)]) |near| std.debug.print(" | {f}", .{near.event});
            break;
        };
        std.debug.print("\n", .{});
    }
};

/// `op` stopped at the points of `part`: a short operation is one test, a long
/// one three of a third each. Linux tries every point. The points are in
/// relic's own code, so the other systems, slower at the files each run
/// makes, try one in eleven.
fn stopAtEach(op: Op, stopper: Stopper, part: shakedown.Shard) !void {
    const shard: shakedown.Shard = if (builtin.target.os.tag == .linux) part else .{ .index = part.index, .count = part.count * 11 };
    const gpa = testing.allocator;
    const io = testing.io;
    var fixture: Fixture = try .init(gpa, io);
    defer fixture.git.deinit();
    var s: Stopped = .{ .fixture = &fixture, .op = op };
    var report: shakedown.EveryFaultReport = .{};
    defer report.deinit();
    const done = shakedown.everyFault(gpa, io, &s, .{
        .errors = &.{},
        .short = false,
        .alloc = stopper == .memory,
        .cancel = stopper == .cancel,
        .shard = shard,
        .trace = .all,
        .diagnostics = &report,
    }) catch |err| {
        if (report.failure) |f| std.debug.print("{t}: {t} at {any}, first difference at record {any}\n", .{ op, f.err, f.injected, f.difference });
        return err;
    };
    std.debug.print("{t} by {t} ({d} of {d}): {d} steps, {d} runs, {d} went on, {d} aborted, {d} made again, {d} at their end, {d} reset\n", .{ op, stopper, shard.index + 1, shard.count, done.steps, done.runs, s.lost, s.aborted, s.again, s.finished, s.half });
    try expect.equal(0, s.lost);
}

test "a cherry-pick canceled at any point goes on from there, the points' third 1" {
    try stopAtEach(.cherry_pick, .cancel, .{ .index = 0, .count = 3 });
}

test "a cherry-pick canceled at any point goes on from there, the points' third 2" {
    try stopAtEach(.cherry_pick, .cancel, .{ .index = 1, .count = 3 });
}

test "a cherry-pick canceled at any point goes on from there, the points' third 3" {
    try stopAtEach(.cherry_pick, .cancel, .{ .index = 2, .count = 3 });
}

test "a rebase canceled at any point goes on from there, the points' third 1" {
    try stopAtEach(.rebase, .cancel, .{ .index = 0, .count = 3 });
}

test "a rebase canceled at any point goes on from there, the points' third 2" {
    try stopAtEach(.rebase, .cancel, .{ .index = 1, .count = 3 });
}

test "a rebase canceled at any point goes on from there, the points' third 3" {
    try stopAtEach(.rebase, .cancel, .{ .index = 2, .count = 3 });
}

test "a sparse checkout canceled at any point goes on from there" {
    try stopAtEach(.sparse, .cancel, .{});
}

test "a sparse checkout out of memory at any point goes on from there" {
    try stopAtEach(.sparse, .memory, .{});
}
