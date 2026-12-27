//! A commit-graph that says of a commit what its object does not, under a
//! checksum that is right: what a walk reads from a damaged one.

const std = @import("std");
const commit_graph = @import("../odb/commit_graph.zig");
const hash = @import("../hash/hash.zig");
const testgit = @import("git.zig");
const Oid = hash.Oid;

const path = ".git/objects/info/commit-graph";

/// `main` and `side`, a commit each from one that `before` others lead to,
/// `side`'s dated before that one, all with the same file, in a commit-graph
/// of `version`.
pub fn forked(before: usize, version: enum { levels, dates }) !testgit.Repo {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var git = try testgit.Repo.init(gpa, io, &.{});
    errdefer git.deinit();
    var stream: std.ArrayList(u8) = .empty;
    defer stream.deinit(gpa);
    const fork = before + 1;
    for (1..fork + 3) |mark| {
        const date = if (mark == fork + 2) 1_600_000_000 else 1_700_000_000 + mark;
        try stream.print(gpa, "commit refs/heads/{s}\nmark :{d}\ncommitter A <a@b> {d} +0000\ndata 0\n", .{ if (mark == fork + 2) "side" else "main", mark, date });
        if (mark > 1) try stream.print(gpa, "from :{d}\n", .{@min(mark - 1, fork)});
        if (mark == 1) try stream.appendSlice(gpa, "M 100644 inline file\ndata 2\na\n");
        try stream.append(gpa, '\n');
    }
    try stream.appendSlice(gpa, "done\n");
    gpa.free(try git.runInput(io, &.{ "fast-import", "--quiet", "--done" }, stream.items));
    try git.exec(io, &.{ "-c", if (version == .levels) "commitGraph.generationVersion=1" else "commitGraph.generationVersion=2", "commit-graph", "write", "--reachable" });
    return git;
}

/// Where the commit-graph has `rev`.
pub fn positionOf(git: *testgit.Repo, rev: []const u8) !u32 {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var graph = try commit_graph.Graph.parse(gpa, .sha1, try git.readFile(io, path));
    defer graph.deinit();
    const name = try git.line(io, &.{ "rev-parse", rev });
    defer gpa.free(name);
    return (try graph.find(try Oid.parse(.sha1, name))).?;
}

/// What of a commit's row is another: a parent's position, or how far its
/// corrected date is above its own.
const Column = enum { parent, second_parent, corrected_date };

/// Make the commit-graph say `value` in `column` of `rev`'s row, under a
/// checksum taken again.
pub fn lie(git: *testgit.Repo, rev: []const u8, column: Column, value: u32) !void {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const position = try positionOf(git, rev);
    const bytes = try git.readFile(io, path);
    defer gpa.free(bytes);
    const at: struct { table: *const [4]u8, width: usize, offset: usize } = switch (column) {
        .parent => .{ .table = "CDAT", .width = 36, .offset = 20 },
        .second_parent => .{ .table = "CDAT", .width = 36, .offset = 24 },
        .corrected_date => .{ .table = "GDA2", .width = 4, .offset = 0 },
    };
    var entry: usize = 8;
    while (!std.mem.eql(u8, bytes[entry..][0..4], at.table)) entry += 12;
    const table: usize = @intCast(std.mem.readInt(u64, bytes[entry + 4 ..][0..8], .big));
    const cell = bytes[table + position * at.width + at.offset ..][0..4];
    try std.testing.expect(std.mem.readInt(u32, cell, .big) != value);
    std.mem.writeInt(u32, cell, value, .big);
    var hasher: hash.Hasher = .init(.sha1);
    hasher.update(bytes[0 .. bytes.len - 20]);
    @memcpy(bytes[bytes.len - 20 ..], hasher.final().raw());
    try git.dir.deleteFile(io, path);
    try git.writeFile(io, path, bytes);
}
