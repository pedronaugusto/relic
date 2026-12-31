//! `git switch` and `git checkout <branch>`: the index, the working tree and
//! `HEAD` taken to another commit, with what is changed locally kept.
//!
//! A change to a file both commits have alike goes along as it is. One to a
//! file the switch has to write is refused, or with `Options.merge` merged
//! into the file as the other commit has it: the changes are put aside in a
//! stash, the switch is made, and they are applied to what it brought. Where
//! they conflict the file has the markers and the index the stages, the switch
//! stands, and the stash stays on the list.

const ErrorNamespace = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const hash = @import("../hash/hash.zig");
const abbrev_mod = @import("../odb/abbrev.zig");
const object = @import("../object/object.zig");
const durability = @import("../refs/durability.zig");
const hooks = @import("../hooks.zig");
const head_mod = @import("../repo/head.zig");
const switched = @import("../repo/switched.zig");
const repo_mod = @import("../repo/repo.zig");
const Grants = @import("../repo/grants.zig").Grants;
const Granted = @import("../repo/granted.zig").Granted;
const merge = @import("../merge/merge.zig");
const three_way = @import("../merge/three_way.zig");
const worktree = @import("../checkout/checkout.zig");
const stash = @import("stash.zig");

const Oid = hash.Oid;
const Repository = repo_mod.Repository;

/// Errors from a switch.
pub const Error = switched.Error || three_way.Error || stash.Error;

/// Where to switch.
pub const Inputs = struct {
    commit: Oid,
    /// The whole name of the branch `HEAD` names from then on, as
    /// `refs/heads/topic`; it is there already, at `commit`:
    /// `commit.branch.create` makes a new one. `null` detaches `HEAD`.
    branch: ?[]const u8 = null,
    /// What was asked for, as a person wrote it: `topic`, `v1.0~2`. The
    /// markers of a conflict name their side by it, and `HEAD`'s log the
    /// place where there is no `branch`.
    name: []const u8,
};

/// How to switch.
pub const Options = struct {
    /// Whom the logs name, and the stash.
    who: object.Signature,
    /// `--merge`: merge the changes a switch would overwrite into what it
    /// brings, where `false` refuses.
    merge: bool = false,
    /// `--conflict=<style>`, which has a meaning with `merge` alone; `null`
    /// reads `merge.conflictStyle`.
    conflict_style: ?merge.ConflictStyle = null,
    /// `--recurse-submodules`: `merge.three_way.Options.submodules`.
    submodules: ?*worktree.SubmoduleMover = null,
    /// Where a refusal writes the path that caused it.
    blocked: ?*three_way.Blocked = null,
    /// The filters the files are written through, and the
    /// `reference-transaction` and `post-checkout` hooks.
    grants: Grants,
};

/// What a switch did.
pub const Outcome = struct {
    pub const Error = ErrorNamespace.Error;

    /// The files it wrote and removed, and in a sparse checkout those it left
    /// despite the patterns.
    moved: three_way.Outcome,
    /// What became of the changes that were in the way, `null` where none
    /// were. The paths in conflict are the index's.
    restored: ?stash.Restored = null,
    /// How `post-checkout` ended, which git makes the command's own end.
    /// `null` with no hooks granted.
    hook: ?hooks.Ran = null,

    pub fn deinit(o: *Outcome) void {
        o.moved.deinit();
        o.* = undefined;
    }
};

const place: stash.Autostash = .{ .ref = .checkout_autostash_head };

/// Switch to `inputs.commit`. An index with a conflict is refused, `merge` or
/// not, and so is an untracked file in the way, which no stash moves; nothing
/// is changed then, what was staged still is. A merge, a pick or a revert
/// under way ends here, as with `git checkout`; `git switch` refuses first,
/// which `commit.in_progress` lets a caller do.
pub fn to(gpa: Allocator, io: Io, repo: *Repository, inputs: Inputs, options: Options) ErrorNamespace.Error!Outcome {
    return durability.toEnd(repo.refStore(), toSteps, .{ gpa, io, repo, inputs, options });
}

fn toSteps(gpa: Allocator, io: Io, repo: *Repository, inputs: Inputs, given: Options) ErrorNamespace.Error!Outcome {
    var arena_instance: std.heap.ArenaAllocator = .init(gpa);
    defer arena_instance.deinit();
    const arena = arena_instance.allocator();
    var held: Granted = try .init(io, repo, given.grants);
    defer held.deinit(io);
    var options = given;
    options.grants = held.grants();
    var from = try head_mod.readToLeave(gpa, io, repo);
    defer from.deinit(gpa);
    const trees: Trees = .{
        .old = if (from.oid) |oid| try repo.commitTree(io, oid) else null,
        .new = try repo.commitTree(io, inputs.commit),
    };

    const message = try arena.print("autostash while switching to '{s}'", .{inputs.name});
    var aside = false;
    var moved = moveTree(gpa, io, repo, trees, options) catch |err| blk: {
        switch (err) {
            error.DirtyIndex, error.LocalChangesWouldBeOverwritten => {},
            else => return err,
        }
        // A stash is made on a commit.
        if (!options.merge or from.oid == null) return err;
        // One a switch that never came to its end left there.
        _ = try stash.restoreAutostash(io, repo, place, .{ .who = options.who, .apply = false, .grants = options.grants });
        if (try stash.createAutostash(io, repo, place, .{ .who = options.who, .message = message, .grants = options.grants }) == null) return err;
        aside = true;
        const second = moveTree(gpa, io, repo, trees, options) catch |again| {
            putBack(io, repo, message, options);
            return again;
        };
        // The path the first refusal wrote is in nobody's way now.
        if (options.blocked) |blocked| blocked.* = .{};
        break :blk second;
    };
    errdefer moved.deinit();

    var abbrev_buf: [hash.max_hex_len]u8 = undefined;
    const base = if (from.branch == null and from.oid != null)
        try abbrev_mod.unique(io, repo.objectDatabase(), from.oid.?, abbrev_mod.defaultLength(repo.configuration(), repo.objectDatabase()), &abbrev_buf)
    else
        switched.describe(&from, &abbrev_buf);
    // `HEAD` still says where the changes were made while they are applied,
    // and goes on to the new commit whatever comes of that: the files are
    // there already.
    const restored: ErrorNamespace.Error!?stash.Restored = if (aside) stash.restoreAutostash(io, repo, place, .{
        .who = options.who,
        .message = message,
        .labels = .{ .ours = inputs.name, .base = base, .theirs = "local" },
        .conflict_style = options.conflict_style,
        .grants = options.grants,
    }) else null;
    if (std.meta.isError(restored)) keepAside(io, repo, message, options);
    const hook = try switched.move(gpa, io, repo, &from, .{
        .commit = inputs.commit,
        .branch = inputs.branch,
        .name = if (inputs.branch) |branch| std.mem.cutPrefix(u8, branch, "refs/heads/") orelse branch else inputs.name,
    }, .{ .who = options.who, .hooks = options.grants.hooks });
    return .{ .moved = moved, .restored = try restored, .hook = hook };
}

const Trees = struct { old: ?Oid, new: Oid };

/// The index and the working tree taken from one tree to the other, and the
/// index written; or neither touched.
fn moveTree(gpa: Allocator, io: Io, repo: *Repository, trees: Trees, options: Options) ErrorNamespace.Error!three_way.Outcome {
    var locked = try repo.lockIndex(io);
    defer locked.deinit(io);
    var outcome = try three_way.fastForward(gpa, io, repo, .{ .index = &locked.index, .old = trees.old, .new = trees.new }, .{
        .submodules = options.submodules,
        .blocked = options.blocked,
        .grants = options.grants,
    });
    errdefer outcome.deinit();
    try locked.commit(io);
    return outcome;
}

/// The changes back where they were, what was staged staged again, after a
/// switch that is refused all the same. Its refusal is the error to report.
fn putBack(io: Io, repo: *Repository, message: []const u8, options: Options) void {
    // The cancel that stopped the switch does not stop this.
    const protection = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(protection);
    _ = stash.restoreAutostash(io, repo, place, .{ .who = options.who, .index = true, .message = message, .grants = options.grants }) catch
        keepAside(io, repo, message, options);
}

/// The changes on the stash list, where applying them failed.
fn keepAside(io: Io, repo: *Repository, message: []const u8, options: Options) void {
    const protection = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(protection);
    _ = stash.restoreAutostash(io, repo, place, .{ .who = options.who, .apply = false, .message = message, .grants = options.grants }) catch |err|
        std.log.scoped(.relic).warn("the changes put aside are not on the stash list, and stay at {s}: {t}", .{ place.ref.name(), err });
}
