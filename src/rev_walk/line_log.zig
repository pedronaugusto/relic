//! `git log -L <range>:<file>`: the commits that changed some lines of a
//! file, the lines followed back as they moved and the file through its
//! renames.
//!
//! It is git 2.56's `line-log.c`. The commits come in topological order, no
//! parent before its children. Each hands its parent the lines its own come
//! from: they are carried back over the changes between the two files, a
//! change that touches them bringing all the lines it replaced. A commit is
//! shown when a change touches the lines. One that only moves them, or that
//! removes lines right before the first or right after the last, is not. A
//! merge that leaves the lines as one of its parents has them hands them to
//! that parent alone and is not shown; any other hands each parent its lines,
//! and is shown without a diff, as git shows it.
//!
//! Where a commit creates a file that is followed, its source is looked for
//! among the files the commit removes, and with copies among the others
//! followed.

const Self = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const parallax = @import("parallax");
const expect = @import("shakedown").expect;

const hash = @import("../hash/hash.zig");
const odb_mod = @import("../odb/odb.zig");
const diff = @import("../diff/diff.zig");
const common_tail = @import("../diff/common_tail.zig");
const labels = @import("../diff/labels.zig");
const line_range = @import("../diff/line_range.zig");
const pathspec = @import("../patterns.zig").pathspec;
const walk_mod = @import("../walk/walk.zig");
const repo_mod = @import("../repo/repo.zig");

const Oid = hash.Oid;
const Span = line_range.Span;
const Repository = repo_mod.Repository;

/// Errors from following lines.
pub const Error = walk_mod.Error || diff.Error || diff.TextError || pathspec.Error || repo_mod.Error || error{
    /// A path is not a file in the commit begun at.
    PathNotFound,
    /// A range that begins at line zero or ends before it begins.
    LineRangeInvalid,
    /// A range that begins after its file's last line.
    LineRangePastEnd,
};

/// Where the log begins and ends, and the lines.
pub const Inputs = struct {
    /// The one commit begun at, as git takes one alone with `-L`.
    commit: Oid,
    /// `^<commit>`: commits whose history is left out.
    exclude: []const Oid = &.{},
    /// The lines followed, as `commit` has them, of one file or of several. A
    /// file named twice is followed for both; without any line it is followed
    /// whole. `diff.line_range.parse` reads git's `-L`.
    files: []const diff.PathLines,
};

/// How the lines are followed.
pub const Options = struct {
    /// `--first-parent`: a merge is compared with its first parent, and only
    /// that one is walked.
    first_parent: bool = false,
    /// How the source of a file that a commit creates is found; `null`, git's
    /// `--no-renames`, ends its lines there. `diff.RenameSettings.options`
    /// has what the configuration says. `find_copies_harder` finds no more
    /// here than `detect_copies`.
    renames: ?diff.RenameOptions = .{},
};

/// A commit shown.
pub const Entry = struct {
    commit: Oid,
    /// The commit's changes that touch the lines, in the order the files are
    /// followed in; none for a merge.
    changes: []const diff.Change,
    /// For each of `changes`, the lines followed as the commit has them: what
    /// `diff.UnifiedInputs.lines` takes to write git's patch.
    lines: []const diff.PathLines,
};

/// The lines followed in one file of a commit, in order, no two touching.
const Followed = struct { path: []const u8, spans: []const Span };

/// What following lines from a commit to a parent finds.
const Step = struct {
    changes: []const diff.Change,
    lines: []const diff.PathLines,
    /// What the parent follows.
    followed: []const Followed,
};

/// The two trees compared; no `old` is a root commit's.
const Sides = struct { old: ?Oid, new: Oid };

/// The commits shown, newest first, one at a time.
pub const LineLog = struct {
    pub const Error = Self.Error;

    gpa: Allocator,
    repo: *Repository,
    options: Options,
    walk: walk_mod.Walk,
    /// What the entries and `handed` hold.
    arena: std.heap.ArenaAllocator,
    /// What the children walked so far leave each commit to follow.
    handed: Oid.Map([]const Followed),

    /// Begin at `inputs.commit`, whose files are read. The log keeps `repo`,
    /// and copies what it needs of `inputs`.
    pub fn init(gpa: Allocator, io: Io, repo: *Repository, inputs: Inputs, options: Options) Self.Error!LineLog {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        errdefer arena.deinit();
        const a = arena.allocator();
        const db = repo.objectDatabase();
        var walk: walk_mod.Walk = .init(gpa, db);
        errdefer walk.deinit();
        walk.sort = .topological;
        walk.first_parent = options.first_parent;
        try walk.push(inputs.commit);
        for (inputs.exclude) |oid| try walk.hide(oid);

        const tree = try repo.commitTree(io, inputs.commit);
        var files: std.ArrayList(Followed) = .empty;
        for (inputs.files) |given| {
            const found = (try db.treeEntry(io, tree, given.path)) orelse return error.PathNotFound;
            if (found.mode == .tree) return error.PathNotFound;
            const text = try textOf(a, io, db, .{ .path = given.path, .mode = found.mode, .oid = found.oid });
            const spans = try line_range.spans(a, given.lines, try line_range.countLines(text));
            // A file with no line in it has none to follow.
            if (spans[0].start == spans[0].end) continue;
            try add(a, &files, .{ .path = try a.dupe(u8, given.path), .spans = spans });
        }
        // Unique: a path is followed once.
        std.mem.sortUnstable(Followed, files.items, {}, byPath);
        var handed: Oid.Map([]const Followed) = .empty;
        errdefer handed.deinit(gpa);
        try handed.put(gpa, inputs.commit, files.items);
        return .{ .gpa = gpa, .repo = repo, .options = options, .walk = walk, .arena = arena, .handed = handed };
    }

    pub fn deinit(l: *LineLog) void {
        l.handed.deinit(l.gpa);
        l.walk.deinit();
        l.arena.deinit();
        l.* = undefined;
    }

    /// The next commit shown, or `null` at the end. The entry is the log's,
    /// until `deinit`. After an error the log has only its `deinit` left: the
    /// commit it was at is not taken again.
    pub fn next(l: *LineLog, io: Io) Self.Error!?Entry {
        while (try l.walk.next(io)) |c| {
            // Every child has been here: the order is topological.
            const given = l.handed.fetchRemove(c.oid) orelse continue;
            const followed = given.value;
            if (followed.len == 0) continue;
            if (c.parents.len > 1) {
                const parents = if (l.options.first_parent) c.parents[0..1] else c.parents;
                if (try l.merge(io, .{ .tree = c.tree, .parents = parents }, followed)) return .{ .commit = c.oid, .changes = &.{}, .lines = &.{} };
                continue;
            }
            const old: ?Oid = if (c.parents.len == 0) null else try l.repo.commitTree(io, c.parents[0]);
            const step = try l.compare(io, .{ .old = old, .new = c.tree }, followed);
            if (c.parents.len == 1) try l.hand(c.parents[0], step.followed);
            if (step.changes.len != 0) return .{ .commit = c.oid, .changes = step.changes, .lines = step.lines };
        }
        return null;
    }

    /// Hand a merge's lines on, and say whether it is shown: git's
    /// `process_ranges_merge_commit`.
    fn merge(l: *LineLog, io: Io, commit: struct { tree: Oid, parents: []const Oid }, followed: []const Followed) Self.Error!bool {
        const steps = try l.arena.allocator().alloc(Step, commit.parents.len);
        for (commit.parents, steps) |parent, *step| {
            step.* = try l.compare(io, .{ .old = try l.repo.commitTree(io, parent), .new = commit.tree }, followed);
            if (step.changes.len == 0) {
                try l.hand(parent, step.followed);
                return false;
            }
        }
        for (commit.parents, steps) |parent, step| try l.hand(parent, step.followed);
        return true;
    }

    /// Have `commit` follow `followed` beside what another child left it.
    fn hand(l: *LineLog, commit: Oid, followed: []const Followed) Allocator.Error!void {
        const a = l.arena.allocator();
        const slot = try l.handed.getOrPutValue(l.gpa, commit, &.{});
        var out: std.ArrayList(Followed) = .empty;
        var one = slot.value_ptr.*;
        var two = followed;
        // git's `line_log_data_merge`, by path where both have one left.
        while (one.len != 0 and two.len != 0) {
            const from = if (std.mem.order(u8, one[0].path, two[0].path) != .gt) &one else &two;
            try add(a, &out, from.*[0]);
            from.* = from.*[1..];
        }
        for (one) |f| try add(a, &out, f);
        for (two) |f| try add(a, &out, f);
        slot.value_ptr.* = out.items;
    }

    /// The changes between the two trees that touch `followed`, and where its
    /// lines come from in the old one.
    fn compare(l: *LineLog, io: Io, sides: Sides, followed: []const Followed) Self.Error!Step {
        const a = l.arena.allocator();
        var scratch_state: std.heap.ArenaAllocator = .init(l.gpa);
        defer scratch_state.deinit();
        const scratch = scratch_state.allocator();
        const db = l.repo.objectDatabase();
        const made = try l.changesOf(scratch, io, sides, followed);
        var changes: std.ArrayList(diff.Change) = .empty;
        var lines: std.ArrayList(diff.PathLines) = .empty;
        var before: std.ArrayList(Followed) = .empty;
        for (followed) |f| {
            const change = for (made) |c| {
                if (c.new != null and std.mem.eql(u8, c.new.?.path, f.path)) break c;
            } else {
                try add(a, &before, f);
                continue;
            };
            var old: []const u8 = if (change.old) |entry| try textOf(scratch, io, db, entry) else "";
            var new = try textOf(scratch, io, db, change.new.?);
            common_tail.trim(&old, &new);
            var differ: parallax.Differ = .init(l.gpa);
            defer differ.deinit();
            // Always git's plain comparison, whatever a patch is written with.
            const found = try differ.lines(old, new, .{ .indent_heuristic = false, .io = io });
            const back = try carried(a, found.changes, f.spans);
            const was: ?diff.Entry = if (change.old) |entry| .{ .path = try a.dupe(u8, entry.path), .mode = entry.mode, .oid = entry.oid } else null;
            if (back.spans.len != 0) try add(a, &before, .{ .path = was.?.path, .spans = back.spans });
            if (!back.touched) continue;
            var shown = change;
            shown.old = was;
            shown.new.?.path = f.path;
            try changes.append(a, shown);
            try lines.append(a, .{ .path = f.path, .lines = try rangesOf(a, f.spans) });
        }
        return .{ .changes = changes.items, .lines = lines.items, .followed = before.items };
    }

    /// What changed between the two trees of the files followed, a file made
    /// paired with its source: git's `queue_diffs`.
    fn changesOf(l: *LineLog, scratch: Allocator, io: Io, sides: Sides, followed: []const Followed) Self.Error![]const diff.Change {
        const db = l.repo.objectDatabase();
        const inputs: diff.TreeInputs = .{ .old = sides.old, .new = sides.new };
        const named = try scratch.alloc([]const u8, followed.len);
        for (followed, named) |f, *name| name.* = try scratch.print(":(literal){s}", .{f.path});
        const paths = try pathspec.parse(scratch, named);
        const limited = try diff.tree(scratch, io, db, inputs, .{ .paths = &paths });
        const renames = l.options.renames orelse return limited.items;
        const created = for (limited.items) |c| {
            if (c.old == null) break true;
        } else false;
        if (!created or sides.old == null) return limited.items;
        const whole = try diff.tree(scratch, io, db, inputs, .{});
        var kept: std.ArrayList(diff.Change) = .empty;
        for (whole.items) |c| {
            const wanted = if (c.new) |new| for (followed) |f| {
                if (std.mem.eql(u8, f.path, new.path)) break true;
            } else false else true;
            if (wanted) try kept.append(scratch, c);
        }
        try diff.findRenames(scratch, io, .{ .db = db }, &kept, renames);
        return kept.items;
    }
};

fn byPath(_: void, a: Followed, b: Followed) bool {
    return std.mem.order(u8, a.path, b.path) == .lt;
}

/// What git compares of a file: its bytes as they are stored, or the line a
/// gitlink is shown as.
fn textOf(arena: Allocator, io: Io, db: *odb_mod.Odb, entry: diff.Entry) Self.Error![]const u8 {
    if (entry.mode == .gitlink) {
        var buf: [labels.gitlink_text_max]u8 = undefined;
        return arena.dupe(u8, labels.gitlinkText(&buf, entry.oid));
    }
    const read = try db.read(io, entry.oid);
    defer db.allocator().free(read.bytes);
    return arena.dupe(u8, read.bytes);
}

/// Follow `more` too, one entry a path.
fn add(arena: Allocator, files: *std.ArrayList(Followed), more: Followed) Allocator.Error!void {
    const known = for (files.items) |*f| {
        if (std.mem.eql(u8, f.path, more.path)) break f;
    } else return files.append(arena, more);
    var one = known.spans;
    var two = more.spans;
    var out: std.ArrayList(Span) = .empty;
    while (one.len != 0 or two.len != 0) {
        const from = if (two.len == 0 or (one.len != 0 and one[0].start <= two[0].start)) &one else &two;
        try join(arena, &out, from.*[0]);
        from.* = from.*[1..];
    }
    known.spans = out.items;
}

/// Append `span`, which begins no earlier than the last one, made one with it
/// where they touch.
fn join(arena: Allocator, spans: *std.ArrayList(Span), span: Span) Allocator.Error!void {
    if (span.start == span.end) return;
    if (spans.items.len != 0) {
        const last = &spans.items[spans.items.len - 1];
        if (span.start <= last.end) {
            last.end = @max(last.end, span.end);
            return;
        }
    }
    try spans.append(arena, span);
}

const Carried = struct { touched: bool, spans: []const Span };

/// The lines of the old file that `spans` of the new one come from: git's
/// `range_set_map_across_diff`. A change touches lines when it adds some of
/// them, or removes lines between two of them.
fn carried(arena: Allocator, changes: []const parallax.Change, spans: []const Span) Allocator.Error!Carried {
    var out: std.ArrayList(Span) = .empty;
    var touched = false;
    for (spans) |span| {
        // How far the old file's lines are from the new one's, there.
        var shift: i64 = 0;
        var start: ?u32 = null;
        var end: ?u32 = null;
        for (changes) |change| {
            const new_end = change.new_start + change.new_len;
            if (change.new_start >= span.end) break;
            if (new_end > span.start) {
                touched = true;
                if (start == null) start = if (change.new_start <= span.start) change.old_start else moved(span.start, shift);
                if (new_end >= span.end) end = change.old_start + change.old_len;
            }
            shift += @as(i64, change.old_len) - change.new_len;
        }
        try join(arena, &out, .{ .start = start orelse moved(span.start, shift), .end = end orelse moved(span.end, shift) });
    }
    return .{ .touched = touched, .spans = out.items };
}

/// The old file's number for a line no change made: it has one, so this is
/// neither negative nor past a `u32`.
fn moved(line: u32, shift: i64) u32 {
    return @intCast(line + shift);
}

/// `spans` counted from one, as `-L` counts.
fn rangesOf(arena: Allocator, spans: []const Span) Allocator.Error![]const line_range.LineRange {
    const out = try arena.alloc(line_range.LineRange, spans.len);
    for (spans, out) |span, *range| range.* = .{ .first = span.start + 1, .last = span.end };
    return out;
}

test "lines are carried back over the changes before them, and with all a change in them replaced" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // Two lines added at the top; lines 10 to 13 were 8 to 9; a line removed
    // before what is now line 20.
    const changes = [_]parallax.Change{
        .{ .old_start = 0, .old_len = 0, .new_start = 0, .new_len = 2 },
        .{ .old_start = 8, .old_len = 2, .new_start = 10, .new_len = 4 },
        .{ .old_start = 16, .old_len = 1, .new_start = 20, .new_len = 0 },
    };
    for ([_]struct { []const Span, bool, []const Span }{
        .{ &.{.{ .start = 0, .end = 2 }}, true, &.{} },
        .{ &.{.{ .start = 0, .end = 4 }}, true, &.{.{ .start = 0, .end = 2 }} },
        .{ &.{.{ .start = 2, .end = 10 }}, false, &.{.{ .start = 0, .end = 8 }} },
        .{ &.{.{ .start = 11, .end = 12 }}, true, &.{.{ .start = 8, .end = 10 }} },
        .{ &.{.{ .start = 5, .end = 11 }}, true, &.{.{ .start = 3, .end = 10 }} },
        .{ &.{.{ .start = 13, .end = 16 }}, true, &.{.{ .start = 8, .end = 12 }} },
        .{ &.{.{ .start = 14, .end = 20 }}, false, &.{.{ .start = 10, .end = 16 }} },
        .{ &.{.{ .start = 20, .end = 22 }}, false, &.{.{ .start = 17, .end = 19 }} },
        .{ &.{.{ .start = 19, .end = 21 }}, true, &.{.{ .start = 15, .end = 18 }} },
        .{ &.{ .{ .start = 9, .end = 11 }, .{ .start = 13, .end = 15 }, .{ .start = 30, .end = 31 } }, true, &.{ .{ .start = 7, .end = 11 }, .{ .start = 27, .end = 28 } } },
    }) |case| {
        const got = try carried(arena, &changes, case[0]);
        try expect.equal(case[1], got.touched);
        try std.testing.expectEqualSlices(Span, case[2], got.spans);
    }
}
