//! `unreached` held to `git fsck`: the dangling and the unreachable objects
//! of the same repository.

const std = @import("std");
const expect = @import("shakedown").expect;
const testgit = @import("../testing/git.zig");
const repo_mod = @import("../repo/repo.zig");
const unreached_mod = @import("unreached.zig");
const hash = @import("../hash/hash.zig");

const Oid = hash.Oid;
const io = std.testing.io;
const gpa = std.testing.allocator;

/// The lines `git fsck` with `options` prints of objects nothing reaches,
/// sorted.
fn theirs(arena: std.mem.Allocator, git: *testgit.Repo, options: []const []const u8) ![]const []const u8 {
    const args = try std.mem.concat(arena, []const u8, &.{ &.{ "fsck", "--no-progress" }, options });
    var ran = try git.capture(io, args);
    defer ran.deinit(gpa);
    try ran.expectEnd(&.{0});
    var lines: std.ArrayList([]const u8) = .empty;
    var it = std.mem.tokenizeScalar(u8, ran.stdout, '\n');
    while (it.next()) |line| {
        if (std.mem.startsWith(u8, line, "dangling ") or std.mem.startsWith(u8, line, "unreachable ")) try lines.append(arena, try arena.dupe(u8, line));
    }
    std.mem.sort([]const u8, lines.items, {}, before);
    return lines.items;
}

fn before(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

/// The same lines of what relic finds.
fn ours(arena: std.mem.Allocator, found: *const unreached_mod.Unreached, dangling_only: bool) ![]const []const u8 {
    var lines: std.ArrayList([]const u8) = .empty;
    for (found.objects) |one| {
        if (dangling_only and !one.dangling) continue;
        var hex: [hash.max_hex_len]u8 = undefined;
        try lines.append(arena, try arena.print("{s} {s} {s}", .{ if (dangling_only) "dangling" else "unreachable", one.type.?.name(), one.oid.hex(&hex) }));
    }
    std.mem.sort([]const u8, lines.items, {}, before);
    return lines.items;
}

fn expectSame(git: *testgit.Repo, words: []const []const u8, options: unreached_mod.Options) !void {
    var arena_instance: std.heap.ArenaAllocator = .init(gpa);
    defer arena_instance.deinit();
    const arena = arena_instance.allocator();
    var repo = try repo_mod.Repository.open(gpa, io, git.dir, .{});
    defer repo.deinit(io);
    var found = try unreached_mod.unreached(gpa, io, &repo, options);
    defer found.deinit();
    try expect.equal(@as(usize, 0), found.broken.len);
    for ([_]bool{ true, false }) |dangling| {
        const args = try std.mem.concat(arena, []const u8, &.{ if (dangling) &.{} else &.{"--unreachable"}, words });
        try std.testing.expectEqualDeep(try theirs(arena, git, args), try ours(arena, &found, dangling));
    }
}

/// Two branches, one of them dropped, a tag dropped, a commit amended, files
/// staged and let go, and one staged still.
fn losses(git: *testgit.Repo) !void {
    try git.writeFile(io, "a", "a\n");
    try git.writeFile(io, "dir/b", "b\n");
    try git.exec(io, &.{ "add", "-A" });
    try git.exec(io, &.{ "commit", "-qm", "one" });
    try git.exec(io, &.{ "checkout", "-q", "-b", "dropped" });
    for ([_][]const u8{ "two\n", "three\n" }) |text| {
        try git.writeFile(io, "dir/b", text);
        try git.exec(io, &.{ "commit", "-qam", text });
    }
    try git.exec(io, &.{ "tag", "-a", "-m", "gone", "gone" });
    try git.exec(io, &.{ "checkout", "-q", "main" });
    try git.exec(io, &.{ "tag", "-d", "gone" });
    try git.exec(io, &.{ "branch", "-q", "-D", "dropped" });
    try git.writeFile(io, "a", "amended\n");
    try git.exec(io, &.{ "commit", "-qa", "--amend", "-m", "again" });
    try git.writeFile(io, "staged", "let go\n");
    try git.exec(io, &.{ "add", "staged" });
    try git.writeFile(io, "staged", "still there\n");
    try git.exec(io, &.{ "add", "staged" });
}

test "what nothing reaches is what git fsck lists, dangling and unreachable, with the reflogs and without" {
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    try losses(&git);
    try expectSame(&git, &.{}, .{});
    try expectSame(&git, &.{"--no-reflogs"}, .{ .reflogs = false });

    const head = try git.line(io, &.{ "rev-parse", "HEAD" });
    defer gpa.free(head);
    try expectSame(&git, &.{head}, .{ .from = &.{try Oid.parse(.sha1, head)} });

    // A linked worktree's `HEAD` and index are the repository's too, and
    // packs hold what is lost as loose files do.
    try git.exec(io, &.{ "worktree", "add", "-q", "--detach", "linked" });
    try git.writeFile(io, "linked/there", "staged there\n");
    try git.exec(io, &.{ "-C", "linked", "add", "there" });
    try git.exec(io, &.{ "repack", "-q", "-a", "-d", "-k" });
    try expectSame(&git, &.{"--no-reflogs"}, .{ .reflogs = false });
}

test "a missing or damaged object is told of, and does not end the list" {
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    try losses(&git);
    const tree = try git.line(io, &.{ "rev-parse", "HEAD:dir" });
    defer gpa.free(tree);
    const blob = try git.line(io, &.{ "rev-parse", "HEAD:a" });
    defer gpa.free(blob);
    for ([_][]const u8{ tree, blob }, 0..) |name, i| {
        const path = try gpa.print(".git/objects/{s}/{s}", .{ name[0..2], name[2..] });
        defer gpa.free(path);
        try git.dir.deleteFile(io, path);
        if (i == 0) try git.writeFile(io, path, "no object");
    }
    var repo = try repo_mod.Repository.open(gpa, io, git.dir, .{});
    defer repo.deinit(io);
    var found = try unreached_mod.unreached(gpa, io, &repo, .{ .reflogs = false });
    defer found.deinit();
    try expect.equal(@as(usize, 2), found.broken.len);
    for (found.broken) |one| {
        const is_tree = one.oid.eql(try Oid.parse(.sha1, tree));
        try std.testing.expect(is_tree or one.oid.eql(try Oid.parse(.sha1, blob)));
        try std.testing.expect(is_tree == (one.err != error.ObjectNotFound));
    }
    // The dropped tag is the tip of all that went with the branch.
    var tags: usize = 0;
    for (found.objects) |one| tags += @intFromBool(one.type == .tag and one.dangling);
    try expect.equal(@as(usize, 1), tags);
}
