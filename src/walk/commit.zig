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

/// `oid` from `graph`, or from its object where the graph does not have it.
/// A graph knows the parents a shallow repository does not have, so there
/// the commits themselves are read.
pub fn read(gpa: Allocator, io: Io, db: *odb_mod.Odb, oid: Oid, graph: ?*const commit_graph.Graph) Self.Error!Followed {
    if (db.shallow.count() == 0) if (graph) |g| {
        if (try fromGraph(gpa, g, oid)) |followed| return followed;
    };
    const found = try db.read(io, oid);
    defer db.allocator().free(found.bytes);
    if (found.type != .commit) return error.NotACommit;
    var commit = try object.Commit.parse(gpa, db.objectFormat(), found.bytes);
    defer commit.deinit();
    return .{
        .parents = try gpa.dupe(Oid, parentsOf(db, oid, commit.parents)),
        .time = commit.committer.when_secs,
        .tree = commit.tree,
    };
}

/// git's `parse_commit_in_graph`: `oid` from the commit-graph, or `null`
/// where the graph does not have it or cannot give it (a row past one of
/// its own tables), when the commit is read from its object instead, as
/// git falls back. A graph is a shortcut, so only running out of memory
/// fails here.
pub fn fromGraph(gpa: Allocator, graph: *const commit_graph.Graph, oid: Oid) Allocator.Error!?Followed {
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
