//! The lines of a patch that came as text, and the same patch with some of
//! its changes alone: a mailed change taken in part, as `git add -p` splits
//! one of its own.

const ErrorNamespace = @This();
const Self = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;

const patch = @import("patch.zig");
const hunks = @import("../diff/hunks.zig");
const labels = @import("../diff/labels.zig");

/// Errors from `lines` and `choose`.
pub const Error = Allocator.Error || error{
    /// The file's change is a binary one, which has no lines, or some were
    /// chosen of a symbolic link's or a submodule's, whose text is one
    /// target or one commit: it is applied whole or not at all.
    NotByLines,
    /// A hunk numbers its lines past 2^32, which no text of 1023 MiB has.
    LineNumberTooLarge,
};

/// The hunks of one file of a patch as `diff.hunks` has a diff's, so that
/// one view shows both. The texts are the patch's; the lists are its own.
pub const FileLines = struct {
    pub const Error = ErrorNamespace.Error;

    /// Private: what the lists are in.
    arena: std.heap.ArenaAllocator,
    /// The lines of every hunk, one hunk after another. A line the patch
    /// says has no newline at its end has none here.
    lines: []const hunks.Line,
    hunks: []const hunks.Hunk,

    pub fn deinit(l: *FileLines) void {
        l.arena.deinit();
        l.* = undefined;
    }
};

/// The lines of `file`, one of a `Patch`'s, which must outlive them. A file
/// with only its name or its mode changed has none.
pub fn lines(gpa: Allocator, file: *const patch.FilePatch) Self.Error!FileLines {
    if (file.is_binary) return error.NotByLines;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena_state.deinit();
    const arena = arena_state.allocator();
    var out: std.ArrayList(hunks.Line) = .empty;
    const listed = try arena.alloc(hunks.Hunk, file.fragments.len);
    for (file.fragments, listed) |fragment, *hunk| {
        const header_end = lineLen(fragment.text);
        hunk.* = .{
            .old_start = try number(fragment.old_pos),
            .old_len = try number(fragment.old_lines),
            .new_start = try number(fragment.new_pos),
            .new_len = try number(fragment.new_lines),
            .heading = headingOf(fragment.text[0..header_end]),
            .first = @intCast(out.items.len),
            .count = 0,
        };
        var old = hunk.old_start;
        var new = hunk.new_start;
        var rest = fragment.text[header_end..];
        while (rest.len != 0) {
            const text = rest[0..lineLen(rest)];
            rest = rest[text.len..];
            const kind: hunks.Line.Kind = switch (text[0]) {
                '-' => .removed,
                '+' => .added,
                // git's `\ No newline at end of file`, in whatever language:
                // the line before it has no ending.
                '\\' => {
                    const last = &out.items[out.items.len - 1];
                    last.text = std.mem.cutSuffix(u8, last.text, "\n") orelse last.text;
                    continue;
                },
                // A blank context line may come without its space.
                else => .context,
            };
            try out.append(arena, .{
                .kind = kind,
                .old = if (kind == .added) null else old,
                .new = if (kind == .removed) null else new,
                .text = if (text[0] == '\n') text else text[1..],
            });
            if (kind != .added) old +|= 1;
            if (kind != .removed) new +|= 1;
        }
        hunk.count = @intCast(out.items.len - hunk.first);
    }
    return .{ .arena = arena_state, .lines = out.items, .hunks = listed };
}

fn number(value: usize) Self.Error!u32 {
    return std.math.cast(u32, value) orelse error.LineNumberTooLarge;
}

/// What follows the second `@@`, without the space before it.
fn headingOf(header: []const u8) []const u8 {
    const after = 3 + (std.mem.find(u8, header[3..], "@@") orelse return "");
    return std.mem.trim(u8, header[after + 2 ..], " \r\n");
}

fn lineLen(text: []const u8) usize {
    return if (std.mem.findScalar(u8, text, '\n')) |end| end + 1 else text.len;
}

/// The patch of `file`, one of a `Patch`'s, with the changes among its lines
/// that `chosen` has and no other: a patch `apply` takes forwards as it
/// takes any, with git's headers and its paths under `a/` and `b/`, as they
/// were read. `chosen` is made of what `lines` gives for the same file.
///
/// A removed line not chosen is context, and an added one is left out; a
/// hunk with nothing chosen in it goes. The file is made, renamed, copied or
/// changed in mode with the first line chosen, and deleted only with all of
/// them. With none chosen the patch is empty, and there is nothing to apply;
/// a file that has no lines keeps the whole of its patch. A symbolic link's
/// change and a submodule's is taken with all of its lines or with none, and
/// anything between is `error.NotByLines`.
///
/// Where the old file's last line has no ending and a line chosen comes
/// after it, the patch gives it one, the first that a line of the patch has.
pub fn choose(gpa: Allocator, file: *const patch.FilePatch, chosen: *const hunks.Chosen) Self.Error![]u8 {
    var all = try lines(gpa, file);
    defer all.deinit();
    chosen.assertFor(all.lines);
    if (all.lines.len != 0 and !chosen.hasAny(all.lines)) return gpa.dupe(u8, "");
    const whole = chosen.hasAll(all.lines);
    if (!whole) for ([_]patch.Mode{ file.old_mode, file.new_mode }) |mode| {
        if (patch.isSymlink(mode) or patch.isGitlink(mode)) return error.NotByLines;
    };
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try writeHeader(gpa, &out, file, whole, all.lines.len != 0);
    // How many lines the hunks before have added to the file, less those
    // they took.
    var shift: i64 = 0;
    const ending = for (all.lines) |line| {
        if (!line.isIncomplete()) break if (std.mem.endsWith(u8, line.text, "\r\n")) "\r\n" else "\n";
    } else "\n";
    for (all.hunks) |hunk| {
        const added, const removed = counts(all.lines, hunk, chosen);
        if (added == 0 and removed == 0) continue;
        const new_len = hunk.old_len - removed + added;
        // The lines before the hunk, which it numbers itself from where it
        // has none.
        const before: i64 = @as(i64, hunk.old_start) - @intFromBool(hunk.old_len != 0) + shift;
        try out.print(gpa, "@@ -{d},{d} +{d},{d} @@", .{ hunk.old_start, hunk.old_len, @max(before, 0) + @intFromBool(new_len != 0), new_len });
        if (hunk.heading.len != 0) try out.print(gpa, " {s}", .{hunk.heading});
        try out.append(gpa, '\n');
        try writeHunk(gpa, &out, all.lines, hunk, chosen, ending);
        shift += @as(i64, added) - removed;
    }
    return out.toOwnedSlice(gpa);
}

fn counts(all: []const hunks.Line, hunk: hunks.Hunk, chosen: *const hunks.Chosen) struct { u32, u32 } {
    var added: u32 = 0;
    var removed: u32 = 0;
    for (hunk.of(all), hunk.first..) |line, i| {
        if (!chosen.contains(i)) continue;
        switch (line.kind) {
            .added => added += 1,
            .removed => removed += 1,
            .context => {},
        }
    }
    return .{ added, removed };
}

fn writeHunk(gpa: Allocator, out: *std.ArrayList(u8), all: []const hunks.Line, hunk: hunks.Hunk, chosen: *const hunks.Chosen, ending: []const u8) Self.Error!void {
    // The last line the new file has here: any before it needs an ending.
    var last: usize = hunk.first;
    for (hunk.of(all), hunk.first..) |line, i| {
        const stays = switch (line.kind) {
            .context => true,
            .removed => !chosen.contains(i),
            .added => chosen.contains(i),
        };
        if (stays) last = i;
    }
    for (hunk.of(all), hunk.first..) |line, i| switch (line.kind) {
        .added => if (chosen.contains(i)) {
            const ended = line.isIncomplete() and i < last;
            try writeLine(gpa, out, '+', line.text, if (ended) ending else "\n");
            if (line.isIncomplete() and !ended) try out.appendSlice(gpa, no_newline);
        },
        .context, .removed => {
            const goes = line.kind == .removed and chosen.contains(i);
            const ended = !goes and line.isIncomplete() and i < last;
            try writeLine(gpa, out, if (goes or ended) '-' else ' ', line.text, "\n");
            if (line.isIncomplete()) try out.appendSlice(gpa, no_newline);
            if (ended) try writeLine(gpa, out, '+', line.text, ending);
        },
    };
}

const no_newline = "\\ No newline at end of file\n";

/// `text` after its sign, with `ending` where it has none.
fn writeLine(gpa: Allocator, out: *std.ArrayList(u8), sign: u8, text: []const u8, ending: []const u8) Allocator.Error!void {
    try out.append(gpa, sign);
    try out.appendSlice(gpa, text);
    if (!std.mem.endsWith(u8, text, "\n")) try out.appendSlice(gpa, ending);
}

/// git's headers for the file, `whole` saying whether all of it is taken and
/// `has_lines` whether there are hunks for the `---` and `+++` lines.
fn writeHeader(gpa: Allocator, out: *std.ArrayList(u8), file: *const patch.FilePatch, whole: bool, has_lines: bool) Self.Error!void {
    const deleted = file.is_delete == .yes and whole;
    const created = file.is_new == .yes;
    const old_path = file.old_name orelse file.new_name.?;
    // What is left of a file the patch deletes keeps its name.
    const new_path = if (file.is_delete == .yes) old_path else file.new_name orelse old_path;
    const old_name = try labels.quoteTwo(gpa, "a/", if (created) new_path else old_path, true);
    defer gpa.free(old_name);
    const new_name = try labels.quoteTwo(gpa, "b/", new_path, true);
    defer gpa.free(new_name);
    // A plain diff that empties a file may mean to delete it, which only its
    // `---` and `+++` lines leave open: git's own header says which.
    if (file.is_new != .unknown and file.is_delete != .unknown) try out.print(gpa, "diff --git {s} {s}\n", .{ old_name, new_name });
    if (created) {
        try out.print(gpa, "new file mode {o:0>6}\n", .{if (file.new_mode != 0) file.new_mode else patch.mode_file});
    } else if (deleted) {
        try out.print(gpa, "deleted file mode {o:0>6}\n", .{if (file.old_mode != 0) file.old_mode else patch.mode_file});
    } else if (file.is_delete != .yes and file.old_mode != 0 and file.new_mode != 0 and file.old_mode != file.new_mode) {
        try out.print(gpa, "old mode {o:0>6}\nnew mode {o:0>6}\n", .{ file.old_mode, file.new_mode });
    }
    if (file.is_rename or file.is_copy) {
        const word = if (file.is_rename) "rename" else "copy";
        const from = try labels.quoteTwo(gpa, "", old_path, true);
        defer gpa.free(from);
        const to = try labels.quoteTwo(gpa, "", new_path, true);
        defer gpa.free(to);
        try out.print(gpa, "similarity index {d}%\n{s} from {s}\n{s} to {s}\n", .{ file.score, word, from, word, to });
    }
    // The names git looks for a three-way merge's base by. The new one is of
    // the whole change.
    if (file.old_oid_prefix.len != 0) try out.print(gpa, "index {s}..{s}\n", .{ file.old_oid_prefix, file.new_oid_prefix });
    if (!has_lines) return;
    try out.print(gpa, "--- {s}{s}\n+++ {s}{s}\n", .{
        if (created) "/dev/null" else old_name, tab(old_name, !created),
        if (deleted) "/dev/null" else new_name, tab(new_name, !deleted),
    });
}

/// The tab git puts after a name with a space in it.
fn tab(name: []const u8, named: bool) []const u8 {
    return if (named and std.mem.findScalar(u8, name, ' ') != null) "\t" else "";
}
