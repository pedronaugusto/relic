//! `Filter` and the walk's parent bounds against `git log`: the same
//! history, the same patterns, the same commits.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const filter_mod = @import("filter.zig");
const mailmap_mod = @import("../rev_walk/mailmap.zig");
const repo_mod = @import("../repo/repo.zig");
const walk_mod = @import("../walk/walk.zig");
const testgit = @import("../testing/git.zig");

const testing = std.testing;
const Filter = filter_mod.Filter;

fn commit(io: Io, r: *testgit.Repo, author: []const u8, committer: []const u8, message: []const u8) !void {
    const who = try r.gpa.print("--author={s}", .{author});
    defer r.gpa.free(who);
    const name = try r.gpa.print("user.name={s}", .{committer});
    defer r.gpa.free(name);
    try r.exec(io, &.{ "-c", name, "commit", "-q", "--allow-empty", "--allow-empty-message", "--cleanup=verbatim", who, "-m", message });
}

/// People, subjects and bodies that each option tells apart, a merge, a
/// message in Latin-1 and an empty one.
fn setup(io: Io, r: *testgit.Repo) !void {
    try commit(io, r, "Ann Lee <ann@x>", "Cid", "one fix\n\nbody alpha\nauthor Bob\n");
    try commit(io, r, "Bob <bob@x>", "Dan", "two\n\nalpha\nbeta\n");
    try r.exec(io, &.{ "branch", "side" });
    try commit(io, r, "Ann Lee <ann@x>", "Dan", "three\n\nbeta\n");
    try commit(io, r, "Old Name <old@x>", "Cid", "four\n\ngamma (ray)");
    try commit(io, r, "Ann Lee <ann@x>", "Cid", "");
    try r.exec(io, &.{ "checkout", "-q", "side" });
    try commit(io, r, "Bob <bob@x>", "Cid", "on the side\n");
    try r.exec(io, &.{ "checkout", "-q", "-" });
    try r.exec(io, &.{ "merge", "-q", "--no-ff", "-m", "joined", "side" });
    const latin = try r.runInput(io, &.{ "-c", "i18n.commitEncoding=ISO-8859-1", "commit-tree", "HEAD^{tree}", "-p", "HEAD" }, "caf\xe9\n");
    defer r.gpa.free(latin);
    try r.exec(io, &.{ "reset", "-q", "--hard", std.mem.trim(u8, latin, "\n") });
}

fn expectSame(io: Io, r: *testgit.Repo, repo: *repo_mod.Repository, args: []const []const u8, options: filter_mod.Options) !void {
    const gpa = r.gpa;
    var command: std.ArrayList([]const u8) = .empty;
    defer command.deinit(gpa);
    try command.appendSlice(gpa, &.{ "log", "--format=%H" });
    try command.appendSlice(gpa, args);
    const theirs = try r.run(io, command.items);
    defer gpa.free(theirs);

    var filter: Filter = try .init(gpa, options);
    defer filter.deinit();
    var walk: walk_mod.Walk = .init(gpa, repo.objectDatabase());
    defer walk.deinit();
    const head = (try repo.head(io)).?;
    defer gpa.free(head.name);
    try walk.push(head.oid);
    var ours: Io.Writer.Allocating = .init(gpa);
    defer ours.deinit();
    while (try filter.next(io, &walk)) |found| try ours.writer.print("{f}\n", .{found.oid});
    testing.expectEqualStrings(theirs, ours.written()) catch |err| {
        for (args) |arg| std.debug.print("{s} ", .{arg});
        std.debug.print("\n", .{});
        return err;
    };
}

/// What git is asked for a pattern that matches every commit: `args`, or
/// nothing, its whole log, where the git at hand does not answer them so. One
/// built with a regcomp that takes no empty expression (FreeBSD's) refuses an
/// empty pattern, and git for Windows leaves a commit with an empty message
/// out of `--grep=^$`, which git elsewhere shows for the blank line that ends
/// its headers.
fn askedForEvery(io: Io, r: *testgit.Repo, args: []const []const u8) ![]const []const u8 {
    if (std.mem.eql(u8, args[0], "--grep=^$")) return if (builtin.target.os.tag == .windows) &.{} else args;
    var c = try r.capture(io, &.{ "log", "--format=%H", args[0] });
    defer c.deinit(r.gpa);
    return if (c.code == 128 and std.mem.find(u8, c.stderr, "empty (sub)expression") != null) &.{} else args;
}

test "a log is filtered by author, committer and message as git log filters it" {
    const gpa = testing.allocator;
    const io = testing.io;
    var r = try testgit.Repo.init(gpa, io, &.{});
    defer r.deinit();
    try setup(io, &r);
    var repo = try repo_mod.Repository.open(gpa, io, r.dir, .{});
    defer repo.deinit(io);

    const Case = struct {
        args: []const []const u8,
        options: filter_mod.Options,
        /// Whether its one pattern matches every commit.
        every: bool = false,
    };
    for ([_]Case{
        .{ .args = &.{}, .options = .{} },
        .{ .args = &.{"--author=Ann"}, .options = .{ .author = &.{"Ann"} } },
        .{ .args = &.{"--author=^Ann Lee <ann@x>$"}, .options = .{ .author = &.{"^Ann Lee <ann@x>$"} } },
        .{ .args = &.{ "--author=Ann", "--author=Bob" }, .options = .{ .author = &.{ "Ann", "Bob" } } },
        .{ .args = &.{ "--author=Ann", "--author=Bob", "--all-match" }, .options = .{ .author = &.{ "Ann", "Bob" }, .all_match = true } },
        .{ .args = &.{ "--author=Ann", "--committer=Dan" }, .options = .{ .author = &.{"Ann"}, .committer = &.{"Dan"} } },
        .{ .args = &.{"--author=Ann\nOld"}, .options = .{ .author = &.{"Ann\nOld"} } },
        .{ .args = &.{ "-i", "--author=ANN" }, .options = .{ .author = &.{"ANN"}, .ignore_case = true } },
        .{ .args = &.{"--author="}, .options = .{ .author = &.{""} }, .every = true },
        // no date is matched, and no header is the message's
        .{ .args = &.{"--author=+0"}, .options = .{ .author = &.{"+0"} } },
        .{ .args = &.{"--grep=Ann"}, .options = .{ .message = &.{"Ann"} } },
        .{ .args = &.{"--grep=^author Bob"}, .options = .{ .message = &.{"^author Bob"} } },
        .{ .args = &.{"--grep=alpha"}, .options = .{ .message = &.{"alpha"} } },
        .{ .args = &.{ "--grep=alpha", "--grep=beta" }, .options = .{ .message = &.{ "alpha", "beta" } } },
        .{ .args = &.{ "--grep=alpha", "--grep=beta", "--all-match" }, .options = .{ .message = &.{ "alpha", "beta" }, .all_match = true } },
        .{ .args = &.{ "--grep=alpha\nbeta", "--all-match" }, .options = .{ .message = &.{"alpha\nbeta"}, .all_match = true } },
        .{ .args = &.{ "--grep=alpha", "--invert-grep" }, .options = .{ .message = &.{"alpha"}, .invert_message = true } },
        .{ .args = &.{ "--grep=alpha", "--grep=beta", "--all-match", "--invert-grep" }, .options = .{ .message = &.{ "alpha", "beta" }, .all_match = true, .invert_message = true } },
        .{ .args = &.{ "--author=Ann", "--grep=alpha", "--invert-grep" }, .options = .{ .author = &.{"Ann"}, .message = &.{"alpha"}, .invert_message = true } },
        .{ .args = &.{ "--author=Ann", "--invert-grep" }, .options = .{ .author = &.{"Ann"}, .invert_message = true } },
        .{ .args = &.{ "--author=Ann", "--grep=beta", "--grep=three", "--all-match" }, .options = .{ .author = &.{"Ann"}, .message = &.{ "beta", "three" }, .all_match = true } },
        .{ .args = &.{"--grep=^$"}, .options = .{ .message = &.{"^$"} }, .every = true },
        .{ .args = &.{"--grep="}, .options = .{ .message = &.{""} }, .every = true },
        .{ .args = &.{"--grep=(ray)"}, .options = .{ .message = &.{"(ray)"} } },
        .{ .args = &.{"--grep=(ray)$"}, .options = .{ .message = &.{"(ray)$"} } },
        .{ .args = &.{ "-E", "--grep=(ray|beta)$" }, .options = .{ .message = &.{"(ray|beta)$"}, .syntax = .extended } },
        .{ .args = &.{ "-F", "--grep=a.pha" }, .options = .{ .message = &.{"a.pha"}, .syntax = .fixed } },
        .{ .args = &.{"--grep=caf\u{e9}"}, .options = .{ .message = &.{"caf\u{e9}"} } },
    }) |case| {
        const asked = if (case.every) try askedForEvery(io, &r, case.args) else case.args;
        try expectSame(io, &r, &repo, asked, case.options);
    }
}

test "a filter reads names under the mailmap it is given" {
    const gpa = testing.allocator;
    const io = testing.io;
    var r = try testgit.Repo.init(gpa, io, &.{});
    defer r.deinit();
    try setup(io, &r);
    try r.writeFile(io, ".mailmap", "New Name <new@x> <old@x>\n");
    var repo = try repo_mod.Repository.open(gpa, io, r.dir, .{});
    defer repo.deinit(io);
    var mailmap: mailmap_mod.Mailmap = try .load(gpa, io, &repo);
    defer mailmap.deinit();
    try expectSame(io, &r, &repo, &.{"--author=New Name <new@x>"}, .{ .author = &.{"New Name <new@x>"}, .mailmap = &mailmap });
    try expectSame(io, &r, &repo, &.{"--author=Old"}, .{ .author = &.{"Old"}, .mailmap = &mailmap });
    try expectSame(io, &r, &repo, &.{ "--no-mailmap", "--author=Old" }, .{ .author = &.{"Old"} });
}

test "a commit's notes are lines of its message" {
    const gpa = testing.allocator;
    var filter: Filter = try .init(gpa, .{ .message = &.{ "^kept", "subject" }, .all_match = true });
    defer filter.deinit();
    const raw = "tree 0\nauthor A <a@x> 0 +0000\ncommitter A <a@x> 0 +0000\n\nsubject\n";
    try testing.expect(!try filter.matches(.{ .raw = raw }));
    try testing.expect(try filter.matches(.{ .raw = raw, .notes = "kept so far\n" }));
}

test "a filter that cannot be compiled leaves nothing behind" {
    const gpa = testing.allocator;
    try testing.expectError(error.InvalidPattern, Filter.init(gpa, .{ .author = &.{ "a.*", "b" }, .message = &.{ "c$", "\\(" } }));
    try testing.expectError(error.NulInPattern, Filter.init(gpa, .{ .committer = &.{"a\x00"} }));
    try testing.expectError(error.UnsupportedPerlRegex, Filter.init(gpa, .{ .message = &.{"a"}, .syntax = .perl }));
}

fn initAndMatch(gpa: Allocator) !void {
    var filter: Filter = try .init(gpa, .{ .author = &.{"^A.*>$"}, .message = &.{ "s.b", "x" } });
    defer filter.deinit();
    try testing.expect(try filter.matches(.{ .raw = "author A <a@x> 0 +0000\n\nsubject\n" }));
}

test "a filter without memory fails and frees what it took" {
    try testing.checkAllAllocationFailures(testing.allocator, initAndMatch, .{});
}

test "a walk keeps to the numbers of parents it is given" {
    const gpa = testing.allocator;
    const io = testing.io;
    var r = try testgit.Repo.init(gpa, io, &.{});
    defer r.deinit();
    try setup(io, &r);
    var repo = try repo_mod.Repository.open(gpa, io, r.dir, .{});
    defer repo.deinit(io);
    const head = (try repo.head(io)).?;
    defer gpa.free(head.name);
    const Case = struct { args: []const []const u8, min: usize = 0, max: ?usize = null };
    for ([_]Case{
        .{ .args = &.{"--merges"}, .min = 2 },
        .{ .args = &.{"--no-merges"}, .max = 1 },
        .{ .args = &.{"--max-parents=0"}, .max = 0 },
        .{ .args = &.{ "--min-parents=1", "--max-parents=1" }, .min = 1, .max = 1 },
        .{ .args = &.{"--min-parents=3"}, .min = 3 },
    }) |case| for ([_]walk_mod.Sort{ .date, .topological }) |sort| for ([_]bool{ false, true }) |reverse| {
        var command: std.ArrayList([]const u8) = .empty;
        defer command.deinit(gpa);
        try command.append(gpa, "rev-list");
        try command.appendSlice(gpa, case.args);
        if (sort == .topological) try command.append(gpa, "--topo-order");
        if (reverse) try command.append(gpa, "--reverse");
        try command.append(gpa, "HEAD");
        const theirs = try r.run(io, command.items);
        defer gpa.free(theirs);
        var walk: walk_mod.Walk = .init(gpa, repo.objectDatabase());
        defer walk.deinit();
        walk.sort = sort;
        walk.reverse = reverse;
        walk.min_parents = case.min;
        walk.max_parents = case.max;
        try walk.push(head.oid);
        var ours: Io.Writer.Allocating = .init(gpa);
        defer ours.deinit();
        while (try walk.next(io)) |found| try ours.writer.print("{f}\n", .{found.oid});
        try testing.expectEqualStrings(theirs, ours.written());
    };
}
