//! Commits read once per repository handle: each one's tree and parents,
//! kept after the first read, as git keeps a parsed commit in its object
//! store. `main~40` then costs forty lookups and not forty inflates, and
//! a second expression walking the same commits reads none of them.
//!
//! An object never changes once written, so what is here goes stale only
//! where a replace ref answers for a commit: the cache starts over when the
//! database takes other replacements than it did, or none. What it answers
//! is the commit object as the database reads it: grafts and the shallow
//! boundary are for the walks to apply.
//! It holds at most `capacity` commits and starts over when full, so a
//! handle kept for days holds a bounded amount however much it walks.

const ErrorNamespace = @This();
const Self = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const aegis = @import("aegis");

const hash = @import("../hash/hash.zig");
const object = @import("../object/object.zig");
const odb_mod = @import("../odb/odb.zig");

const Oid = hash.Oid;

/// A commit's tree and parents.
pub const Info = struct {
    tree: Oid,
    /// In the object's order; the caller's, from the allocator it gave.
    parents: []const Oid,
};

/// Errors from reading a commit through the cache.
pub const Error = odb_mod.Error || object.ParseError || error{
    /// The object is not a commit.
    UnexpectedObjectType,
};

pub const Cache = struct {
    pub const Error = ErrorNamespace.Error;

    held: aegis.BlockingGuarded(Held) = .init(.{}),

    /// How many commits are held before the cache starts over: a few
    /// hundred kilobytes to a megabyte.
    pub const capacity = 1 << 13;

    const Entry = struct { tree: Oid, parents: []const Oid };

    /// What the lock guards.
    const Held = struct {
        arena: std.heap.ArenaAllocator.State = .{},
        map: std.AutoHashMapUnmanaged([hash.max_raw_len]u8, Entry) = .empty,
        /// The replacements the commits were read under
        /// (`Odb.replacementListing`).
        replacements: u64 = 0,

        fn startOver(h: *Held, gpa: Allocator) void {
            h.map.clearRetainingCapacity();
            var arena = h.arena.promote(gpa);
            _ = arena.reset(.retain_capacity);
            h.arena = arena.state;
        }
    };

    pub fn deinit(c: *Cache, gpa: Allocator) void {
        const h = c.held.teardown();
        h.map.deinit(gpa);
        var arena = h.arena.promote(gpa);
        arena.deinit();
        c.* = undefined;
    }

    /// `oid`'s tree and parents, the parents copied with `out`. With no
    /// `out` the parents come back empty, for a caller that wants the tree.
    pub const GetOptions = struct { out: ?Allocator = null };

    pub fn get(c: *Cache, gpa: Allocator, io: Io, db: *odb_mod.Odb, oid: Oid, options: GetOptions) Self.Error!Info {
        var guard = c.held.acquireUncancelable(io);
        defer guard.deinit(io);
        const h = guard.value();
        const replacements = try db.replacementListing(io);
        if (h.replacements != replacements) {
            h.startOver(gpa);
            h.replacements = replacements;
        }
        const entry = h.map.get(oid.bytes) orelse try load(h, gpa, io, db, oid);
        return .{
            .tree = entry.tree,
            .parents = if (options.out) |a| try a.dupe(Oid, entry.parents) else &.{},
        };
    }

    fn load(h: *Held, gpa: Allocator, io: Io, db: *odb_mod.Odb, oid: Oid) ErrorNamespace.Error!Entry {
        const found = try db.read(io, oid);
        defer db.allocator().free(found.bytes);
        if (found.type != .commit) return error.UnexpectedObjectType;
        var commit = try object.Commit.parse(gpa, db.objectFormat(), found.bytes);
        defer commit.deinit();
        if (h.map.count() >= capacity) h.startOver(gpa);
        var arena = h.arena.promote(gpa);
        defer h.arena = arena.state;
        const entry: Entry = .{ .tree = commit.tree, .parents = try arena.allocator().dupe(Oid, commit.parents) };
        try h.map.put(gpa, oid.bytes, entry);
        return entry;
    }
};
