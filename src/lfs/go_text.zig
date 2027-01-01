//! Text as git-lfs's Go keeps it in JSON. A path or a name is bytes to git
//! and to a file system, and JSON holds none that are not UTF-8: Go writes
//! each such byte as U+FFFD, so what is read back is the text with those
//! bytes replaced. What is written (`writeString`, and `write` for a value
//! that holds such texts), and what a text of this machine's is compared with
//! once it has been through a file or a server (`replaced`, `same`), are
//! decided here.
//! This is package plumbing, reached by no public name.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const aegis = @import("aegis");
const strand = @import("strand");

const replacement = "\u{fffd}";

/// The length of the UTF-8 sequence `s`, which is not empty, begins with,
/// or null when its first byte begins none: Go's `utf8.DecodeRuneInString`
/// answering `RuneError` with a width of one.
fn sequenceLength(s: []const u8) ?usize {
    const len = std.unicode.utf8ByteSequenceLength(s[0]) catch return null;
    if (len > s.len or !std.unicode.utf8ValidateSlice(s[0..len])) return null;
    return len;
}

/// A string as Go's `encoding/json` writes it: `<`, `>` and `&` escaped
/// for HTML, `\b`, `\f`, `\n`, `\r`, `\t` by name and other control bytes
/// as `\u00XX`, U+2028 and U+2029 escaped, and a byte that is not UTF-8 as
/// U+FFFD.
pub fn writeString(w: *Io.Writer, s: []const u8) Io.Writer.Error!void {
    try w.writeByte('"');
    var rest = s;
    while (rest.len != 0) {
        const len = sequenceLength(rest) orelse {
            try w.writeAll("\\ufffd");
            rest = rest[1..];
            continue;
        };
        const unit = rest[0..len];
        rest = rest[len..];
        switch (unit[0]) {
            '"' => try w.writeAll("\\\""),
            '\\' => try w.writeAll("\\\\"),
            '\n' => try w.writeAll("\\n"),
            '\r' => try w.writeAll("\\r"),
            '\t' => try w.writeAll("\\t"),
            0x08 => try w.writeAll("\\b"),
            0x0c => try w.writeAll("\\f"),
            '<', '>', '&', 0x00...0x07, 0x0b, 0x0e...0x1f => |c| try w.print("\\u00{x:0>2}", .{c}),
            else => if (std.mem.eql(u8, unit, "\u{2028}")) {
                try w.writeAll("\\u2028");
            } else if (std.mem.eql(u8, unit, "\u{2029}")) {
                try w.writeAll("\\u2029");
            } else try w.writeAll(unit),
        }
    }
    try w.writeByte('"');
}

/// A text spelled as Go writes it, to stand in a value `write` writes.
pub const Json = strand.json.Raw;

/// `s` as `writeString` writes it, in `arena`.
pub fn json(arena: Allocator, s: []const u8) Allocator.Error!Json {
    var out: Io.Writer.Allocating = .init(arena);
    writeString(&out.writer, s) catch return error.OutOfMemory;
    return .{ .bytes = out.written() };
}

/// Errors from `write`.
pub const WriteError = Io.Writer.Error || Allocator.Error || error{
    /// A `time_text.GoTime` in the value has no text, as Go refuses it.
    UnwritableTime,
};

/// A value made here as Go's `encoding/json` writes the one it matches: its
/// fields in order, those that are `null` left out. Its texts are `json`'s,
/// since none of them need be UTF-8. What `w` is given before a failure is a
/// part of the value.
pub fn write(arena: Allocator, w: *Io.Writer, value: anytype) WriteError!void {
    strand.json.write(w, value, .{
        .gpa = arena,
        .nulls = .omit,
        .limits = .sized(std.math.maxInt(usize)),
    }) catch |err| {
        const failed: (strand.json.WriteError(@TypeOf(value)) || WriteError) = err;
        return switch (failed) {
            error.WriteFailed => error.WriteFailed,
            error.OutOfMemory => error.OutOfMemory,
            error.UnwritableTime => error.UnwritableTime,
            else => aegis.assert.never("the value is made here, of JSON texts, and nothing bounds its size"),
        };
    };
}

/// `s` as it is read back once `writeString` has written it: `s` itself when
/// it is UTF-8, else a copy in `arena` with U+FFFD for each byte that is not.
pub fn replaced(arena: Allocator, s: []const u8) Allocator.Error![]const u8 {
    if (std.unicode.utf8ValidateSlice(s)) return s;
    var out: std.ArrayList(u8) = .empty;
    var it: Units = .{ .rest = s };
    while (it.next()) |unit| try out.appendSlice(arena, unit);
    return out.items;
}

/// Whether `a` and `b` are one text, either of them written and read back or
/// not.
pub fn same(a: []const u8, b: []const u8) bool {
    if (std.mem.eql(u8, a, b)) return true;
    var left: Units = .{ .rest = a };
    var right: Units = .{ .rest = b };
    while (left.next()) |unit| {
        if (!std.mem.eql(u8, unit, right.next() orelse return false)) return false;
    }
    return right.next() == null;
}

/// A text's characters, U+FFFD for each byte that is part of none.
const Units = struct {
    rest: []const u8,

    fn next(it: *Units) ?[]const u8 {
        if (it.rest.len == 0) return null;
        const len = sequenceLength(it.rest) orelse {
            it.rest = it.rest[1..];
            return replacement;
        };
        defer it.rest = it.rest[len..];
        return it.rest[0..len];
    }
};

const testing = std.testing;

test "text that is not UTF-8 is what Go reads back once it has written it" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    for ([_][3][]const u8{
        .{ "a.bin", "\"a.bin\"", "a.bin" },
        .{ "", "\"\"", "" },
        .{ "a\xff.bin", "\"a\\ufffd.bin\"", "a\u{fffd}.bin" },
        // A sequence cut short, a surrogate and an overlong slash: a
        // character for each byte.
        .{ "\xe2\x82", "\"\\ufffd\\ufffd\"", "\u{fffd}\u{fffd}" },
        .{ "\xed\xa0\x80", "\"\\ufffd\\ufffd\\ufffd\"", "\u{fffd}\u{fffd}\u{fffd}" },
        .{ "\xc0\xaf", "\"\\ufffd\\ufffd\"", "\u{fffd}\u{fffd}" },
        .{ "\u{fffd}é\u{2028}\u{2029}", "\"\u{fffd}é\\u2028\\u2029\"", "\u{fffd}é\u{2028}\u{2029}" },
        .{ "<&>\"\\\x00\x0b\x1f\x7f", "\"\\u003c\\u0026\\u003e\\\"\\\\\\u0000\\u000b\\u001f\x7f\"", "<&>\"\\\x00\x0b\x1f\x7f" },
    }) |case| {
        var out: Io.Writer.Allocating = .init(a);
        try writeString(&out.writer, case[0]);
        try testing.expectEqualStrings(case[1], out.written());
        try testing.expectEqualStrings(case[2], try replaced(a, case[0]));
        try testing.expect(same(case[0], case[2]));
        try testing.expect(same(case[2], case[0]));
    }
    try testing.expect(!same("a\xff", "a"));
    try testing.expect(!same("a", "a\xff"));
    try testing.expect(!same("a\xff", "ab"));
}
