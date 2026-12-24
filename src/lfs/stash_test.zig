//! A stash with relic's own LFS supplied: a large file goes into the store
//! read in pieces, as `git add` through git-lfs has it.

const std = @import("std");
const expect = @import("shakedown").expect;
const Counting = @import("shakedown").alloc.Counting;
const testing = std.testing;
const Io = std.Io;
const core = @import("relic_core");
const stash = core.commit.stash;
const worktree = core.checkout.engine;
const filter_mod = @import("filter.zig");
const lfs = @import("lfs.zig");
const testgit = @import("../testing/git.zig");
const ft = @import("../testing/filters.zig");

const native_lfs: filter_mod.Options = .{};
const with_lfs: ft.Run = .{ .native_provider = filter_mod.provider(&native_lfs) };

const big_len = 8 << 20;

/// `big_len` bytes that no pointer begins with, ending in `last`.
fn content(gpa: std.mem.Allocator, last: u8) ![]u8 {
    const bytes = try gpa.alloc(u8, big_len);
    @memset(bytes, 'x');
    bytes[bytes.len - 1] = last;
    return bytes;
}

/// Far less than one of the files.
fn expectHeld(bytes: usize) !void {
    testing.expect(bytes < big_len / 2) catch |err| {
        std.debug.print("{d} bytes held\n", .{bytes});
        return err;
    };
}

fn expectPointer(gpa: std.mem.Allocator, io: Io, r: *testgit.Repo, object: []const u8, bytes: []const u8) !void {
    const stored = try r.run(io, &.{ "cat-file", "blob", object });
    defer gpa.free(stored);
    const pointer = lfs.Pointer.recognize(stored) orelse return error.TestUnexpectedResult;
    try expect.equal(@as(u64, bytes.len), pointer.size);
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    const store: lfs.Store = .{ .base = .of(r.dir), .root = ".git/lfs" };
    try testing.expect(try store.contains(io, &pointer));
    try testing.expectEqualStrings(&std.fmt.bytesToHex(digest, .lower), &pointer.oid);
}

test "a stash stores a changed and an untracked LFS file in pieces, and a comparison with the index reads one so" {
    const gpa = testing.allocator;
    const io = testing.io;
    var r = try testgit.Repo.init(gpa, io, &.{});
    defer r.deinit();
    const old = try content(gpa, 'o');
    defer gpa.free(old);
    const new = try content(gpa, 'n');
    defer gpa.free(new);
    try r.writeFile(io, ".gitattributes", "*.bin filter=lfs -text\n");
    try r.writeFile(io, "model.bin", old);
    _ = try ft.relicAdd(gpa, io, r.dir, with_lfs);
    try r.exec(io, &.{ "commit", "-q", "-m", "one" });

    // On one task, so the peak is counted.
    var single: Io.Threaded = .init_single_threaded;
    const one = single.io();
    var counting: Counting = .init(gpa);
    const counted = counting.allocator();
    var repo = try core.repo.Repository.open(counted, one, r.dir, .{});
    defer repo.deinit(one);
    var drivers = try filter_mod.load(counted, one, &repo, .{});
    defer drivers.deinit(one);

    {
        // The same bytes again, so only the content can say.
        try r.dir.deleteFile(io, "model.bin");
        try r.writeFile(io, "model.bin", old);
        var index = try repo.openIndex(one);
        defer index.deinit();
        var state = try repo.loadWorktree(one, .{ .filters = .{ .drivers = &drivers } });
        defer state.deinit(one);
        // Every entry racy, so its stat vouches for nothing.
        index.racy_cutoff_sec = 1;
        index.racy_cutoff_nsec = 0;
        counting.resetPeak();
        const before = counting.live_bytes;
        try testing.expect(!try worktree.differsFromIndex(counted, one, r.dir, .{ .index = &index, .entry = index.find("model.bin").?.*, .db = repo.objectDatabase(), .programs = null }, state.rules()));
        try expectHeld(counting.peak_bytes - before);
    }

    try r.writeFile(io, "model.bin", new);
    try r.writeFile(io, "other.bin", old);
    counting.resetPeak();
    const before = counting.live_bytes;
    const made = (try stash.push(one, &repo, .{
        .who = .{ .name = "Fixture", .email = "fixture@example.com", .when_secs = 1_700_000_000, .offset_minutes = 0 },
        .untracked = .include,
        .grants = .{ .programs = null, .hooks = null, .filters = .{ .drivers = &drivers } },
    })).?;
    try expectHeld(counting.peak_bytes - before);
    const tracked = try gpa.print("{f}:model.bin", .{made});
    defer gpa.free(tracked);
    try expectPointer(gpa, io, &r, tracked, new);
    const untracked = try gpa.print("{f}^3:other.bin", .{made});
    defer gpa.free(untracked);
    try expectPointer(gpa, io, &r, untracked, old);
    const back = try r.readFile(io, "model.bin");
    defer gpa.free(back);
    try testing.expectEqualStrings(old, back);
}
