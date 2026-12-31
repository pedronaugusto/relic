//! How much of a history some paths leave (`Walk.history`) against git 2.56's
//! `rev-list` with `--full-history`, `--simplify-merges` and `--ancestry-path`:
//! made histories of a few versions of two files, so that many a commit is the
//! same as a parent, with merges of two and of three and roots of their own.

const std = @import("std");
const Allocator = std.mem.Allocator;

const testgit = @import("git.zig");
const made_history = @import("made_history.zig");
const repo_mod = @import("../repo/repo.zig");
const walk_mod = @import("../walk/walk.zig");
const pathspec = @import("../patterns.zig").pathspec;
const hash = @import("../hash/hash.zig");

const Oid = hash.Oid;
const History = made_history.History;

fn hexOf(a: Allocator, oid: Oid) ![]const u8 {
    var hex: [hash.max_hex_len]u8 = undefined;
    return a.dupe(u8, oid.hex(&hex));
}

/// A history of `count` commits, its last the tip of every line of it.
fn grow(h: *History, random: std.Random, count: usize) ![]const Oid {
    const a = h.arena.allocator();
    const versions = [_][]const u8{ "one\n", "two\n", "three\n" };
    var commits: std.ArrayList(Oid) = .empty;
    var childless: std.ArrayList(Oid) = .empty;
    for (0..count) |n| {
        var parents: std.ArrayList(Oid) = .empty;
        const wanted: usize = switch (random.uintLessThan(u8, 12)) {
            0 => 0,
            1...7 => 1,
            8...10 => 2,
            else => 3,
        };
        const last = n + 1 == count;
        if (last) try parents.appendSlice(a, childless.items) else for (0..@min(wanted, n)) |_| {
            const parent = commits.items[n - 1 - random.uintLessThan(usize, @min(5, n))];
            for (parents.items) |held| {
                if (held.eql(parent)) break;
            } else try parents.append(a, parent);
        }
        var files: History.Files = .empty;
        // A file of its own keeps two commits from being one.
        try files.put(a, "own", try a.print("{d} {d}\n", .{ n, random.int(u32) }));
        for ([_][]const u8{ "f0", "dir/f1" }) |path| {
            const which = random.uintLessThan(usize, versions.len + 1);
            if (which < versions.len) try files.put(a, path, versions[which]);
        }
        // Dates out of order now and then, as clocks are.
        const when: i64 = 1_700_000_000 + @as(i64, @intCast(n)) * 100 - @as(i64, random.uintLessThan(u8, 3)) * 150;
        const oid = try h.commit(&files, parents.items, when);
        for (parents.items) |parent| for (childless.items, 0..) |held, i| if (held.eql(parent)) {
            _ = childless.orderedRemove(i);
            break;
        };
        try childless.append(a, oid);
        try commits.append(a, oid);
    }
    return commits.items;
}

const Case = struct {
    words: []const []const u8,
    history: walk_mod.History = .simplified,
    sort: walk_mod.Sort = .date,
    parents: bool = false,
    reverse: bool = false,
    first_parent: bool = false,
    min_parents: usize = 0,
    /// The second commit given is hidden, and with `ancestry` the path starts
    /// from it.
    hidden: bool = false,
    ancestry: bool = false,
};

const cases = [_]Case{
    .{ .words = &.{"--full-history"}, .history = .full },
    .{ .words = &.{ "--full-history", "--parents" }, .history = .full, .parents = true },
    .{ .words = &.{ "--full-history", "--parents", "--reverse" }, .history = .full, .parents = true, .reverse = true },
    .{ .words = &.{ "--full-history", "--topo-order" }, .history = .full, .sort = .topological },
    .{ .words = &.{ "--full-history", "--first-parent" }, .history = .full, .first_parent = true },
    .{ .words = &.{ "--full-history", "--merges" }, .history = .full, .min_parents = 2 },
    .{ .words = &.{"--full-history"}, .history = .full, .hidden = true },
    .{ .words = &.{ "--full-history", "--parents" }, .history = .full, .parents = true, .hidden = true },
    .{ .words = &.{"--simplify-merges"}, .history = .simplified_merges },
    .{ .words = &.{ "--simplify-merges", "--parents" }, .history = .simplified_merges, .parents = true },
    .{ .words = &.{ "--simplify-merges", "--parents", "--date-order" }, .history = .simplified_merges, .parents = true, .sort = .date_order },
    .{ .words = &.{ "--simplify-merges", "--first-parent" }, .history = .simplified_merges, .first_parent = true },
    .{ .words = &.{ "--simplify-merges", "--merges" }, .history = .simplified_merges, .min_parents = 2 },
    .{ .words = &.{ "--simplify-merges", "--parents" }, .history = .simplified_merges, .parents = true, .hidden = true },
    .{ .words = &.{"--ancestry-path"}, .hidden = true, .ancestry = true },
    .{ .words = &.{ "--ancestry-path", "--parents" }, .parents = true, .hidden = true, .ancestry = true },
    .{ .words = &.{ "--ancestry-path", "--simplify-merges", "--parents" }, .history = .simplified_merges, .parents = true, .hidden = true, .ancestry = true },
};

test "the full history of some paths, and that less what its merges need not show, are git rev-list's" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    var repo = try repo_mod.Repository.open(gpa, io, git.dir, .{});
    defer repo.deinit(io);
    var prng: std.Random.DefaultPrng = .init(0x51f);
    const random = prng.random();
    for (0..testgit.corpusCases(24)) |round| {
        errdefer std.debug.print("round {d}\n", .{round});
        var h: History = .{ .gpa = gpa, .arena = .init(gpa), .repo = &repo, .io = io };
        defer h.arena.deinit();
        const a = h.arena.allocator();
        const commits = try grow(&h, random, 8 + random.uintLessThan(usize, 24));
        const tip = commits[commits.len - 1];
        const hidden = commits[random.uintLessThan(usize, commits.len - 1)];
        for (cases) |case| for ([_][]const u8{ "f0", "dir" }) |path| {
            var argv: std.ArrayList([]const u8) = .empty;
            try argv.append(a, "rev-list");
            try argv.appendSlice(a, case.words);
            try argv.append(a, try hexOf(a, tip));
            if (case.hidden) try argv.append(a, try a.print("^{s}", .{try hexOf(a, hidden)}));
            try argv.appendSlice(a, &.{ "--", path });
            errdefer {
                for (argv.items) |word| std.debug.print("{s} ", .{word});
                std.debug.print("\n", .{});
            }
            const want = try git.run(io, argv.items);
            defer gpa.free(want);

            var paths = try pathspec.parse(gpa, &.{path});
            defer paths.deinit();
            var walk: walk_mod.Walk = .init(gpa, repo.objectDatabase());
            defer walk.deinit();
            walk.paths = &paths;
            walk.history = case.history;
            walk.sort = case.sort;
            walk.rewrite_parents = case.parents;
            walk.reverse = case.reverse;
            walk.first_parent = case.first_parent;
            walk.min_parents = case.min_parents;
            if (case.ancestry) walk.ancestry_path = &.{hidden};
            try walk.push(tip);
            if (case.hidden) try walk.hide(hidden);
            var got: std.ArrayList(u8) = .empty;
            while (try walk.next(io)) |commit| {
                if (commit.treesame and !case.parents and case.history != .simplified_merges) continue;
                try got.appendSlice(a, try hexOf(a, commit.oid));
                if (case.parents) for (commit.parents) |parent| try got.print(a, " {s}", .{try hexOf(a, parent)});
                try got.append(a, '\n');
            }
            try std.testing.expectEqualStrings(want, got.items);
        };
    }
}
