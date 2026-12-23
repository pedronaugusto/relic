//! The end of a cherry-pick, a revert or a merge that is under way: the refs
//! and files it keeps in the git directory go, as git's
//! `remove_branch_state` takes them away. An autostash is `stash.zig`'s to
//! bring back.

const ErrorNamespace = @This();

const std = @import("std");
const Io = std.Io;

const head_mod = @import("../repo/head.zig");
const hooks = @import("../hooks.zig");
const refs_mod = @import("../refs/refs.zig");
const repo_mod = @import("../repo/repo.zig");
const state_file = @import("../repo/state.zig");

const Repository = repo_mod.Repository;

/// All errors reported by this namespace.
pub const Error = refs_mod.TransactionError || state_file.Error || Io.Dir.DeleteFileError || Io.Dir.DeleteTreeError;

/// The directory a sequence of picks or reverts is kept in.
pub const sequence_dir = "sequencer";

/// The sequence's instructions, from the one it stopped at on.
pub const sequence_todo = sequence_dir ++ "/todo";

/// Remove `CHERRY_PICK_HEAD`, `REVERT_HEAD` and `AUTO_MERGE`. `runner`'s
/// `reference-transaction` hook is told of the first two when they are
/// there, and of `AUTO_MERGE` always, as git tells it.
pub fn endPick(io: Io, repo: *Repository, runner: ?*hooks.Runner) ErrorNamespace.Error!void {
    const root = repo.refStore().root();
    try root.deleteExisting(repo.allocator(), io, .cherry_pick_head, runner);
    try root.deleteExisting(repo.allocator(), io, .revert_head, runner);
    try head_mod.dropAutoMerge(io, repo, runner);
}

/// `endPick`, and the sequence it was the last of: git's
/// `sequencer_post_commit_cleanup`. A sequence with more to do stays, for
/// its `--continue` to go on with.
pub fn endLastPick(io: Io, repo: *Repository, runner: ?*hooks.Runner) ErrorNamespace.Error!void {
    const root = repo.refStore().root();
    const picking = try root.exists(repo.allocator(), io, .cherry_pick_head) or try root.exists(repo.allocator(), io, .revert_head);
    try endPick(io, repo, runner);
    if (picking and try atLast(io, repo)) try repo.gitDirectory().deleteTree(io, sequence_dir);
}

/// Whether the sequence has one instruction left, the one it stopped at:
/// git's `have_finished_the_last_pick`. One that cannot be read is not at
/// its last, as in git.
fn atLast(io: Io, repo: *Repository) error{ OutOfMemory, Canceled }!bool {
    const text = (state_file.read(repo.allocator(), io, repo.gitDirectory(), sequence_todo) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Canceled => return error.Canceled,
        else => return false,
    }) orelse return false;
    defer repo.allocator().free(text);
    const end = std.mem.findScalar(u8, text, '\n') orelse return true;
    return end + 1 == text.len;
}

/// Remove `MERGE_RR`, `MERGE_MSG`, `MERGE_MODE`, `SQUASH_MSG`, `AUTO_MERGE`
/// and `MERGE_HEAD`. That one goes last: while any of it is left, the merge
/// is still one to abort.
pub fn endMerge(io: Io, repo: *Repository, runner: ?*hooks.Runner) ErrorNamespace.Error!void {
    for ([_][]const u8{ "MERGE_RR", "MERGE_MSG", "MERGE_MODE", "SQUASH_MSG" }) |name| {
        try state_file.remove(io, repo.gitDirectory(), name);
    }
    try head_mod.dropAutoMerge(io, repo, runner);
    try repo.refStore().special().delete(io, .merge_head);
}
