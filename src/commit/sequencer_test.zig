//! What a sequence of picks costs, and that it is git's all the same.

const std = @import("std");
const expect = @import("shakedown").expect;
const Io = std.Io;

const hash = @import("../hash/hash.zig");
const history = @import("../testing/history.zig");
const testgit = @import("../testing/git.zig");
const sequencer = @import("sequencer.zig");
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
