//! The end of a cherry-pick, a revert or a merge that is under way: the refs
//! and files it keeps in the git directory go, as git's
//! `remove_branch_state` takes them away wherever a checkout or a reset
//! moves the whole working tree. An autostash goes on the stash list;
//! `stash.zig` applies one.

const ErrorNamespace = @This();

const std = @import("std");
const Io = std.Io;

const head_mod = @import("head.zig");
const hooks = @import("../hooks.zig");
const object = @import("../object/object.zig");
const ref_names = @import("../names.zig").ref;
const refs_mod = @import("../refs/refs.zig");
const repo_mod = @import("repo.zig");
const state_file = @import("state.zig");

const Oid = @import("../hash/hash.zig").Oid;
const Repository = repo_mod.Repository;

/// All errors reported by this namespace.
pub const Error = refs_mod.TransactionError || state_file.Error || Io.Dir.DeleteFileError || Io.Dir.DeleteTreeError || repo_mod.Error || error{
    /// `MERGE_AUTOSTASH` names something not shaped like a stash: a commit
    /// with at least two parents.
    NotAStash,
};

/// Whom ending what is under way is told to: a log's line and the hooks.
pub const Ending = struct {
    /// Who puts a merge's autostash on the stash list. With `null` it stays
    /// at `MERGE_AUTOSTASH`: the list is a log, whose lines each name
    /// someone.
    who: ?object.Signature,
    /// The `reference-transaction` hook, told of each ref.
    hooks: ?*hooks.Runner,
};

/// git's `remove_branch_state`, which ends every checkout and reset that
/// moves the whole working tree: nothing of a pick, a revert or a merge
/// under way is left. Of a sequence only its last pick takes the rest with
/// it. `AUTO_MERGE` goes with the picks' refs and again with the merge's
/// state, so a hook is told of it twice.
pub fn endAll(io: Io, repo: *Repository, ending: Ending) ErrorNamespace.Error!void {
    try endLastPick(io, repo, ending.hooks);
    try endMerge(io, repo, ending.hooks);
    if (ending.who) |who| try storeAutostash(io, repo, who, ending.hooks);
}

/// The directory a sequence of picks or reverts is kept in.
pub const sequence_dir = "sequencer";

/// The sequence's instructions, from the one it stopped at on.
pub const sequence_todo = sequence_dir ++ "/todo";

/// Whether a pick or a revert waits to be concluded: `CHERRY_PICK_HEAD` or
/// `REVERT_HEAD` is there. One that cannot be read is not, as in git; no
/// memory to read it with is an error, and says nothing of it.
pub fn isPicking(io: Io, repo: *Repository) error{ OutOfMemory, Canceled }!bool {
    const root = repo.refStore().root();
    inline for (.{ .cherry_pick_head, .revert_head }) |ref| {
        const found = root.read(repo.allocator(), io, ref) catch |err| switch (err) {
            error.OutOfMemory, error.Canceled => |e| return e,
            else => null,
        };
        if (found != null) return true;
    }
    return false;
}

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
///
/// The sequence goes first and the pick after it: wherever this stops, the
/// pick is still one to end, and the next call takes away what is left.
pub fn endLastPick(io: Io, repo: *Repository, runner: ?*hooks.Runner) ErrorNamespace.Error!void {
    if (try isPicking(io, repo) and try atLast(io, repo)) try removeState(io, repo, sequence_dir);
    try endPick(io, repo, runner);
}

/// Remove `sub_path` of the git directory, where the state of an operation
/// that is over was kept. A cancel waits until all of it is gone: half of it
/// is an operation nothing can go on with or abort.
pub fn removeState(io: Io, repo: *Repository, sub_path: []const u8) Io.Dir.DeleteTreeError!void {
    const protection = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(protection);
    try repo.gitDirectory().deleteTree(io, sub_path);
}

/// Whether the sequence has one instruction left, the one it stopped at:
/// git's `have_finished_the_last_pick`. One that cannot be read is not at
/// its last, as in git; one with no instructions at all has nothing to go on
/// with, and is what a removal left that did not come to its end.
fn atLast(io: Io, repo: *Repository) error{ OutOfMemory, Canceled }!bool {
    const text = (state_file.read(repo.allocator(), io, repo.gitDirectory(), sequence_todo) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Canceled => return error.Canceled,
        else => return false,
    }) orelse return true;
    defer repo.allocator().free(text);
    const end = std.mem.findScalar(u8, text, '\n') orelse return true;
    return end + 1 == text.len;
}

/// Put a merge's autostash on the stash list without applying it, by `who`,
/// and forget `MERGE_AUTOSTASH`: git's `save_autostash_ref`.
pub fn storeAutostash(io: Io, repo: *Repository, who: object.Signature, runner: ?*hooks.Runner) ErrorNamespace.Error!void {
    const root: ref_names.Root = .merge_autostash;
    const commit = (try repo.refStore().root().read(repo.allocator(), io, root)) orelse return;
    try requireStash(io, repo, commit);
    try listStash(io, repo, commit, .{ .who = who, .message = "autostash", .hooks = runner });
    var tx = repo.beginRefs(runner);
    defer tx.deinit(io);
    try tx.change(root.name(), null, if (runner == null) .any else .{ .matches = commit }, .{ .no_deref = true });
    try tx.commit(io, null);
}

/// Refuse a `commit` not shaped like a stash.
fn requireStash(io: Io, repo: *Repository, commit: Oid) ErrorNamespace.Error!void {
    const db = repo.objectDatabase();
    const found = try db.read(io, commit);
    defer db.allocator().free(found.bytes);
    if (found.type != .commit) return error.NotAStash;
    var parsed = try object.Commit.parse(repo.allocator(), repo.objectFormat(), found.bytes);
    defer parsed.deinit();
    if (parsed.parents.len < 2) return error.NotAStash;
}

/// Whose line a stash's is in the list, what it says, and the hooks told.
pub const Listing = struct { who: object.Signature, message: []const u8, hooks: ?*hooks.Runner };

/// `refs/stash` moves to `commit`, and its log, which is the list, gains
/// the line, made if it was not there: git's `do_store_stash`.
pub fn listStash(io: Io, repo: *Repository, commit: Oid, listing: Listing) refs_mod.TransactionError!void {
    var tx = repo.beginRefs(listing.hooks);
    defer tx.deinit(io);
    try tx.update(ref_names.stash, .{ .direct = commit }, .any);
    try tx.commit(io, .{ .who = listing.who, .message = listing.message, .policy = .always });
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
