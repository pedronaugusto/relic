//! Private read seam for pack reception. The object database owns writes;
//! the receiver asks only for existing objects and collision policy.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const hash = @import("../hash/hash.zig");
const object = @import("../object/object.zig");
const policy = @import("policy.zig");

pub const Read = struct { type: object.Type, bytes: []u8 };

/// What reads the database's objects for a pack being received: a node its
/// owner embeds, found again from the node by `@fieldParentPtr`.
/// `odb.Odb` embeds one.
pub const Source = struct {
    vtable: *const VTable,

    pub const VTable = struct {
        read: *const fn (source: *Source, io: Io, oid: hash.Oid) policy.Error!Read,
        header: *const fn (source: *Source, io: Io, oid: hash.Oid) policy.Error!object.Header,
        exists: *const fn (source: *Source, io: Io, oid: hash.Oid) policy.Error!bool,
        /// See `Database.bring`.
        bring: *const fn (source: *Source, io: Io, oids: []const hash.Oid) policy.Error!void,
        /// See `Database.same`.
        same: *const fn (source: *Source, io: Io, oid: hash.Oid, ours: *Io.Reader, size: u64) policy.Error!bool,
        /// Whether the object is there without a loose file: in a pack, or
        /// the empty tree, which every database has.
        in_pack: *const fn (source: *Source, oid: hash.Oid) policy.Error!bool,
        /// Which fan-out directories the object directories hold, by the
        /// byte that names each.
        loose_fans: *const fn (source: *Source, io: Io) policy.Error!Fans,
        /// Put in `names`, which allocates with `gpa`, the loose objects
        /// whose names begin with `fan`.
        loose_names: *const fn (source: *Source, io: Io, gpa: Allocator, fan: u8, names: *hash.Oid.Set) policy.Error!void,
    };
};

/// Fan-out directories, by the byte that names each.
pub const Fans = std.bit_set.Static(256);

/// Which names the database holds, asked of every object of a pack: as
/// git's index-pack asks (`OBJECT_INFO_QUICK`), the packs first, then a
/// listing of the loose objects, each fan-out directory listed once, when a
/// name beginning with it is asked for. An object written loose since its
/// directory was listed is not held.
pub const Held = struct {
    names: hash.Oid.Set = .empty,
    /// The directories there are and not yet in `names`; `null` before the
    /// first name no pack holds.
    unlisted: ?Fans = null,

    pub fn deinit(h: *Held, gpa: Allocator) void {
        h.names.deinit(gpa);
        h.* = undefined;
    }

    /// Whether `db` holds `oid`; `gpa` is the same at every call and at
    /// `deinit`.
    pub fn holds(h: *Held, db: Database, io: Io, gpa: Allocator, oid: hash.Oid) policy.Error!bool {
        const vtable = db.source.vtable;
        if (try vtable.in_pack(db.source, oid)) return true;
        if (h.unlisted == null) h.unlisted = try vtable.loose_fans(db.source, io);
        const fan = oid.raw()[0];
        if (h.unlisted.?.isSet(fan)) {
            try vtable.loose_names(db.source, io, gpa, fan, &h.names);
            h.unlisted.?.unset(fan);
        }
        return h.names.contains(oid);
    }
};

pub const Database = struct {
    source: *Source,
    gpa: Allocator,
    kind: hash.Kind,
    detect_collisions: bool,
    /// `core.bigFileThreshold`: a blob past it is named as it is inflated,
    /// never held.
    big_file_bytes: u64,

    pub fn from(db: anytype) Database {
        return .{
            .source = &db.reception,
            .gpa = db.allocator(),
            .kind = db.objectFormat(),
            .detect_collisions = db.settings().detect_sha1_collisions,
            .big_file_bytes = db.settings().packing.big_file_bytes,
        };
    }

    pub fn objectFormat(db: Database) hash.Kind {
        return db.kind;
    }

    pub fn allocator(db: Database) Allocator {
        return db.gpa;
    }

    pub fn read(db: Database, io: Io, oid: hash.Oid) policy.Error!Read {
        return db.source.vtable.read(db.source, io, oid);
    }

    pub fn readHeader(db: Database, io: Io, oid: hash.Oid) policy.Error!object.Header {
        return db.source.vtable.header(db.source, io, oid);
    }

    pub fn exists(db: Database, io: Io, oid: hash.Oid) policy.Error!bool {
        return db.source.vtable.exists(db.source, io, oid);
    }

    /// Look for `oids`, which `exists` did not find, where a read of them
    /// would: in packs written since the last scan, and then, in one
    /// request for them all, at a promisor remote. What is still missing
    /// after it is nowhere, and `exists` says so.
    pub fn bring(db: Database, io: Io, oids: []const hash.Oid) policy.Error!void {
        return db.source.vtable.bring(db.source, io, oids);
    }

    /// Whether the object named `oid` is exactly the `size` bytes `ours`
    /// gives, both read as they come and neither held: an object past
    /// `big_file_bytes`. A failure of `ours` is `error.ReadFailed`, for the
    /// caller to name from its own reader.
    pub fn same(db: Database, io: Io, oid: hash.Oid, ours: *Io.Reader, size: u64) policy.Error!bool {
        return db.source.vtable.same(db.source, io, oid, ours, size);
    }
};

/// All errors reported by this namespace.
pub const Error = policy.Error;
