//! The hunks of a patch cut to some lines of the new side, as `git log -L`
//! writes them: a hunk for each range that something changed in, holding the
//! whole range and nothing beside it.

const std = @import("std");
const Io = std.Io;
const parallax = @import("parallax");

const LineRange = @import("line_range.zig").LineRange;
const expect = @import("shakedown").expect;

const no_newline = "\\ No newline at end of file\n";

/// git cuts a function line here before it drops trailing whitespace.
const heading_max_len = 80;

/// `options` with as much context as makes one hunk of all that changed
/// within any one of `lines`.
fn wide(options: parallax.HunkOptions, lines: []const LineRange) parallax.HunkOptions {
    var out = options;
    for (lines) |range| out.context = @max(out.context, (range.last orelse range.first) - range.first + 1);
    return out;
}

/// Whether `write` has anything to write.
pub fn any(found: parallax.Diff, options: parallax.HunkOptions, lines: []const LineRange, context: anytype) bool {
    var it = found.hunks(wide(options, lines));
    while (it.next(context)) |hunk| for (lines) |range| {
        if (Cut.of(hunk, range) != null) return true;
    };
    return false;
}

/// `parallax.writeUnified` for `lines` alone, which are in order, no two
/// touching, and name their last line. `context` paints as there.
pub fn write(w: *Io.Writer, found: parallax.Diff, options: parallax.UnifiedOptions, lines: []const LineRange, context: anytype) parallax.WriteError(@TypeOf(context))!void {
    var it = found.hunks(wide(options.hunks, lines));
    // As git looks for a hunk's heading: back to where the search for the
    // hunk before began, whose heading stands where there is none.
    var searched: i64 = -1;
    var heading: []const u8 = "";
    var first = true;
    while (it.next(context)) |hunk| {
        if (options.function_names) {
            const from = @as(i64, hunk.old_start) - 1;
            heading = headingBefore(found.old, from, searched, context) orelse heading;
            searched = from;
        }
        for (lines) |range| {
            const cut = Cut.of(hunk, range) orelse continue;
            if (first) if (options.files) |files| {
                try context.paint(w, .{ .kind = .old_file, .text = files.old });
                try context.paint(w, .{ .kind = .new_file, .text = files.new });
            };
            first = false;
            var buf: [64]u8 = undefined;
            var header: Io.Writer = .fixed(&buf);
            // Each range has its count, also where it is 1. The buffer holds
            // four 32-bit numbers.
            try header.print("@@ -{d},{d} +{d},{d} @@", .{ cut.old_shown, cut.old_len, cut.from + 1, cut.to - cut.from });
            try context.paint(w, .{ .kind = .hunk, .text = header.buffered(), .heading = heading });
            var at = cut.from;
            for (hunk.changes) |change| {
                if (change.new_start > cut.end) break;
                while (at < @min(change.new_start, cut.to)) : (at += 1) try writeContext(w, options, found.new.get(at), at, context);
                if (cut.hasOld(change)) for (change.old_start..change.old_start + change.old_len) |i| try writeContent(w, .old, '-', found.old.get(@intCast(i)), @intCast(i), context);
                while (at < @min(change.new_start + change.new_len, cut.to)) : (at += 1) try writeContent(w, .new, '+', found.new.get(at), at, context);
            }
            while (at < cut.to) : (at += 1) try writeContext(w, options, found.new.get(at), at, context);
        }
    }
}

/// What a range shows of a hunk. Lines are counted from zero.
const Cut = struct {
    /// The new side's lines shown, up to `to`, and where the range ends,
    /// which may be past the hunk.
    from: u32,
    to: u32,
    end: u32,
    old_len: u32,
    /// The number the header gives the old side: that of the next line there,
    /// though none may be shown, where a whole patch gives the one before.
    old_shown: u32,

    /// `null` where the range has nothing of the hunk, or context alone.
    fn of(hunk: parallax.Hunk, range: LineRange) ?Cut {
        const last = range.last orelse std.math.maxInt(u32);
        var cut: Cut = .{ .from = @max(range.first - 1, hunk.new_start), .to = @min(last, hunk.new_start + hunk.new_len), .end = last, .old_len = 0, .old_shown = 0 };
        if (cut.from >= cut.to) return null;
        var changed = false;
        var added: u32 = 0;
        var old_at = hunk.changes[0].old_start -| (hunk.changes[0].new_start -| cut.from);
        for (hunk.changes) |change| {
            if (change.new_start > cut.end) break;
            const new_end = change.new_start + change.new_len;
            if (change.new_start < cut.from) {
                old_at = change.old_start + change.old_len + (cut.from -| new_end);
            } else if (change.new_start == cut.from) old_at = change.old_start;
            if (cut.hasOld(change)) {
                cut.old_len += change.old_len;
                changed = true;
            }
            const inside = @min(new_end, cut.to) -| @max(change.new_start, cut.from);
            added += inside;
            changed = changed or inside != 0;
        }
        if (!changed) return null;
        cut.old_len += cut.to - cut.from - added;
        cut.old_shown = if (hunk.old_len == 0) old_at else old_at + 1;
        return cut;
    }

    /// Whether the lines `change` removed are shown: those that stood before
    /// a line of the range, or right after its last.
    fn hasOld(cut: Cut, change: parallax.Change) bool {
        return change.old_len != 0 and change.new_start >= cut.from and change.new_start <= cut.end;
    }
};

fn headingBefore(lines: parallax.Lines, from: i64, limit: i64, context: anytype) ?[]const u8 {
    var at = from;
    while (at > limit and at >= 0 and at < lines.len()) : (at -= 1) {
        const line = lines.get(@intCast(at));
        const text = context.heading(std.mem.cutSuffix(u8, line, "\n") orelse line) orelse continue;
        return std.mem.trimEnd(u8, text[0..@min(text.len, heading_max_len)], &std.ascii.whitespace);
    }
    return null;
}

fn writeContext(w: *Io.Writer, options: parallax.UnifiedOptions, line: []const u8, number: u32, context: anytype) parallax.WriteError(@TypeOf(context))!void {
    const sign: u8 = if (options.suppress_blank_empty and std.mem.eql(u8, line, "\n")) 0 else ' ';
    try writeContent(w, .context, sign, line, number, context);
}

fn writeContent(w: *Io.Writer, kind: parallax.UnifiedLine.Kind, sign: u8, line: []const u8, number: u32, context: anytype) parallax.WriteError(@TypeOf(context))!void {
    try context.paint(w, .{ .kind = kind, .text = line, .sign = sign, .number = number });
    if (!std.mem.endsWith(u8, line, "\n")) try context.paint(w, .{ .kind = .incomplete, .text = no_newline, .sign = sign });
}

test "a range shows itself whole where something in it changed, and what was removed at either edge" {
    const Plain = struct {
        pub fn heading(_: @This(), line: []const u8) ?[]const u8 {
            return if (std.mem.startsWith(u8, line, "fn")) line else null;
        }
        pub fn paint(_: @This(), w: *Io.Writer, line: parallax.UnifiedLine) Io.Writer.Error!void {
            return parallax.writeLine(w, line);
        }
    };
    const gpa = std.testing.allocator;
    var differ: parallax.Differ = .init(gpa);
    defer differ.deinit();
    const found = try differ.lines("fn a  \n1\n2\n3\n4\n5\n6\n7", "fn a  \n1\n3\n4\nx\ny\n5\n6\n8", .{});
    for ([_]struct { []const LineRange, []const u8 }{
        // Lines 1 to 9 of the new text: fn a, 1, 3, 4, x, y, 5, 6, 8.
        // All that changed is one hunk, from the first line, and as in git it
        // has no heading.
        .{ &.{.{ .first = 1, .last = 1 }}, "" },
        .{ &.{.{ .first = 1, .last = 2 }}, "@@ -1,3 +1,2 @@\n fn a  \n 1\n-2\n" },
        .{ &.{.{ .first = 3, .last = 4 }}, "@@ -3,3 +3,2 @@\n-2\n 3\n 4\n" },
        .{ &.{.{ .first = 4, .last = 5 }}, "@@ -5,1 +4,2 @@\n 4\n+x\n" },
        .{ &.{.{ .first = 5, .last = 6 }}, "@@ -6,0 +5,2 @@\n+x\n+y\n" },
        .{ &.{.{ .first = 6, .last = 7 }}, "@@ -6,1 +6,2 @@\n+y\n 5\n" },
        .{ &.{.{ .first = 7, .last = 7 }}, "" },
        .{ &.{ .{ .first = 2, .last = 3 }, .{ .first = 9, .last = 9 } }, "@@ -2,3 +2,2 @@\n 1\n-2\n 3\n@@ -8,1 +9,1 @@\n-7\n\\ No newline at end of file\n+8\n\\ No newline at end of file\n" },
    }) |case| {
        var out: Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        try write(&out.writer, found, .{ .function_names = true }, case[0], Plain{});
        try std.testing.expectEqualStrings(case[1], out.written());
        try expect.equal(case[1].len != 0, any(found, .{}, case[0], Plain{}));
    }

    // One that starts past the function's line has it, trimmed.
    const further = try differ.lines("fn a  \n1\n2\n3\n4\n5\n6\n7\n8\n", "fn a  \n1\n2\n3\n4\n5\n6\n7\nx\n", .{});
    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try write(&out.writer, further, .{ .function_names = true }, &.{.{ .first = 9, .last = 9 }}, Plain{});
    try std.testing.expectEqualStrings("@@ -9,1 +9,1 @@ fn a\n-8\n+x\n", out.written());
}
