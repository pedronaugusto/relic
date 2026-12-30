//! `core.fsync` and `core.fsyncMethod`, read from the repository's own
//! configuration and kept by every writer they name: what a received pack,
//! its index, a repack and a ref update sync, counted where airlock syncs.
const std = @import("std");
const expect = @import("shakedown").expect;
const seam = @import("airlock.testing");
const testing = std.testing;
/// Whether git syncs loose objects where nothing says so.
const loose_by_default = @import("builtin").target.os.tag == .windows;
const Io = std.Io;
const testgit = @import("git.zig");
const repo_mod = @import("../repo/repo.zig");
const clone_mod = @import("../transport/clone.zig");
const hash = @import("../hash/hash.zig");
const fs = @import("../fs/fs.zig");
const Oid = hash.Oid;

/// A configuration, and how many files a received pack (the pack, its index
/// and its reverse index) syncs, whether it syncs the directory its names
/// land in, and how many syncs a ref update then makes.
const Case = struct { fsync: ?[]const u8 = null, method: ?[]const u8 = null, object_files: bool = false, pack: u32, pack_dir: u32, ref: u32 };

test "a received pack, its indexes and a ref update are synced as core.fsync says, and not otherwise" {
    const gpa = testing.allocator;
    const io = testing.io;
    var source = try testgit.Repo.init(gpa, io, &.{});
    defer source.deinit();
    try source.writeFile(io, "a", "synced\n");
    try source.exec(io, &.{ "add", "a" });
    try source.exec(io, &.{ "commit", "-qm", "synced" });
    const head = try source.line(io, &.{ "rev-parse", "HEAD" });
    defer gpa.free(head);
    const bytes = try source.run(io, &.{ "pack-objects", "--all", "--stdout" });
    defer gpa.free(bytes);

    for ([_]Case{
        // Unset: git's default, and the references besides.
        .{ .pack = 3, .pack_dir = 1, .ref = 1 },
        // Set: read over git's default alone, which leaves references out.
        .{ .fsync = "pack", .pack = 3, .pack_dir = 1, .ref = 0 },
        .{ .fsync = "reference", .pack = 3, .pack_dir = 1, .ref = 1 },
        .{ .fsync = "-pack", .pack = 0, .pack_dir = 0, .ref = 0 },
        .{ .fsync = "-pack-metadata,reference", .pack = 1, .pack_dir = 1, .ref = 1 },
        .{ .fsync = "none", .pack = 0, .pack_dir = 0, .ref = 0 },
        .{ .fsync = "committed", .pack = 3, .pack_dir = 1, .ref = 1 },
        .{ .fsync = "all", .method = "writeout-only", .pack = 3, .pack_dir = 1, .ref = 1 },
        // Only loose objects are batched; the rest are synced one by one.
        .{ .fsync = "all", .method = "batch", .pack = 3, .pack_dir = 1, .ref = 1 },
        // Loose objects only, which a received pack has none of.
        .{ .fsync = "none", .object_files = true, .pack = 0, .pack_dir = 0, .ref = 0 },
    }) |case| {
        var target = try testgit.Repo.init(gpa, io, &.{"--bare"});
        defer target.deinit();
        if (case.fsync) |value| try target.setConfig(io, "core.fsync", value);
        if (case.method) |value| try target.setConfig(io, "core.fsyncMethod", value);
        if (case.object_files) try target.setConfig(io, "core.fsyncObjectFiles", "true");

        const h = try seam.Seam.create(gpa, io, .{});
        defer h.destroy();
        const fault_io = h.io();
        var repo = try repo_mod.Repository.open(gpa, fault_io, target.dir, .{});
        defer repo.deinit(fault_io);

        const before_pack = h.syncs();
        const before_dir = h.count(.sync_dir);
        var reader: Io.Reader = .fixed(bytes);
        var received = try repo.objectDatabase().receivePack(fault_io, &reader, .{});
        defer received.deinit(fault_io);
        const dir_syncs = h.count(.sync_dir) - before_dir;
        try expectSyncs(case.pack, h.syncs() - before_pack - dir_syncs, case);
        try expectSyncs(case.pack_dir, dir_syncs, case);

        const before_ref = h.syncs();
        var tx = repo.refStore().begin(gpa, null);
        defer tx.deinit(fault_io);
        try tx.create("refs/heads/synced", .{ .direct = try Oid.parse(.sha1, head) });
        try tx.prepare(fault_io);
        try tx.commit(fault_io, null);
        try expectSyncs(case.ref, h.syncs() - before_ref, case);
    }
}

test "a repack syncs the directory its pack lands in before the loose objects go, as core.fsync says" {
    const gpa = testing.allocator;
    const io = testing.io;
    for ([_]Case{
        .{ .pack = 3, .pack_dir = 1, .ref = 0 },
        .{ .fsync = "-pack", .pack = 0, .pack_dir = 0, .ref = 0 },
    }) |case| {
        var target = try testgit.Repo.init(gpa, io, &.{});
        defer target.deinit();
        try target.writeFile(io, "a", "loose\n");
        try target.exec(io, &.{ "add", "a" });
        try target.exec(io, &.{ "commit", "-qm", "loose" });
        if (case.fsync) |value| try target.setConfig(io, "core.fsync", value);

        const h = try seam.Seam.create(gpa, io, .{});
        defer h.destroy();
        const fault_io = h.io();
        var repo = try repo_mod.Repository.open(gpa, fault_io, target.dir, .{});
        defer repo.deinit(fault_io);

        const before_dir = h.count(.sync_dir);
        const report = try repo.objectDatabase().repack(fault_io, .{});
        try expect.equal(@as(u32, 3), report.loose_removed);
        try expectSyncs(case.pack_dir, h.count(.sync_dir) - before_dir, case);
    }
}

test "a ref migration syncs as often however many entries the logs have, and not where core.fsync leaves references out" {
    const gpa = testing.allocator;
    const io = testing.io;
    const migrate = @import("../maintenance/migrate.zig").migrate;
    var syncs: [3][2]u32 = undefined;
    for ([_]struct { entries: usize, fsync: []const u8 }{
        .{ .entries = 100, .fsync = "reference" },
        .{ .entries = 400, .fsync = "reference" },
        .{ .entries = 100, .fsync = "none" },
    }, &syncs) |case, *counted| {
        var target = try testgit.Repo.init(gpa, io, &.{});
        defer target.deinit();
        try target.exec(io, &.{ "commit", "-q", "--allow-empty", "-m", "one" });
        try target.setConfig(io, "core.fsync", case.fsync);
        // Names no two of which are alike, so no block packs them small.
        var log: std.Io.Writer.Allocating = .init(gpa);
        defer log.deinit();
        var before: [20]u8 = @splat(0);
        for (0..case.entries) |n| {
            var after: [20]u8 = undefined;
            std.crypto.hash.Sha1.hash(&before, &after, .{});
            try log.writer.print("{x} {x} Fixture <fixture@example.com> {d} +0130\tmove {d}\n", .{ &before, &after, 1_700_000_000 + n, n });
            before = after;
        }
        try target.writeFile(io, ".git/logs/refs/heads/main", log.written());
        for ([_]@import("../refs/refs.zig").Format{ .reftable, .files }, counted) |format, *count| {
            const h = try seam.Seam.create(gpa, io, .{});
            defer h.destroy();
            const fault_io = h.io();
            var repo = try repo_mod.Repository.open(gpa, fault_io, target.dir, .{});
            defer repo.deinit(fault_io);
            const start = h.syncs();
            _ = try migrate(gpa, fault_io, &repo, .{ .format = format });
            count.* = h.syncs() - start;
        }
        // Every entry came through both formats as it was.
        const back = try target.readFile(io, ".git/logs/refs/heads/main");
        defer gpa.free(back);
        try testing.expectEqualStrings(log.written(), back);
    }
    try expect.equalSlices(u32, &syncs[0], &syncs[1]);
    try std.testing.expect(syncs[0][0] != 0 and syncs[0][1] != 0);
    // The configuration file is no reference.
    try std.testing.expect(syncs[2][0] < syncs[0][0] and syncs[2][1] < syncs[0][1]);
}

fn expectSyncs(want: u32, got: u32, case: Case) !void {
    if (want == got) return;
    std.debug.print("core.fsync={?s} core.fsyncMethod={?s}: {d} syncs, wanted {d}\n", .{ case.fsync, case.method, got, want });
    return error.TestUnexpectedResult;
}

test "a refreshed configuration changes what is synced" {
    const gpa = testing.allocator;
    const io = testing.io;
    var target = try testgit.Repo.init(gpa, io, &.{});
    defer target.deinit();
    var repo = try repo_mod.Repository.open(gpa, io, target.dir, .{});
    defer repo.deinit(io);
    try expect.equal(fs.Sync.per_file, repo.indexLock().sync);
    try expect.equal(fs.Sync.per_file, repo.refStore().referenceSync());
    try target.setConfig(io, "core.fsync", "loose-object");
    try target.setConfig(io, "core.fsyncMethod", "batch");
    _ = try repo.refreshConfig(io, .{});
    try expect.equal(fs.Sync.none, repo.indexLock().sync);
    try expect.equal(fs.Sync.none, repo.refStore().referenceSync());
    try expect.equal(fs.Sync.batch, repo.objectDatabase().settings().fsync.sync(.loose_object));
    try expect.equal(fs.Sync.per_file, repo.objectDatabase().settings().fsync.sync(.pack));
}

test "core.fsyncObjectFiles syncs loose objects by the method, batched only where core.fsync names them" {
    const gpa = testing.allocator;
    const io = testing.io;
    var target = try testgit.Repo.init(gpa, io, &.{});
    defer target.deinit();
    try target.setConfig(io, "core.fsyncObjectFiles", "true");
    var repo = try repo_mod.Repository.open(gpa, io, target.dir, .{});
    defer repo.deinit(io);
    for ([_]struct { []const u8, ?[]const u8, fs.Sync }{
        .{ "fsync", null, .per_file },
        .{ "writeout-only", null, .ordered },
        // git's fsync_or_die flushes the hardware under batch.
        .{ "batch", null, .per_file },
        .{ "batch", "loose-object", .batch },
    }) |case| {
        const method, const components, const want = case;
        try target.setConfig(io, "core.fsyncMethod", method);
        if (components) |value| try target.setConfig(io, "core.fsync", value);
        _ = try repo.refreshConfig(io, .{});
        try expect.equal(want, repo.objectDatabase().settings().fsync.sync(.loose_object));
    }
}

test "a loose object is synced where nothing is set as git syncs it, on Windows alone, and core.fsyncObjectFiles says otherwise" {
    const gpa = testing.allocator;
    const io = testing.io;
    for ([_]struct { fsync: ?[]const u8 = null, object_files: ?[]const u8 = null, files: u32 }{
        .{ .files = @intFromBool(loose_by_default) },
        .{ .fsync = "none", .files = @intFromBool(loose_by_default) },
        .{ .object_files = "false", .files = 0 },
        .{ .object_files = "true", .files = 1 },
        // Named by what a set `core.fsync` starts from on Windows.
        .{ .fsync = "reference", .object_files = "false", .files = @intFromBool(loose_by_default) },
        .{ .fsync = "-loose-object", .object_files = "false", .files = 0 },
    }) |case| {
        errdefer std.debug.print("core.fsync={?s} core.fsyncObjectFiles={?s}\n", .{ case.fsync, case.object_files });
        var target = try testgit.Repo.init(gpa, io, &.{"--bare"});
        defer target.deinit();
        try target.syncByDefault(io);
        if (case.fsync) |value| try target.setConfig(io, "core.fsync", value);
        if (case.object_files) |value| try target.setConfig(io, "core.fsyncObjectFiles", value);
        const h = try seam.Seam.create(gpa, io, .{});
        defer h.destroy();
        const seam_io = h.io();
        var repo = try repo_mod.Repository.open(gpa, seam_io, target.dir, .{});
        defer repo.deinit(seam_io);
        const before = h.syncs();
        _ = try repo.objectDatabase().write(seam_io, .blob, "loose\n");
        try expect.equal(case.files, h.syncs() - before);
    }
}

test "a refreshed core.sharedRepository reaches every writer" {
    const gpa = testing.allocator;
    const io = testing.io;
    var target = try testgit.Repo.init(gpa, io, &.{});
    defer target.deinit();
    var repo = try repo_mod.Repository.open(gpa, io, target.dir, .{});
    defer repo.deinit(io);
    try expect.equal(fs.Shared.umask, repo.sharedPermissions());
    try target.setConfig(io, "core.sharedRepository", "group");
    _ = try repo.refreshConfig(io, .{});
    try expect.equal(fs.Shared.group, repo.sharedPermissions());
    try expect.equal(fs.Shared.group, repo.refStore().sharedPermissions());
    try expect.equal(fs.Shared.group, repo.objectDatabase().sharedPermissions());
    try expect.equal(fs.Shared.group, repo.indexLock().shared);
}

test "a clone of a repository here syncs and shares its pack as its own configuration says, whatever the other's does" {
    if (@import("builtin").target.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var source = try testgit.Repo.init(gpa, io, &.{});
    defer source.deinit();
    try source.exec(io, &.{ "commit", "-q", "--allow-empty", "-m", "one" });
    const from = try source.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(from);
    const Seen = struct { files: u32, directories: u32, packs: u32 = 0, modes: u32 = 0 };
    var seen: [2]Seen = undefined;
    for (&seen, 0..) |*got, i| {
        if (i == 1) {
            try source.setConfig(io, "core.fsync", "none");
            try source.setConfig(io, "core.sharedRepository", "0600");
        }
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        const h = try seam.Seam.create(gpa, io, .{});
        defer h.destroy();
        const seam_io = h.io();
        var repo = try clone_mod.clone(gpa, seam_io, from, tmp.dir, .{
            .bare = true,
            .means = .none,
            .hooks = null,
            .who = .{ .name = "Fixture", .email = "fixture@example.com", .when_secs = testgit.fixture_date, .offset_minutes = 0 },
        });
        defer repo.deinit(seam_io);
        got.* = .{ .files = h.count(.sync_full) + h.count(.sync_data) + h.count(.sync_plain) + h.count(.sync_barrier) + h.count(.sync_writeout), .directories = h.count(.sync_dir) };
        var packs = try tmp.dir.openDir(io, "objects/pack", .{ .iterate = true });
        defer packs.close(io);
        var it = packs.iterate();
        while (try it.next(io)) |entry| {
            const stat = try packs.statFile(io, entry.name, .{});
            got.packs += 1;
            got.modes |= @as(u32, stat.permissions.toMode()) & 0o777;
        }
    }
    try testing.expect(seen[0].packs != 0 and seen[0].files != 0);
    try expect.equal(seen[0], seen[1]);
}

test "a pack received again has its names synced again, as core.fsync says" {
    const gpa = testing.allocator;
    const io = testing.io;
    var source = try testgit.Repo.init(gpa, io, &.{});
    defer source.deinit();
    try source.exec(io, &.{ "commit", "-q", "--allow-empty", "-m", "one" });
    const bytes = try source.run(io, &.{ "pack-objects", "--all", "--stdout" });
    defer gpa.free(bytes);
    for ([_]Case{
        .{ .pack = 3, .pack_dir = 1, .ref = 0 },
        .{ .fsync = "-pack", .pack = 0, .pack_dir = 0, .ref = 0 },
    }) |case| {
        var target = try testgit.Repo.init(gpa, io, &.{"--bare"});
        defer target.deinit();
        if (case.fsync) |value| try target.setConfig(io, "core.fsync", value);
        const h = try seam.Seam.create(gpa, io, .{});
        defer h.destroy();
        const seam_io = h.io();
        var repo = try repo_mod.Repository.open(gpa, seam_io, target.dir, .{});
        defer repo.deinit(seam_io);
        for (0..2) |_| {
            const before = h.count(.sync_dir);
            var reader: Io.Reader = .fixed(bytes);
            var received = try repo.objectDatabase().receivePack(seam_io, &reader, .{});
            defer received.deinit(seam_io);
            try expectSyncs(case.pack_dir, h.count(.sync_dir) - before, case);
        }
    }
}

test "the name of objects/pack is synced where relic makes it, as core.fsync says" {
    const gpa = testing.allocator;
    const io = testing.io;
    for ([_]Case{
        .{ .pack = 0, .pack_dir = 1, .ref = 0 },
        .{ .fsync = "-pack", .pack = 0, .pack_dir = 0, .ref = 0 },
    }) |case| {
        var target = try testgit.Repo.init(gpa, io, &.{"--bare"});
        defer target.deinit();
        if (case.fsync) |value| try target.setConfig(io, "core.fsync", value);
        try target.dir.deleteTree(io, "objects/pack");
        const h = try seam.Seam.create(gpa, io, .{});
        defer h.destroy();
        const seam_io = h.io();
        var repo = try repo_mod.Repository.open(gpa, seam_io, target.dir, .{});
        defer repo.deinit(seam_io);
        if (case.pack_dir != 0) {
            // A sync that failed is still owed.
            h.setPlan(&.{seam.fail(.sync_dir, 1, seam.io_error)});
            if (repo.objectDatabase().openPackDirectory(seam_io)) |opened| {
                var dir = opened;
                dir.deinit(seam_io);
                return error.TestUnexpectedResult;
            } else |_| {}
            h.setPlan(&.{});
        }
        for ([_]u32{ case.pack_dir, 0 }) |want| {
            const before = h.count(.sync_dir);
            var dir = try repo.objectDatabase().openPackDirectory(seam_io);
            defer dir.deinit(seam_io);
            try expectSyncs(want, h.count(.sync_dir) - before, case);
        }
    }

    // A new repository's is synced as it is made, its loose refs' names not.
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const h = try seam.Seam.create(gpa, io, .{});
    defer h.destroy();
    const seam_io = h.io();
    var made = try repo_mod.Repository.create(gpa, seam_io, tmp.dir, .{ .bare = true, .ref_format = .files });
    defer made.deinit(seam_io);
    try expect.equal(@as(u32, 1), h.count(.sync_dir));
}

/// How a ref, or a special one, comes to name an object just written, each
/// past `Repository.beginRefs`.
const Route = enum { transaction, root, sibling, initial, special };

fn point(gpa: std.mem.Allocator, io: Io, repo: *repo_mod.Repository, route: Route, oid: Oid) !void {
    const store = repo.refStore();
    switch (route) {
        .root => try store.root().write(gpa, io, .orig_head, .{ .oid = oid, .hooks = null }),
        .initial => try store.writeInitial(gpa, io, &.{.{ .name = "refs/tags/initial", .oid = oid }}, null),
        .special => {
            const line = try gpa.print("{f}\n", .{oid});
            defer gpa.free(line);
            try store.special().write(gpa, io, .fetch_head, line);
        },
        .transaction, .sibling => {
            var other = try store.sibling(repo.commonDirectory());
            defer other.deinit();
            var tx = (if (route == .sibling) &other else store).begin(gpa, null);
            defer tx.deinit(io);
            try tx.create(if (route == .sibling) "refs/tags/sibling" else "refs/tags/transaction", .{ .direct = oid });
            try tx.commit(io, null);
        },
    }
}

test "whatever writes a ref, the names of the objects written before it are synced first, once, and only where core.fsync asks" {
    const gpa = testing.allocator;
    const io = testing.io;
    for ([_]struct { fsync: ?[]const u8, method: []const u8, synced: bool }{
        .{ .fsync = null, .method = "fsync", .synced = loose_by_default },
        .{ .fsync = "added", .method = "fsync", .synced = true },
        .{ .fsync = "committed", .method = "batch", .synced = true },
        .{ .fsync = "all", .method = "writeout-only", .synced = false },
    }) |case| {
        for (std.enums.values(Route)) |route| {
            var target = try testgit.Repo.init(gpa, io, &.{});
            defer target.deinit();
            try target.syncByDefault(io);
            if (case.fsync) |value| try target.setConfig(io, "core.fsync", value);
            try target.setConfig(io, "core.fsyncMethod", case.method);
            const h = try seam.Seam.create(gpa, io, .{});
            defer h.destroy();
            const seam_io = h.io();
            var repo = try repo_mod.Repository.open(gpa, seam_io, target.dir, .{});
            defer repo.deinit(seam_io);
            const oid = try repo.objectDatabase().write(seam_io, .blob, @tagName(route));

            // Names no object, so it owes them nothing.
            var start = h.count(.sync_dir);
            try repo.refStore().root().delete(gpa, seam_io, .orig_head, null);
            try expect.equal(start, h.count(.sync_dir));
            // The object's directory, and the one that was made in. The files
            // format syncs a new `packed-refs`' own directory besides.
            const own: u32 = @intFromBool(route == .initial);
            start = h.count(.sync_dir);
            try point(gpa, seam_io, &repo, route, oid);
            try expect.equal(@as(u32, if (case.synced) 2 else 0) + own, h.count(.sync_dir) - start);
            start = h.count(.sync_dir);
            try repo.refStore().root().write(gpa, seam_io, .orig_head, .{ .oid = oid, .hooks = null });
            try expect.equal(start, h.count(.sync_dir));
        }
    }
}

const am = @import("../patch/am.zig");
const branch = @import("../commit/branch.zig");
const fetch_mod = @import("../transport/fetch.zig");
const merging = @import("../commit/merging.zig");
const object = @import("../object/object.zig");

/// A command that moves refs and has more to do once they have moved.
const Moving = enum {
    merge,
    am,
    delete,
    fetch,

    const who: object.Signature = .{ .name = "t", .email = "t@example.com", .when_secs = testgit.fixture_date, .offset_minutes = 0 };

    fn run(moving: Moving, io: Io, at: *testgit.Repo, mbox: []const u8) !void {
        const gpa = testing.allocator;
        var repo = try repo_mod.Repository.open(gpa, io, at.dir, .{});
        defer repo.deinit(io);
        switch (moving) {
            .merge => _ = try merging.conclude(gpa, io, &repo, .{ .who = who, .grants = .none }),
            .am => {
                var outcome = try am.start(gpa, io, &repo, &.{mbox}, .{ .committer = who, .grants = .none });
                outcome.deinit();
            },
            .delete => {
                var outcome = try branch.delete(gpa, io, &repo, .{ .names = &.{ "topic", "side" } }, .{ .force = true, .hooks = null });
                outcome.deinit();
            },
            .fetch => {
                const path = try at.dir.realPathFileAlloc(testing.io, ".", gpa);
                defer gpa.free(path);
                var outcome = try fetch_mod.fetch(gpa, io, &repo, path, .{ .refspecs = &.{"refs/heads/*:refs/remotes/o/*"}, .tags = .none, .hooks = null, .who = who, .means = .none });
                outcome.deinit();
            },
        }
    }

    /// Everything the command does is there, as a repository opened now
    /// reads it. `HEAD` was at `before`.
    fn expectDone(moving: Moving, at: *testgit.Repo, before: Oid) !void {
        const gpa = testing.allocator;
        const io = testing.io;
        var repo = try repo_mod.Repository.open(gpa, io, at.dir, .{});
        defer repo.deinit(io);
        const store = repo.refStore();
        switch (moving) {
            .merge => {
                const head = (try store.readOid(gpa, io, "refs/heads/main")) orelse return error.TestExpectedEqual;
                try testing.expect(!head.eql(before));
                try testing.expect(!try store.special().exists(io, .merge_head));
                try expect.failure(error.FileNotFound, at.dir.access(io, ".git/MERGE_MSG", .{}));
            },
            .am => {
                const under = try at.line(io, &.{ "rev-parse", "HEAD~2" });
                defer gpa.free(under);
                try testing.expect(before.eql(try Oid.parse(.sha1, under)));
                try expect.failure(error.FileNotFound, at.dir.access(io, ".git/rebase-apply", .{}));
            },
            .delete => for ([_][]const u8{ "topic", "side" }) |name| {
                const ref = try gpa.print("refs/heads/{s}", .{name});
                defer gpa.free(ref);
                const setting = try gpa.print("branch.{s}.remote", .{name});
                defer gpa.free(setting);
                try testing.expect(try store.readOid(gpa, io, ref) == null);
                try testing.expect(repo.configuration().get(setting) == null);
            },
            .fetch => for ([_][]const u8{ "refs/remotes/o/main", "refs/remotes/o/side", "refs/remotes/o/topic" }) |name| {
                try testing.expect(try store.readOid(gpa, io, name) != null);
            },
        }
    }
};

test "a command whose moved refs may not outlast a power cut does all it has to, and says so last" {
    const gpa = testing.allocator;
    const io = testing.io;
    for (try testgit.refFormats(gpa, io)) |format| {
        if (format == .reftable) break;
    } else return error.SkipZigTest;
    var fixture = try testgit.Repo.init(gpa, io, testgit.RefFormat.reftable.initArgs());
    defer fixture.deinit();
    try fixture.writeFile(io, "a", "one\n");
    try fixture.writeFile(io, "b", "one\n");
    try fixture.exec(io, &.{ "add", "-A" });
    try fixture.exec(io, &.{ "commit", "-qm", "base" });
    try fixture.exec(io, &.{ "checkout", "-qb", "topic" });
    for ([_][]const u8{ "two\n", "three\n" }) |text| {
        try fixture.writeFile(io, "a", text);
        try fixture.exec(io, &.{ "commit", "-qam", "topic" });
    }
    try fixture.exec(io, &.{ "checkout", "-q", "main" });
    try fixture.exec(io, &.{ "branch", "side" });
    try fixture.writeFile(io, "b", "two\n");
    try fixture.exec(io, &.{ "commit", "-qam", "main" });
    for ([_][]const u8{ "branch.topic.remote", "branch.side.remote" }) |setting| try fixture.exec(io, &.{ "config", setting, "origin" });
    const mbox = try fixture.run(io, &.{ "format-patch", "--stdout", "main..topic" });
    defer gpa.free(mbox);
    const head = try fixture.line(io, &.{ "rev-parse", "HEAD" });
    defer gpa.free(head);
    const before = try Oid.parse(.sha1, head);

    for (std.enums.values(Moving)) |moving| {
        errdefer std.debug.print("{t}\n", .{moving});
        var start = try testgit.Repo.copyOf(gpa, io, &fixture);
        defer start.deinit();
        if (moving == .merge) try start.exec(io, &.{ "merge", "-q", "--no-commit", "topic" });
        // Each sync of a directory fails in turn, until there is none left.
        var told: usize = 0;
        var nth: u32 = 1;
        while (nth < 200) : (nth += 1) {
            errdefer std.debug.print("directory sync {d}\n", .{nth});
            var copy = try testgit.Repo.copyOf(gpa, io, &start);
            defer copy.deinit();
            const failed = [_]seam.Plan.Entry{seam.fail(.sync_dir, nth, seam.io_error)};
            const h = try seam.Seam.create(gpa, io, .{ .plan = &failed });
            defer h.destroy();
            if (moving.run(h.io(), &copy, mbox)) |_| {} else |err| switch (err) {
                error.PublishedNotDurable => told += 1,
                // One before the refs move, which then stay.
                else => continue,
            }
            try moving.expectDone(&copy, before);
            if (h.count(.sync_dir) < nth) break;
        } else return error.TestUnexpectedResult;
        try testing.expect(told > 0);
    }
}
