//! The commit-graph a history question reads its commits through.

const Self = @This();

const std = @import("std");
const Io = std.Io;

const config_mod = @import("../config/config.zig");
const odb_mod = @import("../odb/odb.zig");
const commit_graph = @import("../odb/commit_graph.zig");
const Repository = @import("../repo/repo.zig").Repository;

/// Errors from opening the graph.
pub const Error = commit_graph.Graph.Error || odb_mod.Error || config_mod.ValueError;

/// git's `prepare_commit_graph`: the repository's commit-graph, or `null`
/// where it has none that reads, `core.commitGraph` is off, or it is
/// shallow or replaces objects. The caller deinits it.
pub fn open(io: Io, repo: *Repository) Self.Error!?commit_graph.Graph {
    if (repo.objectDatabase().shallow.count() != 0) return null;
    if (!try repo.configuration().getBool("core.commitgraph", true)) return null;
    return repo.objectDatabase().commitGraph(io);
}
