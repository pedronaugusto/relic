//! Two sides of a fork against git 2.56: `rev_walk.cherry` against `git
//! cherry` and `git rev-list`'s `--cherry-mark` and `--cherry-pick`,
//! `Commit.left` against `--left-right`, and `aheadBehind` against `--count`.

const std = @import("std");
const expect = @import("shakedown").expect;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const testing = std.testing;

const testgit = @import("git.zig");
const hash = @import("../hash/hash.zig");
const rev_walk = @import("../walk/walk.zig");
const cherry = @import("../rev_walk/cherry.zig");
const pathspec = @import("../patterns.zig").pathspec;
const rev_parse = @import("../repo/rev_parse.zig");
const Repository = @import("../repo/repo.zig").Repository;

const Oid = hash.Oid;

/// `main` and `side` from one commit, and `apart` from none: changes picked
/// both ways, one made twice on a side, one with other whitespace, one over
/// moved lines, a binary file's, one that shares its paths with another but
/// not its lines, two with nothing changed, and a merge on each side.
fn fork(gpa: Allocator, io: Io) !testgit.Repo {
    var git = try testgit.Repo.init(gpa, io, &.{});
    errdefer git.deinit();
    var env = try testgit.datedEnv(gpa, 1_700_000_000);
    defer env.deinit();
    const kept = git.environ;
    git.environ = &env;
    var now: i64 = 1_700_000_000;
    const Step = union(enum) {
        file: struct { []const u8, []const u8 },
        git: []const []const u8,
    };
    const lines = "1\n2\n3\n4\n5\n6\n7\n8\n9\n";
    for ([_]Step{
        .{ .file = .{ "f", lines } },
        .{ .file = .{ "b", "\x00one" } },
        .{ .file = .{ ".gitattributes", "*.dat -diff\n" } },
        .{ .file = .{ "x.dat", "text\n" } },
        .{ .git = &.{ "add", "." } },
        .{ .git = &.{ "commit", "-q", "-m", "root" } },
        .{ .git = &.{ "switch", "-q", "-c", "side" } },
        .{ .file = .{ "f", "1\n2\n3\n4\nfive\n6\n7\n8\n9\n" } },
        .{ .git = &.{ "commit", "-qam", "s1 five" } },
        .{ .file = .{ "b", "\x00two" } },
        .{ .file = .{ "x.dat", "other\n" } },
        .{ .git = &.{ "commit", "-qam", "s2 binary" } },
        .{ .git = &.{ "commit", "-q", "--allow-empty", "-m", "s3 empty" } },
        .{ .file = .{ "g", "a\nb c\n" } },
        .{ .git = &.{ "add", "g" } },
        .{ .git = &.{ "commit", "-qm", "s4 new file" } },
        .{ .file = .{ "f", "1\n2\n3\n4\nfive\n6\n7\n8\nside\n" } },
        .{ .git = &.{ "commit", "-qam", "s5 side alone" } },
        .{ .git = &.{ "switch", "-q", "-c", "twig", "main" } },
        .{ .file = .{ "t", "t\n" } },
        .{ .git = &.{ "add", "t" } },
        .{ .git = &.{ "commit", "-qm", "t1" } },
        .{ .git = &.{ "switch", "-q", "main" } },
        .{ .file = .{ "f", "0\n0\n1\n2\n3\n4\n5\n6\n7\n8\n9\n" } },
        .{ .git = &.{ "commit", "-qam", "m1 moves the lines" } },
        .{ .git = &.{ "cherry-pick", "side~4" } },
        .{ .git = &.{ "revert", "--no-edit", "HEAD" } },
        .{ .git = &.{ "cherry-pick", "side~4" } },
        .{ .git = &.{ "cherry-pick", "side~3" } },
        .{ .file = .{ "g", "a\nb  c\n" } },
        .{ .git = &.{ "add", "g" } },
        .{ .git = &.{ "commit", "-qm", "m2 the same but for blanks" } },
        .{ .git = &.{ "commit", "-q", "--allow-empty", "-m", "m3 empty" } },
        .{ .git = &.{ "merge", "-q", "--no-ff", "-m", "m4", "twig" } },
        .{ .file = .{ "f", "0\n0\n1\n2\n3\n4\nfive\n6\n7\n8\nmain\n" } },
        .{ .git = &.{ "commit", "-qam", "m5 main alone" } },
        .{ .git = &.{ "switch", "-q", "side" } },
        .{ .git = &.{ "merge", "-q", "--no-ff", "-m", "s6", "twig" } },
        .{ .git = &.{ "switch", "-q", "--orphan", "apart" } },
        .{ .file = .{ "t", "t\n" } },
        .{ .git = &.{ "add", "t" } },
        .{ .git = &.{ "commit", "-qm", "a1 what twig adds" } },
    }) |step| switch (step) {
        .file => |file| try git.writeFile(io, file[0], file[1]),
        .git => |args| {
            now += 60;
            try testgit.setDate(&env, now);
            try git.exec(io, args);
        },
    };
    // The dates are this script's alone.
    git.environ = kept;
    return git;
}

fn oidOf(gpa: Allocator, io: Io, repo: *Repository, name: []const u8) !Oid {
    return rev_parse.resolve(gpa, io, repo.revisionSource(), name, .{});
}

test "git cherry's commits, and which of them the upstream has, for every pair" {
    const gpa = testing.allocator;
    const io = testing.io;
    var git = try fork(gpa, io);
    defer git.deinit();
    var repo = try Repository.open(gpa, io, git.dir, .{});
    defer repo.deinit(io);
    const names = [_][]const u8{ "main", "side", "twig", "apart", "main~4" };
    for (names) |upstream| for (names) |head| for ([_]?[]const u8{ null, "side~3", "main~6" }) |limit| {
        const theirs = try git.run(io, if (limit) |l| &.{ "cherry", upstream, head, l } else &.{ "cherry", upstream, head });
        defer gpa.free(theirs);
        const picks = try cherry.cherry(gpa, io, &repo, .{
            .upstream = try oidOf(gpa, io, &repo, upstream),
            .head = try oidOf(gpa, io, &repo, head),
            .limit = if (limit) |l| try oidOf(gpa, io, &repo, l) else null,
        });
        defer gpa.free(picks);
        var mine: std.ArrayList(u8) = .empty;
        defer mine.deinit(gpa);
        for (picks) |pick| try mine.print(gpa, "{c} {f}\n", .{ @as(u8, if (pick.applied) '-' else '+'), pick.oid });
        testing.expectEqualStrings(theirs, mine.items) catch |err| {
            std.debug.print("git cherry {s} {s} {?s}\n", .{ upstream, head, limit });
            return err;
        };
    };
}

test "each side of a fork and the changes both make are git rev-list's marks" {
    const gpa = testing.allocator;
    const io = testing.io;
    var git = try fork(gpa, io);
    defer git.deinit();
    var repo = try Repository.open(gpa, io, git.dir, .{});
    defer repo.deinit(io);
    var paths = try pathspec.parse(gpa, &.{ "f", "t" });
    defer paths.deinit();
    const Shown = enum { left_right, mark, pick, right };
    for ([_][]const u8{ "main...side", "side...main", "main...apart", "apart...twig", "main...main", "side...twig", "side~2...main~2" }) |range_name| {
        for (std.enums.values(Shown)) |shown| for ([_]bool{ false, true }) |limited| for ([_]rev_walk.Sort{ .date, .topological }) |sort| {
            var argv: std.ArrayList([]const u8) = .empty;
            defer argv.deinit(gpa);
            try argv.appendSlice(gpa, &.{ "rev-list", range_name });
            try argv.appendSlice(gpa, switch (shown) {
                .left_right => &.{"--left-right"},
                .mark => &.{ "--left-right", "--cherry-mark" },
                .pick => &.{ "--left-right", "--cherry-pick" },
                .right => &.{"--cherry"},
            });
            if (sort == .topological) try argv.append(gpa, "--topo-order");
            if (limited) try argv.appendSlice(gpa, &.{ "--", "f", "t" });
            const theirs = try git.run(io, argv.items);
            defer gpa.free(theirs);

            var range = try rev_parse.range(gpa, io, repo.revisionSource(), &.{range_name}, .{});
            defer range.deinit();
            var walk: rev_walk.Walk = .init(gpa, repo.objectDatabase());
            defer walk.deinit();
            walk.sort = sort;
            if (limited) walk.paths = &paths;
            try walk.add(range);
            var same = try cherry.same(gpa, io, &repo, &walk);
            defer same.deinit();
            var mine: std.ArrayList(u8) = .empty;
            defer mine.deinit(gpa);
            while (try walk.next(io)) |commit| {
                if (limited and commit.treesame) continue;
                const twice = same.has(commit.oid);
                if (shown == .pick and twice) continue;
                if (shown == .right and (commit.left or commit.parents.len > 1)) continue;
                const side: u8 = if (shown == .right) '+' else if (commit.left) '<' else '>';
                const mark: u8 = if (twice and shown != .left_right) '=' else side;
                try mine.print(gpa, "{c}{f}\n", .{ mark, commit.oid });
            }
            testing.expectEqualStrings(theirs, mine.items) catch |err| {
                std.debug.print("git {any}\n", .{argv.items});
                return err;
            };
        };
    }
}

test "how far two commits are apart does not go by their dates" {
    const gpa = testing.allocator;
    const io = testing.io;
    for ([_][]const []const u8{ &.{}, &.{"--object-format=sha256"} }) |args| {
        var git = try testgit.Repo.init(gpa, io, args);
        defer git.deinit();
        var stream: std.ArrayList(u8) = .empty;
        defer stream.deinit(gpa);
        for ([_]struct { []const u8, u64 }{ .{ "main", 1_700_000_800 }, .{ "main", 1_700_000_900 }, .{ "main", 1_700_001_000 } }, 1..) |made, mark| {
            try stream.print(gpa, "commit refs/heads/{s}\nmark :{d}\ncommitter A <a@b> {d} +0000\ndata 0\n", .{ made[0], mark, made[1] });
            if (mark != 1) try stream.print(gpa, "from :{d}\n", .{mark - 1});
            try stream.append(gpa, '\n');
        }
        // Seven commits from the second of those, dated long before it.
        for (4..11) |mark| {
            try stream.print(gpa, "commit refs/heads/side\nmark :{d}\ncommitter A <a@b> {d} +0000\ndata 0\nfrom :{d}\n\n", .{ mark, 100_000_000 + mark, if (mark == 4) 2 else mark - 1 });
        }
        try stream.appendSlice(gpa, "done\n");
        gpa.free(try git.runInput(io, &.{ "fast-import", "--quiet", "--done" }, stream.items));
        var repo = try Repository.open(gpa, io, git.dir, .{});
        defer repo.deinit(io);
        const apart = try rev_walk.aheadBehind(gpa, io, repo.objectDatabase(), .{ .tip = try oidOf(gpa, io, &repo, "main"), .base = try oidOf(gpa, io, &repo, "side") });
        try expect.equal(rev_walk.Distance{ .ahead = 1, .behind = 7 }, apart);
        const counted = try git.line(io, &.{ "rev-list", "--left-right", "--count", "main...side" });
        defer gpa.free(counted);
        try testing.expectEqualStrings("1\t7", counted);
    }
}

test "how far two commits are apart is git rev-list's count of each side" {
    const gpa = testing.allocator;
    const io = testing.io;
    var git = try fork(gpa, io);
    defer git.deinit();
    var repo = try Repository.open(gpa, io, git.dir, .{});
    defer repo.deinit(io);
    const names = [_][]const u8{ "main", "side", "twig", "apart", "main~3" };
    for (names) |tip| for (names) |base| {
        const range_name = try gpa.print("{s}...{s}", .{ tip, base });
        defer gpa.free(range_name);
        const theirs = try git.line(io, &.{ "rev-list", "--left-right", "--count", range_name });
        defer gpa.free(theirs);
        const apart = try rev_walk.aheadBehind(gpa, io, repo.objectDatabase(), .{ .tip = try oidOf(gpa, io, &repo, tip), .base = try oidOf(gpa, io, &repo, base) });
        var buf: [64]u8 = undefined;
        try testing.expectEqualStrings(theirs, try std.mem.print(&buf, "{d}\t{d}", .{ apart.ahead, apart.behind }));
    };
    try expect.failure(error.NotACommit, rev_walk.aheadBehind(gpa, io, repo.objectDatabase(), .{ .tip = try oidOf(gpa, io, &repo, "main^{tree}"), .base = try oidOf(gpa, io, &repo, "main") }));
}
