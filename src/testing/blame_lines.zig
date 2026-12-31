//! A blame as text, a line for each line blamed, of `git blame
//! --line-porcelain` and of relic's, so the two compare as strings:
//! `<line> <commit> <line there> <path>` and what marks it.

const std = @import("std");
const Allocator = std.mem.Allocator;

const hash = @import("../hash/hash.zig");
const blame = @import("../diff/blame.zig");

/// The configuration under which git says which lines it marks.
pub const marked: []const []const u8 = &.{ "-c", "blame.markIgnoredLines=true", "-c", "blame.markUnblamableLines=true" };

const marks = [_][]const u8{ "ignored", "unblamable", "boundary" };

/// What `git blame --root --line-porcelain` wrote. The caller's.
pub fn ofPorcelain(gpa: Allocator, porcelain: []const u8) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    var in_head = false;
    var on: [marks.len]bool = @splat(false);
    var filename: []const u8 = "";
    var lines = std.mem.splitScalar(u8, porcelain, '\n');
    // `<commit> <there> <here>`, the headers, and a tab before the line.
    while (lines.next()) |line| {
        if (!in_head) {
            if (line.len == 0) continue;
            var fields = std.mem.tokenizeScalar(u8, line, ' ');
            const commit = fields.next().?;
            const there = fields.next().?;
            try out.writer.print("{s} {s} {s}", .{ fields.next().?, commit, there });
            in_head = true;
            on = @splat(false);
        } else if (std.mem.startsWith(u8, line, "\t")) {
            try out.writer.print(" {s}", .{filename});
            for (marks, on) |mark, is_on| if (is_on) try out.writer.print(" {s}", .{mark});
            try out.writer.writeByte('\n');
            in_head = false;
        } else if (std.mem.cutPrefix(u8, line, "filename ")) |name| {
            filename = name;
        } else for (marks, &on) |mark, *is_on| {
            if (std.mem.eql(u8, line, mark)) is_on.* = true;
        }
    }
    return out.toOwnedSlice();
}

/// What `found` says. The caller's.
pub fn ofBlame(gpa: Allocator, found: *const blame.Blame) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    for (found.hunks) |h| {
        var hex: [hash.max_hex_len]u8 = undefined;
        const commit = h.commit orelse hash.Oid.zero(.sha1);
        const name = commit.hex(&hex);
        for (0..h.count) |i| {
            try out.writer.print("{d} {s} {d} {s}", .{ h.final_start + i, name, h.orig_start + i, h.path });
            for (marks, [_]bool{ h.ignored, h.unblamable, h.boundary }) |mark, is_on| if (is_on) try out.writer.print(" {s}", .{mark});
            try out.writer.writeByte('\n');
        }
    }
    return out.toOwnedSlice();
}
