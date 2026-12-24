//! Delta islands, read from the configuration as git's
//! `load_delta_islands` reads them: each `pack.island` a regular
//! expression over ref names (anchored at the start), the island a ref is
//! in named by what the last matching expression's groups took, joined by
//! `-`; every object an island's refs reach is in it.
//!
//! `pack.islandCore` names the island git lays out first in a pack, which
//! changes where objects sit and never what a pack holds; relic writes its
//! packs in its own order and reads it for nothing else.

const Self = @This();
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const hash = @import("../hash/hash.zig");
const Oid = hash.Oid;
const object = @import("../object/object.zig");
const odb_mod = @import("../odb/odb.zig");
const repo_mod = @import("../repo/repo.zig");
const ere = @import("../text.zig").ere;
const islands_mod = @import("../odb/islands.zig");
const object_walk = @import("../walk/object.zig").walk;
const rev_walk = @import("../walk/walk.zig");
const Repository = repo_mod.Repository;

/// Failures of `load`.
pub const Error = repo_mod.Error || ere.Error || object_walk.Error || error{
    /// A `pack.island` set with no value: git's "missing value".
    MissingValue,
};

/// The islands the configuration describes, or `null` when it names none.
pub fn load(gpa: Allocator, io: Io, repo: *Repository) Self.Error!?islands_mod.Islands {
    var arena_instance: std.heap.ArenaAllocator = .init(gpa);
    defer arena_instance.deinit();
    const arena = arena_instance.allocator();
    var patterns: std.ArrayList(ere.Regex) = .empty;
    defer {
        for (patterns.items) |*p| p.deinit();
        patterns.deinit(gpa);
    }
    var it = repo.configuration().iterate(&.{"pack.island"});
    while (it.next()) |entry| {
        const value = entry.value orelse return error.MissingValue;
        // `island_config_callback`: anchored at the start.
        const text = if (std.mem.startsWith(u8, value, "^")) value else try arena.print("^{s}", .{value});
        try patterns.ensureUnusedCapacity(gpa, 1);
        patterns.appendAssumeCapacity(try ere.Regex.compile(gpa, text, .{ .syntax = .extended, .newline = false }));
    }
    if (patterns.items.len == 0) return null;

    // `find_island_for_ref`: each ref's island, the last expression that
    // matches it deciding.
    var islands: std.array_hash_map.String(std.ArrayList(Oid)) = .empty;
    var listed = try repo.refStore().list(gpa, io, "refs/");
    defer listed.deinit();
    for (listed.entries) |ref| {
        const oid = switch (ref.target) {
            .direct => |oid| oid,
            .symbolic => continue,
        };
        var groups: [ere.Regex.max_groups]?ere.Match = undefined;
        var i = patterns.items.len;
        const matched = while (i > 0) {
            i -= 1;
            if ((try patterns.items[i].findGroups(gpa, ref.name, &groups)) != null) break true;
        } else false;
        if (!matched) continue;
        var name: std.ArrayList(u8) = .empty;
        // git has room for fourteen groups; the fifteenth is where it
        // sees too many.
        for (groups[1 .. ere.Regex.max_groups - 1]) |group| {
            const g = group orelse continue;
            if (name.items.len != 0) try name.append(arena, '-');
            try name.appendSlice(arena, ref.name[g.start..g.end]);
        }
        const slot = try islands.getOrPut(arena, name.items);
        if (!slot.found_existing) slot.value_ptr.* = .empty;
        try slot.value_ptr.append(arena, oid);
    }

    var result: islands_mod.Islands = .init(gpa, islands.count());
    errdefer result.deinit();
    var spread: Spread = .{ .gpa = gpa, .io = io, .db = repo.objectDatabase(), .arena = arena, .islands = &result };
    defer spread.deinit();
    for (islands.values(), 0..) |tips, island| for (tips.items) |tip| try spread.include(tip, island);
    try spread.run();
    return result;
}

/// The islands of the tips carried to all they reach, for every island in
/// one walk, as git's `propagate_island_marks` and `resolve_tree_islands`
/// carry them: an object hands its islands on once everything that names it
/// has handed it theirs. A commit is read once and a tree twice, to find
/// that order and to hand on, however many islands there are. An object
/// that is not there is passed over.
const Spread = struct {
    gpa: Allocator,
    io: Io,
    db: *odb_mod.Odb,
    /// Holds `commits`.
    arena: Allocator,
    islands: *islands_mod.Islands,
    /// The commits and trees the tips name.
    commit_tips: std.ArrayList(Oid) = .empty,
    tree_tips: std.ArrayList(Oid) = .empty,
    commits: Oid.Map(Links) = .empty,
    seen: Oid.Set = .empty,
    /// The objects of one type reached so far, each after all it reaches.
    order: std.ArrayList(Oid) = .empty,

    /// What a commit names.
    const Links = struct { tree: Oid, parents: []const Oid };

    /// An object on the way down, and which of the objects of its own type
    /// it names is next.
    const Step = struct { oid: Oid, below: []const Oid, next: usize = 0 };

    /// How many tags of tags are followed, as the object walk follows them.
    const max_tag_depth = 16;

    fn deinit(s: *Spread) void {
        s.commit_tips.deinit(s.gpa);
        s.tree_tips.deinit(s.gpa);
        s.seen.deinit(s.gpa);
        s.order.deinit(s.gpa);
    }

    /// Put what a ref names in `island`, and each tag on the way to it.
    fn include(s: *Spread, tip: Oid, island: usize) Self.Error!void {
        var oid = tip;
        for (0..max_tag_depth) |_| {
            const header = s.db.readHeader(s.io, oid) catch |err| switch (err) {
                error.ObjectNotFound => return,
                else => |e| return e,
            };
            try s.islands.mark(oid, island);
            switch (header.type) {
                .commit => return s.commit_tips.append(s.gpa, oid),
                .tree => return s.tree_tips.append(s.gpa, oid),
                .blob => return,
                .tag => {},
            }
            const found = try s.db.read(s.io, oid);
            defer s.db.allocator().free(found.bytes);
            var tag = try object.Tag.parse(s.gpa, s.db.objectFormat(), found.bytes);
            defer tag.deinit();
            oid = tag.target;
        }
        return error.UnexpectedObjectType;
    }

    fn run(s: *Spread) Self.Error!void {
        for (s.commit_tips.items) |tip| try s.descend(tip, .commit);
        const commits = try s.order.toOwnedSlice(s.gpa);
        defer s.gpa.free(commits);
        for (commits, 1..) |_, back| {
            const oid = commits[commits.len - back];
            const links = s.commits.get(oid).?;
            const set = s.islands.marks.get(oid).?;
            for (links.parents) |parent| try s.islands.join(parent, set);
            try s.islands.join(links.tree, set);
        }

        for (s.tree_tips.items) |tip| try s.descend(tip, .tree);
        for (commits) |oid| try s.descend(s.commits.get(oid).?.tree, .tree);
        while (s.order.pop()) |oid| {
            try s.io.checkCancel();
            const set = s.islands.marks.get(oid).?;
            const found = try s.db.read(s.io, oid);
            defer s.db.allocator().free(found.bytes);
            var entries = object.Tree.parse(s.db.objectFormat(), found.bytes).iterate();
            // A gitlink names a commit in another repository.
            while (try entries.next()) |entry| if (entry.mode != .gitlink) try s.islands.join(entry.oid, set);
        }
    }

    /// Put `root` and the objects of its type it reaches in `order`, less
    /// those there already.
    fn descend(s: *Spread, root: Oid, kind: object.Type) Self.Error!void {
        var path: std.ArrayList(Step) = .empty;
        defer {
            for (path.items) |step| s.gpa.free(step.below);
            path.deinit(s.gpa);
        }
        try s.enter(&path, root, kind);
        while (path.items.len != 0) {
            const step = &path.items[path.items.len - 1];
            if (step.next < step.below.len) {
                step.next += 1;
                try s.enter(&path, step.below[step.next - 1], kind);
                continue;
            }
            try s.order.append(s.gpa, step.oid);
            s.gpa.free(step.below);
            path.items.len -= 1;
        }
    }

    fn enter(s: *Spread, path: *std.ArrayList(Step), oid: Oid, kind: object.Type) Self.Error!void {
        try s.io.checkCancel();
        if ((try s.seen.getOrPut(s.gpa, oid)).found_existing) return;
        const below = (try s.namedBy(oid, kind)) orelse return;
        errdefer s.gpa.free(below);
        try path.append(s.gpa, .{ .oid = oid, .below = below });
    }

    /// The parents of a commit, or the trees in a tree: the caller's, or
    /// `null` for an object that is not there.
    fn namedBy(s: *Spread, oid: Oid, kind: object.Type) Self.Error!?[]const Oid {
        const found = s.db.read(s.io, oid) catch |err| switch (err) {
            error.ObjectNotFound => return null,
            else => |e| return e,
        };
        defer s.db.allocator().free(found.bytes);
        if (found.type != kind) return error.UnexpectedObjectType;
        if (kind == .commit) {
            var commit = try object.Commit.parse(s.gpa, s.db.objectFormat(), found.bytes);
            defer commit.deinit();
            const parents = try s.arena.dupe(Oid, rev_walk.parentsOf(s.db, oid, commit.parents));
            try s.commits.put(s.arena, oid, .{ .tree = commit.tree, .parents = parents });
            return try s.gpa.dupe(Oid, parents);
        }
        var trees: std.ArrayList(Oid) = .empty;
        errdefer trees.deinit(s.gpa);
        var entries = object.Tree.parse(s.db.objectFormat(), found.bytes).iterate();
        while (try entries.next()) |entry| if (entry.mode == .tree) try trees.append(s.gpa, entry.oid);
        return try trees.toOwnedSlice(s.gpa);
    }
};
