//! Object-walk integration against repositories produced by Git.
const std = @import("std");
const expect = @import("shakedown").expect;
const testing = std.testing;
const shakedown = @import("shakedown");
const Oid = @import("../hash/hash.zig").Oid;
const object_walk = @import("../walk/object/walk.zig");
const repo_mod = @import("../repo/repo.zig");
const testgit = @import("git.zig");
const testremote = @import("remote.zig");
const cancel = @import("cancel.zig");

test "what is missing is what git rev-list --objects lists" {
    const gpa = testing.allocator;
    const io = testing.io;
    var repo = try testgit.Repo.init(gpa, io, &.{});
    defer repo.deinit();
    for (0..6) |i| {
        var buf: [64]u8 = undefined;
        try repo.writeFile(io, "a.txt", try std.mem.print(&buf, "version {d}\n", .{i}));
        try repo.writeFile(io, "dir/same.txt", "never changes\n");
        var name_buf: [64]u8 = undefined;
        try repo.writeFile(io, try std.mem.print(&name_buf, "dir/n{d}.txt", .{i % 3}), try std.mem.print(&buf, "n {d}\n", .{i}));
        try repo.exec(io, &.{ "add", "-A" });
        try repo.exec(io, &.{ "commit", "-q", "-m", try std.mem.print(&buf, "c{d}", .{i}) });
        if (i == 1) try repo.exec(io, &.{ "branch", "side" });
    }
    try repo.exec(io, &.{ "checkout", "-q", "side" });
    try repo.writeFile(io, "side.txt", "on the side\n");
    try repo.exec(io, &.{ "add", "-A" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "side" });
    try repo.exec(io, &.{ "tag", "-a", "t", "-m", "tag on side" });
    try repo.exec(io, &.{ "checkout", "-q", "main" });

    var opened = try repo_mod.Repository.open(gpa, io, repo.dir, .{});
    defer opened.deinit(io);
    const Case = struct { include: []const []const u8, exclude: []const []const u8 };
    const cases = [_]Case{
        .{ .include = &.{"main"}, .exclude = &.{} },
        .{ .include = &.{"main"}, .exclude = &.{"main~3"} },
        .{ .include = &.{ "main", "t" }, .exclude = &.{"side~1"} },
        .{ .include = &.{"t"}, .exclude = &.{"main"} },
        .{ .include = &.{"main"}, .exclude = &.{"main"} },
    };
    for (cases) |case| {
        var include: std.ArrayList(Oid) = .empty;
        defer include.deinit(gpa);
        var exclude: std.ArrayList(Oid) = .empty;
        defer exclude.deinit(gpa);
        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(gpa);
        var owned: std.ArrayList([]u8) = .empty;
        defer {
            for (owned.items) |o| gpa.free(o);
            owned.deinit(gpa);
        }
        try argv.appendSlice(gpa, &.{ "rev-list", "--objects" });
        for (case.include) |name| {
            const hex = try repo.line(io, &.{ "rev-parse", name });
            try owned.append(gpa, hex);
            try include.append(gpa, try Oid.parse(.sha1, hex));
            try argv.append(gpa, hex);
        }
        for (case.exclude) |name| {
            const hex = try repo.line(io, &.{ "rev-parse", name });
            try owned.append(gpa, hex);
            try exclude.append(gpa, try Oid.parse(.sha1, hex));
            const not = try gpa.print("^{s}", .{hex});
            try owned.append(gpa, not);
            try argv.append(gpa, not);
        }
        const listed = try repo.run(io, argv.items);
        defer gpa.free(listed);
        var theirs: Oid.Set = .empty;
        defer theirs.deinit(gpa);
        var lines = std.mem.tokenizeScalar(u8, listed, '\n');
        while (lines.next()) |line| try theirs.put(gpa, try Oid.parse(.sha1, line[0..40]), {});

        var ours = try object_walk.missing(gpa, io, opened.objectDatabase(), include.items, .{ .exclude = exclude.items });
        defer ours.deinit();
        try expect.equal(theirs.count(), ours.entries.len);
        for (ours.entries) |entry| try testing.expect(theirs.contains(entry.oid));
    }
}

test "a file copied out of a directory that did not change is missing only where the edge is not read whole, as git's rev-list and pack-objects have it" {
    const gpa = testing.allocator;
    const io = testing.io;
    var repo = try testgit.Repo.init(gpa, io, &.{});
    defer repo.deinit();
    try repo.writeFile(io, "dir/kept", "kept\n");
    try repo.exec(io, &.{ "add", "-A" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "one" });
    try repo.writeFile(io, "copy", "kept\n");
    try repo.exec(io, &.{ "add", "-A" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "two" });
    const listed = try repo.run(io, &.{ "rev-list", "--objects", "HEAD~1..HEAD" });
    defer gpa.free(listed);
    var ends: [2]Oid = undefined;
    for ([_][]const u8{ "HEAD~1", "HEAD" }, &ends) |name, *oid| {
        const hex = try repo.line(io, &.{ "rev-parse", name });
        defer gpa.free(hex);
        oid.* = try Oid.parse(.sha1, hex);
    }
    var opened = try repo_mod.Repository.open(gpa, io, repo.dir, .{});
    defer opened.deinit(io);
    // The commit and its root, and with them the file at its new path.
    for ([_]bool{ true, false }, [_]usize{ 2, 3 }) |whole, count| {
        var ours = try object_walk.missing(gpa, io, opened.objectDatabase(), ends[1..], .{ .exclude = ends[0..1], .whole_edges = whole });
        defer ours.deinit();
        try expect.equal(count, ours.entries.len);
        if (whole) try expect.equal(std.mem.count(u8, listed, "\n"), ours.entries.len);
    }
}

test "objects are counted as git rev-list --objects --count counts them, with a bitmap and without" {
    const gpa = testing.allocator;
    const io = testing.io;
    var repo = try testgit.Repo.init(gpa, io, &.{});
    defer repo.deinit();
    try repo.writeFile(io, "dir/kept", "kept\n");
    try repo.writeFile(io, "other/x", "x\n");
    try repo.exec(io, &.{ "add", "-A" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "one" });
    // The file of a directory that does not change, at a second path.
    try repo.writeFile(io, "other/copy", "kept\n");
    try repo.exec(io, &.{ "add", "-A" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "two" });
    try repo.exec(io, &.{ "tag", "-a", "-m", "annotated", "t" });
    for (0..2) |round| {
        // The second time a bitmap answers.
        if (round == 1) try repo.exec(io, &.{ "repack", "-adbq" });
        var opened = try repo_mod.Repository.open(gpa, io, repo.dir, .{});
        defer opened.deinit(io);
        for ([_][2][]const u8{ .{ "main", "main~1" }, .{ "t", "t" }, .{ "t", "main" }, .{ "main", "t" }, .{ "t", "main~1" } }) |names| {
            var ends: [2]Oid = undefined;
            for (names, &ends) |name, *oid| {
                const hex = try repo.line(io, &.{ "rev-parse", name });
                defer gpa.free(hex);
                oid.* = try Oid.parse(.sha1, hex);
            }
            const theirs = try repo.line(io, &.{ "rev-list", "--objects", "--count", names[0], "--not", names[1] });
            defer gpa.free(theirs);
            const ours = try object_walk.countObjects(gpa, io, opened.objectDatabase(), ends[0..1], ends[1..]);
            expect.equal(try std.fmt.parseUnsigned(u64, theirs, 10), ours.total()) catch |err| {
                std.debug.print("{s} --not {s}, round {d}\n", .{ names[0], names[1], round });
                return err;
            };
        }
    }
}

test "a commit missing below what is had is passed over, as git's rev-list passes it over, and one missing below what is wanted is an error" {
    const gpa = testing.allocator;
    const io = testing.io;
    var repo = try testgit.Repo.init(gpa, io, &.{});
    defer repo.deinit();
    for ([_][]const u8{ "one", "two" }) |text| {
        try repo.writeFile(io, "a.txt", text);
        try repo.exec(io, &.{ "add", "-A" });
        try repo.exec(io, &.{ "commit", "-q", "-m", text });
    }
    const first = try repo.line(io, &.{ "rev-parse", "HEAD~1" });
    defer gpa.free(first);
    const head = try repo.line(io, &.{ "rev-parse", "HEAD" });
    defer gpa.free(head);
    // Two commits of another history, the older one then gone.
    const gone = try repo.line(io, &.{ "commit-tree", "-m", "gone", "HEAD^{tree}" });
    defer gpa.free(gone);
    const kept = try repo.line(io, &.{ "commit-tree", "-p", gone, "-m", "kept", "HEAD^{tree}" });
    defer gpa.free(kept);
    const path = try gpa.print(".git/objects/{s}/{s}", .{ gone[0..2], gone[2..] });
    defer gpa.free(path);
    try repo.dir.deleteFile(io, path);
    const listed = try repo.line(io, &.{ "rev-list", "--objects", first, "--not", head, kept });
    defer gpa.free(listed);
    try testing.expectEqualStrings("", listed);

    var opened = try repo_mod.Repository.open(gpa, io, repo.dir, .{});
    defer opened.deinit(io);
    const wanted = [_]Oid{try Oid.parse(.sha1, first)};
    const had = [_]Oid{ try Oid.parse(.sha1, head), try Oid.parse(.sha1, kept) };
    var ours = try object_walk.missing(gpa, io, opened.objectDatabase(), &wanted, .{ .exclude = &had });
    defer ours.deinit();
    try expect.equal(@as(usize, 0), ours.entries.len);
    if (object_walk.missing(gpa, io, opened.objectDatabase(), had[1..], .{})) |found| {
        var collected = found;
        collected.deinit();
        return error.TestUnexpectedResult;
    } else |err| try testing.expect(err == error.ObjectNotFound);
}

test "a tip with an object missing below it is refused, and names the object" {
    const gpa = testing.allocator;
    const io = testing.io;
    var repo = try testgit.Repo.init(gpa, io, &.{});
    defer repo.deinit();
    try repo.writeFile(io, "a.txt", "a\n");
    try repo.exec(io, &.{ "add", "-A" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "one" });
    const head_hex = try repo.line(io, &.{ "rev-parse", "HEAD" });
    defer gpa.free(head_hex);
    const blob_hex = try repo.line(io, &.{ "rev-parse", "HEAD:a.txt" });
    defer gpa.free(blob_hex);

    var opened = try repo_mod.Repository.open(gpa, io, repo.dir, .{});
    defer opened.deinit(io);
    const head = try Oid.parse(.sha1, head_hex);
    try object_walk.checkConnected(gpa, io, opened.objectDatabase(), &.{head}, .{ .fresh = null, .missing_out = null });

    const path = try gpa.print(".git/objects/{s}/{s}", .{ blob_hex[0..2], blob_hex[2..] });
    defer gpa.free(path);
    try repo.dir.deleteFile(io, path);
    var gone: Oid = undefined;
    try expect.failure(error.MissingObject, object_walk.checkConnected(gpa, io, opened.objectDatabase(), &.{head}, .{ .fresh = null, .missing_out = &gone }));
    try testing.expect(gone.eql(try Oid.parse(.sha1, blob_hex)));

    // A promisor remote is to send the blob, but never a tip.
    const blob = try Oid.parse(.sha1, blob_hex);
    try object_walk.checkConnected(gpa, io, opened.objectDatabase(), &.{head}, .{ .promisor = true });
    gone = head;
    try expect.failure(error.MissingObject, object_walk.checkConnected(gpa, io, opened.objectDatabase(), &.{ head, blob }, .{ .promisor = true, .missing_out = &gone }));
    try testing.expect(gone.eql(blob));

    // Nor is a tree it left out missing, as under a filter of trees.
    const tree_hex = try repo.line(io, &.{ "rev-parse", "HEAD^{tree}" });
    defer gpa.free(tree_hex);
    const tree_path = try gpa.print(".git/objects/{s}/{s}", .{ tree_hex[0..2], tree_hex[2..] });
    defer gpa.free(tree_path);
    try repo.dir.deleteFile(io, tree_path);
    try object_walk.checkConnected(gpa, io, opened.objectDatabase(), &.{head}, .{ .promisor = true });
    try expect.failure(error.MissingObject, object_walk.checkConnected(gpa, io, opened.objectDatabase(), &.{head}, .{ .missing_out = &gone }));
    try testing.expect(gone.eql(try Oid.parse(.sha1, tree_hex)));
}

test "what the other side has may lack its past here, as git rev-list --objects lets it" {
    const gpa = testing.allocator;
    const io = testing.io;
    var repo = try testgit.Repo.init(gpa, io, &.{});
    defer repo.deinit();
    for ([_][]const u8{ "one", "two" }) |text| {
        try repo.writeFile(io, "a.txt", text);
        try repo.exec(io, &.{ "add", "-A" });
        try repo.exec(io, &.{ "commit", "-q", "-m", text });
    }
    // A commit and a tag nothing here is built on, whose parent and target
    // are gone.
    const past = try repo.line(io, &.{ "commit-tree", "-m", "past", "HEAD~1^{tree}" });
    defer gpa.free(past);
    const after = try repo.line(io, &.{ "commit-tree", "-m", "after", "-p", past, "HEAD~1^{tree}" });
    defer gpa.free(after);
    try repo.exec(io, &.{ "tag", "-a", "-m", "of the past", "gone", past });
    const tag = try repo.line(io, &.{ "rev-parse", "refs/tags/gone" });
    defer gpa.free(tag);
    const head = try repo.line(io, &.{ "rev-parse", "HEAD" });
    defer gpa.free(head);
    const path = try gpa.print(".git/objects/{s}/{s}", .{ past[0..2], past[2..] });
    defer gpa.free(path);
    try repo.dir.deleteFile(io, path);

    var opened = try repo_mod.Repository.open(gpa, io, repo.dir, .{});
    defer opened.deinit(io);
    for ([_][]const u8{ after, tag }) |had| {
        const theirs = try repo.run(io, &.{ "rev-list", "--objects", head, "--not", had });
        defer gpa.free(theirs);
        var ours = try object_walk.missing(gpa, io, opened.objectDatabase(), &.{try Oid.parse(.sha1, head)}, .{ .exclude = &.{try Oid.parse(.sha1, had)} });
        defer ours.deinit();
        var listed: usize = 0;
        var lines = std.mem.tokenizeScalar(u8, theirs, '\n');
        while (lines.next()) |line| : (listed += 1) {
            const oid = try Oid.parse(.sha1, line[0..40]);
            const found = for (ours.entries) |entry| {
                if (entry.oid.eql(oid)) break true;
            } else false;
            try testing.expect(found);
        }
        try expect.equal(listed, ours.entries.len);
        try testing.expect(listed != 0);
    }
    // What is wanted is to be whole.
    try expect.failure(error.ObjectNotFound, object_walk.missing(gpa, io, opened.objectDatabase(), &.{try Oid.parse(.sha1, after)}, .{}));
}

/// The cancellation points a walk for `main` past `branches` branches takes,
/// one at least to a commit and a tree, in a tree of `directories`
/// directories, each branch with a file of its own changed; and how many
/// objects it lists.
fn pushPast(gpa: std.mem.Allocator, io: std.Io, branches: usize, directories: usize) !struct { points: u64, listed: usize } {
    var repo = try testgit.Repo.init(gpa, io, &.{});
    defer repo.deinit();
    var stream: std.ArrayList(u8) = .empty;
    defer stream.deinit(gpa);
    try stream.appendSlice(gpa, "commit refs/heads/base\nmark :1\ncommitter C <c@example.com> 1000 +0000\ndata 4\nbase\n");
    for (0..directories) |d| try stream.print(gpa, "M 100644 inline d{d}/f\ndata 6\n{d:0>6}\n", .{ d, d });
    for (0..branches) |b| try stream.print(gpa, "\ncommit refs/heads/b{d}\ncommitter C <c@example.com> {d} +0000\ndata 1\nb\nfrom :1\nM 100644 inline d{d}/g\ndata 6\n{d:0>6}\n", .{ b, 2000 + b, b, b });
    try stream.appendSlice(gpa, "\ncommit refs/heads/main\ncommitter C <c@example.com> 9000 +0000\ndata 1\nm\nfrom :1\nM 100644 inline d1/f\ndata 3\nnew\n\ndone\n");
    gpa.free(try testremote.gitInput(gpa, io, repo.dir, &.{ "fast-import", "--quiet", "--done" }, stream.items));

    var opened = try repo_mod.Repository.open(gpa, io, repo.dir, .{});
    defer opened.deinit(io);
    var had: std.ArrayList(Oid) = .empty;
    defer had.deinit(gpa);
    const listed = try repo.run(io, &.{ "for-each-ref", "--format=%(objectname)", "refs/heads/b*" });
    defer gpa.free(listed);
    var lines = std.mem.tokenizeScalar(u8, listed, '\n');
    while (lines.next()) |line| try had.append(gpa, try Oid.parse(.sha1, line));
    try expect.equal(branches + 1, had.items.len);
    const main = try repo.line(io, &.{ "rev-parse", "main" });
    defer gpa.free(main);
    var counter = cancel.counted(io);
    var ours = try object_walk.missing(gpa, counter.io(), opened.objectDatabase(), &.{try Oid.parse(.sha1, main)}, .{ .exclude = had.items });
    defer ours.deinit();
    return .{ .points = cancel.points(&counter), .listed = ours.entries.len };
}

test "a small push reads the trees beside what changed, however many branches and directories the other side has" {
    const gpa = testing.allocator;
    const io = testing.io;
    const small = try pushPast(gpa, io, 2, 4);
    const wide = try pushPast(gpa, io, 2, 400);
    const many = try pushPast(gpa, io, 100, 400);
    // The commit, its root, the directory and the file.
    for ([_]usize{ small.listed, wide.listed, many.listed }) |listed| try expect.equal(@as(usize, 4), listed);
    try expect.equal(small.points, wide.points);
    // A branch is one commit taken, and no tree.
    try testing.expect(many.points <= wide.points + 100);
}

test "a walk keeps the path of what it lists, and of nothing it passes over" {
    const gpa = testing.allocator;
    const io = testing.io;
    var repo = try testgit.Repo.init(gpa, io, &.{});
    defer repo.deinit();
    const files = 300;
    const versions = 100;
    var stream: std.ArrayList(u8) = .empty;
    defer stream.deinit(gpa);
    for (0..versions) |v| {
        try stream.print(gpa, "commit refs/heads/main\ncommitter C <c@example.com> {d} +0000\ndata 1\nc\n", .{1000 + v});
        for (0..if (v == 0) files else 1) |f| try stream.print(gpa, "M 100644 inline a-directory-of-many-files/a-file-of-its-own-{d}\ndata 13\n{d:0>6} {d:0>6}\n", .{ f, v, f });
        try stream.append(gpa, '\n');
    }
    try stream.appendSlice(gpa, "done\n");
    gpa.free(try testremote.gitInput(gpa, io, repo.dir, &.{ "fast-import", "--quiet", "--done" }, stream.items));
    const main = try repo.line(io, &.{ "rev-parse", "main" });
    defer gpa.free(main);

    var opened = try repo_mod.Repository.open(gpa, io, repo.dir, .{});
    defer opened.deinit(io);
    // The second filter leaves nothing out, and walks as filters do.
    for ([_]object_walk.Filter{ .none, .{ .blob_limit = .fromRaw(1 << 20) } }) |filter| {
        var counting = shakedown.alloc.Counting.init(gpa);
        var ours = try object_walk.missing(counting.allocator(), io, opened.objectDatabase(), &.{try Oid.parse(.sha1, main)}, .{ .use_bitmaps = false, .filter = filter });
        defer ours.deinit();
        // A commit and two trees for each version, and each file's texts.
        const listed = 3 * versions + files + versions - 1;
        try expect.equal(@as(usize, listed), ours.entries.len);
        var paths: usize = 0;
        for (ours.entries) |entry| paths += entry.hint.len;
        // Room for what is listed, and for the walk's sets of the same names.
        try testing.expect(counting.peak_bytes <= 8 * (paths + listed * @sizeOf(@TypeOf(ours.entries[0]))));
    }
}
