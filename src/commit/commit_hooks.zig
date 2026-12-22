//! The hooks git's history commands run around the commits they make:
//! `git merge`, `git cherry-pick`, `git revert` and `git rebase`, and the
//! `git commit` each of them hands a resolved stop to.
//!
//! Which hooks run, with which arguments, is not the same in each. A merge
//! that commits runs `pre-merge-commit`, `prepare-commit-msg` on
//! `MERGE_MSG` with `merge`, `commit-msg` and, once the branch has moved,
//! `post-merge`. A pick the sequencer commits itself runs
//! `prepare-commit-msg` on `COMMIT_EDITMSG` with `message`, and only when
//! that hook is there, then `post-commit`. A stop concluded by `git commit`
//! runs that command's four. The callers say which; this file holds what
//! they share: where the files are, as git names them to a hook -- relative
//! to the top of the working tree, `.git/MERGE_MSG`, when the git directory
//! is the `.git` there -- and the one sequence `git commit` runs:
//! `Hooks.preCommit`, then `stagedIndex`, the index as that hook left it,
//! then `Hooks.messageHooks`.

const Self = @This();

const std = @import("std");
const aegis = @import("aegis");
const seam = @import("input.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const object = @import("../object/object.zig");
const message = @import("../object/message.zig");
const ctype = @import("../text.zig").ctype;
const hooks = @import("../hooks.zig");
const repo_mod = @import("../repo/repo.zig");
const index_mod = @import("../index/index.zig");
const merge = @import("../merge/merge.zig");
const fs = @import("../fs/fs.zig");
const builtin = @import("builtin");

const Repository = repo_mod.Repository;

/// Errors from running the hooks.
pub const Error = hooks.Error || Allocator.Error || Io.Dir.RealPathError ||
    aegis.own.ReadFileError || fs.AtomicWriteError || error{NameTooLong};

/// Errors from `Hooks.preCommit` and `stagedIndex`.
pub const StagedError = Error || Repository.LockIndexError || error{
    /// The index holds a conflict, which no tree can record.
    UnmergedIndex,
};

/// The index a commit is made of, held under its lock: read once
/// `pre-commit` has run, so what the hook staged is in it. A conflict is
/// refused, its path in `blocked`. The caller writes the tree and commits
/// the index, which gives the lock up, before the message hooks: one of
/// them may run a git command that writes the index.
pub fn stagedIndex(io: Io, repo: *Repository, blocked: ?*merge.Blocked) Self.StagedError!Repository.LockedIndex {
    var locked = try repo.lockIndex(io);
    errdefer locked.deinit(io);
    try requireMerged(&locked.index, blocked);
    return locked;
}

fn requireMerged(index: *const index_mod.Index, blocked: ?*merge.Blocked) error{UnmergedIndex}!void {
    for (index.entries.items) |entry| {
        if (entry.stage == 0) continue;
        if (blocked) |b| b.set(entry.path);
        return error.UnmergedIndex;
    }
}

/// Whether `git commit` finds nothing said in a message cleaned as `cleanup`
/// says: git's `message_is_empty`. Blank lines and sign-offs say nothing. A
/// line the cleanup keeps does, a comment's too, and so does anything kept
/// `verbatim`.
pub fn saysNothing(text: []const u8, cleanup: message.Cleanup) bool {
    if (cleanup == .verbatim and text.len != 0) return false;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "Signed-off-by: ")) continue;
        for (line) |c| if (!ctype.isSpace(c)) return false;
    }
    return true;
}

/// A command's hooks: the runner, or `null` to run none, and whether the
/// ones `--no-verify` skips run.
pub const Hooks = struct {
    runner: ?*hooks.Runner,
    verify: bool,
    /// How git names the git directory to a hook: `.git`, or its whole path
    /// in a linked worktree or anywhere else.
    git_dir: []const u8,

    /// The hooks of `repo`, with paths named as git names them.
    pub const InitOptions = struct { runner: ?*hooks.Runner = null, verify: bool = true };

    pub fn init(arena: Allocator, io: Io, repo: *Repository, options: InitOptions) Self.Error!Hooks {
        const runner = options.runner;
        var h: Hooks = .{ .runner = runner, .verify = options.verify, .git_dir = ".git" };
        if (runner == null) return h;
        var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const git_path = try arena.dupe(u8, try fs.realPath(io, repo.gitDirectory(), &buf));
        if (repo.workDirectory()) |wt| {
            const top = try fs.realPath(io, wt, &buf);
            const expected = try std.mem.concat(arena, u8, &.{ top, "/.git" });
            if (std.mem.eql(u8, expected, git_path)) return h;
        }
        h.git_dir = git_path;
        return h;
    }

    /// `git_path(name)`: a file of the git directory as a hook is handed it.
    pub fn path(h: *const Hooks, arena: Allocator, name: []const u8) Allocator.Error![]const u8 {
        const path_name = try std.Io.Dir.path.join(arena, &.{ h.git_dir, name });
        // Git hands hook scripts slash-separated paths on Windows too.
        if (builtin.target.os.tag == .windows) std.mem.replaceScalar(u8, path_name, '\\', '/');
        return path_name;
    }

    /// What the commit hooks are told: `GIT_INDEX_FILE`, and the author git
    /// exports while `git commit` runs, when it does.
    pub fn env(h: *const Hooks, arena: Allocator, author: ?object.Signature) Allocator.Error!hooks.Runner.CommitEnv {
        return .{ .index_path = try h.path(arena, "index"), .author = author };
    }

    /// Whether a hook would run for `event`.
    pub fn exists(h: *const Hooks, io: Io, event: []const u8) bool {
        const runner = h.runner orelse return false;
        return runner.exists(io, event);
    }

    /// `git commit`'s `pre-commit`, when verifying: what that command runs
    /// first, with the index unlocked, since the hook may stage. Where there
    /// is one, a conflict in the index is refused before it runs, as git
    /// refuses it, its path in `blocked`. What is committed is the index as
    /// it is afterwards, `stagedIndex`.
    pub const PreCommitInputs = struct { author: ?object.Signature = null, blocked: ?*merge.Blocked = null };
    pub fn preCommit(h: *const Hooks, arena: Allocator, io: Io, repo: *Repository, inputs: PreCommitInputs) Self.StagedError!void {
        const runner = h.runner orelse return;
        if (!h.verify) return;
        if (h.exists(io, "pre-commit")) {
            var index = try repo.openIndex(io);
            defer index.deinit();
            try requireMerged(&index, inputs.blocked);
        }
        _ = try runner.preCommit(io, try h.env(arena, inputs.author));
    }

    /// What `messageHooks` starts from.
    pub const MessageInputs = struct { text: []const u8, source: hooks.Runner.MessageSource, author: ?object.Signature = null };
    /// The hooks a message goes through: `text` into `COMMIT_EDITMSG`,
    /// `prepare-commit-msg` with `source`, then `commit-msg` when
    /// verifying. The message is what the file holds afterwards; without
    /// hooks it is `text` and no file is written. A commit of the index runs
    /// `preCommit` first and reads `stagedIndex` after it, which holds what
    /// `pre-commit` staged.
    pub fn messageHooks(h: *const Hooks, arena: Allocator, io: Io, repo: *Repository, inputs: MessageInputs) Self.Error![]const u8 {
        const runner = h.runner orelse return inputs.text;
        const e = try h.env(arena, inputs.author);
        try fs.atomicWrite(io, repo.gitDirectory(), "COMMIT_EDITMSG", inputs.text, .{ .prefix = ".relic-msg-", .sync = .none });
        const message_path = try h.path(arena, "COMMIT_EDITMSG");
        _ = try runner.prepareCommitMsg(io, e, message_path, .{ .source = inputs.source, .commit = null });
        if (h.verify) _ = try runner.commitMsg(io, e, message_path);
        return seam.file(io, repo.gitDirectory(), "COMMIT_EDITMSG", arena, .message);
    }

    /// `post-commit`, once the branch has moved. It cannot undo anything.
    pub fn postCommit(h: *const Hooks, arena: Allocator, io: Io, author: ?object.Signature) Self.Error!void {
        const runner = h.runner orelse return;
        _ = try runner.postCommit(io, try h.env(arena, author));
    }
};
