//! Accelerator files are held to git's writer and git's verifier.
const std = @import("std");
const builtin = @import("builtin");
const expect = @import("shakedown").expect;
const shakedown = @import("shakedown");
const testgit = @import("../testing/git.zig");
const repack_mod = @import("repack.zig");
const ops = @import("maintenance.zig");
const graph = @import("../odb/commit_graph.zig");
const odb = @import("../odb/odb.zig");
const hash = @import("../hash/hash.zig");
const Oid = hash.Oid;
const io = std.testing.io;
const gpa = std.testing.allocator;

fn commit(repo: *testgit.Repo, n: usize) !void {
    try repo.dir.createDirPath(io, "dir/sub");
    var content: [80]u8 = undefined;
    try repo.writeFile(io, "dir/sub/na\xc3\xafve.txt", try std.mem.print(&content, "change {d}\n", .{n}));
    try repo.exec(io, &.{ "add", "dir/sub/na\xc3\xafve.txt" });
    const date = try gpa.print("@{d} +0000", .{switch (n % 4) {
        0 => @as(i64, 4_200_000_000),
        1 => @as(i64, 1_000_000_000),
        else => 1_700_000_000 + @as(i64, @intCast(n)),
    }});
    defer gpa.free(date);
    try repo.isolated.?.put("GIT_AUTHOR_DATE", date);
    try repo.isolated.?.put("GIT_COMMITTER_DATE", date);
    try repo.exec(io, &.{ "commit", "-q", "-m", try std.mem.print(&content, "commit {d}", .{n}) });
}

fn tip(repo: *testgit.Repo, kind: hash.Kind) !Oid {
    const text = try repo.line(io, &.{ "rev-parse", "HEAD" });
    defer gpa.free(text);
    return Oid.parse(kind, text);
}

fn sameFile(repo: *testgit.Repo, path: []const u8, expected: []const u8) !void {
    const actual = try repo.readFile(io, path);
    defer gpa.free(actual);
    if (!std.mem.eql(u8, expected, actual)) {
        const count = @min(expected.len, actual.len);
        for (expected[0..count], actual[0..count], 0..) |a, b, i| if (a != b) {
            std.debug.print("{s}: first difference at {d}: git {x}, relic {x}; sizes {d}/{d}\n", .{ path, i, a, b, expected.len, actual.len });
            break;
        };
    }
    try expect.equalSlices(u8, expected, actual);
}

test "commit graph writing agrees byte for byte with git, including overflow and Bloom versions" {
    // Generation v2 and Bloom v2 appeared after the oldest supported Git.
    for ([_]hash.Kind{ .sha1, .sha256 }) |kind| {
        var repo = try testgit.Repo.init(gpa, io, if (kind == .sha1) &.{} else &.{"--object-format=sha256"});
        defer repo.deinit();
        for (0..9) |n| try commit(&repo, n);
        const git_dir = try repo.gitDir(io);
        defer git_dir.close(io);
        var db = try odb.Odb.open(gpa, io, git_dir, kind, .{});
        defer db.deinit(io);
        const head = try tip(&repo, kind);
        for ([_]u32{ 0, 1, 2 }) |version| {
            const config = try gpa.print("commitGraph.changedPathsVersion={d}", .{version});
            defer gpa.free(config);
            try repo.exec(io, if (version == 0) &.{ "commit-graph", "write", "--reachable" } else &.{ "-c", config, "commit-graph", "write", "--reachable", "--changed-paths" });
            const expected = try repo.readFile(io, ".git/objects/info/commit-graph");
            defer gpa.free(expected);
            try db.objectsDirectory().deleteFile(io, "info/commit-graph");
            _ = try ops.writeCommitGraph(gpa, io, &db, &.{head}, .{ .changed_paths = if (version == 0) null else .{ .version = version } });
            try sameFile(&repo, ".git/objects/info/commit-graph", expected);
            try repo.exec(io, &.{ "commit-graph", "verify" });
            var parsed = (try graph.Graph.open(gpa, io, &.{db.objectsDirectory()}, kind)).?;
            defer parsed.deinit();
            try parsed.verify();
            try expect.equal(@as(u32, 9), parsed.count);
            try db.objectsDirectory().deleteFile(io, "info/commit-graph");
        }
    }
}

test "split commit graph chains and merge thresholds agree byte for byte with git" {
    var repo = try testgit.Repo.init(gpa, io, &.{});
    defer repo.deinit();
    for (0..8) |n| try commit(&repo, n);
    try repo.exec(io, &.{ "commit-graph", "write", "--reachable", "--split=no-merge", "--changed-paths" });
    const git_dir = try repo.gitDir(io);
    defer git_dir.close(io);
    var db = try odb.Odb.open(gpa, io, git_dir, .sha1, .{});
    defer db.deinit(io);
    for ([_]ops.Split{ .no_merge, .merge, .merge, .replace }, 0..) |mode, cycle| {
        const before = try repo.readFile(io, ".git/objects/info/commit-graphs/commit-graph-chain");
        defer gpa.free(before);
        var before_hashes = std.mem.tokenizeScalar(u8, before, '\n');
        var before_files: std.ArrayList([]const u8) = .empty;
        defer {
            for (before_files.items) |bytes| gpa.free(bytes);
            before_files.deinit(gpa);
        }
        while (before_hashes.next()) |name| {
            const path = try gpa.print(".git/objects/info/commit-graphs/graph-{s}.graph", .{name});
            defer gpa.free(path);
            try before_files.append(gpa, try repo.readFile(io, path));
        }
        try commit(&repo, 9 + cycle);
        const head = try tip(&repo, .sha1);
        const split_arg: []const u8 = switch (mode) {
            .no_merge => "--split=no-merge",
            .merge => "--split",
            .replace => "--split=replace",
            else => unreachable,
        };
        try repo.exec(io, &.{ "commit-graph", "write", "--reachable", split_arg, "--size-multiple=2", "--max-commits=2", "--changed-paths" });
        const expected_chain = try repo.readFile(io, ".git/objects/info/commit-graphs/commit-graph-chain");
        defer gpa.free(expected_chain);
        var hashes = std.mem.tokenizeScalar(u8, expected_chain, '\n');
        var expected_files: std.ArrayList([]const u8) = .empty;
        defer {
            for (expected_files.items) |bytes| gpa.free(bytes);
            expected_files.deinit(gpa);
        }
        while (hashes.next()) |name| {
            const path = try gpa.print(".git/objects/info/commit-graphs/graph-{s}.graph", .{name});
            defer gpa.free(path);
            try expected_files.append(gpa, try repo.readFile(io, path));
        }
        try db.objectsDirectory().deleteFile(io, "info/commit-graphs/commit-graph-chain");
        try repo.writeFile(io, ".git/objects/info/commit-graphs/commit-graph-chain", before);
        before_hashes.reset();
        var before_i: usize = 0;
        while (before_hashes.next()) |name| : (before_i += 1) {
            const path = try gpa.print(".git/objects/info/commit-graphs/graph-{s}.graph", .{name});
            defer gpa.free(path);
            repo.dir.deleteFile(io, path) catch |err| if (err != error.FileNotFound) {
                return err;
            };
            try repo.writeFile(io, path, before_files.items[before_i]);
        }
        _ = ops.writeCommitGraph(gpa, io, &db, &.{head}, .{ .split = mode, .max_commits = 2, .changed_paths = .{} }) catch |err| {
            std.debug.print("write {s}: {s}\n", .{ @tagName(mode), @errorName(err) });
            return err;
        };
        try sameFile(&repo, ".git/objects/info/commit-graphs/commit-graph-chain", expected_chain);
        hashes.reset();
        var i: usize = 0;
        while (hashes.next()) |name| : (i += 1) {
            const path = try gpa.print(".git/objects/info/commit-graphs/graph-{s}.graph", .{name});
            defer gpa.free(path);
            try sameFile(&repo, path, expected_files.items[i]);
        }
        try repo.exec(io, &.{ "commit-graph", "verify" });
        var parsed = (try graph.Graph.open(gpa, io, &.{db.objectsDirectory()}, .sha1)).?;
        defer parsed.deinit();
        parsed.verify() catch |err| {
            std.debug.print("verify {s}: {s}\n", .{ @tagName(mode), @errorName(err) });
            return err;
        };
        try std.testing.expect((try parsed.find(head)) != null);
    }
}

const midx = @import("../odb/midx.zig");
const bitmaps = @import("../odb/bitmap.zig");
const bitmap_store = @import("../odb/bitmap/reachability.zig");
const object_walk = @import("../walk/object/walk.zig");
const pack_mod = @import("../odb/pack.zig");
const repo_mod = @import("../repo/repo.zig");

fn linearCommit(repo: *testgit.Repo, n: usize) !void {
    var text: [64]u8 = undefined;
    try repo.writeFile(io, "file", try std.mem.print(&text, "contents {d}\n", .{n}));
    try repo.exec(io, &.{ "add", "file" });
    try testgit.setDate(&repo.isolated.?, 1_700_000_000 + @as(i64, @intCast(n)));
    try repo.exec(io, &.{ "commit", "-q", "-m", try std.mem.print(&text, "commit {d}", .{n}) });
}

fn bitmapPath(repo: *testgit.Repo, prefix: []const u8) ![]u8 {
    const dir = try repo.dir.openDir(io, ".git/objects/pack", .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    while (try it.next(io)) |entry| if (std.mem.startsWith(u8, entry.name, prefix) and std.mem.endsWith(u8, entry.name, ".bitmap")) {
        return gpa.print(".git/objects/pack/{s}", .{entry.name});
    };
    return error.TestUnexpectedResult;
}

test "a split commit graph is written on an alternate's layers, which are neither merged nor copied, as git writes it" {
    var lender = try testgit.Repo.init(gpa, io, &.{});
    defer lender.deinit();
    for (0..2) |n| try linearCommit(&lender, n);
    try lender.exec(io, &.{ "commit-graph", "write", "--reachable", "--split" });
    const head = try lender.line(io, &.{ "rev-parse", "HEAD" });
    defer gpa.free(head);
    const lent = try lender.dir.realPathFileAlloc(io, ".git/objects", gpa);
    defer gpa.free(lent);
    var repo = try testgit.Repo.init(gpa, io, &.{});
    defer repo.deinit();
    {
        const git_dir = try repo.gitDir(io);
        defer git_dir.close(io);
        var db = try odb.Odb.open(gpa, io, git_dir, .sha1, .{});
        defer db.deinit(io);
        try db.addAlternate(io, lent);
    }
    try repo.exec(io, &.{ "reset", "-q", "--hard", head });
    try linearCommit(&repo, 2);
    try repo.exec(io, &.{ "commit-graph", "write", "--reachable", "--split" });
    try linearCommit(&repo, 3);
    var git = try testgit.Repo.copyOf(gpa, io, &repo);
    defer git.deinit();
    try git.exec(io, &.{ "commit-graph", "write", "--reachable", "--split" });

    var native = try repo_mod.Repository.open(gpa, io, repo.dir, .{});
    defer native.deinit(io);
    _ = (try ops.writeCommitGraph(gpa, io, native.objectDatabase(), &.{try tip(&repo, .sha1)}, .{ .split = .merge })).?;
    const chain = ".git/objects/info/commit-graphs/commit-graph-chain";
    const theirs = try git.readFile(io, chain);
    defer gpa.free(theirs);
    try sameFile(&repo, chain, theirs);
    var layers = std.mem.tokenizeScalar(u8, theirs, '\n');
    var path: [96]u8 = undefined;
    try expect.failure(error.FileNotFound, repo.dir.access(io, try std.mem.print(&path, ".git/objects/info/commit-graphs/graph-{s}.graph", .{layers.next().?}), .{}));
    const upper = try std.mem.print(&path, ".git/objects/info/commit-graphs/graph-{s}.graph", .{layers.next().?});
    const written = try git.readFile(io, upper);
    defer gpa.free(written);
    try sameFile(&repo, upper, written);
    try expect.equal(@as(?[]const u8, null), layers.next());
    try repo.exec(io, &.{ "commit-graph", "verify" });
}

test "MIDX object selection, RIDX, BTMP and its bitmap agree byte for byte with git" {
    // The MIDX bitmap and its lookup table as git writes them from 2.43 on.
    var repo = try testgit.Repo.init(gpa, io, &.{});
    defer repo.deinit();
    for (0..18) |n| {
        try linearCommit(&repo, n);
        if (n % 6 == 5) try repo.exec(io, &.{ "repack", "-q", "-d" });
    }
    const git_dir = try repo.gitDir(io);
    defer git_dir.close(io);
    var db = try odb.Odb.open(gpa, io, git_dir, .sha1, .{});
    defer db.deinit(io);
    const head = try tip(&repo, .sha1);
    try repo.exec(io, &.{ "multi-pack-index", "write" });
    const plain = try repo.readFile(io, ".git/objects/pack/multi-pack-index");
    defer gpa.free(plain);
    try db.objectsDirectory().deleteFile(io, "pack/multi-pack-index");
    _ = try ops.writeMidx(gpa, io, &db, .{});
    try sameFile(&repo, ".git/objects/pack/multi-pack-index", plain);
    try repo.exec(io, &.{ "multi-pack-index", "verify" });
    try db.objectsDirectory().deleteFile(io, "pack/multi-pack-index");
    for ([_]bool{ false, true }) |lookup| {
        const config: []const u8 = if (lookup) "pack.writeBitmapLookupTable=true" else "pack.writeBitmapLookupTable=false";
        try repo.exec(io, &.{ "-c", config, "multi-pack-index", "write", "--bitmap" });
        const expected = try repo.readFile(io, ".git/objects/pack/multi-pack-index");
        defer gpa.free(expected);
        const path = try bitmapPath(&repo, "multi-pack-index-");
        defer gpa.free(path);
        const expected_bitmap = try repo.readFile(io, path);
        defer gpa.free(expected_bitmap);
        try db.objectsDirectory().deleteFile(io, "pack/multi-pack-index");
        _ = try ops.writeMidxBitmap(gpa, io, &db, .{ .tips = &.{head}, .midx_options = .{} }, .{ .lookup_table = lookup });
        try sameFile(&repo, ".git/objects/pack/multi-pack-index", expected);
        try sameFile(&repo, path, expected_bitmap);
        try repo.exec(io, &.{ "multi-pack-index", "verify" });
        try repo.exec(io, &.{ "rev-list", "--test-bitmap", "HEAD" });
        const count = try object_walk.countObjects(gpa, io, &db, &.{head}, &.{});
        try expect.equal(@as(u64, 18), count.commits);
        try expect.equal(@as(u64, 54), count.total());
        try std.testing.expect(db.stats.bitmap_hits > 0);
        try db.objectsDirectory().deleteFile(io, "pack/multi-pack-index");
        try repo.dir.deleteFile(io, path);
    }
}

test "pack bitmap bytes, XORs, hashes, lookup table and accelerated counts agree with git" {
    for ([_]bool{ false, true }) |lookup| {
        var repo = try testgit.Repo.init(gpa, io, &.{});
        defer repo.deinit();
        for (0..24) |n| try linearCommit(&repo, n);
        const config: []const u8 = if (lookup) "pack.writeBitmapLookupTable=true" else "pack.writeBitmapLookupTable=false";
        try repo.exec(io, &.{ "-c", config, "repack", "-q", "-a", "-d", "-b" });
        const path = try bitmapPath(&repo, "pack-");
        defer gpa.free(path);
        const expected = try repo.readFile(io, path);
        defer gpa.free(expected);
        const git_dir = try repo.gitDir(io);
        defer git_dir.close(io);
        var db = try odb.Odb.open(gpa, io, git_dir, .sha1, .{});
        defer db.deinit(io);
        const head = try tip(&repo, .sha1);
        const pack_name = std.Io.Dir.path.basename(path);
        try repo.dir.deleteFile(io, path);
        try ops.writePackBitmap(gpa, io, &db, .{ .pack_name = pack_name[0 .. pack_name.len - 7], .tips = &.{head} }, .{ .lookup_table = lookup });
        // git writes these bytes from 2.55 on; every git reads them.
        try sameFile(&repo, path, expected);
        try repo.exec(io, &.{ "rev-list", "--test-bitmap", "HEAD" });
        var store = (try bitmap_store.Store.open(gpa, io, db.objectsDirectory(), .sha1)).?;
        defer store.deinit();
        const head_words = (try store.reach(gpa, head)).?;
        defer gpa.free(head_words);
        try expect.equal(@as(u64, 72), bitmaps.count(head_words, null));
        const old_text = try repo.line(io, &.{ "rev-parse", "HEAD~7" });
        defer gpa.free(old_text);
        const old = try Oid.parse(.sha1, old_text);
        try expect.equal(@as(u64, 7), try object_walk.countCommits(gpa, io, &db, &.{head}, &.{old}));
        const counts = try object_walk.countObjects(gpa, io, &db, &.{head}, &.{old});
        try expect.equal(@as(u64, 21), counts.total());
        var missing = try object_walk.missing(gpa, io, &db, &.{head}, .{ .exclude = &.{old} });
        defer missing.deinit();
        try expect.equal(@as(usize, 21), missing.entries.len);
        const expected_objects = try repo.run(io, &.{ "rev-list", "--objects", "HEAD", "^HEAD~7" });
        defer gpa.free(expected_objects);
        var set: Oid.Set = .empty;
        defer set.deinit(gpa);
        var lines = std.mem.tokenizeScalar(u8, expected_objects, '\n');
        while (lines.next()) |line| try set.put(gpa, try Oid.parse(.sha1, line[0..40]), {});
        for (missing.entries) |entry| try std.testing.expect(set.contains(entry.oid));
        try std.testing.expect(db.stats.bitmap_hits >= 3);
        // A new commit outside the bitmap takes the ordinary walk.
        try linearCommit(&repo, 24);
        const next = try tip(&repo, .sha1);
        const hits = db.stats.bitmap_hits;
        try expect.equal(@as(u64, 25), try object_walk.countCommits(gpa, io, &db, &.{next}, &.{}));
        try expect.equal(hits, db.stats.bitmap_hits);
    }
}

test "MIDX repack and expire retain kept packs and match git's two-step semantics" {
    for ([_]bool{ false, true }) |kept| {
        var repo = try testgit.Repo.init(gpa, io, &.{});
        defer repo.deinit();
        for (0..12) |n| {
            try linearCommit(&repo, n);
            if (n % 4 == 3) try repo.exec(io, &.{ "repack", "-q", "-d" });
        }
        try repo.exec(io, &.{ "multi-pack-index", "write" });
        const git_dir = try repo.gitDir(io);
        defer git_dir.close(io);
        var db = try odb.Odb.open(gpa, io, git_dir, .sha1, .{});
        defer db.deinit(io);
        const dir = try db.objectsDirectory().openDir(io, "pack", .{ .iterate = true });
        defer dir.close(io);
        var before = (try midx.Index.open(gpa, io, dir, .sha1)).?;
        defer before.deinit();
        try expect.equal(@as(u32, 3), before.pack_count);
        if (kept) {
            const path = try gpa.print(".git/objects/pack/{s}.keep", .{before.packName(0).?});
            defer gpa.free(path);
            try repo.writeFile(io, path, "");
        }
        try expect.equal(@as(?pack_mod.WriteReport, null), try ops.repackMidx(gpa, io, &db, .{ .batch_size = 1 }));
        const report = (try ops.repackMidx(gpa, io, &db, .{ .pack = .{ .threads = 1 } })).?;
        try std.testing.expect(report.objects > 0);
        try repo.exec(io, &.{ "multi-pack-index", "verify" });
        _ = try ops.expireMidx(gpa, io, &db, .none);
        try repo.exec(io, &.{ "multi-pack-index", "verify" });
        var after = (try midx.Index.open(gpa, io, dir, .sha1)).?;
        defer after.deinit();
        try expect.equal(@as(u32, if (kept) 2 else 1), after.pack_count);
        const ids = try repo.run(io, &.{ "rev-list", "--objects", "--all" });
        defer gpa.free(ids);
        var lines = std.mem.tokenizeScalar(u8, ids, '\n');
        var count: usize = 0;
        while (lines.next()) |line| {
            try std.testing.expect((try after.find(try Oid.parse(.sha1, line[0..40]))) != null);
            count += 1;
        }
        try expect.equal(@as(usize, after.count), count);
        // Git sees nothing left to expire; the native expire's file set is final.
        const listing_before = try repo.run(io, &.{ "count-objects", "-v" });
        defer gpa.free(listing_before);
        try repo.exec(io, &.{ "multi-pack-index", "expire" });
        const listing_after = try repo.run(io, &.{ "count-objects", "-v" });
        defer gpa.free(listing_after);
        try std.testing.expectEqualStrings(listing_before, listing_after);
    }
}

/// The packs of `repo` whose `.idx` has no `.pack` beside it.
fn orphans(repo: *testgit.Repo) !usize {
    const dir = try repo.dir.openDir(io, ".git/objects/pack", .{ .iterate = true });
    defer dir.close(io);
    var count: usize = 0;
    var it = dir.iterate();
    while (try it.next(io)) |entry| if (std.mem.endsWith(u8, entry.name, ".idx")) {
        const path = try gpa.print("{s}.pack", .{entry.name[0 .. entry.name.len - 4]});
        defer gpa.free(path);
        dir.access(io, path, .{}) catch |err| switch (err) {
            error.FileNotFound => count += 1,
            else => |e| return e,
        };
    };
    return count;
}

test "an index whose pack is gone is left out of a MIDX, as git leaves it out, and what another pack holds is indexed there" {
    var repo = try testgit.Repo.init(gpa, io, &.{});
    defer repo.deinit();
    for (0..6) |n| {
        try linearCommit(&repo, n);
        if (n % 2 == 1) try repo.exec(io, &.{ "repack", "-q", "-d" });
    }
    const midx_path = ".git/objects/pack/multi-pack-index";
    try repo.exec(io, &.{ "multi-pack-index", "write" });
    const git_dir = try repo.gitDir(io);
    defer git_dir.close(io);
    const dir = try repo.dir.openDir(io, ".git/objects/pack", .{ .iterate = true });
    defer dir.close(io);
    {
        // The index assigns the pack objects, which the pack of everything
        // holds too by the time it goes.
        var before = (try midx.Index.open(gpa, io, dir, .sha1)).?;
        defer before.deinit();
        try repo.exec(io, &.{ "repack", "-q", "-a" });
        const gone = try gpa.print("{s}.pack", .{before.packName(0).?});
        defer gpa.free(gone);
        try dir.deleteFile(io, gone);
    }
    try expect.equal(@as(usize, 1), try orphans(&repo));
    var db = try odb.Odb.open(gpa, io, git_dir, .sha1, .{});
    defer db.deinit(io);
    _ = try ops.writeMidx(gpa, io, &db, .{});
    try repo.exec(io, &.{ "multi-pack-index", "verify" });
    {
        var after = (try midx.Index.open(gpa, io, dir, .sha1)).?;
        defer after.deinit();
        try expect.equal(@as(u32, 3), after.pack_count);
        const ids = try repo.run(io, &.{ "rev-list", "--objects", "--all" });
        defer gpa.free(ids);
        var lines = std.mem.tokenizeScalar(u8, ids, '\n');
        while (lines.next()) |line| try std.testing.expect((try after.find(try Oid.parse(.sha1, line[0..40]))) != null);
    }
    // With no earlier index, git's writer and relic's from the same packs.
    try repo.dir.deleteFile(io, midx_path);
    try repo.exec(io, &.{ "multi-pack-index", "write" });
    const expected = try repo.readFile(io, midx_path);
    defer gpa.free(expected);
    try repo.dir.deleteFile(io, midx_path);
    _ = try ops.writeMidx(gpa, io, &db, .{});
    try sameFile(&repo, midx_path, expected);
    _ = try ops.repackMidx(gpa, io, &db, .{ .pack = .{ .threads = 1 } });
    try repo.exec(io, &.{ "multi-pack-index", "verify" });
}

test "a MIDX expire cut short leaves no index without its pack, and one that ends no .promisor" {
    for ([_]bool{ true, false }) |cut| {
        var repo = try testgit.Repo.init(gpa, io, &.{});
        defer repo.deinit();
        for (0..4) |n| {
            try linearCommit(&repo, n);
            if (n % 2 == 1) try repo.exec(io, &.{ "repack", "-q", "-d" });
        }
        const git_dir = try repo.gitDir(io);
        defer git_dir.close(io);
        var db = try odb.Odb.open(gpa, io, git_dir, .sha1, .{});
        defer db.deinit(io);
        _ = try ops.writeMidx(gpa, io, &db, .{});
        const dir = try repo.dir.openDir(io, ".git/objects/pack", .{ .iterate = true });
        defer dir.close(io);
        {
            var index = (try midx.Index.open(gpa, io, dir, .sha1)).?;
            defer index.deinit();
            for (0..index.pack_count) |i| {
                const path = try gpa.print("{s}.promisor", .{index.packName(@intCast(i)).?});
                defer gpa.free(path);
                try dir.writeFile(io, .{ .sub_path = path, .data = "" });
            }
        }
        _ = (try ops.repackMidx(gpa, io, &db, .{ .pack = .{ .threads = 1 } })).?;
        if (cut) {
            // The second file it takes away refuses to go, and on Windows again
            // once it is no longer read-only.
            const plan = [_]shakedown.IoPlan.Entry{.{ .at = .{ .nth = .{ .call = .dirDeleteFile, .n = 2 } }, .fault = .{ .fail = error.AccessDenied }, .times = 2 }};
            const faults = try shakedown.FaultIo.init(gpa, io, .{ .plan = &plan });
            defer faults.deinit();
            try expect.failure(error.AccessDenied, ops.expireMidx(gpa, faults.io(), &db, .none));
            try expect.equal(@as(usize, 0), try orphans(&repo));
            _ = try ops.writeMidx(gpa, io, &db, .{});
        } else {
            try expect.equal(@as(u32, 2), try ops.expireMidx(gpa, io, &db, .none));
            var it = dir.iterate();
            while (try it.next(io)) |entry| try std.testing.expect(!std.mem.endsWith(u8, entry.name, ".promisor"));
        }
        try repo.exec(io, &.{ "multi-pack-index", "verify" });
        try repo.exec(io, &.{ "fsck", "--no-progress", "--no-dangling" });
    }
}

test "configured maintenance writes full and split commit graphs and repack bitmaps" {
    var repo = try testgit.Repo.init(gpa, io, &.{});
    defer repo.deinit();
    for (0..5) |n| try linearCommit(&repo, n);
    var native = try repo_mod.Repository.open(gpa, io, repo.dir, .{});
    defer native.deinit(io);
    try expect.equal(@as(?Oid, null), try ops.writeConfiguredCommitGraph(gpa, io, &native, .fetch));
    _ = try ops.writeConfiguredCommitGraph(gpa, io, &native, .gc);
    try repo.exec(io, &.{ "commit-graph", "verify" });
    try repo.setConfig(io, "fetch.writeCommitGraph", "true");
    _ = try native.refreshConfig(io, .{});
    try linearCommit(&repo, 6);
    _ = try ops.writeConfiguredCommitGraph(gpa, io, &native, .fetch);
    try repo.exec(io, &.{ "commit-graph", "verify" });
    _ = try repack_mod.repack(gpa, io, &native, .{ .mode = .all, .delete = true, .write_bitmaps = true, .pack = .{ .threads = 2 }, .programs = null });
    _ = try ops.writeConfiguredCommitGraph(gpa, io, &native, .gc);
    try repo.exec(io, &.{ "commit-graph", "verify" });
    try repo.exec(io, &.{ "rev-list", "--test-bitmap", "HEAD" });
}

test "no commit graph is written with core.commitGraph false, by gc, a fetch or the maintenance task, as git writes none" {
    var repo = try testgit.Repo.init(gpa, io, &.{});
    defer repo.deinit();
    for (0..3) |n| try linearCommit(&repo, n);
    try repo.setConfig(io, "core.commitGraph", "false");
    try repo.setConfig(io, "fetch.writeCommitGraph", "true");
    try repo.exec(io, &.{ "gc", "-q" });
    try expect.failure(error.FileNotFound, repo.dir.access(io, ".git/objects/info/commit-graph", .{}));
    var native = try repo_mod.Repository.open(gpa, io, repo.dir, .{});
    defer native.deinit(io);
    for ([_]ops.Maintenance{ .gc, .fetch, .maintenance }) |purpose| {
        try expect.equal(@as(?Oid, null), try ops.writeConfiguredCommitGraph(gpa, io, &native, purpose));
        for ([_][]const u8{ "commit-graph", "commit-graphs" }) |name| {
            var path: [64]u8 = undefined;
            try expect.failure(error.FileNotFound, repo.dir.access(io, try std.mem.print(&path, ".git/objects/info/{s}", .{name}), .{}));
        }
    }
}

test "a pack's bitmap is written without a loose file looked for per object, its name hashes from the entries given" {
    var opened: [2]u64 = undefined;
    for ([_]usize{ 5, 40 }, &opened) |length, *count| {
        var repo = try testgit.Repo.init(gpa, io, &.{});
        defer repo.deinit();
        for (0..length) |n| try linearCommit(&repo, n);
        try repo.exec(io, &.{ "repack", "-q", "-a", "-d" });
        const git_dir = try repo.gitDir(io);
        defer git_dir.close(io);
        var db = try odb.Odb.open(gpa, io, git_dir, .sha1, .{});
        defer db.deinit(io);
        const head = try tip(&repo, .sha1);
        const listed = try db.listPacks(gpa, io, .own);
        defer gpa.free(listed);
        const name = try gpa.dupe(u8, listed[0].name);
        defer gpa.free(name);
        const faults = try shakedown.FaultIo.init(gpa, io, .{});
        defer faults.deinit();
        try ops.writePackBitmap(gpa, faults.io(), &db, .{ .pack_name = name, .tips = &.{head} }, .{});
        count.* = faults.count(.dirOpenFile);
        try repo.exec(io, &.{ "rev-list", "--test-bitmap", "HEAD" });

        // Hashes no path has: they are the entries' own.
        var collected = try object_walk.missing(gpa, io, &db, &.{head}, .{ .use_bitmaps = false });
        defer collected.deinit();
        for (collected.entries, 1..) |*entry, n| entry.* = .{ .oid = entry.oid, .hint_hash = @intCast(n) };
        try ops.writePackBitmap(gpa, io, &db, .{ .pack_name = name, .tips = &.{head}, .entries = collected.entries }, .{});
        var store = (try bitmap_store.Store.open(gpa, io, db.objectsDirectory(), .sha1)).?;
        defer store.deinit();
        for (collected.entries) |entry| {
            const at = for (store.names, 0..) |oid, i| {
                if (oid.eql(entry.oid)) break i;
            } else return error.TestUnexpectedResult;
            try expect.equal(entry.hint_hash, store.bitmap.nameHashAt(@intCast(at)));
        }
    }
    try expect.equal(opened[0], opened[1]);
}

test "bitmap commit selection past the dense region agrees byte for byte with git" {
    var repo = try testgit.Repo.init(gpa, io, &.{});
    defer repo.deinit();
    for (0..140) |n| try linearCommit(&repo, n);
    try repo.exec(io, &.{ "repack", "-q", "-a", "-d", "-b" });
    const path = try bitmapPath(&repo, "pack-");
    defer gpa.free(path);
    const expected = try repo.readFile(io, path);
    defer gpa.free(expected);
    const git_dir = try repo.gitDir(io);
    defer git_dir.close(io);
    var db = try odb.Odb.open(gpa, io, git_dir, .sha1, .{});
    defer db.deinit(io);
    const head = try tip(&repo, .sha1);
    const base = std.Io.Dir.path.basename(path);
    try repo.dir.deleteFile(io, path);
    try ops.writePackBitmap(gpa, io, &db, .{ .pack_name = base[0 .. base.len - 7], .tips = &.{head} }, .{});
    // git writes these bytes from 2.55 on; every git reads them.
    try sameFile(&repo, path, expected);
    try repo.exec(io, &.{ "rev-list", "--test-bitmap", "HEAD" });
}

test "preferred pack duplicate selection agrees byte for byte with git" {
    var repo = try testgit.Repo.init(gpa, io, &.{});
    defer repo.deinit();
    for (0..12) |n| {
        try linearCommit(&repo, n);
        if (n % 4 == 3) try repo.exec(io, &.{ "repack", "-q", "-d" });
    }
    try repo.exec(io, &.{ "repack", "-q", "-a" });
    const git_dir = try repo.gitDir(io);
    defer git_dir.close(io);
    var db = try odb.Odb.open(gpa, io, git_dir, .sha1, .{});
    defer db.deinit(io);
    const packs = try db.objectsDirectory().openDir(io, "pack", .{ .iterate = true });
    defer packs.close(io);
    var iterator = packs.iterate();
    var preferred: ?[]u8 = null;
    defer if (preferred) |p| gpa.free(p);
    while (try iterator.next(io)) |entry| if (std.mem.endsWith(u8, entry.name, ".idx")) {
        preferred = try gpa.dupe(u8, entry.name);
        break;
    };
    const arg = try gpa.print("--preferred-pack={s}", .{preferred.?});
    defer gpa.free(arg);
    try repo.exec(io, &.{ "multi-pack-index", "write", arg });
    const expected = try repo.readFile(io, ".git/objects/pack/multi-pack-index");
    defer gpa.free(expected);
    try packs.deleteFile(io, "multi-pack-index");
    _ = try ops.writeMidx(gpa, io, &db, .{ .preferred_pack = preferred.? });
    try sameFile(&repo, ".git/objects/pack/multi-pack-index", expected);
    try repo.exec(io, &.{ "multi-pack-index", "verify" });
}

test "accelerator files are deterministic across pack worker counts" {
    var repo = try testgit.Repo.init(gpa, io, &.{});
    defer repo.deinit();
    for (0..16) |n| try linearCommit(&repo, n);
    var native = try repo_mod.Repository.open(gpa, io, repo.dir, .{});
    defer native.deinit(io);
    _ = try repack_mod.repack(gpa, io, &native, .{ .mode = .all, .delete = true, .write_bitmaps = true, .pack = .{ .threads = 1 }, .programs = null });
    _ = try ops.writeConfiguredCommitGraph(gpa, io, &native, .gc);
    const graph_bytes = try repo.readFile(io, ".git/objects/info/commit-graph");
    defer gpa.free(graph_bytes);
    const path = try bitmapPath(&repo, "pack-");
    defer gpa.free(path);
    const bitmap_bytes = try repo.readFile(io, path);
    defer gpa.free(bitmap_bytes);
    _ = try repack_mod.repack(gpa, io, &native, .{ .mode = .all, .delete = true, .write_bitmaps = true, .pack = .{ .threads = 4 }, .programs = null });
    _ = try ops.writeConfiguredCommitGraph(gpa, io, &native, .gc);
    const again = try bitmapPath(&repo, "pack-");
    defer gpa.free(again);
    try std.testing.expectEqualStrings(path, again);
    try sameFile(&repo, ".git/objects/info/commit-graph", graph_bytes);
    try sameFile(&repo, path, bitmap_bytes);
    try repo.exec(io, &.{ "rev-list", "--test-bitmap", "HEAD" });
}

test "a MIDX bitmap carries the existing pack bitmap's name hash cache" {
    for ([_]hash.Kind{ .sha1, .sha256 }) |kind| {
        var repo = try testgit.Repo.init(gpa, io, if (kind == .sha1) &.{} else &.{"--object-format=sha256"});
        defer repo.deinit();
        for (0..12) |n| try linearCommit(&repo, n);
        try repo.exec(io, &.{ "repack", "-q", "-a", "-d", "-b" });
        try repo.exec(io, &.{ "multi-pack-index", "write", "--bitmap" });
        const path = try bitmapPath(&repo, "multi-pack-index-");
        defer gpa.free(path);
        const expected = try repo.readFile(io, path);
        defer gpa.free(expected);
        try repo.dir.deleteFile(io, path);
        try repo.dir.deleteFile(io, ".git/objects/pack/multi-pack-index");
        const dir = try repo.gitDir(io);
        defer dir.close(io);
        var db = try odb.Odb.open(gpa, io, dir, kind, .{ .use_bitmaps = false });
        defer db.deinit(io);
        const head = try tip(&repo, kind);
        _ = try ops.writeMidxBitmap(gpa, io, &db, .{ .tips = &.{head}, .midx_options = .{} }, .{});
        try sameFile(&repo, path, expected);
        try repo.exec(io, &.{ "rev-list", "--test-bitmap", "HEAD" });
    }
}

test "merged split layers are marked at the write time before an older expiry cutoff" {
    var repo = try testgit.Repo.init(gpa, io, &.{});
    defer repo.deinit();
    for (0..3) |n| try linearCommit(&repo, n);
    try repo.exec(io, &.{ "commit-graph", "write", "--reachable", "--split" });
    const chain = try repo.readFile(io, ".git/objects/info/commit-graphs/commit-graph-chain");
    defer gpa.free(chain);
    const path = try gpa.print(".git/objects/info/commit-graphs/graph-{s}.graph", .{std.mem.trim(u8, chain, "\n")});
    defer gpa.free(path);
    const fs = @import("../fs/fs.zig");
    try fs.setTimestamps(io, repo.dir, path, .{ .modify_timestamp = .{ .new = .{ .nanoseconds = 0 } } });
    try linearCommit(&repo, 3);
    const dir = try repo.gitDir(io);
    defer dir.close(io);
    var db = try odb.Odb.open(gpa, io, dir, .sha1, .{});
    defer db.deinit(io);
    const head = try tip(&repo, .sha1);
    _ = try ops.writeCommitGraph(gpa, io, &db, &.{head}, .{ .split = .replace, .expire_time = .fromNanoseconds(std.time.ns_per_s), .now = .fromNanoseconds(100 * std.time.ns_per_s) });
    try repo.dir.access(io, path, .{});
    try expect.equal(100, (try repo.dir.statFile(io, path, .{})).mtime.toSeconds());
    // Git marks the layer too, at its own time, so an older cutoff preserves
    // it. A cutoff of `@1` with no zone is approxidate's, the 1st of this
    // month at this time of day: on the 1st, no older than git's mark.
    try fs.setTimestamps(io, repo.dir, path, .{ .modify_timestamp = .{ .new = .{ .nanoseconds = 0 } } });
    // the chain is read-only, as git leaves it
    try repo.dir.deleteFile(io, ".git/objects/info/commit-graphs/commit-graph-chain");
    try repo.writeFile(io, ".git/objects/info/commit-graphs/commit-graph-chain", chain);
    try repo.exec(io, &.{ "commit-graph", "write", "--reachable", "--split=replace", "--expire-time=@1 +0000" });
    try repo.dir.access(io, path, .{});
    try std.testing.expect((try repo.dir.statFile(io, path, .{})).mtime.toSeconds() > 1);
}

test "an unchanged MIDX bitmap is retained even when bitmap configuration changes" {
    var repo = try testgit.Repo.init(gpa, io, &.{});
    defer repo.deinit();
    for (0..5) |n| try linearCommit(&repo, n);
    try repo.exec(io, &.{ "repack", "-q", "-a", "-d" });
    try repo.exec(io, &.{ "-c", "pack.writeBitmapLookupTable=false", "multi-pack-index", "write", "--bitmap" });
    const path = try bitmapPath(&repo, "multi-pack-index-");
    defer gpa.free(path);
    const expected = try repo.readFile(io, path);
    defer gpa.free(expected);
    try repo.exec(io, &.{ "-c", "pack.writeBitmapLookupTable=true", "multi-pack-index", "write", "--bitmap" });
    try sameFile(&repo, path, expected);
    const dir = try repo.gitDir(io);
    defer dir.close(io);
    var db = try odb.Odb.open(gpa, io, dir, .sha1, .{ .use_bitmaps = false });
    defer db.deinit(io);
    const head = try tip(&repo, .sha1);
    _ = try ops.writeMidxBitmap(gpa, io, &db, .{ .tips = &.{head}, .midx_options = .{} }, .{ .lookup_table = true });
    try sameFile(&repo, path, expected);
}

test "a bitmap whose pack has disappeared is refused instead of answering phantom objects" {
    var repo = try testgit.Repo.init(gpa, io, &.{});
    defer repo.deinit();
    for (0..3) |n| try linearCommit(&repo, n);
    try repo.exec(io, &.{ "repack", "-q", "-a", "-d", "-b" });
    const bitmap_path = try bitmapPath(&repo, "pack-");
    defer gpa.free(bitmap_path);
    const pack_path = try gpa.print("{s}.pack", .{bitmap_path[0 .. bitmap_path.len - 7]});
    defer gpa.free(pack_path);
    try repo.dir.deleteFile(io, pack_path);
    const objects = try repo.dir.openDir(io, ".git/objects", .{ .iterate = true });
    defer objects.close(io);
    try expect.failure(error.CorruptReachabilityBitmap, bitmap_store.Store.open(gpa, io, objects, .sha1));
}

test "MIDX bitmap discovery preserves filesystem refusals for its packs" {
    var repo = try testgit.Repo.init(gpa, io, &.{});
    defer repo.deinit();
    for (0..3) |n| try linearCommit(&repo, n);
    try repo.exec(io, &.{ "repack", "-q", "-a", "-d" });
    try repo.exec(io, &.{ "multi-pack-index", "write", "--bitmap" });
    const objects = try repo.dir.openDir(io, ".git/objects", .{ .iterate = true });
    defer objects.close(io);
    const faults = try shakedown.FaultIo.init(gpa, io, .{});
    defer faults.deinit();
    const refused_io = faults.io();
    for ([_]std.Io.Dir.AccessError{ error.AccessDenied, error.InputOutput, error.Canceled }) |err| {
        const plan = [_]shakedown.IoPlan.Entry{.{ .at = .{ .nth = .{ .call = .dirAccess, .n = 1 } }, .fault = .{ .fail = err }, .times = 0 }};
        try faults.setPlan(&plan);
        try expect.failure(err, bitmap_store.Store.open(gpa, refused_io, objects, .sha1));
    }
}

const describe_mod = @import("../rev_walk/describe.zig");

/// A multi-pack index's bytes with its trailing checksum taken again.
fn resealMidx(bytes: []u8) void {
    var hasher: hash.Hasher = .init(.sha1);
    hasher.update(bytes[0 .. bytes.len - 20]);
    @memcpy(bytes[bytes.len - 20 ..], hasher.final().raw());
}

/// The PNAM chunk of a multi-pack index: where its names begin.
fn packNamesAt(bytes: []const u8) usize {
    var i: usize = 0;
    while (true) : (i += 1) {
        const row = bytes[12 + i * 12 ..][0..12];
        if (std.mem.eql(u8, row[0..4], "PNAM")) return @intCast(std.mem.readInt(u64, row[4..12], .big));
    }
}

test "a MIDX naming a path outside its pack directory is no index, and expire removes nothing by it" {
    var repo = try testgit.Repo.init(gpa, io, &.{});
    defer repo.deinit();
    // Two packs and a third holding everything: the first two are left
    // with nothing assigned, which is what expire removes.
    for (0..8) |n| {
        try linearCommit(&repo, n);
        if (n % 4 == 3) try repo.exec(io, &.{ "repack", "-q", "-d" });
    }
    try repo.exec(io, &.{ "repack", "-q", "-a" });
    try repo.exec(io, &.{ "multi-pack-index", "write" });
    const midx_path = ".git/objects/pack/multi-pack-index";
    const bytes = try repo.readFile(io, midx_path);
    defer gpa.free(bytes);
    var index = try midx.Index.parse(gpa, .sha1, try gpa.dupe(u8, bytes));
    defer index.deinit();
    const counts = try gpa.alloc(u32, index.pack_count);
    defer gpa.free(counts);
    @memset(counts, 0);
    for (0..index.count) |i| counts[(try index.locate(@intCast(i))).pack] += 1;
    const empty = std.mem.findScalar(u32, counts, 0).?;

    // That pack's name, of the same length, made a path two levels up.
    var at = packNamesAt(bytes);
    for (0..empty) |_| at = std.mem.findScalarPos(u8, bytes, at, 0).? + 1;
    const len = std.mem.findScalarPos(u8, bytes, at, 0).? - at;
    const name = "../../" ++ @as([39]u8, @splat('v')) ++ ".idx";
    try expect.equal(name.len, len);
    @memcpy(bytes[at..][0..len], name);
    resealMidx(bytes);
    try repo.dir.deleteFile(io, midx_path);
    try repo.writeFile(io, midx_path, bytes);
    for ([_][]const u8{ ".pack", ".idx", ".rev", ".bitmap" }) |extension| {
        const victim = try gpa.print(".git/{s}{s}", .{ &@as([39]u8, @splat('v')), extension });
        defer gpa.free(victim);
        try repo.writeFile(io, victim, "keep me");
    }

    const git_dir = try repo.gitDir(io);
    defer git_dir.close(io);
    var db = try odb.Odb.open(gpa, io, git_dir, .sha1, .{});
    defer db.deinit(io);
    try expect.equal(@as(usize, 0), db.multiPackIndexCount());
    try expect.equal(@as(u32, 0), try ops.expireMidx(gpa, io, &db, .none));
    for ([_][]const u8{ ".pack", ".idx", ".rev", ".bitmap" }) |extension| {
        const victim = try gpa.print(".git/{s}{s}", .{ &@as([39]u8, @splat('v')), extension });
        defer gpa.free(victim);
        const kept = try repo.readFile(io, victim);
        defer gpa.free(kept);
        try std.testing.expectEqualStrings("keep me", kept);
    }
}

test "a version 1 MIDX with its pack names out of order is refused as git refuses it, and a version 2 one is read" {
    var repo = try testgit.Repo.init(gpa, io, &.{});
    defer repo.deinit();
    for (0..8) |n| {
        try linearCommit(&repo, n);
        if (n % 4 == 3) try repo.exec(io, &.{ "repack", "-q", "-d" });
    }
    const midx_path = ".git/objects/pack/multi-pack-index";
    const git_dir = try repo.gitDir(io);
    defer git_dir.close(io);
    {
        try repo.exec(io, &.{ "-c", "midx.version=2", "multi-pack-index", "write" });
        const written = try repo.readFile(io, midx_path);
        defer gpa.free(written);
        try expect.equal(@as(u8, 2), written[4]);
        var db = try odb.Odb.open(gpa, io, git_dir, .sha1, .{});
        defer db.deinit(io);
        try expect.equal(@as(usize, 1), db.multiPackIndexCount());
        try repo.dir.deleteFile(io, midx_path);
    }

    try repo.exec(io, &.{ "multi-pack-index", "write" });
    const bytes = try repo.readFile(io, midx_path);
    defer gpa.free(bytes);
    // The first two names, which are of one length, swapped.
    const first = packNamesAt(bytes);
    const len = std.mem.findScalarPos(u8, bytes, first, 0).? - first;
    var swap: [64]u8 = undefined;
    @memcpy(swap[0..len], bytes[first..][0..len]);
    @memcpy(bytes[first..][0..len], bytes[first + len + 1 ..][0..len]);
    @memcpy(bytes[first + len + 1 ..][0..len], swap[0..len]);
    resealMidx(bytes);
    try repo.dir.deleteFile(io, midx_path);
    try repo.writeFile(io, midx_path, bytes);
    repo.report_failures = false;
    try expect.failure(error.GitFailed, repo.run(io, &.{ "multi-pack-index", "verify" }));
    var db = try odb.Odb.open(gpa, io, git_dir, .sha1, .{});
    defer db.deinit(io);
    try expect.equal(@as(usize, 0), db.multiPackIndexCount());
}

test "a repository with replace refs is repacked; gc writes no commit graph while they are in use, and commit-graph write one of the parents its commits carry, as git does" {
    var repo = try testgit.Repo.init(gpa, io, &.{});
    defer repo.deinit();
    for (0..3) |n| try linearCommit(&repo, n);
    try repo.exec(io, &.{ "replace", "HEAD~1", "HEAD~2" });
    var native = try repo_mod.Repository.open(gpa, io, repo.dir, .{});
    defer native.deinit(io);
    _ = try repack_mod.repack(gpa, io, &native, .{ .mode = .all, .delete = true, .pack = .{ .threads = 1 }, .programs = null });
    // git's gc writes in its own process, replace refs followed, and
    // `commit_graph_compatible` refuses: no graph.
    try expect.equal(@as(?Oid, null), try ops.writeConfiguredCommitGraph(gpa, io, &native, .gc));
    try expect.failure(error.FileNotFound, repo.dir.access(io, ".git/objects/info/commit-graph", .{}));
    try repo.exec(io, &.{ "-c", "gc.writeCommitGraph=true", "gc", "-q" });
    try expect.failure(error.FileNotFound, repo.dir.access(io, ".git/objects/info/commit-graph", .{}));
    // `git commit-graph write` runs with them off.
    _ = try ops.writeCommitGraph(gpa, io, native.objectDatabase(), &.{try tip(&repo, .sha1)}, .{});
    try repo.exec(io, &.{ "commit-graph", "verify" });
    // git writes these generation bytes from 2.43 on.
    const ours = try repo.readFile(io, ".git/objects/info/commit-graph");
    defer gpa.free(ours);
    try repo.dir.deleteFile(io, ".git/objects/info/commit-graph");
    try repo.exec(io, &.{ "commit-graph", "write", "--reachable" });
    try sameFile(&repo, ".git/objects/info/commit-graph", ours);
}

/// Each file of `repo`'s commit-graph chain, bottom first, one after the
/// other.
fn chainBytes(repo: *testgit.Repo) ![]u8 {
    const chain = try repo.readFile(io, ".git/objects/info/commit-graphs/commit-graph-chain");
    defer gpa.free(chain);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var names = std.mem.tokenizeScalar(u8, chain, '\n');
    while (names.next()) |name| {
        const path = try gpa.print(".git/objects/info/commit-graphs/graph-{s}.graph", .{name});
        defer gpa.free(path);
        const bytes = try repo.readFile(io, path);
        defer gpa.free(bytes);
        try out.appendSlice(gpa, bytes);
    }
    return out.toOwnedSlice(gpa);
}

test "a commit graph is written without the commits that are gone, by gc from the refs alone and by a merge of layers, as git writes both" {
    for ([_]ops.Maintenance{ .gc, .maintenance }) |purpose| {
        var repo = try testgit.Repo.init(gpa, io, &.{});
        defer repo.deinit();
        for (0..3) |n| try linearCommit(&repo, n);
        try repo.exec(io, &.{ "checkout", "-q", "-b", "topic" });
        for (3..5) |n| try linearCommit(&repo, n);
        const topic = try tip(&repo, .sha1);
        try repo.exec(io, &.{ "checkout", "-q", "main" });
        try repo.exec(io, if (purpose == .gc) &.{ "commit-graph", "write", "--reachable" } else &.{ "commit-graph", "write", "--reachable", "--split" });
        try repo.exec(io, &.{ "branch", "-q", "-D", "topic" });
        try repo.exec(io, &.{ "reflog", "expire", "--expire=now", "--all" });
        try repo.exec(io, &.{ "prune", "--expire=now" });
        // Enough new commits for the layer to be merged into the next.
        for (5..8) |n| try linearCommit(&repo, n);
        var theirs = try testgit.Repo.copyOf(gpa, io, &repo);
        defer theirs.deinit();
        try theirs.exec(io, if (purpose == .gc) &.{ "commit-graph", "write", "--reachable" } else &.{ "commit-graph", "write", "--reachable", "--split" });
        var native = try repo_mod.Repository.open(gpa, io, repo.dir, .{});
        defer native.deinit(io);
        _ = try ops.writeConfiguredCommitGraph(gpa, io, &native, purpose);
        try repo.exec(io, &.{ "commit-graph", "verify" });
        const single = ".git/objects/info/commit-graph";
        const expected = if (purpose == .gc) try theirs.readFile(io, single) else try chainBytes(&theirs);
        defer gpa.free(expected);
        const actual = if (purpose == .gc) try repo.readFile(io, single) else try chainBytes(&repo);
        defer gpa.free(actual);
        try expect.equalSlices(u8, expected, actual);
        var parsed = (try graph.Graph.open(gpa, io, &.{native.objectDatabase().objectsDirectory()}, .sha1)).?;
        defer parsed.deinit();
        try expect.equal(@as(u32, 6), parsed.count);
        try expect.equal(@as(?u32, null), try parsed.find(topic));
        // A write that keeps what the graph held leaves out what is gone too.
        _ = try ops.writeCommitGraph(gpa, io, native.objectDatabase(), &.{try tip(&repo, .sha1)}, .{});
        try repo.exec(io, &.{ "commit-graph", "verify" });
    }
}

test "a split commit-graph write opens as many objects however long the history below it" {
    var opened: [2]u64 = undefined;
    for ([_]usize{ 10, 40 }, &opened) |length, *count| {
        var repo = try testgit.Repo.init(gpa, io, &.{});
        defer repo.deinit();
        for (0..length) |n| try linearCommit(&repo, n);
        try repo.exec(io, &.{ "commit-graph", "write", "--reachable", "--split" });
        try linearCommit(&repo, length);
        const head = try tip(&repo, .sha1);
        const git_dir = try repo.gitDir(io);
        defer git_dir.close(io);
        var db = try odb.Odb.open(gpa, io, git_dir, .sha1, .{});
        defer db.deinit(io);
        const faults = try shakedown.FaultIo.init(gpa, io, .{});
        defer faults.deinit();
        const written = (try ops.writeCommitGraph(gpa, faults.io(), &db, &.{head}, .{ .split = .merge })).?;
        count.* = faults.count(.dirOpenFile);
        try repo.exec(io, &.{ "commit-graph", "verify" });
        var parsed = (try graph.Graph.open(gpa, io, &.{db.objectsDirectory()}, .sha1)).?;
        defer parsed.deinit();
        try expect.equal(@as(u32, 1), parsed.local_count);
        try expect.equal(@as(u32, @intCast(length + 1)), parsed.count);
        try parsed.verify();
        // With nothing new, the chain is the one there is.
        try std.testing.expect(written.eql((try ops.writeCommitGraph(gpa, io, &db, &.{head}, .{ .split = .merge })).?));
    }
    try expect.equal(opened[0], opened[1]);
}

/// `parent`'s child, or a first commit, committed at `date` as it stands.
fn commitDated(repo: *testgit.Repo, date: []const u8, parent: ?[]const u8) ![]u8 {
    const tree = try repo.line(io, &.{ "rev-parse", "HEAD^{tree}" });
    defer gpa.free(tree);
    const above = if (parent) |p| try gpa.print("parent {s}\n", .{p}) else try gpa.dupe(u8, "");
    defer gpa.free(above);
    const text = try gpa.print("tree {s}\n{s}author a <a@b> 1 +0000\ncommitter a <a@b> {s} +0000\n\ndated\n", .{ tree, above, date });
    defer gpa.free(text);
    const named = try repo.runInput(io, &.{ "hash-object", "-t", "commit", "-w", "--stdin", "--literally" }, text);
    defer gpa.free(named);
    return gpa.dupe(u8, std.mem.trim(u8, named, "\n"));
}

test "a commit dated before 1970 is in the commit graph as git writes it" {
    for ([_][]const u8{ "-5", "-1" }) |date| {
        var repo = try testgit.Repo.init(gpa, io, &.{});
        defer repo.deinit();
        try linearCommit(&repo, 0);
        const early = try commitDated(&repo, date, null);
        defer gpa.free(early);
        const child = try commitDated(&repo, "1700000000", early);
        defer gpa.free(child);
        try repo.exec(io, &.{ "update-ref", "refs/heads/early", child });
        var native = try repo_mod.Repository.open(gpa, io, repo.dir, .{});
        defer native.deinit(io);
        _ = try ops.writeConfiguredCommitGraph(gpa, io, &native, .gc);
        const path = ".git/objects/info/commit-graph";
        const ours = try repo.readFile(io, path);
        defer gpa.free(ours);
        var parsed = try graph.Graph.parse(gpa, .sha1, try gpa.dupe(u8, ours));
        defer parsed.deinit();
        try expect.equal(@as(u32, 3), parsed.count);
        const position = (try parsed.find(try Oid.parse(.sha1, child))).?;
        try expect.equal(@as(u32, 2), try parsed.levelAt(position));
        // The child of the last second there is has no later date to take:
        // git's wraps to zero.
        if (std.mem.eql(u8, date, "-1")) {
            try expect.equal(@as(?u64, std.math.maxInt(u64)), (try parsed.commitAt(position)).generation);
            continue;
        }
        try repo.dir.deleteFile(io, path);
        try repo.exec(io, &.{ "commit-graph", "write", "--reachable" });
        try sameFile(&repo, path, ours);
    }
}

test "a commit graph or MIDX that does not read is replaced by the writers, and describe --contains reads past it" {
    var repo = try testgit.Repo.init(gpa, io, &.{});
    defer repo.deinit();
    for (0..6) |n| {
        try linearCommit(&repo, n);
        if (n % 3 == 2) try repo.exec(io, &.{ "repack", "-q", "-d" });
    }
    try repo.exec(io, &.{ "tag", "v1", "HEAD~3" });
    // git dies on the damaged files below, so its answer is taken first.
    const expected = try repo.run(io, &.{ "describe", "--contains", "HEAD~4" });
    defer gpa.free(expected);
    try repo.exec(io, &.{ "commit-graph", "write", "--reachable" });
    try repo.exec(io, &.{ "multi-pack-index", "write" });
    for ([_][]const u8{ ".git/objects/info/commit-graph", ".git/objects/pack/multi-pack-index" }) |path| {
        const bytes = try repo.readFile(io, path);
        defer gpa.free(bytes);
        // The version byte, which no release reads.
        bytes[4] = 0x7f;
        try repo.dir.deleteFile(io, path);
        try repo.writeFile(io, path, bytes);
    }

    var native = try repo_mod.Repository.open(gpa, io, repo.dir, .{});
    defer native.deinit(io);
    const named = try describe_mod.describe(gpa, io, &native, "HEAD~4", .{ .contains = true, .grants = .none });
    defer gpa.free(named);
    try std.testing.expectEqualStrings(std.mem.trimEnd(u8, expected, "\n"), named);
    _ = try ops.writeConfiguredCommitGraph(gpa, io, &native, .gc);
    _ = try ops.writeMidx(gpa, io, native.objectDatabase(), .{});
    try repo.exec(io, &.{ "commit-graph", "verify" });
    try repo.exec(io, &.{ "multi-pack-index", "verify" });
}

const rev_walk = @import("../walk/walk.zig");
const graph_path = ".git/objects/info/commit-graph";
const chain_path = ".git/objects/info/commit-graphs/commit-graph-chain";

/// Take every permission of `path` away. Skips where that refuses no one:
/// Windows, and root.
fn refuseReading(repo: *testgit.Repo, path: []const u8) !void {
    if (builtin.target.os.tag == .windows or std.c.getuid() == 0) return error.SkipZigTest;
    try repo.dir.setFilePermissions(io, path, @fromBackingInt(@intCast(@as(std.posix.mode_t, 0))), .{});
}

/// Put `bytes` in place of the file `path`, which git leaves read-only.
fn replaceFile(repo: *testgit.Repo, path: []const u8, bytes: []const u8) !void {
    try repo.dir.deleteFile(io, path);
    try repo.writeFile(io, path, bytes);
}

/// `HEAD`'s history as `db` walks it is the one git lists.
fn sameHistory(repo: *testgit.Repo, db: *odb.Odb) !void {
    const theirs = try repo.run(io, &.{ "rev-list", "HEAD" });
    defer gpa.free(theirs);
    var ours: std.ArrayList(u8) = .empty;
    defer ours.deinit(gpa);
    var walk: rev_walk.Walk = .init(gpa, db);
    defer walk.deinit();
    try walk.push(try tip(repo, .sha1));
    var hex: [hash.max_hex_len]u8 = undefined;
    while (try walk.next(io)) |found| try ours.print(gpa, "{s}\n", .{found.oid.hex(&hex)});
    try std.testing.expectEqualStrings(theirs, ours.items);
}

/// git's `commit-graph verify` finds fault with the file there is.
fn gitRefusesGraph(repo: *testgit.Repo) !void {
    var verified = try repo.capture(io, &.{ "commit-graph", "verify" });
    defer verified.deinit(gpa);
    try std.testing.expect(verified.code != 0);
}

/// Where the chunk `id` of a commit-graph begins.
fn graphChunkAt(bytes: []const u8, id: *const [4]u8) usize {
    var i: usize = 0;
    while (true) : (i += 1) {
        const row = bytes[8 + i * 12 ..][0..12];
        if (std.mem.eql(u8, row[0..4], id)) return @intCast(std.mem.readInt(u64, row[4..12], .big));
    }
}

test "history is walked past a commit-graph that cannot be read, as git walks it, and the reason is told" {
    var repo = try testgit.Repo.init(gpa, io, &.{});
    defer repo.deinit();
    for (0..4) |n| try linearCommit(&repo, n);
    try repo.exec(io, &.{ "commit-graph", "write", "--reachable" });
    const dir = try repo.gitDir(io);
    defer dir.close(io);
    var db = try odb.Odb.open(gpa, io, dir, .sha1, .{});
    defer db.deinit(io);
    try sameHistory(&repo, &db);
    try std.testing.expect(try db.commitGraphStatus(io) == .used);
    try refuseReading(&repo, graph_path);
    try sameHistory(&repo, &db);
    try std.testing.expect(try db.commitGraph(io) == null);
    const fault = (try db.commitGraphStatus(io)).unreadable;
    try std.testing.expect(fault.layer == null);
    try gitRefusesGraph(&repo);
    try expect.failure(fault.err, graph.Graph.open(gpa, io, &.{db.objectsDirectory()}, .sha1));

    // The writers put another in its place, whole or as a layer.
    const head = try tip(&repo, .sha1);
    _ = try ops.writeCommitGraph(gpa, io, &db, &.{head}, .{});
    try repo.exec(io, &.{ "commit-graph", "verify" });
    try std.testing.expect(try db.commitGraphStatus(io) == .used);
    try refuseReading(&repo, graph_path);
    _ = try ops.writeCommitGraph(gpa, io, &db, &.{head}, .{ .split = .merge });
    try expect.failure(error.FileNotFound, repo.dir.access(io, graph_path, .{}));
    try repo.exec(io, &.{ "commit-graph", "verify" });
    try std.testing.expect(try db.commitGraphStatus(io) == .used);
    try sameHistory(&repo, &db);
}

test "history is walked past a commit-graph that is cut short, as git walks it, and the reason is told" {
    var repo = try testgit.Repo.init(gpa, io, &.{});
    defer repo.deinit();
    for (0..4) |n| try linearCommit(&repo, n);
    try repo.exec(io, &.{ "commit-graph", "write", "--reachable" });
    const bytes = try repo.readFile(io, graph_path);
    defer gpa.free(bytes);
    const dir = try repo.gitDir(io);
    defer dir.close(io);
    var db = try odb.Odb.open(gpa, io, dir, .sha1, .{});
    defer db.deinit(io);
    for ([_]usize{ 0, 7, 100, bytes.len - 1 }) |len| {
        try replaceFile(&repo, graph_path, bytes[0..len]);
        try sameHistory(&repo, &db);
        try std.testing.expect(try db.commitGraph(io) == null);
        const fault = (try db.commitGraphStatus(io)).damaged;
        try gitRefusesGraph(&repo);
        try expect.failure(fault.err, graph.Graph.open(gpa, io, &.{db.objectsDirectory()}, .sha1));
    }
}

test "a commit-graph with a row past its own tables is passed over whole, so ancestry is answered as without it" {
    var repo = try testgit.Repo.init(gpa, io, &.{});
    defer repo.deinit();
    for (0..6) |n| try linearCommit(&repo, n);
    try repo.exec(io, &.{ "commit-graph", "write", "--reachable" });
    const bytes = try repo.readFile(io, graph_path);
    defer gpa.free(bytes);
    const head = try tip(&repo, .sha1);
    const text = try repo.line(io, &.{ "rev-parse", "HEAD~3" });
    defer gpa.free(text);
    const older = try Oid.parse(.sha1, text);
    const at = at: {
        var parsed = try graph.Graph.parse(gpa, .sha1, try gpa.dupe(u8, bytes));
        defer parsed.deinit();
        break :at (try parsed.find(older)).?;
    };
    const dir = try repo.gitDir(io);
    defer dir.close(io);
    var db = try odb.Odb.open(gpa, io, dir, .sha1, .{});
    defer db.deinit(io);
    // Its first parent; its second as a list there is no table of; and its
    // generation as a wide one there is no table of.
    const row = graphChunkAt(bytes, "CDAT") + at * 36;
    for ([_]struct { usize, u32 }{
        .{ row + 20, 77 },
        .{ row + 24, 0x8000_0000 },
        .{ graphChunkAt(bytes, "GDA2") + at * 4, 0x8000_0000 },
    }) |change| {
        const damaged = try gpa.dupe(u8, bytes);
        defer gpa.free(damaged);
        std.mem.writeInt(u32, damaged[change[0]..][0..4], change[1], .big);
        var hasher: hash.Hasher = .init(.sha1);
        hasher.update(damaged[0 .. damaged.len - 20]);
        @memcpy(damaged[damaged.len - 20 ..], hasher.final().raw());
        try replaceFile(&repo, graph_path, damaged);
        try std.testing.expect(try rev_walk.isAncestor(gpa, io, &db, .{ .ancestor = older, .descendant = head }, .{}));
        try std.testing.expect(!try rev_walk.isAncestor(gpa, io, &db, .{ .ancestor = head, .descendant = older }, .{}));
        const status = try db.commitGraphStatus(io);
        try expect.equal(@as(anyerror, error.CorruptCommitGraph), @as(anyerror, status.damaged.err));
        try expect.failure(error.CorruptCommitGraph, graph.Graph.open(gpa, io, &.{db.objectsDirectory()}, .sha1));
    }
}

test "the layers below one that cannot be read are used, as git uses them, and it is read once it can be" {
    var repo = try testgit.Repo.init(gpa, io, &.{});
    defer repo.deinit();
    for (0..3) |n| try linearCommit(&repo, n);
    try repo.exec(io, &.{ "commit-graph", "write", "--reachable", "--split=no-merge" });
    try linearCommit(&repo, 3);
    try repo.exec(io, &.{ "commit-graph", "write", "--reachable", "--split=no-merge" });
    const chain = try repo.readFile(io, chain_path);
    defer gpa.free(chain);
    var names = std.mem.tokenizeScalar(u8, chain, '\n');
    _ = names.next().?;
    const top = names.next().?;
    const top_path = try gpa.print(".git/objects/info/commit-graphs/graph-{s}.graph", .{top});
    defer gpa.free(top_path);
    // With its object gone the first commit is in the lower layer alone.
    const first = try repo.line(io, &.{ "rev-parse", "HEAD~3" });
    defer gpa.free(first);
    var path_buf: [64]u8 = undefined;
    try repo.dir.deleteFile(io, try std.mem.print(&path_buf, ".git/objects/{s}/{s}", .{ first[0..2], first[2..] }));

    const dir = try repo.gitDir(io);
    defer dir.close(io);
    var db = try odb.Odb.open(gpa, io, dir, .sha1, .{});
    defer db.deinit(io);
    try refuseReading(&repo, top_path);
    try sameHistory(&repo, &db);
    {
        var lower = (try db.commitGraph(io)).?;
        defer lower.deinit();
        try expect.equal(@as(u32, 3), lower.count);
    }
    const fault = (try db.commitGraphStatus(io)).unreadable;
    try std.testing.expect(fault.layer.?.eql(try Oid.parse(.sha1, top)));
    try expect.failure(fault.err, graph.Graph.open(gpa, io, &.{db.objectsDirectory()}, .sha1));

    try repo.dir.setFilePermissions(io, top_path, @fromBackingInt(@intCast(@as(std.posix.mode_t, 0o444))), .{});
    var whole = (try db.commitGraph(io)).?;
    defer whole.deinit();
    try expect.equal(@as(u32, 4), whole.count);
    try std.testing.expect(try db.commitGraphStatus(io) == .used);
}

test "of a single and a split commit-graph the one that reads is used, as git uses it" {
    var repo = try testgit.Repo.init(gpa, io, &.{});
    defer repo.deinit();
    for (0..3) |n| try linearCommit(&repo, n);
    try repo.exec(io, &.{ "commit-graph", "write", "--reachable" });
    const single = try repo.readFile(io, graph_path);
    defer gpa.free(single);
    try repo.exec(io, &.{ "commit-graph", "write", "--reachable", "--split=replace" });
    // git takes the single file away when it writes a split one.
    repo.dir.deleteFile(io, graph_path) catch |err| if (err != error.FileNotFound) return err;
    // With its object gone the first commit is in a graph alone.
    const first = try repo.line(io, &.{ "rev-parse", "HEAD~2" });
    defer gpa.free(first);
    var path_buf: [64]u8 = undefined;
    try repo.dir.deleteFile(io, try std.mem.print(&path_buf, ".git/objects/{s}/{s}", .{ first[0..2], first[2..] }));

    const dir = try repo.gitDir(io);
    defer dir.close(io);
    var db = try odb.Odb.open(gpa, io, dir, .sha1, .{});
    defer db.deinit(io);
    try repo.writeFile(io, graph_path, "no graph");
    try sameHistory(&repo, &db);
    try replaceFile(&repo, graph_path, single);
    try replaceFile(&repo, chain_path, "no name of a layer\n");
    try sameHistory(&repo, &db);
    try std.testing.expect((try db.commitGraphStatus(io)).damaged.layer == null);
}

test "the database says why it gives no commit-graph" {
    var repo = try testgit.Repo.init(gpa, io, &.{});
    defer repo.deinit();
    for (0..2) |n| try linearCommit(&repo, n);
    const first = try repo.line(io, &.{ "rev-parse", "HEAD~1" });
    defer gpa.free(first);
    const other = try repo.line(io, &.{ "commit-tree", "-m", "other", "HEAD^{tree}" });
    defer gpa.free(other);
    const Why = std.meta.Tag(graph.Status);
    for ([_]Why{ .absent, .used, .turned_off, .shallow, .replaced, .damaged }) |why| {
        errdefer std.log.err("{s}", .{@tagName(why)});
        switch (why) {
            .absent => {},
            .used => try repo.exec(io, &.{ "commit-graph", "write", "--reachable" }),
            .turned_off => try repo.exec(io, &.{ "config", "core.commitGraph", "false" }),
            .shallow => {
                const line = try gpa.print("{s}\n", .{first});
                defer gpa.free(line);
                try repo.writeFile(io, ".git/shallow", line);
            },
            .replaced => try repo.exec(io, &.{ "replace", first, other }),
            .damaged => try replaceFile(&repo, graph_path, "no graph"),
            .unreadable => unreachable,
        }
        var native = try repo_mod.Repository.open(gpa, io, repo.dir, .{});
        defer native.deinit(io);
        const db = native.objectDatabase();
        try expect.equal(why, std.meta.activeTag(try db.commitGraphStatus(io)));
        var given = try db.commitGraph(io);
        defer if (given) |*g| g.deinit();
        try expect.equal(why == .used, given != null);
        switch (why) {
            .turned_off => try repo.exec(io, &.{ "config", "--unset", "core.commitGraph" }),
            .shallow => try repo.dir.deleteFile(io, ".git/shallow"),
            .replaced => try repo.exec(io, &.{ "replace", "-d", first }),
            else => {},
        }
    }
}

test "a changed-path filter that does not read is computed again" {
    var repo = try testgit.Repo.init(gpa, io, &.{});
    defer repo.deinit();
    for (0..4) |n| try linearCommit(&repo, n);
    try repo.exec(io, &.{ "commit-graph", "write", "--reachable", "--changed-paths" });
    const expected = try repo.readFile(io, graph_path);
    defer gpa.free(expected);
    const damaged = try gpa.dupe(u8, expected);
    defer gpa.free(damaged);
    // Where the last commit's filter ends, past the filters.
    std.mem.writeInt(u32, damaged[graphChunkAt(damaged, "BIDX") + 3 * 4 ..][0..4], 0x7fff_ffff, .big);
    var hasher: hash.Hasher = .init(.sha1);
    hasher.update(damaged[0 .. damaged.len - 20]);
    @memcpy(damaged[damaged.len - 20 ..], hasher.final().raw());
    try replaceFile(&repo, graph_path, damaged);
    var native = try repo_mod.Repository.open(gpa, io, repo.dir, .{});
    defer native.deinit(io);
    _ = try ops.writeConfiguredCommitGraph(gpa, io, &native, .gc);
    try sameFile(&repo, graph_path, expected);
}

test "a multi-pack index and bitmaps that cannot be read stop no walk and no writer, as they stop none of git's" {
    var repo = try testgit.Repo.init(gpa, io, &.{});
    defer repo.deinit();
    for (0..6) |n| {
        try linearCommit(&repo, n);
        if (n == 2) try repo.exec(io, &.{ "repack", "-q", "-d" });
    }
    try repo.exec(io, &.{ "repack", "-q", "-d" });
    try repo.exec(io, &.{ "-c", "pack.writeBitmapLookupTable=false", "multi-pack-index", "write", "--bitmap" });
    const dir = try repo.gitDir(io);
    defer dir.close(io);
    const midx_path = ".git/objects/pack/multi-pack-index";
    const bitmap_path = try bitmapPath(&repo, "multi-pack-index-");
    defer gpa.free(bitmap_path);
    const expected_bitmap = try repo.readFile(io, bitmap_path);
    defer gpa.free(expected_bitmap);
    const head = try tip(&repo, .sha1);

    try refuseReading(&repo, bitmap_path);
    {
        try repo.exec(io, &.{ "rev-list", "--count", "--objects", "--use-bitmap-index", "HEAD" });
        var db = try odb.Odb.open(gpa, io, dir, .sha1, .{});
        defer db.deinit(io);
        try expect.equal(@as(usize, 1), db.multiPackIndexCount());
        try std.testing.expect(try db.reachabilityBitmap(io) == null);
        _ = try ops.writeMidxBitmap(gpa, io, &db, .{ .tips = &.{head}, .midx_options = .{} }, .{});
        try sameFile(&repo, bitmap_path, expected_bitmap);
    }
    try refuseReading(&repo, midx_path);
    {
        var db = try odb.Odb.open(gpa, io, dir, .sha1, .{});
        defer db.deinit(io);
        try expect.equal(@as(usize, 0), db.multiPackIndexCount());
        try sameHistory(&repo, &db);
        // With no index to go by, neither has anything to do.
        try repo.exec(io, &.{ "multi-pack-index", "expire" });
        try expect.equal(@as(u32, 0), try ops.expireMidx(gpa, io, &db, null));
        try repo.exec(io, &.{ "multi-pack-index", "repack" });
        try std.testing.expect(try ops.repackMidx(gpa, io, &db, .{}) == null);
        try std.testing.expect(try ops.writeMidx(gpa, io, &db, .{}) != null);
        try repo.exec(io, &.{ "multi-pack-index", "verify" });
        try expect.equal(@as(usize, 1), db.multiPackIndexCount());
    }
}

// The layer's input seam, whose tests nothing else reaches.
test {
    _ = @import("input.zig");
}
