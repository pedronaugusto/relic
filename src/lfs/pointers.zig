//! The pointers a repository's history holds: what a blob points at, and
//! the objects the trees and the commits shown point at.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const core = @import("relic_core");
const hash = core.hash;
const object_mod = core.object;
const object_walk = core.walk.object.walk;
const odb_mod = core.odb;
const repo_mod = core.repo;
const lfs = @import("lfs.zig");
const Object = @import("transfer.zig").Object;

const Oid = hash.Oid;
const Repository = repo_mod.Repository;

/// Errors from reading the pointers.
pub const Error = object_walk.Error || repo_mod.Error || odb_mod.Odb.PeelError || error{
    /// A tree nests deeper than `core.maxTreeDepth`.
    TreeTooDeep,
};

/// An LFS object, as a pointer names it.
pub const Named = struct {
    /// The SHA-256 of the content, in lower-case hexadecimal.
    oid: [64]u8,
    size: u64,
};

/// The object the blob `oid` points at, or `null` where the blob is content
/// of its own. The empty blob is an empty file and points at nothing.
pub fn readBlob(io: Io, db: *odb_mod.Odb, oid: Oid) Error!?Named {
    if (!maybePointer(try db.readHeader(io, oid))) return null;
    const read = try db.read(io, oid);
    defer db.allocator().free(read.bytes);
    const pointer = lfs.Pointer.recognize(read.bytes) orelse return null;
    if (pointer.size == 0) return null;
    return .{ .oid = pointer.oid, .size = pointer.size };
}

/// git-lfs's scanners look at a blob only when it is short enough to be a
/// pointer.
fn maybePointer(header: object_mod.Header) bool {
    return header.size != 0 and header.size < lfs.pointer_size_cutoff;
}

/// The LFS objects the trees and blobs shown to it point at, each once,
/// under the first path fetched that it was found at. A path is judged
/// before its blob is looked at: an object at several paths is found when
/// any of them is fetched, as git-lfs filters the entries of a tree and not
/// the objects they come to.
pub const Pointers = struct {
    arena: Allocator,
    io: Io,
    repo: *Repository,
    /// What says which paths are fetched; `null` fetches every one.
    paths: ?*const lfs.Settings,
    found: std.ArrayList(Object) = .empty,
    /// The LFS objects in `found`, by name.
    listed: std.StringHashMapUnmanaged(void) = .empty,
    /// The blobs looked at, and the trees gone through: what is under a
    /// tree depends on where it is when paths are judged, so each is kept
    /// with its path then.
    blobs: Oid.Set = .empty,
    trees: std.StringHashMapUnmanaged(void) = .empty,
    /// Where `addTree` is, and the key it looks a tree up by.
    path: std.ArrayList(u8) = .empty,
    key: std.ArrayList(u8) = .empty,

    fn fetched(p: *const Pointers, path: []const u8) bool {
        return if (p.paths) |settings| settings.fetchAllowed(path) else true;
    }

    /// The object the blob `oid` points at, when `path` is fetched and the
    /// blob is a pointer.
    pub fn addBlob(p: *Pointers, oid: Oid, path: []const u8) Error!void {
        if (!p.fetched(path)) return;
        const looked = try p.blobs.getOrPut(p.arena, oid);
        if (looked.found_existing) return;
        const pointer = (try readBlob(p.io, p.repo.objectDatabase(), oid)) orelse return;
        const gop = try p.listed.getOrPut(p.arena, try p.arena.dupe(u8, &pointer.oid));
        if (gop.found_existing) return;
        try p.found.append(p.arena, .{ .oid = pointer.oid, .size = pointer.size, .name = try p.arena.dupe(u8, path) });
    }

    /// The objects under `tree`, which is at `path`; with `only`, those of
    /// its blobs alone.
    pub fn addTree(p: *Pointers, tree: Oid, only: ?*const Oid.Set, depth: u32) Error!void {
        if (depth > p.repo.objectDatabase().maxTreeDepth()) return error.TreeTooDeep;
        p.key.clearRetainingCapacity();
        try p.key.appendSlice(p.arena, tree.raw());
        if (p.paths != null) try p.key.appendSlice(p.arena, p.path.items);
        if (p.trees.contains(p.key.items)) return;
        try p.trees.put(p.arena, try p.arena.dupe(u8, p.key.items), {});
        const db = p.repo.objectDatabase();
        const read = try db.read(p.io, tree);
        defer db.allocator().free(read.bytes);
        const top = p.path.items.len;
        defer p.path.shrinkRetainingCapacity(top);
        var entries = object_mod.Tree.parse(p.repo.objectFormat(), read.bytes).iterate();
        while (try entries.next()) |entry| {
            p.path.shrinkRetainingCapacity(top);
            if (top != 0) try p.path.append(p.arena, '/');
            try p.path.appendSlice(p.arena, entry.name);
            switch (entry.mode) {
                .tree => try p.addTree(entry.oid, only, depth + 1),
                .file, .exec => {
                    if (only) |wanted| if (!wanted.contains(entry.oid)) continue;
                    try p.addBlob(entry.oid, p.path.items);
                },
                else => {},
            }
        }
    }

    /// The objects reachable from `tips` and not from `exclude`, as git-lfs
    /// has them of `rev-list --objects`.
    pub fn addHistory(p: *Pointers, tips: []const Oid, exclude: []const Oid) Error!void {
        const db = p.repo.objectDatabase();
        // A bitmap answers with no paths, and it is the paths that say what
        // is fetched and what the objects are called.
        var collected = try object_walk.missing(p.arena, p.io, db, tips, .{ .exclude = exclude, .use_bitmaps = false, .whole_edges = true });
        defer collected.deinit();
        // The walk names each object once, by one path it is at. A blob
        // that path does not fetch may be at one that is.
        var elsewhere: Oid.Set = .empty;
        for (collected.entries) |e| {
            if (e.hint.len == 0) continue;
            const header = try db.readHeader(p.io, e.oid);
            if (header.type != .blob or !maybePointer(header)) continue;
            if (p.fetched(e.hint)) try p.addBlob(e.oid, e.hint) else try elsewhere.put(p.arena, e.oid, {});
        }
        if (elsewhere.count() == 0) return;
        for (collected.entries) |e| {
            if (e.hint.len != 0) continue;
            const tree = switch ((try db.readHeader(p.io, e.oid)).type) {
                .commit => (try db.peelTo(p.io, e.oid, .tree)) orelse continue,
                // A commit's, gone through once, or one of `tips` itself.
                .tree => e.oid,
                else => continue,
            };
            try p.addTree(tree, &elsewhere, 0);
        }
    }
};
