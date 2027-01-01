//! Diffs against the real git: the same trees in, the same name-status, the
//! same counts, and the same patch text byte for byte.

const std = @import("std");
const expect = @import("shakedown").expect;
const Io = std.Io;

const testgit = @import("../testing/git.zig");
const hash = @import("../hash/hash.zig");
const odb_mod = @import("../odb/odb.zig");
const diff = @import("diff.zig");
const driver = @import("driver.zig");
const stat = @import("stat.zig");
const pathspec = @import("../patterns.zig").pathspec;
const simplify = @import("../walk/simplify.zig");
const parallax = @import("parallax");
const object = @import("../object/object.zig");
const shakedown = @import("shakedown");
const like_ends = @import("../testing/like_ends.zig");

const Oid = hash.Oid;

const Pair = struct {
    repo: testgit.Repo,
    git_dir: Io.Dir,
    db: odb_mod.Odb,
    old: Oid,
    new: Oid,
    old_text: []u8,
    new_text: []u8,

    fn deinit(p: *Pair, gpa: std.mem.Allocator, io: Io) void {
        gpa.free(p.old_text);
        gpa.free(p.new_text);
        p.db.deinit(io);
        p.git_dir.close(io);
        p.repo.deinit();
        p.* = undefined;
    }
};

/// Build a repository with two commits and hand back both trees.
fn buildPair(comptime setup: fn (Io, *testgit.Repo) anyerror!void, gpa: std.mem.Allocator, io: Io) !Pair {
    var repo = try testgit.Repo.init(gpa, io, &.{});
    errdefer repo.deinit();
    try setup(io, &repo);
    const old_text = try repo.line(io, &.{ "rev-parse", "HEAD~1^{tree}" });
    errdefer gpa.free(old_text);
    const new_text = try repo.line(io, &.{ "rev-parse", "HEAD^{tree}" });
    errdefer gpa.free(new_text);
    const git_dir = try repo.gitDir(io);
    const db = try odb_mod.Odb.open(gpa, io, git_dir, .sha1, .{});
    return .{
        .repo = repo,
        .git_dir = git_dir,
        .db = db,
        .old = try Oid.parse(.sha1, old_text),
        .new = try Oid.parse(.sha1, new_text),
        .old_text = old_text,
        .new_text = new_text,
    };
}

fn setupMixed(io: Io, repo: *testgit.Repo) anyerror!void {
    try repo.writeFile(io, "unchanged.txt", "same\n");
    try repo.writeFile(io, "modified.txt", "one\ntwo\nthree\nfour\nfive\nsix\nseven\neight\n");
    try repo.writeFile(io, "deleted.txt", "gone\n");
    try repo.writeFile(io, "dir/nested.txt", "nested\n");
    try repo.writeFile(io, "exec.sh", "#!/bin/sh\n");
    try repo.writeFile(io, "binary.bin", "before\x00binary\n");
    try repo.exec(io, &.{ "add", "-A" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "one" });

    try repo.writeFile(io, "modified.txt", "one\ntwo\nTHREE\nfour\nfive\nsix\nSEVEN\neight\n");
    try repo.dir.deleteFile(io, "deleted.txt");
    try repo.writeFile(io, "added.txt", "brand new\n");
    try repo.writeFile(io, "binary.bin", "after\x00binary\n");
    try repo.exec(io, &.{ "add", "-A" });
    // The mode change is made in the index and not on the disk. What is
    // being compared here is two trees, so where the 100755 came from does
    // not matter, and a filesystem with no executable bit — Windows — has
    // no other way to put one in a tree. It is git's own way of doing it.
    try repo.exec(io, &.{ "update-index", "--chmod=+x", "exec.sh" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "two" });
}

test {
    _ = @import("input.zig");
    _ = @import("rename.zig");
}

test "name-status agrees with git diff-tree" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var pair = try buildPair(setupMixed, gpa, io);
    defer pair.deinit(gpa, io);

    var changes = try diff.tree(gpa, io, &pair.db, .{ .old = pair.old, .new = pair.new }, .{});
    defer changes.deinit();

    const expected = try pair.repo.run(io, &.{ "diff-tree", "--name-status", "-r", pair.old_text, pair.new_text });
    defer gpa.free(expected);

    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    for (changes.items) |change| {
        try out.writer.print("{c}\t{s}\n", .{ change.letter(), change.path() });
    }
    try std.testing.expectEqualStrings(expected, out.written());
}

/// A random tree for the walk below: up to three levels of names chosen so
/// that a file and a subtree of one name sort apart (`a`, `a.b`, `a-b`,
/// `a0`), with three file kinds.
const RandomTree = struct {
    const names = [_][]const u8{ "a", "a.b", "a-b", "a0", "b" };
    const Kind = enum { file, exec, symlink, tree };

    fn build(gpa: std.mem.Allocator, io: Io, db: *odb_mod.Odb, random: std.Random, depth: u32, same: ?Oid) !Oid {
        // A subtree left as it was, as most of a large one is.
        if (same) |oid| if (random.uintLessThan(u8, 3) == 0) return oid;
        var b: object.Tree.Builder = .init(gpa, .sha1);
        defer b.deinit();
        for (names) |name| {
            if (random.boolean()) continue;
            // No subtree below the third level.
            const kind: Kind = if (depth < 2) random.enumValue(Kind) else @fromBackingInt(@intCast(random.uintLessThan(u8, 3)));
            switch (kind) {
                .tree => {
                    const sub = try build(gpa, io, db, random, depth + 1, null);
                    try b.add(.tree, name, sub);
                },
                else => {
                    var text: [16]u8 = undefined;
                    const blob = try db.write(io, .blob, try std.mem.print(&text, "{d}\n", .{random.uintLessThan(u8, 3)}));
                    try b.add(switch (kind) {
                        .file => .file,
                        .exec => .exec,
                        else => .symlink,
                    }, name, blob);
                },
            }
        }
        const bytes = try b.build();
        defer gpa.free(bytes);
        return db.write(io, .tree, bytes);
    }
};

test "a walk of two random trees lists what git diff-tree lists, with and without a prefix" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var repo = try testgit.Repo.init(gpa, io, &.{});
    defer repo.deinit();
    var git_dir = try repo.gitDir(io);
    defer git_dir.close(io);
    var db = try odb_mod.Odb.open(gpa, io, git_dir, .sha1, .{});
    defer db.deinit(io);

    var prng: std.Random.DefaultPrng = .init(0xd1ff);
    const random = prng.random();
    for (0..60) |round| {
        const old = try RandomTree.build(gpa, io, &db, random, 0, null);
        // Half the time the new tree keeps some of the old one's subtrees.
        const new = try RandomTree.build(gpa, io, &db, random, 0, if (round % 2 == 0) old else null);
        var old_hex: [hash.max_hex_len]u8 = undefined;
        var new_hex: [hash.max_hex_len]u8 = undefined;
        for ([_][]const u8{ "", "a", "a.b", "a/a" }) |prefix| {
            var changes = try diff.tree(gpa, io, &db, .{ .old = old, .new = new }, .{ .prefix = prefix });
            defer changes.deinit();
            var args: std.ArrayList([]const u8) = .empty;
            defer args.deinit(gpa);
            try args.appendSlice(gpa, &.{ "diff-tree", "--name-status", "-r", old.hex(&old_hex), new.hex(&new_hex) });
            if (prefix.len != 0) try args.appendSlice(gpa, &.{ "--", prefix });
            const expected = try repo.run(io, args.items);
            defer gpa.free(expected);
            var out: std.Io.Writer.Allocating = .init(gpa);
            defer out.deinit();
            for (changes.items) |change| try out.writer.print("{c}\t{s}\n", .{ change.letter(), change.path() });
            std.testing.expectEqualStrings(expected, out.written()) catch |err| {
                std.debug.print("round {d}, prefix '{s}'\n", .{ round, prefix });
                return err;
            };
        }
    }
}

fn setupCopies(io: Io, repo: *testgit.Repo) anyerror!void {
    const body = "one\ntwo\nthree\nfour\nfive\n";
    try repo.writeFile(io, "lib/a.c", body);
    try repo.writeFile(io, "src/b.c", "six\nseven\neight\nnine\nten\n");
    try repo.exec(io, &.{ "add", "-A" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "one" });
    try repo.writeFile(io, "src/a.c", body);
    try repo.writeFile(io, "src/deep/b.c", "six\nseven\neight\nnine\nten\n");
    try repo.exec(io, &.{ "add", "-A" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "two" });
}

test "an unchanged file is a copy's source only among the paths the diff is over, as in git diff-tree" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var pair = try buildPair(setupCopies, gpa, io);
    defer pair.deinit(gpa, io);
    var src = try pathspec.parse(gpa, &.{"src"});
    defer src.deinit();
    const renames: diff.RenameOptions = .{ .detect_copies = true, .find_copies_harder = true };
    for ([_]diff.TreeOptions{ .{ .renames = renames }, .{ .renames = renames, .paths = &src }, .{ .renames = renames, .prefix = "src" } }) |options| {
        var changes = try diff.tree(gpa, io, &pair.db, .{ .old = pair.old, .new = pair.new }, options);
        defer changes.deinit();
        const whole = options.paths == null and options.prefix.len == 0;
        const expected = try pair.repo.run(io, &.{ "diff-tree", "--name-status", "-r", "-C", "--find-copies-harder", pair.old_text, pair.new_text, "--", if (whole) "." else "src" });
        defer gpa.free(expected);
        var out: std.Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        for (changes.items) |change| {
            if (change.status == .copied) {
                try out.writer.print("C{d:0>3}\t{s}\t{s}\n", .{ change.similarity, change.old.?.path, change.new.?.path });
            } else try out.writer.print("{c}\t{s}\n", .{ change.letter(), change.path() });
        }
        try std.testing.expectEqualStrings(expected, out.written());
    }
}

fn setupCases(io: Io, repo: *testgit.Repo) anyerror!void {
    for ([_][]const u8{ "1\n", "2\n" }) |text| {
        for ([_][]const u8{ "src/deep/a.c", "src/Main", "lib/a.c", "srcs/a.c" }) |path| try repo.writeFile(io, path, text);
        try repo.exec(io, &.{ "add", "-A" });
        try repo.exec(io, &.{ "commit", "-q", "-m", trimmed(text) });
    }
}

fn trimmed(text: []const u8) []const u8 {
    return std.mem.trimEnd(u8, text, "\n");
}

test "a pathspec without regard to case reaches into the directories git diff-tree enters for it" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var pair = try buildPair(setupCases, gpa, io);
    defer pair.deinit(gpa, io);
    for ([_][]const u8{ ":(icase)SRC/", ":(icase)SRC", ":(icase)SRC/main", ":(icase)Src/DEEP", ":(icase)SRC/D*", ":(icase)S*/deep", ":(icase,glob)SRC/**/A.c", ":(exclude,icase)SRC/DEEP", ":(icase)sr", "SRC/", "src/deep", "src/d*" }) |spec| {
        var paths = try pathspec.parse(gpa, &.{spec});
        defer paths.deinit();
        var changes = try diff.tree(gpa, io, &pair.db, .{ .old = pair.old, .new = pair.new }, .{ .paths = &paths });
        defer changes.deinit();
        const expected = try pair.repo.run(io, &.{ "diff-tree", "--name-status", "-r", pair.old_text, pair.new_text, "--", spec });
        defer gpa.free(expected);
        var out: std.Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        for (changes.items) |change| try out.writer.print("{c}\t{s}\n", .{ change.letter(), change.path() });
        std.testing.expectEqualStrings(expected, out.written()) catch |err| {
            std.debug.print("-- {s}\n", .{spec});
            return err;
        };
    }
}

fn setupMovedGitlinks(io: Io, repo: *testgit.Repo) anyerror!void {
    const one = "1111111111111111111111111111111111111111";
    const two = "2222222222222222222222222222222222222222";
    try repo.writeFile(io, "file", "x\n");
    try repo.writeFile(io, "becomes", "a file, then a gitlink\n");
    try repo.exec(io, &.{ "add", "-A" });
    try repo.exec(io, &.{ "update-index", "--add", "--cacheinfo", "160000," ++ one ++ ",sub", "--cacheinfo", "160000," ++ one ++ ",vendor/lib", "--cacheinfo", "160000," ++ one ++ ",was" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "one" });
    try repo.writeFile(io, "file", "y\n");
    try repo.writeFile(io, "was", "a gitlink, then a file\n");
    try repo.exec(io, &.{ "update-index", "--force-remove", "was" });
    try repo.exec(io, &.{ "add", "file", "was" });
    try repo.exec(io, &.{ "update-index", "--cacheinfo", "160000," ++ two ++ ",sub", "--cacheinfo", "160000," ++ two ++ ",vendor/lib", "--cacheinfo", "160000," ++ one ++ ",becomes" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "two" });
}

test "a pathspec ending in a slash names a gitlink and no file, in a diff of two trees and the history of a path as in git diff-tree" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var pair = try buildPair(setupMovedGitlinks, gpa, io);
    defer pair.deinit(gpa, io);
    for ([_][]const u8{ "sub/", "sub", "vendor/lib/", "vendor/", "file/", "was/", "becomes/", ":(glob)sub/", ":!sub/" }) |spec| {
        var paths = try pathspec.parse(gpa, &.{spec});
        defer paths.deinit();
        var changes = try diff.tree(gpa, io, &pair.db, .{ .old = pair.old, .new = pair.new }, .{ .paths = &paths });
        defer changes.deinit();
        const expected = try pair.repo.run(io, &.{ "diff-tree", "--name-status", "-r", pair.old_text, pair.new_text, "--", spec });
        defer gpa.free(expected);
        var out: std.Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        for (changes.items) |change| try out.writer.print("{c}\t{s}\n", .{ change.letter(), change.path() });
        std.testing.expectEqualStrings(expected, out.written()) catch |err| {
            std.debug.print("-- {s}\n", .{spec});
            return err;
        };
        // The history of the paths takes the commit for the same reason.
        const same = try simplify.sameWithin(gpa, io, &pair.db, pair.old, pair.new, .{ .paths = &paths, .max_depth = object.max_tree_depth });
        try expect.equal(expected.len == 0, same);
    }
}

test "numstat agrees with git, including the binary marker" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var pair = try buildPair(setupMixed, gpa, io);
    defer pair.deinit(gpa, io);

    var changes = try diff.tree(gpa, io, &pair.db, .{ .old = pair.old, .new = pair.new }, .{});
    defer changes.deinit();
    const counts = try diff.numstat(gpa, io, .{ .db = &pair.db, .changes = changes.items }, .{});
    defer gpa.free(counts);

    const expected = try pair.repo.run(io, &.{ "diff-tree", "--numstat", "-r", pair.old_text, pair.new_text });
    defer gpa.free(expected);

    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    for (changes.items, counts) |change, count| {
        if (count.binary) {
            try out.writer.print("-\t-\t{s}\n", .{change.path()});
        } else {
            try out.writer.print("{d}\t{d}\t{s}\n", .{ count.plus, count.minus, change.path() });
        }
    }
    try std.testing.expectEqualStrings(expected, out.written());
}

fn setupDrivers(io: Io, repo: *testgit.Repo) anyerror!void {
    try repo.writeFile(io, "text.txt", "a\nb\n");
    try repo.writeFile(io, "zero.bin", "x\x00y\n");
    try repo.exec(io, &.{ "add", "-A" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "one" });
    try repo.writeFile(io, "text.txt", "a\nc\nd\n");
    try repo.writeFile(io, "zero.bin", "x\x00z\n");
    try repo.writeFile(io, "added.txt", "new\n");
    try repo.exec(io, &.{ "add", "-A" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "two" });
}

test "numstat decides binary as git's --numstat: a driver's binary, -diff and core.bigFileThreshold, never a textconv" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var pair = try buildPair(setupDrivers, gpa, io);
    defer pair.deinit(gpa, io);
    const attributes = @import("../patterns.zig").attributes;
    const config_mod = @import("../config/config.zig");
    var changes = try diff.tree(gpa, io, &pair.db, .{ .old = pair.old, .new = pair.new }, .{});
    defer changes.deinit();

    const Case = struct { attrs: []const u8, config: []const []const u8 };
    // The textconv keeps one line of anything: git's patch is empty under
    // it, its numstat counts the bytes.
    const up = "text.txt diff=up\nzero.bin diff=up\n";
    const cases = [_]Case{
        .{ .attrs = "", .config = &.{} },
        .{ .attrs = up, .config = &.{"diff.up.textconv=sed -n 1p"} },
        .{ .attrs = up, .config = &.{ "diff.up.textconv=sed -n 1p", "diff.up.binary=true" } },
        .{ .attrs = up, .config = &.{"diff.up.binary=false"} },
        .{ .attrs = up, .config = &.{"diff.up.binary=auto"} },
        .{ .attrs = "text.txt -diff\n", .config = &.{} },
        .{ .attrs = "zero.bin diff\n", .config = &.{} },
        .{ .attrs = "", .config = &.{"core.bigFileThreshold=4"} },
        .{ .attrs = up, .config = &.{ "core.bigFileThreshold=4", "diff.up.binary=false" } },
        .{ .attrs = "", .config = &.{"diff.default.binary=true"} },
    };
    for (cases, 0..) |case, n| {
        try pair.repo.writeFile(io, ".gitattributes", case.attrs);
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(gpa);
        var args: std.ArrayList([]const u8) = .empty;
        defer args.deinit(gpa);
        for (case.config) |setting| {
            const eq = std.mem.findScalar(u8, setting, '=').?;
            const dot = std.mem.findScalarLast(u8, setting[0..eq], '.').?;
            const first = std.mem.findScalar(u8, setting, '.').?;
            if (first == dot) {
                try text.print(gpa, "[{s}]\n\t{s} = {s}\n", .{ setting[0..dot], setting[dot + 1 .. eq], setting[eq + 1 ..] });
            } else {
                try text.print(gpa, "[{s} \"{s}\"]\n\t{s} = {s}\n", .{ setting[0..first], setting[first + 1 .. dot], setting[dot + 1 .. eq], setting[eq + 1 ..] });
            }
            try args.appendSlice(gpa, &.{ "-c", setting });
        }
        var config = try config_mod.Config.parseText(gpa, text.items, .local);
        defer config.deinit();
        var attrs = try attributes.Attrs.init(gpa, .{});
        defer attrs.deinit();
        const drivers: driver.Drivers = .{ .attrs = &attrs, .work_dir = .of(pair.repo.dir), .config = &config };
        const counts = try diff.numstat(gpa, io, .{ .db = &pair.db, .changes = changes.items, .drivers = drivers }, .{});
        defer gpa.free(counts);

        var out: std.Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        for (changes.items, counts) |change, count| {
            if (count.binary) {
                try out.writer.print("-\t-\t{s}\n", .{change.path()});
            } else {
                try out.writer.print("{d}\t{d}\t{s}\n", .{ count.plus, count.minus, change.path() });
            }
        }
        try args.appendSlice(gpa, &.{ "diff", "--numstat", pair.old_text, pair.new_text });
        const expected = try pair.repo.run(io, args.items);
        defer gpa.free(expected);
        std.testing.expectEqualStrings(expected, out.written()) catch |err| {
            std.debug.print("case {d}\n", .{n});
            return err;
        };
    }
}

test "an object's bytes go back to the object database's allocator, whatever the caller's is" {
    // numstat and unified read each blob through the odb, which allocates
    // it on its own allocator; they freed it on the caller's, which leaked
    // it here (an arena frees nothing) and would free it into the wrong
    // allocator anywhere the two differ.
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var pair = try buildPair(setupMixed, gpa, io);
    defer pair.deinit(gpa, io);
    var changes = try diff.tree(gpa, io, &pair.db, .{ .old = pair.old, .new = pair.new }, .{});
    defer changes.deinit();

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const other = arena.allocator();
    _ = try diff.numstat(other, io, .{ .db = &pair.db, .changes = changes.items }, .{});
    for (changes.items) |change| {
        var out: std.Io.Writer.Allocating = .init(other);
        try diff.unified(other, io, &out.writer, .{ .db = &pair.db, .changes = &.{change} }, .{});
    }
}

test "the unified patch is byte for byte what git prints" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var pair = try buildPair(setupMixed, gpa, io);
    defer pair.deinit(gpa, io);

    var changes = try diff.tree(gpa, io, &pair.db, .{ .old = pair.old, .new = pair.new }, .{});
    defer changes.deinit();

    for (changes.items) |change| {
        var out: std.Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        try diff.unified(gpa, io, &out.writer, .{ .db = &pair.db, .changes = &.{change} }, .{});

        const expected = try pair.repo.run(io, &.{
            "diff",         "--no-color",  "-U3",
            "--no-renames", pair.old_text, pair.new_text,
            "--",           change.path(),
        });
        defer gpa.free(expected);
        try std.testing.expectEqualStrings(expected, out.written());
    }
}

fn setupGitlink(io: Io, repo: *testgit.Repo) anyerror!void {
    try repo.exec(io, &.{ "update-index", "--add", "--cacheinfo", "160000," ++ @as([40]u8, @splat('1')) ++ ",vendor/lib" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "one" });
    try repo.exec(io, &.{ "update-index", "--cacheinfo", "160000," ++ @as([40]u8, @splat('2')) ++ ",vendor/lib" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "two" });
}

test "gitlink counts and patch text agree with git" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var pair = try buildPair(setupGitlink, gpa, io);
    defer pair.deinit(gpa, io);
    var changes = try diff.tree(gpa, io, &pair.db, .{ .old = pair.old, .new = pair.new }, .{});
    defer changes.deinit();
    try expect.equal(@as(usize, 1), changes.items.len);

    const counts = try diff.numstat(gpa, io, .{ .db = &pair.db, .changes = changes.items }, .{});
    defer gpa.free(counts);
    try expect.equal(@as(u32, 1), counts[0].plus);
    try expect.equal(@as(u32, 1), counts[0].minus);

    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try diff.unified(gpa, io, &out.writer, .{ .db = &pair.db, .changes = &.{changes.items[0]} }, .{});
    const expected = try pair.repo.run(io, &.{ "diff", "--no-color", "-U3", pair.old_text, pair.new_text, "--", "vendor/lib" });
    defer gpa.free(expected);
    try std.testing.expectEqualStrings(expected, out.written());
}

fn setupSource(io: Io, repo: *testgit.Repo) anyerror!void {
    const before =
        "const std = @import(\"std\");\n" ++
        "\n" ++
        "pub fn first(a: u32) u32 {\n" ++
        "    var total: u32 = 0;\n" ++
        "    total += a;\n" ++
        "    total += 1;\n" ++
        "    total += 2;\n" ++
        "    return total;\n" ++
        "}\n" ++
        "\n" ++
        "pub fn second(b: u32) u32 {\n" ++
        "    var total: u32 = 0;\n" ++
        "    total += b;\n" ++
        "    total += 3;\n" ++
        "    total += 4;\n" ++
        "    return total;\n" ++
        "}\n";
    try repo.writeFile(io, "src/main.zig", before);
    try repo.exec(io, &.{ "add", "-A" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "one" });

    const after =
        "const std = @import(\"std\");\n" ++
        "\n" ++
        "pub fn first(a: u32) u32 {\n" ++
        "    var total: u32 = 0;\n" ++
        "    total += a;\n" ++
        "    total += 11;\n" ++
        "    total += 2;\n" ++
        "    return total;\n" ++
        "}\n" ++
        "\n" ++
        "pub fn second(b: u32) u32 {\n" ++
        "    var total: u32 = 100;\n" ++
        "    total += b;\n" ++
        "    total += 3;\n" ++
        "    total += 44;\n" ++
        "    return total;\n" ++
        "}\n";
    try repo.writeFile(io, "src/main.zig", after);
    try repo.exec(io, &.{ "add", "-A" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "two" });
}

test "the hunk header carries the enclosing line git puts there" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var pair = try buildPair(setupSource, gpa, io);
    defer pair.deinit(gpa, io);

    var changes = try diff.tree(gpa, io, &pair.db, .{ .old = pair.old, .new = pair.new }, .{});
    defer changes.deinit();
    try expect.equal(@as(usize, 1), changes.items.len);

    for ([_]u32{ 0, 1, 3, 5 }) |context| {
        var out: std.Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        try diff.unified(gpa, io, &out.writer, .{ .db = &pair.db, .changes = &.{changes.items[0]} }, .{ .context = context });

        var arg_buf: [8]u8 = undefined;
        const context_arg = try std.mem.print(&arg_buf, "-U{d}", .{context});
        const expected = try pair.repo.run(io, &.{
            "diff",         "--no-color",  context_arg,
            "--no-renames", pair.old_text, pair.new_text,
        });
        defer gpa.free(expected);
        try std.testing.expectEqualStrings(expected, out.written());
    }
}

fn setupRename(io: Io, repo: *testgit.Repo) anyerror!void {
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(repo.gpa);
    for (0..60) |i| try body.print(repo.gpa, "line {d} of a file with real content\n", .{i});
    try repo.writeFile(io, "before.txt", body.items);
    try repo.writeFile(io, "exact.txt", "moved without a change\n");
    try repo.exec(io, &.{ "add", "-A" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "one" });

    try repo.dir.deleteFile(io, "before.txt");
    try body.appendSlice(repo.gpa, "one more line\n");
    try repo.writeFile(io, "after.txt", body.items);
    try repo.dir.deleteFile(io, "exact.txt");
    try repo.writeFile(io, "elsewhere.txt", "moved without a change\n");
    try repo.exec(io, &.{ "add", "-A" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "two" });
}

test "rename detection finds what git -M finds" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var pair = try buildPair(setupRename, gpa, io);
    defer pair.deinit(gpa, io);

    // Without detection, the same thing git shows without -M.
    var plain = try diff.tree(gpa, io, &pair.db, .{ .old = pair.old, .new = pair.new }, .{});
    defer plain.deinit();
    const plain_expected = try pair.repo.run(io, &.{
        "diff-tree", "--name-status", "-r", "--no-renames", pair.old_text, pair.new_text,
    });
    defer gpa.free(plain_expected);
    var plain_out: std.Io.Writer.Allocating = .init(gpa);
    defer plain_out.deinit();
    for (plain.items) |change| {
        try plain_out.writer.print("{c}\t{s}\n", .{ change.letter(), change.path() });
    }
    try std.testing.expectEqualStrings(plain_expected, plain_out.written());

    // With detection, both moves are renames and git agrees which is which.
    var renamed = try diff.tree(gpa, io, &pair.db, .{ .old = pair.old, .new = pair.new }, .{ .renames = .{} });
    defer renamed.deinit();
    try expect.equal(@as(usize, 2), renamed.items.len);
    for (renamed.items) |change| {
        try expect.equal(diff.Status.renamed, change.status);
        try std.testing.expect(change.similarity >= 50);
    }
    // A limit of any size is one.
    for ([_]usize{ 0, 1, std.math.maxInt(usize) }) |limit| {
        var limited = try diff.tree(gpa, io, &pair.db, .{ .old = pair.old, .new = pair.new }, .{ .renames = .{ .limit = limit } });
        defer limited.deinit();
        try expect.equal(renamed.items.len, limited.items.len);
        for (renamed.items, limited.items) |want, got| {
            try expect.equal(want.status, got.status);
            try std.testing.expectEqualStrings(want.path(), got.path());
        }
    }
    const exact = renamed.find("elsewhere.txt").?;
    try expect.equal(@as(u8, 100), exact.similarity);
    try std.testing.expectEqualStrings("exact.txt", exact.old.?.path);
    const inexact = renamed.find("after.txt").?;
    try std.testing.expectEqualStrings("before.txt", inexact.old.?.path);

    const expected = try pair.repo.run(io, &.{
        "diff-tree", "--name-status", "-r", "-M", pair.old_text, pair.new_text,
    });
    defer gpa.free(expected);
    // git prints `R<score>`; the score is the similarity this computed.
    try std.testing.expect(std.mem.find(u8, expected, "before.txt\tafter.txt") != null);
    try std.testing.expect(std.mem.find(u8, expected, "exact.txt\telsewhere.txt") != null);
}

/// The files of `changes` as `git diff-tree --name-status` writes them, the
/// caller's to free.
fn nameStatus(gpa: std.mem.Allocator, changes: []const diff.Change) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    for (changes) |change| switch (change.status) {
        .copied, .renamed => try out.writer.print("{c}{d:0>3}\t{s}\t{s}\n", .{ change.letter(), change.similarity, change.old.?.path, change.new.?.path }),
        else => try out.writer.print("{c}\t{s}\n", .{ change.letter(), change.path() }),
    };
    return out.toOwnedSlice();
}

fn setupUnlikeSizes(io: Io, repo: *testgit.Repo) anyerror!void {
    try repo.writeFile(io, "large.bin", shakedown.corpus.repeat("a line of the large file\n", 4096));
    try repo.exec(io, &.{ "add", "-A" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "one" });
    try repo.dir.deleteFile(io, "large.bin");
    try repo.writeFile(io, "small.txt", "a line of the large file\n");
    try repo.exec(io, &.{ "add", "-A" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "two" });
}

test "files whose sizes rule out a rename are not read to look for one" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var pair = try buildPair(setupUnlikeSizes, gpa, io);
    defer pair.deinit(gpa, io);
    // Reading the large file is refused, so a diff that does fails.
    var db = try odb_mod.Odb.open(gpa, io, pair.git_dir, .sha1, .{ .max_object_bytes = .fromRaw(16 << 10) });
    defer db.deinit(io);
    var changes = try diff.tree(gpa, io, &db, .{ .old = pair.old, .new = pair.new }, .{ .renames = .{ .detect_copies = true } });
    defer changes.deinit();
    const ours = try nameStatus(gpa, changes.items);
    defer gpa.free(ours);
    const theirs = try pair.repo.run(io, &.{ "diff-tree", "--name-status", "-r", "-C", pair.old_text, pair.new_text });
    defer gpa.free(theirs);
    try std.testing.expectEqualStrings(theirs, ours);
}

/// The most bytes held to find `files` renames, each of a file of `size`
/// bytes given another name and a last line of its own.
fn peakOfRenames(gpa: std.mem.Allocator, io: Io, files: usize, size: usize) !usize {
    var repo = try testgit.Repo.init(gpa, io, &.{});
    defer repo.deinit();
    const text = try gpa.alloc(u8, size);
    defer gpa.free(text);
    for ([_][]const u8{ "from", "to" }, [_]u8{ '-', '+' }) |dir, last| {
        for (0..files) |i| {
            const line_len = 64;
            for (text, 0..) |*b, at| b.* = if (at % line_len == line_len - 1) '\n' else 'a' + @as(u8, @intCast(i));
            text[size - 2] = last;
            var path: [32]u8 = undefined;
            try repo.writeFile(io, try std.mem.print(&path, "{s}{d}.txt", .{ dir, i }), text);
        }
        try repo.exec(io, &.{ "add", "-A" });
        try repo.exec(io, &.{ "commit", "-q", "-m", dir });
        if (last == '+') break;
        for (0..files) |i| {
            var path: [32]u8 = undefined;
            try repo.dir.deleteFile(io, try std.mem.print(&path, "from{d}.txt", .{i}));
        }
    }
    const old_text = try repo.line(io, &.{ "rev-parse", "HEAD~1^{tree}" });
    defer gpa.free(old_text);
    const new_text = try repo.line(io, &.{ "rev-parse", "HEAD^{tree}" });
    defer gpa.free(new_text);

    var counting: shakedown.alloc.Counting = .init(gpa);
    const counted = counting.allocator();
    var git_dir = try repo.gitDir(io);
    defer git_dir.close(io);
    var db = try odb_mod.Odb.open(counted, io, git_dir, .sha1, .{});
    defer db.deinit(io);
    const before = counting.live_bytes;
    counting.resetPeak();
    var changes = try diff.tree(counted, io, &db, .{ .old = try Oid.parse(.sha1, old_text), .new = try Oid.parse(.sha1, new_text) }, .{ .renames = .{} });
    defer changes.deinit();
    try expect.equal(files, changes.items.len);
    for (changes.items) |change| try expect.equal(diff.Status.renamed, change.status);
    return counting.peak_bytes - before;
}

test "a search for renames holds a file no longer than it takes to count it" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    const size = 256 << 10;
    const few = try peakOfRenames(gpa, io, 3, size);
    const many = try peakOfRenames(gpa, io, 15, size);
    // Twenty-four more files are read, and there is room for one.
    if (many > few + size) {
        std.debug.print("3 renames: {d} bytes at most, 15 renames: {d}\n", .{ few, many });
        return error.TestUnexpectedResult;
    }
}

fn setupManyUnchanged(io: Io, repo: *testgit.Repo) anyerror!void {
    const body = "one\ntwo\nthree\nfour\nfive\nsix\nseven\neight\n";
    for (0..60) |i| {
        var path: [32]u8 = undefined;
        var text: [32]u8 = undefined;
        try repo.writeFile(io, try std.mem.print(&path, "kept/{d}.txt", .{i}), try std.mem.print(&text, "unchanged {d}\n", .{i}));
    }
    try repo.writeFile(io, "kept/body.txt", "nine\nten\neleven\ntwelve\nthirteen\nfourteen\n");
    try repo.writeFile(io, "before.txt", body);
    try repo.exec(io, &.{ "add", "-A" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "one" });
    try repo.dir.deleteFile(io, "before.txt");
    try repo.writeFile(io, "after.txt", body ++ "and one more\n");
    // A copy of an unchanged file, edited.
    try repo.writeFile(io, "copy.txt", "nine\nten\neleven\ntwelve\nthirteen\nfifteen\n");
    for (0..4) |i| {
        var path: [32]u8 = undefined;
        var text: [32]u8 = undefined;
        try repo.writeFile(io, try std.mem.print(&path, "new/{d}.txt", .{i}), try std.mem.print(&text, "another {d}\n", .{i}));
    }
    try repo.exec(io, &.{ "add", "-A" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "two" });
}

test "past the limit with every unchanged file, copies and renames are looked for among the changed ones, as git does" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var pair = try buildPair(setupManyUnchanged, gpa, io);
    defer pair.deinit(gpa, io);
    // All of them within the limit, the changed alone, and neither.
    for ([_][]const u8{ "-l1000", "-l10", "-l2" }, [_]usize{ 1000, 10, 2 }) |flag, limit| {
        var changes = try diff.tree(gpa, io, &pair.db, .{ .old = pair.old, .new = pair.new }, .{ .renames = .{ .detect_copies = true, .find_copies_harder = true, .limit = limit } });
        defer changes.deinit();
        const ours = try nameStatus(gpa, changes.items);
        defer gpa.free(ours);
        const theirs = try pair.repo.run(io, &.{ "diff-tree", "--name-status", "-r", "-C", "--find-copies-harder", flag, pair.old_text, pair.new_text });
        defer gpa.free(theirs);
        try std.testing.expectEqualStrings(theirs, ours);
    }
}

test "a diff against the empty tree is every file added" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var pair = try buildPair(setupMixed, gpa, io);
    defer pair.deinit(gpa, io);

    var changes = try diff.tree(gpa, io, &pair.db, .{ .old = null, .new = pair.new }, .{});
    defer changes.deinit();
    for (changes.items) |change| {
        try expect.equal(diff.Status.added, change.status);
    }
    const expected = try pair.repo.run(io, &.{ "ls-tree", "-r", "--name-only", pair.new_text });
    defer gpa.free(expected);
    var count: usize = 0;
    var lines = std.mem.splitScalar(u8, expected, '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        try std.testing.expect(changes.find(line) != null);
        count += 1;
    }
    try expect.equal(count, changes.items.len);
}

const frob_before =
    "#include <stdio.h>\n" ++
    "\n" ++
    "// Frobs foo heartily\n" ++
    "int frobnitz(int foo)\n" ++
    "{\n" ++
    "    int i;\n" ++
    "    for(i = 0; i < 10; i++)\n" ++
    "    {\n" ++
    "        printf(\"Your answer is: \");\n" ++
    "        printf(\"%d\\n\", foo);\n" ++
    "    }\n" ++
    "}\n" ++
    "\n" ++
    "int fact(int n)\n" ++
    "{\n" ++
    "    if(n > 1)\n" ++
    "    {\n" ++
    "        return fact(n-1) * n;\n" ++
    "    }\n" ++
    "    return 1;\n" ++
    "}\n" ++
    "\n" ++
    "int main(int argc, char **argv)\n" ++
    "{\n" ++
    "    frobnitz(fact(10));\n" ++
    "}\n";

const frob_after =
    "#include <stdio.h>\n" ++
    "\n" ++
    "int fib(int n)\n" ++
    "{\n" ++
    "    if(n > 2)\n" ++
    "    {\n" ++
    "        return fib(n-1) + fib(n-2);\n" ++
    "    }\n" ++
    "    return 1;\n" ++
    "}\n" ++
    "\n" ++
    "// Frobs foo heartily\n" ++
    "int frobnitz(int foo)\n" ++
    "{\n" ++
    "    int i;\n" ++
    "    for(i = 0; i < 10; i++)\n" ++
    "    {\n" ++
    "        printf(\"%d\\n\", foo);\n" ++
    "    }\n" ++
    "}\n" ++
    "\n" ++
    "int main(int argc, char **argv)\n" ++
    "{\n" ++
    "    frobnitz(fib(10));\n" ++
    "}\n";

/// A small deterministic generator, so a fixture is the same on every run
/// and a failure can be reproduced from its file name.
const Lcg = struct {
    state: u64,

    fn next(l: *Lcg, bound: u64) u64 {
        l.state = l.state *% 6364136223846793005 +% 1442695040888963407;
        return (l.state >> 33) % bound;
    }
};

/// One line of generated text. Most lines come from a handful, so the files
/// repeat themselves the way source does and the unique lines are few; the
/// rest are unique, which is what patience anchors on.
fn generatedLine(gpa: std.mem.Allocator, l: *Lcg, out: *std.ArrayList(u8)) !void {
    const common = [_][]const u8{ "{\n", "}\n", "\n", "    return x;\n", "    x += 1;\n", "else\n" };
    if (l.next(3) != 0) {
        try out.appendSlice(gpa, common[@intCast(l.next(common.len))]);
    } else {
        try out.print(gpa, "unique line {d}\n", .{l.next(1_000_000)});
    }
}

fn setupAlgorithms(io: Io, repo: *testgit.Repo) anyerror!void {
    const gpa = repo.gpa;
    try repo.writeFile(io, "frob.c", frob_before);
    var before: [24]std.ArrayList(u8) = @splat(.empty);
    defer for (&before) |*b| b.deinit(gpa);
    for (&before, 0..) |*text, i| {
        var l: Lcg = .{ .state = i + 1 };
        const lines = 10 + l.next(70);
        for (0..lines) |_| try generatedLine(gpa, &l, text);
        var name: [32]u8 = undefined;
        try repo.writeFile(io, try std.mem.print(&name, "gen{d:0>2}.txt", .{i}), text.items);
    }
    try repo.exec(io, &.{ "add", "-A" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "one" });

    try repo.writeFile(io, "frob.c", frob_after);
    for (&before, 0..) |*text, i| {
        var l: Lcg = .{ .state = 1000 + i };
        var after: std.ArrayList(u8) = .empty;
        defer after.deinit(gpa);
        var lines = std.mem.splitScalar(u8, text.items, '\n');
        while (lines.next()) |line| {
            if (lines.peek() == null and line.len == 0) break;
            switch (l.next(10)) {
                // Dropped.
                0 => {},
                // Replaced.
                1 => try generatedLine(gpa, &l, &after),
                // Something inserted before it.
                2 => {
                    try generatedLine(gpa, &l, &after);
                    try after.print(gpa, "{s}\n", .{line});
                },
                else => try after.print(gpa, "{s}\n", .{line}),
            }
        }
        var name: [32]u8 = undefined;
        try repo.writeFile(io, try std.mem.print(&name, "gen{d:0>2}.txt", .{i}), after.items);
    }
    try repo.exec(io, &.{ "add", "-A" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "two" });
}

/// Every change's patch under `options`, against what git prints with
/// `flags` for the same two trees.
fn expectPatches(pair: *Pair, io: Io, options: diff.Options, flags: []const []const u8) !void {
    const gpa = std.testing.allocator;
    var changes = try diff.tree(gpa, io, &pair.db, .{ .old = pair.old, .new = pair.new }, .{});
    defer changes.deinit();
    try std.testing.expect(changes.items.len > 20);

    for (changes.items) |change| {
        var out: std.Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        try diff.unified(gpa, io, &out.writer, .{ .db = &pair.db, .changes = &.{change} }, options);

        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(gpa);
        try argv.appendSlice(gpa, &.{ "diff", "--no-color", "-U3", "--no-renames" });
        try argv.appendSlice(gpa, flags);
        try argv.appendSlice(gpa, &.{ pair.old_text, pair.new_text, "--", change.path() });
        const expected = try pair.repo.run(io, argv.items);
        defer gpa.free(expected);
        std.testing.expectEqualStrings(expected, out.written()) catch |err| {
            std.debug.print("differs at {s}\n", .{change.path()});
            return err;
        };
    }
}

/// The hunks of `git diff -U0` as the changes they stand for.
fn parseZeroContextHunks(gpa: std.mem.Allocator, text: []const u8) ![]parallax.Change {
    var out: std.ArrayList(parallax.Change) = .empty;
    errdefer out.deinit(gpa);
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, "@@ -")) continue;
        const close = std.mem.findPos(u8, line, 4, " @@") orelse return error.BadHunk;
        const ranges = line[4..close];
        const plus = std.mem.find(u8, ranges, " +") orelse return error.BadHunk;
        const old = try parseRange(ranges[0..plus]);
        const new = try parseRange(ranges[plus + 2 ..]);
        try out.append(gpa, .{
            .old_start = if (old.count == 0) old.start else old.start - 1,
            .old_len = old.count,
            .new_start = if (new.count == 0) new.start else new.start - 1,
            .new_len = new.count,
        });
    }
    return out.toOwnedSlice(gpa);
}

fn parseRange(text: []const u8) !struct { start: u32, count: u32 } {
    if (std.mem.findScalar(u8, text, ',')) |comma| {
        return .{
            .start = try std.fmt.parseInt(u32, text[0..comma], 10),
            .count = try std.fmt.parseInt(u32, text[comma + 1 ..], 10),
        };
    }
    return .{ .start = try std.fmt.parseInt(u32, text, 10), .count = 1 };
}

test "the histogram, patience and minimal diffs land on the lines git's do, over a random corpus" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var repo = try testgit.Repo.init(gpa, io, &.{});
    defer repo.deinit();

    try expectCorpusLikeGit(gpa, io, &repo, "--diff-algorithm=histogram", .{ .algorithm = .histogram }, 0x68697374, corpus_cases);
    try expectCorpusLikeGit(gpa, io, &repo, "--diff-algorithm=patience", .{ .algorithm = .patience }, 0x70617469, corpus_cases);
    try expectCorpusLikeGit(gpa, io, &repo, "--minimal", .{ .minimal = true }, 0x6d696e69, corpus_cases);
}

const corpus_cases = testgit.corpusCases(40);

/// Random pairs of texts diffed by `git diff <flag>` and by `options`, the
/// hunks compared.
fn expectCorpusLikeGit(
    gpa: std.mem.Allocator,
    io: std.Io,
    repo: *testgit.Repo,
    flag: []const u8,
    options: parallax.Options,
    seed: u64,
    cases: usize,
) !void {
    // Few distinct lines, so that every choice the algorithm makes --
    // which run anchors, which occurrence comes first, when a region goes
    // to Myers and when a slid run is diffed again -- is exercised.
    var prng = std.Random.DefaultPrng.init(seed);
    const rng = prng.random();
    var old: std.ArrayList(u8) = .empty;
    defer old.deinit(gpa);
    var new: std.ArrayList(u8) = .empty;
    defer new.deinit(gpa);
    for (0..cases) |case| {
        const alphabet: u8 = 2 + rng.uintLessThan(u8, 6);
        old.clearRetainingCapacity();
        for (0..rng.uintLessThan(usize, 40)) |_| {
            try old.append(gpa, 'a' + rng.uintLessThan(u8, alphabet));
            if (rng.uintLessThan(u8, 5) == 0) try old.append(gpa, ' ');
            try old.append(gpa, '\n');
        }
        new.clearRetainingCapacity();
        var lines = std.mem.splitScalar(u8, old.items, '\n');
        while (lines.next()) |line| {
            if (line.len == 0) continue;
            switch (rng.uintLessThan(u8, 10)) {
                0 => {},
                1 => try new.appendSlice(gpa, &.{ 'a' + rng.uintLessThan(u8, alphabet), '\n' }),
                else => {},
            }
            if (rng.uintLessThan(u8, 10) != 0) {
                try new.appendSlice(gpa, line);
                try new.append(gpa, '\n');
            }
        }
        try repo.writeFile(io, "old", old.items);
        try repo.writeFile(io, "new", new.items);
        // `diff --no-index` exits 1 when the files differ; the output is
        // what is compared.
        const output = try repo.answer(io, &.{ "diff", "--no-index", flag, "-U0", "old", "new" }, "", &.{ 0, 1 });
        defer gpa.free(output);
        const expected = try parseZeroContextHunks(gpa, output);
        defer gpa.free(expected);

        var got = try parallax.diffLines(gpa, old.items, new.items, options);
        defer got.deinit();
        expect.equalSlices(parallax.Change, expected, got.diff.changes) catch |err| {
            std.debug.print("{s}, case {d}\n", .{ flag, case });
            return err;
        };
    }
}

test "the patience patch is byte for byte what git diff --patience prints" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var pair = try buildPair(setupAlgorithms, gpa, io);
    defer pair.deinit(gpa, io);
    try expectPatches(&pair, io, .{ .algorithm = .patience }, &.{"--patience"});

    // The fixtures are ones where the choice shows: on some of them the
    // patience patch is not the Myers patch.
    var changes = try diff.tree(gpa, io, &pair.db, .{ .old = pair.old, .new = pair.new }, .{});
    defer changes.deinit();
    var differing: usize = 0;
    for (changes.items) |change| {
        var mine: std.Io.Writer.Allocating = .init(gpa);
        defer mine.deinit();
        try diff.unified(gpa, io, &mine.writer, .{ .db = &pair.db, .changes = &.{change} }, .{ .algorithm = .patience });
        var plain: std.Io.Writer.Allocating = .init(gpa);
        defer plain.deinit();
        try diff.unified(gpa, io, &plain.writer, .{ .db = &pair.db, .changes = &.{change} }, .{});
        if (!std.mem.eql(u8, mine.written(), plain.written())) differing += 1;
    }
    try std.testing.expect(differing >= 5);
}

test "plain myers is unchanged beside patience, on the same fixtures" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var pair = try buildPair(setupAlgorithms, gpa, io);
    defer pair.deinit(gpa, io);
    try expectPatches(&pair, io, .{}, &.{"--diff-algorithm=myers"});
}

test "a minimal patch is what git diff --minimal prints" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var pair = try buildPair(setupAlgorithms, gpa, io);
    defer pair.deinit(gpa, io);
    try expectPatches(&pair, io, .{ .minimal = true }, &.{"--minimal"});
}

test "an anchored patience patch is what git diff --anchored prints" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var pair = try buildPair(setupAlgorithms, gpa, io);
    defer pair.deinit(gpa, io);
    try expectPatches(
        &pair,
        io,
        .{ .algorithm = .patience, .anchors = &.{ "    return", "int main" } },
        &.{ "--anchored=    return", "--anchored=int main" },
    );
}

fn setupDriverAlgorithm(io: Io, repo: *testgit.Repo) anyerror!void {
    // Texts Myers, patience and histogram each cut their own way.
    const before = "int f(){\n  x;\n}\n\nint g(){\n  y;\n}\n\nA\nA\nB\nC\nA\nB\nB\nA\n";
    const after = "int g(){\n  y;\n}\n\nint h(){\n  x;\n  z;\n}\n\nint f(){\n  x;\n}\n\nC\nB\nA\nB\nA\nC\n";
    const names = [_][]const u8{ "a.txt", "b.json", "c.hist", "d.odd", "e.plain" };
    try repo.writeFile(io, ".gitattributes", "*.json diff=json\n*.hist diff=hist\n*.odd diff=odd\n*.plain diff\n");
    for (names) |name| try repo.writeFile(io, name, before);
    try repo.exec(io, &.{ "add", "-A" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "one" });
    for (names) |name| try repo.writeFile(io, name, after);
    try repo.exec(io, &.{ "commit", "-q", "-am", "two" });
}

test "a file is diffed with its driver's algorithm, unless one was asked for, as git diff does" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    const config_mod = @import("../config/config.zig");
    const attributes = @import("../patterns.zig").attributes;
    var pair = try buildPair(setupDriverAlgorithm, gpa, io);
    defer pair.deinit(gpa, io);
    try pair.repo.setConfig(io, "diff.json.algorithm", "Patience");
    try pair.repo.setConfig(io, "diff.hist.algorithm", "histogram");
    try pair.repo.setConfig(io, "diff.odd.algorithm", "no such algorithm");
    try pair.repo.setConfig(io, "diff.default.algorithm", "patience");
    var config = try config_mod.Config.parseText(gpa, "[diff \"json\"]\n\talgorithm = Patience\n[diff \"hist\"]\n\talgorithm = histogram\n" ++
        "[diff \"odd\"]\n\talgorithm = no such algorithm\n[diff \"default\"]\n\talgorithm = patience\n", .local);
    defer config.deinit();
    var attrs = try attributes.Attrs.init(gpa, .{});
    defer attrs.deinit();
    const drivers: driver.Drivers = .{ .attrs = &attrs, .work_dir = .of(pair.repo.dir), .config = &config };
    var changes = try diff.tree(gpa, io, &pair.db, .{ .old = pair.old, .new = pair.new }, .{});
    defer changes.deinit();
    try expect.equal(@as(usize, 5), changes.items.len);

    const Case = struct { flag: []const u8, options: diff.Options };
    for ([_]Case{
        .{ .flag = "--no-color", .options = .{} },
        .{ .flag = "--diff-algorithm=myers", .options = .{ .driver_algorithm = false } },
        .{ .flag = "--histogram", .options = .{ .algorithm = .histogram, .driver_algorithm = false } },
    }) |case| for (changes.items) |change| {
        var out: std.Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        try diff.unified(gpa, io, &out.writer, .{ .db = &pair.db, .changes = &.{change}, .drivers = drivers }, case.options);
        const counts = try diff.numstat(gpa, io, .{ .db = &pair.db, .changes = &.{change}, .drivers = drivers }, case.options);
        defer gpa.free(counts);
        // Each path by itself: git goes on with a driver's algorithm for
        // the files after it.
        const expected = try pair.repo.run(io, &.{ "diff", case.flag, pair.old_text, pair.new_text, "--", change.path() });
        defer gpa.free(expected);
        std.testing.expectEqualStrings(expected, out.written()) catch |err| {
            std.debug.print("git diff {s} -- {s}\n", .{ case.flag, change.path() });
            return err;
        };
        const counted = try pair.repo.run(io, &.{ "diff", "--numstat", case.flag, pair.old_text, pair.new_text, "--", change.path() });
        defer gpa.free(counted);
        try out.writer.print("{d}\t{d}\t{s}\n", .{ counts[0].plus, counts[0].minus, change.path() });
        try std.testing.expectEqualStrings(counted, out.written()[expected.len..]);
    };
}

test "diff.algorithm picks the algorithm git picks when none is asked for" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var pair = try buildPair(setupAlgorithms, gpa, io);
    defer pair.deinit(gpa, io);

    const config_mod = @import("../config/config.zig");
    for ([_][]const u8{ "patience", "Minimal", "Myers", "default" }) |value| {
        try pair.repo.setConfig(io, "diff.algorithm", value);
        var git_dir = try pair.repo.gitDir(io);
        defer git_dir.close(io);
        var config = try config_mod.Config.openFile(gpa, io, .{ .dir = .of(git_dir), .sub_path = "config" }, .{ .level = .local });
        defer config.deinit();
        const options = try diff.configured(&config, .{});
        expectPatches(&pair, io, options, &.{}) catch |err| {
            std.debug.print("with diff.algorithm={s}\n", .{value});
            return err;
        };
    }

    var bogus = try config_mod.Config.parseText(gpa, "[diff]\n\talgorithm = sideways\n", .local);
    defer bogus.deinit();
    try expect.failure(error.UnknownDiffAlgorithm, diff.configured(&bogus, .{}));
    var histogram = try config_mod.Config.parseText(gpa, "[diff]\n\talgorithm = HISTOGRAM\n", .local);
    defer histogram.deinit();
    try expect.equal(diff.Algorithm.histogram, (try diff.configured(&histogram, .{})).algorithm);
    var absent = config_mod.Config.initEmpty(gpa);
    defer absent.deinit();
    try expect.equal(diff.Algorithm.histogram, (try diff.configured(&absent, .{ .algorithm = .histogram })).algorithm);
}

test "under a whitespace option a context line is the new side's, \\v and \\f are text, and a heading keeps them, as git diff prints it" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var repo = try testgit.Repo.init(gpa, io, &.{});
    defer repo.deinit();
    const old = "func()\x0b\n1\n2\n3\n4\n5\n\tindented  line\nkeep\na\x0bb\nc\x0cd\nlast\n";
    const new = "func()\x0b\n1\n2\n3\n4\n5\n  indented line\nkeep\nab\ncd\nchanged\n";
    try repo.writeFile(io, "old", old);
    try repo.writeFile(io, "new", new);
    const Case = struct { flag: []const u8, options: diff.Options };
    for ([_]Case{
        .{ .flag = "-w", .options = .{ .ignore_all_whitespace = true } },
        .{ .flag = "-b", .options = .{ .ignore_whitespace_change = true } },
        .{ .flag = "--ignore-space-at-eol", .options = .{ .ignore_trailing_whitespace = true } },
    }) |case| {
        // `diff --no-index` exits 1 when the files differ; the output is
        // what is compared.
        const said = try repo.answer(io, &.{ "diff", "--no-index", "--no-color", case.flag, "old", "new" }, "", &.{ 0, 1 });
        defer gpa.free(said);
        var out: std.Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        try diff.unifiedBody(gpa, std.testing.io, &out.writer, .{ .old = old, .new = new }, case.options);
        std.testing.expectEqualStrings(said[std.mem.find(u8, said, "@@ ").?..], out.written()) catch |err| {
            std.debug.print("git diff {s}\n", .{case.flag});
            return err;
        };
    }
}

fn setupReindented(io: Io, repo: *testgit.Repo) anyerror!void {
    try repo.writeFile(io, "indent.c", "f()\n\tone\nend\n");
    try repo.writeFile(io, "eol.txt", "one\ntwo\n");
    try repo.writeFile(io, "mode.sh", "echo  hi\n");
    try repo.writeFile(io, "moved.txt", "a\nb\nc\nd\ne\nf \n");
    try repo.writeFile(io, "word.txt", "one two\n");
    try repo.exec(io, &.{ "add", "-A" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "one" });
    try repo.writeFile(io, "indent.c", "f()\n    one\nend\n");
    try repo.writeFile(io, "eol.txt", "one  \ntwo\t\n");
    try repo.writeFile(io, "mode.sh", "echo hi\n");
    try repo.exec(io, &.{ "mv", "moved.txt", "there.txt" });
    try repo.writeFile(io, "there.txt", "a\nb\nc\nd\ne\nf\n");
    try repo.writeFile(io, "word.txt", "onetwo\n");
    try repo.writeFile(io, "new.txt", "new\n");
    try repo.writeFile(io, "empty.txt", "");
    try repo.exec(io, &.{ "add", "-A" });
    try repo.exec(io, &.{ "update-index", "--chmod=+x", "mode.sh" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "two" });
}

test "a file changed only in whitespace not looked at is in neither the patch nor the stat, unless its name or mode moved, as in git diff" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var pair = try buildPair(setupReindented, gpa, io);
    defer pair.deinit(gpa, io);
    var changes = try diff.tree(gpa, io, &pair.db, .{ .old = pair.old, .new = pair.new }, .{ .renames = .{} });
    defer changes.deinit();
    const Case = struct { flags: []const []const u8, options: diff.Options };
    for ([_]Case{
        .{ .flags = &.{}, .options = .{} },
        .{ .flags = &.{"-w"}, .options = .{ .ignore_all_whitespace = true } },
        .{ .flags = &.{"-b"}, .options = .{ .ignore_whitespace_change = true } },
        .{ .flags = &.{"--ignore-space-at-eol"}, .options = .{ .ignore_trailing_whitespace = true } },
        .{ .flags = &.{ "-w", "--word-diff" }, .options = .{ .ignore_all_whitespace = true, .word_diff = .plain } },
    }) |case| {
        for ([_][]const u8{ "--patch", "--stat" }) |form| {
            var argv: std.ArrayList([]const u8) = .empty;
            defer argv.deinit(gpa);
            try argv.appendSlice(gpa, &.{ "diff", "--no-color", "-M", form });
            try argv.appendSlice(gpa, case.flags);
            try argv.appendSlice(gpa, &.{ pair.old_text, pair.new_text });
            const expected = try pair.repo.run(io, argv.items);
            defer gpa.free(expected);
            var arena: std.heap.ArenaAllocator = .init(gpa);
            defer arena.deinit();
            const a = arena.allocator();
            var out: std.Io.Writer.Allocating = .init(a);
            if (std.mem.eql(u8, form, "--patch")) {
                try diff.unified(gpa, io, &out.writer, .{ .db = &pair.db, .changes = changes.items }, case.options);
            } else try stat.write(a, &out.writer, try stat.files(a, io, .{ .db = &pair.db, .changes = changes.items }, case.options), .{});
            std.testing.expectEqualStrings(expected, out.written()) catch |err| {
                std.debug.print("git diff {s}", .{form});
                for (case.flags) |flag| std.debug.print(" {s}", .{flag});
                std.debug.print("\n", .{});
                return err;
            };
        }
    }
}

test "diff.context, diff.interHunkContext, diff.indentHeuristic, diff.algorithm and diff.suppressBlankEmpty shape a diff as git diff reads them" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    const config_mod = @import("../config/config.zig");
    var repo = try testgit.Repo.init(gpa, io, &.{});
    defer repo.deinit();
    repo.report_failures = false;

    // Each setting from git's spellings, bad values among them; `null` is a
    // bare name.
    const Setting = struct { key: []const u8, values: []const ?[]const u8 };
    const settings = [_]Setting{
        .{ .key = "diff.context", .values = &.{ "0", "1", "2", "5", "-1", "1k", "x", "", null, "2147483648", " 3" } },
        .{ .key = "diff.interHunkContext", .values = &.{ "0", "1", "3", "7", "-2", "", null, "0x10" } },
        .{ .key = "diff.indentHeuristic", .values = &.{ "true", "false", "off", "0", null, "maybe", "" } },
        .{ .key = "diff.algorithm", .values = &.{ "myers", "patience", "histogram", "minimal", null, "sideways" } },
        .{ .key = "diff.suppressBlankEmpty", .values = &.{ "true", "false", "yes", null, "maybe" } },
        .{ .key = "diff.suppress-blank-empty", .values = &.{ "true", "no", null } },
    };
    var prng: std.Random.DefaultPrng = .init(0x5f17_d1ff);
    const random = prng.random();
    var cases: usize = 0;
    var refused: usize = 0;
    while (cases < 300) : (cases += 1) {
        // Two texts of a few distinct lines, the second edited here and
        // there, so hunks fall at every distance from each other.
        var old: std.ArrayList(u8) = .empty;
        defer old.deinit(gpa);
        var new: std.ArrayList(u8) = .empty;
        defer new.deinit(gpa);
        const pool = [_][]const u8{ "a\n", "b\n", "\n", "\tif (x) {\n", "\t}\n", "c\n" };
        const lines = random.intRangeAtMost(usize, 4, 40);
        for (0..lines) |_| {
            const text = pool[random.uintLessThan(usize, pool.len)];
            try old.appendSlice(gpa, text);
            switch (random.uintLessThan(u8, 8)) {
                0 => {},
                1 => try new.appendSlice(gpa, "new\n"),
                2 => {
                    try new.appendSlice(gpa, text);
                    try new.appendSlice(gpa, "added\n");
                },
                else => try new.appendSlice(gpa, text),
            }
        }
        try repo.writeFile(io, "old", old.items);
        try repo.writeFile(io, "new", new.items);

        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(gpa);
        var config_text: std.ArrayList(u8) = .empty;
        defer config_text.deinit(gpa);
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        try config_text.appendSlice(gpa, "[diff]\n");
        for (0..random.uintAtMost(usize, 4)) |_| {
            const setting = settings[random.uintLessThan(usize, settings.len)];
            const value = setting.values[random.uintLessThan(usize, setting.values.len)];
            const name = setting.key["diff.".len..];
            if (value) |v| {
                try argv.appendSlice(gpa, &.{ "-c", try arena.allocator().print("{s}={s}", .{ setting.key, v }) });
                try config_text.print(gpa, "\t{s} = \"{s}\"\n", .{ name, v });
            } else {
                try argv.appendSlice(gpa, &.{ "-c", setting.key });
                try config_text.print(gpa, "\t{s}\n", .{name});
            }
        }
        try argv.appendSlice(gpa, &.{ "diff", "--no-index", "old", "new" });
        var git = try repo.capture(io, argv.items);
        defer git.deinit(gpa);

        var config = try config_mod.Config.parseText(gpa, config_text.items, .local);
        defer config.deinit();
        const options = diff.configured(&config, .{}) catch |err| {
            if (git.code != 128) {
                std.debug.print("relic refused ({t}) what git took:\n{s}", .{ err, config_text.items });
                return error.TestUnexpectedResult;
            }
            refused += 1;
            continue;
        };
        if (git.code == 128) {
            std.debug.print("git refused what relic took:\n{s}{s}", .{ config_text.items, git.stderr });
            return error.TestUnexpectedResult;
        }
        var out: std.Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        try diff.unifiedBody(gpa, std.testing.io, &out.writer, .{ .old = old.items, .new = new.items }, options);
        const body = if (std.mem.find(u8, git.stdout, "\n@@")) |at| git.stdout[at + 1 ..] else "";
        std.testing.expectEqualStrings(body, out.written()) catch |err| {
            std.debug.print("with\n{s}", .{config_text.items});
            return err;
        };
    }
    // The corpus holds both outcomes.
    try std.testing.expect(refused > 20 and refused < 250);
}

test "diff.renames and diff.renameLimit read as git log reads them: every value, a bad one fatal" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    const config_mod = @import("../config/config.zig");
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    git.report_failures = false;
    const original = "one\ntwo\nthree\nfour\nfive\nsix\nseven\neight\n";
    try git.writeFile(io, "a", "alpha\nbeta\ngamma\ndelta\nepsilon\nzeta\n");
    try git.writeFile(io, "x", original);
    try git.exec(io, &.{ "add", "." });
    try git.exec(io, &.{ "commit", "-qm", "one" });
    try git.exec(io, &.{ "mv", "a", "b" });
    try git.writeFile(io, "x", original ++ "nine\n");
    try git.writeFile(io, "y", original);
    try git.exec(io, &.{ "add", "." });
    try git.exec(io, &.{ "commit", "-qm", "two" });

    // Each case is a list of settings, given in order; `null` is a bare name.
    const Setting = struct { []const u8, ?[]const u8 };
    const cases = [_][]const Setting{
        &.{},
        &.{.{ "diff.renames", "false" }},
        &.{.{ "diff.renames", "copies" }},
        &.{.{ "diff.renames", "COPY" }},
        &.{.{ "diff.renames", null }},
        &.{.{ "diff.renames", "" }},
        &.{.{ "diff.renames", "2" }},
        &.{.{ "diff.renames", "maybe" }},
        &.{ .{ "diff.renames", "maybe" }, .{ "diff.renames", "true" } },
        &.{ .{ "diff.renames", "off" }, .{ "diff.renames", null } },
        &.{.{ "diff.renamelimit", "1k" }},
        &.{.{ "diff.renamelimit", "-3" }},
        &.{.{ "diff.renamelimit", "x" }},
        &.{.{ "diff.renamelimit", null }},
        &.{.{ "diff.renamelimit", "3000000000" }},
        &.{ .{ "diff.renamelimit", "x" }, .{ "diff.renamelimit", "5" } },
    };
    for (cases) |settings| {
        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(gpa);
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(gpa);
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        try text.appendSlice(gpa, "[diff]\n");
        for (settings) |setting| {
            const name = setting[0]["diff.".len..];
            if (setting[1]) |v| {
                try argv.appendSlice(gpa, &.{ "-c", try arena.allocator().print("{s}={s}", .{ setting[0], v }) });
                try text.print(gpa, "\t{s} = \"{s}\"\n", .{ name, v });
            } else {
                try argv.appendSlice(gpa, &.{ "-c", setting[0] });
                try text.print(gpa, "\t{s}\n", .{name});
            }
        }
        try argv.appendSlice(gpa, &.{ "log", "-1", "--format=", "--name-status" });
        var theirs = try git.capture(io, argv.items);
        defer theirs.deinit(gpa);
        var config = try config_mod.Config.parseText(gpa, text.items, .local);
        defer config.deinit();
        errdefer std.debug.print("settings: {s}\ngit: {d} {s}{s}\n", .{ text.items, theirs.code, theirs.stdout, theirs.stderr });
        const ours = diff.RenameSettings.read(&config);
        if (theirs.code != 0) {
            try expect.failure(error.InvalidDiffSetting, ours);
            continue;
        }
        const options = (try ours).options();
        const renamed = std.mem.find(u8, theirs.stdout, "\nR") != null or std.mem.startsWith(u8, theirs.stdout, "R");
        const copied = std.mem.find(u8, theirs.stdout, "C") != null;
        try expect.equal(renamed, options != null);
        try expect.equal(copied, options != null and options.?.detect_copies);
    }
}

fn setupOrdered(io: Io, repo: *testgit.Repo) anyerror!void {
    const paths = [_][]const u8{ "a.txt", "b/c", "dir/sub/y.txt", "dir/x.c", "z.md", "zz/a.txt" };
    for (paths) |path| try repo.writeFile(io, path, "one\n");
    try repo.exec(io, &.{ "add", "-A" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "one" });
    for (paths) |path| try repo.writeFile(io, path, "two\n");
    try repo.exec(io, &.{ "add", "-A" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "two" });
}

test "an order file orders the changes as git diff-tree -O orders them" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var pair = try buildPair(setupOrdered, gpa, io);
    defer pair.deinit(gpa, io);
    const texts = [_][]const u8{
        "*.md\ndir\n",
        "#*.txt\n\ndir/sub\n*.c\n",
        "*\n",
        "b/*\ndir/s*\n",
        "nomatch\n",
        "*.txt\r\nzz\n",
        "a.txt\n*.txt",
        "dir/*.txt\nzz/*\n",
    };
    for (texts) |text| {
        try pair.repo.writeFile(io, "order", text);
        const expected = try pair.repo.run(io, &.{ "diff-tree", "--name-only", "-r", "-Oorder", pair.old_text, pair.new_text });
        defer gpa.free(expected);
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        var changes = try diff.tree(gpa, io, &pair.db, .{ .old = pair.old, .new = pair.new }, .{ .order = try diff.Order.parse(arena.allocator(), text) });
        defer changes.deinit();
        var out: std.Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        for (changes.items) |change| try out.writer.print("{s}\n", .{change.path()});
        std.testing.expectEqualStrings(expected, out.written()) catch |err| {
            std.debug.print("order file: {s}\n", .{text});
            return err;
        };
    }
}

/// `bytes` staged at `path` through the index alone: a name no file on
/// every platform can take (Windows refuses a `"`), in a tree all the same.
/// Git for Windows checks an index path as a Windows file name only under
/// `core.protectNTFS`, so the entry goes in with it off.
fn stageBlob(io: Io, repo: *testgit.Repo, path: []const u8, bytes: []const u8) !void {
    const oid = try repo.runInput(io, &.{ "hash-object", "-w", "--stdin" }, bytes);
    defer repo.gpa.free(oid);
    const info = try std.mem.concat(repo.gpa, u8, &.{ "100644,", std.mem.trimEnd(u8, oid, "\n"), ",", path });
    defer repo.gpa.free(info);
    try repo.exec(io, &.{ "-c", "core.protectNTFS=false", "update-index", "--add", "--cacheinfo", info });
}

fn setupColour(io: Io, repo: *testgit.Repo) anyerror!void {
    try repo.writeFile(io, "a.c", "int f()\n{\n\ta;\n}\nx\n");
    try repo.writeFile(io, "blank", "old\n");
    try repo.writeFile(io, "with space", "one\n");

    try repo.writeFile(io, "ws", "keep\n\tindented\nend\n");
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(repo.gpa);
    for (0..20) |i| try body.print(repo.gpa, "line {d} of a file that moves\n", .{i});
    try repo.writeFile(io, "moved", body.items);
    try repo.exec(io, &.{ "add", "-A" });
    try stageBlob(io, repo, "q\"uote", "one\n");
    try repo.exec(io, &.{ "commit", "-q", "-m", "one" });

    try repo.writeFile(io, "a.c", "int f()\n{\n\tb;  \n    \tc;\n}\ny");
    try repo.writeFile(io, "blank", "old\n\n \n");
    try repo.writeFile(io, "with space", "two\n");

    try repo.writeFile(io, "ws", "keep \n        indented\n\t \tend\n");
    try repo.dir.deleteFile(io, "moved");
    try body.appendSlice(repo.gpa, "and one more\n");
    try repo.writeFile(io, "moved to", body.items);
    try repo.exec(io, &.{ "add", "-A" });
    try repo.exec(io, &.{ "update-index", "--chmod=+x", "moved to" });
    try stageBlob(io, repo, "q\"uote", "two\r\n");
    try repo.exec(io, &.{ "commit", "-q", "-m", "two" });
}

test "a coloured patch is byte for byte what git diff --color=always prints, under its colour and whitespace settings" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var pair = try buildPair(setupColour, gpa, io);
    defer pair.deinit(gpa, io);
    var changes = try diff.tree(gpa, io, &pair.db, .{ .old = pair.old, .new = pair.new }, .{ .renames = .{} });
    defer changes.deinit();

    const config_mod = @import("../config/config.zig");
    const variants = [_][]const u8{
        "",
        "[color \"diff\"]\n\tmeta = blue reverse\n\tfrag = \"100 #00ff00\"\n\tfunc = ul\n\tcontext = dim\n\told = brightred\n\tnew = green bold\n\twhitespace = yellow\n",
        "[diff]\n\twsErrorHighlight = all\n[core]\n\twhitespace = tab-in-indent,cr-at-eol,incomplete-line\n",
        "[diff]\n\twsErrorHighlight = old,context\n[core]\n\twhitespace = indent-with-non-tab,-blank-at-eof\n[diff \"color\"]\n\tplain = cyan\n",
        "[color \"diff\"]\n\twhitespace = normal\n[diff]\n\tsuppressBlankEmpty = true\n",
        "[core]\n\tquotePath = false\n[diff]\n\twsErrorHighlight = none\n",
    };
    for (variants) |text| {
        var config = try config_mod.Config.parseText(gpa, text, .local);
        defer config.deinit();
        const colors = (try diff.Colors.configured(&config, .always)).?;
        const options = try diff.configured(&config, .{ .colors = &colors });
        var args: std.ArrayList([]const u8) = .empty;
        defer args.deinit(gpa);
        var settings: Settings = try .init(gpa, text);
        defer settings.deinit(gpa);
        for (settings.list.items) |s| try args.appendSlice(gpa, &.{ "-c", s });
        try args.appendSlice(gpa, &.{ "diff", "--color=always", "-M", pair.old_text, pair.new_text, "--" });
        for (changes.items) |change| {
            var out: std.Io.Writer.Allocating = .init(gpa);
            defer out.deinit();
            try diff.unified(gpa, io, &out.writer, .{ .db = &pair.db, .changes = &.{change} }, options);
            try args.append(gpa, change.path());
            if (change.status == .renamed) try args.append(gpa, change.old.?.path);
            const expected = try pair.repo.run(io, args.items);
            defer gpa.free(expected);
            args.items.len -= if (change.status == .renamed) 2 else 1;
            std.testing.expectEqualStrings(expected, out.written()) catch |err| {
                std.debug.print("variant {s}, path {s}\n", .{ text, change.path() });
                return err;
            };
        }
    }
}

/// The settings of a configuration text as `-c` arguments: `name=value`,
/// the value's quotes dropped.
const Settings = struct {
    list: std.ArrayList([]u8) = .empty,

    fn init(gpa: std.mem.Allocator, text: []const u8) !Settings {
        var out: Settings = .{};
        errdefer out.deinit(gpa);
        var lines = std.mem.tokenizeScalar(u8, text, '\n');
        var section: []const u8 = "";
        while (lines.next()) |line| {
            if (line[0] == '[') {
                section = line[1 .. line.len - 1];
                continue;
            }
            const eq = std.mem.findScalar(u8, line, '=').?;
            const name = std.mem.trim(u8, line[0..eq], " \t");
            const value = std.mem.trim(u8, line[eq + 1 ..], " ");
            var dotted: std.ArrayList(u8) = .empty;
            errdefer dotted.deinit(gpa);
            for (section) |c| switch (c) {
                ' ' => try dotted.append(gpa, '.'),
                '"' => {},
                else => try dotted.append(gpa, c),
            };
            try dotted.print(gpa, ".{s}=", .{name});
            for (value) |c| if (c != '"') try dotted.append(gpa, c);
            const owned = try dotted.toOwnedSlice(gpa);
            errdefer gpa.free(owned);
            try out.list.append(gpa, owned);
        }
        return out;
    }

    fn deinit(s: *Settings, gpa: std.mem.Allocator) void {
        for (s.list.items) |item| gpa.free(item);
        s.list.deinit(gpa);
    }
};

fn setupMoved(io: Io, repo: *testgit.Repo) anyerror!void {
    const block_a = "static int parse_header(const char *line)\n{\n\treturn line[0] == '#';\n}\n";
    const block_b = "void flush_everything(struct state *s)\n{\n\twrite_out(s->buffer, s->length);\n}\n";
    const block_c = "int count_widgets(void)\n{\n    return widget_total + spare_widgets;\n}\n";
    try repo.writeFile(io, "a.c", "#include <a.h>\n\n" ++ block_a ++ "\nint keep_a;\n\n" ++ block_b ++ "\nint tail_a;\n");
    try repo.writeFile(io, "c.c", "int x;\nshort;\n" ++ block_c ++ "int middle_of_c;\nint more_c;\nint even_more_c;\nint last_c;\nno newline at the end");
    try repo.writeFile(io, "d.txt", "one\ntwo\nthree\n");
    try repo.exec(io, &.{ "add", "-A" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "one" });

    // a's two blocks go to b.c, next to each other; c's block moves
    // within c, its indentation changed; a short line moves; a last line
    // without its newline moves to one with it.
    try repo.writeFile(io, "a.c", "#include <a.h>\n\nint keep_a;\n\nint tail_a;\n");
    try repo.writeFile(io, "b.c", "#include <b.h>\n" ++ block_b ++ block_a ++ "int b_end;\n");
    try repo.writeFile(io, "c.c", "int x;\nint middle_of_c;\nint more_c;\nint even_more_c;\nshort;\nint last_c;\n" ++
        "int count_widgets(void)\n{\n\treturn widget_total  + spare_widgets;\n}\n");
    try repo.writeFile(io, "d.txt", "no newline at the end\none\ntwo\nthree\n");
    try repo.exec(io, &.{ "add", "-A" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "two" });
}

test "moved lines in colour are byte for byte what git diff --color=always prints, over every file of the diff" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var pair = try buildPair(setupMoved, gpa, io);
    defer pair.deinit(gpa, io);
    var changes = try diff.tree(gpa, io, &pair.db, .{ .old = pair.old, .new = pair.new }, .{ .renames = .{} });
    defer changes.deinit();

    const config_mod = @import("../config/config.zig");
    const variants = [_][]const u8{
        "[diff]\n\tcolorMoved = true\n",
        "[diff]\n\tcolorMoved = plain\n",
        "[diff]\n\tcolorMoved = blocks\n",
        "[diff]\n\tcolorMoved = zebra\n[color \"diff\"]\n\toldMoved = red reverse\n\tnewMovedAlternative = blue\n",
        "[diff]\n\tcolorMoved = dimmed-zebra\n",
        "[diff]\n\tcolorMoved = dimmed_zebra\n\tcolorMovedWS = allow-indentation-change\n",
        "[diff]\n\tcolorMoved = zebra\n\tcolorMovedWS = ignore-all-space\n",
        "[diff]\n\tcolorMoved = plain\n\tcolorMovedWS = ignore-space-change,ignore-space-at-eol\n",
        "[diff]\n\tcolorMoved = zebra\n\tcolorMovedWS = allow-indentation-change\n[core]\n\twhitespace = tabwidth=4\n",
        "[diff]\n\tcolorMoved = no\n",
    };
    for (variants) |text| {
        var config = try config_mod.Config.parseText(gpa, text, .local);
        defer config.deinit();
        const colors = (try diff.Colors.configured(&config, .always)).?;
        const options = try diff.configured(&config, .{ .colors = &colors });
        var args: std.ArrayList([]const u8) = .empty;
        defer args.deinit(gpa);
        var settings: Settings = try .init(gpa, text);
        defer settings.deinit(gpa);
        for (settings.list.items) |s| try args.appendSlice(gpa, &.{ "-c", s });
        try args.appendSlice(gpa, &.{ "diff", "--color=always", "-M", pair.old_text, pair.new_text });
        var out: std.Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        try diff.unified(gpa, io, &out.writer, .{ .db = &pair.db, .changes = changes.items }, options);
        const expected = try pair.repo.run(io, args.items);
        defer gpa.free(expected);
        std.testing.expectEqualStrings(expected, out.written()) catch |err| {
            std.debug.print("variant {s}\n", .{text});
            return err;
        };
    }
}

test "a diff of one body finds its moved lines within it" {
    const gpa = std.testing.allocator;
    const colors: diff.Colors = .{};
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    const block = "a line long enough to count\nand another one of them\n";
    try diff.unifiedBody(gpa, std.testing.io, &out.writer, .{ .old = block ++ "x\ny\nz\n", .new = "x\ny\nz\n" ++ block }, .{ .colors = &colors, .color_moved = .plain });
    try std.testing.expect(std.mem.find(u8, out.written(), colors.old_moved.bytes()) != null);
    try std.testing.expect(std.mem.find(u8, out.written(), colors.new_moved.bytes()) != null);
}

test "diff.colorMoved and diff.colorMovedWS values git dies on are refused" {
    const config_mod = @import("../config/config.zig");
    for ([_][]const u8{ "[diff]\n\tcolorMoved = Zebra\n", "[diff]\n\tcolorMovedWS\n", "[diff]\n\tcolorMovedWS = allow-indentation-change,ignore-all-space\n", "[diff]\n\tcolorMovedWS = sideways\n" }) |text| {
        var config = try config_mod.Config.parseText(std.testing.allocator, text, .local);
        defer config.deinit();
        try expect.failure(error.InvalidDiffSetting, diff.configured(&config, .{}));
    }
}

/// The new side of `sub/x.txt`, and a file whose name shares its first
/// four hexadecimal digits, so that `--abbrev=4` has to lengthen it.
const x_two = "x two\n";

fn collidingFiller(buf: []u8) ![]const u8 {
    var hex: [hash.max_hex_len]u8 = undefined;
    return testgit.textNamed(buf, "filler ", hash.Hasher.object(.sha1, "blob", x_two).hex(&hex)[0..4]);
}

fn setupHeaders(io: Io, repo: *testgit.Repo) anyerror!void {
    try repo.writeFile(io, ".gitattributes", "*.dat binary\n");
    try repo.writeFile(io, "kind", "a file, then a link\n");
    try repo.writeFile(io, "data.bin", "before\x00binary\n");
    try repo.writeFile(io, "text.dat", "text the attribute calls binary\n");
    try repo.writeFile(io, "top.txt", "outside the directory\n");
    try repo.writeFile(io, "sub/x.txt", "x one\n");
    try repo.writeFile(io, "sub/old name", "a file renamed\nwithin the directory\nwith enough lines\nto be found\n");
    try repo.exec(io, &.{ "add", "-A" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "one" });

    try repo.writeFile(io, "data.bin", "after\x00binary\n");
    try repo.writeFile(io, "text.dat", "text the attribute calls binary, changed\n");
    try repo.writeFile(io, "top.txt", "outside the directory, changed\n");
    try repo.writeFile(io, "sub/x.txt", x_two);
    var buf: [32]u8 = undefined;
    try repo.writeFile(io, "sub/filler", try collidingFiller(&buf));
    try repo.exec(io, &.{ "mv", "sub/old name", "sub/new name" });
    try repo.exec(io, &.{ "add", "-A" });
    const link = try repo.runInput(io, &.{ "hash-object", "-w", "--stdin" }, "target");
    defer repo.gpa.free(link);
    const info = try std.mem.concat(repo.gpa, u8, &.{ "120000,", std.mem.trimEnd(u8, link, "\n"), ",kind" });
    defer repo.gpa.free(info);
    try repo.exec(io, &.{ "update-index", "--cacheinfo", info });
    try repo.exec(io, &.{ "commit", "-q", "-m", "two" });
}

/// `text` with each `GIT binary patch` block's hunks left out: their
/// deflated bytes are this package's, not zlib's.
fn withoutBinaryHunks(gpa: std.mem.Allocator, text: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var lines = std.mem.splitScalar(u8, text, '\n');
    var blanks_left: usize = 0;
    while (lines.next()) |line| {
        if (blanks_left > 0) {
            if (line.len == 0) blanks_left -= 1;
            continue;
        }
        try out.appendSlice(gpa, line);
        if (lines.peek() != null) try out.append(gpa, '\n');
        if (std.mem.eql(u8, line, "GIT binary patch")) blanks_left = 2;
    }
    return out.toOwnedSlice(gpa);
}

test "a patch's headers are git diff's: a change of kind split, binary files by their attributes, binary patches, full and unique names, relative paths" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var pair = try buildPair(setupHeaders, gpa, io);
    defer pair.deinit(gpa, io);
    const attributes = @import("../patterns.zig").attributes;
    var attrs = try attributes.Attrs.init(gpa, .{});
    defer attrs.deinit();
    const drivers: driver.Drivers = .{ .attrs = &attrs, .work_dir = .of(pair.repo.dir) };

    const Variant = struct { args: []const []const u8, options: diff.Options, prefix: []const u8 = "" };
    const variants = [_]Variant{
        .{ .args = &.{"--abbrev=4"}, .options = .{ .abbrev = 4 } },
        .{ .args = &.{"--abbrev=4"}, .options = .{ .abbrev = 4, .relative_to = "sub/" }, .prefix = "sub/" },
        .{ .args = &.{"--full-index"}, .options = .{ .full_index = true } },
        .{ .args = &.{"--binary"}, .options = .{ .binary_patches = true } },
    };
    for (variants) |v| {
        var changes = try diff.tree(gpa, io, &pair.db, .{ .old = pair.old, .new = pair.new }, .{ .renames = .{}, .prefix = v.prefix });
        defer changes.deinit();
        var out: std.Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        try diff.unified(gpa, io, &out.writer, .{ .db = &pair.db, .changes = changes.items, .drivers = drivers }, v.options);
        var args: std.ArrayList([]const u8) = .empty;
        defer args.deinit(gpa);
        try args.appendSlice(gpa, &.{ "diff", "--no-color", "-M" });
        try args.appendSlice(gpa, v.args);
        if (v.prefix.len != 0) try args.append(gpa, "--relative=sub/");
        try args.appendSlice(gpa, &.{ pair.old_text, pair.new_text });
        const expected = try pair.repo.run(io, args.items);
        defer gpa.free(expected);
        const theirs = try withoutBinaryHunks(gpa, expected);
        defer gpa.free(theirs);
        const ours = try withoutBinaryHunks(gpa, out.written());
        defer gpa.free(ours);
        std.testing.expectEqualStrings(theirs, ours) catch |err| {
            std.debug.print("variant {s} {s}\n", .{ v.args[0], v.prefix });
            return err;
        };
    }
}

fn setupCarriageReturns(io: Io, repo: *testgit.Repo) anyerror!void {
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(repo.gpa);
    for (0..60) |i| try body.print(repo.gpa, "{d}\r\n", .{i % 10});
    for ([_][]const u8{ "a.csv", "a.txt" }, 0..) |name, n| {
        try body.print(repo.gpa, "file {d}\r\n", .{n});
        try repo.writeFile(io, name, body.items);
    }
    try repo.exec(io, &.{ "add", "-A" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "one" });
    for ([_][2][]const u8{ .{ "a.csv", "b.csv" }, .{ "a.txt", "b.txt" } }) |moved| {
        const was = try repo.dir.readFileAlloc(io, moved[0], repo.gpa, .limited(1 << 16));
        defer repo.gpa.free(was);
        try repo.dir.deleteFile(io, moved[0]);
        const now = try repo.gpa.print("{s}more\r\n", .{was});
        defer repo.gpa.free(now);
        try repo.writeFile(io, moved[1], now);
    }
    try repo.exec(io, &.{ "add", "-A" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "two" });
}

test "a rename is scored with the carriage returns of a file its driver says is binary, as git diff -M scores it" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    const attributes = @import("../patterns.zig").attributes;
    const config_mod = @import("../config/config.zig");
    var pair = try buildPair(setupCarriageReturns, gpa, io);
    defer pair.deinit(gpa, io);
    var config = try config_mod.Config.parseText(gpa, "[diff \"kept\"]\n\tbinary = true\n[diff \"read\"]\n\tbinary = false\n", .local);
    defer config.deinit();
    var scored: [2]u8 = undefined;
    for ([_][]const u8{ "*.csv -diff\n", "*.csv diff=kept\n", "*.csv diff=read\n", "" }, 0..) |rules, i| {
        try pair.repo.writeFile(io, ".gitattributes", rules);
        const expected = try pair.repo.run(io, &.{ "-c", "diff.kept.binary=true", "-c", "diff.read.binary=false", "diff", "-M1%", "--name-status", pair.old_text, pair.new_text });
        defer gpa.free(expected);
        var attrs = try attributes.Attrs.init(gpa, .{});
        defer attrs.deinit();
        var changes = try diff.tree(gpa, io, &pair.db, .{ .old = pair.old, .new = pair.new }, .{ .renames = .{
            .threshold = 1,
            .drivers = .{ .attrs = &attrs, .work_dir = .of(pair.repo.dir), .config = &config },
        } });
        defer changes.deinit();
        const got = try nameStatus(gpa, changes.items);
        defer gpa.free(got);
        try std.testing.expectEqualStrings(expected, got);
        for (changes.items) |change| {
            if (std.mem.eql(u8, change.path(), "b.csv") and i % 3 == 0) scored[i / 3] = change.similarity;
        }
    }
    // The attribute decided: the same file by its bytes is less alike.
    try std.testing.expect(scored[0] > scored[1]);
}

fn setupDirectories(io: Io, repo: *testgit.Repo) anyerror!void {
    try repo.writeFile(io, "d/x", "a\n");
    try repo.writeFile(io, "e/x", "a\n");
    try repo.writeFile(io, "t", "t\n");
    try repo.exec(io, &.{ "add", "-A" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "one" });
    try repo.writeFile(io, "d/x", "b\n");
    try repo.exec(io, &.{ "rm", "-q", "-r", "e", "t" });
    // A directory made a file, and a file a directory.
    try repo.writeFile(io, "e", "f\n");
    try repo.writeFile(io, "t/y", "x\n");
    try repo.exec(io, &.{ "add", "-A" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "two" });
}

test "a directory listed as a change has no patch and no line in a stat, as in git diff-tree's" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var pair = try buildPair(setupDirectories, gpa, io);
    defer pair.deinit(gpa, io);
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const Case = struct { args: []const []const u8, options: diff.TreeOptions };
    for ([_]Case{
        .{ .args = &.{ "-r", "-t" }, .options = .{ .trees = true } },
        .{ .args = &.{"--max-depth=0"}, .options = .{ .max_depth = 0 } },
    }) |case| {
        errdefer std.debug.print("{s}\n", .{case.args[0]});
        var changes = try diff.tree(gpa, io, &pair.db, .{ .old = pair.old, .new = pair.new }, case.options);
        defer changes.deinit();
        const counts = try diff.numstat(a, io, .{ .db = &pair.db, .changes = changes.items }, .{});
        var directories: usize = 0;
        for (changes.items, counts) |change, count| if (change.isDirectory()) {
            directories += 1;
            try std.testing.expect(count.plus == 0 and count.minus == 0 and !count.binary);
        };
        try std.testing.expect(directories != 0);
        for ([_][]const u8{ "-p", "--stat" }) |form| {
            const args = try std.mem.concat(a, []const u8, &.{ &.{"diff-tree"}, case.args, &.{ form, "--no-color", pair.old_text, pair.new_text } });
            const expected = try pair.repo.run(io, args);
            defer gpa.free(expected);
            var out: std.Io.Writer.Allocating = .init(gpa);
            defer out.deinit();
            if (std.mem.eql(u8, form, "-p")) {
                try diff.unified(gpa, io, &out.writer, .{ .db = &pair.db, .changes = changes.items }, .{});
            } else try stat.write(a, &out.writer, try stat.files(a, io, .{ .db = &pair.db, .changes = changes.items }, .{}), .{});
            try std.testing.expectEqualStrings(expected, out.written());
        }
    }
}

fn setupLikeEnds(io: Io, repo: *testgit.Repo) anyerror!void {
    var arena: std.heap.ArenaAllocator = .init(repo.gpa);
    defer arena.deinit();
    const files = try like_ends.files(arena.allocator());
    for ([_]bool{ false, true }) |changed| {
        for (files) |file| try repo.writeFile(io, file.name, if (changed) file.new else file.old);
        try repo.exec(io, &.{ "add", "-A" });
        try repo.exec(io, &.{ "commit", "-q", "-m", "c" });
    }
}

test "of many lines alike the one git diff has as new is new here, with context and with none, and counted so" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var pair = try buildPair(setupLikeEnds, gpa, io);
    defer pair.deinit(gpa, io);
    var changes = try diff.tree(gpa, io, &pair.db, .{ .old = pair.old, .new = pair.new }, .{});
    defer changes.deinit();
    for ([_]struct { u32, []const u8, []const u8 }{ .{ 0, "-U0", "diff.context=0" }, .{ 1, "-U1", "diff.context=1" }, .{ 3, "-U3", "diff.context=3" } }) |asked| {
        errdefer std.debug.print("{s}\n", .{asked[1]});
        const options: diff.Options = .{ .context = asked[0] };
        var out: std.Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        try diff.unified(gpa, io, &out.writer, .{ .db = &pair.db, .changes = changes.items }, options);
        const patch = try pair.repo.run(io, &.{ "diff", "--no-color", "--no-renames", asked[1], pair.old_text, pair.new_text });
        defer gpa.free(patch);
        try std.testing.expectEqualStrings(patch, out.written());

        const counts = try diff.numstat(gpa, io, .{ .db = &pair.db, .changes = changes.items }, options);
        defer gpa.free(counts);
        out.clearRetainingCapacity();
        for (changes.items, counts) |change, count| try out.writer.print("{d}\t{d}\t{s}\n", .{ count.plus, count.minus, change.path() });
        const counted = try pair.repo.run(io, &.{ "-c", asked[2], "diff", "--numstat", "--no-renames", pair.old_text, pair.new_text });
        defer gpa.free(counted);
        try std.testing.expectEqualStrings(counted, out.written());
    }
}

test "a body with no context asked for is the hunks git diff -U0 prints" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    // git 2.56.1's, for 2000 lines alike and one more at their end.
    const text = try like_ends.repeated(gpa, "x\n", 2001);
    defer gpa.free(text);
    try diff.unifiedBody(gpa, io, &out.writer, .{ .old = text[2..], .new = text }, .{ .context = 0 });
    try std.testing.expectEqualStrings("@@ -465,0 +466 @@ x\n+x\n", out.written());
}
