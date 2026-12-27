//! The end two texts share, left out before their lines are compared where
//! no context is asked for, as git's `xdi_diff` does.

const std = @import("std");

/// The size of what is compared at once from the end.
const block = 1024;

/// xdiff's `trim_common_tail`: whole blocks of 1024 bytes the two ends
/// share, given back up to the first line ending in them. Where many lines
/// are alike it decides which of them is the new one, so a diff with no
/// context (a blame, a combined diff, `-U0`, the words of a word diff) is
/// git's only after it, and one with context only without it. Line numbers
/// stay as they are.
pub fn trim(a: *[]const u8, b: *[]const u8) void {
    var trimmed: usize = 0;
    const smaller = @min(a.len, b.len);
    while (block + trimmed <= smaller and std.mem.eql(u8, a.*[a.len - trimmed - block .. a.len - trimmed], b.*[b.len - trimmed - block .. b.len - trimmed])) trimmed += block;
    var recovered: usize = 0;
    const tail = a.*[a.len - trimmed ..];
    while (recovered < trimmed) {
        recovered += 1;
        if (tail[recovered - 1] == '\n') break;
    }
    a.* = a.*[0 .. a.len - (trimmed - recovered)];
    b.* = b.*[0 .. b.len - (trimmed - recovered)];
}

/// `text` over and over.
fn times(comptime text: []const u8, comptime count: usize) *const [text.len * count]u8 {
    const all = comptime all: {
        @setEvalBranchQuota(20 * count);
        var out: [text.len * count]u8 = undefined;
        for (0..count) |i| @memcpy(out[i * text.len ..][0..text.len], text);
        break :all out;
    };
    return &all;
}

test "what two ends share goes in whole blocks, but for the line the first of them is in" {
    const Case = struct { a: []const u8, b: []const u8, left: [2]usize };
    const line = "abcdef\n";
    for ([_]Case{
        .{ .a = "", .b = "", .left = .{ 0, 0 } },
        // Less than a block is no block.
        .{ .a = times("x\n", 511), .b = times("x\n", 512), .left = .{ 1022, 1024 } },
        .{ .a = times("x\n", 512), .b = times("x\n", 512), .left = .{ 2, 2 } },
        .{ .a = times("x\n", 2000), .b = times("x\n", 2001), .left = .{ 930, 932 } },
        // The block starts inside a line, which stays whole.
        .{ .a = times(line, 200), .b = "new\n" ++ times(line, 200), .left = .{ 1400 - 1024 + 2, 1404 - 1024 + 2 } },
        // One with no line ending in it is given back whole.
        .{ .a = "a\n" ++ times("z", 3000), .b = "b\n" ++ times("z", 3000), .left = .{ 3002, 3002 } },
    }) |case| {
        var a = case.a;
        var b = case.b;
        trim(&a, &b);
        try std.testing.expectEqual(case.left, .{ a.len, b.len });
        try std.testing.expect(std.mem.startsWith(u8, case.a, a) and std.mem.startsWith(u8, case.b, b));
    }
}
