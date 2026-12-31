//! The object format, sources and storage machinery have one owner.
//! Package plumbing, reached by no public name.
const ErrorNamespace = @This();
const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const hash = @import("../hash/hash.zig");
const Kind = hash.Kind;
const Oid = hash.Oid;
const pack = @import("pack.zig");
const midx = @import("midx.zig");
const commit_graph = @import("commit_graph.zig");
const warp = @import("warp");
const odb = @import("policy.zig");
const reachability = @import("bitmap/reachability.zig");
const fs = @import("../fs/fs.zig");
const Held = @import("held.zig").Held;
pub const Error = odb.Error;
const Stats = odb.Stats;

/// The database's state, one allocation the `Odb` points at.
pub const Data = struct {
    gpa: Allocator,
    kind: Kind,
    options: odb.Options,
    /// Each allocated on its own: a source keeps its place while the list
    /// grows, and its directories their owners.
    sources: std.ArrayList(*Source) = .empty,
    cache: pack.Cache,
    /// The id the next pack opened is given: the delta-base cache's key
    /// for it, which no other pack ever has, however the packs move.
    next_pack_id: u32 = 0,
    generation: u32 = 0,
    bitmap_checked: bool = false,
    bitmap: ?reachability.Store = null,
    /// `Source.changes` of the writable source when `bitmap` was read.
    bitmap_at: u32 = 0,
    deflate_state: ?DeflateState = null,
    /// Where `core.fsync` asks for loose objects' names, the fan-out
    /// directories a loose object was written to or found in since the last
    /// `syncBatch`, and whether `objects` is owed a sync for their own names.
    unsynced_fanouts: std.bit_set.Static(256) = .empty,
    unsynced_objects_dir: bool = false,
    /// Whether this database made `objects/pack` and has not synced its name.
    unsynced_pack_dir: bool = false,
    loose_list: LooseList = .{},
    /// What is written while `Odb.holdWrites` holds it back; `null` while
    /// writes go to the disk.
    held: ?Held = null,
    /// The commit-graph read last, held until its files are others.
    commit_graph: ?commit_graph.Held = null,
    /// What reading its files came to.
    commit_graph_status: commit_graph.Status = .absent,
    /// `info/commit-graph`, the chain's list and the layer at fault, if
    /// one was, when they were read.
    commit_graph_seen: [3]Seen = @splat(.absent),
    /// How many damaged bases are being read from other copies, each for
    /// the one before.
    elsewhere_depth: u8 = 0,
};

/// An optional file as it was looked at last, one that could not be looked
/// at too: as long as a look gives the same, a file that could not be read
/// is not read again.
pub const Seen = union(enum) {
    absent,
    there: fs.Stat,
    unseen: fs.StatError,

    pub fn look(io: Io, dir: Io.Dir, path: []const u8) Io.Cancelable!Seen {
        const found = fs.validityAt(io, dir, path) catch |err| return switch (err) {
            error.Canceled => error.Canceled,
            else => |e| .{ .unseen = e },
        };
        return if (found) |stat| .{ .there = stat } else .absent;
    }
};

/// The loose objects in each fan-out directory that was listed, in every
/// source, as git keeps them to shorten names: until the packs are scanned
/// again, with those this database writes added.
pub const LooseList = struct {
    listed: std.bit_set.Static(256) = .empty,
    names: [256]std.ArrayList(Oid) = @splat(.empty),

    pub fn deinit(list: *LooseList, gpa: Allocator) void {
        for (&list.names) |*names| names.deinit(gpa);
        list.* = undefined;
    }

    /// The next look at the directory `fan` lists it.
    pub fn forget(list: *LooseList, fan: u8) void {
        list.listed.unset(fan);
        list.names[fan].clearRetainingCapacity();
    }

    pub fn forgetAll(list: *LooseList) void {
        var fans = list.listed.iterator(.{});
        while (fans.next()) |fan| list.names[fan].clearRetainingCapacity();
        list.listed = .empty;
    }

    /// `oid` was written: a directory already listed holds it too.
    pub fn add(list: *LooseList, gpa: Allocator, oid: Oid) void {
        const fan = oid.raw()[0];
        if (!list.listed.isSet(fan)) return;
        // With no memory to add it, the directory is listed again.
        list.names[fan].append(gpa, oid) catch list.forget(fan);
    }
};

pub fn create(gpa: Allocator, kind: Kind, options: odb.Options) Allocator.Error!*Data {
    const data = try gpa.create(Data);
    errdefer gpa.destroy(data);
    var cache = try pack.Cache.init(gpa, options.delta_cache_bytes.raw());
    errdefer cache.deinit();
    data.* = .{ .gpa = gpa, .kind = kind, .options = options, .cache = cache };
    return data;
}

/// The pack and the name it was opened under have one owner. Registration
/// transfers both together, never a pack without its name or the reverse.
pub const NamedPack = struct {
    pub const Error = ErrorNamespace.Error;

    pack: pack.Pack,
    name: []u8,
    /// This pack's key in the delta-base cache, given when it was opened:
    /// a position among the packs moves when a re-scan adds one before it.
    id: u32,
    /// Whether an `.mtimes` is beside it: a cruft pack, which gives each of
    /// its objects a time of its own.
    cruft: bool = false,
    /// Which of its files the last listing of its directory held.
    listed: struct { idx: bool = false, pack: bool = false, mtimes: bool = false } = .{},
    /// The pack's entries in file order, once `entryOrder` was asked.
    order: ?EntryOrder = null,
    /// The objects whose entries here did not read, and what each failed
    /// as: `find` finds none of them, so that a read comes to another copy
    /// and a write makes one.
    damaged: Oid.Map(ErrorNamespace.Error) = .empty,

    /// Where `oid` is in the pack, or `null` when it holds none that reads.
    pub fn find(named: *const NamedPack, oid: Oid) ErrorNamespace.Error!?pack.Index.Located {
        if (named.damaged.contains(oid)) return null;
        return named.pack.index.find(oid);
    }

    /// Find `oid` here no more, its entry having failed as `err`; or `err`,
    /// where that does not say the entry is damaged.
    pub fn passOver(named: *NamedPack, gpa: Allocator, oid: Oid, err: ErrorNamespace.Error) ErrorNamespace.Error!void {
        if (!pack.isDamage(err)) return err;
        const slot = try named.damaged.getOrPut(gpa, oid);
        if (!slot.found_existing) slot.value_ptr.* = err;
    }

    /// The pack's entries in file order, made the first time and kept with
    /// the pack, as git keeps a pack's reverse index. For the task that
    /// owns the database.
    pub fn entryOrder(named: *NamedPack, gpa: Allocator) ErrorNamespace.Error!*const EntryOrder {
        if (named.order == null) named.order = try EntryOrder.init(gpa, &named.pack);
        return &named.order.?;
    }

    /// The object whose entry is at `offset`, or `null` when none is.
    pub fn nameAt(named: *NamedPack, gpa: Allocator, offset: u64) ErrorNamespace.Error!?Oid {
        const position = (try named.entryOrder(gpa)).positionAt(offset) orelse return null;
        return try named.pack.index.nameAt(position);
    }

    pub fn deinit(named: *NamedPack, gpa: Allocator, io: Io) void {
        if (named.order) |*order| order.deinit(gpa);
        named.damaged.deinit(gpa);
        named.pack.deinit(io);
        gpa.free(named.name);
        named.* = undefined;
    }
};

/// A pack's entries in file order: which object is at an offset, and where
/// the entry after it begins.
pub const EntryOrder = struct {
    pub const Error = ErrorNamespace.Error;

    /// Ascending.
    offsets: []u64,
    /// The place in the index of the object at each of `offsets`.
    positions: []u32,
    /// Where the entries end and the trailing checksum begins.
    body_end: u64,

    pub fn init(gpa: Allocator, p: *const pack.Pack) ErrorNamespace.Error!EntryOrder {
        const n = p.index.count;
        const Pair = struct { offset: u64, position: u32 };
        const pairs = try gpa.alloc(Pair, n);
        defer gpa.free(pairs);
        for (pairs, 0..) |*pair, i| pair.* = .{ .offset = try p.index.offsetAt(@intCast(i)), .position = @intCast(i) };
        // Ties (a damaged index) broken by position: a total order, so the
        // unstable sort keeps no choice.
        std.mem.sortUnstable(Pair, pairs, {}, struct {
            fn less(_: void, a: Pair, b: Pair) bool {
                if (a.offset != b.offset) return a.offset < b.offset;
                return a.position < b.position;
            }
        }.less);
        const offsets = try gpa.alloc(u64, n);
        errdefer gpa.free(offsets);
        const positions = try gpa.alloc(u32, n);
        for (pairs, offsets, positions) |pair, *offset, *position| {
            offset.* = pair.offset;
            position.* = pair.position;
        }
        return .{ .offsets = offsets, .positions = positions, .body_end = p.bodyEnd() };
    }

    pub fn deinit(order: *EntryOrder, gpa: Allocator) void {
        gpa.free(order.offsets);
        gpa.free(order.positions);
        order.* = undefined;
    }

    fn positionAt(order: *const EntryOrder, offset: u64) ?u32 {
        const i = std.sort.lowerBound(u64, order.offsets, offset, orderOffsets);
        return if (i < order.offsets.len and order.offsets[i] == offset) order.positions[i] else null;
    }

    /// Where the entry at `offset` ends: the next entry, or the trailer.
    pub fn endOf(order: *const EntryOrder, offset: u64) u64 {
        const next = std.sort.upperBound(u64, order.offsets, offset, orderOffsets);
        return if (next < order.offsets.len) @min(order.offsets[next], order.body_end) else order.body_end;
    }

    fn orderOffsets(a: u64, b: u64) std.math.Order {
        return std.math.order(a, b);
    }
};

/// One `objects` directory: the repository's own, or an alternate.
pub const Source = struct {
    dir: fs.OwnedDir,
    /// Where `dir` is, every link resolved, owned: how an alternate the
    /// chain names twice, or one naming this database, is known.
    real_path: []u8,
    pack_dir: ?fs.OwnedDir,
    /// Each allocated on its own, as the sources are: a pack keeps its
    /// place, and its file its owner, while a scan adds others.
    packs: std.ArrayList(*NamedPack),
    /// The packs a scan found gone from the directory: in no lookup, and
    /// open until the source's packs are closed, since a stream or a pack
    /// being written may be reading one.
    retired: std.ArrayList(*NamedPack) = .empty,
    /// Whether objects may be written here. Only the first source is.
    writable: bool,
    /// `pack/multi-pack-index`, when there is one.
    midx: ?midx.Index,
    /// For each pack the multi-pack index names, its position in `packs`, or
    /// `null` when that pack is not open here. The index names packs by file
    /// name and this database holds them in directory order, so the two have
    /// to be matched up once rather than on every lookup.
    midx_packs: std.ArrayList(?u32),
    /// Whether `midx_packs` holds the positions the packs have now.
    midx_matched: bool = false,
    /// The multi-pack index's file when it was last read, one that could
    /// not be read or did not parse too.
    midx_seen: Seen = .absent,
    /// Counts each time `packs` or `midx` became others.
    changes: u32 = 0,

    /// A pack came or went: the positions the multi-pack index is matched
    /// to are others.
    pub fn packsChanged(source: *Source) void {
        source.midx_packs.clearRetainingCapacity();
        source.midx_matched = false;
        source.changes +%= 1;
    }

    /// Forget the multi-pack index, which the next scan then reads.
    pub fn dropMidx(source: *Source) void {
        if (source.midx) |*index| index.deinit();
        source.midx = null;
        source.midx_seen = .absent;
        source.packsChanged();
    }

    /// The `objects` directory, lent until the source is closed.
    pub fn directory(source: *Source) Io.Dir {
        return source.dir.borrow().*;
    }

    /// Its `pack` directory, lent until the source is closed, or `null`
    /// when there is none yet.
    pub fn packDirectory(source: *Source) ?Io.Dir {
        return if (source.pack_dir) |*dir| dir.borrow().* else null;
    }

    /// Which pack holds `oid`, asking the multi-pack index first.
    ///
    /// The index narrows the search to one pack; that pack's own index is
    /// still what gives the offset. Doing it the other way round would make
    /// a stale or wrong index a read at a wrong offset rather than a miss,
    /// and the answer is the same either way, which is the property the whole
    /// accelerator is allowed to have.
    pub fn findPack(source: *Source, oid: Oid, stats: *Stats) Error!?struct { at: usize, offset: u64 } {
        if (source.midx) |*index| {
            // A multi-pack index that misanswers is a miss and not an error:
            // it is an accelerator, and the scan below is the same answer.
            if (index.find(oid) catch null) |located| {
                if (located.pack < source.midx_packs.items.len) {
                    if (source.midx_packs.items[located.pack]) |position| {
                        if (try source.packs.items[position].find(oid)) |found| {
                            stats.midx_hits += 1;
                            return .{ .at = position, .offset = found.offset };
                        }
                    }
                }
            }
        }
        stats.pack_scans += 1;
        for (source.packs.items, 0..) |named, position| {
            if (try named.find(oid)) |found| return .{ .at = position, .offset = found.offset };
        }
        return null;
    }
};

/// One lazy Warp compressor and its input/output buffers, reused by loose
/// object writes without allocating a compressor for each object.
pub const DeflateState = struct {
    compress: *warp.Deflate,
    buffer: []u8,
    input: []u8,
};
