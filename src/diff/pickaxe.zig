//! Which changes of a diff are kept: git's pickaxe -- `-S`, `-G` and
//! `--find-object`, `diffcore-pickaxe.c` -- and `--diff-filter`.
//!
//! Each takes the `Changes` a comparison found and leaves in it what git
//! would show, in the same order. git looks for renames first and filters by
//! status last, so a comparison is made with the renames it is to have, then
//! searched, then filtered. A log shows a commit whose changes are not all
//! gone; one with nothing left it passes by, as `git log -S` does.
//!
//! `-S` counts how often its text is in each side and keeps a change that
//! moves the count, so a line that only moved in its file is not one, and
//! neither is a file renamed whole. `-G` keeps a change with an added or a
//! removed line its expression matches.

const ErrorNamespace = @This();

const std = @import("std");
const parallax = @import("parallax");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const diff_mod = @import("diff.zig");
const driver_mod = @import("driver.zig");
const textconv_mod = @import("textconv.zig");
const ere = @import("../text.zig").ere;
const hash = @import("../hash/hash.zig");
const odb_mod = @import("../odb/odb.zig");

const Changes = diff_mod.Changes;
const Oid = hash.Oid;
const Status = diff_mod.Status;

/// Errors from making a search and from searching.
pub const Error = error{
    /// `-S` or `-G` with nothing to look for, which git refuses.
    EmptyNeedle,
} || ere.Error || diff_mod.UnifiedError;

/// What a change is searched for. git takes one of them.
pub const Needle = union(enum) {
    /// `-S<text>`: the text is in one side more often than in the other.
    count: []const u8,
    /// `-S<expression> --pickaxe-regex`: the same of an extended
    /// expression's matches, which may span lines.
    count_matches: []const u8,
    /// `-G<expression>`: an added or a removed line matches the extended
    /// expression. A file that is binary has none, unless `Options.text`.
    lines: []const u8,
    /// `--find-object=<oid>`, each given: either side is one of them. A
    /// directory is found where the comparison lists directories
    /// (`TreeOptions.trees`), as git's does under this.
    objects: []const Oid,
};

/// How the search goes.
pub const Options = struct {
    /// `-i`. ASCII letters fold.
    ignore_case: bool = false,
    /// `--pickaxe-all`: one change found keeps every change of the diff.
    all: bool = false,
    /// `--text`: `-G` looks into binary files too.
    text: bool = false,
};

/// Where the sides of a change are read.
pub const Sources = struct {
    db: *odb_mod.Odb,
    /// Which driver a file takes, which says whether it is binary and what
    /// converts it.
    drivers: driver_mod.Drivers = .{},
    /// The text a driver's `textconv` makes of a file is what is searched,
    /// as git's log and diff search it. `null` searches the bytes.
    textconv: ?*const textconv_mod.Textconv = null,
    /// The bytes of the blobs `db` does not hold, the working tree's.
    contents: ?*const std.AutoHashMapUnmanaged(Oid, []const u8) = null,
};

/// A search, ready for any number of diffs.
pub const Pickaxe = struct {
    pub const Error = ErrorNamespace.Error;

    needle: Needle,
    options: Options,
    /// The expression of `count_matches` and `lines`.
    regex: ?ere.Regex,

    /// The needle stays the caller's, and outlives the search.
    pub fn init(gpa: Allocator, needle: Needle, options: Options) ErrorNamespace.Error!Pickaxe {
        const expression: ?[]const u8 = switch (needle) {
            .count => |text| if (text.len == 0) return error.EmptyNeedle else null,
            .count_matches, .lines => |text| if (text.len == 0) return error.EmptyNeedle else text,
            .objects => null,
        };
        return .{
            .needle = needle,
            .options = options,
            .regex = if (expression) |text| try .compile(gpa, text, .{ .syntax = .extended, .icase = options.ignore_case, .newline = true }) else null,
        };
    }

    pub fn deinit(p: *Pickaxe) void {
        if (p.regex) |*regex| regex.deinit();
        p.* = undefined;
    }

    /// Leave in `changes` the ones the search finds.
    pub fn apply(p: *const Pickaxe, gpa: Allocator, io: Io, sources: Sources, changes: *Changes) ErrorNamespace.Error!void {
        var differ: parallax.Differ = .init(gpa);
        defer differ.deinit();
        // Written once every change is searched, so that one that fails
        // leaves the diff as it was.
        const found = try gpa.alloc(bool, changes.items.len);
        defer gpa.free(found);
        for (changes.items, found) |change, *is| {
            is.* = try p.finds(gpa, io, sources, &differ, change);
            if (is.* and p.options.all) return;
        }
        var kept: usize = 0;
        for (changes.items, found) |change, is| {
            if (!is) continue;
            changes.items[kept] = change;
            kept += 1;
        }
        changes.items = changes.items[0..kept];
    }

    /// git's `pickaxe_match`.
    fn finds(p: *const Pickaxe, gpa: Allocator, io: Io, sources: Sources, differ: *parallax.Differ, change: diff_mod.Change) ErrorNamespace.Error!bool {
        const sides = [_]?diff_mod.Entry{ change.old, change.new };
        if (p.needle == .objects) {
            for (sides) |side| if (side) |entry| {
                for (p.needle.objects) |oid| if (oid.eql(entry.oid)) return true;
            };
            return false;
        }
        if (change.isDirectory() or (change.old == null and change.new == null)) return false;
        // One object at both ends has as many of anything in each, and no
        // line changed, unless two drivers make two texts of it.
        if (sources.textconv == null) if (change.old) |old| if (change.new) |new| {
            if (old.oid.eql(new.oid)) return false;
        };

        var given: [2]?[]const u8 = .{ null, null };
        if (sources.contents) |contents| for (sides, &given) |side, *bytes| {
            if (side) |entry| bytes.* = contents.get(entry.oid);
        };
        var pair: diff_mod.FilePair = undefined;
        try pair.init(gpa, io, .{ .db = sources.db, .drivers = sources.drivers, .textconv = sources.textconv, .given = given }, .{ .old = change.old, .new = change.new });
        defer pair.deinit();
        switch (p.needle) {
            .objects => unreachable, // answered above
            .count => |text| {
                const before = p.countText(text, pair.texts[0], null);
                return before != p.countText(text, pair.texts[1], before + 1);
            },
            .count_matches => {
                const before = try p.countMatches(gpa, pair.texts[0], null);
                return before != try p.countMatches(gpa, pair.texts[1], before + 1);
            },
            .lines => {
                if (pair.binary and !p.options.text) return false;
                return p.changedLineMatches(gpa, io, differ, .{ .old = pair.texts[0], .new = pair.texts[1] });
            },
        }
    }

    /// How often `needle` is in `text`, no occurrence over another, counted
    /// no further than `limit`: past the other side's count, more change
    /// nothing.
    fn countText(p: *const Pickaxe, needle: []const u8, text: []const u8, limit: ?usize) usize {
        var count: usize = 0;
        var at: usize = 0;
        while (count != limit) {
            const start = (if (p.options.ignore_case) std.ascii.findIgnoreCasePos(text, at, needle) else std.mem.findPos(u8, text, at, needle)) orelse break;
            count += 1;
            at = start + needle.len;
        }
        return count;
    }

    /// git's `contains` with an expression: the search goes on where a
    /// match ended, which is no line's start to it, and one byte on from a
    /// match of nothing.
    fn countMatches(p: *const Pickaxe, gpa: Allocator, text: []const u8, limit: ?usize) ere.Regex.FindError!usize {
        const regex = &p.regex.?;
        var vm: ere.Vm = try .init(gpa, regex.program.len);
        defer vm.deinit(gpa);
        var count: usize = 0;
        var at: usize = 0;
        while (at < text.len and count != limit) {
            const m = try regex.findWith(&vm, text[at..], at != 0) orelse break;
            count += 1;
            at += m.end;
            if (m.start == m.end) at += 1;
        }
        return count;
    }

    /// Whether a line one side alone has matches, its ending with it, as
    /// git hands it to the expression.
    fn changedLineMatches(p: *const Pickaxe, gpa: Allocator, io: Io, differ: *parallax.Differ, texts: diff_mod.Texts) ErrorNamespace.Error!bool {
        const regex = &p.regex.?;
        var vm: ere.Vm = try .init(gpa, regex.program.len);
        defer vm.deinit(gpa);
        const options: diff_mod.Options = .{ .indent_heuristic = false };
        const found = try differ.lines(texts.old, texts.new, options.lines(io));
        for (found.changes) |change| {
            for (change.old_start..change.old_start + change.old_len) |i| {
                if (try regex.findWith(&vm, found.old.get(@intCast(i)), false) != null) return true;
            }
            for (change.new_start..change.new_start + change.new_len) |i| {
                if (try regex.findWith(&vm, found.new.get(@intCast(i)), false) != null) return true;
            }
        }
        return false;
    }
};

/// `--diff-filter`: the changes kept by what happened to the path.
pub const StatusFilter = struct {
    pub const Error = ErrorNamespace.Error;

    /// The statuses kept.
    statuses: std.EnumSet(Status) = .full,
    /// `*`: one change of these statuses keeps every change of the diff.
    all_or_none: bool = false,

    /// git's letters: `A`, `C`, `D`, `M`, `R`, `T` and `U` as
    /// `Change.letter` has them, `X`, and `B` for a pairing git's `-B`
    /// broke, which relic makes none of. A small letter leaves its status
    /// out; small letters alone keep every other. No letters keep every
    /// change.
    pub fn parse(text: []const u8) error{UnknownStatus}!StatusFilter {
        var kept: std.EnumSet(Status) = .empty;
        var left_out: std.EnumSet(Status) = .empty;
        var all_or_none = false;
        // Whether a capital letter, or the star, says what is kept.
        var named = false;
        for (text) |c| {
            if (c == '*') {
                all_or_none = true;
                named = true;
                continue;
            }
            const into = if (std.ascii.isUpper(c)) &kept else &left_out;
            if (std.ascii.isUpper(c)) named = true;
            switch (std.ascii.toUpper(c)) {
                'A' => into.insert(.added),
                'C' => into.insert(.copied),
                'D' => into.insert(.deleted),
                'M' => into.insert(.modified),
                'R' => into.insert(.renamed),
                'T' => into.insert(.type_changed),
                'U' => into.insert(.unmerged),
                'B', 'X' => {},
                else => return error.UnknownStatus,
            }
        }
        if (!named) kept = .full;
        return .{ .statuses = kept.differenceWith(left_out), .all_or_none = all_or_none };
    }

    /// Leave in `changes` the ones the filter keeps.
    pub fn apply(f: StatusFilter, changes: *Changes) void {
        var kept: usize = 0;
        for (changes.items) |change| {
            if (!f.statuses.contains(change.status)) continue;
            if (f.all_or_none) return;
            changes.items[kept] = change;
            kept += 1;
        }
        changes.items = changes.items[0..kept];
    }
};

const testing = std.testing;

test "the letters of a status filter are git's" {
    const Case = struct { text: []const u8, kept: []const Status, all_or_none: bool = false };
    const every = std.enums.values(Status);
    for ([_]Case{
        .{ .text = "", .kept = every },
        .{ .text = "AD", .kept = &.{ .added, .deleted } },
        .{ .text = "ad", .kept = &.{ .modified, .type_changed, .renamed, .copied, .unmerged } },
        .{ .text = "Ma", .kept = &.{.modified} },
        .{ .text = "mD", .kept = &.{.deleted} },
        .{ .text = "MMm", .kept = &.{} },
        .{ .text = "B", .kept = &.{} },
        .{ .text = "x", .kept = every },
        .{ .text = "R*", .kept = &.{.renamed}, .all_or_none = true },
        .{ .text = "*", .kept = &.{}, .all_or_none = true },
    }) |case| {
        const filter = try StatusFilter.parse(case.text);
        try testing.expect(filter.statuses.eql(.initMany(case.kept)));
        try testing.expectEqual(case.all_or_none, filter.all_or_none);
    }
    try testing.expectError(error.UnknownStatus, StatusFilter.parse("AQ"));
}
