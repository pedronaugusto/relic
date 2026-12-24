//! What a move from one tree to another does to an index: git's
//! `twoway_merge`, the one rule of a checkout that switches, a fast-forward
//! and a reset that merges.

const std = @import("std");
const Allocator = std.mem.Allocator;
const hash = @import("../hash/hash.zig");
const object = @import("../object/object.zig");
const index_mod = @import("../index/index.zig");
const Oid = hash.Oid;
const Index = index_mod.Index;

/// One flattened tree entry: a path's mode and object.
pub const TreeEntry = struct {
    mode: object.Mode,
    oid: Oid,

    /// One mode and one object.
    pub fn eql(a: TreeEntry, b: TreeEntry) bool {
        return a.mode == b.mode and a.oid.eql(b.oid);
    }
};

/// A path two trees differ at, with what each has there.
pub const Change = struct { path: []const u8, old: ?TreeEntry, new: ?TreeEntry };

/// What a move from one tree to another does to an index.
pub const Move = struct {
    /// Each path that changes, with what the new tree has there, or `null`.
    updates: std.array_hash_map.String(?TreeEntry) = .empty,
    /// The paths in the move's way: staged as neither tree has them, or
    /// where the new tree needs a directory, or below one of its files.
    /// With any there the move is not made.
    staged: std.array_hash_map.String(void) = .empty,

    /// The entry at `path` has no room: it is in the way unless it goes.
    fn leave(m: *Move, arena: Allocator, path: []const u8) Allocator.Error!void {
        if (m.updates.get(path)) |want| if (want == null) return;
        try m.staged.put(arena, try arena.dupe(u8, path), {});
    }
};

/// git's `twoway_merge` over `changes`, each path two trees differ at: one
/// the index has as the old tree does moves, and one it has as the new tree
/// does is left. What is staged where the new tree has no room for it is in
/// the way too: git drops that without a word.
pub fn move(arena: Allocator, index: *const Index, changes: []const Change) Allocator.Error!Move {
    var made: Move = .{};
    for (changes) |change| {
        const current = index.find(change.path);
        if (isTreeEntry(current, change.new)) continue;
        if (isTreeEntry(current, change.old)) {
            try made.updates.put(arena, change.path, change.new);
        } else try made.staged.put(arena, change.path, {});
    }
    for (made.updates.keys(), made.updates.values()) |path, want| {
        if (want == null) continue;
        var at: usize = 0;
        while (std.mem.findScalarPos(u8, path, at, '/')) |slash| : (at = slash + 1) {
            if (index.find(path[0..slash])) |entry| try made.leave(arena, entry.path);
        }
        for (index.under(path)) |entry| try made.leave(arena, entry.path);
    }
    return made;
}

/// git's `same`: both absent, or both there with one mode and object.
fn isTreeEntry(current: ?*const index_mod.Entry, tree: ?TreeEntry) bool {
    const c = current orelse return tree == null;
    const t = tree orelse return false;
    return c.mode == t.mode and c.oid.eql(t.oid);
}
