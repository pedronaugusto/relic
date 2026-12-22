//! Whether what an exchange names is here whole: git's `check_connected`,
//! `rev-list --objects <tips> --not --all`. An object that exists says
//! nothing of what is below it -- a transfer cut short, or one refused for
//! what it lacked, leaves its objects behind -- so only what a ref names is
//! taken to be whole, and everything past that is walked.

const std = @import("std");
const expect = @import("../testing/expect.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const hash = @import("../hash/hash.zig");
const odb_mod = @import("../odb/odb.zig");
const object_walk = @import("../walk/object/walk.zig");

const Oid = hash.Oid;

/// Errors from `whole`: those of the walk, but for an object it misses.
pub const Error = object_walk.Error;

/// Whether `db` has everything `tips` reach and `known` do not. `known`,
/// what the refs name, is whole with all below it, and one that is not here
/// is passed over. A commit in `db`'s shallow boundary ends its history.
pub fn whole(gpa: Allocator, io: Io, db: *odb_mod.Odb, tips: []const Oid, known: []const Oid) Error!bool {
    // The commits are read only down to where `known` begins, which a
    // bitmap would not shorten.
    var reached = object_walk.missing(gpa, io, db, tips, .{ .exclude = known, .use_bitmaps = false }) catch |err| switch (err) {
        error.MissingObject, error.ObjectNotFound => return false,
        else => |e| return e,
    };
    defer reached.deinit();
    // A blob is listed by the tree that names it, and never read.
    for (reached.entries) |entry| {
        if (!try db.exists(io, entry.oid)) return false;
    }
    return true;
}

const testing = std.testing;
const testgit = @import("../testing/git.zig");

test "history is whole when everything past what is known is here, and what is known is not looked into" {
    const gpa = testing.allocator;
    const io = testing.io;
    var repo = try testgit.Repo.init(gpa, io, &.{});
    defer repo.deinit();
    var commits: [3]Oid = undefined;
    var blobs: [3]Oid = undefined;
    for (&commits, &blobs, 0..) |*commit, *blob, i| {
        var name_buf: [16]u8 = undefined;
        const name = try std.mem.print(&name_buf, "{d}.txt", .{i});
        try repo.writeFile(io, name, name);
        try repo.exec(io, &.{ "add", name });
        try repo.exec(io, &.{ "commit", "-q", "-m", name });
        const oid = try repo.line(io, &.{ "rev-parse", "HEAD" });
        defer gpa.free(oid);
        commit.* = try Oid.parse(.sha1, oid);
        const file = try repo.line(io, &.{ "hash-object", name });
        defer gpa.free(file);
        blob.* = try Oid.parse(.sha1, file);
    }
    const git_dir = try repo.gitDir(io);
    defer git_dir.close(io);
    const Case = struct { without: ?Oid, known: []const Oid, whole: bool };
    // Each case removes one more object, from the newest commit down.
    const cases = [_]Case{
        .{ .without = null, .known = &.{}, .whole = true },
        .{ .without = blobs[1], .known = commits[1..2], .whole = true },
        .{ .without = null, .known = commits[0..1], .whole = false },
        .{ .without = null, .known = &.{}, .whole = false },
        .{ .without = commits[1], .known = commits[0..1], .whole = false },
    };
    for (cases) |case| {
        if (case.without) |oid| {
            var hex: [hash.max_hex_len]u8 = undefined;
            const text = oid.hex(&hex);
            var path_buf: [80]u8 = undefined;
            try git_dir.deleteFile(io, try std.mem.print(&path_buf, "objects/{s}/{s}", .{ text[0..2], text[2..] }));
        }
        var db = try odb_mod.Odb.open(gpa, io, git_dir, .sha1, .{ .probe_timestamp_resolution = false });
        defer db.deinit(io);
        try expect.equal(case.whole, try whole(gpa, io, &db, commits[2..3], case.known));
    }
}

test "a tag among what is known whose target is not here is passed over, as git's rev-list passes over it" {
    const gpa = testing.allocator;
    const io = testing.io;
    var repo = try testgit.Repo.init(gpa, io, &.{});
    defer repo.deinit();
    try repo.exec(io, &.{ "commit", "-q", "--allow-empty", "-m", "one" });
    const commit = try repo.line(io, &.{ "rev-parse", "HEAD" });
    defer gpa.free(commit);
    try repo.writeFile(io, "tagged", "tagged");
    const target = try repo.line(io, &.{ "hash-object", "-w", "tagged" });
    defer gpa.free(target);
    try repo.exec(io, &.{ "tag", "-a", "of-a-file", "-m", "of a file", target });
    const tag = try repo.line(io, &.{ "rev-parse", "of-a-file" });
    defer gpa.free(tag);
    const git_dir = try repo.gitDir(io);
    defer git_dir.close(io);
    var path_buf: [80]u8 = undefined;
    try git_dir.deleteFile(io, try std.mem.print(&path_buf, "objects/{s}/{s}", .{ target[0..2], target[2..] }));
    var db = try odb_mod.Odb.open(gpa, io, git_dir, .sha1, .{ .probe_timestamp_resolution = false });
    defer db.deinit(io);
    const tips = [_]Oid{try .parse(.sha1, commit)};
    const known = [_]Oid{try .parse(.sha1, tag)};
    try testing.expect(try whole(gpa, io, &db, &tips, &known));
}
