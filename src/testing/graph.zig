//! `pretty.graph` against git 2.56's `git log --graph`, byte for byte: made
//! histories full of merges, merges of many and roots, in every way a graph is
//! drawn, with entries of one line and of several, patches and paths.

const std = @import("std");
const expect = @import("shakedown").expect;
const Io = std.Io;
const Allocator = std.mem.Allocator;

const testgit = @import("git.zig");
const made_history = @import("made_history.zig");
const repo_mod = @import("../repo/repo.zig");
const diff = @import("../diff/diff.zig");
const color = @import("../config/color.zig");
const graph = @import("../pretty/graph.zig");
const walk_mod = @import("../walk/walk.zig");
const pathspec = @import("../patterns.zig").pathspec;
const hash = @import("../hash/hash.zig");

const Oid = hash.Oid;
const History = made_history.History;

/// What is logged and how, for git's command and for relic both.
const Case = struct {
    tips: []const Oid,
    hidden: []const Oid = &.{},
    text: Text = .name,
    options: graph.Options = .{},
    by_date: bool = false,
    path: ?[]const u8 = null,
    patch: bool = false,

    const Text = enum {
        name,
        name_and_newline,
        nothing,
        three_lines,
        five_lines,
        oneline,

        fn format(t: Text) []const u8 {
            return switch (t) {
                .name => "--format=format:%H",
                .name_and_newline => "--format=format:%H%n",
                .nothing => "--format=tformat:%x20",
                .three_lines => "--format=format:%H%n%nz",
                .five_lines => "--format=format:%H%nw%nx%ny%nz%n",
                .oneline => "--format=tformat:%H",
            };
        }

        fn of(t: Text, arena: Allocator, name: []const u8) ![]const u8 {
            return switch (t) {
                .name, .oneline => name,
                .name_and_newline => arena.print("{s}\n", .{name}),
                .nothing => " ",
                .three_lines => arena.print("{s}\n\nz", .{name}),
                .five_lines => arena.print("{s}\nw\nx\ny\nz\n", .{name}),
            };
        }

        fn ending(t: Text) graph.Ending {
            return if (t == .oneline or t == .nothing) .terminated else .separated;
        }
    };

    fn args(c: Case, arena: Allocator) ![]const []const u8 {
        var out: std.ArrayList([]const u8) = .empty;
        try out.appendSlice(arena, &.{ "log", "--graph", "--full-index", c.text.format() });
        try out.append(arena, if (c.options.colors.len != 0) "--color=always" else "--color=never");
        try out.append(arena, if (c.options.indent) "--graph-indent" else "--no-graph-indent");
        if (c.options.lane_limit) |limit| try out.append(arena, try arena.print("--graph-lane-limit={d}", .{limit}));
        if (c.options.first_parent) try out.append(arena, "--first-parent");
        if (c.options.count != std.math.maxInt(usize)) try out.append(arena, try arena.print("-n{d}", .{c.options.count}));
        if (c.by_date) try out.append(arena, "--date-order");
        if (c.patch) try out.append(arena, "-p");
        for (c.tips) |oid| try out.append(arena, try hexOf(arena, oid));
        for (c.hidden) |oid| try out.append(arena, try arena.print("^{s}", .{try hexOf(arena, oid)}));
        if (c.path) |path| try out.appendSlice(arena, &.{ "--", path });
        return out.items;
    }
};

fn hexOf(arena: Allocator, oid: Oid) ![]const u8 {
    var hex: [hash.max_hex_len]u8 = undefined;
    return arena.dupe(u8, oid.hex(&hex));
}

fn drawn(arena: Allocator, io: Io, repo: *repo_mod.Repository, c: Case) ![]const u8 {
    const gpa = std.testing.allocator;
    const db = repo.objectDatabase();
    var walk: walk_mod.Walk = .init(gpa, db);
    defer walk.deinit();
    walk.sort = if (c.by_date) .date_order else .topological;
    walk.first_parent = c.options.first_parent;
    walk.rewrite_parents = true;
    var paths = if (c.path) |path| try pathspec.parse(gpa, &.{path}) else null;
    defer if (paths) |*p| p.deinit();
    if (paths) |*p| walk.paths = p;
    for (c.tips) |oid| try walk.push(oid);
    for (c.hidden) |oid| try walk.hide(oid);
    var commits: std.ArrayList(graph.Commit) = .empty;
    var trees: Oid.Map(walk_mod.Commit) = .empty;
    while (try walk.next(io)) |commit| {
        try commits.append(arena, .{ .oid = commit.oid, .parents = commit.parents });
        try trees.put(arena, commit.oid, commit);
    }

    var g: graph.Graph = try .init(gpa, commits.items, c.options);
    defer g.deinit();
    var out: Io.Writer.Allocating = .init(arena);
    while (try g.next()) |commit| {
        try g.entry(&out.writer, try c.text.of(arena, try hexOf(arena, commit.oid)), c.text.ending());
        try expect.equal(true, g.isFinished());
        // A merge has no patch, as `git log -p` has none by default.
        if (!c.patch or commit.parents.len > 1) continue;
        const old: ?Oid = if (commit.parents.len == 0) null else trees.get(commit.parents[0]).?.tree;
        var changes = try diff.tree(gpa, io, db, .{ .old = old, .new = trees.get(commit.oid).?.tree }, .{ .renames = .{} });
        defer changes.deinit();
        if (changes.items.len == 0) continue;
        var patch: Io.Writer.Allocating = .init(arena);
        try patch.writer.writeByte('\n');
        try diff.unified(gpa, io, &patch.writer, .{ .db = db, .changes = changes.items }, .{ .full_index = true });
        try g.below(&out.writer, patch.written());
    }
    return out.written();
}

fn expectSameAsGit(io: Io, git: *testgit.Repo, repo: *repo_mod.Repository, c: Case) !void {
    const gpa = std.testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const args = try c.args(arena);
    errdefer {
        std.debug.print("git", .{});
        for (args) |arg| std.debug.print(" {s}", .{arg});
        std.debug.print("\n", .{});
    }
    const want = try git.run(io, args);
    defer gpa.free(want);
    try std.testing.expectEqualStrings(want, try drawn(arena, io, repo, c));
}

test "made histories with merges of many and several roots are drawn as git draws them" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    var repo = try repo_mod.Repository.open(gpa, io, git.dir, .{});
    defer repo.deinit(io);
    var h: History = .{ .gpa = gpa, .arena = .init(gpa), .repo = &repo, .io = io };
    defer h.arena.deinit();
    const a = h.arena.allocator();
    var prng: std.Random.DefaultPrng = .init(0x96a94);
    const random = prng.random();
    const none: History.Files = .empty;
    for (0..testgit.corpusCases(40)) |round| {
        errdefer std.debug.print("round {d}\n", .{round});
        var commits: std.ArrayList(Oid) = .empty;
        // Whether each has a child, so that every line of history is a tip's.
        var had: std.ArrayList(bool) = .empty;
        const roots = random.uintLessThan(u8, 4);
        for (0..8 + random.uintLessThan(usize, 24)) |n| {
            const most = @min(commits.items.len, 8);
            const wanted: usize = switch (random.uintLessThan(u8, 12)) {
                0 => if (roots == 0) 1 else 0,
                1...7 => 1,
                8, 9 => 2,
                10 => 3,
                else => 2 + random.uintLessThan(usize, 5),
            };
            var parents: std.ArrayList(Oid) = .empty;
            for (0..@min(wanted, most)) |_| {
                const at = commits.items.len - 1 - random.uintLessThan(usize, most);
                for (parents.items) |oid| {
                    if (oid.eql(commits.items[at])) break;
                } else {
                    try parents.append(a, commits.items[at]);
                    had.items[at] = true;
                }
            }
            // A time of its own for each, so that no two are one commit.
            const when: i64 = 1_700_000_000 + @as(i64, @intCast(n)) * 100 + random.uintLessThan(u8, 90);
            try commits.append(a, try h.commit(&none, parents.items, when));
            try had.append(a, false);
        }
        var tips: std.ArrayList(Oid) = .empty;
        for (commits.items, had.items) |oid, has_child| if (!has_child) try tips.append(a, oid);
        const some = tips.items[0 .. 1 + random.uintLessThan(usize, tips.items.len)];
        const count = 1 + random.uintLessThan(usize, commits.items.len);
        const hidden = [_]Oid{commits.items[random.uintLessThan(usize, commits.items.len)]};
        const limit = 1 + random.uintLessThan(u32, 5);
        const few = [_]color.Color{ graph.default_colors[0], graph.default_colors[8], graph.default_colors[3] };
        try git.setConfig(io, "log.graphColors", "red,bold yellow,blue");
        for ([_]Case{
            .{ .tips = tips.items },
            .{ .tips = tips.items, .text = .five_lines },
            .{ .tips = tips.items, .text = .three_lines, .by_date = true },
            .{ .tips = tips.items, .text = .oneline, .options = .{ .colors = &few } },
            .{ .tips = some, .text = .name_and_newline, .options = .{ .indent = false } },
            .{ .tips = some, .text = .oneline, .options = .{ .indent = false, .colors = &few } },
            .{ .tips = some, .text = .oneline, .options = .{ .first_parent = true } },
            .{ .tips = some, .text = .nothing, .hidden = &hidden },
            .{ .tips = tips.items, .options = .{ .count = count } },
            .{ .tips = tips.items, .text = .oneline, .options = .{ .lane_limit = limit } },
            .{ .tips = tips.items, .text = .five_lines, .options = .{ .lane_limit = limit, .colors = &few, .count = count } },
        }) |case| try expectSameAsGit(io, &git, &repo, case);
    }
}

test "a graph of some paths joins the commits that change them, and patches are written beside it" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    var repo = try repo_mod.Repository.open(gpa, io, git.dir, .{});
    defer repo.deinit(io);
    var h: History = .{ .gpa = gpa, .arena = .init(gpa), .repo = &repo, .io = io };
    defer h.arena.deinit();
    var prng: std.Random.DefaultPrng = .init(0x9a75);
    const random = prng.random();
    for (0..testgit.corpusCases(12)) |round| {
        errdefer std.debug.print("round {d}\n", .{round});
        const commits = try h.grow(random);
        const tips = [_]Oid{commits[commits.len - 1].oid};
        const hidden = [_]Oid{commits[random.uintLessThan(usize, commits.len - 1)].oid};
        for ([_]Case{
            .{ .tips = &tips, .patch = true },
            .{ .tips = &tips, .text = .name_and_newline, .patch = true },
            .{ .tips = &tips, .path = "f0" },
            .{ .tips = &tips, .path = "dir", .text = .five_lines },
            .{ .tips = &tips, .path = "f1", .text = .oneline, .by_date = true },
            .{ .tips = &tips, .path = "f1", .options = .{ .first_parent = true } },
            .{ .tips = &tips, .path = "f0", .hidden = &hidden },
        }) |case| try expectSameAsGit(io, &git, &repo, case);
    }
}

test "without a graph the parents of a log of some paths are git rev-list --parents'" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    var repo = try repo_mod.Repository.open(gpa, io, git.dir, .{});
    defer repo.deinit(io);
    var h: History = .{ .gpa = gpa, .arena = .init(gpa), .repo = &repo, .io = io };
    defer h.arena.deinit();
    const a = h.arena.allocator();
    var prng: std.Random.DefaultPrng = .init(0x9a8e2);
    const random = prng.random();
    for (0..testgit.corpusCases(12)) |round| {
        errdefer std.debug.print("round {d}\n", .{round});
        const commits = try h.grow(random);
        for ([_][]const u8{ "f0", "f1", "dir" }) |path| {
            const tip = commits[commits.len - 1].oid;
            const want = try git.run(io, &.{ "rev-list", "--parents", try hexOf(a, tip), "--", path });
            defer gpa.free(want);
            var paths = try pathspec.parse(gpa, &.{path});
            defer paths.deinit();
            var walk: walk_mod.Walk = .init(gpa, repo.objectDatabase());
            defer walk.deinit();
            walk.paths = &paths;
            walk.rewrite_parents = true;
            try walk.push(tip);
            var got: std.ArrayList(u8) = .empty;
            while (try walk.next(io)) |commit| {
                try got.appendSlice(a, try hexOf(a, commit.oid));
                for (commit.parents) |parent| try got.print(a, " {s}", .{try hexOf(a, parent)});
                try got.append(a, '\n');
            }
            try std.testing.expectEqualStrings(want, got.items);
        }
    }
}
