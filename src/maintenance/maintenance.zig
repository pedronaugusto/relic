//! Repository operations for commit-graphs, multi-pack indexes and reachability bitmaps.
//! Format encoding stays with each format; object traversal stays with the database.

const Self = @This();
const std = @import("std");
const aegis = @import("aegis");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const hash = @import("../hash/hash.zig");
const date = @import("../text.zig").date;
const fs = @import("../fs/fs.zig");
const object = @import("../object/object.zig");
const odb = @import("../odb/odb.zig");
const graph_mod = @import("../odb/commit_graph.zig");
const diff = @import("../diff/diff.zig");
const Oid = hash.Oid;
const revwalk_mod = @import("../walk/walk.zig");
const odb_open = @import("../odb/open.zig");
const sorting = @import("../sorting.zig");

/// Failures leave the old accelerator published and release this writer's locks.
pub const Error = odb.Error || graph_mod.Error || diff.Error || fs.LockError || fs.CommitError ||
    Io.Dir.SetTimestampsError || Io.Dir.CreateDirPathError || Io.Dir.DeleteFileError || Io.Dir.Iterator.Error || Io.Dir.StatFileError || error{ InvalidGraphInput, UnsupportedBloomVersion, InvalidBloomSettings, ShallowCommitGraph, CommitGraphCycle };

/// Git's split-chain merge modes.
pub const Split = enum { none, merge, no_merge, replace };

/// How a graph is gathered and published.
pub const CommitGraphOptions = struct {
    split: Split = .none,
    size_multiple: u32 = 2,
    max_commits: u32 = 0,
    /// Inactive layers at or before this time expire; null uses git's default, now.
    expire_time: ?Io.Timestamp = null,
    /// The time this write marks merged-out layers at, and expires from by
    /// default; `null` reads the real clock, as git reads `time(NULL)`.
    now: ?Io.Timestamp = null,
    generations: bool = true,
    changed_paths: ?graph_mod.bloom.Settings = null,
    /// `--max-new-filters`, `commitGraph.maxNewFilters`: at most this many
    /// changed-path filters computed, the commits taken by generation and
    /// then date, as git's `compute_bloom_filters` takes them; a filter the
    /// graph holds with the same settings is kept without counting, and a
    /// commit past the limit gets none. `null` computes every one.
    max_new_filters: ?u32 = null,
    /// Existing commits are retained, as in git without --split=replace.
    append: bool = true,
    /// How the files are synced; `null` as the database's `core.fsync`
    /// says for the commit-graph.
    sync: ?fs.Sync = null,
};

/// A filter `old` holds for `oid` with `settings`, which git keeps rather
/// than computes again.
fn heldFilter(old: ?*const graph_mod.Graph, oid: Oid, settings: graph_mod.bloom.Settings) graph_mod.Graph.Error!?[]const u8 {
    const graph = old orelse return null;
    const position = (try graph.find(oid)) orelse return null;
    const held = (try graph.changedPaths(position)) orelse return null;
    if (held.settings.version != settings.version or held.settings.hashes != settings.hashes or held.settings.bits_per_entry != settings.bits_per_entry) return null;
    return held.bytes;
}

/// With `max_new_filters`, the commits whose filters are computed: by
/// generation, then date, those the graph holds no filter for, up to the
/// limit. `null` when every one is.
fn newFilters(arena: Allocator, old: ?*const graph_mod.Graph, selected: []const GraphNode, options: CommitGraphOptions) Self.Error!?Oid.Set {
    const settings = options.changed_paths orelse return null;
    const limit = options.max_new_filters orelse return null;
    const order = try arena.dupe(GraphNode, selected);
    const by_generation = struct {
        fn less(generations: bool, a: GraphNode, b: GraphNode) bool {
            const ga = if (generations) a.generation else a.level;
            const gb = if (generations) b.generation else b.level;
            if (ga != gb) return ga < gb;
            return a.time < b.time;
        }
    }.less;
    try sorting.stable(GraphNode, arena, order, options.generations, by_generation);
    var chosen: Oid.Set = .empty;
    var computed: u32 = 0;
    for (order) |node| {
        if (computed >= limit) break;
        if ((try heldFilter(old, node.oid, settings)) != null) continue;
        try chosen.put(arena, node.oid, {});
        computed += 1;
    }
    return chosen;
}

const GraphNode = struct {
    oid: Oid,
    tree: Oid,
    parents: []const Oid,
    time: u64,
    level: u32 = 0,
    generation: u64 = 0,
    visiting: bool = false,

    fn byName(_: void, a: GraphNode, b: GraphNode) bool {
        return a.oid.order(b.oid) == .lt;
    }
};

/// How a published file's permissions are left: git's commit-graphs and
/// bitmaps read-only, its multi-pack index as the umask leaves it, each then
/// as `core.sharedRepository` asks.
const Mode = enum { read_only, umask };

fn publish(gpa: Allocator, io: Io, db: *const odb.Odb, dir: Io.Dir, path: []const u8, bytes: []const u8, sync: fs.Sync, mode: Mode) (Allocator.Error || fs.LockError || fs.CommitError)!void {
    var buffer: [8192]u8 = undefined;
    var lock = try fs.LockFile.open(gpa, io, dir, .{ .sub_path = path, .buffer = &buffer }, .{ .sync = sync, .shared = db.sharedPermissions(), .write_pid = db.lockfilePid() });
    defer lock.deinit(io);
    try lock.writeAll(bytes);
    try lock.commit(io);
    if (mode == .read_only) try fs.readOnlyObject(io, dir, path, db.sharedPermissions());
}

fn collectGraphNodes(arena: Allocator, io: Io, db: *odb.Odb, pending: *std.ArrayList(Oid), seen: *Oid.Set, nodes: *std.ArrayList(GraphNode)) Error!void {
    while (pending.pop()) |oid| {
        if ((try seen.getOrPut(arena, oid)).found_existing) continue;
        const found = try db.read(io, oid);
        defer db.allocator().free(found.bytes);
        if (found.type == .tag) {
            var tag = try object.Tag.parse(arena, db.objectFormat(), found.bytes);
            defer tag.deinit();
            try pending.append(arena, tag.target);
            continue;
        }
        if (found.type != .commit) continue;
        var commit = try object.Commit.parse(arena, db.objectFormat(), found.bytes);
        defer commit.deinit();
        if (commit.committer.when_secs < 0) return error.InvalidGraphInput;
        const parents = try arena.dupe(Oid, commit.parents);
        try nodes.append(arena, .{ .oid = oid, .tree = commit.tree, .parents = parents, .time = @intCast(commit.committer.when_secs) });
        try pending.appendSlice(arena, parents);
    }
}

/// Write the commits reachable from `tips`, including their parents, as git does.
/// A split write keeps the older layers until the chain file is atomically replaced.
/// A shallow database is refused because its absent parents cannot form a graph.
pub fn writeCommitGraph(gpa: Allocator, io: Io, db: *odb.Odb, tips: []const Oid, options: CommitGraphOptions) Self.Error!?Oid {
    // git's commit-graph write runs with replace refs off.
    const followed = db.pauseReplacements();
    defer db.resumeReplacements(followed);
    if (db.shallow.count() != 0) return error.ShallowCommitGraph;
    const dir = db.objectsDirectory();
    var old = try graph_mod.Graph.openUsable(gpa, io, dir, db.objectFormat());
    defer if (old) |*g| g.deinit();
    var arena_instance: std.heap.ArenaAllocator = .init(gpa);
    defer arena_instance.deinit();
    const arena = arena_instance.allocator();
    var nodes: std.ArrayList(GraphNode) = .empty;
    var seen: Oid.Set = .empty;
    var pending: std.ArrayList(Oid) = .empty;
    try pending.appendSlice(arena, tips);
    if (old) |*g| if (options.append and options.split != .replace) {
        for (0..g.count) |i| try pending.append(arena, try g.nameAt(@intCast(i)));
    };
    try collectGraphNodes(arena, io, db, &pending, &seen, &nodes);
    if (nodes.items.len == 0) return null;
    // Unique: `seen` collected each commit once.
    std.mem.sortUnstable(GraphNode, nodes.items, {}, GraphNode.byName);
    var by_name: Oid.Map(usize) = .empty;
    for (nodes.items, 0..) |node, i| try by_name.put(arena, node.oid, i);
    try computeGenerations(arena, nodes.items, &by_name);
    var retained: ?*const graph_mod.Graph = null;
    if (options.split != .none and options.split != .replace and options.append) {
        if (old) |*g| retained = g;
        var new_count = nodes.items.len - (if (retained) |g| g.count else @as(usize, 0));
        if (new_count == 0) return if (old) |*g| g.checksum() else null;
        if (options.split == .merge) while (retained) |g| {
            const multiple = if (options.size_multiple == 0) 2 else options.size_multiple;
            if (g.local_count > @as(u64, multiple) * new_count and (options.max_commits == 0 or new_count <= options.max_commits)) break;
            new_count += g.local_count;
            retained = g.base;
        };
    }
    const base_count = if (retained) |g| g.count else 0;
    var selected: std.ArrayList(GraphNode) = .empty;
    for (nodes.items) |node| {
        if (retained) |g| if (try g.find(node.oid)) |pos| {
            if (pos < base_count) continue;
        };
        try selected.append(arena, node);
    }
    var positions: Oid.Map(u32) = .empty;
    for (selected.items, 0..) |node, i| try positions.put(arena, node.oid, base_count + @as(u32, @intCast(i)));
    const anew = try newFilters(arena, if (old) |*g| g else null, selected.items, options);
    var inputs: std.ArrayList(graph_mod.WriteCommit) = .empty;
    for (selected.items) |node| {
        const parents = try arena.alloc(u32, node.parents.len);
        for (node.parents, parents) |parent, *position| position.* = positions.get(parent) orelse (if (retained) |g| try g.find(parent) else null) orelse return error.InvalidGraphInput;
        var changed: []const u8 = &.{};
        if (options.changed_paths) |settings| {
            if (try heldFilter(if (old) |*g| g else null, node.oid, settings)) |held| {
                changed = try arena.dupe(u8, held);
            } else if (anew == null or anew.?.contains(node.oid)) {
                const parent_tree: ?Oid = if (node.parents.len == 0) null else nodes.items[by_name.get(node.parents[0]).?].tree;
                var changes = try diff.tree(gpa, io, db, .{ .old = parent_tree, .new = node.tree }, .{});
                defer changes.deinit();
                const paths = try arena.alloc([]const u8, changes.items.len);
                for (changes.items, paths) |change, *path| path.* = change.path();
                changed = try graph_mod.bloom.build(arena, paths, settings);
            }
        }
        try inputs.append(arena, .{ .oid = node.oid, .tree = node.tree, .parents = parents, .time = node.time, .level = node.level, .generation = node.generation, .changed_paths = changed });
    }
    var bases: std.ArrayList(Oid) = .empty;
    var g = retained;
    while (g) |base| : (g = base.base) try bases.append(arena, base.checksum());
    std.mem.reverse(Oid, bases.items);
    const bytes = try graph_mod.encode(gpa, db.objectFormat(), inputs.items, .{ .generations = options.generations and (if (retained) |base| base.hasGenerations() else true), .changed_paths = options.changed_paths, .bases = bases.items });
    defer gpa.free(bytes);
    const checksum = Oid.fromCut(db.objectFormat(), bytes[bytes.len - db.objectFormat().rawLen() ..]);
    try fs.makeDirs(io, dir, "info", db.sharedPermissions());
    if (options.split == .none) {
        try publish(gpa, io, db, dir, "info/commit-graph", bytes, options.sync orelse db.settings().fsync.sync(.commit_graph), .read_only);
        try removeIfPresent(io, dir, "info/commit-graphs/commit-graph-chain");
    } else {
        try fs.makeDirs(io, dir, "info/commit-graphs", db.sharedPermissions());
        // Take the chain lock before writing layers. Its rename is the only
        // point at which a reader begins to see the new chain.
        var buffer: [8192]u8 = undefined;
        var chain_lock = try fs.LockFile.open(gpa, io, dir, .{ .sub_path = "info/commit-graphs/commit-graph-chain", .buffer = &buffer }, .{ .sync = options.sync orelse db.settings().fsync.sync(.commit_graph), .shared = db.sharedPermissions(), .write_pid = db.lockfilePid() });
        defer chain_lock.deinit(io);
        var hex_buffer: [hash.max_hex_len]u8 = undefined;
        if (retained) |base| {
            // A formerly monolithic graph becomes the first immutable layer.
            var bottom = base;
            while (bottom.base) |lower| bottom = lower;
            const name = try arena.print("info/commit-graphs/graph-{s}.graph", .{bottom.checksum().hex(&hex_buffer)});
            try publish(gpa, io, db, dir, name, bottom.bytes, options.sync orelse db.settings().fsync.sync(.commit_graph), .read_only);
        }
        const name = try arena.print("info/commit-graphs/graph-{s}.graph", .{checksum.hex(&hex_buffer)});
        try publish(gpa, io, db, dir, name, bytes, options.sync orelse db.settings().fsync.sync(.commit_graph), .read_only);
        try bases.append(arena, checksum);
        for (bases.items) |base| {
            try chain_lock.writeAll(base.hex(&hex_buffer));
            try chain_lock.print("{c}", .{'\n'});
        }
        try chain_lock.commit(io);
        try fs.readOnlyObject(io, dir, "info/commit-graphs/commit-graph-chain", db.sharedPermissions());
        try removeIfPresent(io, dir, "info/commit-graph");
    }
    try expireLayers(arena, io, dir, if (old) |*value| value else null, bases.items, checksum, options);
    return checksum;
}

/// Both generations of every commit in `nodes`: its topological level and
/// its corrected commit date, each one more than its parents' greatest,
/// without recursion: a long first-parent history costs a bounded heap
/// stack, not one machine stack frame per commit.
fn computeGenerations(arena: Allocator, nodes: []GraphNode, by_name: *const Oid.Map(usize)) Self.Error!void {
    var stack: std.ArrayList(usize) = .empty;
    for (nodes, 0..) |_, i| {
        if (nodes[i].level != 0) continue;
        try stack.append(arena, i);
        while (stack.items.len != 0) {
            const at = stack.items[stack.items.len - 1];
            const node = &nodes[at];
            node.visiting = true;
            var wait = false;
            var level: u32 = 1;
            var generation = @max(node.time, 1);
            for (node.parents) |parent_name| {
                const parent = &nodes[by_name.get(parent_name) orelse return error.InvalidGraphInput];
                if (parent.level == 0) {
                    if (parent.visiting) return error.CommitGraphCycle;
                    try stack.append(arena, by_name.get(parent_name).?);
                    wait = true;
                    break;
                }
                level = @max(level, @min(parent.level + 1, 0x3fff_ffff));
                generation = @max(generation, parent.generation + 1);
            }
            if (wait) continue;
            aegis.assert.invariant(level >= 1, "level >= 1");
            aegis.assert.invariant(generation >= 1, "generation >= 1");
            node.level = level;
            node.generation = generation;
            node.visiting = false;
            _ = stack.pop();
        }
    }
}

/// After a write: mark the layers of `old` the chain no longer names as
/// merged out now, as git does, and remove every inactive layer no newer
/// than `options.expire_time`. A future-dated file is kept.
fn expireLayers(arena: Allocator, io: Io, dir: Io.Dir, old: ?*const graph_mod.Graph, bases: []const Oid, checksum: Oid, options: CommitGraphOptions) Self.Error!void {
    // Git marks merged-out layers at this write's time, then expires
    // inactive layers no newer than expire_time. Keep future-dated files.
    const now = date.seconds(options.now orelse Io.Clock.real.now(io));
    const expiry = if (options.expire_time) |t| date.seconds(t) else now;
    const graph_dir = dir.openDir(io, "info/commit-graphs", .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    defer graph_dir.close(io);
    var hex: [hash.max_hex_len]u8 = undefined;
    if (options.split != .none) {
        var previous = old;
        while (previous) |layer| : (previous = layer.base) {
            var kept = false;
            for (bases) |base| if (base.eql(layer.checksum())) {
                kept = true;
                break;
            };
            if (kept) continue;
            const filename = try arena.print("graph-{s}.graph", .{layer.checksum().hex(&hex)});
            // A single `info/commit-graph` is no layer of the chain; std's
            // `setTimestamps` reports a missing file as no error it names.
            graph_dir.access(io, filename, .{}) catch |err| switch (err) {
                error.FileNotFound => continue,
                else => |e| return e,
            };
            fs.setTimestamps(io, graph_dir, filename, .{ .modify_timestamp = .{ .new = date.timestamp(now) } }) catch |err| switch (err) {
                error.FileNotFound => {},
                else => return err,
            };
        }
    }
    var iterator = graph_dir.iterate();
    while (try iterator.next(io)) |entry| {
        if (!std.mem.startsWith(u8, entry.name, "graph-") or !std.mem.endsWith(u8, entry.name, ".graph")) continue;
        const name = entry.name[6 .. entry.name.len - 6];
        var active = options.split != .none and std.mem.eql(u8, name, checksum.hex(&hex));
        for (bases) |base| if (options.split != .none and std.mem.eql(u8, name, base.hex(&hex))) {
            active = true;
            break;
        };
        if (active) continue;
        const stat = try graph_dir.statFile(io, entry.name, .{});
        const mtime = date.seconds(stat.mtime);
        if (mtime <= expiry) try removeIfPresent(io, graph_dir, entry.name);
    }
}

fn removeIfPresent(io: Io, dir: Io.Dir, path: []const u8) Io.Dir.DeleteFileError!void {
    dir.deleteFile(io, path) catch |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    };
}

const midx_mod = @import("../odb/midx.zig");
const pack_mod = @import("../odb/pack.zig");

/// A MIDX write's selection and reverse-order policy.
pub const MidxOptions = struct {
    preferred_pack: ?[]const u8 = null,
    reverse_index: bool = false,
    /// git's `--stdin-packs`: the packs, by base name (`pack-<name>`), the
    /// index covers, an earlier index's assignments not carried over;
    /// `null` takes every pack in the directory.
    packs: ?[]const []const u8 = null,
    /// Keep a previous bitmap until writeMidxBitmap publishes its replacement.
    keep_bitmaps: bool = false,
    /// How the files are synced; `null` as the database's `core.fsync`
    /// says for pack metadata.
    sync: ?fs.Sync = null,
};

const PackInputs = struct {
    arena: std.heap.ArenaAllocator,
    packs: []midx_mod.WritePack,
    fn deinit(inputs: *PackInputs) void {
        inputs.arena.deinit();
        inputs.* = undefined;
    }
};

fn readPackInputs(gpa: Allocator, io: Io, dir: Io.Dir, kind: hash.Kind, only: ?[]const []const u8) MidxError!PackInputs {
    var result: PackInputs = .{ .arena = .init(gpa), .packs = &.{} };
    errdefer result.deinit();
    const arena = result.arena.allocator();
    var packs: std.ArrayList(midx_mod.WritePack) = .empty;
    var iterator = dir.iterate();
    while (try iterator.next(io)) |entry| {
        // Any index, as git's `add_pack_to_midx` takes it: `maintenance`'s
        // loose-objects task names its packs `loose-<name>`.
        if (!std.mem.endsWith(u8, entry.name, ".idx")) continue;
        if (only) |names| for (names) |name| {
            if (std.mem.eql(u8, name, entry.name[0 .. entry.name.len - 4])) break;
        } else continue;
        var index = try pack_mod.Index.open(gpa, io, dir, entry.name, .{ .kind = kind, .max_bytes = 1 << 30 });
        defer index.deinit();
        const base = entry.name[0 .. entry.name.len - 4];
        const pack_path = try arena.print("{s}.pack", .{base});
        const stat = (try dir.statFile(io, pack_path, .{}));
        const objects = try arena.alloc(midx_mod.WriteEntry, index.count);
        for (objects, 0..) |*obj, i| obj.* = .{ .oid = try index.nameAt(@intCast(i)), .offset = try index.offsetAt(@intCast(i)) };
        try packs.append(arena, .{ .name = try arena.dupe(u8, entry.name), .mtime = @intCast(date.seconds(stat.mtime)), .entries = objects });
    }
    result.packs = try packs.toOwnedSlice(arena);
    return result;
}

/// Errors from selecting, publishing or expiring a multi-pack index.
pub const MidxError = odb.Error || midx_mod.Error || fs.LockError || fs.CommitError ||
    Io.Dir.Iterator.Error || Io.Dir.StatFileError || Io.Dir.DeleteFileError || error{ InvalidMidxInput, UnknownPreferredPack, EmptyPreferredPack };

/// Write the writable database's pack indexes into one MIDX. The digest names
/// a reachability bitmap; refreshing makes the database consult this index.
pub fn writeMidx(gpa: Allocator, io: Io, db: *odb.Odb, options: MidxOptions) Self.MidxError!?Oid {
    // git's multi-pack-index runs with replace refs off.
    const followed = db.pauseReplacements();
    defer db.resumeReplacements(followed);
    const dir = try db.objectsDirectory().openDir(io, "pack", .{ .iterate = true });
    defer dir.close(io);
    var inputs = try readPackInputs(gpa, io, dir, db.objectFormat(), options.packs);
    defer inputs.deinit();
    if (inputs.packs.len == 0) return null;
    // Existing MIDX entries have mtime zero in git's merge. New packs win
    // duplicates even when every filesystem timestamp falls in one second.
    if (try midx_mod.Index.openUsable(gpa, io, dir, db.objectFormat())) |value| {
        var old = value;
        defer old.deinit();
        const arena = inputs.arena.allocator();
        var unchanged = inputs.packs.len == old.pack_count;
        for (inputs.packs) |p| {
            var present = false;
            for (0..old.pack_count) |i| if (std.mem.eql(u8, old.packName(@intCast(i)).?, p.name[0 .. p.name.len - 4])) {
                present = true;
                break;
            };
            unchanged = unchanged and present;
        }
        if (unchanged and (!options.reverse_index or (old.count > 0 and try old.reverseAt(0) != null))) {
            if (!options.keep_bitmaps) {
                try clearMidxBitmaps(gpa, io, dir, null);
                try db.refresh(io);
            }
            return old.checksum();
        }
        var preferred_name = options.preferred_pack;
        if (preferred_name == null and options.reverse_index) {
            var oldest: ?usize = null;
            for (inputs.packs, 0..) |p, i| if (p.entries.len != 0 and (oldest == null or p.mtime < inputs.packs[oldest.?].mtime)) {
                oldest = i;
            };
            if (oldest) |i| preferred_name = inputs.packs[i].name;
        }
        // With the packs named, git copies nothing from the earlier index.
        if (options.packs == null) for (inputs.packs) |*p| {
            var old_position: ?u32 = null;
            for (0..old.pack_count) |i| if (std.mem.eql(u8, old.packName(@intCast(i)).?, p.name[0 .. p.name.len - 4])) {
                old_position = @intCast(i);
                break;
            };
            const pack_position = old_position orelse continue;
            p.previously_indexed = true;
            const preferred = if (preferred_name) |name| std.mem.startsWith(u8, name, p.name[0 .. p.name.len - 4]) else false;
            if (preferred) continue;
            var assigned: std.ArrayList(midx_mod.WriteEntry) = .empty;
            for (0..old.count) |i| {
                const located = try old.locate(@intCast(i));
                if (located.pack == pack_position) try assigned.append(arena, .{ .oid = try old.nameAt(@intCast(i)), .offset = located.offset });
            }
            p.entries = try assigned.toOwnedSlice(arena);
        };
    }
    const bytes = try midx_mod.encode(gpa, db.objectFormat(), inputs.packs, .{ .preferred_pack = options.preferred_pack, .reverse_index = options.reverse_index });
    defer gpa.free(bytes);
    const checksum = Oid.fromCut(db.objectFormat(), bytes[bytes.len - db.objectFormat().rawLen() ..]);
    try publish(gpa, io, db, dir, "multi-pack-index", bytes, options.sync orelse db.settings().fsync.sync(.pack_metadata), .umask);
    if (!options.keep_bitmaps) try clearMidxBitmaps(gpa, io, dir, null);
    try db.refresh(io);
    return checksum;
}

/// Remove packs to which the current MIDX assigns no objects, retaining .keep
/// and cruft (.mtimes) packs. This is git's separate expire step after repack.
pub fn expireMidx(gpa: Allocator, io: Io, db: *odb.Odb, sync: ?fs.Sync) Self.MidxError!u32 {
    // git's multi-pack-index runs with replace refs off.
    const followed = db.pauseReplacements();
    defer db.resumeReplacements(followed);
    const dir = try db.objectsDirectory().openDir(io, "pack", .{ .iterate = true });
    defer dir.close(io);
    // An index that does not read as one assigns nothing, so it is no
    // reason to remove a pack.
    var index = (try midx_mod.Index.openUsable(gpa, io, dir, db.objectFormat())) orelse return 0;
    defer index.deinit();
    const counts = try gpa.alloc(u32, index.pack_count);
    defer gpa.free(counts);
    @memset(counts, 0);
    for (0..index.count) |i| counts[(try index.locate(@intCast(i))).pack] += 1;
    var arena_instance: std.heap.ArenaAllocator = .init(gpa);
    defer arena_instance.deinit();
    const arena = arena_instance.allocator();
    var removed: u32 = 0;
    // Close this process's pack handles before removing files, also on Windows.
    for (counts, 0..) |count, i| {
        if (count != 0) continue;
        const name = index.packName(@intCast(i)) orelse return error.CorruptMultiPackIndex;
        // Only a pack this database has open, as git removes only the packs
        // it loaded: the index's word for a name is not enough to remove
        // files by.
        if (!ownsPack(db, name)) continue;
        const keep = try arena.print("{s}.keep", .{name});
        const cruft = try arena.print("{s}.mtimes", .{name});
        if (try existsFile(io, dir, keep) or try existsFile(io, dir, cruft)) continue;
        for ([_][]const u8{ ".pack", ".idx", ".rev", ".bitmap" }) |extension| {
            const path = try arena.print("{s}{s}", .{ name, extension });
            try removeIfPresent(io, dir, path);
        }
        removed += 1;
    }
    if (removed > 0) _ = try writeMidx(gpa, io, db, .{ .sync = sync });
    return removed;
}

/// Whether the database's own directory has the pack `name` open.
fn ownsPack(db: *const odb.Odb, name: []const u8) bool {
    const sources = db.state.sources.items;
    if (sources.len == 0) return false;
    for (sources[0].packs.items) |named| {
        if (std.mem.eql(u8, named.name, name)) return true;
    }
    return false;
}

fn existsFile(io: Io, dir: Io.Dir, path: []const u8) Io.Dir.AccessError!bool {
    dir.access(io, path, .{}) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    return true;
}

const bitmap_mod = @import("../odb/bitmap.zig");
const bitmap_store = @import("../odb/bitmap/reachability.zig");
const object_walk = @import("../walk/object/walk.zig");

/// How the optional bitmap extensions are written, with Git's defaults.
pub const BitmapOptions = struct {
    hash_cache: bool = true,
    /// Commits selected by pack.preferBitmapTips, supplied after ref-name matching.
    preferred_tips: []const Oid = &.{},
    lookup_table: bool = false,
    /// How the files are synced; `null` as the database's `core.fsync`
    /// says for pack metadata.
    sync: ?fs.Sync = null,
};
pub const BitmapError = Error || MidxError || revwalk_mod.Error || object_walk.Error || bitmap_mod.Error || bitmap_store.Error || error{ InvalidBitmapInput, BitmapNotClosed };

fn storedBitmap(gpa: Allocator, io: Io, db: *odb.Odb) BitmapError!?bitmap_store.Store {
    return bitmap_store.Store.open(gpa, io, db.objectsDirectory(), db.objectFormat()) catch |err| {
        if (odb_open.readRefusal(err)) return err;
        return null;
    };
}

const BitmapCommit = struct {
    oid: Oid,
    position: u32,
    time: i64,
    parents: usize,
    needed: bool,
    fn newer(_: void, a: BitmapCommit, b: BitmapCommit) bool {
        return a.time > b.time;
    }
    fn older(_: void, a: BitmapCommit, b: BitmapCommit) bool {
        return a.time < b.time;
    }
};

fn selectedCommits(arena: Allocator, candidates: []BitmapCommit) Allocator.Error![]BitmapCommit {
    try sorting.stable(BitmapCommit, arena, candidates, {}, BitmapCommit.newer);
    var selected: std.ArrayList(BitmapCommit) = .empty;
    if (candidates.len < 100) try selected.appendSlice(arena, candidates) else {
        var i: usize = 0;
        while (i < candidates.len) {
            const next: usize = if (i <= 100) 0 else if (i <= 20000) @min(i - 100, 100) else @max(@min(i - 20000, 5000), 100);
            if (i + next >= candidates.len) break;
            var chosen = candidates[i + next];
            for (candidates[i .. i + next + 1]) |candidate| {
                if (candidate.needed) {
                    chosen = candidate;
                    break;
                }
                if (candidate.parents > 1) chosen = candidate;
            }
            try selected.append(arena, chosen);
            i += next + 1;
        }
    }
    try sorting.stable(BitmapCommit, arena, selected.items, {}, BitmapCommit.older);
    return selected.items;
}

fn buildBitmap(gpa: Allocator, io: Io, db: *odb.Odb, checksum: Oid, names: []const Oid, reverse: []const u32, tips: []const Oid, options: BitmapOptions, midx_bitmap: bool, previous_bitmap: ?*const bitmap_store.Store) BitmapError![]u8 {
    var arena_instance: std.heap.ArenaAllocator = .init(gpa);
    defer arena_instance.deinit();
    const arena = arena_instance.allocator();
    var positions: Oid.Map(u32) = .empty;
    for (reverse, 0..) |pos, i| try positions.put(arena, names[pos], @intCast(i));
    var needed: Oid.Set = .empty;
    for (options.preferred_tips) |oid| try needed.put(arena, oid, {});
    const word_count = (names.len + 63) / 64;
    var types: [4][]u64 = undefined;
    for (&types) |*words| {
        words.* = try arena.alloc(u64, word_count);
        @memset(words.*, 0);
    }
    var previous_positions: ?[]u32 = null;
    if (previous_bitmap) |previous| {
        previous_positions = try arena.alloc(u32, previous.reverse.len);
        // Resolve names once, as Git's bitmap mapping does. Every selected
        // bitmap can then translate a bit with one array lookup.
        for (previous.reverse, 0..) |old_name_position, old_position| {
            const pos = positions.get(previous.names[old_name_position]) orelse std.math.maxInt(u32);
            previous_positions.?[old_position] = pos;
            if (pos == std.math.maxInt(u32)) continue;
            setBit(types[typeIndex(previous.typeAt(@intCast(old_position)))], pos);
        }
    }
    var candidates: std.ArrayList(BitmapCommit) = .empty;
    for (names) |oid| {
        const pos = positions.get(oid).?;
        var known = false;
        for (types) |words| known = known or bitmap_mod.isSet(words, pos);
        if (known) continue;
        const header = try db.readHeader(io, oid);
        setBit(types[typeIndex(header.type)], pos);
    }
    var name_positions: Oid.Map(u32) = .empty;
    for (names, 0..) |oid, i| try name_positions.put(arena, oid, @intCast(i));
    var walk = revwalk_mod.Walk.init(gpa, db);
    defer walk.deinit();
    for (tips) |tip_oid| {
        var oid = tip_oid;
        var depth: usize = 0;
        while ((try db.readHeader(io, oid)).type == .tag) {
            if (depth >= 16) return error.InvalidBitmapInput;
            const found = try db.read(io, oid);
            defer db.allocator().free(found.bytes);
            var tag = try object.Tag.parse(gpa, db.objectFormat(), found.bytes);
            defer tag.deinit();
            oid = tag.target;
            depth += 1;
        }
        if ((try db.readHeader(io, oid)).type == .commit) try walk.push(oid);
    }
    while (try walk.next(io)) |commit| {
        const pos = name_positions.get(commit.oid) orelse continue;
        try candidates.append(arena, .{ .oid = commit.oid, .position = pos, .time = commit.time, .parents = commit.parents.len, .needed = needed.contains(commit.oid) });
    }
    const selected = try selectedCommits(arena, candidates.items);
    var cache: Oid.Map([]const u64) = .empty;
    var entries: std.ArrayList(bitmap_mod.WriteCommit) = .empty;
    var pending: std.ArrayList(Oid) = .empty;
    for (selected) |candidate| {
        const words = try arena.alloc(u64, word_count);
        @memset(words, 0);
        var reused = false;
        if (previous_bitmap) |previous| if (try previous.reach(gpa, candidate.oid)) |old_words| {
            defer gpa.free(old_words);
            for (old_words, 0..) |word, i| {
                var remaining = word;
                while (remaining != 0) {
                    const old_position: u32 = @intCast(i * 64 + @ctz(remaining));
                    const pos = previous_positions.?[old_position];
                    if (pos == std.math.maxInt(u32)) return error.BitmapNotClosed;
                    setBit(words, pos);
                    remaining &= remaining - 1;
                }
            }
            reused = true;
        };
        if (!reused) try pending.append(arena, candidate.oid);
        try reachFrom(gpa, arena, io, db, &positions, &cache, &pending, words);
        try cache.put(arena, candidate.oid, words);
        try entries.append(arena, .{ .position = candidate.position, .words = words });
    }
    const hashes: ?[]u32 = if (options.hash_cache) try nameHashes(gpa, arena, io, db, names.len, &name_positions, tips, midx_bitmap, previous_bitmap) else null;
    return bitmap_mod.encode(gpa, db.objectFormat(), .{ .checksum = checksum, .types = .{ types[0], types[1], types[2], types[3] }, .commits = entries.items }, .{ .hash_cache = hashes, .lookup_table = options.lookup_table });
}

/// Set in `words` every object `pending` reaches that is not set yet, a
/// commit's reach taken whole from `cache` when it has one.
fn reachFrom(gpa: Allocator, arena: Allocator, io: Io, db: *odb.Odb, positions: *const Oid.Map(u32), cache: *const Oid.Map([]const u64), pending: *std.ArrayList(Oid), words: []u64) BitmapError!void {
    while (pending.pop()) |oid| {
        const pos = positions.get(oid) orelse return error.BitmapNotClosed;
        if (bitmap_mod.isSet(words, pos)) continue;
        if (cache.get(oid)) |previous| {
            for (words, previous) |*word, base| word.* |= base;
            continue;
        }
        setBit(words, pos);
        const header = try db.readHeader(io, oid);
        if (header.type == .blob) continue;
        const found = try db.read(io, oid);
        defer db.allocator().free(found.bytes);
        switch (header.type) {
            .commit => {
                var commit = try object.Commit.parse(gpa, db.objectFormat(), found.bytes);
                defer commit.deinit();
                // Parents run before trees, so a cached ancestor can
                // exclude its unchanged subtrees without reading them.
                try pending.append(arena, commit.tree);
                try pending.appendSlice(arena, commit.parents);
            },
            .tree => {
                var iterator = object.Tree.parse(db.objectFormat(), found.bytes).iterate();
                while (try iterator.next()) |entry| if (entry.mode != .gitlink) {
                    try pending.append(arena, entry.oid);
                };
            },
            .tag => {
                var tag = try object.Tag.parse(gpa, db.objectFormat(), found.bytes);
                defer tag.deinit();
                try pending.append(arena, tag.target);
            },
            .blob => unreachable,
        }
    }
}

/// The name-hash cache in bitmap order: carried from `previous_bitmap`
/// for a multi-pack bitmap, as git maps an earlier bitmap into its order,
/// and taken from the walk's path hints otherwise.
fn nameHashes(gpa: Allocator, arena: Allocator, io: Io, db: *odb.Odb, count: usize, name_positions: *const Oid.Map(u32), tips: []const Oid, midx_bitmap: bool, previous_bitmap: ?*const bitmap_store.Store) BitmapError![]u32 {
    const hashes = try arena.alloc(u32, count);
    @memset(hashes, 0);
    if (midx_bitmap) {
        // Git carries existing cache entries when mapping an earlier bitmap
        // into MIDX order; otherwise the MIDX writer has no path strings.
        if (previous_bitmap) |previous| {
            for (previous.names, 0..) |oid, i| if (name_positions.get(oid)) |pos| {
                hashes[pos] = previous.bitmap.nameHashAt(@intCast(i)) orelse 0;
            };
        }
    } else {
        var collected = try object_walk.missing(gpa, io, db, tips, .{ .exclude = &.{}, .use_bitmaps = false });
        defer collected.deinit();
        for (collected.entries) |entry| if (name_positions.get(entry.oid)) |pos| {
            hashes[pos] = bitmap_mod.nameHash(entry.hint);
        };
    }
    return hashes;
}

/// Which of a bitmap's four type bitmaps an object of type `t` is in.
fn typeIndex(t: object.Type) usize {
    return switch (t) {
        .commit => 0,
        .tree => 1,
        .blob => 2,
        .tag => 3,
    };
}

fn setBit(words: []u64, pos: u32) void {
    words[pos / 64] |= @as(u64, 1) << @as(u6, @intCast(pos % 64));
}

/// Write a reachability bitmap for an existing pack. The pack must contain the
/// entire history of every commit it holds, as Git's FULL_DAG flag requires.
pub const BitmapInputs = struct { pack_name: []const u8, tips: []const Oid };
pub const MidxBitmapInputs = struct { tips: []const Oid, midx_options: MidxOptions = .{} };

pub fn writePackBitmap(gpa: Allocator, io: Io, db: *odb.Odb, inputs: BitmapInputs, options: BitmapOptions) Self.BitmapError!void {
    // git's pack-objects runs with replace refs off.
    const followed = db.pauseReplacements();
    defer db.resumeReplacements(followed);
    const pack_name = inputs.pack_name;
    const tips = inputs.tips;
    if (std.mem.findAny(u8, pack_name, "/\\") != null or !std.mem.startsWith(u8, pack_name, "pack-")) return error.InvalidBitmapInput;
    const base = if (std.mem.endsWith(u8, pack_name, ".pack")) pack_name[0 .. pack_name.len - 5] else if (std.mem.endsWith(u8, pack_name, ".idx")) pack_name[0 .. pack_name.len - 4] else pack_name;
    const dir = try db.objectsDirectory().openDir(io, "pack", .{ .iterate = true });
    defer dir.close(io);
    const path = try gpa.print("{s}.idx", .{base});
    defer gpa.free(path);
    var index = try pack_mod.Index.open(gpa, io, dir, path, .{ .kind = db.objectFormat(), .max_bytes = 1 << 30 });
    defer index.deinit();
    const names = try gpa.alloc(Oid, index.count);
    defer gpa.free(names);
    const reverse = try gpa.alloc(u32, index.count);
    defer gpa.free(reverse);
    const offsets = try gpa.alloc(u64, index.count);
    defer gpa.free(offsets);
    for (names, reverse, offsets, 0..) |*oid, *pos, *offset, i| {
        oid.* = try index.nameAt(@intCast(i));
        pos.* = @intCast(i);
        offset.* = try index.offsetAt(@intCast(i));
    }
    pack_mod.sortByOffset(reverse, offsets);
    // The writer owns this data across any implicit database refresh.
    var previous = try storedBitmap(gpa, io, db);
    defer if (previous) |*value| value.deinit();
    const bytes = try buildBitmap(gpa, io, db, index.pack_checksum, names, reverse, tips, options, false, if (previous) |*value| value else null);
    defer gpa.free(bytes);
    const target = try gpa.print("{s}.bitmap", .{base});
    defer gpa.free(target);
    try publish(gpa, io, db, dir, target, bytes, options.sync orelse db.settings().fsync.sync(.pack_metadata), .read_only);
    try db.refresh(io);
}

/// Write a MIDX with RIDX and BTMP, then the bitmap named by its checksum.
pub fn writeMidxBitmap(gpa: Allocator, io: Io, db: *odb.Odb, inputs: MidxBitmapInputs, options: BitmapOptions) Self.BitmapError!?Oid {
    // git's multi-pack-index runs with replace refs off.
    const followed = db.pauseReplacements();
    defer db.resumeReplacements(followed);
    const tips = inputs.tips;
    const midx_options = inputs.midx_options;
    var write_options = midx_options;
    write_options.reverse_index = true;
    write_options.keep_bitmaps = true;
    const checksum = (try writeMidx(gpa, io, db, write_options)) orelse return null;
    // Git leaves an unchanged MIDX and its valid existing bitmap alone, even
    // when the writer's extension settings have changed since publication.
    var previous = try storedBitmap(gpa, io, db);
    defer if (previous) |*value| value.deinit();
    if (previous) |value| if (value.bitmap.checksum.eql(checksum)) return checksum;
    const dir = try db.objectsDirectory().openDir(io, "pack", .{ .iterate = true });
    defer dir.close(io);
    var index = (try midx_mod.Index.open(gpa, io, dir, db.objectFormat())).?;
    defer index.deinit();
    const names = try gpa.alloc(Oid, index.count);
    defer gpa.free(names);
    const reverse = try gpa.alloc(u32, index.count);
    defer gpa.free(reverse);
    for (names, reverse, 0..) |*oid, *pos, i| {
        oid.* = try index.nameAt(@intCast(i));
        pos.* = (try index.reverseAt(@intCast(i))).?;
    }
    const bytes = try buildBitmap(gpa, io, db, checksum, names, reverse, tips, options, true, if (previous) |*value| value else null);
    defer gpa.free(bytes);
    var hex: [hash.max_hex_len]u8 = undefined;
    const path = try gpa.print("multi-pack-index-{s}.bitmap", .{checksum.hex(&hex)});
    defer gpa.free(path);
    try publish(gpa, io, db, dir, path, bytes, options.sync orelse db.settings().fsync.sync(.pack_metadata), .read_only);
    try clearMidxBitmaps(gpa, io, dir, path);
    try db.refresh(io);
    return checksum;
}

/// Git's MIDX repack selection. Zero batch size selects all eligible packs;
/// a nonzero batch takes older packs whose estimated live size is below it.
pub const MidxRepackOptions = struct {
    batch_size: u64 = 0,
    pack_kept_objects: bool = false,
    pack: odb.PackOptions = .{},
    /// How the files are synced; `null` as the database's `core.fsync`
    /// says for pack metadata.
    sync: ?fs.Sync = null,
};

/// Repack objects assigned to at least two eligible MIDX packs. Old packs stay
/// until expireMidx, matching git's separate repack and expire subcommands.
pub fn repackMidx(gpa: Allocator, io: Io, db: *odb.Odb, options: MidxRepackOptions) Self.MidxError!?pack_mod.WriteReport {
    // git's multi-pack-index runs with replace refs off.
    const followed = db.pauseReplacements();
    defer db.resumeReplacements(followed);
    const dir = try db.objectsDirectory().openDir(io, "pack", .{ .iterate = true });
    defer dir.close(io);
    var index = (try midx_mod.Index.openUsable(gpa, io, dir, db.objectFormat())) orelse return null;
    defer index.deinit();
    var inputs = try readPackInputs(gpa, io, dir, db.objectFormat(), null);
    defer inputs.deinit();
    const arena = inputs.arena.allocator();
    const referenced = try arena.alloc(u32, index.pack_count);
    @memset(referenced, 0);
    for (0..index.count) |i| referenced[(try index.locate(@intCast(i))).pack] += 1;
    const eligible = try arena.alloc(bool, index.pack_count);
    @memset(eligible, false);
    const sizes = try arena.alloc(u64, index.pack_count);
    @memset(sizes, 0);
    const mtimes = try arena.alloc(i64, index.pack_count);
    @memset(mtimes, 0);
    for (0..index.pack_count) |i| {
        const base = index.packName(@intCast(i)) orelse return error.CorruptMultiPackIndex;
        const keep = try arena.print("{s}.keep", .{base});
        const cruft = try arena.print("{s}.mtimes", .{base});
        if ((!options.pack_kept_objects and try existsFile(io, dir, keep)) or try existsFile(io, dir, cruft)) continue;
        const path = try arena.print("{s}.pack", .{base});
        const stat = try dir.statFile(io, path, .{});
        for (inputs.packs) |p| if (std.mem.eql(u8, p.name[0 .. p.name.len - 4], base) and p.entries.len != 0) {
            eligible[i] = true;
            mtimes[i] = p.mtime;
            const fraction = (@as(u64, referenced[i]) << 14) / p.entries.len;
            sizes[i] = ((fraction * stat.size) + (1 << 13)) >> 14;
            break;
        };
    }
    const order = try arena.alloc(u32, index.pack_count);
    for (order, 0..) |*p, i| p.* = @intCast(i);
    // Ties broken by index: a total order, so the unstable sort keeps no choice.
    std.mem.sortUnstable(u32, order, mtimes, struct {
        fn before(times: []const i64, a: u32, b: u32) bool {
            if (times[a] != times[b]) return times[a] < times[b];
            return a < b;
        }
    }.before);
    const selected = try arena.alloc(bool, index.pack_count);
    @memset(selected, false);
    var total: u64 = 0;
    var count_packs: usize = 0;
    for (order) |p| {
        if (options.batch_size != 0 and total >= options.batch_size) break;
        if (!eligible[p] or (options.batch_size != 0 and sizes[p] >= options.batch_size)) continue;
        selected[p] = true;
        count_packs += 1;
        total = std.math.add(u64, total, sizes[p]) catch std.math.maxInt(u64);
    }
    if (count_packs <= 1) return null;
    var entries: std.ArrayList(odb.PackEntry) = .empty;
    for (0..index.count) |i| if (selected[(try index.locate(@intCast(i))).pack]) {
        try entries.append(arena, .{ .oid = try index.nameAt(@intCast(i)), .in_pack = true });
    };
    const written = try db.writePack(io, dir, entries.items, options.pack);
    try db.refresh(io);
    _ = try writeMidx(gpa, io, db, .{ .sync = options.sync });
    return written;
}

const repo_mod = @import("../repo/repo.zig");
const config_mod = @import("../config/config.zig");

/// Failures while applying a repository's accelerator configuration.
pub const MaintenanceError = BitmapError || repo_mod.Error || config_mod.ValueError || error{UnsupportedGenerationVersion};

/// The purpose selects Git's writeCommitGraph key and default: `gc` and
/// `fetch` by their settings, `maintenance` (its commit-graph task, git's
/// `commit-graph write --split --reachable`) under `core.commitGraph`.
pub const Maintenance = enum { gc, fetch, maintenance };

/// The commit every ref names, peeled, in the caller's `gpa`: what a
/// reachability bitmap and the commit graph start from.
pub fn repositoryTips(gpa: Allocator, io: Io, repo: *repo_mod.Repository) repo_mod.Error![]Oid {
    var listed = try repo.refStore().list(gpa, io, "refs/");
    defer listed.deinit();
    var tips: std.ArrayList(Oid) = .empty;
    errdefer tips.deinit(gpa);
    for (listed.entries) |entry| {
        const oid = switch (entry.target) {
            .direct => |oid| oid,
            .symbolic => blk: {
                const resolved = (try repo.refStore().resolve(gpa, io, entry.name)) orelse continue;
                defer gpa.free(resolved.name);
                break :blk resolved.oid;
            },
        };
        const peeled = try repo.peel(io, oid);
        if ((try repo.objectDatabase().readHeader(io, peeled)).type == .commit) try tips.append(gpa, peeled);
    }
    return tips.toOwnedSlice(gpa);
}

/// Apply gc.writeCommitGraph (default true) or fetch.writeCommitGraph (default false).
/// Fetch uses split chains; gc publishes a full graph. A shallow repository is skipped,
/// as Git skips it. gc and fetch write none while replace refs are in use, as git's
/// `commit_graph_compatible` refuses in their process; the maintenance task runs
/// `commit-graph write`, which reads with replace refs off and records the parents
/// the commits carry.
pub fn writeConfiguredCommitGraph(gpa: Allocator, io: Io, repo: *repo_mod.Repository, purpose: Maintenance) Self.MaintenanceError!?Oid {
    const config = repo.configuration();
    switch (purpose) {
        .gc => if (!try config.getBool("gc.writecommitgraph", true)) return null,
        .fetch => if (!try config.getBool("fetch.writecommitgraph", false)) return null,
        .maintenance => if (!try config.getBool("core.commitgraph", true)) return null,
    }
    if (purpose != .maintenance and try repo.objectDatabase().replacing(io)) return null;
    // `commit-graph write` names its tips with replace refs off too.
    const followed = repo.objectDatabase().pauseReplacements();
    defer repo.objectDatabase().resumeReplacements(followed);
    if (repo.objectDatabase().shallow.count() != 0) return null;
    const generation_version = try config.getInt(c_int, "commitgraph.generationversion", 2);
    if (generation_version != 1 and generation_version != 2) return error.UnsupportedGenerationVersion;
    const tips = try repositoryTips(gpa, io, repo);
    defer gpa.free(tips);
    // `commitGraph.changedPathsVersion`, else -1, or 0 when
    // `commitGraph.readChangedPaths` is false: git's repo settings. A
    // version it does not know writes no graph, as git only warns.
    const version: i64 = if (config.has("commitgraph.changedpathsversion"))
        try config.getInt(c_int, "commitgraph.changedpathsversion", -1)
    else if (try config.getBool("commitgraph.readchangedpaths", true)) -1 else 0;
    if (version < -1 or version > 2) return null;
    var settings: ?graph_mod.bloom.Settings = null;
    // Version 0 reads no filters, so none is carried into the new graph.
    if (version != 0) {
        var old = try graph_mod.Graph.openUsable(gpa, io, repo.objectDatabase().objectsDirectory(), repo.objectFormat());
        defer if (old) |*g| g.deinit();
        if (old) |*g| if (g.count > 0) if (try g.changedPaths(g.count - 1)) |filter| {
            settings = filter.settings;
        };
    }
    // `commit-graph write`, which the maintenance task runs, reads
    // `commitGraph.changedPaths` and `commitGraph.maxNewFilters`; gc's and
    // fetch's writes do not.
    var max_new_filters: ?u32 = null;
    if (purpose == .maintenance) {
        if (settings == null and try config.getBool("commitgraph.changedpaths", false)) settings = .{};
        const limit = try config.getInt(c_int, "commitgraph.maxnewfilters", -1);
        if (limit >= 0) max_new_filters = std.math.cast(u32, limit) orelse std.math.maxInt(u32);
    }
    // The version is the configuration's unless it is -1; git writes 2
    // when it is 2 and 1 for anything else.
    if (settings) |*value| {
        if (version != -1) value.version = @intCast(version);
        value.version = if (value.version == 2) 2 else 1;
    }
    return writeCommitGraph(gpa, io, repo.objectDatabase(), tips, .{ .split = if (purpose == .gc) .none else .merge, .generations = generation_version == 2, .changed_paths = settings, .max_new_filters = max_new_filters });
}

fn clearMidxBitmaps(gpa: Allocator, io: Io, dir: Io.Dir, keep: ?[]const u8) MidxError!void {
    _ = gpa;
    var iterator = dir.iterate();
    while (try iterator.next(io)) |entry| {
        if (!std.mem.startsWith(u8, entry.name, "multi-pack-index-") or !std.mem.endsWith(u8, entry.name, ".bitmap")) continue;
        if (keep) |name| if (std.mem.eql(u8, name, entry.name)) continue;
        try removeIfPresent(io, dir, entry.name);
    }
}
