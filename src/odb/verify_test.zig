//! `Odb.verify` over damaged objects and packs and the files that only make
//! reads faster, each held to what `git fsck` says of the same repository.
const std = @import("std");
const builtin = @import("builtin");
const fs = @import("../fs/fs.zig");
const shakedown = @import("shakedown");
const expect = shakedown.expect;
const testgit = @import("../testing/git.zig");
const hash = @import("../hash/hash.zig");
const odb_mod = @import("odb.zig");
const commit_graph = @import("commit_graph.zig");
const pack = @import("pack.zig");
const testing = std.testing;
const Io = std.Io;
const Oid = hash.Oid;
const Odb = odb_mod.Odb;
const gpa = testing.allocator;
const io = testing.io;

const objects = ".git/objects/";
const graph_path = objects ++ commit_graph.single_path;
const chain_path = objects ++ commit_graph.chain_path;
const midx_path = objects ++ "pack/multi-pack-index";

fn openDatabase(repo: *testgit.Repo, options: odb_mod.Options) !Odb {
    const git_dir = try repo.gitDir(io);
    defer git_dir.close(io);
    return Odb.open(gpa, io, git_dir, .sha1, options);
}

fn commitFile(repo: *testgit.Repo, n: usize) !void {
    var name: [32]u8 = undefined;
    const path = try std.mem.print(&name, "file{d}", .{n});
    try repo.writeFile(io, path, path);
    try repo.exec(io, &.{ "add", path });
    try repo.exec(io, &.{ "commit", "-q", "-m", path });
}

/// Six commits in two packs, the first with a bitmap, both with a reverse
/// index, a multi-pack index with a bitmap over them, and a commit-graph.
fn accelerated(extra_args: []const []const u8) !testgit.Repo {
    var repo = try testgit.Repo.init(gpa, io, extra_args);
    errdefer repo.deinit();
    for (0..3) |n| try commitFile(&repo, n);
    try repo.exec(io, &.{ "-c", "pack.writeReverseIndex=true", "repack", "-a", "-d", "-b", "-q" });
    for (3..6) |n| try commitFile(&repo, n);
    try repo.exec(io, &.{ "-c", "pack.writeReverseIndex=true", "repack", "-d", "-q" });
    try repo.exec(io, &.{ "multi-pack-index", "write", "--bitmap" });
    try repo.exec(io, &.{ "commit-graph", "write", "--reachable", "--changed-paths" });
    return repo;
}

/// Three commits, each in a layer of its own of a split commit-graph.
fn layered() !testgit.Repo {
    var repo = try testgit.Repo.init(gpa, io, &.{});
    errdefer repo.deinit();
    for (0..3) |n| {
        try commitFile(&repo, n);
        try repo.exec(io, &.{ "commit-graph", "write", "--reachable", "--split=no-merge" });
    }
    return repo;
}

/// The layers a split commit-graph lists.
fn layersOf(repo: *testgit.Repo) ![3]Oid {
    const list = try repo.readFile(io, chain_path);
    defer gpa.free(list);
    var layers: [3]Oid = undefined;
    var lines = std.mem.tokenizeScalar(u8, list, '\n');
    for (&layers) |*layer| layer.* = try Oid.parse(.sha1, lines.next().?);
    try testing.expect(lines.next() == null);
    return layers;
}

/// The path of a layer's file, the caller's.
fn layerFile(layer: Oid) ![]u8 {
    var path: commit_graph.LayerPath = undefined;
    return gpa.print("{s}{s}", .{ objects, commit_graph.layerPath(&path, layer) });
}

/// The first file of the pack directory whose name begins and ends so, the
/// caller's path of it.
fn packFile(repo: *testgit.Repo, prefix: []const u8, suffix: []const u8) ![]u8 {
    const dir = try repo.dir.openDir(io, objects ++ "pack", .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    while (try it.next(io)) |entry| if (std.mem.startsWith(u8, entry.name, prefix) and std.mem.endsWith(u8, entry.name, suffix)) {
        return gpa.print("{s}pack/{s}", .{ objects, entry.name });
    };
    return error.TestUnexpectedResult;
}

/// Put `bytes` in place of the file `path`, which git leaves read-only.
fn replaceFile(repo: *testgit.Repo, path: []const u8, bytes: []const u8) !void {
    try repo.dir.deleteFile(io, path);
    try repo.writeFile(io, path, bytes);
}

/// How a file is damaged: its last byte another, or its end cut off.
const Damage = enum { changed, cut };

fn damageFile(repo: *testgit.Repo, path: []const u8, how: Damage) !void {
    const bytes = try repo.readFile(io, path);
    defer gpa.free(bytes);
    bytes[bytes.len - 1] ^= 1;
    try replaceFile(repo, path, if (how == .cut) bytes[0..60] else bytes);
}

/// Where the chunk `id` begins in a file whose chunk table is at `table`.
fn chunkAt(bytes: []const u8, table: usize, id: *const [4]u8) usize {
    var i = table;
    while (true) : (i += 12) {
        if (std.mem.eql(u8, bytes[i..][0..4], id)) return @intCast(std.mem.readInt(u64, bytes[i + 4 ..][0..8], .big));
    }
}

/// Four bytes of the file `path` made `value`, under a checksum taken again.
fn resealFile(repo: *testgit.Repo, path: []const u8, at: usize, value: u32) !void {
    const bytes = try repo.readFile(io, path);
    defer gpa.free(bytes);
    try testing.expect(std.mem.readInt(u32, bytes[at..][0..4], .big) != value);
    std.mem.writeInt(u32, bytes[at..][0..4], value, .big);
    var hasher: hash.Hasher = .init(.sha1);
    hasher.update(bytes[0 .. bytes.len - 20]);
    @memcpy(bytes[bytes.len - 20 ..], hasher.final().raw());
    try replaceFile(repo, path, bytes);
}

/// `git fsck` of `repo` fails or not, and names each of `says`.
fn expectFsck(repo: *testgit.Repo, fails: bool, says: []const []const u8) !void {
    var told = try repo.capture(io, &.{ "fsck", "--no-dangling", "--no-progress" });
    defer told.deinit(gpa);
    errdefer std.debug.print("git fsck exits {d}:\n{s}\n", .{ told.code, told.stderr });
    try expect.equal(fails, told.code != 0);
    for (says) |text| try testing.expect(std.mem.find(u8, told.stderr, text) != null);
}

/// A finding a test waits for: the file by its path in the repository.
const Wanted = struct {
    file: Odb.Finding.File,
    path: []const u8,
    err: anyerror,
    object: ?Oid = null,
    layer: ?Oid = null,
};

/// `db` verifies with `wanted` at fault and nothing else.
fn expectFindings(db: *Odb, wanted: []const Wanted) !void {
    var report = try db.verify(io);
    defer report.deinit();
    errdefer for (report.findings) |found| std.debug.print("{s}: {t}\n", .{ found.path, found.err });
    try expect.equal(wanted.len, report.findings.len);
    var damaged = false;
    for (wanted) |want| {
        const found = for (report.findings) |found| {
            if (std.mem.endsWith(u8, found.path, want.path[objects.len..]) and std.meta.eql(want.object, found.object)) break found;
        } else return error.TestUnexpectedResult;
        damaged = damaged or want.file.holdsObjects();
        try expect.equal(want.file, found.file);
        try expect.equal(want.err, @as(anyerror, found.err));
        try expect.equal(want.layer == null, found.layer == null);
        if (want.layer) |layer| try testing.expect(layer.eql(found.layer.?));
        // The whole path, the objects directory's with it.
        if (builtin.target.os.tag != .windows) try testing.expect(std.mem.endsWith(u8, found.path, want.path));
    }
    try expect.equal(damaged, report.damaged);
}

/// The object `revision` names, and the path of its loose file, the
/// caller's.
fn looseObject(repo: *testgit.Repo, revision: []const u8) !struct { oid: Oid, path: []u8 } {
    const hex = try repo.line(io, &.{ "rev-parse", revision });
    defer gpa.free(hex);
    return .{ .oid = try .parse(.sha1, hex), .path = try gpa.print("{s}{s}/{s}", .{ objects, hex[0..2], hex[2..] }) };
}

/// Put `other`'s loose file in place of `path`: bytes that inflate and have
/// another name.
fn swapLoose(repo: *testgit.Repo, path: []const u8, other: []const u8) !void {
    const bytes = try repo.readFile(io, other);
    defer gpa.free(bytes);
    try replaceFile(repo, path, bytes);
}

test "a sound repository with every file that only makes reads faster is verified without a finding, as git's fsck finds none" {
    for ([_]hash.Kind{ .sha1, .sha256 }) |kind| {
        var repo = try accelerated(if (kind == .sha256) &.{"--object-format=sha256"} else &.{});
        defer repo.deinit();
        for ([_][2][]const u8{ .{ "pack-", ".rev" }, .{ "pack-", ".bitmap" }, .{ "multi-pack-index-", ".bitmap" } }) |name| {
            const path = try packFile(&repo, name[0], name[1]);
            gpa.free(path);
        }
        const git_dir = try repo.gitDir(io);
        defer git_dir.close(io);
        var db = try Odb.open(gpa, io, git_dir, kind, .{});
        defer db.deinit(io);
        try expectFindings(&db, &.{});
        try expectFsck(&repo, false, &.{});
        // And one whose generation numbers are topological levels.
        try repo.dir.deleteFile(io, graph_path);
        try repo.exec(io, &.{ "-c", "commitGraph.generationVersion=1", "commit-graph", "write", "--reachable" });
        try expectFindings(&db, &.{});
        try expectFsck(&repo, false, &.{});
        var report = try db.verify(io);
        defer report.deinit();
        try expect.equal(@as(u32, 2), report.packs);
        try expect.equal(@as(u32, 18), report.packed_objects);
    }
    var repo = try layered();
    defer repo.deinit();
    var db = try openDatabase(&repo, .{});
    defer db.deinit(io);
    try expectFindings(&db, &.{});
    try expectFsck(&repo, false, &.{});
}

test "a damaged file that only makes reads faster is a finding, as git's fsck names it, and all of them at once are" {
    var repo = try accelerated(&.{});
    defer repo.deinit();
    const rev_path = try packFile(&repo, "pack-", ".rev");
    defer gpa.free(rev_path);
    const bitmap_path = try packFile(&repo, "pack-", ".bitmap");
    defer gpa.free(bitmap_path);
    const midx_bitmap_path = try packFile(&repo, "multi-pack-index-", ".bitmap");
    defer gpa.free(midx_bitmap_path);
    // What git says of one that is changed, and of one that is cut.
    const Case = struct { wanted: Wanted, changed: []const u8, cut: []const u8 };
    const cases = [_]Case{
        .{ .wanted = .{ .file = .commit_graph, .path = graph_path, .err = error.CorruptCommitGraph }, .changed = "commit-graph", .cut = "commit-graph" },
        .{ .wanted = .{ .file = .multi_pack_index, .path = midx_path, .err = error.CorruptMultiPackIndex }, .changed = "incorrect checksum", .cut = "multi-pack-index" },
        .{ .wanted = .{ .file = .bitmap, .path = midx_bitmap_path, .err = error.BitmapChecksumMismatch }, .changed = "bitmap file", .cut = "bitmap file" },
        .{ .wanted = .{ .file = .bitmap, .path = bitmap_path, .err = error.BitmapChecksumMismatch }, .changed = "bitmap file", .cut = "bitmap file" },
        .{ .wanted = .{ .file = .reverse_index, .path = rev_path, .err = error.CorruptReverseIndex }, .changed = "rev-index", .cut = "rev-index" },
    };
    var db = try openDatabase(&repo, .{});
    defer db.deinit(io);
    for (cases) |case| for ([_]Damage{ .changed, .cut }) |how| {
        errdefer std.debug.print("{s} {t}\n", .{ case.wanted.path, how });
        const sound = try repo.readFile(io, case.wanted.path);
        defer gpa.free(sound);
        try damageFile(&repo, case.wanted.path, how);
        try expectFindings(&db, &.{case.wanted});
        try expectFsck(&repo, true, &.{if (how == .cut) case.cut else case.changed});
        try replaceFile(&repo, case.wanted.path, sound);
    };
    try expectFindings(&db, &.{});

    var every: [cases.len]Wanted = undefined;
    for (cases, &every) |case, *wanted| {
        try damageFile(&repo, case.wanted.path, .changed);
        wanted.* = case.wanted;
    }
    try expectFindings(&db, &every);
    try expectFsck(&repo, true, &.{ "commit-graph", "incorrect checksum", "bitmap file", "rev-index" });
}

test "a file that only makes reads faster and may not be read is a finding, a bitmap and a reverse index too, which git's fsck passes over" {
    if (builtin.target.os.tag == .windows or std.c.getuid() == 0) return error.SkipZigTest;
    var repo = try accelerated(&.{});
    defer repo.deinit();
    const rev_path = try packFile(&repo, "pack-", ".rev");
    defer gpa.free(rev_path);
    const bitmap_path = try packFile(&repo, "pack-", ".bitmap");
    defer gpa.free(bitmap_path);
    const midx_bitmap_path = try packFile(&repo, "multi-pack-index-", ".bitmap");
    defer gpa.free(midx_bitmap_path);
    var db = try openDatabase(&repo, .{});
    defer db.deinit(io);
    const Case = struct { file: Odb.Finding.File, path: []const u8, git: ?[]const u8 };
    for ([_]Case{
        .{ .file = .commit_graph, .path = graph_path, .git = "commit-graph" },
        .{ .file = .multi_pack_index, .path = midx_path, .git = "multi-pack-index" },
        .{ .file = .bitmap, .path = midx_bitmap_path, .git = null },
        .{ .file = .bitmap, .path = bitmap_path, .git = null },
        .{ .file = .reverse_index, .path = rev_path, .git = null },
    }) |case| {
        errdefer std.debug.print("{s}\n", .{case.path});
        try repo.dir.setFilePermissions(io, case.path, @fromBackingInt(@intCast(@as(std.posix.mode_t, 0))), .{});
        try expectFindings(&db, &.{.{ .file = case.file, .path = case.path, .err = error.AccessDenied }});
        try expectFsck(&repo, case.git != null, if (case.git) |text| &.{text} else &.{});
        try repo.dir.setFilePermissions(io, case.path, @fromBackingInt(@intCast(@as(std.posix.mode_t, 0o444))), .{});
    }
    try expectFindings(&db, &.{});
}

test "each layer at fault of a split commit-graph is a finding with its name, and so is its list" {
    var repo = try layered();
    defer repo.deinit();
    const layers = try layersOf(&repo);
    var paths: [3][]u8 = undefined;
    for (layers, &paths, 0..) |layer, *path, i| {
        errdefer for (paths[0..i]) |made| gpa.free(made);
        path.* = try layerFile(layer);
    }
    defer for (paths) |path| gpa.free(path);
    var wanted: [3]Wanted = undefined;
    for (layers, paths, &wanted) |layer, path, *want| want.* = .{ .file = .commit_graph, .path = path, .err = error.CorruptCommitGraph, .layer = layer };
    var db = try openDatabase(&repo, .{});
    defer db.deinit(io);
    for (paths, 0..) |path, i| {
        errdefer std.debug.print("layer {d}\n", .{i});
        const sound = try repo.readFile(io, path);
        defer gpa.free(sound);
        try damageFile(&repo, path, .changed);
        try expectFindings(&db, wanted[i..][0..1]);
        try expectFsck(&repo, true, &.{"commit-graph"});
        try repo.dir.deleteFile(io, path);
        try expectFindings(&db, wanted[i..][0..1]);
        try expectFsck(&repo, true, &.{"commit-graph"});
        try repo.writeFile(io, path, sound);
    }

    // One above another that does not open.
    try damageFile(&repo, paths[0], .changed);
    try damageFile(&repo, paths[2], .changed);
    try expectFindings(&db, &.{ wanted[0], wanted[2] });
    try expectFsck(&repo, true, &.{"commit-graph"});

    try replaceFile(&repo, chain_path, "no name of a layer\n");
    try expectFindings(&db, &.{.{ .file = .commit_graph, .path = chain_path, .err = error.CorruptCommitGraph }});
    try expectFsck(&repo, true, &.{"commit-graph"});
}

test "a commit-graph or a multi-pack index that says other than the objects do is a finding, as git's fsck compares them" {
    var repo = try accelerated(&.{});
    defer repo.deinit();
    try repo.dir.deleteFile(io, graph_path);
    try repo.exec(io, &.{ "-c", "commitGraph.generationVersion=1", "commit-graph", "write", "--reachable" });
    const levels = try repo.readFile(io, graph_path);
    defer gpa.free(levels);
    try repo.dir.deleteFile(io, graph_path);
    try repo.exec(io, &.{ "commit-graph", "write", "--reachable" });
    const dates = try repo.readFile(io, graph_path);
    defer gpa.free(dates);
    const midx_bytes = try repo.readFile(io, midx_path);
    defer gpa.free(midx_bytes);
    const head = try repo.line(io, &.{ "rev-parse", "HEAD" });
    defer gpa.free(head);
    const older = try repo.line(io, &.{ "rev-parse", "HEAD~3" });
    defer gpa.free(older);
    var graph = try commit_graph.Graph.parse(gpa, .sha1, try gpa.dupe(u8, dates));
    defer graph.deinit();
    const at: usize = (try graph.find(try Oid.parse(.sha1, head))).?;
    const older_at = (try graph.find(try Oid.parse(.sha1, older))).?;
    var db = try openDatabase(&repo, .{});
    defer db.deinit(io);

    // The head commit's row: its tree, its parent and its date; then its
    // corrected date, no greater than its parent's. Both have the same
    // commits, so one row is at the same place in both.
    const row = chunkAt(dates, 8, "CDAT") + at * 36;
    const level = chunkAt(levels, 8, "CDAT") + at * 36 + 28;
    const Case = struct { bytes: []const u8, at: usize, value: u32, says: []const u8 };
    for ([_]Case{
        .{ .bytes = dates, .at = row, .value = 1, .says = "root tree OID" },
        .{ .bytes = dates, .at = row + 20, .value = older_at, .says = "commit-graph parent" },
        .{ .bytes = dates, .at = row + 32, .value = 5, .says = "commit date" },
        .{ .bytes = dates, .at = chunkAt(dates, 8, "GDA2") + at * 4, .value = 0, .says = "commit-graph generation" },
        // Level one, on a parent of level five; then none among others.
        .{ .bytes = levels, .at = level, .value = 1 << 2, .says = "commit-graph generation" },
        .{ .bytes = levels, .at = level, .value = 0, .says = "both zero and non-zero" },
    }) |case| {
        errdefer std.debug.print("{s}\n", .{case.says});
        try replaceFile(&repo, graph_path, case.bytes);
        try resealFile(&repo, graph_path, case.at, case.value);
        try expectFindings(&db, &.{.{ .file = .commit_graph, .path = graph_path, .err = error.CorruptCommitGraph }});
        try expectFsck(&repo, true, &.{case.says});
    }
    try replaceFile(&repo, graph_path, dates);

    // The first object's place in its pack.
    const place = chunkAt(midx_bytes, 12, "OOFF") + 4;
    try resealFile(&repo, midx_path, place, std.mem.readInt(u32, midx_bytes[place..][0..4], .big) + 1);
    // Another checksum names another bitmap, which is not there.
    try expectFindings(&db, &.{.{ .file = .multi_pack_index, .path = midx_path, .err = error.CorruptMultiPackIndex }});
    try expectFsck(&repo, true, &.{"incorrect object offset"});
}

test "a commit-graph with a commit that is gone and a multi-pack index with a pack that is gone are findings, as git's fsck names both" {
    var repo = try accelerated(&.{});
    defer repo.deinit();
    const bitmap_path = try packFile(&repo, "pack-", ".bitmap");
    defer gpa.free(bitmap_path);
    // The pack with a bitmap: the first three commits.
    const base = bitmap_path[0 .. bitmap_path.len - ".bitmap".len];
    for ([_][]const u8{ ".idx", ".pack" }) |extension| {
        const path = try gpa.print("{s}{s}", .{ base, extension });
        defer gpa.free(path);
        try repo.dir.deleteFile(io, path);
    }
    var db = try openDatabase(&repo, .{});
    defer db.deinit(io);
    try expectFindings(&db, &.{
        .{ .file = .multi_pack_index, .path = midx_path, .err = error.CorruptMultiPackIndex },
        .{ .file = .commit_graph, .path = graph_path, .err = error.ObjectNotFound },
    });
    try expectFsck(&repo, true, &.{ "failed to load pack", "from object database for commit-graph" });
}

test "an alternate's files are checked too, as git's fsck checks them" {
    var lender = try accelerated(&.{});
    defer lender.deinit();
    var repo = try testgit.Repo.init(gpa, io, &.{});
    defer repo.deinit();
    try commitFile(&repo, 9);
    const lent = try fs.realPathAlloc(gpa, io, lender.dir, ".git/objects");
    defer gpa.free(lent);
    var db = try openDatabase(&repo, .{});
    defer db.deinit(io);
    try db.addAlternate(io, lent);
    try expectFindings(&db, &.{});
    try damageFile(&lender, graph_path, .changed);
    try damageFile(&lender, midx_path, .changed);
    var report = try db.verify(io);
    defer report.deinit();
    try expect.equal(@as(usize, 2), report.findings.len);
    for (report.findings) |found| try testing.expect(std.mem.startsWith(u8, found.path, lent));
    try expectFsck(&repo, true, &.{ "commit-graph", "incorrect checksum" });
}

test "a split commit-graph on the layers of an alternate is sound, and a layer at fault there is one finding" {
    var lender = try testgit.Repo.init(gpa, io, &.{});
    defer lender.deinit();
    for (0..2) |n| try commitFile(&lender, n);
    try lender.exec(io, &.{ "commit-graph", "write", "--reachable", "--split" });
    const head = try lender.line(io, &.{ "rev-parse", "HEAD" });
    defer gpa.free(head);
    const lent = try fs.realPathAlloc(gpa, io, lender.dir, ".git/objects");
    defer gpa.free(lent);
    var repo = try testgit.Repo.init(gpa, io, &.{});
    defer repo.deinit();
    var db = try openDatabase(&repo, .{});
    defer db.deinit(io);
    try db.addAlternate(io, lent);
    try repo.exec(io, &.{ "reset", "-q", "--hard", head });
    try commitFile(&repo, 2);
    try repo.exec(io, &.{ "commit-graph", "write", "--reachable", "--split=no-merge" });

    const list = try repo.readFile(io, chain_path);
    defer gpa.free(list);
    var lines = std.mem.tokenizeScalar(u8, list, '\n');
    const lower = try Oid.parse(.sha1, lines.next().?);
    try testing.expect(lines.next() != null);
    const lower_path = try layerFile(lower);
    defer gpa.free(lower_path);
    try expect.failure(error.FileNotFound, repo.dir.access(io, lower_path, .{}));
    try expectFindings(&db, &.{});
    try expectFsck(&repo, false, &.{});
    // And walks read it, the commits of both layers.
    try testing.expect(try db.commitGraphStatus(io) == .used);
    {
        var graph = (try db.commitGraph(io)).?;
        defer graph.deinit();
        try expect.equal(@as(u32, 3), graph.count);
        try testing.expect((try graph.find(try Oid.parse(.sha1, head))) != null);
    }

    try damageFile(&lender, lower_path, .changed);
    try expectFindings(&db, &.{.{ .file = .commit_graph, .path = lower_path, .err = error.CorruptCommitGraph, .layer = lower }});
    try expectFsck(&repo, true, &.{"commit-graph"});

    // Without the alternate the layer is nowhere, and no walk reads it on.
    try db.removeAlternate(io, lent);
    try testing.expect(try db.commitGraphStatus(io) != .used);
}

test "a commit-graph and a multi-pack index that are turned off are not checked, as git's fsck leaves them" {
    var repo = try accelerated(&.{});
    defer repo.deinit();
    try damageFile(&repo, graph_path, .changed);
    try damageFile(&repo, midx_path, .changed);
    try repo.exec(io, &.{ "config", "core.commitGraph", "false" });
    try repo.exec(io, &.{ "config", "core.multiPackIndex", "false" });
    var db = try openDatabase(&repo, .{ .use_commit_graph = false, .packing = .{ .multi_pack_index = false } });
    defer db.deinit(io);
    try expectFindings(&db, &.{});
    try expectFsck(&repo, false, &.{});
}

test "a damaged object, a damaged pack and a damaged commit-graph are each named, as git's fsck names all three" {
    var repo = try accelerated(&.{});
    defer repo.deinit();
    // A commit past the packs: its objects are loose.
    try commitFile(&repo, 6);
    const blob = try looseObject(&repo, "HEAD:file6");
    defer gpa.free(blob.path);
    const tree = try looseObject(&repo, "HEAD^{tree}");
    defer gpa.free(tree.path);
    try swapLoose(&repo, blob.path, tree.path);
    try damageFile(&repo, graph_path, .changed);

    // One byte of one object in the pack that has a bitmap, the first three
    // commits'.
    const packed_hex = try repo.line(io, &.{ "rev-parse", "HEAD:file0" });
    defer gpa.free(packed_hex);
    const packed_oid = try Oid.parse(.sha1, packed_hex);
    const bitmap_path = try packFile(&repo, "pack-", ".bitmap");
    defer gpa.free(bitmap_path);
    const base = bitmap_path[0 .. bitmap_path.len - ".bitmap".len];
    const pack_path = try gpa.print("{s}.pack", .{base});
    defer gpa.free(pack_path);
    {
        const pack_dir = try repo.dir.openDir(io, objects ++ "pack", .{});
        defer pack_dir.close(io);
        const index_name = try gpa.print("{s}.idx", .{std.Io.Dir.path.basename(base)});
        defer gpa.free(index_name);
        var index = try pack.Index.open(gpa, io, pack_dir, index_name, .{ .kind = .sha1, .max_bytes = 1 << 20 });
        defer index.deinit();
        const bytes = try repo.readFile(io, pack_path);
        defer gpa.free(bytes);
        bytes[@intCast((try index.find(packed_oid)).?.offset + 4)] ^= 1;
        try replaceFile(&repo, pack_path, bytes);
    }

    var db = try openDatabase(&repo, .{});
    defer db.deinit(io);
    try expectFindings(&db, &.{
        .{ .file = .loose_object, .path = blob.path, .object = blob.oid, .err = error.ObjectNameMismatch },
        // The pack by its own checksum, and the object in it by its name.
        .{ .file = .pack, .path = pack_path, .err = error.ChecksumMismatch },
        .{ .file = .pack, .path = pack_path, .object = packed_oid, .err = error.ChecksumMismatch },
        .{ .file = .commit_graph, .path = graph_path, .err = error.CorruptCommitGraph },
    });
    try expectFsck(&repo, true, &.{ "hash-path mismatch", packed_hex, "commit-graph" });
}

test "a damaged commit is a finding of its own and none of the commit-graph's, and the objects after it are checked" {
    var repo = try testgit.Repo.init(gpa, io, &.{});
    defer repo.deinit();
    for (0..2) |n| try commitFile(&repo, n);
    try repo.exec(io, &.{ "commit-graph", "write", "--reachable" });
    var damaged: [2]Oid = undefined;
    var paths: [2][]u8 = undefined;
    for (&damaged, &paths, [_][]const u8{ "HEAD~1", "HEAD:file1" }, 0..) |*oid, *path, name, i| {
        errdefer for (paths[0..i]) |made| gpa.free(made);
        const object = try looseObject(&repo, name);
        oid.* = object.oid;
        path.* = object.path;
    }
    defer for (paths) |path| gpa.free(path);
    const other = try looseObject(&repo, "HEAD:file0");
    defer gpa.free(other.path);
    for (paths) |path| try swapLoose(&repo, path, other.path);
    var db = try openDatabase(&repo, .{});
    defer db.deinit(io);
    try expectFindings(&db, &.{
        .{ .file = .loose_object, .path = paths[0], .object = damaged[0], .err = error.ObjectNameMismatch },
        .{ .file = .loose_object, .path = paths[1], .object = damaged[1], .err = error.ObjectNameMismatch },
    });
}

test "each copy of a loose object is checked, an alternate's too" {
    var lender = try testgit.Repo.init(gpa, io, &.{});
    defer lender.deinit();
    try commitFile(&lender, 0);
    var repo = try testgit.Repo.init(gpa, io, &.{});
    defer repo.deinit();
    try commitFile(&repo, 0);
    const lent = try fs.realPathAlloc(gpa, io, lender.dir, ".git/objects");
    defer gpa.free(lent);
    const blob = try looseObject(&lender, "HEAD:file0");
    defer gpa.free(blob.path);
    const tree = try looseObject(&lender, "HEAD^{tree}");
    defer gpa.free(tree.path);
    try swapLoose(&lender, blob.path, tree.path);
    var db = try openDatabase(&repo, .{});
    defer db.deinit(io);
    try db.addAlternate(io, lent);
    try expectFindings(&db, &.{.{ .file = .loose_object, .path = blob.path, .object = blob.oid, .err = error.ObjectNameMismatch }});
    var report = try db.verify(io);
    defer report.deinit();
    try testing.expect(std.mem.startsWith(u8, report.findings[0].path, lent));
}

test "a cancel ends a verify at each file that only makes reads faster, and a refusal does not" {
    var repo = try accelerated(&.{});
    defer repo.deinit();
    const git_dir = try repo.gitDir(io);
    defer git_dir.close(io);
    const faults = try shakedown.FaultIo.init(gpa, io, .{ .track_paths = false });
    defer faults.deinit();
    const watched = faults.io();
    var db = try Odb.open(gpa, watched, git_dir, .sha1, .{});
    defer db.deinit(watched);
    const Case = struct { suffix: []const u8, file: Odb.Finding.File, count: usize };
    for ([_]Case{
        .{ .suffix = "info/commit-graph", .file = .commit_graph, .count = 1 },
        .{ .suffix = "multi-pack-index", .file = .multi_pack_index, .count = 1 },
        // Each pack's and the multi-pack index's, one refused where there
        // is none too.
        .{ .suffix = ".bitmap", .file = .bitmap, .count = 3 },
        .{ .suffix = ".rev", .file = .reverse_index, .count = 2 },
    }) |case| for ([_]Io.File.OpenError{ error.Canceled, error.AccessDenied }) |err| {
        errdefer std.debug.print("{s} {t}\n", .{ case.suffix, err });
        const plan = [_]shakedown.IoPlan.Entry{.{ .at = .{ .nth = .{ .call = .dirOpenFile, .n = 1, .path = .{ .suffix = case.suffix } } }, .fault = .{ .fail = err }, .times = 0 }};
        try faults.setPlan(&plan);
        if (err == error.Canceled) {
            try expect.failure(error.Canceled, db.verify(watched));
            continue;
        }
        var report = try db.verify(watched);
        defer report.deinit();
        try expect.equal(case.count, report.findings.len);
        for (report.findings) |found| {
            try expect.equal(case.file, found.file);
            try expect.equal(@as(anyerror, err), @as(anyerror, found.err));
        }
    };
}

test "a verify that runs out of memory says so, and never takes it for a file at fault" {
    var repo = try accelerated(&.{});
    defer repo.deinit();
    // The commit-graph and the multi-pack index are read to their end.
    for ([_][]const u8{ ".rev", ".bitmap" }) |suffix| {
        const path = try packFile(&repo, "pack-", suffix);
        defer gpa.free(path);
        try damageFile(&repo, path, .changed);
    }
    const git_dir = try repo.gitDir(io);
    defer git_dir.close(io);
    // On one task: the counting allocator is no other's.
    var single: Io.Threaded = .init_single_threaded;
    const one = single.io();
    var failing: testing.FailingAllocator = .init(gpa, .{});
    var db = try Odb.open(failing.allocator(), one, git_dir, .sha1, .{});
    defer db.deinit(one);
    var left: usize = 0;
    while (true) : (left += 1) {
        failing.has_induced_failure = false;
        failing.fail_index = failing.alloc_index + left;
        var report = db.verify(one) catch |err| {
            try expect.equal(error.OutOfMemory, err);
            continue;
        };
        defer report.deinit();
        try expect.equal(@as(usize, 2), report.findings.len);
        if (!failing.has_induced_failure) break;
    }
    try testing.expect(left > 0);
}
