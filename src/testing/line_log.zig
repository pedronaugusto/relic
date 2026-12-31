//! `rev_walk.line_log` against git 2.56's `git log -L`: the same commits in
//! the same order, each with the patch git writes, through edits, moves,
//! renames, merges and dates out of order.

const std = @import("std");
const expect = @import("shakedown").expect;
const Io = std.Io;
const Allocator = std.mem.Allocator;

const testgit = @import("git.zig");
const history = @import("history.zig");
const made_history = @import("made_history.zig");
const repo_mod = @import("../repo/repo.zig");
const diff = @import("../diff/diff.zig");
const line_range = @import("../diff/line_range.zig");
const line_log = @import("../rev_walk/line_log.zig");
const hash = @import("../hash/hash.zig");

const Oid = hash.Oid;
const LineRange = line_range.LineRange;
const History = made_history.History;

fn hexOf(arena: Allocator, oid: Oid) ![]const u8 {
    var hex: [hash.max_hex_len]u8 = undefined;
    return arena.dupe(u8, oid.hex(&hex));
}

/// The log's commits and patches as `git log --format=%H --full-index` writes
/// them.
fn written(arena: Allocator, io: Io, repo: *repo_mod.Repository, inputs: line_log.Inputs, options: line_log.Options) ![]const u8 {
    var log = try line_log.LineLog.init(std.testing.allocator, io, repo, inputs, options);
    defer log.deinit();
    var out: Io.Writer.Allocating = .init(arena);
    while (try log.next(io)) |entry| {
        try out.writer.print("{s}\n", .{try hexOf(arena, entry.commit)});
        try expect.equal(entry.changes.len, entry.lines.len);
        if (entry.changes.len == 0) continue;
        try out.writer.writeByte('\n');
        try diff.unified(std.testing.allocator, io, &out.writer, .{ .db = repo.objectDatabase(), .changes = entry.changes, .lines = entry.lines }, .{ .full_index = true });
    }
    return out.written();
}

fn expectSameAsGit(io: Io, git: *testgit.Repo, repo: *repo_mod.Repository, inputs: line_log.Inputs, options: line_log.Options) !void {
    const gpa = std.testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var args: std.ArrayList([]const u8) = .empty;
    try args.appendSlice(arena, &.{ "log", "--format=%H", "--full-index" });
    if (options.first_parent) try args.append(arena, "--first-parent");
    try args.append(arena, if (options.renames) |r| (if (r.detect_copies) "-C" else "-M") else "--no-renames");
    for (inputs.files) |file| for (file.lines) |range| {
        const last = if (range.last) |last| try arena.print("{d}", .{last}) else "";
        try args.append(arena, try arena.print("-L{d},{s}:{s}", .{ range.first, last, file.path }));
    };
    try args.append(arena, try hexOf(arena, inputs.commit));
    for (inputs.exclude) |oid| try args.append(arena, try arena.print("^{s}", .{try hexOf(arena, oid)}));
    errdefer {
        std.debug.print("git", .{});
        for (args.items) |arg| std.debug.print(" {s}", .{arg});
        std.debug.print("\n", .{});
    }
    const want = try git.run(io, args.items);
    defer gpa.free(want);
    try std.testing.expectEqualStrings(want, try written(arena, io, repo, inputs, options));
}

test "lines of random histories with merges, renames and repeated lines are followed as git follows them" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    var repo = try repo_mod.Repository.open(gpa, io, git.dir, .{});
    defer repo.deinit(io);
    var h: History = .{ .gpa = gpa, .arena = .init(gpa), .repo = &repo, .io = io };
    defer h.arena.deinit();
    const a = h.arena.allocator();
    var prng: std.Random.DefaultPrng = .init(0x11ae5);
    const random = prng.random();
    for (0..testgit.corpusCases(12)) |round| {
        const commits = try h.grow(random);
        errdefer std.debug.print("round {d}\n", .{round});
        const tip = commits[commits.len - 1];
        const middle = commits[random.uintLessThan(usize, commits.len)];
        for ([_]History.State{ tip, middle }) |at| {
            var files: std.ArrayList(diff.PathLines) = .empty;
            for (at.files.keys(), at.files.values()) |path, bytes| {
                const line_count: u32 = @intCast(std.mem.countScalar(u8, bytes, '\n'));
                if (line_count == 0) continue;
                const lines = try a.alloc(LineRange, 1 + random.uintLessThan(usize, 3));
                for (lines) |*range| {
                    const first = 1 + random.uintLessThan(u32, line_count);
                    range.* = .{ .first = first, .last = if (random.uintLessThan(u8, 5) == 0) null else first + random.uintLessThan(u32, 4) };
                }
                try files.append(a, .{ .path = path, .lines = lines });
            }
            const until = [_]Oid{commits[random.uintLessThan(usize, commits.len)].oid};
            for (files.items) |*file| for ([_]line_log.Options{ .{}, .{ .first_parent = true }, .{ .renames = null } }) |options| {
                try expectSameAsGit(io, &git, &repo, .{ .commit = at.oid, .files = file[0..1] }, options);
            };
            if (files.items.len == 0) continue;
            for ([_]line_log.Options{ .{}, .{ .renames = .{ .detect_copies = true } } }) |options| {
                try expectSameAsGit(io, &git, &repo, .{ .commit = at.oid, .files = files.items }, options);
                if (!until[0].eql(at.oid)) try expectSameAsGit(io, &git, &repo, .{ .commit = at.oid, .exclude = &until, .files = files.items }, options);
            }
        }
    }
}

test "a file made a link, a binary one and one without a last newline are followed as git follows them" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    try git.writeFile(io, "file", "1\n2\n3\n4\n5\n6\n7\n8\n9");
    try git.writeFile(io, "binary", "a\x00b\nc\n");
    try git.exec(io, &.{ "add", "." });
    try git.exec(io, &.{ "commit", "-q", "-m", "root" });
    try git.writeFile(io, "file", "1\n2\n4\n5\n6\n7\n8\nnine");
    try git.writeFile(io, "binary", "a\x00b\nd\n");
    try git.exec(io, &.{ "commit", "-q", "-a", "-m", "less" });
    try git.exec(io, &.{ "mv", "file", "moved" });
    try git.writeFile(io, "moved", "1\n2\n4\n5\n6\n7\n8\nnine\n");
    try git.exec(io, &.{ "commit", "-q", "-a", "-m", "moved" });
    try git.exec(io, &.{ "rm", "-q", "binary" });
    try git.dir.symLink(io, "one", "binary", .{});
    try git.exec(io, &.{ "add", "." });
    try git.exec(io, &.{ "commit", "-q", "-m", "a link" });
    var repo = try repo_mod.Repository.open(gpa, io, git.dir, .{});
    defer repo.deinit(io);
    const head = try history.oidOf(gpa, io, &git, "HEAD");
    for ([_]diff.PathLines{
        .{ .path = "moved", .lines = &.{.{ .first = 8 }} },
        .{ .path = "moved", .lines = &.{.{ .first = 1, .last = 2 }} },
        .{ .path = "moved", .lines = &.{.{ .first = 2, .last = 3 }} },
        .{ .path = "moved", .lines = &.{ .{ .first = 5 }, .{ .first = 1, .last = 1 }, .{ .first = 2, .last = 3 } } },
        .{ .path = "binary", .lines = &.{.{ .first = 1, .last = 1 }} },
    }) |file| try expectSameAsGit(io, &git, &repo, .{ .commit = head, .files = &.{file} }, .{});

    for ([_]struct { anyerror, diff.PathLines }{
        .{ error.PathNotFound, .{ .path = "file", .lines = &.{} } },
        .{ error.PathNotFound, .{ .path = "", .lines = &.{} } },
        .{ error.LineRangePastEnd, .{ .path = "moved", .lines = &.{.{ .first = 9, .last = 9 }} } },
        .{ error.LineRangeInvalid, .{ .path = "moved", .lines = &.{.{ .first = 0, .last = 3 }} } },
        .{ error.LineRangeInvalid, .{ .path = "moved", .lines = &.{.{ .first = 3, .last = 2 }} } },
    }) |case| try expect.failure(case[0], line_log.LineLog.init(gpa, io, &repo, .{ .commit = head, .files = &.{case[1]} }, .{}));

    // No line named is the whole file.
    var log = try line_log.LineLog.init(gpa, io, &repo, .{ .commit = head, .files = &.{.{ .path = "moved", .lines = &.{} }} }, .{});
    defer log.deinit();
    var shown: usize = 0;
    while (try log.next(io)) |_| shown += 1;
    try expect.equal(@as(usize, 3), shown);
}
