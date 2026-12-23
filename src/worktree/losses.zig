//! What an operation that puts files back must not lose: the one check a
//! merge reset and an applied stash make, over every path they change,
//! before the first is touched.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const worktree = @import("../checkout/checkout.zig");
const program = @import("../process.zig").program;
const fs = @import("../fs/fs.zig");
const repo_mod = @import("../repo/repo.zig");
const three_way = @import("../merge/three_way.zig");

const Repository = repo_mod.Repository;

/// Errors from the check: what it refuses, and what stops it looking.
pub const Error = three_way.Error;

/// Each path an operation changes, to what it will hold, `null` for nothing.
pub const Updates = std.array_hash_map.String(?worktree.TreeEntry);

/// How the check is made.
pub const Options = struct {
    /// How the files are read and compared, and which of those in the way
    /// are ignored.
    rules: worktree.Rules,
    /// The permission to run the filters a file is compared through.
    programs: ?program.Programs,
    /// Where the ignored files in the way go, which git replaces, for the
    /// caller to remove before it writes. Without it one is refused as any
    /// other untracked file is.
    replaced: ?*worktree.Replaced = null,
    /// Where the first path refused is written.
    blocked: ?*three_way.Blocked = null,
};

/// Refuse an update that would lose work: `worktree.engine.verifyUpdates`, the check
/// a merge and a checkout make, over every path the update changes, the first
/// path refused into `options.blocked`. Where a file goes and a submodule was,
/// its checkout, or a file standing in its place, is a tracked path's change,
/// with a mover or without.
pub fn refuse(gpa: Allocator, io: Io, repo: *Repository, inputs: worktree.VerifyInputs, options: Options) Error!void {
    const blocked = options.blocked;
    const wt = repo.workDirectory() orelse return error.BareRepository;
    for (inputs.updates.keys(), inputs.updates.values()) |path, update| {
        const want = update orelse continue;
        const old = inputs.index.find(path) orelse continue;
        if (old.mode != .gitlink or want.mode == .gitlink) continue;
        if (!try holdsSomething(io, wt, path)) continue;
        if (blocked) |b| b.set(path);
        return error.LocalChangesWouldBeOverwritten;
    }
    var rules = options.rules;
    // The mover is asked by `verifySubmoduleMoves`, over every path.
    rules.submodules = null;
    // Where nothing removes an ignored file in the way, it is refused as any
    // other untracked one is.
    if (options.replaced == null) rules.ignore = null;
    var obstructions: worktree.Obstructions = .init(gpa);
    defer obstructions.deinit();
    worktree.verifyUpdates(gpa, io, wt, inputs, .{
        .rules = rules,
        .obstructions = &obstructions,
        .replaced = options.replaced,
        .programs = options.programs,
    }) catch |err| {
        if (obstructions.first()) |path| {
            if (blocked) |b| b.set(path);
        }
        return err;
    };
}

/// Whether something other than an empty directory stands at `path`, where a
/// submodule was. What is past a link or a file above it is not there.
fn holdsSomething(io: Io, wt: Io.Dir, path: []const u8) Error!bool {
    if (try worktree.notDirectoryAbove(io, wt, path) != null) return false;
    const found = (try fs.statAt(io, wt, path)) orelse return false;
    if (found.kind != .directory) return true;
    var dir = try wt.openDir(io, path, .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    return try it.next(io) != null;
}
