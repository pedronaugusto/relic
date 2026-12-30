//! Replaying commits: `git cherry-pick` and `git revert`, one commit or a
//! sequence of them.
//!
//! A pick is a three-way merge of the commit into `HEAD` with the commit's
//! parent as the ancestor, and a revert the same with the two swapped; the
//! commit it makes keeps the original author, takes the original message
//! (with `-x` and `--signoff` lines added by git's trailer rules), and logs
//! `cherry-pick: <subject>` or `revert: <subject>`. A sequence keeps its
//! state where git keeps it -- `.git/sequencer/todo` with short names and
//! subjects, `head`, `abort-safety`, and `opts` holding only the options
//! that were asked for -- and a pick that stops leaves `CHERRY_PICK_HEAD`
//! or `REVERT_HEAD` and `MERGE_MSG`. That is the whole of the contract with
//! git: a sequence this stopped is continued, skipped or aborted by `git
//! cherry-pick`, and one git stopped is continued, skipped or aborted here.

const ErrorNamespace = @This();
const Self = @This();

const std = @import("std");
const expect = @import("shakedown").expect;
const aegis = @import("aegis");
const state_file = @import("../repo/state.zig");
const in_progress = @import("../repo/in_progress.zig");
const shakedown = @import("shakedown");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const hash = @import("../hash/hash.zig");
const object = @import("../object/object.zig");
const merge = @import("../merge/merge.zig");
const three_way = @import("../merge/three_way.zig");
const rev_walk = @import("../walk/walk.zig");
const diff = @import("../diff/diff.zig");
const signing_mod = @import("../object/signing.zig");
const hooks_mod = @import("../hooks.zig");
const commit_hooks_mod = @import("commit_hooks.zig");
const Grants = @import("../repo/grants.zig").Grants;
const Granted = @import("../repo/granted.zig").Granted;
const reset = @import("../worktree/reset.zig");
const head_mod = @import("../repo/head.zig");
const ref_names = @import("../names.zig").ref;
const message = @import("../object/message.zig");
const pretty = @import("../pretty/pretty.zig");
const trailer = @import("../object/trailer.zig");
const abbrev = @import("../odb/abbrev.zig");
const todo = @import("todo.zig");
const worktree = @import("../checkout/checkout.zig");
const merging = @import("merging.zig");
const under_way = @import("../repo/under_way.zig");
const rerere = @import("../merge/rerere.zig");
const config_mod = @import("../config/config.zig");
const repo_mod = @import("../repo/repo.zig");
const rev_parse = @import("../repo/rev_parse.zig");
const refs_mod = @import("../refs/refs.zig");
const durability = @import("../refs/durability.zig");
const diagnostic = @import("../report.zig").diagnostic;

const Oid = hash.Oid;
const Repository = repo_mod.Repository;

/// Errors from replaying commits.
pub const Error = error{
    /// `merge.conflictStyle` is bare or names a style git does not know,
    /// which git dies on.
    InvalidConflictStyle,
    /// `core.commentChar` or `core.commentString` is one git dies on: no
    /// value, empty, or holding a line break.
    InvalidCommentString,
    /// `commit.cleanup` is bare or, where git dies on it, names no mode git
    /// knows.
    InvalidCleanupMode,
    /// `.git/sequencer` already holds a cherry-pick or a revert.
    SequencerInProgress,
    /// There is no cherry-pick or revert to continue, skip or abort.
    NoSequencerInProgress,
    /// `MERGE_HEAD` is there: a merge is waiting to be concluded.
    MergeInProgress,
    /// `HEAD` names a branch with no commit yet, and the operation needs one.
    UnbornBranch,
    /// The commit is a merge and no mainline parent was named.
    MergeWithoutMainline,
    /// The mainline names a parent the commit does not have.
    NoSuchParent,
    /// The index still has conflicts.
    UnresolvedConflicts,
    /// A revert sequence was asked to cherry-pick, or the other way round.
    ActionMismatch,
    /// A state file that does not say what git writes there.
    MalformedState,
    /// The sequence was started with `--edit`, and an editor is not
    /// something this package opens.
    EditorRequested,
    /// The sequence names a merge strategy other than `ort` or
    /// `recursive`.
    UnsupportedStrategy,
    /// `revert.reference` asks for a message a person is meant to finish in
    /// an editor.
    RevertReferenceNeedsEditor,
    /// The commit would record no change and empty commits were not
    /// allowed; `CHERRY_PICK_HEAD` is left so the pick can be skipped or
    /// committed.
    EmptyCommit,
    /// The message left after cleanup is empty.
    EmptyMessage,
    /// A skip was asked for and nothing is waiting to be skipped.
    NothingToSkip,
    /// A name given names no commit.
    NotACommit,
} || pretty.Error || three_way.Error || head_mod.Error || todo.ParseError || refs_mod.ReadError || rerere.Error ||
    config_mod.ParseError || config_mod.ValueError || repo_mod.WriteError || commit_hooks_mod.Error || diff.BasicConfigError ||
    merging.Error;

/// Which replay.
pub const Action = enum {
    pick,
    revert,

    /// The word git uses in messages, logs and `todo` lines.
    pub fn name(a: Action) []const u8 {
        return switch (a) {
            .pick => "cherry-pick",
            .revert => "revert",
        };
    }

    fn command(a: Action) todo.Command {
        return switch (a) {
            .pick => .pick,
            .revert => .revert,
        };
    }

    fn headRef(a: Action) ref_names.Root {
        return switch (a) {
            .pick => .cherry_pick_head,
            .revert => .revert_head,
        };
    }
};

/// What becomes of a commit that ends up changing nothing: `--empty`.
pub const Empty = enum {
    /// Stop, as git does unless asked otherwise.
    stop,
    /// Commit it anyway: `--empty=keep`, `--keep-redundant-commits`.
    keep,
    /// Leave it out: `--empty=drop`.
    drop,
};

/// How commits are replayed. Everything but `who`, `blocked` and
/// `conflict_style` is recorded in a sequence's `opts` when it differs from
/// git's default, so a continuation picks it up whichever side continues.
pub const Options = struct {
    /// Who commits, and when; also who the reflog lines are by. A pick
    /// keeps the original author; a revert is by this identity.
    who: object.Signature,
    /// Stage the result and do not commit: `--no-commit`.
    no_commit: bool = false,
    /// Keep a commit that was empty to begin with: `--allow-empty`.
    allow_empty: bool = false,
    /// Allow a commit with an empty message: `--allow-empty-message`.
    allow_empty_message: bool = false,
    /// What to do with one that becomes empty.
    empty: Empty = .stop,
    /// `--signoff`.
    signoff: bool = false,
    /// `-x`: note which commit a pick came from.
    record_origin: bool = false,
    /// `--ff`: move `HEAD` to the commit itself when its parent is `HEAD`.
    allow_ff: bool = false,
    /// `-m`: which parent of a merge commit is the mainline, from one.
    mainline: ?u32 = null,
    /// `-X`: the strategy options, in the order given, as
    /// `strategy.Settings.apply` reads them. Kept in `opts` between steps.
    strategy_options: []const []const u8 = &.{},
    /// The filters the merged files go through, as
    /// `three_way.Options.grants` has them, and the hooks git runs:
    /// `prepare-commit-msg` and `post-commit` around each commit the
    /// sequence makes, and `git commit`'s four when a stop is continued.
    grants: Grants,
    /// `false` skips `pre-commit` and `commit-msg` when a stop is committed:
    /// `--no-verify`.
    verify: bool = true,
    /// Whether and how the commits are signed: `-S`, `-S<key>`,
    /// `--no-gpg-sign`, or `commit.gpgSign` by default, with the programs
    /// that sign. What was decided is kept between steps, as git keeps it.
    signing: signing_mod.Request = .{ .programs = null },
    /// Caller-owned output for a refused write or failed signing program.
    diagnostics: ?*repo_mod.Diagnostic = null,
    /// `--cleanup`: how the message is cleaned, in place of the default.
    cleanup: ?message.Cleanup = null,
    /// `null` asks `merge.conflictStyle`.
    conflict_style: ?merge.ConflictStyle = null,
    /// Treat a list of one commit as a sequence, with state in
    /// `.git/sequencer`, as git does for a range that names one commit. A
    /// single commit given on its own is otherwise picked without that
    /// state, as `git cherry-pick <commit>` does.
    sequence: bool = false,
    /// Where a refusal writes the path that caused it.
    blocked: ?*three_way.Blocked = null,
    /// Stage what a recorded resolution resolves: `--rerere-autoupdate`,
    /// `--no-rerere-autoupdate`, or `rerere.autoUpdate` when `null`.
    rerere_autoupdate: ?bool = null,
};

/// Why a replay stopped.
pub const Stop = enum {
    /// A pick or a revert conflicted; resolve, stage, and continue.
    conflict,
    /// A pick would change nothing and empty commits are not allowed; skip
    /// it, or commit it anyway.
    empty,
};

/// What a replay did.
pub const Outcome = struct {
    pub const Error = ErrorNamespace.Error;

    gpa: Allocator,
    arena: std.heap.ArenaAllocator.State,
    /// `null` when every commit was applied.
    stopped: ?Stop = null,
    /// The commit the replay stopped at.
    stopped_at: ?Oid = null,
    /// The paths left conflicted, sorted.
    conflicts: []const three_way.Conflict = &.{},
    /// The commits made, in order.
    made: []const Oid = &.{},
    /// In a sparse checkout, the paths the last commit applied left otherwise
    /// than the patterns say: `three_way.Outcome.despite_patterns`.
    despite_patterns: []const []const u8 = &.{},

    /// Release the outcome.
    pub fn deinit(o: *Outcome) void {
        var arena = o.arena.promote(o.gpa);
        arena.deinit();
        o.* = undefined;
    }
};

/// Cherry-pick `commits` in order onto `HEAD`.
pub fn pick(gpa: Allocator, io: Io, repo: *Repository, commits: []const Oid, options: Options) Self.Error!Outcome {
    return durability.toEnd(repo.refStore(), pickSteps, .{ gpa, io, repo, commits, options });
}

fn pickSteps(gpa: Allocator, io: Io, repo: *Repository, commits: []const Oid, options: Options) Self.Error!Outcome {
    diagnostic.reset(options.diagnostics);
    try initConfig(repo);
    return start(gpa, io, repo, .pick, commits, options);
}

/// Revert `commits` in order.
pub fn revert(gpa: Allocator, io: Io, repo: *Repository, commits: []const Oid, options: Options) Self.Error!Outcome {
    return durability.toEnd(repo.refStore(), revertSteps, .{ gpa, io, repo, commits, options });
}

fn revertSteps(gpa: Allocator, io: Io, repo: *Repository, commits: []const Oid, options: Options) Self.Error!Outcome {
    diagnostic.reset(options.diagnostics);
    try initConfig(repo);
    return start(gpa, io, repo, .revert, commits, options);
}

/// What git's `sequencer_init_config` dies on, which `git cherry-pick`
/// and `git revert` read before anything else, whatever they are asked
/// (`--continue`, `--skip`, `--abort` and `--quit` too), and a rebase as
/// it begins, goes on or skips: every value `git_diff_basic_config` dies
/// on (`diff.checkBasic`), a `diff.renameLimit` among them, where the
/// merge itself reads only the last.
pub fn initConfig(repo: *Repository) Error!void {
    _ = diff.RenameSettings.readLimit(repo.configuration()) catch return error.InvalidMergeSetting;
    try diff.checkBasic(repo.configuration());
}

/// Whether a cherry-pick or revert is waiting: a sequence in
/// `.git/sequencer`, or a single pick's `CHERRY_PICK_HEAD` or `REVERT_HEAD`.
pub fn inProgress(io: Io, repo: *Repository) (Allocator.Error || Io.Cancelable)!?Action {
    if (try lastCommand(repo.allocator(), io, repo)) |action| return action;
    if ((try repo.refStore().root().exists(repo.allocator(), io, .cherry_pick_head))) return .pick;
    if ((try repo.refStore().root().exists(repo.allocator(), io, .revert_head))) return .revert;
    return null;
}

//=========================================================================
// The state git keeps
//=========================================================================

const seq_dir = under_way.sequence_dir;
const todo_path = under_way.sequence_todo;
const head_path = "sequencer/head";
const safety_path = "sequencer/abort-safety";
const opts_path = "sequencer/opts";

/// The action the first line of `.git/sequencer/todo` names: the command a
/// stopped sequence of picks or reverts last ran, as git's
/// `sequencer_get_last_command` reads it (`in_progress.lastSequenced`). A
/// cancel that lands in the read is returned, and so is
/// `error.OutOfMemory`; any other failure to read the file is `null`, as
/// git reads it.
pub fn lastCommand(gpa: Allocator, io: Io, repo: *Repository) (Allocator.Error || Io.Cancelable)!?Action {
    return switch ((try in_progress.lastSequenced(gpa, io, repo)) orelse return null) {
        .pick => .pick,
        .revert => .revert,
    };
}

/// The options git records in `.git/sequencer/opts`, in git's order.
///
/// A revert records `edit = false`, which is what `git revert --no-edit`
/// records: this package never opens an editor, and a revert is the one
/// command git would otherwise open one for when it continues in a
/// terminal.
fn writeOpts(gpa: Allocator, io: Io, repo: *Repository, action: Action, options: Options) Error!void {
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    const w = &out.writer;
    var any = false;
    if (options.no_commit) {
        w.writeAll("[options]\n\tno-commit = true\n") catch return error.OutOfMemory;
        any = true;
    }
    if (action == .revert) {
        if (!any) w.writeAll("[options]\n") catch return error.OutOfMemory;
        any = true;
        w.writeAll("\tedit = false\n") catch return error.OutOfMemory;
    }
    const lines = [_]struct { on: bool, key: []const u8 }{
        .{ .on = options.allow_empty or options.empty == .keep, .key = "allow-empty" },
        .{ .on = options.allow_empty_message, .key = "allow-empty-message" },
        .{ .on = options.empty == .drop, .key = "drop-redundant-commits" },
        .{ .on = options.empty == .keep, .key = "keep-redundant-commits" },
        .{ .on = options.signoff, .key = "signoff" },
        .{ .on = options.record_origin, .key = "record-origin" },
        .{ .on = options.allow_ff, .key = "allow-ff" },
    };
    for (lines) |line| {
        if (!line.on) continue;
        if (!any) w.writeAll("[options]\n") catch return error.OutOfMemory;
        any = true;
        w.print("\t{s} = true\n", .{line.key}) catch return error.OutOfMemory;
    }
    if (options.mainline) |m| {
        if (!any) w.writeAll("[options]\n") catch return error.OutOfMemory;
        any = true;
        w.print("\tmainline = {d}\n", .{m}) catch return error.OutOfMemory;
    }
    // The signing decided on, with its key when one was named.
    if (try signs(repo, options.signing)) {
        if (!any) w.writeAll("[options]\n") catch return error.OutOfMemory;
        any = true;
        const value = try config_mod.escapeValue(gpa, options.signing.key orelse "");
        defer gpa.free(value);
        w.print("\tgpg-sign = {s}\n", .{value}) catch return error.OutOfMemory;
    }
    for (options.strategy_options) |word| {
        if (!any) w.writeAll("[options]\n") catch return error.OutOfMemory;
        any = true;
        const value = try config_mod.escapeValue(gpa, word);
        defer gpa.free(value);
        w.print("\tstrategy-option = {s}\n", .{value}) catch return error.OutOfMemory;
    }
    if (options.rerere_autoupdate) |on| {
        if (!any) w.writeAll("[options]\n") catch return error.OutOfMemory;
        any = true;
        w.print("\tallow-rerere-auto = {s}\n", .{if (on) "true" else "false"}) catch return error.OutOfMemory;
    }
    // git keeps `commit.cleanup` here as it keeps `--cleanup`: both are
    // its explicit cleanup.
    if (options.cleanup orelse try message.sequencerCleanup(repo.configuration())) |mode| {
        if (!any) w.writeAll("[options]\n") catch return error.OutOfMemory;
        any = true;
        w.print("\tdefault-msg-cleanup = {s}\n", .{@tagName(mode)}) catch return error.OutOfMemory;
    }
    if (any) try state_file.write(io, repo.gitDirectory(), opts_path, out.written());
}

/// Apply what `.git/sequencer/opts` says on top of `options`.
fn readOpts(gpa: Allocator, arena: Allocator, io: Io, repo: *Repository, options: *Options) Error!void {
    const text = (try state_file.read(gpa, io, repo.gitDirectory(), opts_path)) orelse return;
    defer gpa.free(text);
    try parseOpts(gpa, arena, text, options);
}

/// Errors from reading the `opts` file.
const OptsError = error{ MalformedState, EditorRequested, UnsupportedStrategy, OutOfMemory };

/// Read the settings in an `opts` file's text into `options`. The strategy
/// options are added to the ones `options` has, copied into `arena`.
fn parseOpts(gpa: Allocator, arena: Allocator, text: []const u8, options: *Options) OptsError!void {
    var parsed = config_mod.Config.parseText(gpa, text, .local) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.MalformedState,
    };
    defer parsed.deinit();
    var words: std.ArrayList([]const u8) = .empty;
    try words.appendSlice(arena, options.strategy_options);
    // git's `populate_opts_cb`: every key is `options.<name>`, every
    // value given, and the switches booleans and nothing else (a count is
    // "invalid value" there).
    for (parsed.entries.items) |entry| {
        if (!std.mem.eql(u8, entry.section, "options") or entry.has_subsection) return error.MalformedState;
        const value = entry.value orelse return error.MalformedState;
        const key = entry.name;
        const is_switch = for ([_][]const u8{ "no-commit", "edit", "allow-empty", "allow-empty-message", "drop-redundant-commits", "keep-redundant-commits", "signoff", "record-origin", "allow-ff", "allow-rerere-auto" }) |name| {
            if (std.mem.eql(u8, key, name)) break true;
        } else false;
        const on = if (!is_switch) false else switch (config_mod.parseBoolOrInt(value) catch return error.MalformedState) {
            .boolean => |b| b,
            .integer => return error.MalformedState,
        };
        if (std.mem.eql(u8, key, "no-commit")) {
            options.no_commit = on;
        } else if (std.mem.eql(u8, key, "edit")) {
            if (on) return error.EditorRequested;
        } else if (std.mem.eql(u8, key, "allow-empty")) {
            options.allow_empty = on;
        } else if (std.mem.eql(u8, key, "allow-empty-message")) {
            options.allow_empty_message = on;
        } else if (std.mem.eql(u8, key, "drop-redundant-commits")) {
            if (on) options.empty = .drop;
        } else if (std.mem.eql(u8, key, "keep-redundant-commits")) {
            if (on) options.empty = .keep;
        } else if (std.mem.eql(u8, key, "signoff")) {
            options.signoff = on;
        } else if (std.mem.eql(u8, key, "record-origin")) {
            options.record_origin = on;
        } else if (std.mem.eql(u8, key, "allow-ff")) {
            options.allow_ff = on;
        } else if (std.mem.eql(u8, key, "mainline")) {
            const n = config_mod.parseInteger(c_int, value) catch return error.MalformedState;
            options.mainline = if (n > 0) std.math.cast(u32, n) orelse return error.MalformedState else null;
        } else if (std.mem.eql(u8, key, "strategy")) {
            if (!std.mem.eql(u8, value, "ort") and !std.mem.eql(u8, value, "recursive")) return error.UnsupportedStrategy;
        } else if (std.mem.eql(u8, key, "gpg-sign")) {
            options.signing.sign = .always;
            options.signing.key = if (value.len == 0) null else try arena.dupe(u8, value);
        } else if (std.mem.eql(u8, key, "strategy-option")) {
            try words.append(arena, try arena.dupe(u8, value));
        } else if (std.mem.eql(u8, key, "default-msg-cleanup")) {
            // `get_cleanup_mode(value, 1)`: as with an editor, and dying on
            // a mode it does not know.
            options.cleanup = message.cleanupMode(value, true) catch return error.MalformedState;
        } else if (std.mem.eql(u8, key, "allow-rerere-auto")) {
            options.rerere_autoupdate = on;
        } else return error.MalformedState;
    }
    options.strategy_options = try words.toOwnedSlice(arena);
}

/// Write `abort-safety`: where `HEAD` is now, so an abort can tell whether
/// something else has moved it since.
fn updateAbortSafety(gpa: Allocator, io: Io, repo: *Repository) Error!void {
    if (!try state_file.exists(io, repo.gitDirectory(), seq_dir)) return;
    var head = try head_mod.read(gpa, io, repo);
    defer head.deinit(gpa);
    try writeAbortSafety(io, repo, head.oid);
}

/// `updateAbortSafety` where `HEAD` was just moved to `at`, by a caller that
/// holds cancels off from the move on: none comes between the two, after
/// which an abort would take the move for another's.
fn followHead(io: Io, repo: *Repository, at: Oid) Error!void {
    if (try state_file.exists(io, repo.gitDirectory(), seq_dir)) try writeAbortSafety(io, repo, at);
}

fn writeAbortSafety(io: Io, repo: *Repository, at: ?Oid) Error!void {
    var buf: [hash.max_hex_len + 1]u8 = undefined;
    var hex: [hash.max_hex_len]u8 = undefined;
    const text = std.mem.print(&buf, "{s}\n", .{if (at) |oid| oid.hex(&hex) else ""}) catch aegis.assert.never("a hex name is at most max_hex_len digits, which the buffer holds with its newline");
    try state_file.write(io, repo.gitDirectory(), safety_path, text);
}

fn removeSequencerState(io: Io, repo: *Repository) Error!void {
    try under_way.removeState(io, repo, seq_dir);
}

//=========================================================================
// One pick
//=========================================================================

/// What `do_pick_commit` needs to know about one run.
const Replay = struct {
    gpa: Allocator,
    arena: Allocator,
    io: Io,
    repo: *Repository,
    action: Action,
    options: Options,
    comment: []const u8,
    /// How trailers are read, for `-x` and `--signoff`.
    trailers: trailer.Settings,
    abbrev_len: usize,
    made: std.ArrayList(Oid) = .empty,
    conflicts: []const three_way.Conflict = &.{},
    despite_patterns: []const []const u8 = &.{},

    fn short(r: *Replay, oid: Oid) Error![]const u8 {
        var buf: [hash.max_hex_len]u8 = undefined;
        return r.arena.dupe(u8, try abbrev.unique(r.io, r.repo.objectDatabase(), oid, r.abbrev_len, &buf));
    }
};

const Picked = enum { committed, conflicted, empty, dropped, staged };

/// A commit read into the arena: its bytes, and the commit with its
/// message and people in `i18n.commitEncoding`, as git's `get_message`
/// converts a picked commit (`log` for the log's encoding, which the
/// instruction sheet's subjects are in), and the parents it has here: none
/// at a shallow repository's boundary.
fn readCommit(r: *Replay, oid: Oid, in: enum { commit, log }) Error!struct { bytes: []const u8, commit: object.Commit } {
    const found = try r.repo.objectDatabase().read(r.io, oid);
    defer r.repo.objectDatabase().allocator().free(found.bytes);
    if (found.type != .commit) return error.NotACommit;
    const bytes = try r.arena.dupe(u8, found.bytes);
    const config = r.repo.configuration();
    const output = switch (in) {
        .commit => try message.commitEncoding(config),
        .log => try message.logOutputEncoding(config),
    };
    const shown = try pretty.reencodeCommit(r.arena, bytes, output);
    var commit = try object.Commit.parse(r.arena, r.repo.objectFormat(), shown.bytes);
    commit.parents = rev_walk.parentsOf(r.repo.objectDatabase(), oid, commit.parents);
    return .{ .bytes = bytes, .commit = commit };
}

/// `do_pick_commit` for a cherry-pick or a revert.
fn pickOne(r: *Replay, oid: Oid) Error!Picked {
    const gpa = r.gpa;
    const io = r.io;
    const repo = r.repo;
    const arena = r.arena;

    var head = try head_mod.read(gpa, io, repo);
    defer head.deinit(gpa);
    var locked_index = try repo.lockIndex(io);
    defer locked_index.deinit(io);
    const index = &locked_index.index;
    for (index.entries.items) |entry| {
        if (entry.stage != 0) {
            if (r.options.blocked) |b| b.set(entry.path);
            return error.UnmergedIndex;
        }
    }
    // With `--no-commit` the merge starts from what is staged; otherwise
    // from `HEAD`, and the index must be `HEAD`.
    const head_tree: Oid = if (r.options.no_commit)
        try worktree.writeTree(gpa, io, index, repo.objectDatabase())
    else if (head.oid) |h|
        try repo.commitTree(io, h)
    else
        repo.objectFormat().emptyTree();

    const picked = try readCommit(r, oid, .commit);
    const commit = picked.commit;
    const parent = try mainlineParent(commit.parents, r.options.mainline);

    const subject = message.subjectLine(commit.message);
    const short_name = try r.short(oid);
    const label = try arena.print("{s} ({s})", .{ short_name, subject });
    const parent_label = try arena.print("parent of {s}", .{label});

    // `--ff`: the commit sits on `HEAD` already.
    if (r.options.allow_ff and !r.options.no_commit) {
        const ff = if (parent) |p| (head.oid != null and p.eql(head.oid.?)) else head.oid == null;
        if (ff) return pickForward(r, &locked_index, .{ .head = head, .old = head_tree, .oid = oid, .new = commit.tree });
    }

    var msg: std.ArrayList(u8) = .empty;
    var base_tree: ?Oid = null;
    var next_tree: ?Oid = null;
    var base_label: []const u8 = undefined;
    var next_label: []const u8 = undefined;
    switch (r.action) {
        .revert => {
            if (try repo.configuration().getBool("revert.reference", false)) return error.RevertReferenceNeedsEditor;
            base_tree = commit.tree;
            base_label = label;
            next_tree = if (parent) |p| try repo.commitTree(io, p) else null;
            next_label = if (parent != null) parent_label else "(empty tree)";
            var w: std.Io.Writer.Allocating = .fromArrayList(r.arena, &msg);
            const written = revertMessage(&w.writer, subject, oid, if (commit.parents.len > 1) parent else null);
            msg = w.toArrayList();
            written catch return error.OutOfMemory;
        },
        .pick => {
            base_tree = if (parent) |p| try repo.commitTree(io, p) else null;
            base_label = if (parent != null) parent_label else "(empty tree)";
            next_tree = commit.tree;
            next_label = label;
            try msg.appendSlice(arena, message.fromSubject(commit.message));
            if (r.options.record_origin) {
                var hex: [hash.max_hex_len]u8 = undefined;
                try message.appendCherryPicked(arena, &msg, oid.hex(&hex), r.trailers);
            }
        },
    }
    if (r.options.signoff) try message.appendSignoff(arena, &msg, r.options.who, r.trailers);

    const style = r.options.conflict_style orelse try merge.configuredStyle(repo.configuration());
    var outcome = try three_way.apply(gpa, io, repo, .{ .index = index, .base = base_tree, .ours = head_tree, .theirs = next_tree orelse repo.objectFormat().emptyTree() }, .{
        .blob = .{
            .conflict_style = style,
            .labels = .{ .ours = "HEAD", .base = base_label, .theirs = next_label },
            .algorithm = .histogram,
        },
        .strategy_options = r.options.strategy_options,
        .grants = r.options.grants,
        .blocked = r.options.blocked,
    });
    defer outcome.deinit();
    r.despite_patterns = try three_way.dupePaths(arena, outcome.despite_patterns);
    const clean = outcome.isClean();
    if (!clean) try noteConflicts(r, &msg, outcome.conflicts);
    {
        // A cancel waits until the pick in the index is on record: without
        // its pseudo-ref nothing could go on from it or abort it.
        const protection = io.swapCancelProtection(.blocked);
        defer _ = io.swapCancelProtection(protection);
        try locked_index.commit(io);
        try repo.refStore().root().write(repo.allocator(), io, .auto_merge, .{ .oid = outcome.auto_merge, .hooks = r.options.grants.hooks });
        try state_file.write(io, repo.gitDirectory(), "MERGE_MSG", msg.items);
        // The pseudo-ref a continuation reads the commit back from.
        switch (r.action) {
            .pick => if (!r.options.no_commit) try repo.refStore().root().write(repo.allocator(), io, .cherry_pick_head, .{ .oid = oid, .hooks = r.options.grants.hooks }),
            .revert => if (r.options.no_commit or !clean) try repo.refStore().root().write(repo.allocator(), io, .revert_head, .{ .oid = oid, .hooks = r.options.grants.hooks }),
        }
    }
    if (!clean) {
        try updateAbortSafety(gpa, io, repo);
        // git runs rerere once the pick has stopped.
        _ = try rerere.afterStop(gpa, io, repo, .{ .arena = arena, .autoupdate = r.options.rerere_autoupdate, .grants = r.options.grants });
        return .conflicted;
    }

    return finishPick(r, head, commit, outcome.tree.?, msg.items);
}

/// A picked commit that sits on `HEAD` already, and the two trees.
const Forward = struct { head: head_mod.Head, old: Oid, oid: Oid, new: Oid };

/// `--ff`: `HEAD` moves to the commit picked, which is not made again.
fn pickForward(r: *Replay, locked_index: *Repository.LockedIndex, to: Forward) Error!Picked {
    const gpa = r.gpa;
    const io = r.io;
    const repo = r.repo;
    const index = &locked_index.index;
    // A merge goes round what is staged beside it; a pick does not.
    if (try three_way.indexDiffers(r.arena, io, repo.objectDatabase(), index, to.old)) |path| {
        if (r.options.blocked) |b| b.set(path);
        return error.DirtyIndex;
    }
    var outcome = try three_way.fastForward(gpa, io, repo, .{ .index = index, .old = to.old, .new = to.new }, .{ .blocked = r.options.blocked, .grants = r.options.grants });
    defer outcome.deinit();
    r.despite_patterns = try three_way.dupePaths(r.arena, outcome.despite_patterns);
    const log = try r.arena.print("{s}: fast-forward", .{r.action.name()});
    {
        // A cancel waits until `HEAD` is where the index is.
        const protection = io.swapCancelProtection(.blocked);
        defer _ = io.swapCancelProtection(protection);
        try locked_index.commit(io);
        try head_mod.advance(io, repo, to.head, to.oid, .{ .who = r.options.who, .message = log, .hooks = r.options.grants.hooks });
        try followHead(io, repo, to.oid);
    }
    try r.made.append(r.arena, to.oid);
    return .committed;
}

/// The parent a pick or revert is against: the `mainline` one of a merge,
/// the only one, or none for a root commit.
fn mainlineParent(parents: []const Oid, mainline: ?u32) Error!?Oid {
    if (parents.len > 1) {
        const m = mainline orelse return error.MergeWithoutMainline;
        if (m == 0 or m > parents.len) return error.NoSuchParent;
        return parents[m - 1];
    }
    if (mainline) |m| if (m > 1) return error.NoSuchParent;
    return if (parents.len == 1) parents[0] else null;
}

/// Leave a stopped pick's conflicts at the foot of its message, commented,
/// and in the run.
fn noteConflicts(r: *Replay, msg: *std.ArrayList(u8), conflicts: []const three_way.Conflict) Error!void {
    const arena = r.arena;
    const copied = try arena.dupe(three_way.Conflict, conflicts);
    const paths = try arena.alloc([]const u8, conflicts.len);
    for (copied, paths) |*c, *path| {
        c.path = try arena.dupe(u8, c.path);
        path.* = c.path;
    }
    // Under the scissors line when the cleanup git's opts hold is
    // `scissors`, from `--cleanup` or `commit.cleanup`.
    const mode = r.options.cleanup orelse try message.sequencerCleanup(r.repo.configuration()) orelse .verbatim;
    try message.appendConflictsHint(arena, msg, paths, r.comment, mode);
    r.conflicts = copied;
}

/// A clean pick's end: dropped or kept when it changes nothing, staged
/// under `--no-commit`, or committed with `msg` through the commit hooks.
fn finishPick(r: *Replay, head: head_mod.Head, commit: object.Commit, tree: Oid, msg: []const u8) Error!Picked {
    const gpa = r.gpa;
    const io = r.io;
    const repo = r.repo;
    const arena = r.arena;
    // Whether the result changes anything, and what to do if not.
    var allow_empty_commit = false;
    const head_commit_tree = if (head.oid) |h| try repo.commitTree(io, h) else repo.objectFormat().emptyTree();
    if (tree.eql(head_commit_tree)) {
        const parent_tree = if (commit.parents.len != 0) try repo.commitTree(io, commit.parents[0]) else repo.objectFormat().emptyTree();
        const originally_empty = parent_tree.eql(commit.tree);
        if (originally_empty) {
            allow_empty_commit = r.options.allow_empty or r.options.empty == .keep;
        } else switch (r.options.empty) {
            .keep => allow_empty_commit = true,
            .drop => {
                try repo.refStore().root().delete(repo.allocator(), io, .cherry_pick_head, r.options.grants.hooks);
                try state_file.remove(io, repo.gitDirectory(), "MERGE_MSG");
                try repo.refStore().root().delete(repo.allocator(), io, .auto_merge, r.options.grants.hooks);
                try updateAbortSafety(gpa, io, repo);
                return .dropped;
            },
            .stop => {},
        }
    }
    if (r.options.no_commit) {
        try updateAbortSafety(gpa, io, repo);
        return .staged;
    }
    if (tree.eql(head_commit_tree) and !allow_empty_commit) {
        try updateAbortSafety(gpa, io, repo);
        return .empty;
    }

    // `--cleanup`, from the `opts` file too, then `commit.cleanup`: either
    // is git's explicit cleanup, which `-x` and `--signoff` follow.
    const cleanup = r.options.cleanup orelse try message.sequencerCleanup(repo.configuration()) orelse
        message.sequencerDefault(r.options.signoff or r.options.record_origin);
    // `try_to_commit`: `prepare-commit-msg` sees the message before it is
    // cleaned, in `COMMIT_EDITMSG`, when the hook is there at all.
    const commit_hooks = try commit_hooks_mod.Hooks.init(arena, io, repo, .{ .runner = r.options.grants.hooks, .verify = r.options.verify });
    var text: []const u8 = msg;
    if (commit_hooks.exists(io, "prepare-commit-msg")) {
        try state_file.write(io, repo.gitDirectory(), "COMMIT_EDITMSG", text);
        _ = try commit_hooks.runner.?.prepareCommitMsg(io, try commit_hooks.env(arena, null), try commit_hooks.path(arena, "COMMIT_EDITMSG"), .{ .source = .message, .commit = null });
        text = (try state_file.read(arena, io, repo.gitDirectory(), "COMMIT_EDITMSG")) orelse "";
    }
    const cleaned = try message.cleanup(arena, text, message.uncut(cleanup), r.comment);
    if (cleaned.len == 0 and !r.options.allow_empty_message) return error.EmptyMessage;
    const made = try repo.writeCommit(io, .{
        .tree = tree,
        .parents = if (head.oid) |h| &.{h} else &.{},
        .author = switch (r.action) {
            .pick => commit.author,
            .revert => r.options.who,
        },
        // A pick's author is the commit's line as it stands.
        .author_line = if (r.action == .pick) commit.author_line else null,
        .committer = r.options.who,
        .message = cleaned,
        .signing = r.options.signing,
    }, .{ .diagnostics = r.options.diagnostics });
    const log = try arena.print("{s}: {s}", .{ r.action.name(), firstLine(cleaned) });
    try head_mod.advance(io, repo, head, made, .{ .who = r.options.who, .message = log, .hooks = r.options.grants.hooks });
    {
        const protection = io.swapCancelProtection(.blocked);
        defer _ = io.swapCancelProtection(protection);
        try followHead(io, repo, made);
    }
    try commit_hooks.postCommit(arena, io, null);
    // git removes it after a revert too, where it never was.
    try repo.refStore().root().delete(repo.allocator(), io, .cherry_pick_head, r.options.grants.hooks);
    try state_file.remove(io, repo.gitDirectory(), "MERGE_MSG");
    // A `post-commit` hook may have moved `HEAD` itself.
    if (r.options.grants.hooks != null) try updateAbortSafety(gpa, io, repo);
    try r.made.append(arena, made);
    return .committed;
}

/// The subject a reflog line quotes: up to the first newline.
fn firstLine(text: []const u8) []const u8 {
    const end = std.mem.findScalar(u8, text, '\n') orelse text.len;
    return text[0..end];
}

/// `sequencer_format_revert_message`: `Revert "<subject>"`, or `Reapply
/// "<subject>"` for a revert of a revert, and the commit reverted, and for
/// a merge the parent its changes are reversed against.
pub fn revertMessage(w: *std.Io.Writer, subject: []const u8, oid: Oid, merge_parent: ?Oid) std.Io.Writer.Error!void {
    const prefix = "Revert \"";
    if (std.mem.startsWith(u8, subject, prefix) and !std.mem.startsWith(u8, subject[prefix.len..], prefix)) {
        try w.writeAll("Reapply \"");
        try w.writeAll(subject[prefix.len..]);
        try w.writeByte('\n');
    } else {
        try w.writeAll(prefix);
        try w.writeAll(subject);
        try w.writeAll("\"\n");
    }
    var hex: [hash.max_hex_len]u8 = undefined;
    try w.writeAll("\nThis reverts commit ");
    try w.writeAll(oid.hex(&hex));
    if (merge_parent) |p| {
        try w.writeAll(", reversing\nchanges made to ");
        try w.writeAll(p.hex(&hex));
    }
    try w.writeAll(".\n");
}

//=========================================================================
// Sequences
//=========================================================================

fn newReplay(gpa: Allocator, arena: Allocator, io: Io, repo: *Repository, action: Action, options: Options) Error!Replay {
    return .{
        .gpa = gpa,
        .arena = arena,
        .io = io,
        .repo = repo,
        .action = action,
        .options = options,
        .comment = (try message.Comment.read(repo.configuration())).text(),
        .trailers = try message.trailerSettings(arena, repo.configuration()),
        .abbrev_len = abbrev.defaultLength(repo.configuration(), repo.objectDatabase()),
    };
}

fn start(gpa: Allocator, io: Io, repo: *Repository, action: Action, commits: []const Oid, options: Options) Error!Outcome {
    var arena_instance: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena_instance.deinit();
    const arena = arena_instance.allocator();
    if (commits.len == 0) return error.NotACommit;
    if ((try merging.inProgress(io, repo))) return error.MergeInProgress;

    var r = try newReplay(gpa, arena, io, repo, action, options);
    var held: Granted = try .init(io, repo, options.grants);
    defer held.deinit(io);
    r.options.grants = held.grants();

    if (commits.len == 1 and !options.sequence) {
        const picked = try pickOne(&r, commits[0]);
        return finishOutcome(&r, &arena_instance, picked, commits[0]);
    }

    if ((try lastCommand(gpa, io, repo)) != null) return error.SequencerInProgress;
    // The sheet git writes: short names and first-line subjects.
    var items: std.ArrayList(todo.Item) = .empty;
    for (commits) |oid| {
        const read = try readCommit(&r, oid, .log);
        try items.append(arena, .{ .command = action.command(), .commit = oid, .arg = message.subjectLine(read.commit.message) });
    }
    var head = try head_mod.read(gpa, io, repo);
    defer head.deinit(gpa);
    if (head.oid == null and action == .revert) return error.UnbornBranch;
    repo.gitDirectory().createDir(io, seq_dir, .default_dir) catch |err| switch (err) {
        error.PathAlreadyExists => return error.SequencerInProgress,
        else => |e| return e,
    };
    errdefer dropUnbegun(io, repo);
    var hex: [hash.max_hex_len]u8 = undefined;
    const head_text = if (head.oid) |oid| try arena.print("{s}\n", .{oid.hex(&hex)}) else "\n";
    try state_file.write(io, repo.gitDirectory(), head_path, head_text);
    try writeOpts(gpa, io, repo, action, options);
    try updateAbortSafety(gpa, io, repo);
    return runSequence(&r, &arena_instance, items.items);
}

/// Take away the directory of a sequence an error stopped before its sheet
/// was written: it is no sequence to go on with or to abort, and it would
/// refuse the next one. The error that stopped it is the one to tell.
fn dropUnbegun(io: Io, repo: *Repository) void {
    const protection = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(protection);
    if (state_file.exists(io, repo.gitDirectory(), todo_path) catch true) return;
    removeSequencerState(io, repo) catch |err| std.log.warn("could not remove '{s}': {t}", .{ seq_dir, err });
}

/// Work through `items`, writing what is left to `todo` before each one, as
/// `pick_commits` does; the sequencer's directory goes when the last one is
/// done.
fn runSequence(r: *Replay, arena_instance: *std.heap.ArenaAllocator, items: []const todo.Item) Error!Outcome {
    const sheet: Sheet = try .of(r, items);
    for (items, 0..) |item, at| {
        try sheet.save(r, at);
        const picked = try pickOne(r, item.commit.?);
        switch (picked) {
            .committed, .dropped, .staged => {},
            .conflicted, .empty => return finishOutcome(r, arena_instance, picked, item.commit.?),
        }
    }
    try removeSequencerState(r.io, r.repo);
    return finishOutcome(r, arena_instance, .committed, null);
}

fn finishOutcome(r: *Replay, arena_instance: *std.heap.ArenaAllocator, picked: Picked, at: ?Oid) Outcome {
    const stopped: ?Stop = switch (picked) {
        .conflicted => .conflict,
        .empty => .empty,
        else => null,
    };
    return .{
        .gpa = r.gpa,
        .arena = arena_instance.state,
        .stopped = stopped,
        .stopped_at = if (stopped != null) at else null,
        .conflicts = if (stopped == .conflict) r.conflicts else &.{},
        .made = r.made.items,
        .despite_patterns = r.despite_patterns,
    };
}

/// The sheet of a sequence as it begins, and where each instruction starts
/// in it: what is left at any step is the end of it, as git's `save_todo`
/// writes it.
const Sheet = struct {
    bytes: []const u8,
    starts: []const usize,

    /// `items` with the short names git writes, in `r.arena`.
    fn of(r: *Replay, items: []const todo.Item) Error!Sheet {
        const Short = struct {
            replay: *Replay,
            out_of_memory: *bool,

            pub fn shorten(s: @This(), oid: Oid, buf: *[hash.max_hex_len]u8) []const u8 {
                // The full name where no short one is found, which reads back
                // as well; a cancel is put back for the write that follows.
                return abbrev.unique(s.replay.io, s.replay.repo.objectDatabase(), oid, s.replay.abbrev_len, buf) catch |err| {
                    if (err == error.Canceled) s.replay.io.recancel();
                    if (err == error.OutOfMemory) s.out_of_memory.* = true;
                    return oid.hex(buf);
                };
            }
        };
        const starts = try r.arena.alloc(usize, items.len);
        var out: std.Io.Writer.Allocating = .init(r.arena);
        var out_of_memory = false;
        for (items, starts) |item, *at| {
            at.* = out.written().len;
            todo.formatItem(&out.writer, item, .{}, Short{ .replay = r, .out_of_memory = &out_of_memory }) catch return error.OutOfMemory;
        }
        if (out_of_memory) return error.OutOfMemory;
        return .{ .bytes = out.written(), .starts = starts };
    }

    /// Write what is left from instruction `at` on to `sequencer/todo`.
    fn save(sheet: Sheet, r: *Replay, at: usize) Error!void {
        try state_file.write(r.io, r.repo.gitDirectory(), todo_path, sheet.bytes[sheet.starts[at]..]);
    }
};

/// How a sheet's names are resolved: any name a commit goes by, with its
/// tags peeled.
pub fn commitResolver(io: Io, repo: *Repository) ResolverContext {
    return .{ .repo = repo, .io = io };
}

/// The context `todo.parse` resolves names through.
pub const ResolverContext = struct {
    repo: *Repository,
    io: Io,
    /// What an abbreviation a commit and another object begin with names.
    /// git refuses it where it reads a sheet's instructions, a `merge -C`
    /// among them, and takes the commit where it looks one up by name: what
    /// a `merge` merges, a `reset`'s target, a rebase's branch, and the
    /// commit a `fixup!` subject names.
    shared: enum { nothing, commit } = .nothing,

    /// The commit `text` names, and how many parents it has; `null` where
    /// it names none. A cancel and `error.OutOfMemory` are returned, never
    /// taken for no commit.
    pub fn resolve(c: *ResolverContext, text: []const u8) (Allocator.Error || Io.Cancelable)!?todo.Resolved {
        const gpa = c.repo.allocator();
        var oid: ?Oid = null;
        if (text.len == c.repo.objectFormat().hexLen()) oid = Oid.parse(c.repo.objectFormat(), text) catch null;
        if (oid == null) {
            const short = c.repo.refStore().resolveShort(gpa, c.io, text) catch |err| switch (err) {
                error.Canceled, error.OutOfMemory => |e| return e,
                else => null,
            };
            if (short) |resolved| {
                gpa.free(resolved.name);
                oid = resolved.oid;
            }
        }
        if (oid == null and text.len >= rev_parse.min_short) oid = switch (c.shared) {
            .nothing => c.repo.objectDatabase().findPrefix(c.io, text) catch |err| switch (err) {
                error.Canceled, error.OutOfMemory => |e| return e,
                else => null,
            },
            .commit => rev_parse.shortCommit(gpa, c.io, c.repo.revisionSource(), text) catch |err| switch (err) {
                error.Canceled, error.OutOfMemory => |e| return e,
                else => null,
            },
        };
        const found = oid orelse return null;
        const end = c.repo.objectDatabase().peelTo(c.io, found, .commit) catch |err| switch (err) {
            error.Canceled, error.OutOfMemory => |e| return e,
            else => return null,
        };
        const peeled = end orelse return null;
        const read = c.repo.objectDatabase().read(c.io, peeled) catch |err| switch (err) {
            error.Canceled, error.OutOfMemory => |e| return e,
            else => return null,
        };
        defer c.repo.objectDatabase().allocator().free(read.bytes);
        var commit = object.Commit.parse(gpa, c.repo.objectFormat(), read.bytes) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            else => return null,
        };
        defer commit.deinit();
        return .{ .oid = peeled, .parents = rev_walk.parentsOf(c.repo.objectDatabase(), peeled, commit.parents).len };
    }
};

/// Read `.git/sequencer/todo`.
fn readTodo(r: *Replay) Error!todo.List {
    const text = (try state_file.read(r.arena, r.io, r.repo.gitDirectory(), todo_path)) orelse return error.NoSequencerInProgress;
    var context: ResolverContext = .{ .repo = r.repo, .io = r.io };
    const list = try todo.parse(r.arena, text, &context, .{ .comment = r.comment });
    if (list.count() == 0) return error.MalformedState;
    for (list.items.items) |item| {
        if (item.command == .comment) continue;
        if (item.command != r.action.command()) return error.ActionMismatch;
    }
    return list;
}

/// Commit what is staged for the pick `CHERRY_PICK_HEAD` or `REVERT_HEAD`
/// names: what `git cherry-pick --continue` runs `git commit --no-edit
/// --cleanup=strip` for.
fn commitStaged(r: *Replay) Error!Oid {
    const gpa = r.gpa;
    const io = r.io;
    const repo = r.repo;
    const arena = r.arena;
    var head = try head_mod.read(gpa, io, repo);
    defer head.deinit(gpa);
    const picked = try repo.refStore().root().read(gpa, io, .cherry_pick_head);
    var author = r.options.who;
    if (picked) |oid| author = (try readCommit(r, oid, .commit)).commit.author;

    const commit_hooks = try commit_hooks_mod.Hooks.init(arena, io, repo, .{ .runner = r.options.grants.hooks, .verify = r.options.verify });
    commit_hooks.preCommit(arena, io, repo, .{ .author = author, .blocked = r.options.blocked }) catch |err| return unresolved(err);
    var locked_index = commit_hooks_mod.stagedIndex(io, repo, r.options.blocked) catch |err| return unresolved(err);
    defer locked_index.deinit(io);
    const tree = try worktree.writeTree(gpa, io, &locked_index.index, repo.objectDatabase());
    try locked_index.commit(io);
    const head_tree = if (head.oid) |h| try repo.commitTree(io, h) else repo.objectFormat().emptyTree();
    if (tree.eql(head_tree) and !r.options.allow_empty and r.options.empty != .keep) return error.EmptyCommit;

    const given = (try state_file.read(arena, io, repo.gitDirectory(), "MERGE_MSG")) orelse "";
    const raw = try commit_hooks.messageHooks(arena, io, repo, .{ .text = given, .source = .merge, .author = author });
    const cleaned = try message.cleanup(arena, raw, .strip, r.comment);
    if (commit_hooks_mod.saysNothing(cleaned, .strip) and !r.options.allow_empty_message) return error.EmptyMessage;
    const made = try repo.writeCommit(io, .{
        .tree = tree,
        .parents = if (head.oid) |h| &.{h} else &.{},
        .author = author,
        .committer = r.options.who,
        .message = cleaned,
        .signing = r.options.signing,
    }, .{ .diagnostics = r.options.diagnostics });
    const log = if (picked != null)
        try arena.print("commit (cherry-pick): {s}", .{firstLine(cleaned)})
    else
        try arena.print("commit: {s}", .{firstLine(cleaned)});
    try head_mod.advance(io, repo, head, made, .{ .who = r.options.who, .message = log, .hooks = r.options.grants.hooks });
    {
        // `HEAD` has moved: a cancel waits until nothing says the pick is
        // still to be committed.
        const protection = io.swapCancelProtection(.blocked);
        defer _ = io.swapCancelProtection(protection);
        try repo.refStore().root().deleteExisting(repo.allocator(), io, .cherry_pick_head, r.options.grants.hooks);
        try repo.refStore().root().deleteExisting(repo.allocator(), io, .revert_head, r.options.grants.hooks);
    }
    // The commit is `git commit`'s, which records resolutions as it ends.
    try rerere.afterCommit(gpa, io, repo, r.options.grants.hooks);
    try commit_hooks.postCommit(arena, io, author);
    try r.made.append(arena, made);
    return made;
}

/// A conflict left in the index by the name a stop gives it.
fn unresolved(err: commit_hooks_mod.StagedError) Error {
    return switch (err) {
        error.UnmergedIndex => error.UnresolvedConflicts,
        else => |e| e,
    };
}

/// Continue the cherry-pick or revert that stopped, whoever stopped it:
/// commit what is staged for the one that stopped, then carry on with the
/// rest of the sequence.
pub fn proceed(gpa: Allocator, io: Io, repo: *Repository, options: Options) Self.Error!Outcome {
    return durability.toEnd(repo.refStore(), proceedSteps, .{ gpa, io, repo, options });
}

fn proceedSteps(gpa: Allocator, io: Io, repo: *Repository, options: Options) Self.Error!Outcome {
    diagnostic.reset(options.diagnostics);
    try initConfig(repo);
    var arena_instance: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena_instance.deinit();
    const arena = arena_instance.allocator();
    const action = (try inProgress(io, repo)) orelse return error.NoSequencerInProgress;
    var opts = options;
    try readOpts(gpa, arena, io, repo, &opts);
    var held: Granted = try .init(io, repo, options.grants);
    defer held.deinit(io);
    opts.grants = held.grants();
    var r = try newReplay(gpa, arena, io, repo, action, opts);

    if (!try state_file.exists(io, repo.gitDirectory(), todo_path)) {
        _ = try commitStaged(&r);
        return finishOutcome(&r, &arena_instance, .committed, null);
    }
    const list = try readTodo(&r);
    if (try under_way.isPicking(io, repo)) _ = try commitStaged(&r);
    try requireIndexIsHead(&r);
    // The first line is the pick that stopped, done now one way or another.
    var rest: std.ArrayList(todo.Item) = .empty;
    var first = true;
    for (list.items.items) |item| {
        if (item.command == .comment) continue;
        if (first) {
            first = false;
            continue;
        }
        try rest.append(arena, item);
    }
    if (rest.items.len == 0) {
        try removeSequencerState(io, repo);
        return finishOutcome(&r, &arena_instance, .committed, null);
    }
    return runSequence(&r, &arena_instance, rest.items);
}

fn requireIndexIsHead(r: *Replay) Error!void {
    var index = try r.repo.openIndex(r.io);
    defer index.deinit();
    var head = try head_mod.read(r.gpa, r.io, r.repo);
    defer head.deinit(r.gpa);
    const head_tree = if (head.oid) |h| try r.repo.commitTree(r.io, h) else r.repo.objectFormat().emptyTree();
    for (index.entries.items) |entry| {
        if (entry.stage != 0) return error.UnresolvedConflicts;
    }
    const tree = try worktree.writeTree(r.gpa, r.io, &index, r.repo.objectDatabase());
    if (!tree.eql(head_tree)) return error.DirtyIndex;
}

/// Leave out the pick that stopped and carry on with the rest.
pub fn skip(gpa: Allocator, io: Io, repo: *Repository, given: Options) Self.Error!Outcome {
    return durability.toEnd(repo.refStore(), skipSteps, .{ gpa, io, repo, given });
}

fn skipSteps(gpa: Allocator, io: Io, repo: *Repository, given: Options) Self.Error!Outcome {
    diagnostic.reset(given.diagnostics);
    try initConfig(repo);
    const action = (try inProgress(io, repo)) orelse return error.NoSequencerInProgress;
    if (!(try repo.refStore().root().exists(repo.allocator(), io, action.headRef()))) {
        if (!try abortIsSafe(gpa, io, repo)) return error.NothingToSkip;
    }
    var held: Granted = try .init(io, repo, given.grants);
    defer held.deinit(io);
    var options = given;
    options.grants = held.grants();
    try resetMerge(gpa, io, repo, try currentHead(gpa, io, repo), .{
        .who = options.who,
        .blocked = options.blocked,
        .grants = options.grants,
    });
    if (!try state_file.exists(io, repo.gitDirectory(), seq_dir)) {
        const arena_instance: std.heap.ArenaAllocator = .init(gpa);
        return .{ .gpa = gpa, .arena = arena_instance.state };
    }
    return proceed(gpa, io, repo, options);
}

/// Stop the cherry-pick or revert and put `HEAD`, the index and the
/// working tree back to where it began -- unless something else has moved
/// `HEAD` since the sequence last did, in which case `HEAD` is left where it
/// is, as git leaves it. The state goes either way.
pub fn abort(gpa: Allocator, io: Io, repo: *Repository, given: ResetOptions) Self.Error!void {
    return durability.toEnd(repo.refStore(), abortSteps, .{ gpa, io, repo, given });
}

fn abortSteps(gpa: Allocator, io: Io, repo: *Repository, given: ResetOptions) Self.Error!void {
    try initConfig(repo);
    var options = given;
    options.target_name = null;
    const text = (try state_file.read(gpa, io, repo.gitDirectory(), head_path)) orelse {
        if (!try under_way.isPicking(io, repo)) return error.NoSequencerInProgress;
        return resetMerge(gpa, io, repo, try currentHead(gpa, io, repo), options);
    };
    defer gpa.free(text);
    // `sequencer_rollback`: the first line, all of it one object name.
    const nl = std.mem.findScalar(u8, text, '\n') orelse if (text.len == 0) return error.MalformedState else text.len;
    const start_oid = Oid.parse(repo.objectFormat(), text[0..nl]) catch return error.MalformedState;
    if (start_oid.isZero()) return error.UnbornBranch;
    if (try abortIsSafe(gpa, io, repo)) try resetMerge(gpa, io, repo, start_oid, options);
    try removeSequencerState(io, repo);
}

/// Forget the sequence and leave everything else as it is: `--quit`. A
/// merge's autostash goes on the stash list, by `who`. `runner`'s
/// `reference-transaction` hook is told of the root refs removed.
pub fn quit(io: Io, repo: *Repository, who: object.Signature, runner: ?*hooks_mod.Runner) Self.Error!void {
    return durability.toEnd(repo.refStore(), quitSteps, .{ io, repo, who, runner });
}

fn quitSteps(io: Io, repo: *Repository, who: object.Signature, runner: ?*hooks_mod.Runner) Self.Error!void {
    try initConfig(repo);
    try removeSequencerState(io, repo);
    try under_way.endAll(io, repo, .{ .who = who, .hooks = runner });
}

/// Where `HEAD` is; git names it by its object name when it resets to it.
fn currentHead(gpa: Allocator, io: Io, repo: *Repository) Error!Oid {
    var head = try head_mod.read(gpa, io, repo);
    defer head.deinit(gpa);
    return head.oid orelse error.UnbornBranch;
}

/// Whether `HEAD` is still where the sequence last put it.
fn abortIsSafe(gpa: Allocator, io: Io, repo: *Repository) Error!bool {
    var head = try head_mod.read(gpa, io, repo);
    defer head.deinit(gpa);
    const text = (try state_file.read(gpa, io, repo.gitDirectory(), safety_path)) orelse {
        return head.oid == null;
    };
    defer gpa.free(text);
    // `rollback_is_safe`: trimmed, then `get_oid_hex`, which refuses an
    // empty file as git dies on it.
    const expected = state_file.oidHex(repo.objectFormat(), std.mem.trim(u8, text, " \t\n\r")) orelse return error.MalformedState;
    return head.oid != null and head.oid.?.eql(expected);
}

/// Ref identity, diagnostics and filters for a merge reset and an abort.
pub const ResetOptions = struct {
    who: object.Signature,
    blocked: ?*three_way.Blocked = null,
    /// The filters the files put back go through, as `reset.Options.grants`
    /// has them, and the `reference-transaction` hook, told of `ORIG_HEAD`,
    /// `HEAD` and the root refs removed.
    grants: Grants,
    /// What the reflog says `resetMerge` moved to, as git writes there what
    /// the person typed: `topic`, `HEAD~2`. With `null` it is the commit's
    /// name, or `HEAD` without a target. An abort names the commit whatever
    /// this says.
    target_name: ?[]const u8 = null,
};

/// `git reset --merge <commit>`, `HEAD` when `target` is `null`: the index
/// and the working tree go back to the commit, keeping changes that were
/// never part of what is undone, `HEAD` moves there, `ORIG_HEAD` records
/// where it was, and every trace of a command in progress goes.
pub fn resetMerge(
    gpa: Allocator,
    io: Io,
    repo: *Repository,
    target: ?Oid,
    options: ResetOptions,
) Self.Error!void {
    return durability.toEnd(repo.refStore(), resetMergeSteps, .{ gpa, io, repo, target, options });
}

fn resetMergeSteps(
    gpa: Allocator,
    io: Io,
    repo: *Repository,
    target: ?Oid,
    options: ResetOptions,
) Self.Error!void {
    const who = options.who;
    const blocked = options.blocked;
    var head = try head_mod.read(gpa, io, repo);
    defer head.deinit(gpa);
    const current = head.oid orelse return error.UnbornBranch;
    const to = target orelse current;
    var hex: [hash.max_hex_len]u8 = undefined;
    const log = try gpa.print("reset: moving to {s}", .{options.target_name orelse if (target) |oid| oid.hex(&hex) else "HEAD"});
    defer gpa.free(log);
    var locked_index = try repo.lockIndex(io);
    defer locked_index.deinit(io);
    const index = &locked_index.index;
    try reset.toTree(gpa, io, repo, .{ .index = index, .tree = try repo.commitTree(io, to), .mode = .merge, .blocked = blocked, .grants = options.grants });
    try locked_index.commit(io);
    try repo.refStore().root().replace(repo.allocator(), io, .orig_head, .{ .oid = current, .hooks = options.grants.hooks });
    try head_mod.advance(io, repo, head, to, .{ .who = who, .message = log, .hooks = options.grants.hooks });
    try under_way.endAll(io, repo, .{ .who = who, .hooks = options.grants.hooks });
}

test "fuzz: any bytes are an opts file or a named error" {
    try shakedown.check(std.testing.allocator, {}, fuzzOpts, .{});
}

fn fuzzOpts(_: void, case: *shakedown.Case) anyerror!void {
    var input: [256]u8 = undefined;
    const text = input[0..shakedown.gen.intRange(case.source, usize, 0, input.len)];
    case.source.bytes(text);
    var options: Options = .{ .who = undefined, .grants = .none };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    parseOpts(std.testing.allocator, arena.allocator(), text, &options) catch |err| switch (err) {
        error.MalformedState, error.EditorRequested, error.UnsupportedStrategy => return,
        error.OutOfMemory => return err,
    };
}

test "an opts file with a mainline past any parent number is malformed" {
    var options: Options = .{ .who = undefined, .grants = .none };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    try expect.failure(error.MalformedState, parseOpts(std.testing.allocator, arena.allocator(), "[options]\n\tmainline = 99999999999\n", &options));
    try parseOpts(std.testing.allocator, arena.allocator(), "[options]\n\tmainline = 2\n\tsignoff = true\n", &options);
    try expect.equal(@as(?u32, 2), options.mainline);
    try std.testing.expect(options.signoff);
}

/// Whether `request` signs, `commit.gpgSign` deciding when it does not say:
/// what git records for the rest of a sequence.
pub fn signs(repo: *Repository, request: signing_mod.Request) config_mod.ValueError!bool {
    return switch (request.sign) {
        .always => true,
        .never => false,
        .config => try repo.configuration().getBool("commit.gpgsign", false),
    };
}

test "sequencer settings preserve allocation resource failures" {
    const Check = struct {
        fn run(gpa: Allocator) !void {
            var arena: std.heap.ArenaAllocator = .init(gpa);
            defer arena.deinit();
            var options: Options = .{ .who = undefined, .grants = .none };
            try parseOpts(gpa, arena.allocator(), "[options]\nsignoff = true\nmainline = 2\n", &options);
            try std.testing.expect(options.signoff);
        }
    };
    {
        var no_resize = shakedown.alloc.NoResize.init(std.testing.allocator);
        try std.testing.checkAllAllocationFailures(no_resize.allocator(), Check.run, .{});
    }
}

test "sequencer signing policy refuses malformed values, and reads one without the configuration allocating" {
    const Read = struct {
        fn run(r: *Repository, request: signing_mod.Request) !bool {
            return signs(r, request);
        }
    };
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var no_resize = shakedown.alloc.NoResize.init(gpa);
    var failing = std.testing.FailingAllocator.init(no_resize.allocator(), .{ .fail_index = std.math.maxInt(usize) });
    var r = try Repository.create(failing.allocator(), io, tmp.dir, .{ .default_branch = "main" });
    defer r.deinit(io);
    try r.editConfig(io, &.{.{ .name = "commit.gpgsign", .value = "maybe" }}, .{});
    try expect.failure(error.NotABoolean, Read.run(&r, .{ .programs = null }));
    try std.testing.expect(try Read.run(&r, .{ .sign = .always, .programs = null }));
    try std.testing.expect(!try Read.run(&r, .{ .sign = .never, .programs = null }));
    try r.editConfig(io, &.{.{ .name = "commit.gpgsign", .value = "true" }}, .{});
    failing.fail_index = failing.alloc_index;
    defer failing.fail_index = std.math.maxInt(usize);
    try std.testing.expect(try Read.run(&r, .{ .programs = null }));
}

test "a reset to a SHA-256 commit records its whole name in the reflog" {
    const testgit = @import("../testing/git.zig");
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var fixture = try testgit.Repo.init(gpa, io, &.{"--object-format=sha256"});
    defer fixture.deinit();
    try fixture.writeFile(io, "f", "a\n");
    try fixture.exec(io, &.{ "add", "f" });
    try fixture.exec(io, &.{ "commit", "-qm", "one" });
    const hex = try fixture.line(io, &.{ "rev-parse", "HEAD" });
    defer gpa.free(hex);
    var repo = try Repository.open(gpa, io, fixture.dir, .{});
    defer repo.deinit(io);
    const who: object.Signature = .{ .name = "Fixture", .email = "fixture@example.com", .when_secs = 1700000000, .offset_minutes = 0 };
    try resetMerge(gpa, io, &repo, try Oid.parse(.sha256, hex), .{ .who = who, .grants = .none });
    const subject = try fixture.line(io, &.{ "reflog", "-1", "--format=%gs" });
    defer gpa.free(subject);
    const expected = try gpa.print("reset: moving to {s}", .{hex});
    defer gpa.free(expected);
    try std.testing.expectEqualStrings(expected, subject);
}
