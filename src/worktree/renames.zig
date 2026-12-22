//! `git status`'s renames: the staged changes, HEAD against the index, and
//! the working tree's, the index against the files, each put through diff's
//! rename detection (`diff.findRenames`, the one engine) as git's
//! `wt_status_collect_changes_index` and `wt_status_collect_changes_worktree`
//! put them, and what `status.renames` and `status.renameLimit` ask for.
//!
//! Status itself is the checkout layer's, below diff; the pass is here,
//! above both. In the working tree a deletion pairs with a file the index
//! holds as an intent to add, whose bytes the status kept
//! (`StatusOptions.added_content`) and the engine reads from memory.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const checkout = @import("../checkout/checkout.zig");
const diff = @import("../diff/diff.zig");
const config_mod = @import("../config/config.zig");
const hash = @import("../hash/hash.zig");
const index_mod = @import("../index/index.zig");
const object = @import("../object/object.zig");
const odb_mod = @import("../odb/odb.zig");

/// Errors from `find`.
pub const Error = diff.Error || checkout.Error;

/// What `find` reads besides the status: the index and object
/// database it was made from, and the tree it compared the index with,
/// `null` for none (an unborn branch).
pub const Inputs = struct { index: *const index_mod.Index, db: *odb_mod.Odb, head_tree: ?hash.Oid };

/// Which of a status entry's two changes a pass pairs.
const Side = enum { staged, unstaged };

/// Pair `status`'s deletions with its additions, and with copies its
/// modifications as sources too, as git's status pairs them, the staged
/// side and the working tree's each on its own: a rename's destination
/// becomes `renamed` with its `source` and `score`, its source's deletion
/// goes (and the entry with it when nothing else is said of the path), a
/// copy's destination becomes `copied`. A conflicted path takes no part. In
/// the working tree the additions are the files the index holds as an
/// intent to add; a status made without `StatusOptions.added_content` has
/// not kept their bytes, and its working tree's side is not paired. Of
/// HEAD's trees only those above a staged change are read.
/// `options.drivers` are the ones the files take, as a diff's are.
pub fn find(io: Io, status: *checkout.Status, inputs: Inputs, options: diff.RenameOptions) Error!void {
    var arena_state = status.arena.promote(status.gpa);
    defer status.arena = arena_state.state;
    const arena = arena_state.allocator();
    var scratch: std.heap.ArenaAllocator = .init(status.gpa);
    defer scratch.deinit();
    // git collects the working tree's changes first; the two sides share no
    // pair, so the order decides nothing.
    try pass(arena, scratch.allocator(), io, status, inputs, options, .unstaged);
    try pass(arena, scratch.allocator(), io, status, inputs, options, .staged);
}

fn changeOf(e: *const checkout.StatusEntry, side: Side) checkout.Change {
    return switch (side) {
        .staged => e.staged,
        .unstaged => e.unstaged,
    };
}

/// One side's pairing. What the status keeps is `arena`'s, the rest
/// `scratch`'s.
fn pass(arena: Allocator, scratch: Allocator, io: Io, status: *checkout.Status, inputs: Inputs, options: diff.RenameOptions, side: Side) Error!void {
    var deleted: usize = 0;
    var added: usize = 0;
    for (status.entries) |*e| {
        if (e.conflicted) continue;
        switch (changeOf(e, side)) {
            .deleted => deleted += 1,
            .added => if (side == .staged or e.added != null) {
                added += 1;
            },
            else => {},
        }
    }
    if (added == 0 or (deleted == 0 and !options.detect_copies)) return;

    var head: HeadEntries = .{ .arena = scratch, .io = io, .db = inputs.db };
    if (side == .staged) if (inputs.head_tree) |tree| {
        for (status.entries) |*e| {
            if (e.conflicted) continue;
            switch (e.staged) {
                .deleted => try head.want(e.path),
                .modified, .type_changed => if (options.detect_copies) try head.want(e.path),
                else => {},
            }
        }
        try head.read(tree, "", 0);
    };
    var contents: std.AutoHashMapUnmanaged(hash.Oid, []const u8) = .empty;
    var changes: std.ArrayList(diff.Change) = .empty;
    for (status.entries) |*e| {
        if (e.conflicted) continue;
        const status_of: diff.Status = switch (changeOf(e, side)) {
            .deleted => .deleted,
            .added => .added,
            .modified, .type_changed => if (options.detect_copies) .modified else continue,
            else => continue,
        };
        // Before: HEAD's file on the staged side, the index's in the
        // working tree. After: the index's file, or the working tree's.
        const indexed: ?diff.Entry = if (inputs.index.find(e.path)) |i| .{ .path = e.path, .mode = i.mode, .oid = i.oid } else null;
        const old: ?diff.Entry = if (status_of == .added) null else switch (side) {
            .staged => if (head.found.get(e.path)) |h| .{ .path = e.path, .mode = h.mode, .oid = h.oid } else continue,
            .unstaged => indexed orelse continue,
        };
        const new: ?diff.Entry = if (status_of == .deleted) null else switch (side) {
            .staged => indexed orelse continue,
            .unstaged => if (status_of == .modified) indexed.? else if (e.added) |file| blk: {
                try contents.put(scratch, file.oid, file.bytes);
                break :blk .{ .path = e.path, .mode = file.mode, .oid = file.oid };
            } else continue,
        };
        try changes.append(scratch, .{ .status = status_of, .old = old, .new = new });
    }
    try diff.findRenames(scratch, io, .{ .db = inputs.db, .contents = &contents }, &changes, options);

    var gone: std.StringHashMapUnmanaged(void) = .empty;
    var by_path: std.StringHashMapUnmanaged(usize) = .empty;
    for (status.entries, 0..) |e, i| try by_path.put(scratch, e.path, i);
    for (changes.items) |c| {
        if (c.status != .renamed and c.status != .copied) continue;
        const at = by_path.get(c.new.?.path) orelse continue;
        const entry = &status.entries[at];
        const found: checkout.Change = if (c.status == .renamed) .renamed else .copied;
        switch (side) {
            .staged => entry.staged = found,
            .unstaged => entry.unstaged = found,
        }
        entry.source = try arena.dupe(u8, c.old.?.path);
        entry.score = c.similarity;
        if (c.status == .renamed) try gone.put(scratch, c.old.?.path, {});
    }
    if (gone.count() == 0 and !options.detect_copies) return;
    var kept: std.ArrayList(checkout.StatusEntry) = .empty;
    for (status.entries) |e| {
        var entry = e;
        if (gone.contains(e.path) and changeOf(&e, side) == .deleted) {
            switch (side) {
                .staged => entry.staged = .unmodified,
                .unstaged => entry.unstaged = .unmodified,
            }
            if (entry.staged == .unmodified and entry.unstaged == .unmodified and entry.submodule == null) continue;
        }
        try kept.append(arena, entry);
    }
    status.entries = try kept.toOwnedSlice(arena);
}

/// HEAD's entries at the paths asked for, found by reading the trees above
/// them and no other.
const HeadEntries = struct {
    arena: Allocator,
    io: Io,
    db: *odb_mod.Odb,
    wanted: std.StringHashMapUnmanaged(void) = .empty,
    /// The directories above `wanted`.
    above: std.StringHashMapUnmanaged(void) = .empty,
    found: std.StringHashMapUnmanaged(checkout.TreeEntry) = .empty,

    /// Ask for `path`, which is kept.
    fn want(h: *HeadEntries, path: []const u8) Allocator.Error!void {
        try h.wanted.put(h.arena, path, {});
        var dir = path;
        while (std.Io.Dir.path.dirnamePosix(dir)) |parent| : (dir = parent) {
            if ((try h.above.getOrPut(h.arena, parent)).found_existing) break;
        }
    }

    /// Read the tree `oid` at `prefix`, empty at the root and ending in `/`
    /// below it.
    fn read(h: *HeadEntries, oid: hash.Oid, prefix: []const u8, depth: u32) Error!void {
        if (h.wanted.count() == 0) return;
        if (depth > object.max_tree_depth) return error.TreeTooDeep;
        const tree = try h.db.read(h.io, oid);
        defer h.db.allocator().free(tree.bytes);
        if (tree.type != .tree) return error.UnsupportedEntry;
        var path: std.ArrayList(u8) = .empty;
        defer path.deinit(h.arena);
        try path.appendSlice(h.arena, prefix);
        var it = object.Tree.parse(h.db.objectFormat(), tree.bytes).iterate();
        while (try it.next()) |entry| {
            path.shrinkRetainingCapacity(prefix.len);
            try path.appendSlice(h.arena, entry.name);
            if (entry.mode == .tree) {
                if (!h.above.contains(path.items)) continue;
                try path.append(h.arena, '/');
                try h.read(entry.oid, path.items, depth + 1);
            } else if (h.wanted.getKey(path.items)) |asked| {
                try h.found.put(h.arena, asked, .{ .mode = entry.mode, .oid = entry.oid });
            }
        }
    }
};

/// The renames git's status looks for, as its configuration reads:
/// `status.renames` (git's `git_config_rename`: a boolean, `copies`, a
/// bare name renames) and `status.renameLimit`, every value in order, over
/// `diff.renames` and `diff.renameLimit` (`diff.RenameSettings`), which
/// git's status reads too; on, with a limit of 1000, when none says.
/// `null` for none.
pub fn configured(config: *const config_mod.Config) diff.ConfigError!?diff.RenameOptions {
    var settings = try diff.RenameSettings.read(config);
    var it = config.iterate(&.{ "status.renames", "status.renamelimit" });
    while (it.next()) |entry| {
        if (std.ascii.eqlIgnoreCase(entry.name, "renames")) {
            settings.detection = try diff.parseRenameSetting(entry.value);
        } else settings.limit = try diff.parseRenameLimit(entry.value);
    }
    return settings.options();
}
