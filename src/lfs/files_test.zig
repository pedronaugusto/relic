//! `list` against `git lfs ls-files`: the same repository read by both.

const std = @import("std");
const Io = std.Io;

const core = @import("relic_core");
const strand = @import("strand");
const fs = core.fs.engine;
const hash = core.hash;
const repo_mod = core.repo;
const lfs = @import("lfs.zig");
const lfsfiles = @import("files.zig");
const testgit = @import("../testing/git.zig");
const testlfs = @import("../testing/lfs.zig");

const testing = std.testing;

/// What git-lfs says of one file with `--json`.
const Theirs = struct {
    name: []const u8,
    size: u64,
    checkout: bool,
    downloaded: bool,
    oid_type: []const u8,
    oid: []const u8,
    version: []const u8,
};

/// A repository git-lfs filled, and what both say of it.
const Fixture = struct {
    io: Io,
    r: testgit.Repo,

    fn init(gpa: std.mem.Allocator, io: Io) !Fixture {
        var f: Fixture = .{ .io = io, .r = try .init(gpa, io, &.{}) };
        errdefer f.r.deinit();
        try testlfs.requireGitLfs(gpa, io, &f.r.isolated.?);
        try f.git(&.{ "lfs", "install", "--local", "--skip-repo" });
        try f.r.writeFile(io, ".gitattributes", "*.dat filter=lfs -text\n");
        return f;
    }

    fn deinit(f: *Fixture) void {
        f.r.deinit();
    }

    fn git(f: *Fixture, args: []const []const u8) !void {
        f.r.gpa.free(try testlfs.git(f.r.gpa, f.io, f.r.dir, &f.r.isolated.?, args, true));
    }

    fn commit(f: *Fixture, message: []const u8) !void {
        try f.git(&.{ "add", "-A" });
        try f.git(&.{ "commit", "-q", "-m", message });
    }

    /// The object named by `revision`.
    fn oid(f: *Fixture, revision: []const u8) !hash.Oid {
        const text = try f.r.line(f.io, &.{ "rev-parse", revision });
        defer f.r.gpa.free(text);
        return .parse(.sha1, text);
    }

    /// Every version git-lfs lists with `args` is listed by relic for
    /// `which`, said the same of, and nothing else is.
    fn expectSame(f: *Fixture, args: []const []const u8, which: lfsfiles.Which) !void {
        const gpa = f.r.gpa;
        const whole = try std.mem.concat(gpa, []const u8, &.{ &.{ "lfs", "ls-files", "--json" }, args });
        defer gpa.free(whole);
        const said = try testlfs.git(gpa, f.io, f.r.dir, &f.r.isolated.?, whole, true);
        defer gpa.free(said);
        const theirs = try strand.json.parse(struct { files: ?[]const Theirs = null }, gpa, said, .{});
        defer theirs.deinit();
        const want = theirs.value.files orelse &.{};

        var repo = try repo_mod.Repository.open(gpa, f.io, f.r.dir, .{});
        defer repo.deinit(f.io);
        var ours = try lfsfiles.list(gpa, f.io, &repo, which, .{});
        defer ours.deinit();
        errdefer for (ours.files) |file| std.debug.print("listed: {s} {s} {d}\n", .{ file.path, file.oid[0..10], file.size });
        try testing.expectEqual(want.len, ours.files.len);
        for (want) |file| {
            for (ours.files) |have| {
                if (!std.mem.eql(u8, have.path, file.name) or !std.mem.eql(u8, &have.oid, file.oid)) continue;
                try testing.expectEqual(file.size, have.size);
                try testing.expectEqual(file.checkout, have.in_working_tree);
                try testing.expectEqual(file.downloaded, have.in_store);
                break;
            } else {
                std.debug.print("git-lfs lists {s} {s}\n", .{ file.name, file.oid });
                return error.TestUnexpectedResult;
            }
        }
    }
};

test "the files listed are the ones git-lfs lists, in the checkout, a commit, a range and a history" {
    const gpa = testing.allocator;
    const io = testing.io;
    var f: Fixture = try .init(gpa, io);
    defer f.deinit();
    try f.expectSame(&.{}, .checked_out);
    try f.r.writeFile(io, "a.dat", "1");
    try f.r.writeFile(io, "d/b.dat", "22");
    try f.r.writeFile(io, "empty.dat", "");
    try f.r.writeFile(io, "p.txt", "plain");
    try f.commit("one");
    try f.r.writeFile(io, "a.dat", "333");
    try f.r.dir.deleteFile(io, "d/b.dat");
    try f.r.writeFile(io, "n.dat", "4444");
    try f.commit("two");
    try f.r.writeFile(io, "a.dat", "55555");
    try f.commit("three");

    const head = try f.oid("HEAD");
    const first = try f.oid("HEAD~2");
    try f.expectSame(&.{}, .checked_out);
    try f.expectSame(&.{"HEAD~2"}, .{ .tree = first });
    try f.expectSame(&.{ "HEAD~2", "HEAD" }, .{ .history = .{ .tips = &.{head}, .exclude = &.{first} } });
    try f.expectSame(&.{"--all"}, .{ .history = .{} });
    try f.expectSame(&.{"--deleted"}, .{ .with_deleted = head });

    // The index ahead of HEAD, a file changed, one gone, and an object that
    // is not in the store.
    try f.r.writeFile(io, "staged.dat", "staged");
    // Older than the index: git-lfs runs `git diff-index`, which reads a file
    // of the index's own second through the filter again, and so puts its
    // object back while the two listings are made.
    try fs.setTimestamps(io, f.r.dir, "staged.dat", .{ .modify_timestamp = .{ .new = .{ .nanoseconds = 1_000_000_000 * std.time.ns_per_s } } });
    try f.git(&.{ "add", "staged.dat" });
    try f.r.writeFile(io, "n.dat", "of another size");
    try f.r.dir.deleteFile(io, "a.dat");
    try f.r.dir.deleteTree(io, ".git/lfs/objects");
    try f.expectSame(&.{}, .checked_out);
}

test "a listing keeps to the paths asked for" {
    const gpa = testing.allocator;
    const io = testing.io;
    var r = try testgit.Repo.init(gpa, io, &.{});
    defer r.deinit();
    const pointer = "version https://git-lfs.github.com/spec/v1\noid sha256:" ++ @as([64]u8, @splat('a')) ++ "\nsize 5\n";
    for ([_][]const u8{ "a.dat", "d/b.dat", "d/c.bin" }) |path| try r.writeFile(io, path, pointer);
    try r.exec(io, &.{ "add", "-A" });
    try r.exec(io, &.{ "commit", "-q", "-m", "pointers" });
    var repo = try repo_mod.Repository.open(gpa, io, r.dir, .{});
    defer repo.deinit(io);
    var patterns: std.heap.ArenaAllocator = .init(gpa);
    defer patterns.deinit();
    const a = patterns.allocator();
    var listing = try lfsfiles.list(gpa, io, &repo, .checked_out, .{
        .include = &.{try lfs.FetchPattern.compile(a, "d", .{})},
        .exclude = &.{try lfs.FetchPattern.compile(a, "*.bin", .{})},
    });
    defer listing.deinit();
    try testing.expectEqual(1, listing.files.len);
    try testing.expectEqualStrings("d/b.dat", listing.files[0].path);
    // The file is its pointer still, and the store is empty.
    try testing.expect(!listing.files[0].in_working_tree and !listing.files[0].in_store);
}
