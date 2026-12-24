//! Which objects one side has that the other lacks, and whether a set of
//! tips is whole.
//!
//! A push sends, and a fetch from a repository on this machine copies, the
//! objects reachable from what is wanted and not from what the other side
//! already has: `git rev-list --objects <want> --not <have>`. The commits
//! are walked newest first from both sets at once, each side's flag carried
//! down to the parents, and the walk stops once nothing left to walk can
//! still be wanted. The trees of the had commits right below the wanted ones
//! are then marked had along the paths where a wanted commit differs, so a
//! file that did not change is not sent again. It is git's own
//! approximation, `pack-objects --sparse`'s, which `pack.useSparse` has on
//! by default, and it has git's cost, which is the commits and trees between
//! the two sides and not the whole history, nor the whole of a tree: what
//! the other side holds elsewhere, a file moved or taken from another
//! branch, is sent again.
//!
//! After a pack arrives, the tips it was fetched for are checked to be
//! whole: every object below them read, as far as the new pack reaches,
//! and every object outside it asked for by name. What the repository
//! already held is taken to be whole, which is the assumption git's own
//! check after a fetch makes.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const hash = @import("../../hash/hash.zig");
const object = @import("../../object/object.zig");
const odb_mod = @import("../../odb/odb.zig");
const pack = @import("../../odb/pack.zig");
const rev_walk = @import("../walk.zig");
const object_filter = @import("filter.zig");
const bitmap = @import("../../odb/bitmap.zig");
const index_pack = @import("../../odb/index_pack.zig");
const reachability = @import("../../odb/bitmap/reachability.zig");

const Oid = hash.Oid;
const Odb = odb_mod.Odb;

/// Errors from walking objects.
pub const Error = @import("walk/filter.zig").Error;

const flag_uninteresting: u8 = 1;
const flag_seen: u8 = 2;
const flag_popped: u8 = 4;

const Node = struct {
    flags: u8 = 0,
    time: i64 = 0,
    parents: []const Oid = &.{},
    tree: Oid,
    loaded: bool = false,
};

const Queued = struct {
    time: i64,
    oid: Oid,

    fn newerFirst(_: void, a: Queued, b: Queued) std.math.Order {
        if (a.time != b.time) return std.math.order(b.time, a.time);
        return a.oid.order(b.oid);
    }
};

/// Every object reachable from `include` and not from `exclude`, in `db`,
/// each with the path it was found at as its delta hint. A name in
/// `exclude` that `db` does not hold is passed over, and so is one below
/// it: it is the other side's, and says nothing about this one.
/// What a server's pack leaves out: git's `--filter` specs.
pub const Filter = @import("walk/filter.zig").Filter;

/// How `missing` walks.
pub const MissingOptions = struct {
    exclude: []const Oid = &.{},
    /// Disable the optional accelerator for a traversal that supplies writer hints.
    use_bitmaps: bool = true,
    /// Commits whose parents are not followed: a shallow clone's boundary,
    /// as the server draws it for one request.
    boundary: ?*const Oid.Set = null,
    /// What is left out. An object named in `include` is kept whatever the
    /// filter says, as git keeps one.
    filter: Filter = .none,
    /// git's `ignore_missing_links`: a commit, tree or tag that is not
    /// there, named or reached, is passed over rather than an error. What
    /// `prune` walks from its recent objects.
    ignore_missing_links: bool = false,
    /// What a partial clone's promisor remotes can send again: git's
    /// `--exclude-promisor-objects`, as far as it goes for what is not
    /// here. An object of these that `db` lacks is passed over, and
    /// neither listed nor fetched.
    promised: ?*const Oid.Set = null,
    /// Whether the trees of the had commits right below the wanted ones are
    /// read whole, so that nothing they hold is listed at another path
    /// either: git's plain `rev-list --objects`. Without it they are read
    /// where a wanted tree differs, as `pack-objects --sparse` reads them,
    /// and a file copied out of a directory that did not change is listed.
    whole_edges: bool = false,
};

/// `missing`, walked with `options`.
pub fn missing(gpa: Allocator, io: Io, db: *Odb, include: []const Oid, options: MissingOptions) Error!Odb.Collected {
    const exclude = options.exclude;
    if (options.use_bitmaps and options.boundary == null and options.filter == .none and !options.ignore_missing_links) {
        if (try bitmapDifference(gpa, io, db, include, exclude)) |result| {
            defer gpa.free(result.words);
            var collected: Odb.Collected = .{ .arena = .init(gpa), .entries = &.{} };
            errdefer collected.deinit();
            const arena = collected.arena.allocator();
            var entries: std.ArrayList(odb_mod.PackEntry) = .empty;
            for (result.words, 0..) |word, i| {
                var remaining = word;
                while (remaining != 0) {
                    const pos: u32 = @intCast(i * 64 + @ctz(remaining));
                    const name_position = result.store.reverse[pos];
                    try entries.append(arena, .{ .oid = result.store.names[name_position], .hint_hash = result.store.bitmap.nameHashAt(name_position), .in_pack = true });
                    remaining &= remaining - 1;
                }
            }
            collected.entries = try entries.toOwnedSlice(arena);
            db.stats.bitmap_hits += 1;
            return collected;
        }
    }
    var walk: Walk = .{
        .gpa = gpa,
        .io = io,
        .db = db,
        .arena = .init(gpa),
        .boundary = options.boundary,
        .ignore_missing = options.ignore_missing_links,
        .promised = options.promised,
    };
    defer walk.deinit();
    var collected: Odb.Collected = .{ .arena = .init(gpa), .entries = &.{} };
    errdefer collected.arena.deinit();
    const out_arena = collected.arena.allocator();

    // git's `is_repository_shallow`: the walk may end above what is had.
    const shallow = db.shallow.count() != 0 or if (options.boundary) |b| b.count() != 0 else false;
    // The had commits named, where they are the edge.
    var edges: std.ArrayList(Oid) = .empty;
    defer edges.deinit(gpa);
    var entries: std.ArrayList(odb_mod.PackEntry) = .empty;
    defer entries.deinit(gpa);
    // Trees and blobs asked for by name, in the order asked.
    var pending: std.ArrayList(Oid) = .empty;
    defer pending.deinit(gpa);

    // The tags a had name goes through, had as it is.
    var tags: std.ArrayList(Oid) = .empty;
    defer tags.deinit(gpa);
    for (exclude) |tip| {
        if (!try db.exists(io, tip)) continue;
        tags.clearRetainingCapacity();
        const reached: ?Walk.Peeled = walk.peel(tip, &tags) catch |err| switch (err) {
            // git passes over a tag that is had and whose target is not here.
            error.ObjectNotFound => null,
            else => |e| return e,
        };
        for (tags.items) |tag| try walk.had.put(gpa, tag, {});
        const peeled = reached orelse continue;
        switch (peeled.type) {
            .commit => {
                try walk.enqueue(peeled.oid, flag_uninteresting);
                if (shallow) try edges.append(gpa, peeled.oid);
            },
            .tree => try walk.markTreeHad(peeled.oid),
            .blob => try walk.had.put(gpa, peeled.oid, {}),
            .tag => unreachable,
        }
    }
    for (include) |tip| try walk.include(tip, &entries, &pending);

    const commits = try walk.walkCommits();
    defer gpa.free(commits);

    // What the other side has matters only beside something wanted.
    if (commits.len != 0 or pending.items.len != 0) {
        // git's `edge_hint_aggressive`: the edge is what is named.
        for (edges.items) |oid| try walk.markTreeHad(walk.nodes.getPtr(oid).?.tree);
        try walk.markEdges(commits, options.whole_edges);
    }

    if (options.filter != .none) {
        // Filtered: object for object as git's filters choose.
        var pairs: std.ArrayList(object_filter.CommitTree) = .empty;
        defer pairs.deinit(gpa);
        for (commits) |oid| {
            const node = walk.nodes.getPtr(oid).?;
            if (node.flags & flag_uninteresting != 0) continue;
            try pairs.append(gpa, .{ .oid = oid, .tree = node.tree });
        }
        try object_filter.collect(gpa, io, db, &entries, .{ .arena = out_arena, .filter = options.filter, .commits = pairs.items, .pending = pending.items, .named = &walk.named, .had = &walk.had, .promised = options.promised });
        collected.entries = try out_arena.dupe(odb_mod.PackEntry, entries.items);
        return collected;
    }
    for (commits) |oid| {
        const node = walk.nodes.getPtr(oid).?;
        if (node.flags & flag_uninteresting != 0) continue;
        try entries.append(gpa, .{ .oid = oid });
        try walk.addTree(out_arena, node.tree, "", &entries);
    }
    for (pending.items) |oid| {
        if ((try db.readHeader(io, oid)).type == .tree) {
            try walk.addTree(out_arena, oid, "", &entries);
        } else {
            if (walk.had.contains(oid) or walk.added.contains(oid)) continue;
            try walk.added.put(gpa, oid, {});
            try entries.append(gpa, .{ .oid = oid });
        }
    }

    collected.entries = try out_arena.dupe(odb_mod.PackEntry, entries.items);
    return collected;
}

const Walk = struct {
    gpa: Allocator,
    io: Io,
    db: *Odb,
    arena: std.heap.ArenaAllocator,
    nodes: Oid.Map(Node) = .empty,
    queue: std.PriorityQueue(Queued, void, Queued.newerFirst) = .empty,
    /// Commits in the queue that are still wanted.
    wanted_queued: usize = 0,
    /// Tags, trees and blobs the other side is known to have.
    had: Oid.Set = .empty,
    /// Objects already listed, and those passed over as `absent`.
    added: Oid.Set = .empty,
    /// Objects named in `include`, which no filter leaves out.
    named: Oid.Set = .empty,
    boundary: ?*const Oid.Set = null,
    /// `MissingOptions.ignore_missing_links`.
    ignore_missing: bool = false,
    /// `MissingOptions.promised`.
    promised: ?*const Oid.Set = null,

    fn deinit(w: *Walk) void {
        w.nodes.deinit(w.gpa);
        w.queue.deinit(w.gpa);
        w.had.deinit(w.gpa);
        w.added.deinit(w.gpa);
        w.named.deinit(w.gpa);
        w.arena.deinit();
        w.* = undefined;
    }

    const Peeled = struct { oid: Oid, type: object.Type };

    /// Whether `oid` is what a promisor remote keeps, and not here.
    fn absent(w: *Walk, oid: Oid) Error!bool {
        return object_filter.keptElsewhere(w.io, w.db, w.promised, oid);
    }

    /// Follow tags to what they name, noting each tag on the way; `null`
    /// where that is `absent`.
    fn peel(w: *Walk, start: Oid, tags: *std.ArrayList(Oid)) Error!?Peeled {
        var current = start;
        var depth: u8 = 0;
        while (depth < 16) : (depth += 1) {
            if (try w.absent(current)) return null;
            const header = try w.db.readHeader(w.io, current);
            if (header.type != .tag) return .{ .oid = current, .type = header.type };
            try tags.append(w.gpa, current);
            const found = try w.db.read(w.io, current);
            defer w.db.allocator().free(found.bytes);
            var tag = try object.Tag.parse(w.gpa, w.db.objectFormat(), found.bytes);
            defer tag.deinit();
            current = tag.target;
        }
        return error.UnexpectedObjectType;
    }

    /// Take `tip` in as wanted: each tag on the way listed, a commit
    /// queued, a tree or blob put in `pending`; with `ignore_missing`, a
    /// tip that is not there, or a tag whose target is not, ends there.
    fn include(w: *Walk, tip: Oid, entries: *std.ArrayList(odb_mod.PackEntry), pending: *std.ArrayList(Oid)) Error!void {
        var tags: std.ArrayList(Oid) = .empty;
        defer tags.deinit(w.gpa);
        const peeled: ?Peeled = w.peel(tip, &tags) catch |err| switch (err) {
            error.ObjectNotFound => if (w.ignore_missing) null else return err,
            else => |e| return e,
        };
        for (tags.items) |tag| {
            if (w.had.contains(tag) or w.added.contains(tag)) continue;
            try w.added.put(w.gpa, tag, {});
            try entries.append(w.gpa, .{ .oid = tag });
        }
        const found = peeled orelse return;
        switch (found.type) {
            .commit => {
                // Asked for by name: sent whatever the filter says, as git
                // sends a wanted commit under `object:type=blob`.
                try w.named.put(w.gpa, found.oid, {});
                try w.enqueue(found.oid, 0);
            },
            .tree, .blob => {
                // Asked for by name: sent whatever the filter says.
                try w.named.put(w.gpa, found.oid, {});
                try pending.append(w.gpa, found.oid);
            },
            .tag => unreachable,
        }
    }

    fn load(w: *Walk, oid: Oid) Error!*Node {
        const gop = try w.nodes.getOrPut(w.gpa, oid);
        if (!gop.found_existing) gop.value_ptr.* = .{ .tree = .zero(w.db.objectFormat()) };
        const node = gop.value_ptr;
        if (node.loaded) return node;
        const found = try w.db.read(w.io, oid);
        defer w.db.allocator().free(found.bytes);
        if (found.type != .commit) return error.UnexpectedObjectType;
        var commit = try object.Commit.parse(w.gpa, w.db.objectFormat(), found.bytes);
        defer commit.deinit();
        // `load` may have grown the map; the pointer is taken again.
        const again = w.nodes.getPtr(oid).?;
        again.time = commit.committer.when_secs;
        const on_boundary = if (w.boundary) |b| b.contains(oid) else false;
        again.parents = if (on_boundary) &.{} else try w.arena.allocator().dupe(Oid, rev_walk.parentsOf(w.db, oid, commit.parents));
        again.tree = commit.tree;
        again.loaded = true;
        return again;
    }

    fn enqueue(w: *Walk, oid: Oid, flags: u8) Error!void {
        const node = try w.load(oid);
        if (node.flags & flag_seen != 0) {
            if (flags & flag_uninteresting != 0) try w.markUninteresting(oid);
            return;
        }
        node.flags |= flag_seen | flags;
        if (node.flags & flag_uninteresting == 0) w.wanted_queued += 1;
        try w.queue.push(w.gpa, .{ .time = node.time, .oid = oid });
    }

    /// Mark a commit had, and every commit below it the walk has already
    /// been through.
    fn markUninteresting(w: *Walk, start: Oid) Error!void {
        var stack: std.ArrayList(Oid) = .empty;
        defer stack.deinit(w.gpa);
        try stack.append(w.gpa, start);
        while (stack.pop()) |oid| {
            try w.io.checkCancel();
            const node = w.nodes.getPtr(oid) orelse continue;
            if (node.flags & flag_uninteresting != 0) continue;
            node.flags |= flag_uninteresting;
            if (node.flags & flag_seen != 0 and node.flags & flag_popped == 0) w.wanted_queued -= 1;
            if (node.flags & flag_popped != 0) {
                for (node.parents) |parent| try stack.append(w.gpa, parent);
            }
        }
    }

    /// Take commits newest first until nothing queued is still wanted.
    /// Returns the wanted ones in the order taken; one marked had later is
    /// left for the caller to skip.
    ///
    /// git's `limit_list`: a had commit ends the walk only once nothing
    /// queued is still wanted, nothing queued is as new as the last wanted
    /// commit, and five more have been taken. Commit dates are not
    /// ordered — two made in one second tie, and clocks drift — and the
    /// five are what lets a had commit reach one taken as wanted before it
    /// and mark it had after all.
    fn walkCommits(w: *Walk) Error![]Oid {
        const slop_default = 5;
        var out: std.ArrayList(Oid) = .empty;
        errdefer out.deinit(w.gpa);
        var slop: usize = slop_default;
        var last_wanted: i64 = std.math.maxInt(i64);
        if (w.wanted_queued == 0) return out.toOwnedSlice(w.gpa);
        while (w.queue.pop()) |item| {
            try w.io.checkCancel();
            const node = w.nodes.getPtr(item.oid).?;
            node.flags |= flag_popped;
            const uninteresting = node.flags & flag_uninteresting != 0;
            if (!uninteresting) w.wanted_queued -= 1;
            const time = node.time;
            const parents = node.parents;
            for (parents) |parent| {
                if (try w.absent(parent)) continue;
                w.enqueue(parent, if (uninteresting) flag_uninteresting else 0) catch |err| switch (err) {
                    // git's `process_parents` passes over a parent missing
                    // below what is had: nothing there is wanted.
                    error.ObjectNotFound => if (!uninteresting and !w.ignore_missing) return err,
                    else => |e| return e,
                };
            }
            if (uninteresting) {
                const next = w.queue.peek() orelse break;
                if (last_wanted <= next.time or w.wanted_queued != 0) {
                    slop = slop_default;
                } else {
                    slop -= 1;
                    if (slop == 0) break;
                }
                continue;
            }
            try out.append(w.gpa, item.oid);
            last_wanted = time;
        }
        return out.toOwnedSlice(w.gpa);
    }

    /// Mark a tree and everything below it had.
    fn markTreeHad(w: *Walk, root: Oid) Error!void {
        var stack: std.ArrayList(Oid) = .empty;
        defer stack.deinit(w.gpa);
        try stack.append(w.gpa, root);
        while (stack.pop()) |oid| {
            try w.io.checkCancel();
            if (w.had.contains(oid)) continue;
            try w.had.put(w.gpa, oid, {});
            if (try w.absent(oid)) continue;
            const found = w.db.read(w.io, oid) catch |err| switch (err) {
                error.ObjectNotFound => continue,
                else => |e| return e,
            };
            defer w.db.allocator().free(found.bytes);
            if (found.type != .tree) continue;
            var entries = object.Tree.parse(w.db.objectFormat(), found.bytes).iterate();
            while (try entries.next()) |entry| {
                switch (entry.mode) {
                    .tree => try stack.append(w.gpa, entry.oid),
                    .gitlink => {},
                    else => try w.had.put(w.gpa, entry.oid, {}),
                }
            }
        }
    }

    /// git's `mark_edges_uninteresting`: of what the walk took, `commits`,
    /// and the had commits right below them, mark had what the had trees
    /// hold, all of it when `whole`, and otherwise, as git does when
    /// `sparse`, at the paths where a wanted tree is another: a had tree no
    /// path leads to is not read. It comes after every other `markTreeHad`,
    /// which takes a tree marked had for one marked whole.
    fn markEdges(w: *Walk, commits: []const Oid, whole: bool) Error!void {
        var arena: std.heap.ArenaAllocator = .init(w.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        var roots: Oid.Set = .empty;
        for (commits) |oid| {
            try w.io.checkCancel();
            const node = w.nodes.getPtr(oid).?;
            if (node.flags & flag_uninteresting != 0) try w.markEdge(node.tree, whole);
            try roots.put(a, node.tree, {});
            for (node.parents) |parent| {
                const below = w.nodes.getPtr(parent) orelse continue;
                if (!below.loaded or below.flags & flag_uninteresting == 0) continue;
                try w.markEdge(below.tree, whole);
                try roots.put(a, below.tree, {});
            }
        }
        if (whole) return;
        var paths: std.ArrayList(Oid.Set) = .empty;
        try paths.append(a, roots);
        while (paths.pop()) |trees| try w.markPath(a, trees, &paths);
    }

    /// Mark the root tree of a had commit, and with `whole` what is below it.
    fn markEdge(w: *Walk, tree: Oid, whole: bool) Error!void {
        if (whole) try w.markTreeHad(tree) else try w.had.put(w.gpa, tree, {});
    }

    /// Mark what the had ones of `trees`, the trees found at one path, hold,
    /// and add the trees at each path below to `paths`. Trees that are all
    /// had, or none of them, have nothing to tell apart.
    fn markPath(w: *Walk, a: Allocator, trees: Oid.Set, paths: *std.ArrayList(Oid.Set)) Error!void {
        var had: usize = 0;
        var counted = trees.keyIterator();
        while (counted.next()) |oid| {
            if (w.had.contains(oid.*)) had += 1;
        }
        if (had == 0 or had == trees.count()) return;
        var children: std.array_hash_map.String(Oid.Set) = .empty;
        var it = trees.keyIterator();
        while (it.next()) |oid| {
            try w.io.checkCancel();
            if (try w.absent(oid.*)) continue;
            const found = w.db.read(w.io, oid.*) catch |err| switch (err) {
                // A wanted one is missed when it is listed.
                error.ObjectNotFound => continue,
                else => |e| return e,
            };
            defer w.db.allocator().free(found.bytes);
            if (found.type != .tree) continue;
            const is_had = w.had.contains(oid.*);
            var entries = object.Tree.parse(w.db.objectFormat(), found.bytes).iterate();
            while (try entries.next()) |entry| {
                if (entry.mode == .gitlink) continue;
                if (is_had) try w.had.put(w.gpa, entry.oid, {});
                if (entry.mode != .tree) continue;
                const child = try children.getOrPut(a, entry.name);
                if (!child.found_existing) {
                    child.key_ptr.* = try a.dupe(u8, entry.name);
                    child.value_ptr.* = .empty;
                }
                try child.value_ptr.put(a, entry.oid, {});
            }
        }
        for (children.values()) |set| {
            if (set.count() > 1) try paths.append(a, set);
        }
    }

    /// List a tree and what is below it, less what is had or listed; only
    /// what is to be listed gets its path in `arena`.
    fn addTree(
        w: *Walk,
        arena: Allocator,
        root: Oid,
        root_path: []const u8,
        out: *std.ArrayList(odb_mod.PackEntry),
    ) Error!void {
        const Item = struct { oid: Oid, path: []const u8 };
        var stack: std.ArrayList(Item) = .empty;
        defer stack.deinit(w.gpa);
        try stack.append(w.gpa, .{ .oid = root, .path = root_path });
        while (stack.pop()) |item| {
            try w.io.checkCancel();
            if (w.had.contains(item.oid) or w.added.contains(item.oid)) continue;
            try w.added.put(w.gpa, item.oid, {});
            if (try w.absent(item.oid)) continue;
            try out.append(w.gpa, .{ .oid = item.oid, .hint = item.path });
            const found = w.db.read(w.io, item.oid) catch |err| switch (err) {
                error.ObjectNotFound => if (w.ignore_missing) continue else return err,
                else => |e| return e,
            };
            defer w.db.allocator().free(found.bytes);
            if (found.type != .tree) return error.UnexpectedObjectType;
            var entries = object.Tree.parse(w.db.objectFormat(), found.bytes).iterate();
            while (try entries.next()) |entry| {
                // A gitlink names a commit in another repository.
                if (entry.mode == .gitlink) continue;
                if (w.had.contains(entry.oid) or w.added.contains(entry.oid)) continue;
                const path = if (item.path.len == 0)
                    try arena.dupe(u8, entry.name)
                else
                    try arena.print("{s}/{s}", .{ item.path, entry.name });
                switch (entry.mode) {
                    .tree => try stack.append(w.gpa, .{ .oid = entry.oid, .path = path }),
                    else => {
                        try w.added.put(w.gpa, entry.oid, {});
                        if (try w.absent(entry.oid)) continue;
                        try out.append(w.gpa, .{ .oid = entry.oid, .hint = path });
                    },
                }
            }
        }
    }
};

/// Check that everything below `tips` is present. Objects `fresh` holds —
/// the index of a pack just received — are read and walked into; any other
/// object is asked for by name only and taken to be whole, as what the
/// repository held before is. `fresh` of `null` walks everything.
///
/// The first object that is not there is `error.MissingObject`, and is
/// written to `missing_out` when one is given.
/// What `checkConnected` allows.
pub const ConnectedOptions = struct {
    fresh: ?*const pack.Index = null,
    missing_out: ?*Oid = null,
    /// The objects came from a partial clone's promisor remote, whose
    /// filter left some out on purpose: a commit, tree or blob that is named
    /// and that the repository lacks is one the remote promises, as git's
    /// `--exclude-promisor-objects` reads it, and is not fetched to look.
    /// A tip is never one.
    promisor: bool = false,
};

/// `checkConnected` for a pack just received, whose `links` were
/// collected as it was indexed. When they read whole and the pack is not a
/// promisor's, nothing is walked: every name the pack holds is looked up in
/// the pack and the database, and every tip, which is what git's index-pack
/// `--check-self-contained-and-connected` lets git's fetch skip its walk
/// for. Otherwise it walks, as `checkConnected` does.
pub const ReceivedOptions = struct {
    fresh: *const pack.Index,
    links: *const index_pack.Links,
    missing_out: ?*Oid = null,
    promisor: bool = false,
};
pub fn checkReceived(gpa: Allocator, io: Io, db: *Odb, tips: []const Oid, options: ReceivedOptions) Error!void {
    const fresh = options.fresh;
    const links = options.links;
    const missing_out = options.missing_out;
    if (options.promisor or links.unreadable) return checkConnected(gpa, io, db, tips, .{ .fresh = fresh, .missing_out = missing_out, .promisor = options.promisor });
    if (try links.firstMissing(io, db, fresh)) |oid| {
        if (missing_out) |out| out.* = oid;
        return error.MissingObject;
    }
    for (tips) |tip| {
        if ((try fresh.find(tip)) != null) continue;
        if (try db.exists(io, tip)) continue;
        if (missing_out) |out| out.* = tip;
        return error.MissingObject;
    }
}

/// `checkConnected`, with `options`.
pub fn checkConnected(gpa: Allocator, io: Io, db: *Odb, tips: []const Oid, options: ConnectedOptions) Error!void {
    const fresh = options.fresh;
    const missing_out = options.missing_out;
    var seen: Oid.Set = .empty;
    defer seen.deinit(gpa);
    // A tree names its blobs as blobs: one is only looked for, never read,
    // as git's rev-list reads none.
    const Item = struct { oid: Oid, blob: bool = false };
    var stack: std.ArrayList(Item) = .empty;
    defer stack.deinit(gpa);
    for (tips) |tip| try stack.append(gpa, .{ .oid = tip });
    // A tip is never promised; what the pack's objects name is. With the
    // tips here, whatever else is not is the remote's to send.
    if (options.promisor) for (tips) |tip| {
        if (fresh) |index| if ((try index.find(tip)) != null) continue;
        if (try db.exists(io, tip)) continue;
        if (missing_out) |out| out.* = tip;
        return error.MissingObject;
    };
    while (stack.pop()) |item| {
        try io.checkCancel();
        const oid = item.oid;
        if (seen.contains(oid)) continue;
        try seen.put(gpa, oid, {});
        const in_fresh = if (fresh) |index| (try index.find(oid)) != null else false;
        if (item.blob and in_fresh) continue;
        const walk_into = if (fresh == null) !item.blob else in_fresh;
        if (!walk_into or (options.promisor and !in_fresh)) {
            if (!try db.exists(io, oid)) {
                if (options.promisor) continue;
                if (missing_out) |out| out.* = oid;
                return error.MissingObject;
            }
            if (!walk_into) continue;
        }
        const found = db.read(io, oid) catch |err| switch (err) {
            error.ObjectNotFound => {
                if (missing_out) |out| out.* = oid;
                return error.MissingObject;
            },
            else => |e| return e,
        };
        defer db.allocator().free(found.bytes);
        switch (found.type) {
            .blob => {},
            .commit => {
                var commit = try object.Commit.parse(gpa, db.objectFormat(), found.bytes);
                defer commit.deinit();
                try stack.append(gpa, .{ .oid = commit.tree });
                for (rev_walk.parentsOf(db, oid, commit.parents)) |parent| try stack.append(gpa, .{ .oid = parent });
            },
            .tag => {
                var tag = try object.Tag.parse(gpa, db.objectFormat(), found.bytes);
                defer tag.deinit();
                try stack.append(gpa, .{ .oid = tag.target });
            },
            .tree => {
                var entries = object.Tree.parse(db.objectFormat(), found.bytes).iterate();
                while (try entries.next()) |entry| switch (entry.mode) {
                    .gitlink => {},
                    .tree => try stack.append(gpa, .{ .oid = entry.oid }),
                    else => try stack.append(gpa, .{ .oid = entry.oid, .blob = true }),
                };
            },
        }
    }
}

const BitmapDifference = struct { store: *const reachability.Store, words: []u64 };

fn bitmapDifference(gpa: Allocator, io: Io, db: *Odb, include: []const Oid, exclude: []const Oid) Error!?BitmapDifference {
    const store = (try db.reachabilityBitmap(io)) orelse return null;
    const words = try gpa.alloc(u64, (@as(usize, store.bitmap.object_count) + 63) / 64);
    errdefer gpa.free(words);
    @memset(words, 0);
    for (include) |oid| {
        const found = store.reach(gpa, oid) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            gpa.free(words);
            return null;
        };
        const reach = found orelse {
            gpa.free(words);
            return null;
        };
        defer gpa.free(reach);
        for (words, reach) |*word, bits| word.* |= bits;
    }
    const excluded = try gpa.alloc(u64, words.len);
    defer gpa.free(excluded);
    @memset(excluded, 0);
    for (exclude) |oid| {
        if (!try db.exists(io, oid)) continue;
        const found = store.reach(gpa, oid) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            gpa.free(words);
            return null;
        };
        const reach = found orelse {
            gpa.free(words);
            return null;
        };
        defer gpa.free(reach);
        for (excluded, reach) |*word, bits| word.* |= bits;
    }
    for (words, excluded) |*word, bits| word.* &= ~bits;
    return .{ .store = store, .words = words };
}

/// Counts of objects reachable from the wanted tips and absent from the hidden tips.
pub const Counts = struct {
    commits: u64 = 0,
    trees: u64 = 0,
    blobs: u64 = 0,
    tags: u64 = 0,
    pub fn total(counts: Counts) u64 {
        return counts.commits + counts.trees + counts.blobs + counts.tags;
    }
};

/// Count objects with bitmaps when available, falling back to the ordinary walk.
/// This is the counting stage of pack-objects and rev-list --objects --count.
pub fn countObjects(gpa: Allocator, io: Io, db: *Odb, include: []const Oid, exclude: []const Oid) Error!Counts {
    if (try bitmapDifference(gpa, io, db, include, exclude)) |result| {
        defer gpa.free(result.words);
        db.stats.bitmap_hits += 1;
        return .{ .commits = bitmap.count(result.words, result.store.bitmap.types[0]), .trees = bitmap.count(result.words, result.store.bitmap.types[1]), .blobs = bitmap.count(result.words, result.store.bitmap.types[2]), .tags = bitmap.count(result.words, result.store.bitmap.types[3]) };
    }
    var collected = try missing(gpa, io, db, include, .{ .exclude = exclude, .use_bitmaps = false, .whole_edges = true });
    defer collected.deinit();
    var counts: Counts = .{};
    for (collected.entries) |entry| switch ((try db.readHeader(io, entry.oid)).type) {
        .commit => counts.commits += 1,
        .tree => counts.trees += 1,
        .blob => counts.blobs += 1,
        .tag => counts.tags += 1,
    };
    return counts;
}

/// Errors from `countCommits`.
pub const CountCommitsError = Error || rev_walk.Error;

/// Count commits as rev-list --count, using bitmap type intersections when possible.
pub fn countCommits(gpa: Allocator, io: Io, db: *Odb, include: []const Oid, exclude: []const Oid) CountCommitsError!u64 {
    if (try bitmapDifference(gpa, io, db, include, exclude)) |result| {
        defer gpa.free(result.words);
        db.stats.bitmap_hits += 1;
        return bitmap.count(result.words, result.store.bitmap.types[0]);
    }
    var walk = rev_walk.Walk.init(gpa, db);
    defer walk.deinit();
    for (include) |oid| try walk.push(oid);
    for (exclude) |oid| try walk.hide(oid);
    var total: u64 = 0;
    while (try walk.next(io)) |_| total += 1;
    return total;
}
