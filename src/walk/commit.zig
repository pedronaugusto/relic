//! A commit as a walk follows it: its parents, date and tree, from a
//! commit-graph where one holds it and from the commit itself otherwise.
//!
//! Every walk reads its commits here, so that all of them end at a shallow
//! repository's boundary, and what a graph gives never changes an answer.

const Self = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const hash = @import("../hash/hash.zig");
const object = @import("../object/object.zig");
const odb_mod = @import("../odb/odb.zig");
const commit_graph = @import("../odb/commit_graph.zig");

const Oid = hash.Oid;

/// Where a walk takes its commits from.
pub const GraphUse = enum {
    /// The database's commit-graph where it may be believed, the commits
    /// otherwise.
    database,
    /// Every commit is read from its object: for a check that must see each
    /// one.
    none,
};

/// Errors from opening a `Reader`.
pub const OpenError = commit_graph.Graph.Error || odb_mod.Error;

/// Errors from reading a commit.
pub const Error = error{
    /// The object is not a commit.
    NotACommit,
} || Allocator.Error || odb_mod.Error || object.ParseError;

/// What a walk needs of a commit.
pub const Followed = struct {
    /// The caller's.
    parents: []Oid,
    /// Committer time in seconds.
    time: i64,
    /// The root tree.
    tree: Oid,
    /// Whether a graph gave it.
    in_graph: bool = false,
    /// The corrected commit date, where the graph carries them.
    generation: ?u64 = null,
};

/// A commit's parents as a walk sees them: none for a commit at a shallow
/// repository's boundary, whose parents are not in it.
pub fn parentsOf(db: *const odb_mod.Odb, oid: Oid, parents: []const Oid) []const Oid {
    return if (db.shallow.contains(oid)) &.{} else parents;
}

/// The commits of one database, read for one question about its history
/// through the one commit-graph found when it was opened. `db` must outlive
/// it.
pub const Reader = struct {
    pub const Error = Self.Error;

    db: *odb_mod.Odb,
    graph: ?commit_graph.Graph,

    /// A reader over `db`, with the commit-graph it gives where `use` asks
    /// for it. The caller deinits it.
    pub fn open(io: Io, db: *odb_mod.Odb, use: GraphUse) OpenError!Reader {
        return .{ .db = db, .graph = switch (use) {
            .database => try db.commitGraph(io),
            .none => null,
        } };
    }

    /// Release the graph.
    pub fn deinit(r: *Reader) void {
        if (r.graph) |*graph| graph.deinit();
        r.* = undefined;
    }

    /// Whether the graph gives corrected commit dates.
    pub fn hasGenerations(r: *const Reader) bool {
        return if (r.graph) |*graph| graph.hasGenerations() else false;
    }

    /// `oid` from the graph, or from its object where the graph does not
    /// have it. As in git, a commit the graph has is given without a look
    /// at whether its object is there.
    pub fn read(r: *const Reader, gpa: Allocator, io: Io, oid: Oid) Self.Error!Followed {
        if (try r.fromGraph(gpa, oid)) |followed| return followed;
        const found = try r.db.read(io, oid);
        defer r.db.allocator().free(found.bytes);
        if (found.type != .commit) return error.NotACommit;
        var commit = try object.Commit.parse(gpa, r.db.objectFormat(), found.bytes);
        defer commit.deinit();
        return .{
            .parents = try gpa.dupe(Oid, parentsOf(r.db, oid, commit.parents)),
            .time = commit.committer.when_secs,
            .tree = commit.tree,
        };
    }

    /// git's `parse_commit_in_graph`: `oid` from the commit-graph, or `null`
    /// where the graph does not have it or cannot give it (a row past one of
    /// its own tables), when the commit is read from its object instead, as
    /// git falls back. A graph is a shortcut, so only running out of memory
    /// fails here.
    pub fn fromGraph(r: *const Reader, gpa: Allocator, oid: Oid) Allocator.Error!?Followed {
        const graph = if (r.graph) |*g| g else return null;
        const position = (graph.find(oid) catch |err| switch (err) {
            error.CorruptCommitGraph => return null,
        }) orelse return null;
        const entry = graph.commitAt(position) catch |err| switch (err) {
            error.CorruptCommitGraph => return null,
        };
        const parents = graph.parentsOf(gpa, position) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            else => return null,
        };
        return .{ .parents = parents, .time = entry.time, .tree = entry.tree, .in_graph = true, .generation = entry.generation };
    }
};
