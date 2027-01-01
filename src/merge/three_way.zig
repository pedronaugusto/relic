//! A merge of three trees carried into the index and the working tree.
//!
//! Every command that edits history does this one step: git's merge,
//! cherry-pick, revert and rebase all merge two trees against a third and
//! leave the result where a person works. A resolved path is staged and
//! written; a conflicted one is left at stages 1, 2 and 3 with the
//! conflict-marked text in the file. What the step must never do is lose
//! work, so everything it would overwrite is checked before anything is
//! written: something staged is refused, as is a change in the working tree
//! to a path the merge rewrites or removes, and an untracked file where the
//! merge puts one. A path the merge does not touch keeps whatever changes it
//! has, and an ignored file in the way is replaced, both as in git. A
//! submodule that holds anything is work too: a merge that puts a file or a
//! symlink where it stands is refused.

const ErrorNamespace = @This();
const Self = @This();

const std = @import("std");
const expect = @import("shakedown").expect;
const aegis = @import("aegis");
const Allocator = std.mem.Allocator;
const Io = std.Io;
/// The working tree as a merge holds it: the repository opened it and
/// closes it.
const WorkTree = aegis.own.Unowned(Io.Dir);

const hash = @import("../hash/hash.zig");
const index_mod = @import("../index/index.zig");
const sparse_index = @import("../index/sparse_index.zig");
const merge = @import("merge.zig");
const blob_merge = @import("blob_merge.zig");
const worktree = @import("../checkout/checkout.zig");
const names_path = @import("../names.zig").path;
const fs = @import("../fs/fs.zig");
const disk_names = @import("../fs.zig").disk_names;
const repo_mod = @import("../repo/repo.zig");
const ort = @import("ort.zig");
const octopus = @import("octopus.zig");
const put_back = @import("put_back.zig");
const rev_walk = @import("../walk/walk.zig");
const config_mod = @import("../config/config.zig");
const strategy = @import("strategy.zig");
const convert = @import("../checkout/convert.zig");
const two_way = @import("../checkout/two_way.zig");
const attributes = @import("../patterns.zig").attributes;
const sparse = @import("../patterns.zig").sparse;
const Grants = @import("../repo/grants.zig").Grants;
const diff = @import("../diff/diff.zig");
const object = @import("../object/object.zig");
const odb_mod = @import("../odb/odb.zig");
const abbrev = @import("../odb/abbrev.zig");
const order = @import("../text.zig").order;

const Oid = hash.Oid;
const Index = index_mod.Index;
const Repository = repo_mod.Repository;

/// Errors from carrying a merge into the working tree.
pub const Error = error{
    /// The index already holds a conflict, which has to be resolved first.
    UnmergedIndex,
    /// The index does not describe the tree the merge starts from:
    /// something is staged.
    DirtyIndex,
    /// A path the merge rewrites or removes has changes in the working tree.
    LocalChangesWouldBeOverwritten,
    /// The repository has no working tree.
    BareRepository,
    /// `diff.algorithm` names no line diff git has.
    UnknownDiffAlgorithm,
    /// A setting `merge_recursive_config` reads that git dies on:
    /// `merge.verbosity`, `diff.renameLimit` or `merge.renameLimit` not an
    /// `int` (or below -1, which git's assertion stops), `merge.renormalize`
    /// not a boolean, `diff.renames` or `merge.renames` neither a boolean
    /// nor `copies`, any of these or `merge.directoryRenames` a bare name.
    InvalidMergeSetting,
} || merge.Error || worktree.Error || repo_mod.Error || rev_walk.Error || strategy.Error || octopus.Error;

/// Where a refusal writes the path that caused it, so a caller can say which
/// file stood in the way without anything being allocated.
pub const Blocked = merge.Blocked;

/// The files a stopped merge could not put back.
pub const NotPutBack = put_back.NotPutBack;

/// How a merge is carried out.
pub const Options = struct {
    /// Labels, conflict style and favoured side for the content merges, and
    /// the line diff they start from: histogram, which is what git's merge
    /// machinery diffs with. `diff.algorithm` and then `strategy_options`
    /// have their say over the line diff and the favoured side.
    blob: merge.BlobOptions = .{ .algorithm = .histogram },
    /// The `-X` words, in the order given: `strategy.Settings.apply`.
    strategy_options: []const []const u8 = &.{},
    /// The filters the merged files are written through, and renormalized
    /// through. With none a required one is refused and any other passed
    /// over. No hook runs here.
    grants: Grants,
    /// Where a refusal writes the path that caused it.
    blocked: ?*Blocked = null,
    /// Keep the inner merges' messages, as git does at
    /// `GIT_MERGE_VERBOSITY=5`: `ort.Options.inner_messages`. So does a
    /// `merge.verbosity` of 5 or more.
    inner_messages: bool = false,
    /// Directory rename detection; `null` reads `merge.directoryRenames`.
    /// `git am`'s three-way fallback turns it off.
    directory_renames: ?ort.DirectoryRenames = null,
    /// git's `init_basic_merge_options`, as `git replay` and `git history`
    /// merge: `diff.algorithm` is not read.
    basic: bool = false,
    /// `--recurse-submodules`: what moves the submodules whose gitlinks the
    /// working tree takes, as `worktree.engine.Rules.submodules`. Without one a
    /// submodule's checkout is left where it is.
    submodules: ?*worktree.SubmoduleMover = null,
    /// Where each file the merge touches is noted before it is, for a caller
    /// that puts them back when it is stopped.
    touched: ?*put_back.Touched = null,
    /// `read-tree -n`: every change checked as `read-tree` without `-u`
    /// checks it -- what has changes of its own, not what stands in the
    /// way, since nothing is written -- and nothing written. The outcome
    /// says nothing was.
    dry_run: bool = false,
};

/// The index and tree identities for one working-tree merge.
pub const TreeInputs = struct {
    index: *Index,
    base: ?Oid = null,
    ours: Oid,
    theirs: Oid,
};

/// The index and commits for a recursive working-tree merge.
pub const CommitInputs = struct {
    index: *Index,
    ours: Oid,
    theirs: Oid,
    bases: ?[]const Oid = null,
};

/// The index and heads for an octopus working-tree merge.
pub const OctopusInputs = struct {
    index: *Index,
    head: Oid,
    heads: []const Oid,
};

/// One conflicted path.
pub const Conflict = struct {
    /// Owned by the outcome.
    path: []const u8,
    kind: merge.Conflict.Kind,
};

/// What a merge left behind.
pub const Outcome = struct {
    pub const Error = ErrorNamespace.Error;

    gpa: Allocator,
    arena: std.heap.ArenaAllocator.State,
    /// Sorted by path. Empty when the merge was clean.
    conflicts: []Conflict,
    /// The merged tree, when the merge was clean.
    tree: ?Oid,
    /// The tree of the working tree's merged state, markers and all: what
    /// git records as `AUTO_MERGE`. The merged tree when the merge was clean.
    auto_merge: Oid,
    /// Files written into the working tree.
    written: u32,
    /// Files removed from it.
    removed: u32,
    /// What git's merge says about the paths it merged, grouped by path.
    messages: []const ort.Message = &.{},
    /// Whether rename processing came out clean: `ort.Result.renames_clean`.
    renames_clean: bool = true,
    /// In a sparse checkout, the paths left otherwise than the patterns say,
    /// sorted: git's "not up to date and were left despite sparse patterns".
    /// `worktree.engine.followPatterns` says which.
    despite_patterns: []const []const u8 = &.{},

    /// Whether the merge is clean: every path reconciled, and no rename
    /// conflict that leaves none conflicted.
    pub fn isClean(o: *const Outcome) bool {
        return o.renames_clean and o.conflicts.len == 0;
    }

    /// Release the outcome.
    pub fn deinit(o: *Outcome) void {
        var arena = o.arena.promote(o.gpa);
        arena.deinit();
        o.* = undefined;
    }
};

const TreeEntry = worktree.TreeEntry;

/// Merge `theirs` into `ours` against `base`, trees all, and leave the result
/// in `index` and the repository's working tree.
///
/// `index` must describe `ours` exactly, with nothing staged beyond it:
/// `ours` is `HEAD`'s tree for a command that commits the result, and the
/// index's own tree for one that only stages it. The caller writes the index
/// afterwards; nothing about `HEAD` or any ref moves here.
pub fn apply(
    gpa: Allocator,
    io: Io,
    repo: *Repository,
    inputs: TreeInputs,
    options: Options,
) Self.Error!Outcome {
    return run(gpa, io, repo, inputs.index, .{ .trees = .{ .base = inputs.base, .ours = inputs.ours, .theirs = inputs.theirs } }, options);
}

/// Merge the commit `theirs` into the commit `ours`, their merge bases
/// merged into one first as git's recursive merge does, and leave the
/// result in `index` and the working tree. `bases` is in the order git
/// merges them, the oldest first, or `null` to find them. The labels'
/// `base` is not used: git names the ancestor itself.
pub fn applyCommits(
    gpa: Allocator,
    io: Io,
    repo: *Repository,
    inputs: CommitInputs,
    options: Options,
) Self.Error!Outcome {
    return run(gpa, io, repo, inputs.index, .{ .commits = .{ .ours = inputs.ours, .theirs = inputs.theirs, .bases = inputs.bases } }, options);
}

const Sides = union(enum) {
    trees: struct { base: ?Oid, ours: Oid, theirs: Oid },
    commits: struct { ours: Oid, theirs: Oid, bases: ?[]const Oid },
};

fn run(
    gpa: Allocator,
    io: Io,
    repo: *Repository,
    index: *Index,
    sides: Sides,
    options: Options,
) Error!Outcome {
    var arena_instance: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena_instance.deinit();
    const arena = arena_instance.allocator();
    const wt = repo.workDirectory() orelse return error.BareRepository;
    const db = repo.objectDatabase();

    try readyIndex(io, db, index, options.blocked);

    const ours = switch (sides) {
        .trees => |t| t.ours,
        .commits => |c| try repo.commitTree(io, c.ours),
    };
    // The index must be exactly `ours`. A cache tree whose root is valid
    // says what tree the index is, as git's `repo_index_has_changes` asks
    // it; without one, every entry is compared.
    try requireIndexIs(arena, io, db, index, ours, options.blocked);

    var state = try repo.loadWorktree(io, .{ .filters = options.grants.filters });
    defer state.deinit(io);
    var machinery: Machinery = undefined;
    try machinery.init(gpa, arena, io, repo, wt, .{ .rules = state.rules(), .options = options });
    defer machinery.deinit(io);
    var merged = switch (sides) {
        .trees => |t| try ort.trees(gpa, io, db, .{ .base = t.base, .ours = t.ours, .theirs = t.theirs }, machinery.ort),
        .commits => |c| blk: {
            var ort_options = machinery.ort;
            ort_options.labels.base = "";
            break :blk try ort.commits(gpa, io, db, .{ .ours = c.ours, .theirs = c.theirs, .bases = c.bases }, ort_options);
        },
    };
    defer merged.deinit();
    return carry(gpa, io, repo, index, &arena_instance, ours, state.rules(), .{
        .tree = merged.tree,
        .conflicted = merged.conflicted,
        .messages = merged.messages,
        .renormalize_read_attributes = merged.renormalize_read_attributes,
        .merged_attributes_blob = merged.merged_attributes_blob,
        .renames_clean = merged.renames_clean,
    }, options);
}

/// The index and trees of a fast-forward.
pub const MoveInputs = struct {
    index: *Index,
    /// The tree the index and the working tree are at: `null` is the
    /// empty tree, an unborn branch's.
    old: ?Oid,
    new: Oid,
};

/// git's `checkout_fast_forward`, a two-way `read-tree -m -u`: the index
/// and the working tree moved from the tree `old` to the tree `new`, what
/// the index stages beyond `old` kept. A path the move changes must be in
/// the index as `old` has it, and moves, or as `new` has it, and is left;
/// staged as neither, it is `error.DirtyIndex`, and so is a file staged
/// where the move needs a directory, or under a path it makes a file: git
/// drops that one without a word. Everything the move would
/// overwrite is checked first, by the rules a merge keeps. Nothing about
/// `HEAD` or any ref moves here.
pub fn fastForward(
    gpa: Allocator,
    io: Io,
    repo: *Repository,
    inputs: MoveInputs,
    options: Options,
) Self.Error!Outcome {
    const index = inputs.index;
    var arena_instance: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena_instance.deinit();
    const arena = arena_instance.allocator();
    if (repo.workDirectory() == null) return error.BareRepository;
    try readyIndex(io, repo.objectDatabase(), index, options.blocked);
    const exact = try indexDiffers(arena, io, repo.objectDatabase(), index, inputs.old) == null;
    var state = try repo.loadWorktree(io, .{ .filters = options.grants.filters });
    defer state.deinit(io);
    return carry(gpa, io, repo, index, &arena_instance, inputs.old, state.rules(), .{
        .tree = inputs.new,
        .conflicted = &.{},
        .two_way = true,
        .index_exact = exact,
    }, options);
}

/// Merge the commits `heads` into the commit `head` as git's octopus
/// strategy does, `octopus.commits`, and leave the result in `index`
/// and the working tree. Only the last head may leave conflicts; a conflict
/// before it fails the whole merge with nothing written.
pub fn applyOctopus(
    gpa: Allocator,
    io: Io,
    repo: *Repository,
    inputs: OctopusInputs,
    options: Options,
) Self.Error!Outcome {
    const index = inputs.index;
    const head = inputs.head;
    const heads = inputs.heads;
    var arena_instance: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena_instance.deinit();
    const arena = arena_instance.allocator();
    const db = repo.objectDatabase();
    if (repo.workDirectory() == null) return error.BareRepository;
    try readyIndex(io, db, index, options.blocked);
    const ours = try repo.commitTree(io, head);
    try requireIndexIs(arena, io, db, index, ours, options.blocked);
    var state = try repo.loadWorktree(io, .{ .filters = options.grants.filters });
    defer state.deinit(io);
    var merged = try octopus.commits(gpa, io, db, .{ .head = head, .heads = heads }, .{ .conflict_style = options.blob.conflict_style });
    defer merged.deinit();
    return carry(gpa, io, repo, index, &arena_instance, ours, state.rules(), .{
        .tree = merged.worktree_tree,
        .conflicted = merged.conflicted,
    }, options);
}

/// What a merge computed, for `carry` to put in place.
const Merged = struct {
    /// The working tree's merged state, markers and all.
    tree: Oid,
    conflicted: []const ort.Conflicted,
    messages: []const ort.Message = &.{},
    renormalize_read_attributes: bool = false,
    merged_attributes_blob: ?Oid = null,
    renames_clean: bool = true,
    /// A two-way move, `fastForward`'s: the index may stage more than the
    /// tree it starts from.
    two_way: bool = false,
    /// Whether the index was exactly the tree the merge starts from, and so
    /// once clean is exactly the merged tree.
    index_exact: bool = true,
};

/// What `desiredChanges` compares.
const MoveSides = struct { ours: ?Oid, merged: Merged };

/// Each path the merged tree changes against `ours`, with what the merged
/// tree has there: a walk past every subtree the two share, so a pick
/// costs what it changes. A two-way move goes by `two_way.move`.
fn desiredChanges(gpa: Allocator, arena: Allocator, io: Io, db: *odb_mod.Odb, index: *const Index, sides: MoveSides, blocked: ?*Blocked) Error!Desired {
    var tree_changes = try diff.tree(gpa, io, db, .{ .old = sides.ours, .new = sides.merged.tree }, .{});
    defer tree_changes.deinit();
    const changes = try arena.alloc(two_way.Change, tree_changes.items.len);
    for (tree_changes.items, changes) |change, *out| out.* = .{
        .path = try arena.dupe(u8, change.path()),
        .old = if (change.old) |e| .{ .mode = e.mode, .oid = e.oid } else null,
        .new = if (change.new) |e| .{ .mode = e.mode, .oid = e.oid } else null,
    };
    if (sides.merged.two_way) {
        const move = try two_way.move(arena, index, changes);
        if (move.staged.count() == 0) return move.updates;
        if (blocked) |b| b.set(move.staged.keys()[0]);
        return error.DirtyIndex;
    }
    var desired: Desired = .empty;
    try desired.ensureTotalCapacity(arena, changes.len);
    for (changes) |change| desired.putAssumeCapacity(change.path, change.new);
    return desired;
}

/// Carry a merge from `ours` to `merged` into the index and the working
/// tree, everything it would overwrite checked first. The outcome takes
/// over `arena_instance`.
fn carry(
    gpa: Allocator,
    io: Io,
    repo: *Repository,
    index: *Index,
    arena_instance: *std.heap.ArenaAllocator,
    ours: ?Oid,
    caller_rules: worktree.Rules,
    merged: Merged,
    options: Options,
) Error!Outcome {
    const arena = arena_instance.allocator();
    var rules = caller_rules;
    rules.submodules = options.submodules;
    const wt = repo.workDirectory() orelse return error.BareRepository;
    const db = repo.objectDatabase();
    // As git reads the index: a file on the disk that its mark says is not
    // there is a file like any other.
    if (try sparse_index.unmarksPresent(repo.configuration())) _ = try sparse_index.clearSkipFromPresent(gpa, io, wt, index, db);
    var desired = try desiredChanges(gpa, arena, io, db, index, .{ .ours = ours, .merged = merged }, options.blocked);
    const messages = try ort.dupeMessages(arena, merged.messages);
    const conflicted = try stagesByPath(arena, merged.conflicted);
    var left_out: LeftOut = try .read(gpa, io, repo);
    defer left_out.deinit();
    try bringConflicts(arena, io, .{ .wt = .of(wt), .index = index, .conflicted = &conflicted, .left_out = &left_out }, &desired);

    const changed: Changed = try .of(arena, index, &desired, &conflicted, &left_out);
    const changes = changed.paths;
    if (rules.submodules != null) worktree.gitmodulesFirst([]const u8, changes);

    try refuseUnsafeChanges(&desired, rules.protect, options.blocked);

    // Nothing is written until every change has been checked, by the same
    // rules a checkout keeps.
    var replaced: worktree.Replaced = .init(gpa);
    defer replaced.deinit();
    try verifyCarry(gpa, io, repo, .{ .index = index, .updates = &changed.updates, .db = db }, rules, &replaced, options);
    const writes = try writtenPaths(arena, io, .{ .wt = .of(wt), .index = index, .conflicted = &conflicted, .left_out = &left_out }, &changed, &desired);
    var write_attrs = try repo.loadAttrs(io);
    defer write_attrs.deinit();
    try mergedAttributes(arena, io, db, &write_attrs, merged, writes);
    var conv: convert.Session = .open(gpa, io, .{
        .wt = .of(wt),
        .kind = db.objectFormat(),
        .core = rules.core,
        .filters = rules.filters,
        .programs = options.grants.programs,
    });
    defer conv.deinit(io);
    try verifyConversions(arena, &conv, &write_attrs, .{ .paths = writes, .desired = &desired }, options.blocked);
    if (options.dry_run) return .{
        .gpa = gpa,
        .arena = arena_instance.state,
        .conflicts = &.{},
        .tree = null,
        .auto_merge = merged.tree,
        .written = 0,
        .removed = 0,
        .messages = messages,
        .renames_clean = merged.renames_clean,
    };
    if (try fetchAhead(arena, &conv, db, &write_attrs, .{ .paths = writes, .desired = &desired })) {
        // A download takes its time, and what was checked before it may
        // have changed.
        replaced.deinit();
        replaced = .init(gpa);
        try verifyCarry(gpa, io, repo, .{ .index = index, .updates = &changed.updates, .db = db }, rules, &replaced, options);
    }

    if (options.touched) |t| for (replaced.paths.items) |path| try t.note(path, .ignored);
    try replaced.remove(io, wt);
    const outcome_removed = try removeGone(io, wt, index, .{ .changes = changes, .desired = &desired, .left_out = &left_out, .touched = options.touched }, rules);
    var write_rules = rules;
    write_rules.attrs = &write_attrs;
    var stats: std.StringHashMapUnmanaged(fs.Stat) = .empty;
    const writer: Writer = .{
        .gpa = gpa,
        .arena = arena,
        .io = io,
        .wt = .of(wt),
        .db = db,
        .conv = &conv,
        .attrs = &write_attrs,
        .rules = write_rules,
        .index = index,
        .touched = options.touched,
    };
    const outcome_written = try writeChanged(writer, .{ .paths = writes, .desired = &desired }, &stats);

    try updateIndex(arena, index, .{ .changes = changes, .desired = &desired, .conflicted = &conflicted, .stats = &stats, .skipped = &changed.skipped });

    const conflicts = try conflictList(arena, &conflicted);

    var merged_tree: ?Oid = null;
    if (conflicts.len == 0) {
        if (merged.renames_clean) merged_tree = merged.tree;
        if (merged.index_exact) try index.recordTree(merged.tree);
    }
    // The merge's index is `unpack_trees`' result in git, which remembers
    // no resolutions.
    index.dropResolveUndo();
    const despite = if (left_out.patterns) |*patterns| try followSparse(writer, index, patterns, &desired, options.grants) else &.{};
    try db.syncBatch(io);

    return .{
        .gpa = gpa,
        .arena = arena_instance.state,
        .conflicts = conflicts,
        .tree = merged_tree,
        .auto_merge = merged.tree,
        .written = outcome_written,
        .removed = outcome_removed,
        .messages = messages,
        .renames_clean = merged.renames_clean,
        .despite_patterns = despite,
    };
}

/// Where a merge meets the working tree: its index, the conflicts by path,
/// and what the sparse patterns leave out.
const Meeting = struct {
    wt: aegis.own.Unowned(Io.Dir),
    index: *const Index,
    conflicted: *const std.array_hash_map.String(ort.Conflicted),
    left_out: *const LeftOut,
};

/// Each conflict's stages, by path.
fn stagesByPath(arena: Allocator, given: []const ort.Conflicted) Allocator.Error!std.array_hash_map.String(ort.Conflicted) {
    var conflicted: std.array_hash_map.String(ort.Conflicted) = .empty;
    for (given) |c| try conflicted.put(arena, try arena.dupe(u8, c.path), c);
    return conflicted;
}

/// A conflict that keeps our side changes nothing here, but one out of the
/// working tree comes into it to be resolved: it joins `desired`.
fn bringConflicts(arena: Allocator, io: Io, at: Meeting, desired: *Desired) Error!void {
    for (at.conflicted.keys()) |path| {
        if (desired.contains(path)) continue;
        const entry = at.index.find(path) orelse continue;
        if (entry.mode == .gitlink or !try staysOut(io, at.wt.get(), entry.*, at.left_out)) continue;
        try desired.put(arena, path, .{ .mode = entry.mode, .oid = entry.oid });
    }
}

/// The files the merge writes, in `changed.paths`' order: a clean change to
/// one that is out of the working tree leaves it out.
fn writtenPaths(arena: Allocator, io: Io, at: Meeting, changed: *const Changed, desired: *const Desired) Error![]const []const u8 {
    var writes: std.ArrayList([]const u8) = .empty;
    for (changed.paths) |path| {
        if (desired.get(path).? == null or changed.skipped.contains(path)) continue;
        if (at.index.find(path)) |entry| {
            if (!at.conflicted.contains(path) and try staysOut(io, at.wt.get(), entry.*, at.left_out)) continue;
        }
        try writes.append(arena, path);
    }
    return writes.items;
}

/// The conflicts as an outcome lists them, by path.
fn conflictList(arena: Allocator, conflicted: *const std.array_hash_map.String(ort.Conflicted)) Allocator.Error![]Conflict {
    const conflicts = try arena.alloc(Conflict, conflicted.count());
    for (conflicted.keys(), conflicted.values(), conflicts) |path, c, *out| {
        out.* = .{ .path = path, .kind = merge.Conflict.Kind.of(c.stages[0] != null, c.stages[1] != null, c.stages[2] != null) };
    }
    // Unique: the paths are a map's keys.
    std.mem.sortUnstable(Conflict, conflicts, {}, lessThanConflict);
    return conflicts;
}

/// `paths` in `arena`, for an outcome that outlives the merge's.
pub fn dupePaths(arena: Allocator, paths: []const []const u8) Allocator.Error![]const []const u8 {
    const out = try arena.alloc([]const u8, paths.len);
    for (paths, out) |path, *to| to.* = try arena.dupe(u8, path);
    return out;
}

/// The paths a merge changes, and which of them the working tree takes.
const Changed = struct {
    /// All of them, sorted.
    paths: [][]const u8,
    /// Those the working tree takes, with what the merged tree has there:
    /// not a clean change to a file that may be on the disk whatever its
    /// entry's mark says (`LeftOut.strays`).
    updates: Desired,
    /// Those new to the index that the sparse patterns leave out of the
    /// working tree. A conflict is brought in, because someone has to
    /// resolve it.
    skipped: std.StringHashMapUnmanaged(void),

    fn of(arena: Allocator, index: *const Index, desired: *const Desired, conflicted: *const std.array_hash_map.String(ort.Conflicted), left_out: *const LeftOut) Allocator.Error!Changed {
        var updates: Desired = .empty;
        var skipped: std.StringHashMapUnmanaged(void) = .empty;
        for (desired.keys(), desired.values()) |path, want| {
            if (!conflicted.contains(path)) if (index.find(path)) |entry| {
                if (entry.skip_worktree and left_out.strays) continue;
            } else if (want != null and left_out.names(path)) {
                try skipped.put(arena, path, {});
                continue;
            };
            try updates.put(arena, path, want);
        }
        const paths = try arena.dupe([]const u8, desired.keys());
        order.bytes([]const u8, paths);
        return .{ .paths = paths, .updates = updates, .skipped = skipped };
    }
};

/// Each path the merge changes, with what the merged tree has there:
/// `null` where it has nothing. In `carry`, each conflict it brings into
/// the working tree too.
const Desired = std.array_hash_map.String(?TreeEntry);

/// A path git's `verify_path` refuses is refused before the working tree is
/// looked at for it, as unpack-trees refuses one: the merged tree is the
/// trees' paths, and a tree is a file format.
fn refuseUnsafeChanges(desired: *const Desired, protect: names_path.Protect, blocked: ?*Blocked) Error!void {
    for (desired.keys(), desired.values()) |path, want| {
        const entry = want orelse continue;
        _ = names_path.checked(path, .{ .use = .worktree, .protect = protect, .symlink = entry.mode == .symlink }) catch {
            if (blocked) |b| b.set(path);
            return error.UnsafePath;
        };
    }
}

/// `worktree.verifyUpdates` over what a merge carries into the working
/// tree, the first path refused into `options.blocked` and the ignored ones
/// that give way into `replaced`.
fn verifyCarry(gpa: Allocator, io: Io, repo: *Repository, inputs: worktree.VerifyInputs, rules: worktree.Rules, replaced: *worktree.Replaced, options: Options) Error!void {
    var obstructions: worktree.Obstructions = .init(gpa);
    defer obstructions.deinit();
    worktree.verifyUpdates(gpa, io, repo.workDirectory().?, inputs, .{
        .rules = rules,
        .obstructions = &obstructions,
        .untracked = !options.dry_run,
        .replaced = replaced,
        .programs = options.grants.programs,
    }) catch |err| {
        if (obstructions.first()) |path| {
            if (options.blocked) |b| b.set(path);
        }
        return err;
    };
}

/// The files a carry writes, in the order it writes them, and what goes in
/// each.
const Writes = struct {
    paths: []const []const u8,
    desired: *const Desired,
};

/// Refuse a carry that would write a file no conversion can be made for
/// (`convert.Session.verifyToWorktree`), the path into `blocked`: a required
/// filter that cannot run, found before anything is removed or written.
/// `attrs` holds the merged tree's attributes; a `.gitattributes` only the
/// working tree has is not read here.
fn verifyConversions(
    arena: Allocator,
    conv: *convert.Session,
    attrs: *const attributes.Attrs,
    writes: Writes,
    blocked: ?*Blocked,
) Error!void {
    for (writes.paths) |path| {
        const want = writes.desired.get(path).?.?;
        if (want.mode == .gitlink or want.mode == .symlink) continue;
        conv.verifyToWorktree(path, try attrs.lookup(arena, path, .file)) catch |err| {
            if (blocked) |b| b.set(path);
            return err;
        };
    }
}

/// Have relic's own LFS fetch what the files of a carry need
/// (`convert.Session.fetchAhead`). Whether anything was fetched.
fn fetchAhead(arena: Allocator, conv: *convert.Session, db: *odb_mod.Odb, attrs: *const attributes.Attrs, writes: Writes) Error!bool {
    var files: std.ArrayList(convert.Session.Coming) = .empty;
    for (writes.paths) |path| {
        const want = writes.desired.get(path).?.?;
        if (want.mode == .file or want.mode == .exec) try files.append(arena, .{ .path = path, .blob = want.oid });
    }
    return conv.fetchAhead(db, attrs, files.items);
}

/// Remove what the merge takes away, last path first, so that a directory
/// the merge turns into a file is gone before the file is written. How
/// many went.
fn removeGone(io: Io, wt: Io.Dir, index: *const Index, inputs: struct { changes: []const []const u8, desired: *const Desired, left_out: *const LeftOut, touched: ?*put_back.Touched }, rules: worktree.Rules) Error!u32 {
    const changes = inputs.changes;
    var removed: u32 = 0;
    var i = changes.len;
    while (i > 0) {
        i -= 1;
        const path = changes[i];
        if (inputs.desired.get(path).? != null) continue;
        // A path the merge removes is one ours, and so the index, has.
        const entry = index.find(path).?;
        if (try staysOut(io, wt, entry.*, inputs.left_out)) continue;
        if (inputs.touched) |t| if (try worktree.realLeadingPath(io, wt, path) and try fs.statAt(io, wt, path) != null) {
            try t.note(path, .{ .entry = .{ .mode = entry.mode, .oid = entry.oid } });
        };
        if (entry.mode == .gitlink) {
            try worktree.removeGitlink(io, wt, path, rules);
            removed += 1;
            continue;
        }
        try worktree.removeEntry(io, wt, path, rules.protect);
        removed += 1;
    }
    return removed;
}

/// The attributes git's checkout of the merge reads, into `write_attrs`:
/// the merged tree's own `.gitattributes` first, as git reads them from
/// the index it is writing, and a working tree file only for a directory
/// the tree has none in. A `.gitattributes` the merge brings therefore
/// applies to the files written with it, itself included -- except at the
/// top when renormalizing read attributes: git's checkout keeps the top
/// level its renormalizing read, the merge's own file or else the working
/// tree's as it was before anything is written, which `enter` reads first.
fn mergedAttributes(
    arena: Allocator,
    io: Io,
    db: *odb_mod.Odb,
    write_attrs: *attributes.Attrs,
    merged: Merged,
    changes: []const []const u8,
) Error!void {
    // `attr.tree`'s attributes stand in for the merge's own.
    if (write_attrs.from_tree) return;
    // Only the `.gitattributes` above a path being written can say how it
    // is written.
    var merged_entries = try attributesAbove(arena, io, db, merged.tree, changes);
    if (merged.renormalize_read_attributes) {
        _ = merged_entries.remove(".gitattributes");
        if (merged.merged_attributes_blob) |oid| {
            const found = try db.read(io, oid);
            defer db.allocator().free(found.bytes);
            try write_attrs.addText(try arena.dupe(u8, found.bytes), .{ .base = "", .source = ".gitattributes", .precedence = 1, .form = .blob });
        }
    }
    try worktree.addTreeAttributes(arena, io, db, write_attrs, &merged_entries);
}

/// What a sparse checkout leaves out of the working tree.
pub const LeftOut = struct {
    pub const Error = ErrorNamespace.Error;

    /// `core.sparseCheckout`.
    enabled: bool = false,
    /// `sparse.expectFilesOutsideOfPatterns` in a sparse checkout: a file on
    /// the disk that its entry's mark says is not there is left alone.
    strays: bool = false,
    /// `null` where nothing says which paths are out, and none is.
    patterns: ?sparse.Patterns = null,

    /// What the repository's configuration and `info/sparse-checkout` say.
    pub fn read(gpa: Allocator, io: Io, repo: *Repository) ErrorNamespace.Error!LeftOut {
        const config = repo.configuration();
        if (!try config.getBool("core.sparsecheckout", false)) return .{};
        return .{ .enabled = true, .strays = !try sparse_index.unmarksPresent(config), .patterns = try sparse.Patterns.load(gpa, io, repo.gitDirectory(), .{
            .case_fold = repo.settings().ignore_case,
            .cone = try config.getBool("core.sparsecheckoutcone", false),
        }) };
    }

    pub fn deinit(l: *LeftOut) void {
        if (l.patterns) |*p| p.deinit();
        l.* = undefined;
    }

    /// This for `worktree.checkout`, borrowing the patterns.
    pub fn forCheckout(l: *const LeftOut) ?worktree.LeftOut {
        return if (l.enabled) .{ .patterns = if (l.patterns) |*p| p else null, .strays = l.strays } else null;
    }

    /// Whether the patterns leave `path` out.
    pub fn names(l: *const LeftOut, path: []const u8) bool {
        return sparse.leavesOut(if (l.patterns) |*p| p else null, path);
    }
};

/// Whether `entry` is marked `skip-worktree` and a clean change to it
/// leaves the working tree alone: it has no file there, or it is a
/// submodule's, or a file there is expected (`LeftOut.strays`). Any other
/// that is there, which the check found as the index has it, changes with
/// the index, as git changes it. An abort puts back what a merge changed by
/// the same rule.
pub fn staysOut(io: Io, wt: Io.Dir, entry: index_mod.Entry, left_out: *const LeftOut) Error!bool {
    return worktree.staysOut(io, wt, entry, left_out.strays);
}

/// What `writeChanged` writes with.
const Writer = struct {
    gpa: Allocator,
    arena: Allocator,
    io: Io,
    wt: WorkTree,
    db: *odb_mod.Odb,
    conv: *convert.Session,
    attrs: *attributes.Attrs,
    rules: worktree.Rules,
    /// The index the merge starts from.
    index: *const Index,
    touched: ?*put_back.Touched,
};

/// Write every file of `writes`, recording each one's stat in `stats`. How
/// many were written.
fn writeChanged(w: Writer, writes: Writes, stats: *std.StringHashMapUnmanaged(fs.Stat)) Error!u32 {
    var written_count: u32 = 0;
    for (writes.paths) |path| {
        const want = writes.desired.get(path).?.?;
        // Past a symbolic link nothing is removed; `writeEntry` refuses
        // the write.
        const wt = w.wt.get();
        const in_tree = try worktree.realLeadingPath(w.io, wt, path);
        const standing = if (in_tree) try fs.statAt(w.io, wt, path) else null;
        if (w.touched) |t| {
            // A file the index does not have and the merge may write over is
            // an ignored one (`verifyUpdates`).
            if (standing == null or standing.?.kind == .directory) {
                if (want.mode != .gitlink) try t.note(path, .nothing) else if (standing == null) try t.note(path, .no_submodule);
            } else if (w.index.find(path)) |entry| try t.note(path, .{ .entry = .{ .mode = entry.mode, .oid = entry.oid } }) else try t.note(path, .{ .ignored_under = standing.?.stat });
        }
        if (standing) |found| {
            if (found.kind == .directory) {
                // A directory where a submodule goes is left as it is, as
                // git leaves it without `--recurse-submodules`, the index
                // recording the commit; with it, the mover moves the
                // submodule.
                if (want.mode == .gitlink) {
                    if (w.rules.submodules == null) continue;
                } else {
                    // `verifyUpdates` let the write through, so a directory
                    // a file replaces is empty by now, but for what was
                    // put there since.
                    try worktree.removeEmptyTree(w.io, wt, path);
                }
            }
        }
        try w.attrs.enter(w.io, w.rules.from(wt), path);
        const written = try worktree.writeEntry(w.gpa, w.io, wt, .{ .db = w.db, .conv = w.conv, .path = path, .mode = want.mode, .oid = want.oid, .rules = w.rules });
        try stats.put(w.arena, path, written.stat);
        written_count += 1;
    }
    return written_count;
}

/// Take out and bring back what `patterns` say, the merge's paths and any an
/// earlier move left otherwise. The paths left in spite of them, in the
/// writer's arena.
fn followSparse(w: Writer, index: *Index, patterns: *const sparse.Patterns, desired: *const Desired, grants: Grants) Error![]const []const u8 {
    if (w.touched) |t| try noteStrays(w.gpa, w.io, .{ .wt = w.wt, .index = index, .db = w.db }, patterns, desired, t);
    var left: worktree.Obstructions = .init(w.gpa);
    defer left.deinit();
    try worktree.followPatterns(w.gpa, w.io, w.wt.get(), .{ .index = index, .db = w.db, .patterns = patterns }, .{
        .rules = w.rules,
        .programs = grants.programs,
        .obstructions = &left,
    });
    return dupePaths(w.arena, left.despite_patterns.items);
}

/// Note the files `worktree.followPatterns` will take out or bring back that
/// the merge itself does not touch: those an earlier move left otherwise than
/// `patterns` say.
fn noteStrays(gpa: Allocator, io: Io, at: struct { wt: WorkTree, index: *Index, db: *odb_mod.Odb }, patterns: *const sparse.Patterns, desired: *const Desired, touched: *put_back.Touched) Error!void {
    try sparse_index.expand(gpa, io, at.index, at.db, null);
    const wt = at.wt.get();
    for (at.index.entries.items) |entry| {
        if (entry.stage != 0 or patterns.includes(entry.path, .file) != entry.skip_worktree or desired.contains(entry.path)) continue;
        const stands = try worktree.realLeadingPath(io, wt, entry.path) and try fs.statAt(io, wt, entry.path) != null;
        if (stands == entry.skip_worktree) continue;
        try touched.note(entry.path, if (stands) .{ .entry_if_gone = .{ .mode = entry.mode, .oid = entry.oid } } else .nothing);
    }
}

/// What `updateIndex` brings the index up to.
const IndexUpdate = struct {
    changes: []const []const u8,
    desired: *const Desired,
    conflicted: *const std.array_hash_map.String(ort.Conflicted),
    /// The stat of each file written.
    stats: *const std.StringHashMapUnmanaged(fs.Stat),
    /// The new paths the sparse patterns leave out.
    skipped: *const std.StringHashMapUnmanaged(void),
};

/// The index, changed where the merge changed it and nowhere else: every
/// other entry keeps what the index knew about it, a changed one takes the
/// stat of what was just written, a new one left out of the working tree is
/// marked `skip-worktree`, and a conflict is its stages.
fn updateIndex(arena: Allocator, index: *Index, inputs: IndexUpdate) Error!void {
    const desired = inputs.desired;
    const conflicted = inputs.conflicted;
    var leaving: std.ArrayList([]const u8) = .empty;
    var coming: std.ArrayList(index_mod.Entry) = .empty;
    for (inputs.changes) |path| {
        const old = index.find(path);
        if (old != null) try leaving.append(arena, path);
        if (conflicted.contains(path)) continue;
        const want = desired.get(path).? orelse continue;
        var entry: index_mod.Entry = .{ .path = path, .oid = want.oid, .mode = want.mode };
        entry.skip_worktree = if (old) |o| o.skip_worktree else inputs.skipped.contains(path);
        if (inputs.stats.get(path)) |stat| entry.stat = stat;
        try coming.append(arena, entry);
    }
    for (conflicted.keys(), conflicted.values()) |path, c| {
        if (!desired.contains(path) and index.find(path) != null) try leaving.append(arena, path);
        for (c.stages, 0..) |stage_entry, at| {
            const st = stage_entry orelse continue;
            // git's index takes a mode of nothing as a regular file.
            const mode = object.Mode.fromRaw(st.mode) catch .file;
            try coming.append(arena, .{ .path = path, .oid = st.oid, .mode = mode, .stage = @intCast(at + 1) });
        }
    }
    order.bytes([]const u8, leaving.items);
    index.removeMany(leaving.items);
    try index.addMany(coming.items);
}

/// The submodules a merge meets, opened from the working tree where they
/// are checked out, as git finds them.
const SubmoduleOpener = struct {
    gpa: Allocator,
    io: Io,
    /// The repository merged in, lent while this is used.
    repo: *const Repository,
    wt: WorkTree,
    opened: std.ArrayList(*Opened) = .empty,
    interface: ort.Submodules = .{ .vtable = &.{ .open = open } },

    const Opened = struct { repo: Repository, tips: []Oid };

    fn deinit(s: *SubmoduleOpener) void {
        for (s.opened.items) |o| {
            s.gpa.free(o.tips);
            o.repo.deinit(s.io);
            s.gpa.destroy(o);
        }
        s.opened.deinit(s.gpa);
        s.* = undefined;
    }

    /// A submodule that cannot be opened is one not checked out, as git's
    /// `repo_submodule_init` failing says; a cancel is returned, and so is
    /// running out of memory.
    fn open(interface: *ort.Submodules, path: []const u8) ort.Submodules.OpenError!?ort.SubmoduleHistory {
        const s: *SubmoduleOpener = @fieldParentPtr("interface", interface);
        return s.openInner(path) catch |err| switch (err) {
            error.Canceled, error.OutOfMemory => |e| e,
            else => null,
        };
    }

    fn openInner(s: *SubmoduleOpener, path: []const u8) !?ort.SubmoduleHistory {
        var dir = disk_names.openDir(s.io, s.wt.get(), path, .{}) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => return null,
        };
        defer dir.close(s.io);
        // Only a checkout of its own: a directory with a `.git` in it.
        dir.access(s.io, ".git", .{}) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => return null,
        };
        try s.opened.ensureUnusedCapacity(s.gpa, 1);
        const opened = try s.gpa.create(Opened);
        errdefer s.gpa.destroy(opened);
        opened.repo = try s.repo.openReached(s.gpa, s.io, dir, null);
        errdefer opened.repo.deinit(s.io);
        var tips: std.ArrayList(Oid) = .empty;
        errdefer tips.deinit(s.gpa);
        if (try opened.repo.refStore().resolve(s.gpa, s.io, "HEAD")) |r| {
            s.gpa.free(r.name);
            try tips.append(s.gpa, r.oid);
        }
        var listing = try opened.repo.refStore().list(s.gpa, s.io, "refs/");
        defer listing.deinit();
        for (listing.entries) |entry| {
            const resolved = (try opened.repo.refStore().resolve(s.gpa, s.io, entry.name)) orelse continue;
            s.gpa.free(resolved.name);
            const peeled = opened.repo.objectDatabase().peelTo(s.io, resolved.oid, .any) catch |err| switch (err) {
                error.Canceled, error.OutOfMemory => |e| return e,
                else => continue,
            };
            try tips.append(s.gpa, peeled.?);
        }
        opened.tips = try tips.toOwnedSlice(s.gpa);
        s.opened.appendAssumeCapacity(opened);
        return .{ .db = opened.repo.objectDatabase(), .tips = opened.tips };
    }
};

/// A merge of three trees made in memory: git's `merge_incore_nonrecursive`.
/// Nothing but objects is written, and neither the index nor the working
/// tree is read; the merge's settings and attributes are read as for a
/// merge in the working tree, which a bare repository has none of.
pub const InCoreInputs = struct { base: ?Oid = null, ours: Oid, theirs: Oid };

pub fn inCore(gpa: Allocator, io: Io, repo: *Repository, inputs: InCoreInputs, options: Options) Self.Error!ort.Result {
    const sides: Sides = .{ .trees = .{ .base = inputs.base, .ours = inputs.ours, .theirs = inputs.theirs } };
    return inMemory(gpa, io, repo, .{ .sides = sides, .db = repo.objectDatabase() }, options);
}

/// A merge of two commits made in memory, their merge bases merged into
/// one first: git's `merge_incore_recursive`, as `git log --remerge-diff`
/// merges a merge's parents again. The labels' `ours` and `theirs` name
/// the sides on the markers and in the messages; `base` is not used, as
/// git names the ancestor itself. What the merge makes is written to `db`
/// -- a quarantine (`odb.Quarantine`) that reads the repository's objects
/// too and is thrown away after, as git's temporary object directory is
/// -- or with `null` to the repository's own database.
pub const InCoreCommitInputs = struct { ours: Oid, theirs: Oid, bases: ?[]const Oid = null, db: ?*odb_mod.Odb = null };

pub fn inCoreCommits(gpa: Allocator, io: Io, repo: *Repository, inputs: InCoreCommitInputs, options: Options) Self.Error!ort.Result {
    const sides: Sides = .{ .commits = .{ .ours = inputs.ours, .theirs = inputs.theirs, .bases = inputs.bases } };
    return inMemory(gpa, io, repo, .{ .sides = sides, .db = inputs.db orelse repo.objectDatabase() }, options);
}

/// What an in-memory merge merges, and where it writes.
const InMemory = struct { sides: Sides, db: *odb_mod.Odb };

fn inMemory(gpa: Allocator, io: Io, repo: *Repository, what: InMemory, options: Options) Error!ort.Result {
    var arena_instance: std.heap.ArenaAllocator = .init(gpa);
    defer arena_instance.deinit();
    const arena = arena_instance.allocator();
    // No file of the working tree is compared or written, so the repository
    // may be a bare one that is only read.
    var state = try repo.loadWorktree(io, .{ .filters = options.grants.filters, .attributes = .global });
    defer state.deinit(io);
    var machinery: Machinery = undefined;
    try machinery.init(gpa, arena, io, repo, repo.workDirectory(), .{ .rules = state.rules(), .options = options });
    defer machinery.deinit(io);
    return switch (what.sides) {
        .trees => |t| ort.trees(gpa, io, what.db, .{ .base = t.base, .ours = t.ours, .theirs = t.theirs }, machinery.ort),
        .commits => |c| blk: {
            var ort_options = machinery.ort;
            ort_options.labels.base = "";
            break :blk ort.commits(gpa, io, what.db, .{ .ours = c.ours, .theirs = c.theirs, .bases = c.bases }, ort_options);
        },
    };
}

/// What git's merge machinery is set up with, and what it holds while it
/// merges: the merge's own attributes, the renormalizing session and the
/// submodules it opens. Set up in place, since the options point into it.
const Machinery = struct {
    attrs: attributes.Attrs,
    normalizer: convert.Session,
    submodules: ?SubmoduleOpener,
    ort: ort.Options,

    const Setup = struct {
        rules: worktree.Rules,
        options: Options,
    };

    /// `wt` is the working tree, or `null` in a bare repository: the
    /// merged paths' `.gitattributes` and the submodules are read from it.
    fn init(m: *Machinery, gpa: Allocator, arena: Allocator, io: Io, repo: *Repository, wt: ?Io.Dir, setup: Setup) Error!void {
        const options = setup.options;
        const rules = setup.rules;
        const merge_config = try MergeConfig.read(repo.configuration());
        const settings = try configuredSettings(repo, merge_config, options);
        // The merge reads attributes of its own: a renormalizing merge puts
        // the merged `.gitattributes` at the top where the working tree has
        // none (git's `attr_index`), and those say nothing about what the
        // working tree holds now. The check of the working tree before
        // anything is written reads the working tree's and the index's, as
        // git's refresh before a merge does: an entry racily clean in its
        // second is compared through those, never through the merge's.
        m.attrs = try repo.loadAttrs(io);
        errdefer m.attrs.deinit();
        // Renormalizing takes each side out and back in, and asks no index
        // whether a stored version kept its CRLF endings. A filter runs
        // where git runs it, in the working tree or the bare repository.
        m.normalizer = .open(gpa, io, .{
            .wt = .of(wt orelse repo.gitDirectory()),
            .kind = repo.objectFormat(),
            .core = rules.core,
            .filters = rules.filters,
            .programs = options.grants.programs,
        });
        errdefer m.normalizer.deinit(io);
        m.submodules = if (wt) |dir| .{ .gpa = gpa, .io = io, .repo = repo, .wt = .of(dir) } else null;
        const db = repo.objectDatabase();
        const drivers: blob_merge.Drivers = try .read(arena, repo.configuration());
        m.ort = .{
            .labels = options.blob.labels,
            .conflict_style = options.blob.conflict_style,
            .resolve = settings.resolve,
            .algorithm = settings.algorithm,
            .minimal = settings.minimal,
            .renames = settings.renames,
            .rename_score = settings.rename_score,
            .whitespace = settings.whitespace,
            .subtree_shift = settings.subtree_shift,
            .rename_limit = merge_config.rename_limit,
            .directory_renames = options.directory_renames orelse merge_config.directory_renames,
            .diff_drivers = .{ .attrs = &m.attrs, .work_dir = if (wt) |dir| .of(dir) else null, .config = repo.configuration() },
            .attributes = &m.attrs,
            .attributes_dir = if (wt) |dir| .of(dir) else null,
            .configured_drivers = drivers.configured,
            .default_driver = drivers.default,
            .submodules = if (m.submodules) |*s| &s.interface else null,
            .abbrev_len = abbrev.defaultLength(repo.configuration(), db),
            .blocked = options.blocked,
            .renormalize = if (settings.renormalize) &m.normalizer else null,
            // A cancel in looking for the working tree's attributes is
            // returned, not taken for none there.
            .attributes_from_merge = if (wt) |dir| from_merge: {
                dir.access(io, ".gitattributes", .{}) catch |err| switch (err) {
                    error.Canceled => return error.Canceled,
                    else => break :from_merge true,
                };
                break :from_merge false;
            } else true,
            .inner_messages = options.inner_messages or (repo.configuration().getInt(c_int, "merge.verbosity", 2) catch 2) >= 5,
        };
    }

    fn deinit(m: *Machinery, io: Io) void {
        if (m.submodules) |*s| s.deinit();
        m.normalizer.deinit(io);
        m.attrs.deinit();
        m.* = undefined;
    }
};

/// What the merge does with content and renames: `options.blob`'s start,
/// then configuration -- `diff.algorithm`, `merge.renames`,
/// `merge.renormalize` -- then each strategy option in turn, as git's merge
/// configuration and `parse_merge_opt` have it.
fn configuredSettings(repo: *Repository, merge_config: MergeConfig, options: Options) Error!strategy.Settings {
    var settings: strategy.Settings = .{
        .resolve = options.blob.resolve,
        .algorithm = options.blob.algorithm,
        .minimal = options.blob.minimal,
        .whitespace = options.blob.whitespace,
        .renames = merge_config.renames,
        .renormalize = merge_config.renormalize,
    };
    if (!options.basic) if (repo.configuration().get("diff.algorithm")) |text| {
        settings.configureAlgorithm(text) orelse return error.UnknownDiffAlgorithm;
    };
    for (options.strategy_options) |word| try settings.apply(word);
    return settings;
}

/// What git's `merge_recursive_config` reads, each the last value alone as
/// its configset gives it, refusing what git dies on
/// (`error.InvalidMergeSetting`).
const MergeConfig = struct {
    /// `diff.renameLimit`, then `merge.renameLimit` over it; zero or less
    /// for git's default.
    rename_limit: i64 = -1,
    /// `diff.renames`, then `merge.renames` over it; on when neither says.
    /// Copies are renames to a merge.
    renames: bool = true,
    /// `merge.renormalize`.
    renormalize: bool = false,
    /// `merge.directoryRenames`: a boolean, `conflict` (the default), and
    /// anything else passed over, as git passes over a later git's word.
    directory_renames: ort.DirectoryRenames = .conflict,

    fn read(config: *const config_mod.Config) Error!MergeConfig {
        var out: MergeConfig = .{};
        // Read and unused, as git reads it: a bad value stops the merge.
        if (config.find("merge.verbosity")) |entry| _ = try mergeInt(entry.value);
        for ([_][]const u8{ "diff.renamelimit", "merge.renamelimit" }) |key| {
            if (config.find(key)) |entry| out.rename_limit = try mergeInt(entry.value);
        }
        if (out.rename_limit < -1) return error.InvalidMergeSetting;
        if (config.find("merge.renormalize")) |entry| {
            out.renormalize = if (entry.value) |v| config_mod.parseBool(v) catch return error.InvalidMergeSetting else true;
        }
        for ([_][]const u8{ "diff.renames", "merge.renames" }) |key| {
            const entry = config.find(key) orelse continue;
            const detection = diff.parseRenameSetting(entry.value orelse return error.InvalidMergeSetting) catch return error.InvalidMergeSetting;
            out.renames = detection != .off;
        }
        if (config.find("merge.directoryrenames")) |entry| {
            const text = entry.value orelse return error.InvalidMergeSetting;
            if (config_mod.parseBool(text)) |on| {
                out.directory_renames = if (on) .on else .off;
            } else |_| if (std.ascii.eqlIgnoreCase(text, "conflict")) {
                out.directory_renames = .conflict;
            }
        }
        return out;
    }

    /// git's `git_config_int` through `repo_config_get_int`.
    fn mergeInt(value: ?[]const u8) Error!i64 {
        return config_mod.parseInteger(c_int, value orelse return error.InvalidMergeSetting) catch error.InvalidMergeSetting;
    }
};

/// Make `index` one a merge can start from: refused with a conflict in it,
/// and full, an entry for every file of a sparse directory too, as git's
/// `ensure_full_index` makes it.
fn readyIndex(io: Io, db: *odb_mod.Odb, index: *Index, blocked: ?*Blocked) Error!void {
    for (index.entries.items) |entry| {
        if (entry.stage != 0) {
            if (blocked) |b| b.set(entry.path);
            return error.UnmergedIndex;
        }
    }
    try sparse_index.expand(index.gpa, io, index, db, null);
}

/// `error.DirtyIndex` unless `index` is exactly the tree `ours`, nothing
/// staged beyond it.
fn requireIndexIs(arena: Allocator, io: Io, db: *odb_mod.Odb, index: *Index, ours: Oid, blocked: ?*Blocked) Error!void {
    const path = try indexDiffers(arena, io, db, index, ours) orelse return;
    if (blocked) |b| b.set(path);
    return error.DirtyIndex;
}

/// The first path where `index` is not the tree `ours` (`null` the empty
/// tree), or `null` when it is that tree exactly. A sparse index is made
/// full to be compared.
pub fn indexDiffers(arena: Allocator, io: Io, db: *odb_mod.Odb, index: *Index, ours: ?Oid) Error!?[]const u8 {
    const tree = ours orelse return if (index.entries.items.len == 0) null else index.entries.items[0].path;
    var plain = true;
    for (index.entries.items) |entry| {
        if (entry.intent_to_add) plain = false;
    }
    if (plain) if (index.cache_tree) |*cache_tree| {
        if (cache_tree.root.isValid() and cache_tree.root.oid != null and cache_tree.root.oid.?.eql(tree) and
            cache_tree.root.entry_count == @as(i64, @intCast(index.entries.items.len))) return null;
    };
    try sparse_index.expand(index.gpa, io, index, db, null);
    var our_entries = try worktree.flatten(arena, io, db, tree);
    for (index.entries.items) |entry| {
        const want = our_entries.get(entry.path);
        if (want == null or want.?.mode != entry.mode or !want.?.oid.eql(entry.oid) or entry.intent_to_add) return entry.path;
    }
    if (index.entries.items.len != our_entries.count()) {
        var it = our_entries.keyIterator();
        while (it.next()) |path| {
            if (index.find(path.*) == null) return path.*;
        }
    }
    return null;
}

/// The `.gitattributes` files of `tree` in the folders above `paths`, by
/// path, as `worktree.addTreeAttributes` takes them.
fn attributesAbove(arena: Allocator, io: Io, db: *odb_mod.Odb, tree: Oid, paths: []const []const u8) Error!std.StringHashMapUnmanaged(TreeEntry) {
    var out: std.StringHashMapUnmanaged(TreeEntry) = .empty;
    var looked: std.StringHashMapUnmanaged(void) = .empty;
    for (paths) |path| {
        var end: usize = 0;
        while (true) {
            const folder = path[0..end];
            if (!looked.contains(folder)) {
                try looked.put(arena, folder, {});
                const file = if (folder.len == 0) ".gitattributes" else try arena.print("{s}/.gitattributes", .{folder});
                if (try db.treeEntry(io, tree, file)) |found| try out.put(arena, file, .{ .mode = found.mode, .oid = found.oid });
            }
            const slash = std.mem.findScalarPos(u8, path, if (end == 0) 0 else end + 1, '/') orelse break;
            end = slash;
        }
    }
    return out;
}

fn lessThanConflict(_: void, a: Conflict, b: Conflict) bool {
    return std.mem.order(u8, a.path, b.path) == .lt;
}

test "a merge replaces ignored files where it puts a directory or a file, and leaves a directory where a submodule goes, as git's does" {
    const testgit = @import("../testing/git.zig");
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var ours = try testgit.Repo.init(gpa, io, &.{});
    defer ours.deinit();
    try ours.writeFile(io, "keep", "keep\n");
    try ours.writeFile(io, "d/t", "tracked\n");
    try ours.exec(io, &.{ "add", "-A" });
    try ours.exec(io, &.{ "commit", "-q", "-m", "base" });
    try ours.exec(io, &.{ "checkout", "-q", "-b", "side" });
    try ours.exec(io, &.{ "rm", "-q", "d/t" });
    try ours.writeFile(io, "d", "a file\n");
    try ours.writeFile(io, "out/x", "theirs\n");
    try ours.exec(io, &.{ "add", "-A" });
    try ours.exec(io, &.{ "update-index", "--add", "--cacheinfo", "160000,1111111111111111111111111111111111111111,sub" });
    try ours.exec(io, &.{ "commit", "-q", "-m", "theirs" });
    try ours.exec(io, &.{ "checkout", "-q", "main" });
    try ours.writeFile(io, "keep", "ours\n");
    try ours.exec(io, &.{ "commit", "-q", "-am", "ours" });
    try ours.writeFile(io, ".git/info/exclude", "*.o\nout\nbuild/\n");
    try ours.writeFile(io, "out", "ignored\n");
    try ours.writeFile(io, "d/a.o", "ignored\n");
    try ours.writeFile(io, "d/build/b", "ignored\n");
    try ours.writeFile(io, "sub/mine", "mine\n");
    var theirs = try testgit.Repo.copyOf(gpa, io, &ours);
    defer theirs.deinit();
    try theirs.exec(io, &.{ "merge", "-q", "-m", "merged", "side" });

    var repo = try Repository.open(gpa, io, ours.dir, .{});
    defer repo.deinit(io);
    var index = try repo.openIndex(io);
    defer index.deinit();
    const head = (try repo.head(io)).?;
    defer gpa.free(head.name);
    const side = (try repo.refStore().resolve(gpa, io, "refs/heads/side")).?;
    defer gpa.free(side.name);
    var outcome = try applyCommits(gpa, io, &repo, .{ .index = &index, .ours = head.oid, .theirs = side.oid }, .{ .grants = .none });
    defer outcome.deinit();
    try std.testing.expect(outcome.isClean());
    try index.write(io, repo.gitDirectory(), "index", .{ .lock = repo.indexLock() });
    for ([_][]const []const u8{ &.{ "ls-files", "-s" }, &.{ "ls-files", "-o" } }) |args| {
        const expected = try theirs.run(io, args);
        defer gpa.free(expected);
        const actual = try ours.run(io, args);
        defer gpa.free(actual);
        try std.testing.expectEqualStrings(expected, actual);
    }
    var buf: [16]u8 = undefined;
    try std.testing.expectEqualStrings("a file\n", try ours.dir.readFile(io, "d", &buf));
    try std.testing.expectEqualStrings("theirs\n", try ours.dir.readFile(io, "out/x", &buf));
    try std.testing.expectEqualStrings("mine\n", try ours.dir.readFile(io, "sub/mine", &buf));
}

test "a merge changes a file that was only touched, its blob with CRLF endings under text=auto, as git's does" {
    const testgit = @import("../testing/git.zig");
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var r = try testgit.Repo.init(gpa, io, &.{});
    defer r.deinit();
    try r.writeFile(io, "a.txt", "one\r\ntwo\r\n");
    try r.exec(io, &.{ "add", "-A" });
    try r.exec(io, &.{ "commit", "-q", "-m", "crlf" });
    try r.writeFile(io, ".gitattributes", "* text=auto\n");
    try r.exec(io, &.{ "add", ".gitattributes" });
    try r.exec(io, &.{ "commit", "-q", "-m", "auto" });
    try r.exec(io, &.{ "checkout", "-q", "-b", "side" });
    try r.writeFile(io, "a.txt", "one\r\nTWO\r\n");
    try r.exec(io, &.{ "commit", "-q", "-am", "theirs" });
    try r.exec(io, &.{ "checkout", "-q", "main" });
    try fs.setTimestamps(io, r.dir, "a.txt", .{ .modify_timestamp = .{ .new = .{ .nanoseconds = 1_000_000_000 * std.time.ns_per_s } } });

    var repo = try Repository.open(gpa, io, r.dir, .{});
    defer repo.deinit(io);
    var index = try repo.openIndex(io);
    defer index.deinit();
    const head = (try repo.head(io)).?;
    defer gpa.free(head.name);
    const side = (try repo.refStore().resolve(gpa, io, "refs/heads/side")).?;
    defer gpa.free(side.name);
    var outcome = try applyCommits(gpa, io, &repo, .{ .index = &index, .ours = head.oid, .theirs = side.oid }, .{ .grants = .none });
    defer outcome.deinit();
    try std.testing.expect(outcome.isClean());
    var buf: [16]u8 = undefined;
    try std.testing.expectEqualStrings("one\r\nTWO\r\n", try r.dir.readFile(io, "a.txt", &buf));
}

test "a merge reads the trees it changes, not the whole tree" {
    const testgit = @import("../testing/git.zig");
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var r = try testgit.Repo.init(gpa, io, &.{});
    defer r.deinit();
    var name: [32]u8 = undefined;
    var text: [32]u8 = undefined;
    for (0..300) |i| try r.writeFile(io, try std.mem.print(&name, "d{d:0>3}/f", .{i}), try std.mem.print(&text, "{d}\n", .{i}));
    try r.exec(io, &.{ "add", "-A" });
    try r.exec(io, &.{ "commit", "-q", "-m", "base" });
    try r.exec(io, &.{ "checkout", "-q", "-b", "side" });
    try r.writeFile(io, "d005/f", "theirs\n");
    try r.exec(io, &.{ "commit", "-q", "-am", "theirs" });
    try r.exec(io, &.{ "checkout", "-q", "main" });
    try r.writeFile(io, "d250/f", "ours\n");
    try r.exec(io, &.{ "commit", "-q", "-am", "ours" });
    try r.exec(io, &.{ "repack", "-adq" });

    var repo = try Repository.open(gpa, io, r.dir, .{});
    defer repo.deinit(io);
    var index = try repo.openIndex(io);
    defer index.deinit();
    const ours = (try repo.head(io)).?;
    defer gpa.free(ours.name);
    const theirs = (try repo.refStore().resolve(gpa, io, "refs/heads/side")).?;
    defer gpa.free(theirs.name);

    // Every object is in the one pack, and every read of one asks it.
    const before = repo.objectDatabase().stats.pack_scans;
    var outcome = try applyCommits(gpa, io, &repo, .{ .index = &index, .ours = ours.oid, .theirs = theirs.oid }, .{ .grants = .none });
    defer outcome.deinit();
    const reads = repo.objectDatabase().stats.pack_scans - before;
    try std.testing.expect(outcome.isClean());
    try expect.equal(@as(u32, 1), outcome.written);
    var buf: [16]u8 = undefined;
    try std.testing.expectEqualStrings("theirs\n", try r.dir.readFile(io, "d005/f", &buf));
    try std.testing.expectEqualStrings("ours\n", try r.dir.readFile(io, "d250/f", &buf));
    // The index is the merged tree, and git says so.
    try index.write(io, repo.gitDirectory(), "index", .{ .lock = repo.indexLock() });
    var hex: [hash.max_hex_len]u8 = undefined;
    const written = try r.line(io, &.{"write-tree"});
    defer gpa.free(written);
    try std.testing.expectEqualStrings(outcome.tree.?.hex(&hex), written);
    // Three hundred folders, of which two changed: a whole-tree walk reads
    // every one of them, more than once.
    try std.testing.expect(reads < 50);
}

/// The branch checked out in `r` merged with, or with `forward` moved to,
/// the branch `side`, the index written back.
fn mergeSide(gpa: Allocator, io: Io, r: *@import("../testing/git.zig").Repo, forward: bool, blocked: *Blocked) !Outcome {
    var repo = try Repository.open(gpa, io, r.dir, .{});
    defer repo.deinit(io);
    var locked = try repo.lockIndex(io);
    defer locked.deinit(io);
    const ours = (try repo.head(io)).?;
    defer gpa.free(ours.name);
    const theirs = (try repo.refStore().resolve(gpa, io, "refs/heads/side")).?;
    defer gpa.free(theirs.name);
    var outcome = if (forward)
        try fastForward(gpa, io, &repo, .{ .index = &locked.index, .old = try repo.commitTree(io, ours.oid), .new = try repo.commitTree(io, theirs.oid) }, .{ .blocked = blocked, .grants = .none })
    else
        try applyCommits(gpa, io, &repo, .{ .index = &locked.index, .ours = ours.oid, .theirs = theirs.oid }, .{ .blocked = blocked, .grants = .none });
    errdefer outcome.deinit();
    try locked.commit(io);
    return outcome;
}

test "a fast-forward that has no room for a staged file is refused before anything moves" {
    const testgit = @import("../testing/git.zig");
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const Case = struct { staged: []const u8, theirs: []const u8, on_disk: bool };
    for ([_]Case{
        .{ .staged = "notes", .theirs = "notes/a", .on_disk = true },
        .{ .staged = "notes", .theirs = "notes/a", .on_disk = false },
        .{ .staged = "notes/b/c", .theirs = "notes", .on_disk = true },
        .{ .staged = "notes/b/c", .theirs = "notes", .on_disk = false },
    }) |case| {
        var r = try testgit.Repo.init(gpa, io, &.{});
        defer r.deinit();
        try r.writeFile(io, "README", "base\n");
        try r.writeFile(io, "old", "base\n");
        try r.exec(io, &.{ "add", "-A" });
        try r.exec(io, &.{ "commit", "-qm", "base" });
        try r.exec(io, &.{ "checkout", "-qb", "side" });
        try r.writeFile(io, "README", "theirs\n");
        try r.writeFile(io, case.theirs, "theirs\n");
        try r.exec(io, &.{ "rm", "-q", "old" });
        try r.exec(io, &.{ "add", "-A" });
        try r.exec(io, &.{ "commit", "-qm", "theirs" });
        try r.exec(io, &.{ "checkout", "-q", "main" });
        try r.writeFile(io, case.staged, "mine\n");
        try r.exec(io, &.{ "add", case.staged });
        if (!case.on_disk) try r.dir.deleteTree(io, "notes");
        const before = try r.run(io, &.{ "status", "--porcelain" });
        defer gpa.free(before);

        var blocked: Blocked = .{};
        try expect.failure(error.DirtyIndex, mergeSide(gpa, io, &r, true, &blocked));
        try std.testing.expectEqualStrings(case.staged, blocked.path());
        const after = try r.run(io, &.{ "status", "--porcelain" });
        defer gpa.free(after);
        try std.testing.expectEqualStrings(before, after);
    }
}

test "a merge asks a file marked skip-worktree for changes, and moves an unchanged one, as git's does" {
    const testgit = @import("../testing/git.zig");
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var source = try testgit.Repo.init(gpa, io, &.{});
    defer source.deinit();
    try source.writeFile(io, "both", "base\n");
    try source.writeFile(io, "gone", "base\n");
    try source.writeFile(io, "taken", "base\n");
    try source.exec(io, &.{ "add", "-A" });
    try source.exec(io, &.{ "commit", "-qm", "base" });
    try source.exec(io, &.{ "checkout", "-qb", "side" });
    try source.writeFile(io, "both", "theirs\n");
    try source.writeFile(io, "taken", "theirs\n");
    try source.exec(io, &.{ "rm", "-q", "gone" });
    try source.exec(io, &.{ "commit", "-qam", "theirs" });
    try source.exec(io, &.{ "checkout", "-q", "main" });
    try source.writeFile(io, "both", "ours\n");
    try source.exec(io, &.{ "commit", "-qam", "ours" });

    for ([_]?[]const u8{ "both", "gone", "taken", null }) |private| {
        var git = try testgit.Repo.copyOf(gpa, io, &source);
        defer git.deinit();
        var ours = try testgit.Repo.copyOf(gpa, io, &source);
        defer ours.deinit();
        for ([_]*testgit.Repo{ &git, &ours }) |r| {
            // Marked in the copy, whose refresh passes over a marked entry
            // and would leave git a stat that is not the copy's file's.
            try r.exec(io, &.{ "update-index", "--skip-worktree", "both", "gone", "taken" });
            if (private) |path| try r.writeFile(io, path, "private\n");
        }
        git.report_failures = false;
        var ran = try git.capture(io, &.{ "merge", "-q", "--no-commit", "side" });
        defer ran.deinit(gpa);
        // 1 for the conflict, 2 for the private file in the way.
        try ran.expectEnd(&.{if (private == null) 1 else 2});

        var blocked: Blocked = .{};
        if (mergeSide(gpa, io, &ours, false, &blocked)) |merged| {
            var outcome = merged;
            defer outcome.deinit();
            try std.testing.expect(private == null);
            try expect.equal(@as(usize, 1), outcome.conflicts.len);
        } else |err| {
            try expect.equal(error.LocalChangesWouldBeOverwritten, err);
            try std.testing.expectEqualStrings(private.?, blocked.path());
        }
        for ([_][]const u8{ "gone", "taken" }) |path| {
            const theirs_bytes = try git.readOptional(io, path);
            defer if (theirs_bytes) |b| gpa.free(b);
            const our_bytes = try ours.readOptional(io, path);
            defer if (our_bytes) |b| gpa.free(b);
            try std.testing.expectEqualStrings(theirs_bytes orelse "(absent)", our_bytes orelse "(absent)");
        }
        if (private) |path| {
            const kept = try ours.readFile(io, path);
            defer gpa.free(kept);
            try std.testing.expectEqualStrings("private\n", kept);
        }
        const their_index = try git.line(io, &.{ "ls-files", "-s", "-t" });
        defer gpa.free(their_index);
        const our_index = try ours.line(io, &.{ "ls-files", "-s", "-t" });
        defer gpa.free(our_index);
        try std.testing.expectEqualStrings(their_index, our_index);
    }
}

test "a clean change to a skip-worktree path with no file leaves the working tree without one" {
    const testgit = @import("../testing/git.zig");
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var r = try testgit.Repo.init(gpa, io, &.{});
    defer r.deinit();
    try r.writeFile(io, "far/f", "base\n");
    try r.exec(io, &.{ "add", "-A" });
    try r.exec(io, &.{ "commit", "-qm", "base" });
    try r.exec(io, &.{ "checkout", "-qb", "side" });
    try r.writeFile(io, "far/f", "theirs\n");
    try r.exec(io, &.{ "commit", "-qam", "theirs" });
    try r.exec(io, &.{ "checkout", "-q", "main" });
    try r.exec(io, &.{ "update-index", "--skip-worktree", "far/f" });
    try r.dir.deleteTree(io, "far");
    var blocked: Blocked = .{};
    var outcome = try mergeSide(gpa, io, &r, true, &blocked);
    defer outcome.deinit();
    try expect.equal(@as(u32, 0), outcome.written);
    try std.testing.expectError(error.FileNotFound, r.dir.access(io, "far", .{}));
}

test "a conflict that keeps our side comes into a sparse working tree, as git's does" {
    const testgit = @import("../testing/git.zig");
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var source = try testgit.Repo.init(gpa, io, &.{});
    defer source.deinit();
    for ([_][]const u8{ "in/f", "out/edited", "out/deep/binary", "out/still" }) |path| try source.writeFile(io, path, "base\n");
    try source.writeFile(io, "out/deep/binary", "\x00base");
    try source.exec(io, &.{ "add", "-A" });
    try source.exec(io, &.{ "commit", "-qm", "base" });
    try source.exec(io, &.{ "checkout", "-qb", "side" });
    try source.exec(io, &.{ "rm", "-q", "out/edited" });
    try source.writeFile(io, "out/deep/binary", "\x00theirs");
    try source.exec(io, &.{ "commit", "-qam", "theirs" });
    try source.exec(io, &.{ "checkout", "-q", "main" });
    try source.writeFile(io, "out/edited", "ours\n");
    try source.writeFile(io, "out/deep/binary", "\x00ours");
    try source.exec(io, &.{ "commit", "-qam", "ours" });

    for ([_][]const u8{ "--no-sparse-index", "--sparse-index" }) |kind| {
        var git = try testgit.Repo.copyOf(gpa, io, &source);
        defer git.deinit();
        var ours = try testgit.Repo.copyOf(gpa, io, &source);
        defer ours.deinit();
        for ([_]*testgit.Repo{ &git, &ours }) |r| try r.exec(io, &.{ "sparse-checkout", "set", "--cone", kind, "in" });
        git.report_failures = false;
        try expect.failure(error.GitFailed, git.exec(io, &.{ "merge", "-q", "side" }));
        var blocked: Blocked = .{};
        var outcome = try mergeSide(gpa, io, &ours, false, &blocked);
        defer outcome.deinit();
        try expect.equal(2, outcome.conflicts.len);

        const their_index = try git.run(io, &.{ "ls-files", "-s", "-t" });
        defer gpa.free(their_index);
        const our_index = try ours.run(io, &.{ "ls-files", "-s", "-t" });
        defer gpa.free(our_index);
        try std.testing.expectEqualStrings(their_index, our_index);
        for ([_][]const u8{ "out/edited", "out/deep/binary", "out/still" }) |path| {
            const theirs_bytes = try git.readOptional(io, path);
            defer if (theirs_bytes) |b| gpa.free(b);
            const our_bytes = try ours.readOptional(io, path);
            defer if (our_bytes) |b| gpa.free(b);
            try std.testing.expectEqualStrings(theirs_bytes orelse "(absent)", our_bytes orelse "(absent)");
        }
    }
}

test "a merge and a fast-forward in a sparse index leave git's index and working tree" {
    const testgit = @import("../testing/git.zig");
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var source = try testgit.Repo.init(gpa, io, &.{});
    defer source.deinit();
    for ([_][]const u8{ "in/f", "out/f", "out/deep/f", "top" }) |path| try source.writeFile(io, path, "base\n");
    try source.exec(io, &.{ "add", "-A" });
    try source.exec(io, &.{ "commit", "-qm", "base" });
    try source.exec(io, &.{ "checkout", "-qb", "side" });
    for ([_][]const u8{ "in/f", "in/new", "out/f", "out/new", "out/newer/f" }) |path| try source.writeFile(io, path, "theirs\n");
    try source.exec(io, &.{ "add", "-A" });
    try source.exec(io, &.{ "commit", "-qm", "theirs" });
    try source.exec(io, &.{ "checkout", "-q", "main" });

    for ([_]bool{ true, false }) |forward| {
        if (!forward) {
            try source.writeFile(io, "top", "ours\n");
            try source.exec(io, &.{ "commit", "-qam", "ours" });
        }
        var git = try testgit.Repo.copyOf(gpa, io, &source);
        defer git.deinit();
        var ours = try testgit.Repo.copyOf(gpa, io, &source);
        defer ours.deinit();
        for ([_]*testgit.Repo{ &git, &ours }) |r| {
            try r.exec(io, &.{ "sparse-checkout", "set", "--cone", "--sparse-index", "in" });
            const collapsed = try r.run(io, &.{ "ls-files", "--sparse" });
            defer gpa.free(collapsed);
            try std.testing.expectEqualStrings("in/f\nout/\ntop\n", collapsed);
        }
        try git.exec(io, if (forward) &.{ "merge", "-q", "--ff-only", "side" } else &.{ "merge", "-q", "--no-commit", "side" });
        var blocked: Blocked = .{};
        var outcome = try mergeSide(gpa, io, &ours, forward, &blocked);
        defer outcome.deinit();
        try std.testing.expect(outcome.isClean());

        const their_index = try git.run(io, &.{ "ls-files", "-s", "-t" });
        defer gpa.free(their_index);
        const our_index = try ours.run(io, &.{ "ls-files", "-s", "-t" });
        defer gpa.free(our_index);
        try std.testing.expectEqualStrings(their_index, our_index);
        const inside = try ours.readFile(io, "in/f");
        defer gpa.free(inside);
        try std.testing.expectEqualStrings("theirs\n", inside);
        const new = try ours.readFile(io, "in/new");
        defer gpa.free(new);
        try std.testing.expectEqualStrings("theirs\n", new);
        // Changed there, or new there: out of the working tree all the same.
        try std.testing.expectError(error.FileNotFound, git.dir.access(io, "out", .{}));
        try std.testing.expectError(error.FileNotFound, ours.dir.access(io, "out", .{}));
    }
}

test "an index with no cache tree is left without one by a merge that cannot name its tree" {
    const testgit = @import("../testing/git.zig");
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var source = try testgit.Repo.init(gpa, io, &.{});
    defer source.deinit();
    try source.writeFile(io, "dir/both", "base\n");
    try source.writeFile(io, "top", "base\n");
    try source.exec(io, &.{ "add", "-A" });
    try source.exec(io, &.{ "commit", "-qm", "base" });
    try source.exec(io, &.{ "checkout", "-qb", "side" });
    try source.writeFile(io, "dir/both", "theirs\n");
    try source.exec(io, &.{ "commit", "-qam", "theirs" });
    try source.exec(io, &.{ "checkout", "-q", "main" });

    // A fast-forward beside a file staged beyond the old tree, and a merge
    // that ends in a conflict.
    for ([_]bool{ true, false }) |forward| {
        var r = try testgit.Repo.copyOf(gpa, io, &source);
        defer r.deinit();
        if (forward) {
            try r.writeFile(io, "staged", "mine\n");
        } else {
            try r.writeFile(io, "dir/both", "ours\n");
            try r.exec(io, &.{ "commit", "-qam", "ours" });
        }
        try r.dir.deleteFile(io, ".git/index");
        try r.exec(io, &.{ "add", "-A" });
        {
            var repo = try Repository.open(gpa, io, r.dir, .{});
            defer repo.deinit(io);
            var index = try repo.openIndex(io);
            defer index.deinit();
            try std.testing.expect(index.cache_tree == null);
        }
        var blocked: Blocked = .{};
        var outcome = try mergeSide(gpa, io, &r, forward, &blocked);
        defer outcome.deinit();
        try expect.equal(@as(usize, if (forward) 0 else 1), outcome.conflicts.len);

        var repo = try Repository.open(gpa, io, r.dir, .{});
        defer repo.deinit(io);
        var index = try repo.openIndex(io);
        defer index.deinit();
        try std.testing.expect(index.cache_tree == null);
        try r.exec(io, &.{"fsck"});
    }
}

test "a merge that puts a file where a populated submodule stands is refused, and takes an empty one's directory" {
    const testgit = @import("../testing/git.zig");
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var r = try testgit.Repo.init(gpa, io, &.{});
    defer r.deinit();
    try r.exec(io, &.{ "init", "-q", "-b", "main", "lib" });
    try r.exec(io, &.{ "-C", "lib", "commit", "-q", "--allow-empty", "-m", "lib" });
    try r.exec(io, &.{ "-c", "advice.addEmbeddedRepo=false", "add", "lib" });
    try r.exec(io, &.{ "commit", "-qm", "base" });
    const base = try r.line(io, &.{ "rev-parse", "HEAD" });
    defer gpa.free(base);
    // The branch replaces the submodule, made without the working tree.
    try r.writeFile(io, ".git/lib-file", "a file now\n");
    const blob = try r.line(io, &.{ "hash-object", "-w", ".git/lib-file" });
    defer gpa.free(blob);
    const cacheinfo = try gpa.print("100644,{s},lib", .{blob});
    defer gpa.free(cacheinfo);
    try r.exec(io, &.{ "rm", "-q", "--cached", "lib" });
    try r.exec(io, &.{ "update-index", "--add", "--cacheinfo", cacheinfo });
    try r.exec(io, &.{ "commit", "-qm", "theirs" });
    try r.exec(io, &.{ "branch", "side" });
    try r.exec(io, &.{ "reset", "-q", "--soft", base });
    try r.exec(io, &.{ "reset", "-q", "--mixed" });
    try r.writeFile(io, "lib/untracked", "work\n");

    for ([_]bool{ true, false }) |forward| {
        var blocked: Blocked = .{};
        try std.testing.expectError(error.UntrackedWouldBeOverwritten, mergeSide(gpa, io, &r, forward, &blocked));
        try std.testing.expectEqualStrings("lib", blocked.path());
        const kept = try r.readFile(io, "lib/untracked");
        defer gpa.free(kept);
        try std.testing.expectEqualStrings("work\n", kept);
        try r.dir.access(io, "lib/.git/HEAD", .{});
    }

    // A file of the person's own in the submodule's place.
    try r.dir.deleteTree(io, "lib");
    try r.writeFile(io, "lib", "mine\n");
    for ([_]bool{ true, false }) |forward| {
        var blocked: Blocked = .{};
        try std.testing.expectError(error.UntrackedWouldBeOverwritten, mergeSide(gpa, io, &r, forward, &blocked));
        try std.testing.expectEqualStrings("lib", blocked.path());
        const kept = try r.readFile(io, "lib");
        defer gpa.free(kept);
        try std.testing.expectEqualStrings("mine\n", kept);
    }

    try r.dir.deleteFile(io, "lib");
    try r.dir.createDir(io, "lib", .default_dir);
    var blocked: Blocked = .{};
    var outcome = try mergeSide(gpa, io, &r, true, &blocked);
    defer outcome.deinit();
    const written = try r.readFile(io, "lib");
    defer gpa.free(written);
    try std.testing.expectEqualStrings("a file now\n", written);
}

test "a file put into a directory a merge empties for a file, once the merge has looked at it, stays" {
    const testgit = @import("../testing/git.zig");
    const shakedown = @import("shakedown");
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    // Another process writes `x/new` just before `x/a` goes.
    const Racing = struct {
        failure: ?anyerror = null,

        const Layer = shakedown.Layer(@This(), .{ .dirDeleteFile = delete });

        fn delete(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8) Io.Dir.DeleteFileError!void {
            const l = Layer.of(userdata);
            if (std.mem.eql(u8, path, "x/a")) dir.writeFile(l.base, .{ .sub_path = "x/new", .data = "mine\n" }) catch |err| {
                l.state.failure = err;
            };
            return l.base.vtable.dirDeleteFile(l.base.userdata, dir, path);
        }
    };
    var r = try testgit.Repo.init(gpa, io, &.{});
    defer r.deinit();
    try r.writeFile(io, "x/a", "a\n");
    try r.writeFile(io, "other", "other\n");
    try r.exec(io, &.{ "add", "-A" });
    try r.exec(io, &.{ "commit", "-qm", "base" });
    try r.exec(io, &.{ "checkout", "-q", "-b", "side" });
    try r.exec(io, &.{ "rm", "-rq", "x" });
    try r.writeFile(io, "x", "a file now\n");
    try r.exec(io, &.{ "add", "-A" });
    try r.exec(io, &.{ "commit", "-qm", "theirs" });
    try r.exec(io, &.{ "checkout", "-q", "-" });

    for ([_]bool{ true, false }) |forward| {
        var racing: Racing.Layer = .init(io, .{});
        var blocked: Blocked = .{};
        try expect.failure(error.UntrackedWouldBeOverwritten, mergeSide(gpa, racing.io(), &r, forward, &blocked));
        if (racing.state.failure) |err| return err;
        const kept = try r.readFile(io, "x/new");
        defer gpa.free(kept);
        try std.testing.expectEqualStrings("mine\n", kept);
        try r.dir.deleteFile(io, "x/new");
        try r.exec(io, &.{ "reset", "-q", "--hard" });
    }
}

test "a submodule that runs out of memory being opened is not one that is not checked out" {
    const testgit = @import("../testing/git.zig");
    const io = std.testing.io;
    var git = try testgit.Repo.init(std.testing.allocator, io, &.{});
    defer git.deinit();
    try git.exec(io, &.{ "init", "-q", "sub" });
    try git.writeFile(io, "sub/s", "s\n");
    try git.exec(io, &.{ "-C", "sub", "add", "-A" });
    try git.exec(io, &.{ "-C", "sub", "commit", "-q", "-m", "one" });
    try git.exec(io, &.{ "-C", "sub", "branch", "other" });
    var repo = try Repository.open(std.testing.allocator, io, git.dir, .{});
    defer repo.deinit(io);
    var at: usize = 0;
    while (true) : (at += 1) {
        var failing: std.testing.FailingAllocator = .init(std.testing.allocator, .{ .fail_index = at });
        var opener: SubmoduleOpener = .{ .gpa = failing.allocator(), .io = io, .repo = &repo, .wt = .of(git.dir) };
        defer opener.deinit();
        if (opener.interface.open("sub")) |found| {
            // An allocation it can do without may fail; the submodule is
            // there all the same.
            try expect.equal(3, found.?.tips.len);
        } else |err| try expect.equal(error.OutOfMemory, err);
        if (!failing.has_induced_failure) break;
    }
    try std.testing.expect(at != 0);
}

test "a sparse merge with conflicts that runs out of memory at any allocation frees what it had" {
    const testgit = @import("../testing/git.zig");
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    // Changed here and left despite the patterns: enough of them that their
    // list, the last thing the outcome is given, takes a buffer of its own.
    var strays: [48][]const u8 = undefined;
    var names: std.heap.ArenaAllocator = .init(gpa);
    defer names.deinit();
    for (&strays, 0..) |*path, i| path.* = try names.allocator().print("out/{d:0>100}", .{i});
    for ([_][]const u8{ "in/clash", "in/theirs", "out/clash" }) |path| try git.writeFile(io, path, "base\n");
    for (strays) |path| try git.writeFile(io, path, "base\n");
    try git.exec(io, &.{ "add", "-A" });
    try git.exec(io, &.{ "commit", "-qm", "base" });
    try git.exec(io, &.{ "checkout", "-qb", "side" });
    try git.exec(io, &.{ "rm", "-q", "out/clash" });
    for ([_][]const u8{ "in/clash", "in/theirs" }) |path| try git.writeFile(io, path, "theirs\n");
    try git.exec(io, &.{ "commit", "-qam", "theirs" });
    try git.exec(io, &.{ "checkout", "-q", "main" });
    for ([_][]const u8{ "in/clash", "out/clash" }) |path| try git.writeFile(io, path, "ours\n");
    try git.exec(io, &.{ "commit", "-qam", "ours" });
    try git.exec(io, &.{ "sparse-checkout", "set", "--cone", "--no-sparse-index", "in" });
    for (strays) |path| try git.writeFile(io, path, "mine\n");

    var repo = try Repository.open(gpa, io, git.dir, .{});
    defer repo.deinit(io);
    const ours = (try repo.head(io)).?;
    defer gpa.free(ours.name);
    const theirs = (try repo.refStore().resolve(gpa, io, "refs/heads/side")).?;
    defer gpa.free(theirs.name);
    const options: Options = .{ .grants = .none };
    var state = try repo.loadWorktree(io, .{ .filters = options.grants.filters });
    defer state.deinit(io);
    var machinery: Machinery = undefined;
    try machinery.init(gpa, names.allocator(), io, &repo, git.dir, .{ .rules = state.rules(), .options = options });
    defer machinery.deinit(io);
    var merged = try ort.commits(gpa, io, repo.objectDatabase(), .{ .ours = ours.oid, .theirs = theirs.oid }, machinery.ort);
    defer merged.deinit();
    const tree = try repo.commitTree(io, ours.oid);

    var at: usize = 0;
    while (true) : (at += 1) {
        errdefer std.debug.print("allocation {d}\n", .{at});
        // What the try before wrote is put back; its index was never committed.
        try git.writeFile(io, "in/clash", "ours\n");
        try git.writeFile(io, "in/theirs", "base\n");
        git.dir.deleteFile(io, "out/clash") catch |err| switch (err) {
            error.FileNotFound => {}, // not written yet
            else => |e| return e,
        };
        var locked = try repo.lockIndex(io);
        defer locked.deinit(io);
        var failing: std.testing.FailingAllocator = .init(gpa, .{ .fail_index = at });
        var arena: std.heap.ArenaAllocator = .init(failing.allocator());
        if (carry(failing.allocator(), io, &repo, &locked.index, &arena, tree, state.rules(), .{
            .tree = merged.tree,
            .conflicted = merged.conflicted,
            .messages = merged.messages,
        }, options)) |carried| {
            // An allocation it can do without may fail.
            var outcome = carried;
            defer outcome.deinit();
            try expect.equal(2, outcome.conflicts.len);
            try expect.equal(strays.len, outcome.despite_patterns.len);
        } else |err| {
            arena.deinit();
            try expect.equal(error.OutOfMemory, err);
        }
        try expect.equal(failing.allocated_bytes, failing.freed_bytes);
        if (!failing.has_induced_failure) break;
    }
    try std.testing.expect(at > strays.len);
}
