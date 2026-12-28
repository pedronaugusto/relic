//! Commits that make one change on both sides of a fork: `git cherry`, and
//! `git log`'s `--cherry-pick`, `--cherry-mark` and `--cherry`.
//!
//! Two commits make one change when their patch ids are the same
//! (`diff.patch_id`), whatever their messages, dates and parents are: a
//! commit picked, rebased or sent by mail is known again. A merge has no
//! patch id and is never the same as another. It is git 2.56's `cmd_cherry`
//! and `cherry_pick_list`.

const ErrorNamespace = @This();
const Self = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const hash = @import("../hash/hash.zig");
const repo_mod = @import("../repo/repo.zig");
const walk_mod = @import("../walk/walk.zig");
const diff = @import("../diff/diff.zig");
const patch_id = @import("../diff/patch_id.zig");
const driver = @import("../diff/driver.zig");
const attributes = @import("../patterns.zig").attributes;

const Oid = hash.Oid;
const Repository = repo_mod.Repository;

/// Errors from telling which commits make one change.
pub const Error = patch_id.Error || walk_mod.Error || repo_mod.Error;

/// What `cherry` compares.
pub const Inputs = struct {
    upstream: Oid,
    head: Oid,
    /// `git cherry <upstream> <head> <limit>`: what it reaches is not
    /// listed. The upstream's commits are compared all the same.
    limit: ?Oid = null,
};

/// A commit of `head` that the upstream does not reach.
pub const Pick = struct {
    oid: Oid,
    /// Whether a commit of the upstream makes the same change: git's `-`,
    /// where `+` is one that is not there.
    applied: bool,
};

/// `git cherry <upstream> <head>`: the commits `head` has and the upstream
/// does not, oldest first, merges left out, each with whether the upstream
/// has its change already. The caller's.
pub fn cherry(gpa: Allocator, io: Io, repo: *Repository, inputs: Inputs) Self.Error![]Pick {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const db = repo.objectDatabase();
    var attrs = try repo.loadAttrs(io);
    defer attrs.deinit();
    defer attrs.leave();
    var theirs: patch_id.Ids = .init(arena.allocator(), driversOf(repo, &attrs));
    {
        var walk: walk_mod.Walk = .init(gpa, db);
        defer walk.deinit();
        try walk.push(inputs.upstream);
        try walk.hide(inputs.head);
        while (try walk.next(io)) |commit| {
            if (commit.parents.len > 1) continue;
            if (try patch_id.changeOf(gpa, io, db, commit)) |change| try theirs.add(gpa, io, db, change);
        }
    }
    var walk: walk_mod.Walk = .init(gpa, db);
    defer walk.deinit();
    walk.reverse = true;
    try walk.push(inputs.head);
    try walk.hide(inputs.upstream);
    if (inputs.limit) |limit| try walk.hide(limit);
    var out: std.ArrayList(Pick) = .empty;
    errdefer out.deinit(gpa);
    while (try walk.next(io)) |commit| {
        if (commit.parents.len > 1) continue;
        const change = try patch_id.changeOf(gpa, io, db, commit) orelse continue;
        try out.append(gpa, .{ .oid = commit.oid, .applied = try theirs.has(gpa, io, db, change) });
    }
    return out.toOwnedSlice(gpa);
}

/// The commits of a walk's two sides that make a change the other side
/// makes too.
pub const Same = struct {
    pub const Error = ErrorNamespace.Error;

    gpa: Allocator,
    commits: Oid.Set = .empty,

    /// Whether the commit `oid` is one: `--cherry-pick` leaves it out,
    /// `--cherry-mark` puts `=` before it.
    pub fn has(s: *const Same, oid: Oid) bool {
        return s.commits.contains(oid);
    }

    /// Release everything.
    pub fn deinit(s: *Same) void {
        s.commits.deinit(s.gpa);
        s.* = undefined;
    }
};

/// Which commits of `walk` make a change that one of its other side makes
/// too, `Commit.left` telling the sides: `<a>...<b>`, given to it by
/// `rev_parse.range`. Under `Walk.paths` only what the paths name is
/// compared. Every commit the walk goes through is compared, as in git,
/// those its `ancestry_path` leaves out too.
///
/// `walk` is not begun or moved by it; its commits are walked here once
/// more.
///
///     try walk.add(range);
///     var same = try relic.rev_walk.cherry.same(gpa, io, &repo, &walk);
///     defer same.deinit();
///     while (try walk.next(io)) |commit| {
///         if (same.has(commit.oid)) continue; // --cherry-pick
///         if (commit.left) continue; // --right-only
///         // ...
///     }
pub fn same(gpa: Allocator, io: Io, repo: *Repository, walk: *const walk_mod.Walk) Self.Error!Same {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var sides: [2]std.ArrayList(Compared) = @splat(.empty);
    {
        var all: walk_mod.Walk = .init(gpa, walk.db);
        defer all.deinit();
        // Every commit is found before the first is compared, as an order
        // that needs them all finds them.
        all.sort = .topological;
        all.max_commits = walk.max_commits;
        all.graph = walk.graph;
        all.first_parent = walk.first_parent;
        all.exclude_first_parent_only = walk.exclude_first_parent_only;
        all.paths = walk.paths;
        all.max_age = walk.max_age;
        all.min_age = walk.min_age;
        all.max_age_as_filter = walk.max_age_as_filter;
        try all.pending.appendSlice(gpa, walk.pending.items);
        while (try all.next(io)) |commit| {
            const change = try patch_id.changeOf(gpa, io, walk.db, commit);
            try sides[@intFromBool(commit.left)].append(arena.allocator(), .{ .oid = commit.oid, .change = change });
        }
    }
    var out: Same = .{ .gpa = gpa };
    errdefer out.deinit();
    if (sides[0].items.len == 0 or sides[1].items.len == 0) return out;

    var attrs = try repo.loadAttrs(io);
    defer attrs.deinit();
    defer attrs.leave();
    const drivers = driversOf(repo, &attrs);
    // The shorter side's ids are asked of the longer, as in git, and those
    // that were found there of the shorter: which of its own they are.
    const shorter: usize = @intFromBool(sides[1].items.len < sides[0].items.len);
    const found = try matching(arena.allocator(), io, walk, drivers, .{ .known = sides[shorter].items, .asked = sides[1 - shorter].items });
    if (found.len == 0) return out;
    const others = try matching(arena.allocator(), io, walk, drivers, .{ .known = found, .asked = sides[shorter].items });
    try out.commits.ensureTotalCapacity(gpa, @intCast(found.len + others.len));
    for ([_][]const Compared{ found, others }) |commits| {
        for (commits) |commit| out.commits.putAssumeCapacity(commit.oid, {});
    }
    return out;
}

/// A commit with the change it makes, `null` for a merge.
const Compared = struct { oid: Oid, change: ?diff.TreeInputs };

/// Those of `sides.asked` that make a change one of `sides.known` makes.
fn matching(arena: Allocator, io: Io, walk: *const walk_mod.Walk, drivers: driver.Drivers, sides: struct { known: []const Compared, asked: []const Compared }) Self.Error![]const Compared {
    const gpa = walk.gpa;
    var ids: patch_id.Ids = .init(arena, drivers);
    ids.paths = walk.paths;
    for (sides.known) |commit| if (commit.change) |change| try ids.add(gpa, io, walk.db, change);
    var out: std.ArrayList(Compared) = .empty;
    for (sides.asked) |commit| {
        if (try ids.has(gpa, io, walk.db, commit.change orelse continue)) try out.append(arena, commit);
    }
    return out.items;
}

fn driversOf(repo: *Repository, attrs: *attributes.Attrs) driver.Drivers {
    return .{ .attrs = attrs, .work_dir = if (repo.workDirectory()) |work_tree| .of(work_tree) else null, .config = repo.configuration() };
}
