//! `Pickaxe` and `StatusFilter` against `git log`: the commits shown and
//! what each shows of itself.

const std = @import("std");
const Io = std.Io;

const diff_mod = @import("diff.zig");
const pickaxe = @import("pickaxe.zig");
const textconv_mod = @import("textconv.zig");
const hash = @import("../hash/hash.zig");
const object = @import("../object/object.zig");
const odb_mod = @import("../odb/odb.zig");
const repo_mod = @import("../repo/repo.zig");
const walk_mod = @import("../walk/walk.zig");
const testgit = @import("../testing/git.zig");

const testing = std.testing;
const Oid = hash.Oid;
const Pickaxe = pickaxe.Pickaxe;

fn commit(io: Io, r: *testgit.Repo, message: []const u8) !void {
    try r.exec(io, &.{ "add", "-A" });
    try r.exec(io, &.{ "commit", "-q", "-m", message });
}

/// A text gained, lost, moved in its file, kept through a rename, inside a
/// binary file and on a line that changed around it.
fn setup(io: Io, r: *testgit.Repo) !void {
    try r.writeFile(io, "a", "one\ntwo\ntwo\nthree\n");
    try r.writeFile(io, "b", "x\n");
    try commit(io, r, "base");
    try r.writeFile(io, "a", "one\ntwo\nthree\n");
    try commit(io, r, "one less");
    try r.writeFile(io, "a", "two\none\nthree\n");
    try commit(io, r, "moved");
    try r.writeFile(io, "a", "one2\nthree\ntwo\n");
    try commit(io, r, "as many");
    try r.exec(io, &.{ "mv", "a", "c" });
    try r.writeFile(io, "c", "one2\nthree\ntwo\ntwo\n");
    try commit(io, r, "renamed and more");
    try r.exec(io, &.{ "mv", "c", "d" });
    try commit(io, r, "renamed alone");
    try r.exec(io, &.{ "rm", "-q", "b" });
    try commit(io, r, "deleted");
    try r.writeFile(io, "e", "two\x00bin");
    try commit(io, r, "binary");
    try r.writeFile(io, "e", "two\x00bin2");
    try r.writeFile(io, "dir/f", "a\n\nTwo\n");
    try commit(io, r, "binary changed");
}

fn treeOf(gpa: std.mem.Allocator, io: Io, db: *odb_mod.Odb, oid: Oid) !Oid {
    const read = try db.read(io, oid);
    defer db.allocator().free(read.bytes);
    var parsed = try object.Commit.parse(gpa, .sha1, read.bytes);
    defer parsed.deinit();
    return parsed.tree;
}

const Search = struct {
    needle: ?pickaxe.Needle = null,
    options: pickaxe.Options = .{},
    renames: bool = false,
    trees: bool = false,
    filter: []const u8 = "",
    textconv: ?*const textconv_mod.Textconv = null,
};

/// `git log --format=%s --name-status` and what `search` leaves of each
/// commit's diff.
fn expectSame(io: Io, r: *testgit.Repo, repo: *repo_mod.Repository, args: []const []const u8, search: Search) !void {
    const gpa = r.gpa;
    var command: std.ArrayList([]const u8) = .empty;
    defer command.deinit(gpa);
    try command.appendSlice(gpa, &.{ "log", "--format=%H", "--name-status", "--no-abbrev", if (search.renames) "-M" else "--no-renames" });
    try command.appendSlice(gpa, args);
    const written = try r.run(io, command.items);
    defer gpa.free(written);
    // git puts a blank line between a commit's name and its files
    const theirs = try std.mem.replaceOwned(u8, gpa, written, "\n\n", "\n");
    defer gpa.free(theirs);

    var found: ?Pickaxe = if (search.needle) |needle| try .init(gpa, needle, search.options) else null;
    defer if (found) |*f| f.deinit();
    const filter: pickaxe.StatusFilter = try .parse(search.filter);
    const db = repo.objectDatabase();
    var walk: walk_mod.Walk = .init(gpa, db);
    defer walk.deinit();
    const head = (try repo.head(io)).?;
    defer gpa.free(head.name);
    try walk.push(head.oid);
    var ours: Io.Writer.Allocating = .init(gpa);
    defer ours.deinit();
    while (try walk.next(io)) |c| {
        const old: ?Oid = if (c.parents.len == 0) null else try treeOf(gpa, io, db, c.parents[0]);
        var changes = try diff_mod.tree(gpa, io, db, .{ .old = old, .new = c.tree }, .{ .renames = if (search.renames) .{} else null, .trees = search.trees });
        defer changes.deinit();
        if (found) |*f| try f.apply(gpa, io, .{ .db = db, .textconv = search.textconv }, &changes);
        filter.apply(&changes);
        if (changes.items.len == 0) continue;
        try ours.writer.print("{f}\n", .{c.oid});
        for (changes.items) |change| {
            try ours.writer.writeByte(change.letter());
            if (change.status == .renamed) try ours.writer.print("{d:0>3}\t{s}", .{ change.similarity, change.old.?.path });
            try ours.writer.print("\t{s}\n", .{change.path()});
        }
    }
    testing.expectEqualStrings(theirs, ours.written()) catch |err| {
        for (args) |arg| std.debug.print("{s} ", .{arg});
        std.debug.print("\n", .{});
        return err;
    };
}

test "a history is searched as git log -S, -G and --find-object search it" {
    const gpa = testing.allocator;
    const io = testing.io;
    var r = try testgit.Repo.init(gpa, io, &.{});
    defer r.deinit();
    try setup(io, &r);
    var repo = try repo_mod.Repository.open(gpa, io, r.dir, .{});
    defer repo.deinit(io);

    const Case = struct { args: []const []const u8, search: Search };
    for ([_]Case{
        .{ .args = &.{}, .search = .{} },
        .{ .args = &.{"-Stwo"}, .search = .{ .needle = .{ .count = "two" } } },
        .{ .args = &.{"-Stwo"}, .search = .{ .needle = .{ .count = "two" }, .renames = true } },
        .{ .args = &.{ "-Stwo", "--pickaxe-all" }, .search = .{ .needle = .{ .count = "two" }, .options = .{ .all = true } } },
        .{ .args = &.{ "-STWO", "-i" }, .search = .{ .needle = .{ .count = "TWO" }, .options = .{ .ignore_case = true } } },
        .{ .args = &.{"-Stwo\ntwo"}, .search = .{ .needle = .{ .count = "two\ntwo" } } },
        .{ .args = &.{"-Sbin"}, .search = .{ .needle = .{ .count = "bin" } } },
        .{ .args = &.{"-Snowhere"}, .search = .{ .needle = .{ .count = "nowhere" } } },
        .{ .args = &.{ "-St.o", "--pickaxe-regex" }, .search = .{ .needle = .{ .count_matches = "t.o" } } },
        .{ .args = &.{ "-S^t", "--pickaxe-regex" }, .search = .{ .needle = .{ .count_matches = "^t" } } },
        .{ .args = &.{ "-S^$", "--pickaxe-regex" }, .search = .{ .needle = .{ .count_matches = "^$" } } },
        .{ .args = &.{ "-Sz*", "--pickaxe-regex" }, .search = .{ .needle = .{ .count_matches = "z*" } } },
        .{ .args = &.{"-Gtwo"}, .search = .{ .needle = .{ .lines = "two" } } },
        .{ .args = &.{"-Gtwo"}, .search = .{ .needle = .{ .lines = "two" }, .renames = true } },
        .{ .args = &.{ "-Gtwo", "-a" }, .search = .{ .needle = .{ .lines = "two" }, .options = .{ .text = true } } },
        .{ .args = &.{ "-Gtwo", "-i" }, .search = .{ .needle = .{ .lines = "two" }, .options = .{ .ignore_case = true } } },
        .{ .args = &.{"-G^(one|x)$"}, .search = .{ .needle = .{ .lines = "^(one|x)$" } } },
        .{ .args = &.{"-G^$"}, .search = .{ .needle = .{ .lines = "^$" } } },
        .{ .args = &.{ "-Stwo", "--diff-filter=A" }, .search = .{ .needle = .{ .count = "two" }, .filter = "A" } },
        .{ .args = &.{"--diff-filter=R"}, .search = .{ .renames = true, .filter = "R" } },
        .{ .args = &.{"--diff-filter=ad"}, .search = .{ .filter = "ad" } },
        .{ .args = &.{"--diff-filter=A*"}, .search = .{ .filter = "A*" } },
        .{ .args = &.{"--diff-filter=a*"}, .search = .{ .filter = "a*" } },
    }) |case| try expectSame(io, &r, &repo, case.args, case.search);

    for ([_][]const u8{ "HEAD:d", "HEAD:e", "HEAD~8:b" }) |name| {
        const hex = try r.line(io, &.{ "rev-parse", name });
        defer gpa.free(hex);
        const arg = try gpa.print("--find-object={s}", .{hex});
        defer gpa.free(arg);
        const oid: Oid = try .parse(.sha1, hex);
        try expectSame(io, &r, &repo, &.{arg}, .{ .needle = .{ .objects = &.{oid} } });
    }
    const dir = try r.line(io, &.{ "rev-parse", "HEAD:dir" });
    defer gpa.free(dir);
    const arg = try gpa.print("--find-object={s}", .{dir});
    defer gpa.free(arg);
    try expectSame(io, &r, &repo, &.{arg}, .{ .needle = .{ .objects = &.{try .parse(.sha1, dir)} }, .trees = true });
}

test "a search with nothing to look for, or an expression that is none, is refused" {
    const gpa = testing.allocator;
    try testing.expectError(error.EmptyNeedle, Pickaxe.init(gpa, .{ .count = "" }, .{}));
    try testing.expectError(error.EmptyNeedle, Pickaxe.init(gpa, .{ .lines = "" }, .{}));
    try testing.expectError(error.InvalidPattern, Pickaxe.init(gpa, .{ .count_matches = "a(" }, .{}));
}

test "a search that fails leaves the diff as it was" {
    const gpa = testing.allocator;
    const io = testing.io;
    var r = try testgit.Repo.init(gpa, io, &.{});
    defer r.deinit();
    try setup(io, &r);
    var repo = try repo_mod.Repository.open(gpa, io, r.dir, .{});
    defer repo.deinit(io);
    var found: Pickaxe = try .init(gpa, .{ .count = "nowhere" }, .{});
    defer found.deinit();
    const missing: Oid = try .parse(.sha1, "1234567890123456789012345678901234567890");
    const hex = try r.line(io, &.{ "rev-parse", "HEAD:d" });
    defer gpa.free(hex);
    var items = [_]diff_mod.Change{
        .{ .status = .added, .old = null, .new = .{ .path = "d", .mode = .file, .oid = try .parse(.sha1, hex) } },
        .{ .status = .added, .old = null, .new = .{ .path = "gone", .mode = .file, .oid = missing } },
    };
    var changes: diff_mod.Changes = .{ .gpa = gpa, .arena = .init, .items = &items };
    try testing.expectError(error.ObjectNotFound, found.apply(gpa, io, .{ .db = repo.objectDatabase() }, &changes));
    try testing.expectEqual(2, changes.items.len);

    // The working tree's bytes stand in for a blob the store lacks.
    var contents: std.AutoHashMapUnmanaged(Oid, []const u8) = .empty;
    defer contents.deinit(gpa);
    try contents.put(gpa, missing, "nowhere to be found\n");
    try found.apply(gpa, io, .{ .db = repo.objectDatabase(), .contents = &contents }, &changes);
    try testing.expectEqual(1, changes.items.len);
    try testing.expectEqualStrings("gone", changes.items[0].path());
}
