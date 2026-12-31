//! What a change should not bring in: `git diff --check`. Conflict markers
//! left standing, whitespace errors and blank lines added at a file's end,
//! each with the line it is on; `Report.write` writes them as git does.
//!
//! The lines looked at are those git's own check adds, found by a plain line
//! diff whatever the options of the diff shown beside it.

const ErrorNamespace = @This();

const std = @import("std");
const parallax = @import("parallax");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const hash = @import("../hash/hash.zig");
const odb_mod = @import("../odb/odb.zig");
const color = @import("../config/color.zig");
const ctype = @import("../text.zig").ctype;
const whitespace = @import("../text.zig").whitespace;
const attributes = @import("../patterns.zig").attributes;
const diff = @import("diff.zig");
const driver_mod = @import("driver.zig");
const input = @import("input.zig");
const paint = @import("paint.zig");

const Oid = hash.Oid;

/// Errors from looking.
pub const Error = diff.NumstatError || error{
    /// `core.whitespace` or a `whitespace` attribute names both
    /// `tab-in-indent` and `indent-with-non-tab`.
    ConflictingWhitespaceRules,
};

/// What is wrong with a line.
pub const Kind = union(enum) {
    /// A conflict marker, as long as the path's `conflict-marker-size`, or
    /// seven characters.
    conflict_marker,
    whitespace: Whitespace,
    /// The file's last line, added, has no newline: `incomplete-line`, which
    /// git does not look for unless asked. A symbolic link has none and is
    /// not told of.
    no_newline_at_end,
    /// The first of the blank lines the change adds at the file's end.
    blank_at_end,
};

/// The whitespace errors of one line, as `core.whitespace` names them. At
/// least one is there.
pub const Whitespace = struct {
    blank_at_eol: bool = false,
    space_before_tab: bool = false,
    indent_with_non_tab: bool = false,
    tab_in_indent: bool = false,
    /// The line, with its ending where it has one.
    text: []const u8,
    /// Private: the rule it was found by.
    rule: u32,

    fn found(rule: u32, text: []const u8) ?Whitespace {
        const errors = whitespace.check(text, rule & ~whitespace.incomplete_line);
        if (errors == 0) return null;
        return .{
            .blank_at_eol = errors & whitespace.blank_at_eol != 0,
            .space_before_tab = errors & whitespace.space_before_tab != 0,
            .indent_with_non_tab = errors & whitespace.indent_with_non_tab != 0,
            .tab_in_indent = errors & whitespace.tab_in_indent != 0,
            .text = text,
            .rule = rule & ~whitespace.incomplete_line,
        };
    }
};

/// One thing wrong.
pub const Problem = struct {
    /// The file's path after the change.
    path: []const u8,
    /// Its line there, from one.
    line: u32,
    kind: Kind,
};

/// Everything found, the files in the changes' order and each file's lines
/// in its own, the blank lines at its end last. A change that brings nothing
/// in has no problems, where git's command ends in 0.
pub const Report = struct {
    pub const Error = ErrorNamespace.Error;

    arena: std.heap.ArenaAllocator,
    problems: []const Problem,

    pub fn deinit(r: *Report) void {
        r.arena.deinit();
        r.* = undefined;
    }

    /// The report as `git diff --check` writes it. The paths are written as
    /// they are, which git does here too.
    pub fn write(r: *const Report, gpa: Allocator, w: *Io.Writer, options: WriteOptions) (Allocator.Error || Io.Writer.Error)!void {
        for (r.problems) |p| {
            const path = std.mem.cutPrefix(u8, p.path, options.relative_to) orelse p.path;
            try w.print("{s}:{d}: ", .{ path, p.line });
            const line = switch (p.kind) {
                .conflict_marker => {
                    try w.writeAll("leftover conflict marker\n");
                    continue;
                },
                .no_newline_at_end => {
                    try writeErrors(gpa, w, whitespace.incomplete_line);
                    continue;
                },
                .blank_at_end => {
                    try writeErrors(gpa, w, whitespace.blank_at_eof);
                    continue;
                },
                .whitespace => |found| found,
            };
            try writeErrors(gpa, w, whitespace.check(line.text, line.rule));
            const colors = options.colors;
            const set = if (colors) |c| c.new.bytes() else "";
            const reset = if (colors != null) color.reset else "";
            try w.print("{s}+{s}", .{ set, reset });
            _ = try whitespace.checkEmit(line.text, line.rule, .{ .w = w, .set = set, .reset = reset, .ws = if (colors) |c| c.whitespace.bytes() else "" });
            if (!std.mem.endsWith(u8, line.text, "\n")) try w.writeByte('\n');
        }
    }

    fn writeErrors(gpa: Allocator, w: *Io.Writer, errors: u32) (Allocator.Error || Io.Writer.Error)!void {
        const text = try whitespace.errorString(gpa, errors);
        defer gpa.free(text);
        try w.print("{s}.\n", .{text});
    }
};

/// How a report is written.
pub const WriteOptions = struct {
    /// The colours of `diff.Colors`, `null` for none.
    colors: ?*const paint.Colors = null,
    /// `--relative`: the directory, with its trailing slash, paths are
    /// written from.
    relative_to: []const u8 = "",
};

/// What is looked at.
pub const Inputs = struct {
    db: *odb_mod.Odb,
    changes: []const diff.Change,
    /// Which driver a file takes, which says whether it is binary; a file
    /// that is binary after the change is passed over.
    drivers: driver_mod.Drivers = .{},
    /// The bytes of the blobs `db` does not hold, the working tree's files
    /// as they would be stored, each under the name its bytes hash to.
    contents: ?*const std.AutoHashMapUnmanaged(Oid, []const u8) = null,
};

/// How it is looked at.
pub const Options = struct {
    /// Which errors a path is checked for, and whose attributes say how long
    /// its conflict markers are.
    whitespace: diff.WhitespaceRule = .{},
};

/// Look at every file `inputs.changes` leave changed. A path in conflict, a
/// directory and a submodule are passed over, and a deleted file adds
/// nothing.
pub fn files(gpa: Allocator, io: Io, inputs: Inputs, options: Options) Error!Report {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena.deinit();
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    var differ: parallax.Differ = .init(gpa);
    defer differ.deinit();
    var out: std.ArrayList(Problem) = .empty;
    for (inputs.changes) |change| {
        try io.checkCancel();
        if (change.status == .unmerged or change.isDirectory()) continue;
        const new = change.new orelse continue;
        if (new.mode == .gitlink) continue;
        _ = scratch.reset(.{ .retain_with_limit = 1 << 20 });
        const a = scratch.allocator();
        const driver = try inputs.drivers.of(a, io, .{ .path = new.path, .mode = new.mode });
        const after = try Text.read(io, inputs, new.oid, try inputs.drivers.binaryPast(driver)) orelse continue;
        defer after.deinit(inputs.db);
        if (try inputs.drivers.binary(driver, after.bytes)) continue;
        const old: ?Oid = if (change.old) |o| (if (o.mode == .gitlink) null else o.oid) else null;
        const before: Text = if (old) |oid| (try Text.read(io, inputs, oid, std.math.maxInt(u64))).? else .{ .bytes = "", .owned = null };
        defer before.deinit(inputs.db);
        if (before.bytes.len > diff.max_text_bytes or after.bytes.len > diff.max_text_bytes) return error.InputTooLarge;

        var rule = try options.whitespace.of(a, io, new.path);
        if (new.mode == .symlink) rule &= ~whitespace.incomplete_line;
        const marker_len: u32 = if (options.whitespace.attrs) |attrs| (try attrs.lookup(a, new.path, .file)).conflictMarkerSize() else 7;
        const path = try arena.allocator().dupe(u8, new.path);
        const found = try differ.lines(before.bytes, after.bytes, .{ .indent_heuristic = false, .io = io });
        for (found.changes) |c| for (c.new_start..c.new_start + c.new_len) |i| {
            const number: u32 = @intCast(i);
            const line = found.new.get(number);
            var problem: Problem = .{ .path = path, .line = number + 1, .kind = .conflict_marker };
            if (isConflictMarker(line, marker_len)) try out.append(arena.allocator(), problem);
            if (Whitespace.found(rule, line)) |errors| {
                problem.kind = .{ .whitespace = errors };
                problem.kind.whitespace.text = try arena.allocator().dupe(u8, line);
                try out.append(arena.allocator(), problem);
            }
            if (rule & whitespace.incomplete_line != 0 and !std.mem.endsWith(u8, line, "\n")) {
                problem.kind = .no_newline_at_end;
                try out.append(arena.allocator(), problem);
            }
        };
        if (rule & whitespace.blank_at_eof != 0) if (paint.blankAtEnd(before.bytes, after.bytes)) |at| {
            try out.append(arena.allocator(), .{ .path = path, .line = at.new, .kind = .blank_at_end });
        };
    }
    const problems = out.items;
    return .{ .arena = arena, .problems = problems };
}

/// A blob's bytes, the database allocator's where they were read from it.
const Text = struct {
    bytes: []const u8,
    owned: ?[]u8,

    /// `null` for a blob longer than `limit`.
    fn read(io: Io, inputs: Inputs, oid: Oid, limit: u64) Error!?Text {
        if (inputs.contents) |contents| if (contents.get(oid)) |bytes| return .{ .bytes = bytes, .owned = null };
        const bytes = try input.object(io, inputs.db, oid, limit) orelse return null;
        return .{ .bytes = bytes, .owned = bytes };
    }

    fn deinit(text: Text, db: *odb_mod.Odb) void {
        if (text.owned) |bytes| db.allocator().free(bytes);
    }
};

/// git's `is_conflict_marker`: the character `len` times over and then a
/// space or the line's end.
fn isConflictMarker(line: []const u8, len: u32) bool {
    if (line.len < len) return false;
    switch (line[0]) {
        '=', '>', '<', '|' => {},
        else => return false,
    }
    for (line[1..len]) |byte| if (byte != line[0]) return false;
    return line.len == len or ctype.isSpace(line[len]);
}

test "a conflict marker is its character as often as asked and then a space or the end" {
    for ([_]struct { []const u8, u32, bool }{
        .{ "=======\n", 7, true },
        .{ "=======", 7, true },
        .{ "<<<<<<< HEAD\n", 7, true },
        .{ "||||||| base\n", 7, true },
        .{ "======\n", 7, false },
        .{ "========\n", 7, false },
        .{ "=======x\n", 7, false },
        .{ "-------\n", 7, false },
        .{ "", 7, false },
        .{ "==\n", 2, true },
        .{ ">\n", 1, true },
    }) |case| try std.testing.expectEqual(case[2], isConflictMarker(case[0], case[1]));
}
