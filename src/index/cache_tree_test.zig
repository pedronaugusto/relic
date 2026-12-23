//! The cache tree held to git's: the tree a `write-tree` names, and the
//! `TREE` extension it leaves, node for node.

const std = @import("std");
const expect = @import("shakedown").expect;
const hash = @import("../hash/hash.zig");
const index_mod = @import("index.zig");
const odb_mod = @import("../odb/odb.zig");
const testgit = @import("../testing/git.zig");
const worktree = @import("../checkout/checkout.zig");
const expectSameNode = @import("sparse_index_test.zig").expectSameNode;

test "an intent to add is in no tree, and the directories above it stay invalid, as git's write-tree leaves them" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    for ([_][]const u8{ "d/a", "e/b", "top" }) |path| try git.writeFile(io, path, path);
    try git.exec(io, &.{ "add", "." });
    // Every directory cached, before anything is only intended.
    try git.exec(io, &.{"write-tree"});
    for ([_][]const u8{ "d/new", "only/new", "only/deep/new", "e/c" }) |path| try git.writeFile(io, path, path);
    try git.exec(io, &.{ "add", "-N", "d/new", "only" });
    try git.exec(io, &.{ "add", "e/c" });

    const bytes = try git.readFile(io, ".git/index");
    defer gpa.free(bytes);
    var ours = try index_mod.Index.parse(gpa, .sha1, bytes);
    defer ours.deinit();
    var git_dir = try git.gitDir(io);
    defer git_dir.close(io);
    var db = try odb_mod.Odb.open(gpa, io, git_dir, .sha1, .{});
    defer db.deinit(io);
    const tree = try worktree.writeTree(gpa, io, &ours, &db);

    const git_tree = try git.line(io, &.{"write-tree"});
    defer gpa.free(git_tree);
    var hex: [hash.max_hex_len]u8 = undefined;
    try std.testing.expectEqualStrings(git_tree, tree.hex(&hex));
    const git_bytes = try git.readFile(io, ".git/index");
    defer gpa.free(git_bytes);
    var theirs = try index_mod.Index.parse(gpa, .sha1, git_bytes);
    defer theirs.deinit();
    try expectSameNode(&theirs.cache_tree.?.root, &ours.cache_tree.?.root);

    // Asked again, the same tree; and git reads what relic writes as its own.
    try std.testing.expect((try worktree.writeTree(gpa, io, &ours, &db)).eql(tree));
    const listed = try git.run(io, &.{ "ls-files", "-s" });
    defer gpa.free(listed);
    try ours.write(io, git_dir, "index", .{ .lock = .{ .sync = .per_file } });
    const relisted = try git.run(io, &.{ "ls-files", "-s" });
    defer gpa.free(relisted);
    try std.testing.expectEqualStrings(listed, relisted);
    const again = try git.line(io, &.{"write-tree"});
    defer gpa.free(again);
    try std.testing.expectEqualStrings(git_tree, again);
}

test "a write-tree refused for a conflict leaves the cache tree whole, and git reads the index written afterwards" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    for ([_][]const u8{ "a/x", "b/y", "c" }) |path| try git.writeFile(io, path, path);
    try git.exec(io, &.{ "add", "." });
    try git.exec(io, &.{ "commit", "-q", "-m", "one" });
    // "c" at two stages of a conflict, and no longer at stage 0.
    const blob = try git.line(io, &.{ "rev-parse", ":c" });
    defer gpa.free(blob);
    const stages = try gpa.print("0 " ++ @as([40]u8, @splat('0')) ++ "\tc\n100644 {s} 2\tc\n100644 {s} 3\tc\n", .{ blob, blob });
    defer gpa.free(stages);
    gpa.free(try git.runInput(io, &.{ "update-index", "--index-info" }, stages));

    const bytes = try git.readFile(io, ".git/index");
    defer gpa.free(bytes);
    var index = try index_mod.Index.parse(gpa, .sha1, bytes);
    defer index.deinit();
    try std.testing.expect(index.cache_tree.?.get("a").?.isValid());
    var git_dir = try git.gitDir(io);
    defer git_dir.close(io);
    var db = try odb_mod.Odb.open(gpa, io, git_dir, .sha1, .{});
    defer db.deinit(io);
    const before = try git.run(io, &.{ "status", "--porcelain" });
    defer gpa.free(before);
    try expect.failure(error.CorruptCacheTree, worktree.writeTree(gpa, io, &index, &db));

    try expect.equal(@as(usize, 2), index.cache_tree.?.root.children.items.len);
    for ([_][]const u8{ "a", "b" }) |dir| try std.testing.expect(index.cache_tree.?.get(dir).?.isValid());
    try index.write(io, git_dir, "index", .{ .lock = .{ .sync = .per_file } });
    const after = try git.run(io, &.{ "status", "--porcelain" });
    defer gpa.free(after);
    try std.testing.expectEqualStrings(before, after);
}

test "every way an entry comes, goes or changes is in the next tree, as it is in git's after the same update-index" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    for ([_][]const u8{ "dir/a", "dir/b", "other/c", "top" }) |path| try git.writeFile(io, path, path);
    try git.exec(io, &.{ "add", "." });
    const base = try git.line(io, &.{"write-tree"});
    defer gpa.free(base);
    const blob = try git.line(io, &.{ "rev-parse", ":top" });
    defer gpa.free(blob);
    const other = try hash.Oid.parse(.sha1, blob);
    const replaced = try gpa.print("100644,{s},dir/a", .{blob});
    defer gpa.free(replaced);
    const joined = try gpa.print("100644,{s},dir/new", .{blob});
    defer gpa.free(joined);
    var git_dir = try git.gitDir(io);
    defer git_dir.close(io);
    var db = try odb_mod.Odb.open(gpa, io, git_dir, .sha1, .{});
    defer db.deinit(io);

    const Edit = enum { replace, replace_many, join, join_many, remove, remove_many, remove_directory, rename, clear };
    for (std.enums.values(Edit)) |edit| {
        errdefer std.debug.print("edit {t}\n", .{edit});
        const bytes = try git.readFile(io, ".git/index");
        defer gpa.free(bytes);
        var index = try index_mod.Index.parse(gpa, .sha1, bytes);
        defer index.deinit();
        try std.testing.expect(index.cache_tree.?.root.isValid());
        // The same entry again, its stat apart, changes no tree.
        var touched = index.find("dir/a").?.*;
        touched.stat.mtime_sec += 1;
        try index.add(touched);
        try index.addMany(&.{touched});
        try std.testing.expect(index.cache_tree.?.root.isValid());

        const theirs: []const []const u8 = switch (edit) {
            .replace, .replace_many => &.{ "update-index", "--cacheinfo", replaced },
            .join, .join_many => &.{ "update-index", "--add", "--cacheinfo", joined },
            .remove, .remove_many => &.{ "rm", "-q", "-f", "--cached", "dir/a" },
            .remove_directory => &.{ "rm", "-q", "-r", "-f", "--cached", "dir" },
            .rename => &.{ "mv", "dir/a", "other/a" },
            .clear => &.{ "rm", "-q", "-r", "-f", "--cached", "." },
        };
        switch (edit) {
            .replace => try index.add(.{ .path = "dir/a", .oid = other, .mode = .file }),
            .replace_many => try index.addMany(&.{.{ .path = "dir/a", .oid = other, .mode = .file }}),
            .join => try index.add(.{ .path = "dir/new", .oid = other, .mode = .file }),
            .join_many => try index.addMany(&.{.{ .path = "dir/new", .oid = other, .mode = .file }}),
            .remove => try expect.equal(@as(usize, 1), index.remove("dir/a")),
            .remove_many => index.removeMany(&.{"dir/a"}),
            .remove_directory => try expect.equal(@as(usize, 2), try index.removeDirectory("dir")),
            .rename => try std.testing.expect(try index.rename("dir/a", "other/a")),
            .clear => index.clear(),
        }
        const tree = try worktree.writeTree(gpa, io, &index, &db);
        try git.exec(io, theirs);
        const git_tree = try git.line(io, &.{"write-tree"});
        defer gpa.free(git_tree);
        var hex: [hash.max_hex_len]u8 = undefined;
        try std.testing.expectEqualStrings(git_tree, tree.hex(&hex));
        // The index as it was, its trees cached.
        if (edit == .rename) try git.exec(io, &.{ "mv", "other/a", "dir/a" });
        try git.exec(io, &.{ "read-tree", base });
        gpa.free(try git.line(io, &.{"write-tree"}));
    }
}
