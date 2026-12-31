//! The hunks and lines of one file's diff as values, where `diff.unified`
//! writes them as text, and the text that a choice of them makes: what `git
//! add -p`, `git reset -p` and `git checkout -p` ask about hunk by hunk.
//!
//! `FileDiff.apply` makes the chosen changes in the old text and
//! `FileDiff.revert` takes them out of the new one, so nothing here goes
//! through a patch, and a hunk is chosen in part without being split. The
//! patch of a choice is `diff.unifiedBody` of the old text and what `apply`
//! gives. `worktree.partial` puts a choice into the index or the working
//! tree.

const ErrorNamespace = @This();
const Self = @This();

const std = @import("std");
const aegis = @import("aegis");
const parallax = @import("parallax");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const common_tail = @import("common_tail.zig");
const diff_mod = @import("diff.zig");

/// Errors from making a `FileDiff` of a change.
pub const Error = diff_mod.UnifiedError;

/// One line of a hunk.
pub const Line = struct {
    kind: Kind,
    /// Its number in the old text, from one; `null` for an added line.
    old: ?u32,
    /// Its number in the new text, from one; `null` for a removed line.
    new: ?u32,
    /// The line with its ending, which only the last line of a text may lack.
    /// A context line is the new side's, as git prints it, which shows where
    /// a whitespace option lets the two sides differ.
    text: []const u8,

    pub const Kind = enum { context, removed, added };

    /// Whether the line is without an ending: git's "\ No newline at end of
    /// file".
    pub fn isIncomplete(line: Line) bool {
        return !std.mem.endsWith(u8, line.text, "\n");
    }
};

/// One hunk, its ranges as its `@@` line has them.
pub const Hunk = struct {
    /// The first line in the old text, from one; the line before it where
    /// `old_len` is zero.
    old_start: u32,
    old_len: u32,
    /// The first line in the new text, from one; the line before it where
    /// `new_len` is zero.
    new_start: u32,
    new_len: u32,
    /// The text after the second `@@`: the line that starts the function
    /// around the hunk, empty for none.
    heading: []const u8,
    /// The hunk's lines are `lines[first..][0..count]`.
    first: u32,
    count: u32,

    /// The hunk's lines among all of its diff.
    pub fn of(hunk: Hunk, lines: []const Line) []const Line {
        return lines[hunk.first..][0..hunk.count];
    }
};

/// A choice among the lines of one diff, by their indexes in `lines`. A
/// context line in it says nothing. It is made for one list of lines, whose
/// number it knows, and is for no other: a caller that makes the diff again
/// chooses again.
pub const Chosen = struct {
    pub const Error = Allocator.Error;

    set: std.bit_set.Dynamic,

    /// No line of `lines`.
    pub fn none(gpa: Allocator, lines: []const Line) Allocator.Error!Chosen {
        return .{ .set = try .initEmpty(gpa, lines.len) };
    }

    /// Every line of `lines`.
    pub fn all(gpa: Allocator, lines: []const Line) Allocator.Error!Chosen {
        return .{ .set = try .initFull(gpa, lines.len) };
    }

    /// Release it, `gpa` being the allocator it was made with.
    pub fn deinit(chosen: *Chosen, gpa: Allocator) void {
        chosen.set.deinit(gpa);
        chosen.* = undefined;
    }

    /// Choose every line of `hunk`.
    pub fn addHunk(chosen: *Chosen, hunk: Hunk) void {
        chosen.addLines(hunk.first, hunk.count);
    }

    /// Choose `count` lines from the one at `first` on.
    pub fn addLines(chosen: *Chosen, first: u32, count: u32) void {
        chosen.set.setRangeValue(.{ .start = first, .end = @as(usize, first) + count }, true);
    }

    /// Choose the line at `index`, or no longer.
    pub fn toggle(chosen: *Chosen, index: u32) void {
        chosen.set.toggle(index);
    }

    pub fn contains(chosen: *const Chosen, index: usize) bool {
        return chosen.set.isSet(index);
    }

    /// Whether every change among `lines` is chosen.
    pub fn hasAll(chosen: *const Chosen, lines: []const Line) bool {
        chosen.assertFor(lines);
        for (lines, 0..) |line, i| if (line.kind != .context and !chosen.contains(i)) return false;
        return true;
    }

    /// Whether any change among `lines` is chosen.
    pub fn hasAny(chosen: *const Chosen, lines: []const Line) bool {
        chosen.assertFor(lines);
        for (lines, 0..) |line, i| if (line.kind != .context and chosen.contains(i)) return true;
        return false;
    }

    /// The choice was made for as many lines as `lines` has.
    pub fn assertFor(chosen: *const Chosen, lines: []const Line) void {
        aegis.assert.invariant(chosen.set.capacity() == lines.len, "a choice is used with the lines it was made for");
    }
};

/// One file's diff as values. It owns everything in it.
pub const FileDiff = struct {
    pub const Error = ErrorNamespace.Error;

    /// Private: what the rest is in.
    arena: std.heap.ArenaAllocator,
    /// The texts compared; for a binary pair the bytes read, which are none
    /// where `FilePair.Sources` leaves them unread.
    old: []const u8,
    new: []const u8,
    /// The lines of every hunk, one hunk after another.
    lines: []const Line,
    hunks: []const Hunk,
    /// Whether either side is binary: there are no lines then.
    binary: bool,
    /// Whether either text is a `textconv` program's and not the file's: its
    /// lines are to be read, and no choice of them makes a file.
    converted: bool,

    pub fn deinit(d: *FileDiff) void {
        d.arena.deinit();
        d.* = undefined;
    }

    /// The diff of two texts, compared as text whatever they hold.
    /// `options` says how lines are compared and how much context a hunk
    /// has; what it says of headers and colours is not read. Ends with
    /// `error.Canceled` once the task `io` runs is canceled.
    pub fn of(gpa: Allocator, io: Io, texts: diff_mod.Texts, options: diff_mod.Options) diff_mod.TextError!FileDiff {
        if (texts.old.len > diff_mod.max_text_bytes or texts.new.len > diff_mod.max_text_bytes) return error.InputTooLarge;
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        errdefer arena_state.deinit();
        const arena = arena_state.allocator();
        // The lines are slices of the diff's own copies.
        const old = try arena.dupe(u8, texts.old);
        const new = try arena.dupe(u8, texts.new);
        var differ: parallax.Differ = .init(gpa);
        defer differ.deinit();
        var ends: [2][]const u8 = .{ old, new };
        if (options.context == 0) common_tail.trim(&ends[0], &ends[1]);
        const found = try differ.lines(ends[0], ends[1], options.lines(io));
        const hunk_options = options.grouping();
        var collected: Collector = .{ .arena = arena, .options = &options, .ranges = found.hunks(hunk_options) };
        var nowhere: Io.Writer.Discarding = .init(&.{});
        parallax.writeUnified(&nowhere.writer, found, .{ .hunks = hunk_options, .function_names = options.function_context_names }, Collecting{ .into = &collected }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            // The collector writes nothing, and what discards it never fails.
            error.WriteFailed => unreachable,
        };
        try diff_mod.IgnoredLines.finish(options.ignored_lines);
        return .{
            .arena = arena_state,
            .old = old,
            .new = new,
            .lines = collected.lines.items,
            .hunks = collected.hunks.items,
            .binary = false,
            .converted = false,
        };
    }

    /// The diff of `change`, its sides read and converted from `sources` as
    /// `diff.unified` reads them for a patch: binary by its driver or its
    /// bytes, its functions by its driver's pattern, its algorithm by its
    /// driver's where there is one.
    pub fn ofChange(gpa: Allocator, io: Io, sources: diff_mod.FilePair.Sources, change: diff_mod.Change, options: diff_mod.Options) Self.Error!FileDiff {
        var pair: diff_mod.FilePair = undefined;
        try pair.init(gpa, io, sources, .{ .old = change.old, .new = change.new });
        defer pair.deinit();
        if (pair.binary) {
            var arena: std.heap.ArenaAllocator = .init(gpa);
            errdefer arena.deinit();
            const old = try arena.allocator().dupe(u8, pair.bytes[0]);
            const new = try arena.allocator().dupe(u8, pair.bytes[1]);
            return .{ .arena = arena, .old = old, .new = new, .lines = &.{}, .hunks = &.{}, .binary = true, .converted = false };
        }
        var scratch: std.heap.ArenaAllocator = .init(gpa);
        defer scratch.deinit();
        var asked = if (change.old == null and change.new == null) options else try options.ofDriver(scratch.allocator(), io, sources.drivers, change);
        if (asked.function_line == null) asked.function_line = try pair.functionLine();
        var out: FileDiff = try .of(gpa, io, .{ .old = pair.texts[0], .new = pair.texts[1] }, asked);
        errdefer out.deinit();
        try pair.finish();
        out.converted = pair.converted[0] or pair.converted[1];
        return out;
    }

    /// The old text with the chosen changes made in it, owned by the caller:
    /// all of them give the new text and none the old one. A removed line
    /// that stays keeps its place before the lines added after it, as in
    /// `git apply`.
    ///
    /// A last line without an ending gets one where the choice puts a line
    /// after it, the one the text's first line has, or the other text's where
    /// it has none. `git apply` joins the two lines there.
    ///
    /// Under a whitespace option the lines that differ only in what it
    /// ignores are not among the changes, and stay as the old text has them,
    /// and so do the changes `ignore_blank_lines` or `ignored_lines` leaves
    /// out of every hunk.
    pub fn apply(d: *const FileDiff, gpa: Allocator, chosen: *const Chosen) Allocator.Error![]u8 {
        return d.make(gpa, chosen, .old);
    }

    /// The new text with the chosen changes taken back out of it, owned by
    /// the caller: all of them give the old text and none the new one. It is
    /// `apply` of every other change, but under a whitespace option, where
    /// the lines that are no change stay as the new text has them.
    pub fn revert(d: *const FileDiff, gpa: Allocator, chosen: *const Chosen) Allocator.Error![]u8 {
        return d.make(gpa, chosen, .new);
    }

    const Side = enum { old, new };

    /// `from`'s text with each chosen line of its own left out and each of
    /// the other side's put in.
    fn make(d: *const FileDiff, gpa: Allocator, chosen: *const Chosen, from: Side) Allocator.Error![]u8 {
        aegis.assert.invariant(!d.binary, "lines are chosen of a text");
        chosen.assertFor(d.lines);
        const base = if (from == .old) d.old else d.new;
        var out: Made = .{ .rest = base, .ending = endingOf(base) orelse endingOf(if (from == .old) d.new else d.old) orelse "\n" };
        errdefer out.bytes.deinit(gpa);
        try out.bytes.ensureTotalCapacity(gpa, @max(d.old.len, d.new.len));
        const own: Line.Kind = if (from == .old) .removed else .added;
        for (d.hunks) |hunk| {
            const start, const len = if (from == .old) .{ hunk.old_start, hunk.old_len } else .{ hunk.new_start, hunk.new_len };
            try out.copyTo(gpa, if (len == 0) start else start - 1);
            for (hunk.of(d.lines), hunk.first..) |line, i| {
                if (line.kind == .context) {
                    try out.copyLine(gpa);
                } else if (line.kind == own) {
                    if (chosen.contains(i)) out.skipLine() else try out.copyLine(gpa);
                } else if (chosen.contains(i)) try out.put(gpa, line.text);
            }
        }
        try out.put(gpa, out.rest);
        return out.bytes.toOwnedSlice(gpa);
    }
};

/// How the first line of `text` ends, `null` where it does not.
fn endingOf(text: []const u8) ?[]const u8 {
    const end = std.mem.findScalar(u8, text, '\n') orelse return null;
    return if (end != 0 and text[end - 1] == '\r') "\r\n" else "\n";
}

/// A text being made of another's lines.
const Made = struct {
    bytes: std.ArrayList(u8) = .empty,
    /// What is left of the text it is made from, and how many lines are gone
    /// from it.
    rest: []const u8,
    at: u32 = 0,
    /// The ending a line without one gets where another follows it.
    ending: []const u8,

    /// Copy the lines up to the one numbered `line`, from zero.
    fn copyTo(m: *Made, gpa: Allocator, line: u32) Allocator.Error!void {
        const whole = m.rest;
        var end: usize = 0;
        while (m.at < line) : (m.at += 1) end += lineLen(whole[end..]);
        try m.put(gpa, whole[0..end]);
        m.rest = whole[end..];
    }

    fn copyLine(m: *Made, gpa: Allocator) Allocator.Error!void {
        const line = m.rest[0..lineLen(m.rest)];
        m.skipLine();
        try m.put(gpa, line);
    }

    fn skipLine(m: *Made) void {
        m.rest = m.rest[lineLen(m.rest)..];
        m.at += 1;
    }

    fn put(m: *Made, gpa: Allocator, lines: []const u8) Allocator.Error!void {
        if (lines.len == 0) return;
        const last = m.bytes.items;
        if (last.len != 0 and last[last.len - 1] != '\n') try m.bytes.appendSlice(gpa, m.ending);
        try m.bytes.appendSlice(gpa, lines);
    }

    fn lineLen(text: []const u8) usize {
        return if (std.mem.findScalar(u8, text, '\n')) |end| end + 1 else text.len;
    }
};

/// The hunks and lines, taken as parallax's unified writer comes to them, so
/// that a hunk's heading and what it holds are the patch's own.
const Collector = struct {
    arena: Allocator,
    options: *const diff_mod.Options,
    /// The hunks the writer writes, asked for a second time.
    ranges: parallax.HunkIterator,
    lines: std.ArrayList(Line) = .empty,
    hunks: std.ArrayList(Hunk) = .empty,
    /// The old line, from zero, the next line that is in the old text has.
    old_at: u32 = 0,
};

/// The unified writer's context: a pointer's methods are not looked for.
const Collecting = struct {
    into: *Collector,

    pub fn heading(c: Collecting, line: []const u8) ?[]const u8 {
        return diff_mod.FunctionLine.heading(c.into.options.function_line, line);
    }

    pub fn ignore(c: Collecting, line: []const u8) bool {
        return diff_mod.IgnoredLines.matches(c.into.options.ignored_lines, line);
    }

    pub fn paint(c: Collecting, w: *Io.Writer, line: parallax.UnifiedLine) (Io.Writer.Error || Allocator.Error)!void {
        _ = w;
        const into = c.into;
        const kind: Line.Kind = switch (line.kind) {
            .context => .context,
            .old => .removed,
            .new => .added,
            .hunk => {
                const range = into.ranges.next(c).?;
                into.old_at = range.old_start;
                return into.hunks.append(into.arena, .{
                    .old_start = if (range.old_len == 0) range.old_start else range.old_start + 1,
                    .old_len = range.old_len,
                    .new_start = if (range.new_len == 0) range.new_start else range.new_start + 1,
                    .new_len = range.new_len,
                    .heading = line.heading,
                    .first = @intCast(into.lines.items.len),
                    .count = 0,
                });
            },
            // A line without an ending says so itself.
            .incomplete => return,
            // Written only where names are given.
            .old_file, .new_file => unreachable,
        };
        try into.lines.append(into.arena, .{
            .kind = kind,
            .old = if (kind == .added) null else into.old_at + 1,
            .new = if (kind == .removed) null else line.number + 1,
            .text = line.text,
        });
        if (kind != .added) into.old_at += 1;
        into.hunks.items[into.hunks.items.len - 1].count += 1;
    }
};
