//! The commit-graph, read and encoded as an accelerator.
//!
//! Correctness never depends on it: everything it answers can be answered by
//! reading the commit objects, and a repository that has one must read the
//! same either way. It is here so a history walk over a large repository
//! does not inflate a commit object per step.
//!
//! Generation numbers are read only in their second form — the corrected
//! commit dates in `GDA2`. Version one stores topological levels, which are
//! far more conservative as a cutoff and are a different quantity with the
//! same name; a graph that carries only those is read for its parents and
//! reports no generations rather than pretending the two are the same.

const ErrorNamespace = @This();
const Self = @This();

const std = @import("std");
const expect = @import("shakedown").expect;
const aegis = @import("aegis");
const shakedown = @import("shakedown");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const hash = @import("../hash/hash.zig");
const fs = @import("../fs/fs.zig");
const object = @import("../object/object.zig");

const Oid = hash.Oid;
const format = @import("accelerators/chunks.zig");
const Rows = @import("../codec.zig").Rows;
pub const bloom = @import("commit_graph/bloom.zig");

/// The four bytes a commit-graph begins with.
pub const magic = "CGPH";

/// Errors from reading a commit-graph.
pub const Error = error{
    /// The file did not begin `CGPH`.
    NotACommitGraph,
    /// A version this release does not read.
    UnsupportedGraphVersion,
    /// The hash the graph was built with is not the repository's.
    ObjectFormatMismatch,
    /// A chunk ran off the end, or a required chunk is missing.
    CorruptCommitGraph,
    /// A detached split layer passed to parse without its base graphs.
    SplitGraphUnsupported,
} || Allocator.Error || aegis.own.ReadFileError;

/// Errors from reading a position in a held graph: the file names a row
/// past one of its own tables.
pub const PositionError = error{CorruptCommitGraph};

/// What a repository's commit-graph files came to, as git's readers take
/// them: used, or passed over and why.
pub const Status = union(enum) {
    /// It is used, whole.
    used,
    /// There is none.
    absent,
    /// `core.commitGraph` is false (`Odb.Options.use_commit_graph`).
    turned_off,
    /// The repository is shallow, and the graph records parents it lacks.
    shallow,
    /// Replace refs are in force, and the graph records what they replace.
    replaced,
    /// A file of it could not be read.
    unreadable: Fault,
    /// A file of it is no graph this release reads, or a layer it names is
    /// not there.
    damaged: Fault,

    /// The first file at fault. What does read may still be used: the
    /// layers of a split graph below it, or the single file beside it.
    pub const Fault = struct {
        err: ErrorNamespace.Error,
        /// The layer of the split graph at fault; `null` for the list of
        /// layers and for the single file.
        layer: ?Oid = null,
    };
};

/// Where the single file is in the objects directory.
pub const single_path = "info/commit-graph";
/// Where a split graph's list of layers is in the objects directory.
pub const chain_path = "info/commit-graphs/commit-graph-chain";
/// Room for what `layerPath` gives.
pub const LayerPath = ["info/commit-graphs/graph-.graph".len + hash.max_hex_len]u8;

/// Where a split graph's layer is in the objects directory.
pub fn layerPath(buf: *LayerPath, layer: Oid) []const u8 {
    var hex: [hash.max_hex_len]u8 = undefined;
    return std.mem.print(buf, "info/commit-graphs/graph-{s}.graph", .{layer.hex(&hex)}) catch aegis.assert.never("the buffer holds the longest name");
}

/// One commit, as the graph stores it.
pub const Commit = struct {
    oid: Oid,
    /// The root tree.
    tree: Oid,
    /// Up to two parents by position in the graph; an octopus merge's third
    /// and later parents come from `extraParents`.
    parents: [2]?u32,
    /// Whether this commit has more than two parents.
    has_extra_parents: bool,
    /// Committer time in seconds.
    time: i64,
    /// The corrected commit date, when the graph carries `GDA2`.
    generation: ?u64,
};

/// A commit-graph file, held in memory.
pub const Graph = struct {
    // `0x70000000` is the format's "no parent", not `0x7fffffff`; the
    // latter is the mask an edge index is taken under.
    const no_parent: u32 = 0x7000_0000;
    const extra_bit: u32 = 0x8000_0000;
    /// The greatest topological level a row holds.
    const max_level: u64 = 0x3fff_ffff;

    pub const Error = ErrorNamespace.Error;
    pub const PositionError = ErrorNamespace.PositionError;

    gpa: Allocator,
    kind: hash.Kind,
    /// The file, which the graph owns and the tables below are cut from.
    bytes: []const u8,
    /// How many commits it and its base graphs hold.
    count: u32,
    /// How many names begin with a byte up to each byte: 256 big-endian
    /// 4-byte counts.
    fanout_table: *const [1024]u8,
    /// One name per commit, in name order.
    names: Rows,
    /// One row per commit: its tree, two parents and packed time.
    data: Rows,
    /// The third and later parents, which a second parent with its high
    /// bit set names by row; none where the graph has no `EDGE` chunk.
    edges: Rows,
    /// One corrected commit date offset per commit, where the graph has a
    /// `GDA2` chunk.
    generation: ?Rows,
    /// 8-byte offsets, which an offset with its high bit set names by row;
    /// none where the graph has no `GDO2` chunk.
    generation_overflow: Rows,
    base: ?*Graph = null,
    base_count: u32 = 0,
    local_count: u32,
    bloom_index: ?[]const u8 = null,
    bloom_data: ?[]const u8 = null,
    bloom_settings: bloom.Settings = .{},
    /// Whether its file is another objects directory's than its chain's: a
    /// layer an alternate holds, which is not a writer's to merge.
    lent: bool = false,
    /// Private: this reader's hold of a graph others read too, whose tables
    /// this one's are.
    held: ?Held = null,

    /// The graph a reader or a writer goes on with, or `null` for none: a
    /// file that cannot be read, or that does not read as a graph, is
    /// passed over as git passes over it, since the answers are the same
    /// without it. Of a split graph the layers below the one at fault are
    /// used; the single file is used where the split one is at fault. What
    /// was passed over is told in `status`: `used`, `absent`, `unreadable`
    /// or `damaged`. A check of the files is `open` and `verify`.
    ///
    /// The graph is that of the first of `objects_dirs`, one at least; the
    /// others are its alternates' (`odb.Odb.objectsDirectories`), where git
    /// leaves the layers that one of them holds.
    pub fn openUsable(gpa: Allocator, io: Io, objects_dirs: []const Io.Dir, kind: hash.Kind, status: ?*Status) (Allocator.Error || Io.Cancelable)!?Graph {
        var fault: ?Status.Fault = null;
        var chain = openChain(gpa, io, objects_dirs, kind, &fault) catch |err| none: {
            fault = try passedOver(err, null);
            break :none null;
        };
        errdefer if (chain) |*graph| graph.deinit();
        if (chain == null or fault != null) {
            if (openSingle(gpa, io, objects_dirs[0], kind)) |single| {
                if (single) |whole| {
                    if (chain) |*graph| graph.deinit();
                    chain = whole;
                }
            } else |err| {
                const single_fault = try passedOver(err, null);
                if (fault == null) fault = single_fault;
            }
        }
        if (status) |told| told.* = if (fault) |at| (if (refuses(at.err)) .{ .damaged = at } else .{ .unreadable = at }) else if (chain != null) .used else .absent;
        return chain;
    }

    /// `err` as the fault of a file passed over, unless it says nothing
    /// about the file.
    fn passedOver(err: ErrorNamespace.Error, layer: ?Oid) (Allocator.Error || Io.Cancelable)!Status.Fault {
        return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.Canceled => error.Canceled,
            else => .{ .err = err, .layer = layer },
        };
    }

    /// Whether `err` says the bytes are no graph this release reads, rather
    /// than that they could not be read.
    fn refuses(err: ErrorNamespace.Error) bool {
        return switch (err) {
            error.NotACommitGraph,
            error.UnsupportedGraphVersion,
            error.ObjectFormatMismatch,
            error.CorruptCommitGraph,
            error.SplitGraphUnsupported,
            => true,
            else => false,
        };
    }

    /// Read the split graph under `objects/info/commit-graphs`, or
    /// `objects/info/commit-graph` where there is none, or `null` when there
    /// is neither. For a check: any file of it that cannot be read or does
    /// not read as a graph is an error. A reader that can go on without one
    /// asks `openUsable`, which says what `objects_dirs` are.
    pub fn open(gpa: Allocator, io: Io, objects_dirs: []const Io.Dir, kind: hash.Kind) Self.Error!?Graph {
        return (try openChain(gpa, io, objects_dirs, kind, null)) orelse try openSingle(gpa, io, objects_dirs[0], kind);
    }

    /// The single file, or `null` when there is none.
    pub fn openSingle(gpa: Allocator, io: Io, objects_dir: Io.Dir, kind: hash.Kind) Self.Error!?Graph {
        const bytes = (try fs.readFileAlloc(gpa, io, objects_dir, single_path, std.math.maxInt(usize))) orelse
            return null;
        // parse takes ownership on success and failure.
        const value = try parse(gpa, kind, bytes);
        return value;
    }

    /// The split graph's list of layers, the lowest first and a name a
    /// line, or `null` when there is none. The bytes are the caller's.
    pub fn readChain(gpa: Allocator, io: Io, objects_dir: Io.Dir, kind: hash.Kind) Self.Error!?[]const u8 {
        // Keep discovery failures distinct from an absent optional accelerator.
        objects_dir.access(io, chain_path, .{}) catch |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        };
        return try fs.readFileAlloc(gpa, io, objects_dir, chain_path, 255 * (kind.hexLen() + 1));
    }

    /// The split graph, or `null` when there is none. With `fault`, a layer
    /// that does not open ends it, told there, and the layers below it are
    /// the graph.
    fn openChain(gpa: Allocator, io: Io, objects_dirs: []const Io.Dir, kind: hash.Kind, fault: ?*?Status.Fault) ErrorNamespace.Error!?Graph {
        const chain = (try readChain(gpa, io, objects_dirs[0], kind)) orelse return null;
        defer gpa.free(chain);
        var base: ?*Graph = null;
        errdefer if (base) |g| {
            g.deinit();
            gpa.destroy(g);
        };
        var names = std.mem.tokenizeScalar(u8, chain, '\n');
        var depth: usize = 0;
        while (names.next()) |name| : (depth += 1) {
            const layer: ?Oid = Oid.parse(kind, name) catch null;
            base = openLayer(gpa, io, objects_dirs, .{ .layer = layer, .base = base, .depth = depth }) catch |err| {
                const told = fault orelse return err;
                told.* = try passedOver(err, layer);
                break;
            };
        }
        const top = base orelse {
            if (fault) |told| if (told.* != null) return null;
            return error.CorruptCommitGraph;
        };
        const result = top.*;
        gpa.destroy(top);
        base = null;
        return result;
    }

    /// A layer as the list of layers places it.
    pub const Placed = struct {
        /// `null` for a line that names none, which is an error.
        layer: ?Oid,
        /// The graph of the layers below it.
        base: ?*Graph,
        /// How many those are.
        depth: usize,
    };

    /// The layer `placed` names, from the first of `objects_dirs` that has
    /// it, allocated with `gpa`, on its base, which it owns once it is
    /// returned and not before.
    pub fn openLayer(gpa: Allocator, io: Io, objects_dirs: []const Io.Dir, placed: Placed) Self.Error!*Graph {
        const named = placed.layer orelse return error.CorruptCommitGraph;
        const at, const content = for (objects_dirs, 0..) |dir, i| {
            if (try layerBytes(gpa, io, dir, named)) |bytes| break .{ i, bytes };
        } else return error.CorruptCommitGraph;
        const next = gpa.create(Graph) catch |err| {
            gpa.free(content);
            return err;
        };
        errdefer gpa.destroy(next);
        next.* = try parseBase(gpa, named.kind, content, placed.base);
        if (content[7] != placed.depth or !std.mem.eql(u8, next.checksum().raw(), named.raw())) {
            gpa.free(content);
            return error.CorruptCommitGraph;
        }
        next.lent = at != 0;
        return next;
    }

    /// The file of the layer `layer`, the caller's, or `null` when it is
    /// not in `objects_dir`.
    fn layerBytes(gpa: Allocator, io: Io, objects_dir: Io.Dir, layer: Oid) ErrorNamespace.Error!?[]const u8 {
        var path: LayerPath = undefined;
        return try fs.readFileAlloc(gpa, io, objects_dir, layerPath(&path, layer), std.math.maxInt(usize));
    }

    /// Check the layer `layer` by itself, for a layer above one that does
    /// not open: that its file holds the bytes it is named by.
    pub fn checkLayer(gpa: Allocator, io: Io, objects_dir: Io.Dir, layer: Oid) Self.Error!void {
        // The list names it.
        const bytes = (try layerBytes(gpa, io, objects_dir, layer)) orelse return error.CorruptCommitGraph;
        defer gpa.free(bytes);
        if (!format.whole(layer.kind, bytes)) return error.CorruptCommitGraph;
        if (!std.mem.eql(u8, bytes[bytes.len - layer.kind.rawLen() ..], layer.raw())) return error.CorruptCommitGraph;
    }

    /// Read a commit-graph from bytes this takes ownership of.
    pub fn parse(gpa: Allocator, kind: hash.Kind, bytes: []const u8) Self.Error!Graph {
        return parseBase(gpa, kind, bytes, null);
    }

    fn parseBase(gpa: Allocator, kind: hash.Kind, bytes: []const u8, base: ?*Graph) ErrorNamespace.Error!Graph {
        errdefer gpa.free(bytes);
        if (bytes.len < 8) return error.NotACommitGraph;
        if (!std.mem.eql(u8, bytes[0..4], magic)) return error.NotACommitGraph;
        if (bytes[4] != 1) return error.UnsupportedGraphVersion;
        const hash_version = bytes[5];
        const graph_kind: hash.Kind = switch (hash_version) {
            1 => .sha1,
            2 => .sha256,
            else => return error.UnsupportedGraphVersion,
        };
        if (graph_kind != kind) return error.ObjectFormatMismatch;
        const chunk_count = bytes[6];
        if (bytes[7] != 0 and base == null) return error.SplitGraphUnsupported;
        format.validate(kind, bytes, 8, chunk_count) catch return error.CorruptCommitGraph;
        const base_count = if (base) |g| g.count else 0;

        const raw_len = kind.rawLen();
        const fanout_chunk = format.get(bytes, 8, chunk_count, "OIDF") orelse return error.CorruptCommitGraph;
        if (fanout_chunk.len != 1024) return error.CorruptCommitGraph;
        const fanout_table = fanout_chunk[0..1024];
        const count = std.mem.readInt(u32, fanout_table[1020..1024], .big);
        const names = Rows.exactly(format.get(bytes, 8, chunk_count, "OIDL") orelse return error.CorruptCommitGraph, count, raw_len) orelse return error.CorruptCommitGraph;
        const data = Rows.exactly(format.get(bytes, 8, chunk_count, "CDAT") orelse return error.CorruptCommitGraph, count, raw_len + 16) orelse return error.CorruptCommitGraph;
        const generation: ?Rows = if (format.get(bytes, 8, chunk_count, "GDA2")) |chunk|
            Rows.exactly(chunk, count, 4) orelse return error.CorruptCommitGraph
        else
            null;

        var names_seen: u32 = 0;
        var previous_name: ?[]const u8 = null;
        for (0..256) |bucket| {
            const row = fanout_table[bucket * 4 ..][0..4];
            while (names.at(names_seen)) |name| : (names_seen += 1) {
                if (previous_name) |previous| {
                    if (std.mem.order(u8, previous, name) != .lt) return error.CorruptCommitGraph;
                }
                if (name[0] > bucket) break;
                if (name[0] < bucket) return error.CorruptCommitGraph;
                previous_name = name;
            }
            if (std.mem.readInt(u32, row, .big) != names_seen) return error.CorruptCommitGraph;
        }

        if (bytes[7] != 0) {
            const bases = Rows.exactly(format.get(bytes, 8, chunk_count, "BASE") orelse return error.CorruptCommitGraph, bytes[7], raw_len) orelse return error.CorruptCommitGraph;
            var g = base;
            var i_base: usize = bytes[7];
            while (g) |parent| : (g = parent.base) {
                if (i_base == 0) return error.CorruptCommitGraph;
                i_base -= 1;
                const name = bases.at(i_base) orelse return error.CorruptCommitGraph;
                if (!std.mem.eql(u8, name, parent.checksum().raw())) return error.CorruptCommitGraph;
            }
            if (i_base != 0) return error.CorruptCommitGraph;
        }
        const graph: Graph = .{
            .gpa = gpa,
            .kind = kind,
            .bytes = bytes,
            .count = std.math.add(u32, count, base_count) catch return error.CorruptCommitGraph,
            .local_count = count,
            .base_count = base_count,
            .base = base,
            .bloom_index = format.get(bytes, 8, chunk_count, "BIDX"),
            .bloom_data = format.get(bytes, 8, chunk_count, "BDAT"),
            .fanout_table = fanout_table,
            .names = names,
            .data = data,
            .edges = if (format.get(bytes, 8, chunk_count, "EDGE")) |chunk| .whole(chunk, 4) else .empty,
            .generation = generation,
            .generation_overflow = if (format.get(bytes, 8, chunk_count, "GDO2")) |chunk| .whole(chunk, 8) else .empty,
        };
        try graph.checkRows();
        return graph;
    }

    /// Whether every row of this file names rows its tables have: its
    /// parents, the lists of an octopus merge's further ones, and its wide
    /// generation offsets. Checked once here, so that a graph is passed over
    /// whole and not a commit at a time: a commit without its generation
    /// among others that have theirs would end a walk early.
    fn checkRows(graph: *const Graph) ErrorNamespace.PositionError!void {
        const raw_len = graph.kind.rawLen();
        const edge_count = graph.edges.count();
        for (0..edge_count) |i| {
            const row = graph.edges.at(i) orelse return error.CorruptCommitGraph;
            const value = std.mem.readInt(u32, row[0..4], .big);
            if (value & ~extra_bit >= graph.count) return error.CorruptCommitGraph;
            // The last list ends in the table.
            if (i == edge_count - 1 and value & extra_bit == 0) return error.CorruptCommitGraph;
        }
        for (0..graph.local_count) |i| {
            const row = graph.data.at(i) orelse return error.CorruptCommitGraph;
            const first = std.mem.readInt(u32, row[raw_len..][0..4], .big);
            const second = std.mem.readInt(u32, row[raw_len + 4 ..][0..4], .big);
            if (first != no_parent and first >= graph.count) return error.CorruptCommitGraph;
            if (second & extra_bit != 0) {
                if (second & ~extra_bit >= edge_count) return error.CorruptCommitGraph;
            } else if (second != no_parent and second >= graph.count) return error.CorruptCommitGraph;
            if (graph.generation) |table| {
                const offset = std.mem.readInt(u32, (table.at(i) orelse return error.CorruptCommitGraph)[0..4], .big);
                if (offset & extra_bit != 0 and graph.generation_overflow.at(offset & ~extra_bit) == null) return error.CorruptCommitGraph;
            }
        }
    }

    /// The trailing digest, checked when the graph is parsed.
    pub fn checksum(graph: *const Graph) Oid {
        return Oid.fromCut(graph.kind, graph.bytes[graph.bytes.len - graph.kind.rawLen() ..]);
    }

    /// The changed-path filter at a global graph position, or null.
    pub fn changedPaths(graph: *const Graph, position: u32) Self.PositionError!?struct { bytes: []const u8, settings: bloom.Settings } {
        if (position >= graph.count) return error.CorruptCommitGraph;
        if (position < graph.base_count) return graph.base.?.changedPaths(position);
        const chunk = graph.bloom_index orelse return null;
        const data = graph.bloom_data orelse return error.CorruptCommitGraph;
        const index = Rows.exactly(chunk, graph.local_count, 4) orelse return error.CorruptCommitGraph;
        if (data.len < 12) return error.CorruptCommitGraph;
        const filters = data[12..];
        const local = position - graph.base_count;
        const start = if (local == 0) 0 else std.mem.readInt(u32, (index.at(local - 1) orelse return error.CorruptCommitGraph)[0..4], .big);
        const end = std.mem.readInt(u32, (index.at(local) orelse return error.CorruptCommitGraph)[0..4], .big);
        if (end > filters.len) return error.CorruptCommitGraph;
        const through = filters[0..end];
        if (start > through.len) return error.CorruptCommitGraph;
        return .{ .bytes = through[start..], .settings = .{
            .version = std.mem.readInt(u32, data[0..4], .big),
            .hashes = std.mem.readInt(u32, data[4..8], .big),
            .bits_per_entry = std.mem.readInt(u32, data[8..12], .big),
        } };
    }

    /// Verify parents, generation numbers and changed-path indexes, in
    /// every layer. The commits themselves are not read: `checkCommit`
    /// compares one, and `Odb.verify` each.
    pub fn verify(graph: *const Graph) Self.Error!void {
        const corrected = graph.hasGenerations();
        var next: ?*const Graph = graph;
        while (next) |layer| : (next = layer.base) try layer.verifyLayer(corrected);
    }

    /// `verify` of this file alone. As in git, a commit's generation number
    /// is above each parent's, and either every number in a file is zero or
    /// none is. The number is the corrected commit date with `corrected`,
    /// given where every layer of the whole graph has those, and the
    /// topological level without.
    pub fn verifyLayer(graph: *const Graph, corrected: bool) Self.Error!void {
        var zero = false;
        var numbered = false;
        for (0..graph.local_count) |local| {
            const position = graph.base_count + @as(u32, @intCast(local));
            const parents = try graph.parentsOf(graph.gpa, position);
            defer graph.gpa.free(parents);
            var greatest: u64 = 0;
            for (parents) |oid| {
                const at = (try graph.find(oid)) orelse return error.CorruptCommitGraph;
                greatest = @max(greatest, try graph.numberAt(at, corrected));
            }
            // A child of the greatest level there is has that level too.
            if (!corrected and greatest == max_level) greatest -= 1;
            const number = try graph.numberAt(position, corrected);
            if (number == 0) {
                zero = true;
            } else {
                numbered = true;
                if (number <= greatest) return error.CorruptCommitGraph;
            }
            _ = try graph.changedPaths(position);
        }
        if (zero and numbered) return error.CorruptCommitGraph;
    }

    /// The generation number of the commit at `position`: its corrected
    /// commit date, or its topological level.
    fn numberAt(graph: *const Graph, position: u32, corrected: bool) ErrorNamespace.PositionError!u64 {
        if (!corrected) return try graph.levelAt(position);
        return (try graph.commitAt(position)).generation orelse error.CorruptCommitGraph;
    }

    /// Whether the row at `position` says what `stated`, the commit its
    /// object holds, says: the tree, each parent in order, and the date. A
    /// date the row's 34 bits cannot hold is another one, as `git
    /// commit-graph verify` has it.
    pub fn checkCommit(graph: *const Graph, position: u32, stated: *const object.Commit) Self.Error!void {
        const row = try graph.commitAt(position);
        if (!row.tree.eql(stated.tree) or row.time != stated.committer.when_secs) return error.CorruptCommitGraph;
        const parents = try graph.parentsOf(graph.gpa, position);
        defer graph.gpa.free(parents);
        if (parents.len != stated.parents.len) return error.CorruptCommitGraph;
        for (parents, stated.parents) |ours, theirs| if (!ours.eql(theirs)) return error.CorruptCommitGraph;
    }

    /// Release the graph, or this reader's hold of a lent one.
    pub fn deinit(graph: *Graph) void {
        if (graph.held) |*held| {
            held.release();
            graph.* = undefined;
            return;
        }
        if (graph.base) |base| {
            base.deinit();
            graph.gpa.destroy(base);
        }
        graph.gpa.free(graph.bytes);
        graph.* = undefined;
    }

    /// The graph `held` holds, for one more reader, whose `deinit` lets it
    /// go.
    pub fn lend(held: *const Held) Graph {
        var graph = held.get().*;
        graph.held = held.retain();
        return graph;
    }

    /// Whether the graph carries corrected commit dates.
    pub fn hasGenerations(graph: *const Graph) bool {
        return graph.generation != null and (if (graph.base) |base| base.hasGenerations() else true);
    }

    /// The name of the commit at `position`.
    pub fn nameAt(graph: *const Graph, position: u32) Self.PositionError!Oid {
        if (position < graph.base_count) return graph.base.?.nameAt(position);
        const row = graph.names.at(position - graph.base_count) orelse return error.CorruptCommitGraph;
        return Oid.fromCut(graph.kind, row);
    }

    /// Where `oid` is in the graph, or `null`.
    pub fn find(graph: *const Graph, oid: Oid) Self.PositionError!?u32 {
        if (oid.kind != graph.kind) return null;
        const raw = oid.raw();
        const from = if (raw[0] == 0) 0 else graph.fanout(raw[0] - 1);
        const at = graph.names.lowerBound(from, graph.fanout(raw[0]), 0, raw) orelse return error.CorruptCommitGraph;
        if (graph.names.at(at)) |row| if (std.mem.eql(u8, row, raw)) {
            const local = std.math.cast(u32, at) orelse return error.CorruptCommitGraph;
            return std.math.add(u32, local, graph.base_count) catch return error.CorruptCommitGraph;
        };
        return if (graph.base) |base| base.find(oid) else null;
    }

    /// How many of its names begin with a byte up to `bucket`.
    fn fanout(graph: *const Graph, bucket: u8) u32 {
        return std.mem.readInt(u32, graph.fanout_table[@as(usize, bucket) * 4 ..][0..4], .big);
    }

    /// The topological level the commit at `position` is stored with, git's
    /// version one generation number: what a writer that keeps the row
    /// writes again.
    pub fn levelAt(graph: *const Graph, position: u32) Self.PositionError!u32 {
        if (position >= graph.count) return error.CorruptCommitGraph;
        if (position < graph.base_count) return graph.base.?.levelAt(position);
        const row = graph.data.at(position - graph.base_count) orelse return error.CorruptCommitGraph;
        return @intCast(std.mem.readInt(u64, row[graph.kind.rawLen() + 8 ..][0..8], .big) >> 34);
    }

    /// The commit at `position`.
    pub fn commitAt(graph: *const Graph, position: u32) Self.PositionError!Commit {
        if (position >= graph.count) return error.CorruptCommitGraph;
        if (position < graph.base_count) return graph.base.?.commitAt(position);
        const local = position - graph.base_count;
        const raw_len = graph.kind.rawLen();
        const row = graph.data.at(local) orelse return error.CorruptCommitGraph;
        const tree = Oid.fromCut(graph.kind, row[0..raw_len]);
        const first = std.mem.readInt(u32, row[raw_len..][0..4], .big);
        const second = std.mem.readInt(u32, row[raw_len + 4 ..][0..4], .big);
        const packed_time = std.mem.readInt(u64, row[raw_len + 8 ..][0..8], .big);

        // The low 34 bits are the committer time; the 30 above them are the
        // version one generation, which `levelAt` reads and this does not.
        const time_bits: u34 = @truncate(packed_time);
        const time: i64 = time_bits;

        var parents: [2]?u32 = .{ null, null };
        var has_extra = false;
        if (first != no_parent) {
            if (first >= graph.count) return error.CorruptCommitGraph;
            parents[0] = first;
        }
        if (second != no_parent) {
            if (second & extra_bit != 0) {
                has_extra = true;
                parents[1] = second & ~extra_bit;
            } else {
                if (second >= graph.count) return error.CorruptCommitGraph;
                parents[1] = second;
            }
        }

        var generation: ?u64 = null;
        if (graph.generation) |table| {
            const offset = std.mem.readInt(u32, (table.at(local) orelse return error.CorruptCommitGraph)[0..4], .big);
            if (offset & 0x8000_0000 == 0) {
                generation = std.math.add(u64, time_bits, offset) catch return error.CorruptCommitGraph;
            } else {
                const wide = graph.generation_overflow.at(offset & 0x7fff_ffff) orelse return error.CorruptCommitGraph;
                generation = std.math.add(u64, time_bits, std.mem.readInt(u64, wide[0..8], .big)) catch return error.CorruptCommitGraph;
            }
        }

        return .{
            .oid = try graph.nameAt(position),
            .tree = tree,
            .parents = parents,
            .has_extra_parents = has_extra,
            .time = time,
            .generation = generation,
        };
    }

    /// The commit named `oid`, or `null` when the graph does not hold it.
    pub fn commit(graph: *const Graph, oid: Oid) Self.PositionError!?Commit {
        const position = (try graph.find(oid)) orelse return null;
        const value = try graph.commitAt(position);
        return value;
    }

    /// The parents of the commit at `position`, as object names.
    ///
    /// The result is the caller's. An octopus merge's third and later
    /// parents come out of the `EDGE` chunk.
    pub fn parentsOf(graph: *const Graph, gpa: Allocator, position: u32) Self.Error![]Oid {
        if (position < graph.base_count) return graph.base.?.parentsOf(gpa, position);
        const found = try graph.commitAt(position);
        var out: std.ArrayList(Oid) = .empty;
        errdefer out.deinit(gpa);
        if (found.parents[0]) |at| {
            if (at >= graph.count) return error.CorruptCommitGraph;
            try out.append(gpa, try graph.nameAt(at));
        }
        if (!found.has_extra_parents) {
            if (found.parents[1]) |at| {
                if (at >= graph.count) return error.CorruptCommitGraph;
                try out.append(gpa, try graph.nameAt(at));
            }
            return out.toOwnedSlice(gpa);
        }
        var edge: usize = found.parents[1].?;
        while (true) {
            const row = graph.edges.at(edge) orelse return error.CorruptCommitGraph;
            const value = std.mem.readInt(u32, row[0..4], .big);
            const at = value & 0x7fff_ffff;
            if (at >= graph.count) return error.CorruptCommitGraph;
            try out.append(gpa, try graph.nameAt(at));
            if (value & 0x8000_0000 != 0) break;
            edge = std.math.add(usize, edge, 1) catch return error.CorruptCommitGraph;
        }
        return out.toOwnedSlice(gpa);
    }
};

/// A graph several readers have at once, as a database keeps the one it read
/// last: the last of its holders to let go frees it.
pub const Held = aegis.Shared(Graph, Graph.deinit);

test "a graph that is not one is refused by name" {
    const gpa = std.testing.allocator;
    const bytes = try gpa.dupe(u8, "not a graph at all");
    try expect.failure(error.NotACommitGraph, Graph.parse(gpa, .sha1, bytes));
}

test "a non-monotonic commit-graph fanout is corrupt" {
    const gpa = std.testing.allocator;
    const fanout_at: usize = 56;
    const names_at = fanout_at + 1024;
    const data_at = names_at + 20;
    const bytes = try gpa.alloc(u8, data_at + 36);
    @memset(bytes, 0);
    @memcpy(bytes[0..4], magic);
    bytes[4] = 1;
    bytes[5] = 1;
    bytes[6] = 3;
    @memcpy(bytes[8..12], "OIDF");
    std.mem.writeInt(u64, bytes[12..20], fanout_at, .big);
    @memcpy(bytes[20..24], "OIDL");
    std.mem.writeInt(u64, bytes[24..32], names_at, .big);
    @memcpy(bytes[32..36], "CDAT");
    std.mem.writeInt(u64, bytes[36..44], data_at, .big);
    std.mem.writeInt(u64, bytes[48..56], bytes.len, .big);
    std.mem.writeInt(u32, bytes[fanout_at..][0..4], std.math.maxInt(u32), .big);
    std.mem.writeInt(u32, bytes[fanout_at + 255 * 4 ..][0..4], 1, .big);

    var graph = Graph.parse(gpa, .sha1, bytes) catch |err| {
        try expect.equal(error.CorruptCommitGraph, err);
        return;
    };
    graph.deinit();
    return error.TestExpectedError;
}

test "fuzz: any bytes are a graph or a named error" {
    try shakedown.check(std.testing.allocator, {}, fuzzGraph, .{});
}

fn fuzzGraph(_: void, case: *shakedown.Case) anyerror!void {
    const gpa = std.testing.allocator;
    var scratch: [2048]u8 = undefined;
    const n = shakedown.gen.intRange(case.source, usize, 0, scratch.len);
    case.source.bytes(scratch[0..n]);
    const bytes = try gpa.dupe(u8, scratch[0..n]);
    // Bytes that are no graph are refused by name.
    var graph = Graph.parse(gpa, .sha1, bytes) catch |err| return std.testing.expect(Graph.refuses(err));
    defer graph.deinit();
    var i: u32 = 0;
    while (i < @min(graph.count, 64)) : (i += 1) {
        // A graph that parsed refuses a row past its tables by name.
        if (graph.commitAt(i)) |_| {} else |err| try expect.equal(error.CorruptCommitGraph, err);
        if (graph.parentsOf(gpa, i)) |parents| gpa.free(parents) else |err| try std.testing.expect(Graph.refuses(err));
    }
}

test "a position past a commit graph's tables is refused, not read past" {
    const gpa = std.testing.allocator;
    const tree = try Oid.fromRaw(.sha1, &@as([20]u8, @splat(0x99)));
    var names: [4]Oid = undefined;
    for (&names, [_]u8{ 0x11, 0x22, 0x33, 0xee }) |*name, byte| name.* = try Oid.fromRaw(.sha1, &@as([20]u8, @splat(byte)));
    const commits = [_]WriteCommit{
        .{ .oid = names[0], .tree = tree, .parents = &.{}, .time = 10, .level = 1, .generation = 10 },
        .{ .oid = names[1], .tree = tree, .parents = &.{}, .time = 10, .level = 1, .generation = 10 },
        .{ .oid = names[2], .tree = tree, .parents = &.{}, .time = 10, .level = 1, .generation = 10 },
        // An octopus merge, its third parent in `EDGE`, its generation in `GDO2`.
        .{ .oid = names[3], .tree = tree, .parents = &.{ 0, 1, 2 }, .time = 20, .level = 2, .generation = 20 + 0x9000_0000 },
    };
    var graph = try Graph.parse(gpa, .sha1, try encode(gpa, .sha1, &commits, .{}));
    defer graph.deinit();
    const parents = try graph.parentsOf(gpa, 3);
    defer gpa.free(parents);
    try expect.equal(@as(usize, 3), parents.len);
    for (names[0..3], parents) |want, got| try std.testing.expect(want.eql(got));
    try expect.equal(@as(?u64, 20 + 0x9000_0000), (try graph.commitAt(3)).generation);
    try expect.equal(@as(?u32, 3), try graph.find(names[3]));
    try expect.failure(error.CorruptCommitGraph, graph.nameAt(4));
    try expect.failure(error.CorruptCommitGraph, graph.commitAt(4));
}

test "a refused on-disk commit graph releases its bytes once" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "info");
    try tmp.dir.writeFile(io, .{ .sub_path = "info/commit-graph", .data = "nope" });
    try expect.failure(error.NotACommitGraph, Graph.open(gpa, io, &.{tmp.dir}, .sha1));
}

test "commit graph chain discovery preserves filesystem refusals" {
    const base = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const faults = try shakedown.FaultIo.init(std.testing.allocator, base, .{});
    defer faults.deinit();
    const io = faults.io();
    for ([_]Io.Dir.AccessError{ error.AccessDenied, error.InputOutput, error.Canceled }) |err| {
        const plan = [_]shakedown.IoPlan.Entry{.{ .at = .{ .nth = .{ .call = .dirAccess, .n = 1 } }, .fault = .{ .fail = err }, .times = 0 }};
        try faults.setPlan(&plan);
        try expect.failure(err, Graph.open(std.testing.allocator, io, &.{tmp.dir}, .sha1));
    }
}

/// A commit to encode, with generations already computed from its parents.
/// Parent positions use the whole split chain's order, bases first.
pub const WriteCommit = struct {
    oid: Oid,
    tree: Oid,
    parents: []const u32,
    time: u64,
    level: u32,
    generation: u64,
    changed_paths: []const u8 = &.{},
};

/// Options for the format writer; the repository writer gathers its own inputs.
pub const WriteOptions = struct {
    generations: bool = true,
    changed_paths: ?bloom.Settings = null,
    bases: []const Oid = &.{},
};

/// Errors from `encode`.
pub const EncodeError = Allocator.Error || error{InvalidGraphInput};

/// Encode one graph, byte for byte git's chunk order. Commits must be sorted by name.
/// The returned file is the caller's. No worker count changes this order.
pub fn encode(gpa: Allocator, kind: hash.Kind, commits: []const WriteCommit, options: WriteOptions) EncodeError![]u8 {
    if (commits.len > 0x7000_0000 or options.bases.len > 255) return error.InvalidGraphInput;
    var buffers: [9]format.Buffer = undefined;
    for (&buffers) |*buffer| buffer.* = .{ .gpa = gpa };
    defer for (&buffers) |*buffer| buffer.deinit();
    var fanout: [256]u32 = @splat(0);
    var edge_index: u32 = 0;
    var overflow_index: u32 = 0;
    var changed_index: u32 = 0;
    if (options.changed_paths) |settings| {
        try buffers[7].int(u32, settings.version);
        try buffers[7].int(u32, settings.hashes);
        try buffers[7].int(u32, settings.bits_per_entry);
    }
    for (commits, 0..) |commit_value, i| {
        if (commit_value.oid.kind != kind or commit_value.tree.kind != kind or commit_value.level > 0x3fff_ffff or
            (i != 0 and commits[i - 1].oid.order(commit_value.oid) != .lt)) return error.InvalidGraphInput;
        fanout[commit_value.oid.raw()[0]] += 1;
        try buffers[1].add(commit_value.oid.raw());
        try buffers[2].add(commit_value.tree.raw());
        try buffers[2].int(u32, if (commit_value.parents.len == 0) 0x7000_0000 else commit_value.parents[0]);
        try buffers[2].int(u32, if (commit_value.parents.len < 2) 0x7000_0000 else if (commit_value.parents.len == 2) commit_value.parents[1] else 0x8000_0000 | edge_index);
        try buffers[2].int(u64, (@as(u64, commit_value.level) << 34) | (commit_value.time & 0x3_ffff_ffff));
        if (options.generations) {
            const masked_time = commit_value.time & 0x3_ffff_ffff;
            if (commit_value.generation < masked_time) return error.InvalidGraphInput;
            const offset = commit_value.generation - masked_time;
            try buffers[3].int(u32, if (offset > 0x7fff_ffff) 0x8000_0000 | overflow_index else std.math.cast(u32, offset) orelse return error.InvalidGraphInput);
            if (offset > 0x7fff_ffff) {
                try buffers[4].int(u64, offset);
                overflow_index += 1;
            }
        }
        if (commit_value.parents.len > 2) for (commit_value.parents[1..], 1..) |parent, n| {
            try buffers[5].int(u32, parent | (if (n == commit_value.parents.len - 1) @as(u32, 0x8000_0000) else 0));
            edge_index += 1;
        };
        if (options.changed_paths != null) {
            if (commit_value.changed_paths.len > std.math.maxInt(u32) - changed_index) return error.InvalidGraphInput;
            changed_index += @intCast(commit_value.changed_paths.len);
            try buffers[6].int(u32, changed_index);
            try buffers[7].add(commit_value.changed_paths);
        }
    }
    var total: u32 = 0;
    for (fanout) |n| {
        total += n;
        try buffers[0].int(u32, total);
    }
    // The fixed-width chunks `parse` indexes by position: a name, and a
    // tree with two parents and a date, per commit; a generation and a
    // Bloom filter end each when present.
    aegis.assert.invariant(total == commits.len, "the fanout's last row counts every commit");
    aegis.assert.invariant(buffers[1].bytes.items.len == commits.len * kind.rawLen(), "one name per commit");
    aegis.assert.invariant(buffers[2].bytes.items.len == commits.len * (kind.rawLen() + 16), "one tree, two parents and a date per commit");
    aegis.assert.invariant(!options.generations or buffers[3].bytes.items.len == commits.len * 4, "one generation per commit, when written");
    aegis.assert.invariant(options.changed_paths == null or buffers[6].bytes.items.len == commits.len * 4, "one filter end per commit, when written");
    for (options.bases) |base| {
        if (base.kind != kind) return error.InvalidGraphInput;
        try buffers[8].add(base.raw());
    }
    var chunks: std.ArrayList(format.Chunk) = .empty;
    defer chunks.deinit(gpa);
    const ids = [_]*const [4]u8{ "OIDF", "OIDL", "CDAT", "GDA2", "GDO2", "EDGE", "BIDX", "BDAT", "BASE" };
    for (&buffers, ids, 0..) |*buffer, id, i| {
        const present = switch (i) {
            0, 1, 2 => true,
            3 => options.generations,
            4 => overflow_index > 0,
            5 => edge_index > 0,
            6, 7 => options.changed_paths != null,
            8 => options.bases.len != 0,
            else => unreachable,
        };
        if (present) try chunks.append(gpa, .{ .id = id, .bytes = buffer.bytes.items });
    }
    const header = [_]u8{ 'C', 'G', 'P', 'H', 1, if (kind == .sha1) 1 else 2, @intCast(chunks.items.len), @intCast(options.bases.len) };
    return format.encode(gpa, kind, &header, chunks.items);
}
