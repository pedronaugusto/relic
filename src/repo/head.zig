//! HEAD as git's commands move it, and the files a command in progress
//! leaves beside it.
//!
//! When `HEAD` names a branch, a commit moves the branch and not `HEAD`, and
//! git writes the same line to both logs; when it is detached, `HEAD` itself
//! moves. Getting that wrong is quiet -- the commit is made, and `git reflog`
//! simply lacks it -- so every history-editing command here moves `HEAD`
//! through this one file. The root refs a command in progress writes
//! (`ORIG_HEAD`, `CHERRY_PICK_HEAD`, `REBASE_HEAD`, `AUTO_MERGE`) are the ref
//! store's (`refs.Store.root`); the state files (`MERGE_MSG`, the
//! sequencer's directory) are replaced whole, so a reader never sees half of
//! one.

const ErrorNamespace = @This();
const Self = @This();

const std = @import("std");
const aegis = @import("aegis");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const hash = @import("../hash/hash.zig");
const object = @import("../object/object.zig");
const refs_mod = @import("../refs/refs.zig");
const durability = @import("../refs/durability.zig");
const config_mod = @import("../config/config.zig");
const hooks = @import("../hooks.zig");
const repo_mod = @import("repo.zig");
const fs = @import("../fs/fs.zig");
const state_file = @import("state.zig");
const worktrees = @import("../checkout/worktrees.zig");

const Oid = hash.Oid;
const Repository = repo_mod.Repository;

/// Errors from moving `HEAD` or writing a state file.
pub const Error = refs_mod.TransactionError || fs.AtomicWriteError ||
    Io.Dir.CreateDirPathError || Io.Dir.DeleteTreeError || aegis.own.ReadFileError;

/// Where `HEAD` is.
pub const Head = struct {
    pub const Error = ErrorNamespace.Error;

    /// The ref `HEAD` names, such as `refs/heads/main`, or `null` when it is
    /// detached. Owned by the caller of `read`.
    branch: ?[]const u8,
    /// What `HEAD` resolves to, or `null` on an unborn branch.
    oid: ?Oid,

    /// Release the branch name.
    pub fn deinit(h: *Head, gpa: Allocator) void {
        if (h.branch) |b| gpa.free(b);
        h.* = undefined;
    }

    /// The branch's name without `refs/heads/`, or the whole ref when it is
    /// somewhere else. `null` when detached.
    pub fn shortName(h: *const Head) ?[]const u8 {
        const branch = h.branch orelse return null;
        if (std.mem.startsWith(u8, branch, "refs/heads/")) return branch["refs/heads/".len..];
        return branch;
    }
};

/// Read where `HEAD` is.
pub fn read(gpa: Allocator, io: Io, repo: *Repository) refs_mod.ReadError!Head {
    const raw = (try repo.refStore().read(gpa, io, "HEAD")) orelse return .{ .branch = null, .oid = null };
    switch (raw) {
        .direct => |oid| return .{ .branch = null, .oid = oid },
        .symbolic => |target| {
            errdefer gpa.free(target);
            const resolved = try repo.refStore().resolve(gpa, io, target);
            if (resolved) |r| gpa.free(r.name);
            return .{ .branch = target, .oid = if (resolved) |r| r.oid else null };
        },
    }
}

/// `read` for a `HEAD` about to go elsewhere, as `git checkout` reads it:
/// where the branch it names is broken -- a file that holds no ref, a
/// symbolic ref that comes back to itself -- it is on no branch and at no
/// commit, both `null`. `attach` and `detach` then leave that branch as it
/// is. `read` refuses there, so that nothing takes the branch for one with
/// no commit yet and commits to it.
pub fn readToLeave(gpa: Allocator, io: Io, repo: *Repository) refs_mod.ReadError!Head {
    return read(gpa, io, repo) catch |err| switch (err) {
        error.MalformedRef, error.SymbolicRefLoop, error.InvalidRefName, error.NameTooLong, error.BadPathName => .{ .branch = null, .oid = null },
        else => |e| return e,
    };
}

/// What a moved ref's log line says, and the hooks told of the move.
pub const Log = struct {
    who: object.Signature,
    message: []const u8,
    /// Told of the move by `reference-transaction`, or `null` for no hook.
    hooks: ?*hooks.Runner,
};

/// Move `HEAD` from where `from` says it is to `new`: the branch it names,
/// or `HEAD` itself when it is detached, with the same line in both logs.
/// A move to where it already is writes `HEAD`'s log alone, and only when
/// `HEAD` names a branch, as git does.
/// The ref must still hold `from.oid`, which is what stops a move racing a
/// second writer from losing that writer's commit.
///
/// A cancel ends it while it waits for a lock or the hook is asked, and
/// `HEAD` is then where it was. Once a ref has moved, the cancel is kept for
/// the task's next cancelation point, and between the move and the return
/// there is none: a caller that holds cancels off from the return on loses
/// nothing of what goes with the move.
pub fn advance(io: Io, repo: *Repository, from: Head, new: Oid, log: Log) Self.Error!void {
    // A move to where it already is changes no ref. git still writes the
    // line to `HEAD`'s log when `HEAD` names a branch, because its update of
    // `HEAD` through the branch is logged on its own; a detached `HEAD` that
    // stays put logs nothing. git tells the hook of it as of any move, so
    // with one the transaction is made, which logs the same.
    if (from.oid) |old| {
        if (log.hooks == null and old.eql(new)) {
            if (from.branch != null) try appendHeadLog(io, repo, old, new, log);
            return;
        }
    }
    const policy = repo.reflogPolicy();
    const expected: refs_mod.Expected = if (from.oid) |oid| .{ .matches = oid } else .must_not_exist;
    var tx = repo.beginRefs(log.hooks);
    defer tx.deinit(io);
    // The branch `HEAD` names is moved through `HEAD`, and the transaction
    // writes the line to both logs.
    try tx.update("HEAD", .{ .direct = new }, expected);
    try tx.commit(io, .{ .who = log.who, .message = log.message, .policy = policy });
}

/// Point `HEAD` straight at `new`, detaching it, with a line in its log.
pub fn detach(io: Io, repo: *Repository, old: ?Oid, new: Oid, log: Log) Self.Error!void {
    return durability.toEnd(repo.refStore(), detachExpecting, .{ io, repo, old, MoveInputs{ .expected = .any, .new = new }, log });
}

/// `detach` as git's `reset_working_tree` makes it for a rebase: it expects
/// `HEAD` to be at `old`, which the line `reference-transaction` is told
/// then shows.
pub fn detachFrom(io: Io, repo: *Repository, old: ?Oid, new: Oid, log: Log) Self.Error!void {
    const expected: refs_mod.Expected = if (log.hooks == null) .any else if (old) |oid| .{ .matches = oid } else .any;
    return durability.toEnd(repo.refStore(), detachExpecting, .{ io, repo, old, MoveInputs{ .expected = expected, .new = new }, log });
}

fn detachExpecting(io: Io, repo: *Repository, old: ?Oid, inputs: MoveInputs, log: Log) Self.Error!void {
    const new = inputs.new;
    var tx = repo.beginRefs(log.hooks);
    defer tx.deinit(io);
    try tx.change("HEAD", .{ .direct = new }, inputs.expected, .{ .no_deref = true });
    try tx.commit(io, null);
    try appendHeadLog(io, repo, old, new, log);
}

/// Remove `AUTO_MERGE`, as git's `remove_branch_state` and
/// `remove_merge_branch_state` do: it need not be there, and
/// `reference-transaction` is told each time.
pub fn dropAutoMerge(io: Io, repo: *Repository, runner: ?*hooks.Runner) refs_mod.TransactionError!void {
    try repo.refStore().root().delete(repo.allocator(), io, .auto_merge, runner);
}

/// Make `HEAD` name `branch` again, with a line in its log from `old` to
/// what the branch holds; none for a branch not born yet, as git's
/// `symbolic-ref` writes none.
pub fn attach(io: Io, repo: *Repository, branch: []const u8, old: ?Oid, log: Log) Self.Error!void {
    return durability.toEnd(repo.refStore(), attachSteps, .{ io, repo, branch, old, log });
}

fn attachSteps(io: Io, repo: *Repository, branch: []const u8, old: ?Oid, log: Log) Self.Error!void {
    var tx = repo.beginRefs(log.hooks);
    defer tx.deinit(io);
    try tx.update("HEAD", .{ .symbolic = branch }, .any);
    try tx.commit(io, null);
    const resolved = try repo.refStore().resolve(repo.allocator(), io, branch);
    const target = resolved orelse return;
    repo.allocator().free(target.name);
    try appendHeadLog(io, repo, old, target.oid, log);
}

/// The expected current value and replacement object, and whether a hook is
/// not told the value expected: `EditOptions.untold_old`.
pub const MoveInputs = struct { expected: refs_mod.Expected, new: Oid, untold_old: bool = false };

/// Move a branch that `HEAD` does not name, with a line in its log.
pub fn moveBranch(io: Io, repo: *Repository, branch: []const u8, inputs: MoveInputs, log: Log) Self.Error!void {
    const expected = inputs.expected;
    const new = inputs.new;
    var tx = repo.beginRefs(log.hooks);
    defer tx.deinit(io);
    try tx.change(branch, .{ .direct = new }, expected, .{ .untold_old = inputs.untold_old });
    try tx.commit(io, .{ .who = log.who, .message = log.message, .policy = repo.reflogPolicy() });
}

fn appendHeadLog(io: Io, repo: *Repository, old: ?Oid, new: Oid, log: Log) Error!void {
    try repo.refStore().appendLog(repo.allocator(), io, .{ .name = "HEAD", .old = old orelse Oid.zero(repo.objectFormat()), .new = new }, .{
        .who = log.who,
        .message = log.message,
        .policy = repo.reflogPolicy(),
    });
}

/// The branches some worktree holds, each with where that worktree is, as
/// git's `prepare_checked_out_branches` finds them for `branch_checked_out`:
/// each worktree's `HEAD`, the branch a rebase there is rebasing, the
/// branch a bisection there started from, and the refs a rebase there
/// will move. The main worktree is one, unless the repository is bare,
/// which `core.bare` says, or how it was opened where nothing does. The
/// map and its strings are `arena`'s.
pub fn checkedOutBranches(arena: Allocator, io: Io, repo: *Repository) CheckedOutError!std.StringHashMapUnmanaged([]const u8) {
    var map: std.StringHashMapUnmanaged([]const u8) = .empty;
    if (!repo.isMainBare()) if (try mainWorktreePath(arena, io, repo)) |main_path| {
        try addWorktreeBranches(arena, io, repo, &map, repo.commonDirectory(), "main-worktree/HEAD", main_path);
    };
    const listing = try worktrees.list(arena, io, repo.refStore());
    for (listing.entries) |entry| {
        const sub = try arena.print("worktrees/{s}", .{entry.name});
        var admin = repo.commonDirectory().openDir(io, sub, .{}) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => continue,
        };
        defer admin.close(io);
        try addWorktreeBranches(arena, io, repo, &map, admin, try arena.print("{s}/HEAD", .{sub}), try arena.dupe(u8, entry.path));
    }
    return map;
}

/// Where the main worktree is, whichever one `repo` was opened from, as
/// git's `get_main_worktree` says it: the directory the common `.git` is in,
/// or a common directory of another name itself. `null` when the common
/// directory has no path. It is `arena`'s.
pub fn mainWorktreePath(arena: Allocator, io: Io, repo: *const Repository) (Allocator.Error || Io.Cancelable)!?[]const u8 {
    var buf: [4096]u8 = undefined;
    const common = fs.realPath(io, repo.commonDirectory(), &buf) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => return null,
    };
    return try arena.dupe(u8, std.mem.cutSuffix(u8, common, "/.git") orelse common);
}

/// Errors from `checkedOutBranches`.
pub const CheckedOutError = refs_mod.ReadError || worktrees.Error || aegis.own.ReadFileError || config_mod.ValueError;

/// Where the worktree is whose bisection started from `ref`, a branch's
/// full name, or `null` when none did: git's `branch_bisecting`, which
/// `git branch -d` reports apart from a branch held otherwise. The path is
/// `arena`'s.
pub fn bisectingBranch(arena: Allocator, io: Io, repo: *Repository, ref: []const u8) CheckedOutError!?[]const u8 {
    if (!repo.isMainBare()) main: {
        const from = (try bisectedFrom(arena, io, repo, repo.commonDirectory())) orelse break :main;
        if (!std.mem.eql(u8, from, ref)) break :main;
        return try mainWorktreePath(arena, io, repo) orelse break :main;
    }
    const listing = try worktrees.list(arena, io, repo.refStore());
    for (listing.entries) |entry| {
        var admin = repo.commonDirectory().openDir(io, try arena.print("worktrees/{s}", .{entry.name}), .{}) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => continue,
        };
        defer admin.close(io);
        const from = (try bisectedFrom(arena, io, repo, admin)) orelse continue;
        if (std.mem.eql(u8, from, ref)) return try arena.dupe(u8, entry.path);
    }
    return null;
}

/// Where another worktree than this repository's own is that has `ref`, a
/// branch's full name, checked out, or that rebases or bisects it with its
/// `HEAD` detached; `null` when none does: git's `die_if_checked_out`,
/// which a command that moves its own `HEAD` to a branch asks. The path is
/// `arena`'s, and empty where it cannot be found out.
pub fn usedElsewhere(arena: Allocator, io: Io, repo: *Repository, ref: []const u8) CheckedOutError!?[]const u8 {
    const common = repo.commonDirectory();
    const own = repo.gitDirectory();
    if (!try repo.configuration().getBool("core.bare", false) and !try fs.sameFile(io, common, ".", own, ".")) {
        if (try holds(arena, io, repo, .{ .dir = .of(common), .head = "main-worktree/HEAD" }, ref)) {
            var buf: [Io.Dir.max_path_bytes]u8 = undefined;
            const path = fs.realPath(io, common, &buf) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                else => return "",
            };
            return try arena.dupe(u8, if (std.mem.endsWith(u8, path, "/.git")) path[0 .. path.len - "/.git".len] else path);
        }
    }
    const listing = try worktrees.list(arena, io, repo.refStore());
    for (listing.entries) |entry| {
        const sub = try arena.print("worktrees/{s}", .{entry.name});
        var admin = common.openDir(io, sub, .{}) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => continue,
        };
        defer admin.close(io);
        if (try fs.sameFile(io, admin, ".", own, ".")) continue;
        if (try holds(arena, io, repo, .{ .dir = .of(admin), .head = try arena.print("{s}/HEAD", .{sub}) }, ref)) return try arena.dupe(u8, entry.path);
    }
    return null;
}

/// A worktree's administrative directory, and its `HEAD` as the ref store
/// names it from here.
const Held = struct { dir: aegis.own.Unowned(Io.Dir), head: []const u8 };

/// git's `is_shared_symref`, for a branch.
fn holds(arena: Allocator, io: Io, repo: *Repository, wt: Held, ref: []const u8) CheckedOutError!bool {
    const value = (repo.refStore().read(arena, io, wt.head) catch |err| switch (err) {
        error.MalformedRef => return false,
        else => |e| return e,
    }) orelse return false;
    switch (value) {
        .symbolic => |target| return std.mem.eql(u8, target, ref),
        .direct => {},
    }
    const busy = try busyIn(arena, io, repo, wt.dir.get());
    for ([_]?[]const u8{ busy.rebasing, busy.bisecting }) |name| if (name) |n| if (std.mem.eql(u8, n, ref)) return true;
    return false;
}

/// What an operation in progress in a worktree is on, as git's
/// `is_worktree_being_rebased` and `is_worktree_being_bisected` read it
/// for `git branch -m`: full branch names, `arena`'s.
pub const Busy = struct {
    /// The branch a rebase there is rebasing: `rebase-merge`'s, or
    /// `rebase-apply`'s when that is no `am`.
    rebasing: ?[]const u8 = null,
    /// The branch a bisection there started from.
    bisecting: ?[]const u8 = null,
};

/// `Busy` for the worktree whose administrative directory is `dir`: the
/// common directory for the main worktree, `worktrees/<id>` for another.
pub fn busyIn(arena: Allocator, io: Io, repo: *Repository, dir: Io.Dir) CheckedOutError!Busy {
    var busy: Busy = .{ .bisecting = try bisectedFrom(arena, io, repo, dir) };
    // `wt_status_check_rebase`: `rebase-apply` with `applying` in it is an
    // `am`; `rebase-merge` is always a rebase.
    const not_am = (try state_file.read(arena, io, dir, "rebase-apply/applying")) == null;
    for ([_][]const u8{ "rebase-apply/head-name", "rebase-merge/head-name" }, [_]bool{ not_am, true }) |sub, counts| {
        const text = (try state_file.read(arena, io, dir, sub)) orelse continue;
        if (!counts) break;
        const name = if (std.mem.endsWith(u8, text, "\n")) text[0 .. text.len - 1] else text;
        if (std.mem.startsWith(u8, name, "refs/heads/")) busy.rebasing = name;
        break;
    }
    return busy;
}

/// The branch a bisection in `dir` started from, its full name, or `null`
/// when none is running (no `BISECT_LOG`) or it started from a detached `HEAD`, whose
/// `BISECT_START` names a commit.
fn bisectedFrom(arena: Allocator, io: Io, repo: *Repository, dir: Io.Dir) CheckedOutError!?[]const u8 {
    // `wt_status_check_bisect`: a bisection is running while its log is there.
    _ = dir.statFile(io, "BISECT_LOG", .{}) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return null,
        else => |e| return e,
    };
    const text = (try state_file.read(arena, io, dir, "BISECT_START")) orelse return null;
    const name = std.mem.trim(u8, text, " \t\r\n");
    if (name.len == 0) return null;
    // Text that is no object id is a branch name.
    if (isObjectId(repo.objectFormat(), name)) return null;
    return try arena.print("refs/heads/{s}", .{name});
}

/// Whether `text` is an object id of `kind`, as `Oid.parse` takes one:
/// its whole length in hexadecimal digits.
fn isObjectId(kind: hash.Kind, text: []const u8) bool {
    if (text.len != kind.hexLen()) return false;
    for (text) |c| if (!std.ascii.isHex(c)) return false;
    return true;
}

/// The branches the worktree whose `HEAD` is `head` holds: that `HEAD`,
/// read through the ref store, which a reftable repository keeps in its
/// tables, and what the operation in progress in `dir` is on.
fn addWorktreeBranches(arena: Allocator, io: Io, repo: *Repository, map: *std.StringHashMapUnmanaged([]const u8), dir: Io.Dir, head: []const u8, where: []const u8) CheckedOutError!void {
    const head_value = repo.refStore().read(arena, io, head) catch |err| switch (err) {
        // git's `get_worktrees` reads a `HEAD` it cannot take as nothing.
        error.MalformedRef => null,
        else => |e| return e,
    };
    if (head_value) |value| switch (value) {
        .symbolic => |target| try map.put(arena, target, where),
        .direct => {},
    };
    for ([_][]const u8{ "rebase-apply/head-name", "rebase-merge/head-name" }) |sub| {
        const text = (try state_file.read(arena, io, dir, sub)) orelse continue;
        // `get_branch`: one newline off the end.
        const name = if (std.mem.endsWith(u8, text, "\n")) text[0 .. text.len - 1] else text;
        if (std.mem.startsWith(u8, name, "refs/heads/")) try map.put(arena, name, where);
        break;
    }
    if (try bisectedFrom(arena, io, repo, dir)) |ref| try map.put(arena, ref, where);
    // `sequencer_get_update_refs_state`: a ref, its value before, its
    // value after, to each record; a record that does not read ends it.
    if (try state_file.read(arena, io, dir, "rebase-merge/update-refs")) |text| {
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |ref| {
            if (ref.len == 0) break;
            const before = lines.next() orelse break;
            const after = lines.next() orelse break;
            if (!isObjectId(repo.objectFormat(), before) or !isObjectId(repo.objectFormat(), after)) break;
            try map.put(arena, ref, where);
        }
    }
}
