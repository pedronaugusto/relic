//! A merge, a cherry-pick, a rebase and a sparse checkout stopped at every
//! point they can be stopped at: by a cancel, and by memory that runs out.
//! Each move `HEAD`, the index and the working tree together, so what a
//! stopped one leaves is the question. It says what stopped it, leaks
//! nothing and holds no lock, and the repository then goes on: what is in
//! progress is aborted, back to where it began, or the operation is made
//! again and ends as the one never stopped did.

const std = @import("std");
const build_options = @import("build_options");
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
    /// The times of the files a run writes, the same in every run.
    times: *testing_io.WriteTimes,
    gpa: std.mem.Allocator = undefined,
    /// Where the operation ends when nothing stops it.
    end: ?Oid = null,
    /// What was asked of the repository last after a stop.
    asked: []const u8 = "",
    /// Runs that went on past what should have stopped them.
    lost: u32 = 0,
    /// Runs that did without the memory they were refused.
    without: u32 = 0,
    aborted: u32 = 0,
    again: u32 = 0,
    finished: u32 = 0,
    half: u32 = 0,

    pub fn setUp(s: *Stopped, fio: *shakedown.FaultIo) !void {
        s.fio = fio;
        s.times.state.writes.store(0, .monotonic);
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
            try s.timed(io, gpa);
            var repo = try Repository.open(gpa, io, s.copy.?.dir, .{});
            defer repo.deinit(io);
            if (s.end == null) s.end = try headOf(io, &repo);
            return s.ended(io, &repo);
        };
        const wanted: anyerror = if (at.fault == .cancel) error.Canceled else error.OutOfMemory;
        if (result) |_| {
            // A cancel is never passed over. Memory that was not there may be
            // memory the operation can do without -- a map asks for room
            // before it looks whether the key is in it -- and then it ends
            // where the one never stopped did, to the commit.
            if (at.fault == .cancel) s.lost += 1 else {
                var repo = try Repository.open(gpa, io, s.copy.?.dir, .{});
                defer repo.deinit(io);
                if (s.ended(io, &repo)) |_| {
                    s.without += 1;
                    return;
                } else |_| s.lost += 1;
            }
            s.say(at.step, "went on past it");
        } else |err| if (err != wanted) {
            s.say(at.step, @errorName(err));
            return err;
        }
        s.goesOn(io, gpa) catch |err| {
            s.say(at.step, "left what cannot go on");
            s.sayLeft(io, err);
            return err;
        };
    }

    /// No file of the copy has a time of the machine's clock: one that a run
    /// wrote past `times` would make the next run another one, now and then.
    fn timed(s: *Stopped, io: Io, gpa: std.mem.Allocator) !void {
        const dir = s.copy.?.dir;
        var walker = try dir.walk(gpa);
        defer walker.deinit();
        while (try walker.next(io)) |entry| {
            if (entry.kind != .file) continue;
            const stat = try dir.statFile(io, entry.path, .{});
            if (stat.mtime.nanoseconds < s.times.state.from.nanoseconds + std.time.ns_per_hour) continue;
            std.debug.print("{t}: {s} has the clock's time\n", .{ s.op, entry.path });
            return error.TimeNotTheTests;
        }
    }

    /// The repository after a run that was stopped: whole again by an abort,
    /// or by the operation made once more.
    fn goesOn(s: *Stopped, io: Io, gpa: std.mem.Allocator) !void {
        s.asked = "whether it waits";
        var repo = try Repository.open(gpa, io, s.copy.?.dir, .{});
        defer repo.deinit(io);
        const waits = switch (s.op) {
            .merge => try merging.inProgress(io, &repo),
            .cherry_pick => try sequencer.inProgress(io, &repo) != null,
            .rebase => try rebase.inProgress(io, &repo),
            .sparse => false,
        };
        if (waits) {
            s.asked = "an abort";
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
        s.asked = "the operation once more";
        s.again += 1;
        try s.make(gpa, io, &repo);
        try s.ended(io, &repo);
    }

    fn cleanOrReset(s: *Stopped, io: Io, gpa: std.mem.Allocator, repo: *Repository) !void {
        s.clean(io, repo) catch |err| switch (err) {
            // A merge puts its files back itself.
            error.LeftAChange => if (s.op == .merge) return err else try s.reset(io, gpa, repo),
            else => |e| return e,
        };
    }

    /// A checkout stopped in the middle leaves the files it moved, and
    /// `HEAD` and the index as they were. A hard reset takes the files back,
    /// but for one the operation made new, which is then one git does not
    /// track: as after git's.
    fn reset(s: *Stopped, io: Io, gpa: std.mem.Allocator, repo: *Repository) !void {
        s.asked = "a hard reset";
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

    /// What failed on what a stopped run left, and what lies in its `.git`
    /// now: the log of a system one does not have is all there is to go by.
    fn sayLeft(s: *Stopped, io: Io, err: anyerror) void {
        std.debug.print("{t} at {s}; .git holds:", .{ err, s.asked });
        listed: {
            var dir = s.copy.?.dir.openDir(io, ".git", .{ .iterate = true }) catch break :listed;
            defer dir.close(io);
            var entries = dir.iterate();
            while (entries.next(io) catch null) |entry| std.debug.print(" {s}", .{entry.name});
        }
        std.debug.print("\n", .{});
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

/// The calls of a run that was not the clean one, around the first that
/// differs, and then the clean run's.
fn tellApart(trace: []const u8, at: u64) void {
    var lines = std.mem.splitScalar(u8, trace, '\n');
    var n: u64 = 0;
    var clean = false;
    while (lines.next()) |line| : (n += 1) {
        if (std.mem.startsWith(u8, line, "the clean run, ")) clean = true;
        if (clean or (n >= at -| 12 and n <= at + 12)) std.debug.print("{s}\n", .{line});
    }
}

/// Linux tries every point. The points are in relic's own code, so the other
/// systems, slower at the files each run makes, try one step in eleven, in
/// `pieces` places spread over the operation; so do ReleaseFast, which is
/// ReleaseSafe's code with fewer checks, and the coverage build, which only
/// counts lines (`every_stop`, build.zig).
const one_in: u32 = if (build_options.every_stop) 1 else 11;
const pieces: u32 = if (one_in == 1) 1 else 4;

/// `op` stopped at the points of `part`: a short operation is one test, a long
/// one three of a third each. What it prints says how many steps it tried. The
/// middle third writes all its files at one time, which has relic read them
/// again beside an index as old.
fn stopAtEach(op: Op, stopper: Stopper, part: shakedown.Shard) !void {
    const gpa = testing.allocator;
    const io = testing.io;
    var fixture: Fixture = try .init(gpa, io);
    defer fixture.git.deinit();
    // After the times `settle` gives, and never a whole second, which a file
    // system that keeps no less would give.
    var times: testing_io.WriteTimes = .init(io, .{
        .from = .{ .nanoseconds = @as(i96, testgit.fixture_date + 20) * std.time.ns_per_s + std.time.ns_per_us },
        .order = if (part.index == 1) .together else .apart,
    });
    var s: Stopped = .{ .fixture = &fixture, .op = op, .times = &times };
    var steps: u64 = 0;
    var tried: u64 = 0;
    var runs: u64 = 0;
    for (0..pieces) |piece| {
        // A shard is one stretch of the run: the middle one of its piece.
        const shard: shakedown.Shard = .{
            .index = (part.index * pieces + @as(u32, @intCast(piece))) * one_in + one_in / 2,
            .count = part.count * pieces * one_in,
        };
        const done = try stopIn(&s, stopper, shard);
        const range = shard.range(done.steps);
        steps = done.steps;
        tried += range.end - range.first;
        runs += done.runs;
    }
    std.debug.print("{t} by {t}, part {d} of {d}: tried {d} of the {d} steps, in {d} runs: {d} went on, {d} did without, {d} aborted, {d} made again, {d} at their end, {d} reset\n", .{ op, stopper, part.index + 1, part.count, tried, steps, runs, s.lost, s.without, s.aborted, s.again, s.finished, s.half });
    try expect.equal(0, s.lost);
}

fn stopIn(s: *Stopped, stopper: Stopper, shard: shakedown.Shard) !shakedown.EveryFaultReport {
    var report: shakedown.EveryFaultReport = .{};
    defer report.deinit();
    return shakedown.everyFault(testing.allocator, s.times.io(), s, .{
        .errors = &.{},
        .short = false,
        .alloc = stopper == .memory,
        .cancel = stopper == .cancel,
        .shard = shard,
        .trace = .all,
        .diagnostics = &report,
    }) catch |err| {
        if (report.failure) |f| {
            std.debug.print("{t}: {t} at {any}, first difference at record {any}\n", .{ s.op, f.err, f.injected, f.difference });
            if (f.difference) |at| tellApart(f.trace, at);
        }
        return err;
    };
}

test "a merge canceled at any point goes on from there" {
    try stopAtEach(.merge, .cancel, .{});
}

test "a merge out of memory at any point goes on from there" {
    try stopAtEach(.merge, .memory, .{});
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

test "a cherry-pick out of memory at any point goes on from there, the points' third 1" {
    try stopAtEach(.cherry_pick, .memory, .{ .index = 0, .count = 3 });
}

test "a cherry-pick out of memory at any point goes on from there, the points' third 2" {
    try stopAtEach(.cherry_pick, .memory, .{ .index = 1, .count = 3 });
}

test "a cherry-pick out of memory at any point goes on from there, the points' third 3" {
    try stopAtEach(.cherry_pick, .memory, .{ .index = 2, .count = 3 });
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

test "a rebase out of memory at any point goes on from there, the points' third 1" {
    try stopAtEach(.rebase, .memory, .{ .index = 0, .count = 3 });
}

test "a rebase out of memory at any point goes on from there, the points' third 2" {
    try stopAtEach(.rebase, .memory, .{ .index = 1, .count = 3 });
}

test "a rebase out of memory at any point goes on from there, the points' third 3" {
    try stopAtEach(.rebase, .memory, .{ .index = 2, .count = 3 });
}

test "a sparse checkout canceled at any point goes on from there" {
    try stopAtEach(.sparse, .cancel, .{});
}

test "a sparse checkout out of memory at any point goes on from there" {
    try stopAtEach(.sparse, .memory, .{});
}
