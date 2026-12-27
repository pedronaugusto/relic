const std = @import("std");
const expect = @import("shakedown").expect;
const shakedown = @import("shakedown");
const builtin = @import("builtin");
const testing = std.testing;
const Io = std.Io;
const snapshot = @import("snapshot.zig");
const repo = @import("../repo/repo.zig");
const odb = @import("../odb/odb.zig");
const object = @import("../object/object.zig");
const hash = @import("../hash/hash.zig");
const diff_mod = @import("../diff/diff.zig");
const fs = @import("../fs/fs.zig");
const testgit = @import("../testing/git.zig");

fn sourceObjects(dir: Io.Dir) ![:0]u8 {
    return dir.realPathFileAlloc(testing.io, ".git/objects", testing.allocator);
}

fn expectClosure(db: *odb.Odb, oid: hash.Oid) !void {
    try testing.expect(try db.existsOwn(testing.io, oid));
    const found = try db.read(testing.io, oid);
    defer db.allocator().free(found.bytes);
    if (found.type == .tree) {
        var tree = object.Tree.parse(db.objectFormat(), found.bytes);
        var entries = tree.iterate();
        while (try entries.next()) |entry| {
            if (entry.mode != .gitlink) try expectClosure(db, entry.oid);
        }
    } else try expect.equal(object.Type.blob, found.type);
}

fn expectFile(dir: Io.Dir, path: []const u8, expected: []const u8) !void {
    const bytes = try dir.readFileAlloc(testing.io, path, testing.allocator, .limited(1 << 20));
    defer testing.allocator.free(bytes);
    try testing.expectEqualStrings(expected, bytes);
}

test "snapshot owns unchanged nested history before a rewrite and prune" {
    const gpa = testing.allocator;
    const io = testing.io;
    var source = try testgit.Repo.init(gpa, io, &.{});
    defer source.deinit();
    try source.writeFile(io, "unchanged/deep/file", "from history\n");
    try source.writeFile(io, "changed", "before\n");
    try source.exec(io, &.{ "add", "." });
    try source.exec(io, &.{ "commit", "-qm", "original" });
    try source.exec(io, &.{ "repack", "-ad" });
    const old_blob = try source.line(io, &.{ "rev-parse", "HEAD:unchanged/deep/file" });
    defer gpa.free(old_blob);
    var private = testing.tmpDir(.{ .iterate = true });
    defer private.cleanup();
    var r = try repo.Repository.open(gpa, io, source.dir, .{});
    defer r.deinit(io);
    var first: snapshot.Snapshot = undefined;
    var second: snapshot.Snapshot = undefined;
    {
        var store = try snapshot.Store.open(gpa, io, private.dir, .{});
        defer store.deinit(io);
        first = (try store.capture(io, .{ .repository = &r }, .{ .programs = null })).snapshot;
        try source.writeFile(io, "changed", "after\n");
        try source.writeFile(io, "untracked", "new\n");
        second = (try store.capture(io, .{ .repository = &r }, .{ .programs = null })).snapshot;
    }
    // No rescue runs between the rewrite and collection. Prove the old
    // object has actually gone from the source rather than testing a grace period.
    try source.exec(io, &.{ "checkout", "--orphan", "rewritten" });
    try source.exec(io, &.{ "rm", "-rf", "." });
    try source.writeFile(io, "replacement", "new history\n");
    try source.exec(io, &.{ "add", "replacement" });
    try source.exec(io, &.{ "commit", "-qm", "replacement" });
    try source.exec(io, &.{ "reflog", "expire", "--expire=now", "--all" });
    try source.exec(io, &.{ "branch", "-D", "main" });
    try source.exec(io, &.{ "gc", "--prune=now" });
    source.report_failures = false;
    try expect.failure(error.GitFailed, source.exec(io, &.{ "cat-file", "-e", old_blob }));
    source.report_failures = true;

    // Reopening discards every in-memory shortcut; only the private
    // source is registered, so restore and diff have no alternate reader.
    var store = try snapshot.Store.open(gpa, io, private.dir, .{});
    defer store.deinit(io);
    try expect.equal(@as(usize, 1), store.db.state.sources.items.len);
    try expectClosure(&store.db, first.tree);
    try expectClosure(&store.db, second.tree);
    var dest = testing.tmpDir(.{ .iterate = true });
    defer dest.cleanup();
    _ = try store.restore(io, first, dest.dir, .{ .checkout = .{ .rules = .folder(null, null, .{ .without = &.{} }), .programs = null } });
    try expectFile(dest.dir, "unchanged/deep/file", "from history\n");
    try expectFile(dest.dir, "changed", "before\n");
    _ = try store.restore(io, second, dest.dir, .{ .from = first, .checkout = .{ .rules = .folder(null, null, .{ .without = &.{} }), .programs = null } });
    try expectFile(dest.dir, "changed", "after\n");
    try expectFile(dest.dir, "untracked", "new\n");
    var changes = try store.diff(io, first, second, .{});
    defer changes.deinit();
    try expect.equal(@as(usize, 2), changes.items.len);
    try testing.expect(changes.find("unchanged/deep/file") == null);
    try testing.expect(changes.find("changed") != null);
    try testing.expect(changes.find("untracked") != null);
}

test "snapshot follows repository membership and current ignore and attribute rules without writing it" {
    const gpa = testing.allocator;
    const io = testing.io;
    var source = try testgit.Repo.init(gpa, io, &.{});
    defer source.deinit();
    try source.writeFile(io, ".gitignore", "*.ignored\n");
    try source.writeFile(io, ".gitattributes", "*.txt text eol=lf\n");
    try source.writeFile(io, "tracked.ignored", "tracked\n");
    try source.writeFile(io, "text.txt", "staged\n");
    try source.exec(io, &.{ "add", "-f", ".", "tracked.ignored" });
    try source.exec(io, &.{ "commit", "-qm", "base" });
    try source.exec(io, &.{ "update-index", "--assume-unchanged", "text.txt" });
    try source.writeFile(io, "text.txt", "working\r\n");
    try source.writeFile(io, "omit.ignored", "ignored\n");
    try source.writeFile(io, "sub/.gitignore", "omit\n");
    try source.writeFile(io, "sub/omit", "ignored too\n");
    try source.writeFile(io, "sub/new", "included\n");
    const index_before = try source.readFile(io, ".git/index");
    defer gpa.free(index_before);
    const counts_before = try source.run(io, &.{ "count-objects", "-v" });
    defer gpa.free(counts_before);
    var r = try repo.Repository.open(gpa, io, source.dir, .{});
    defer r.deinit(io);
    var private = testing.tmpDir(.{ .iterate = true });
    defer private.cleanup();
    var store = try snapshot.Store.open(gpa, io, private.dir, .{});
    defer store.deinit(io);
    const captured = try store.capture(io, .{ .repository = &r }, .{ .programs = null });
    try expectClosure(&store.db, captured.snapshot.tree);
    var dest = testing.tmpDir(.{ .iterate = true });
    defer dest.cleanup();
    _ = try store.restore(io, captured.snapshot, dest.dir, .{ .checkout = .{ .rules = .folder(null, null, .{ .without = &.{} }), .programs = null } });
    try expectFile(dest.dir, "tracked.ignored", "tracked\n");
    try expectFile(dest.dir, "text.txt", "working\n");
    try expectFile(dest.dir, "sub/new", "included\n");
    try expect.failure(error.FileNotFound, dest.dir.access(io, "omit.ignored", .{}));
    try expect.failure(error.FileNotFound, dest.dir.access(io, "sub/omit", .{}));
    const index_after = try source.readFile(io, ".git/index");
    defer gpa.free(index_after);
    try expect.equalSlices(u8, index_before, index_after);
    const counts_after = try source.run(io, &.{ "count-objects", "-v" });
    defer gpa.free(counts_after);
    try testing.expectEqualStrings(counts_before, counts_after);
    // A previous untracked snapshot path does not become repository-tracked.
    try source.writeFile(io, "sub/.gitignore", "omit\nnew\n");
    const next = try store.capture(io, .{ .repository = &r }, .{ .programs = null });
    var changes = try store.diff(io, captured.snapshot, next.snapshot, .{});
    defer changes.deinit();
    try expect.equal(diff_mod.Status.deleted, changes.find("sub/new").?.status);
}

test "snapshot captures a plain folder incrementally and restores additions deletions and modes" {
    const gpa = testing.allocator;
    const io = testing.io;
    var folder = testing.tmpDir(.{ .iterate = true });
    defer folder.cleanup();
    try folder.dir.createDirPath(io, "nested");
    try folder.dir.writeFile(io, .{ .sub_path = ".gitignore", .data = "ignored\n" });
    try folder.dir.writeFile(io, .{ .sub_path = ".gitattributes", .data = "*.txt text eol=lf\n" });
    try folder.dir.writeFile(io, .{ .sub_path = "nested/a.txt", .data = "a\r\n" });
    try folder.dir.writeFile(io, .{ .sub_path = "removed", .data = "gone\n" });
    try folder.dir.writeFile(io, .{ .sub_path = "ignored", .data = "no\n" });
    var private = testing.tmpDir(.{ .iterate = true });
    defer private.cleanup();
    var store = try snapshot.Store.open(gpa, io, private.dir, .{});
    defer store.deinit(io);
    const first = (try store.capture(io, .{ .folder = .of(folder.dir) }, .{ .programs = null })).snapshot;
    try expectClosure(&store.db, first.tree);
    const written = store.db.stats.loose_written;
    const again = (try store.capture(io, .{ .folder = .of(folder.dir) }, .{ .programs = null })).snapshot;
    try testing.expect(first.tree.eql(again.tree));
    try expect.equal(written, store.db.stats.loose_written);
    try folder.dir.deleteFile(io, "removed");
    try folder.dir.writeFile(io, .{ .sub_path = "added", .data = "new\n" });
    const second = (try store.capture(io, .{ .folder = .of(folder.dir) }, .{ .programs = null })).snapshot;
    // One new blob and the root. The unchanged nested tree is neither
    // copied nor written again.
    try expect.equal(written + 2, store.db.stats.loose_written);
    var dest = testing.tmpDir(.{ .iterate = true });
    defer dest.cleanup();
    _ = try store.restore(io, first, dest.dir, .{ .checkout = .{ .rules = .folder(null, null, .{ .without = &.{} }), .programs = null } });
    try expectFile(dest.dir, "nested/a.txt", "a\n");
    _ = try store.restore(io, second, dest.dir, .{ .from = first, .checkout = .{ .rules = .folder(null, null, .{ .without = &.{} }), .programs = null } });
    try expectFile(dest.dir, "added", "new\n");
    try expect.failure(error.FileNotFound, dest.dir.access(io, "removed", .{}));
    try dest.dir.writeFile(io, .{ .sub_path = "added", .data = "local\n" });
    try expect.failure(error.LocalChangesWouldBeOverwritten, store.restore(io, first, dest.dir, .{ .from = second, .checkout = .{ .rules = .folder(null, null, .{ .without = &.{} }), .programs = null } }));
    _ = try store.restore(io, first, dest.dir, .{ .from = second, .force = true, .checkout = .{ .rules = .folder(null, null, .{ .without = &.{} }), .programs = null } });
    var changes = try store.diff(io, first, second, .{});
    defer changes.deinit();
    try expect.equal(@as(usize, 2), changes.items.len);
}

test "snapshot allocation failures leave no published result or lost owner" {
    const gpa = testing.allocator;
    const io = testing.io;
    var source = try testgit.Repo.init(gpa, io, &.{});
    defer source.deinit();
    try source.writeFile(io, "nested/file", "borrowed\n");
    try source.exec(io, &.{ "add", "." });
    try source.exec(io, &.{ "commit", "-qm", "base" });
    try source.exec(io, &.{ "repack", "-ad" });
    {
        var no_resize = shakedown.alloc.NoResize.init(std.testing.allocator);
        try testing.checkAllAllocationFailures(no_resize.allocator(), allocationCase, .{source.dir});
    }
}

fn allocationCase(gpa: std.mem.Allocator, source: Io.Dir) !void {
    const io = testing.io;
    var private = testing.tmpDir(.{ .iterate = true });
    defer private.cleanup();
    var dest = testing.tmpDir(.{ .iterate = true });
    defer dest.cleanup();
    var r = try repo.Repository.open(gpa, io, source, .{});
    defer r.deinit(io);
    var store = try snapshot.Store.open(gpa, io, private.dir, .{});
    defer store.deinit(io);
    const captured = try store.capture(io, .{ .repository = &r }, .{ .programs = null });
    _ = try store.restore(io, captured.snapshot, dest.dir, .{ .checkout = .{ .rules = .folder(null, null, .{ .without = &.{} }), .programs = null } });
    var changes = try store.diff(io, null, captured.snapshot, .{});
    defer changes.deinit();
}

test "snapshot plain folders keep executable modes symlinks and SHA256 names" {
    const gpa = testing.allocator;
    const io = testing.io;
    var folder = testing.tmpDir(.{ .iterate = true });
    defer folder.cleanup();
    try folder.dir.writeFile(io, .{ .sub_path = "run", .data = "executable\n" });
    if (Io.File.Permissions.has_executable_bit) {
        const file = try folder.dir.openFile(io, "run", .{});
        defer file.close(io);
        try file.setPermissions(io, .fromMode(0o755));
    }
    const symlink = if (builtin.target.os.tag != .windows) blk: {
        try folder.dir.symLink(io, "run", "link", .{});
        break :blk true;
    } else false;
    var private = testing.tmpDir(.{ .iterate = true });
    defer private.cleanup();
    var store = try snapshot.Store.open(gpa, io, private.dir, .{ .kind = .sha256 });
    defer store.deinit(io);
    const captured = try store.capture(io, .{ .folder = .of(folder.dir) }, .{ .programs = null });
    try expect.equal(hash.Kind.sha256, captured.snapshot.tree.kind);
    try expectClosure(&store.db, captured.snapshot.tree);
    var dest = testing.tmpDir(.{ .iterate = true });
    defer dest.cleanup();
    _ = try store.restore(io, captured.snapshot, dest.dir, .{ .checkout = .{ .rules = .folder(null, null, .{ .without = &.{} }), .programs = null } });
    try expectFile(dest.dir, "run", "executable\n");
    const executable = try dest.dir.openFile(io, "run", .{});
    defer executable.close(io);
    if (Io.File.Permissions.has_executable_bit) try testing.expect(fs.isExecutable((try executable.stat(io)).permissions));
    if (symlink) {
        var buf: [100]u8 = undefined;
        const len = try dest.dir.readLink(io, "link", &buf);
        try testing.expectEqualStrings("run", buf[0..len]);
    }
}

test "snapshot retains sparse tracked files absent from disk and captures present edits" {
    const gpa = testing.allocator;
    const io = testing.io;
    var source = try testgit.Repo.init(gpa, io, &.{});
    defer source.deinit();
    try source.writeFile(io, "included/file", "before\n");
    try source.writeFile(io, "excluded/deep/file", "sparse history\n");
    try source.exec(io, &.{ "add", "." });
    try source.exec(io, &.{ "commit", "-qm", "base" });
    try source.exec(io, &.{ "sparse-checkout", "init", "--cone", "--sparse-index" });
    try source.exec(io, &.{ "sparse-checkout", "set", "included" });
    try expect.failure(error.FileNotFound, source.dir.access(io, "excluded/deep/file", .{}));
    try source.writeFile(io, "included/file", "after\n");
    var r = try repo.Repository.open(gpa, io, source.dir, .{});
    defer r.deinit(io);
    var private = testing.tmpDir(.{ .iterate = true });
    defer private.cleanup();
    var store = try snapshot.Store.open(gpa, io, private.dir, .{});
    defer store.deinit(io);
    const captured = try store.capture(io, .{ .repository = &r }, .{ .programs = null });
    try expectClosure(&store.db, captured.snapshot.tree);
    try expect.equal(@as(usize, 1), store.db.state.sources.items.len);
    var dest = testing.tmpDir(.{ .iterate = true });
    defer dest.cleanup();
    _ = try store.restore(io, captured.snapshot, dest.dir, .{ .checkout = .{ .rules = .folder(null, null, .{ .without = &.{} }), .programs = null } });
    try expectFile(dest.dir, "included/file", "after\n");
    try expectFile(dest.dir, "excluded/deep/file", "sparse history\n");
}

test "snapshot reopening does not depend on the source alternate metadata" {
    const gpa = testing.allocator;
    const io = testing.io;
    var source = try testgit.Repo.init(gpa, io, &.{});
    defer source.deinit();
    try source.writeFile(io, "file", "owned\n");
    try source.exec(io, &.{ "add", "." });
    try source.exec(io, &.{ "commit", "-qm", "base" });
    var r = try repo.Repository.open(gpa, io, source.dir, .{});
    defer r.deinit(io);
    var private = testing.tmpDir(.{ .iterate = true });
    defer private.cleanup();
    try private.dir.createDirPath(io, "objects/info");
    // A legacy private store may still name the source as an alternate.
    // Opening a snapshot store must leave this unused metadata alone.
    const alternate = try sourceObjects(source.dir);
    defer gpa.free(alternate);
    try private.dir.writeFile(io, .{ .sub_path = "objects/info/alternates", .data = alternate });
    const saved = blk: {
        var store = try snapshot.Store.open(gpa, io, private.dir, .{});
        defer store.deinit(io);
        break :blk (try store.capture(io, .{ .repository = &r }, .{ .programs = null })).snapshot;
    };
    // The source's alternates now contain a cycle. Its metadata must not
    // gate opening the private objects of a completed snapshot.
    try source.writeFile(io, ".git/objects/info/alternates", ".\n");
    var store = try snapshot.Store.open(gpa, io, private.dir, .{});
    defer store.deinit(io);
    try expectClosure(&store.db, saved.tree);
    var dest = testing.tmpDir(.{ .iterate = true });
    defer dest.cleanup();
    _ = try store.restore(io, saved, dest.dir, .{ .checkout = .{ .rules = .folder(null, null, .{ .without = &.{} }), .programs = null } });
    try expectFile(dest.dir, "file", "owned\n");
}

test "a live snapshot store reads its own objects after source packs are damaged" {
    const gpa = testing.allocator;
    const io = testing.io;
    var source = try testgit.Repo.init(gpa, io, &.{});
    defer source.deinit();
    try source.writeFile(io, "file", "owned\n");
    // Larger than the pack reader's buffer: a restore cannot happen to
    // succeed because capture left the source's entire pack in memory.
    const uncached = try gpa.alloc(u8, 128 * 1024);
    defer gpa.free(uncached);
    var random = std.Random.DefaultPrng.init(0);
    random.random().bytes(uncached);
    try source.writeFile(io, "uncached", uncached);
    try source.exec(io, &.{ "add", "." });
    try source.exec(io, &.{ "commit", "-qm", "base" });
    try source.exec(io, &.{ "repack", "-ad" });
    // Git makes its packs read-only. Replace the fixture pack with an
    // identical writable file before opening it, on every platform.
    {
        const packs = try source.dir.openDir(io, ".git/objects/pack", .{ .iterate = true });
        defer packs.close(io);
        var names = packs.iterate();
        var replaced = false;
        while (try names.next(io)) |entry| {
            if (!std.mem.endsWith(u8, entry.name, ".pack")) continue;
            const bytes = try packs.readFileAlloc(io, entry.name, gpa, .limited(1 << 20));
            defer gpa.free(bytes);
            try packs.deleteFile(io, entry.name);
            try packs.writeFile(io, .{ .sub_path = entry.name, .data = bytes });
            replaced = true;
            break;
        }
        try testing.expect(replaced);
    }
    var r = try repo.Repository.open(gpa, io, source.dir, .{});
    defer r.deinit(io);
    var private = testing.tmpDir(.{ .iterate = true });
    defer private.cleanup();
    try private.dir.createDirPath(io, "objects/info");
    const alternate = try sourceObjects(source.dir);
    defer gpa.free(alternate);
    try private.dir.writeFile(io, .{ .sub_path = "objects/info/alternates", .data = alternate });
    var store = try snapshot.Store.open(gpa, io, private.dir, .{});
    defer store.deinit(io);
    const saved = (try store.capture(io, .{ .repository = &r }, .{ .programs = null })).snapshot;
    const pack_name = r.objectDatabase().state.sources.items[0].packs.items[0].name;
    const path = try gpa.print(".git/objects/pack/{s}.pack", .{pack_name});
    defer gpa.free(path);
    try source.writeFile(io, path, "damaged\n");
    var dest = testing.tmpDir(.{ .iterate = true });
    defer dest.cleanup();
    _ = try store.restore(io, saved, dest.dir, .{ .checkout = .{ .rules = .folder(null, null, .{ .without = &.{} }), .programs = null } });
    try expectFile(dest.dir, "file", "owned\n");
    try expectFile(dest.dir, "uncached", uncached);
    var changes = try store.diff(io, null, saved, .{});
    defer changes.deinit();
    try expect.equal(@as(usize, 2), changes.items.len);
}

const airlock_testing = @import("airlock.testing");

/// The call a batch ends with whatever it wrote out: Linux's data sync of each
/// file, the BSDs' plain fsync of each, and macOS's and Windows' flush of the
/// volume.
const batch_sync: airlock_testing.Call = if (builtin.target.os.tag == .linux)
    .sync_data
else if (builtin.target.os.tag.isDarwin() or builtin.target.os.tag == .windows)
    .sync_full
else
    .sync_plain;

/// Whether a batch syncs each file with a plain fsync, its full sync there:
/// the BSDs' airlock.
const plain_file_syncs = batch_sync == .sync_plain;

/// A batch syncs `files` one by one. Linux does it with a data sync each,
/// and the BSDs with a plain fsync each, their full sync; macOS and Windows
/// write each file and directory out and flush the volume once, so they
/// show at least as many writeouts as files.
fn expectFileSyncs(h: *airlock_testing.Seam, files: usize) !void {
    const tag = builtin.target.os.tag;
    if (tag == .linux) {
        try expect.equal(files, h.count(.sync_data));
    } else if (tag.isDarwin() or tag == .windows) {
        try testing.expect(h.count(.sync_writeout) >= files);
    } else {
        try expect.equal(files, h.count(.sync_plain));
    }
}

fn expectSyncOrder(h: *airlock_testing.Seam) !void {
    var trace_calls: [256]airlock_testing.Call = undefined;
    const calls = h.calls(&trace_calls);
    try testing.expect(calls.len < trace_calls.len);
    var directories_started = false;
    for (calls) |call| switch (call) {
        .sync_dir => directories_started = true,
        // the batch's last flush of the volume follows its directories
        .sync_data, .sync_writeout => try testing.expect(!directories_started),
        // where each file's full sync is a plain fsync, those come first too
        .sync_plain => if (plain_file_syncs) try testing.expect(!directories_started),
        else => {},
    };
}

fn expectDirectorySyncs(h: *airlock_testing.Seam, expected: usize) !void {
    // Only Linux syncs a directory with a call of its own; elsewhere the batch
    // writes it out with its files.
    if (builtin.target.os.tag != .linux) return;
    // Airlock retries Linux O_PATH descriptors after EBADF: the failed fsync
    // is recorded too, and each getfl identifies that recovery attempt.
    const recovered = if (builtin.target.os.tag == .linux) h.count(.getfl) else 0;
    try testing.expect(recovered <= expected);
    try expect.equal(expected + recovered, h.count(.sync_dir));
}

fn resetSyncs(h: *airlock_testing.Seam) void {
    h.setPlan(&.{});
    h.reset();
}

test "durable snapshots sync their closure and restored files before directories and success" {
    const gpa = testing.allocator;
    const h = try airlock_testing.Seam.create(gpa, testing.io, .{});
    defer h.destroy();
    const io = h.io();
    var folder = testing.tmpDir(.{ .iterate = true });
    defer folder.cleanup();
    try folder.dir.createDirPath(io, "nested/deep");
    try folder.dir.writeFile(io, .{ .sub_path = "nested/deep/file", .data = "kept" });
    var private = testing.tmpDir(.{ .iterate = true });
    defer private.cleanup();
    var options: snapshot.OpenOptions = .{};
    options.durability = .durable;
    var store = try snapshot.Store.open(gpa, io, private.dir, options);
    defer store.deinit(io);
    resetSyncs(h);
    const captured = try store.capture(io, .{ .folder = .of(folder.dir) }, .{ .programs = null });
    // Three trees and the blob; already present objects must be covered too.
    try expectFileSyncs(h, 4);
    if (builtin.target.os.tag == .linux) try testing.expect(h.count(.sync_dir) >= 2);
    try expectSyncOrder(h);
    resetSyncs(h);
    _ = try store.capture(io, .{ .folder = .of(folder.dir) }, .{ .programs = null });
    try expectFileSyncs(h, 4);
    try expectSyncOrder(h);
    resetSyncs(h);
    _ = try store.adoptTree(io, &store.db, captured.snapshot.tree);
    try expectFileSyncs(h, 4);
    try expectSyncOrder(h);
    resetSyncs(h);
    h.setPlan(&.{airlock_testing.fail(batch_sync, 1, airlock_testing.io_error)});
    try expect.failure(error.InputOutput, store.adoptTree(io, &store.db, captured.snapshot.tree));
    var dest = testing.tmpDir(.{ .iterate = true });
    defer dest.cleanup();
    resetSyncs(h);
    _ = try store.restore(io, captured.snapshot, dest.dir, .{ .checkout = .{ .rules = .folder(null, null, .{ .without = &.{} }), .programs = null } });
    try expectFileSyncs(h, 1);
    try expectDirectorySyncs(h, 3);
    try expectSyncOrder(h);
    try expectFile(dest.dir, "nested/deep/file", "kept");
    // The same barrier covers a stat-shortcut checkout's existing bytes.
    resetSyncs(h);
    _ = try store.restore(io, captured.snapshot, dest.dir, .{ .from = captured.snapshot, .checkout = .{ .rules = .folder(null, null, .{ .without = &.{} }), .programs = null } });
    try expectFileSyncs(h, 1);
    try expectSyncOrder(h);
    resetSyncs(h);
    h.setPlan(&.{airlock_testing.fail(batch_sync, 1, airlock_testing.io_error)});
    try expect.failure(error.InputOutput, store.restore(io, captured.snapshot, dest.dir, .{ .from = captured.snapshot, .checkout = .{ .rules = .folder(null, null, .{ .without = &.{} }), .programs = null } }));
    resetSyncs(h);
    if (builtin.target.os.tag == .linux) {
        h.setPlan(&.{airlock_testing.fail(.sync_dir, 1, airlock_testing.io_error)});
        try expect.failure(error.InputOutput, store.restore(io, captured.snapshot, dest.dir, .{ .from = captured.snapshot, .checkout = .{ .rules = .folder(null, null, .{ .without = &.{} }), .programs = null } }));
    }
    resetSyncs(h);
    h.setPlan(&.{airlock_testing.fail(batch_sync, 1, airlock_testing.io_error)});
    try expect.failure(error.InputOutput, store.capture(io, .{ .folder = .of(folder.dir) }, .{ .programs = null }));
    resetSyncs(h);
}

test "a store syncs what its durability says and nothing for its database's fsync, loose or packed" {
    const gpa = testing.allocator;
    const base = testing.io;
    var folder = testing.tmpDir(.{ .iterate = true });
    defer folder.cleanup();
    // Past git's unpack limit: a hundred loose blobs, then packs.
    for (0..120) |i| {
        var name: [8]u8 = undefined;
        const path = try std.mem.print(&name, "f{d}", .{i});
        try folder.dir.writeFile(base, .{ .sub_path = path, .data = path });
    }
    const every: fs.Fsync = .{ .components = .full, .object_files = true };
    for ([_]odb.Options{ .{}, .{ .fsync = every } }) |options| {
        for ([_]fs.Durability{ .none, .durable }) |durability| {
            errdefer std.debug.print("{t}, fsync {any}\n", .{ durability, options.fsync });
            const h = try airlock_testing.Seam.create(gpa, base, .{});
            defer h.destroy();
            const io = h.io();
            var private = testing.tmpDir(.{ .iterate = true });
            defer private.cleanup();
            var store = try snapshot.Store.open(gpa, io, private.dir, .{ .durability = durability, .odb = options });
            defer store.deinit(io);
            const saved = try store.capture(io, .{ .folder = .of(folder.dir) }, .{ .programs = null });
            try testing.expect(store.db.stats.loose_written > 0);
            try testing.expect(store.db.stats.packed_written > 0);
            const writing = h.syncs();
            // The second writes no object: what it syncs is its batch.
            h.reset();
            const again = try store.capture(io, .{ .folder = .of(folder.dir) }, .{ .programs = null });
            try testing.expect(again.snapshot.tree.eql(saved.snapshot.tree));
            try expect.equal(h.syncs(), writing);
            try expect.equal(durability == .durable, writing > 0);
        }
    }
}

test "selected object durability syncs a used pack and index once" {
    const gpa = testing.allocator;
    const base = testing.io;
    var folder = testing.tmpDir(.{ .iterate = true });
    defer folder.cleanup();
    try folder.dir.writeFile(base, .{ .sub_path = "a", .data = "a" });
    var private = testing.tmpDir(.{ .iterate = true });
    defer private.cleanup();
    var store = try snapshot.Store.open(gpa, base, private.dir, .{});
    defer store.deinit(base);
    const saved = try store.capture(base, .{ .folder = .of(folder.dir) }, .{ .programs = null });
    // This unrelated object is packed too; durable roots need no refs.
    _ = try store.db.write(base, .blob, "unrelated");
    _ = try store.db.repack(base, .{});
    const h = try airlock_testing.Seam.create(gpa, base, .{});
    defer h.destroy();
    const io = h.io();
    resetSyncs(h);
    try store.db.makeDurable(io, &.{ saved.snapshot.tree, saved.snapshot.tree });
    try expectFileSyncs(h, 2);
    try expectDirectorySyncs(h, 2);
    try expectSyncOrder(h);
}

test "durable checkout covers unchanged files and surviving parents of deletions" {
    const gpa = testing.allocator;
    const base = testing.io;
    var folder = testing.tmpDir(.{ .iterate = true });
    defer folder.cleanup();
    try folder.dir.createDirPath(base, "old/deep");
    try folder.dir.writeFile(base, .{ .sub_path = "old/deep/remove", .data = "removed" });
    try folder.dir.writeFile(base, .{ .sub_path = "kept", .data = "kept" });
    var private = testing.tmpDir(.{ .iterate = true });
    defer private.cleanup();
    var store = try snapshot.Store.open(gpa, base, private.dir, .{});
    defer store.deinit(base);
    const before = try store.capture(base, .{ .folder = .of(folder.dir) }, .{ .programs = null });
    try folder.dir.deleteTree(base, "old");
    const after = try store.capture(base, .{ .folder = .of(folder.dir) }, .{ .programs = null });
    var dest = testing.tmpDir(.{ .iterate = true });
    defer dest.cleanup();
    _ = try store.restore(base, before.snapshot, dest.dir, .{ .checkout = .{ .rules = .folder(null, null, .{ .without = &.{} }), .programs = null } });
    const h = try airlock_testing.Seam.create(gpa, base, .{});
    defer h.destroy();
    const io = h.io();
    resetSyncs(h);
    const result = try store.restore(io, after.snapshot, dest.dir, .{ .from = before.snapshot, .checkout = .{ .durability = .durable, .rules = .folder(null, null, .{ .without = &.{} }), .programs = null } });
    try expect.equal(@as(u32, 1), result.removed);
    try expectFileSyncs(h, 1);
    try expectDirectorySyncs(h, 1);
    try expectSyncOrder(h);
    try expect.failure(error.FileNotFound, dest.dir.access(base, "old", .{}));
}

test "a durable checkout leaves a kept file that is gone from the disk gone, as one that is not durable does" {
    const gpa = testing.allocator;
    const io = testing.io;
    var folder = testing.tmpDir(.{ .iterate = true });
    defer folder.cleanup();
    try folder.dir.createDirPath(io, "deep/er");
    for ([_][]const u8{ "notes", "deep/er/kept", "deep/left", "changed" }) |path| try folder.dir.writeFile(io, .{ .sub_path = path, .data = "one" });
    var private = testing.tmpDir(.{ .iterate = true });
    defer private.cleanup();
    var store = try snapshot.Store.open(gpa, io, private.dir, .{ .durability = .durable });
    defer store.deinit(io);
    const before = try store.capture(io, .{ .folder = .of(folder.dir) }, .{ .programs = null });
    try folder.dir.writeFile(io, .{ .sub_path = "changed", .data = "another" });
    const after = try store.capture(io, .{ .folder = .of(folder.dir) }, .{ .programs = null });
    var dest = testing.tmpDir(.{ .iterate = true });
    defer dest.cleanup();
    const rules: @import("../checkout/checkout.zig").Rules = .folder(null, null, .{ .without = &.{} });
    _ = try store.restore(io, before.snapshot, dest.dir, .{ .checkout = .{ .rules = rules, .programs = null } });
    try dest.dir.deleteFile(io, "notes");
    // A directory gone whole, and a file in the place of one.
    try dest.dir.deleteTree(io, "deep");
    try dest.dir.writeFile(io, .{ .sub_path = "deep", .data = "mine" });
    _ = try store.restore(io, after.snapshot, dest.dir, .{ .from = before.snapshot, .checkout = .{ .rules = rules, .programs = null } });
    const written = try dest.dir.readFileAlloc(io, "changed", gpa, .limited(100));
    defer gpa.free(written);
    try testing.expectEqualStrings("another", written);
    try expect.failure(error.FileNotFound, dest.dir.access(io, "notes", .{}));
}

test "snapshot adoption keeps a mixed tree after the source has moved on" {
    const gpa = testing.allocator;
    const io = testing.io;
    var source = try testgit.Repo.init(gpa, io, &.{});
    defer source.deinit();
    try source.writeFile(io, "nested/old", "retained history\n");
    try source.exec(io, &.{ "add", "." });
    try source.exec(io, &.{ "commit", "-qm", "old" });
    const text = try source.line(io, &.{ "rev-parse", "HEAD:nested" });
    defer gpa.free(text);
    const old_tree = try hash.Oid.parse(.sha1, text);
    // Advance both history and disk before migration; no capture can recover old.
    try source.writeFile(io, "nested/old", "current history\n");
    try source.exec(io, &.{ "add", "." });
    try source.exec(io, &.{ "commit", "-qm", "new" });
    try source.exec(io, &.{ "repack", "-ad" });
    var private = testing.tmpDir(.{ .iterate = true });
    defer private.cleanup();
    var frame: snapshot.Snapshot = undefined;
    {
        var r = try repo.Repository.open(gpa, io, source.dir, .{});
        defer r.deinit(io);
        var store = try snapshot.Store.open(gpa, io, private.dir, .{});
        defer store.deinit(io);
        const local = try store.db.write(io, .blob, "private edit\n");
        var root = object.Tree.Builder.init(gpa, .sha1);
        defer root.deinit();
        try root.add(.file, "private", local);
        try root.add(.tree, "nested", old_tree);
        const bytes = try root.build();
        defer gpa.free(bytes);
        const tree = try store.db.write(io, .tree, bytes);
        frame = try store.adoptTree(io, r.objectDatabase(), tree);
        try testing.expect(frame.tree.eql(tree));
        try expectClosure(&store.db, tree);
        const writes = store.db.stats.loose_written;
        _ = try store.adoptTree(io, r.objectDatabase(), tree);
        try expect.equal(writes, store.db.stats.loose_written);
    }
    // Every old object may now disappear, and reopening must still restore it.
    try source.dir.deleteTree(io, ".git/objects");
    var store = try snapshot.Store.open(gpa, io, private.dir, .{});
    defer store.deinit(io);
    var dest = testing.tmpDir(.{ .iterate = true });
    defer dest.cleanup();
    _ = try store.restore(io, frame, dest.dir, .{ .checkout = .{ .rules = .folder(null, null, .{ .without = &.{} }), .programs = null } });
    try expectFile(dest.dir, "nested/old", "retained history\n");
    try expectFile(dest.dir, "private", "private edit\n");
}

test "snapshot adoption preserves refusals and allocation ownership" {
    const Check = struct {
        fn run(gpa: std.mem.Allocator) !void {
            const io = testing.io;
            var source = testing.tmpDir(.{ .iterate = true });
            defer source.cleanup();
            var from = try snapshot.Store.open(testing.allocator, io, source.dir, .{});
            defer from.deinit(io);
            const blob = try from.db.write(io, .blob, "content");
            var root = object.Tree.Builder.init(testing.allocator, .sha1);
            defer root.deinit();
            try root.add(.file, "a", blob);
            const bytes = try root.build();
            defer testing.allocator.free(bytes);
            const tree = try from.db.write(io, .tree, bytes);
            var private = testing.tmpDir(.{ .iterate = true });
            defer private.cleanup();
            var store = try snapshot.Store.open(gpa, io, private.dir, .{});
            defer store.deinit(io);
            try expect.failure(error.ObjectFormatMismatch, store.adoptTree(io, &from.db, hash.Hasher.object(.sha256, "tree", "")));
            if (store.adoptTree(io, &from.db, blob)) |_| return error.TestUnexpectedResult else |err| {
                if (err == error.OutOfMemory) return err;
                try expect.equal(error.UnexpectedObjectType, err);
            }
            const missing = hash.Hasher.object(.sha1, "tree", "missing");
            if (store.adoptTree(io, &from.db, missing)) |_| return error.TestUnexpectedResult else |err| {
                if (err == error.OutOfMemory) return err;
                try expect.equal(error.ObjectNotFound, err);
            }
            const saved = try store.adoptTree(io, &from.db, tree);
            try testing.expect(saved.tree.eql(tree));
            try expectClosure(&store.db, tree);
        }
    };
    {
        var no_resize = shakedown.alloc.NoResize.init(std.testing.allocator);
        try testing.checkAllAllocationFailures(no_resize.allocator(), Check.run, .{});
    }
}

test "snapshot adoption refuses file entries that name trees" {
    const gpa = testing.allocator;
    const io = testing.io;
    var source_dir = testing.tmpDir(.{ .iterate = true });
    defer source_dir.cleanup();
    var source = try snapshot.Store.open(gpa, io, source_dir.dir, .{});
    defer source.deinit(io);
    const child = try source.db.write(io, .tree, "");
    var root = object.Tree.Builder.init(gpa, .sha1);
    defer root.deinit();
    try root.add(.file, "wrong", child);
    const bytes = try root.build();
    defer gpa.free(bytes);
    const tree = try source.db.write(io, .tree, bytes);
    var private = testing.tmpDir(.{ .iterate = true });
    defer private.cleanup();
    var store = try snapshot.Store.open(gpa, io, private.dir, .{});
    defer store.deinit(io);
    try expect.failure(error.UnexpectedObjectType, store.adoptTree(io, &source.db, tree));
    // Preexisting private children must be checked too, without a source read.
    _ = try store.db.write(io, .tree, "");
    try expect.failure(error.UnexpectedObjectType, store.adoptTree(io, &source.db, tree));
    try testing.expect(!store.complete.contains(tree));
}

test "a large first capture goes into packs, and a small one after it stays loose" {
    const gpa = testing.allocator;
    const io = testing.io;
    var folder = testing.tmpDir(.{ .iterate = true });
    defer folder.cleanup();
    for (0..300) |i| {
        var path: [32]u8 = undefined;
        var text: [32]u8 = undefined;
        try folder.dir.createDirPath(io, try std.mem.print(&path, "d{d}", .{i % 7}));
        try folder.dir.writeFile(io, .{
            .sub_path = try std.mem.print(&path, "d{d}/f{d}", .{ i % 7, i }),
            .data = try std.mem.print(&text, "file {d}\n", .{i}),
        });
    }
    var private = testing.tmpDir(.{ .iterate = true });
    defer private.cleanup();
    var store = try snapshot.Store.open(gpa, io, private.dir, .{});
    defer store.deinit(io);
    const first = (try store.capture(io, .{ .folder = .of(folder.dir) }, .{ .programs = null })).snapshot;
    try expectClosure(&store.db, first.tree);
    // A hundred loose blobs at most; the rest of the blobs and every tree
    // in packs.
    try testing.expect(store.db.stats.loose_written <= 100);
    try testing.expect(store.db.stats.packed_written >= 200 + 8);
    try expect.equal(@as(usize, 2), store.db.packCount());

    try folder.dir.writeFile(io, .{ .sub_path = "d0/f0", .data = "changed\n" });
    const loose = store.db.stats.loose_written;
    const second = (try store.capture(io, .{ .folder = .of(folder.dir) }, .{ .programs = null })).snapshot;
    try expectClosure(&store.db, second.tree);
    // The changed blob, its tree and the root, loose; no pack more.
    try expect.equal(loose + 3, store.db.stats.loose_written);
    try expect.equal(@as(usize, 2), store.db.packCount());

    var dest = testing.tmpDir(.{ .iterate = true });
    defer dest.cleanup();
    _ = try store.restore(io, first, dest.dir, .{ .checkout = .{ .rules = .folder(null, null, .{ .without = &.{} }), .programs = null } });
    try expectFile(dest.dir, "d0/f0", "file 0\n");
    try expectFile(dest.dir, "d5/f299", "file 299\n");
}

/// A tree of `files` blobs and one named `last` beside them, in `db`.
fn treeOfFiles(db: *odb.Odb, files: usize, last: hash.Oid) !hash.Oid {
    const io = testing.io;
    var inner = object.Tree.Builder.init(testing.allocator, .sha1);
    defer inner.deinit();
    for (0..files) |i| {
        var name: [32]u8 = undefined;
        var text: [32]u8 = undefined;
        const blob = try db.write(io, .blob, try std.mem.print(&text, "file {d}\n", .{i}));
        try inner.add(.file, try std.mem.print(&name, "f{d}", .{i}), blob);
    }
    const inner_bytes = try inner.build();
    defer testing.allocator.free(inner_bytes);
    var root = object.Tree.Builder.init(testing.allocator, .sha1);
    defer root.deinit();
    try root.add(.tree, "a", try db.write(io, .tree, inner_bytes));
    try root.add(.file, "last", last);
    const bytes = try root.build();
    defer testing.allocator.free(bytes);
    return db.write(io, .tree, bytes);
}

test "a large adoption goes into one pack past the first hundred objects" {
    const gpa = testing.allocator;
    const io = testing.io;
    var source_dir = testing.tmpDir(.{ .iterate = true });
    defer source_dir.cleanup();
    var source = try snapshot.Store.open(gpa, io, source_dir.dir, .{});
    defer source.deinit(io);
    const last = hash.Hasher.object(.sha1, "blob", "last\n");
    const tree = try treeOfFiles(&source.db, 300, last);
    var private = testing.tmpDir(.{ .iterate = true });
    defer private.cleanup();
    var store = try snapshot.Store.open(gpa, io, private.dir, .{});
    defer store.deinit(io);

    // The source lacks the last object: the pack goes, and no tree counts
    // as taken by what was in it.
    try expect.failure(error.ObjectNotFound, store.adoptTree(io, &source.db, tree));
    try expect.equal(@as(usize, 0), store.db.packCount());
    try expect.equal(@as(u64, 100), store.db.stats.loose_written);

    _ = try source.db.write(io, .blob, "last\n");
    const saved = try store.adoptTree(io, &source.db, tree);
    try expectClosure(&store.db, saved.tree);
    // Two trees and 301 blobs, a hundred of them loose before and a hundred
    // now.
    try expect.equal(@as(u64, 200), store.db.stats.loose_written);
    try expect.equal(@as(usize, 1), store.db.packCount());

    var once_dir = testing.tmpDir(.{ .iterate = true });
    defer once_dir.cleanup();
    var once = try snapshot.Store.open(gpa, io, once_dir.dir, .{});
    defer once.deinit(io);
    _ = try once.adoptTree(io, &source.db, tree);
    try expectClosure(&once.db, tree);
    try expect.equal(@as(u64, 100), once.db.stats.loose_written);
    try expect.equal(@as(usize, 1), once.db.packCount());
}

test "an adoption copies a blob past core.bigFileThreshold without holding it" {
    const gpa = testing.allocator;
    const io = testing.io;
    var source_dir = testing.tmpDir(.{ .iterate = true });
    defer source_dir.cleanup();
    // An object longer than `max_object_bytes` is one the source never
    // reads whole.
    var source = try snapshot.Store.open(gpa, io, source_dir.dir, .{ .odb = .{
        .max_object_bytes = .fromRaw(4096),
        .packing = .{ .big_file_bytes = 1024 },
    } });
    defer source.deinit(io);
    const big = try gpa.alloc(u8, 100 * 1024);
    defer gpa.free(big);
    var random = std.Random.DefaultPrng.init(0);
    random.random().bytes(big);
    const tree = try treeOfFiles(&source.db, 3, try source.db.write(io, .blob, big));
    var private = testing.tmpDir(.{ .iterate = true });
    defer private.cleanup();
    var store = try snapshot.Store.open(gpa, io, private.dir, .{});
    defer store.deinit(io);
    const saved = try store.adoptTree(io, &source.db, tree);
    try expectClosure(&store.db, saved.tree);
    var dest = testing.tmpDir(.{ .iterate = true });
    defer dest.cleanup();
    _ = try store.restore(io, saved, dest.dir, .{ .checkout = .{ .rules = .folder(null, null, .{ .without = &.{} }), .programs = null } });
    try expectFile(dest.dir, "last", big);
    try expectFile(dest.dir, "a/f2", "file 2\n");

    // Nor does a store that syncs what it took, under the same limits.
    var durable_dir = testing.tmpDir(.{ .iterate = true });
    defer durable_dir.cleanup();
    var durable = try snapshot.Store.open(gpa, io, durable_dir.dir, .{ .durability = .durable, .odb = .{
        .max_object_bytes = .fromRaw(4096),
        .packing = .{ .big_file_bytes = 1024 },
    } });
    defer durable.deinit(io);
    const synced = try durable.adoptTree(io, &source.db, tree);
    var durable_dest = testing.tmpDir(.{ .iterate = true });
    defer durable_dest.cleanup();
    _ = try durable.restore(io, synced, durable_dest.dir, .{ .checkout = .{ .rules = .folder(null, null, .{ .without = &.{} }), .programs = null } });
    try expectFile(durable_dest.dir, "last", big);
}

test "a file in the way of a restore is refused, ignored or not" {
    const gpa = testing.allocator;
    const io = testing.io;
    var source = testing.tmpDir(.{ .iterate = true });
    defer source.cleanup();
    try source.dir.writeFile(io, .{ .sub_path = "build.log", .data = "snapshot\n" });
    var private = testing.tmpDir(.{ .iterate = true });
    defer private.cleanup();
    var store = try snapshot.Store.open(gpa, io, private.dir, .{});
    defer store.deinit(io);
    const saved = (try store.capture(io, .{ .folder = .of(source.dir) }, .{ .programs = null })).snapshot;

    var destination = testing.tmpDir(.{ .iterate = true });
    defer destination.cleanup();
    try destination.dir.writeFile(io, .{ .sub_path = ".gitignore", .data = "*.log\n" });
    try destination.dir.writeFile(io, .{ .sub_path = "build.log", .data = "mine\n" });
    var ignored = @import("../patterns.zig").ignore.init(gpa, .{});
    defer ignored.deinit();
    try expect.failure(error.UntrackedWouldBeOverwritten, store.restore(io, saved, destination.dir, .{
        .checkout = .{ .rules = .folder(&ignored, null, .{ .without = &.{} }), .programs = null },
    }));
    try expectFile(destination.dir, "build.log", "mine\n");
}
