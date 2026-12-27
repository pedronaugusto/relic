//! Files whose ends are alike for more than a block of git's
//! `trim_common_tail`, changed where many lines are the same: which of them
//! is the new one depends on what was compared. For the diffs, the blame and
//! the combined diff, each against git.

const std = @import("std");
const Allocator = std.mem.Allocator;

/// A file before and after a change, and after another on top of it.
pub const File = struct { name: []const u8, old: []const u8, new: []const u8, last: []const u8 };

/// How many of `files` are generated.
const random_files = 24;

/// Every file, in `arena`.
pub fn files(arena: Allocator) Allocator.Error![]const File {
    const many = try repeated(arena, "x\n", 2000);
    const few = try repeated(arena, "x\n", 300);
    const long = try repeated(arena, "abcdef\n", 700);
    const unended = try repeated(arena, "z", 3000);
    var out: std.ArrayList(File) = .empty;
    const start = "x\ny\n";
    const middle = many[0..2000];
    const cases = [_][3][]const u8{
        .{ "same-start", many, try join(arena, &.{ "x\n", many }) },
        .{ "same-end", many, try join(arena, &.{ many, "x\n" }) },
        .{ "other-start", many, try join(arena, &.{ start, many }) },
        .{ "other-middle", many, try join(arena, &.{ middle, "y\n", middle }) },
        .{ "other-end", many, try join(arena, &.{ many, "y\n" }) },
        .{ "other-near-end", many, try join(arena, &.{ many, "y\n", few }) },
        .{ "line-gone", try join(arena, &.{ many, "x\n" }), many },
        .{ "short", few, try join(arena, &.{ few, "x\n" }) },
        .{ "one-block", many[0..1024], many[0..1026] },
        .{ "inside-a-line", long, try join(arena, &.{ long, "abcdef\n" }) },
        .{ "unended", try join(arena, &.{ many, "end" }), try join(arena, &.{ many, "x\nend" }) },
        .{ "newly-ended", many[0 .. many.len - 1], many },
        .{ "no-ending", try join(arena, &.{ "a\n", unended }), try join(arena, &.{ "b\n", unended }) },
    };
    for (cases) |case| try out.append(arena, .{ .name = case[0], .old = case[1], .new = case[2], .last = try join(arena, &.{ case[2], "x\n" }) });
    var prng: std.Random.DefaultPrng = .init(0x7a11);
    const random = prng.random();
    for (0..random_files) |i| {
        const lines = try arena.alloc([]const u8, 100 + random.uintLessThan(usize, 700));
        for (lines) |*line| line.* = some(random);
        const old = try join(arena, lines);
        const new = try changed(arena, random, old);
        try out.append(arena, .{ .name = try arena.print("random-{d}", .{i}), .old = old, .new = new, .last = try changed(arena, random, new) });
    }
    return out.items;
}

/// One of a few lines, most of them the same.
fn some(random: std.Random) []const u8 {
    const lines = [_][]const u8{ "}\n", "}\n", "}\n", "\n", "    x = 1;\n", "if (x) {\n" };
    return lines[random.uintLessThan(usize, lines.len)];
}

/// `text` with one to three runs of its lines taken out, doubled or
/// changed.
fn changed(arena: Allocator, random: std.Random, text: []const u8) Allocator.Error![]const u8 {
    var lines: std.ArrayList([]const u8) = .empty;
    var rest = text;
    while (std.mem.findScalar(u8, rest, '\n')) |at| {
        try lines.append(arena, rest[0 .. at + 1]);
        rest = rest[at + 1 ..];
    }
    for (0..1 + random.uintLessThan(usize, 3)) |_| {
        const at = random.uintLessThan(usize, lines.items.len - 4);
        const run = try arena.dupe([]const u8, lines.items[at..][0 .. 1 + random.uintLessThan(usize, 4)]);
        switch (random.uintLessThan(u8, 3)) {
            0 => lines.replaceRangeAssumeCapacity(at, run.len, &.{}),
            1 => try lines.insertSlice(arena, at, run),
            else => for (lines.items[at..][0..run.len]) |*line| {
                line.* = some(random);
            },
        }
    }
    return join(arena, lines.items);
}

fn join(arena: Allocator, parts: []const []const u8) Allocator.Error![]const u8 {
    return std.mem.concat(arena, u8, parts);
}

/// `text`, `count` times over. The caller's.
pub fn repeated(gpa: Allocator, text: []const u8, count: usize) Allocator.Error![]const u8 {
    const out = try gpa.alloc(u8, text.len * count);
    for (0..count) |i| @memcpy(out[i * text.len ..][0..text.len], text);
    return out;
}
