//! Putting work aside and bringing it back, in git's own shape.
//!
//! A stash is three or four commits, and git's commands read nothing but
//! their shape, so the shape is the format. `W`, the one `refs/stash` names,
//! records the working tree. Its first parent is the commit `HEAD` was on;
//! its second is `I`, which records the index and has that commit as its
//! only parent; a third, `U`, with no parent at all, records the untracked
//! files when they were asked for. The messages are git's, byte for byte —
//! `WIP on main: 1234567 subject`, `index on …`, `untracked files on …` — and
//! the list of stashes is the log of `refs/stash`, newest first, so
//! `git stash list` reads what is written here and this reads what git
//! wrote. The commits are never signed, because git never signs them.
//!
//! Bringing one back is a three-way merge through `merge.zig`: from the
//! commit the stash was made on, to the index as it is now on one side and
//! the stashed working tree on the other. Nothing is written until every
//! path the merge would change has been checked. A file there with changes
//! of its own, or an untracked file in the way, is a named refusal with
//! nothing touched, where git's merge refuses too. A conflict is not an
//! error: it is recorded the way git records one — the stages in the index
//! and the marked-up file in the working tree — and `pop` then keeps the
//! stash, as git does. What git does not do is refuse an ignored file in
//! the way; it overwrites it, and here that is a refusal as well. Nor does
//! git ask, before it puts files back to `HEAD`, whether an untracked file
//! standing where one goes is in the stash: `push`, and an operation's
//! autostash, refuse to lose one the stash was not asked to take.
//!
//! The merge is the one every command makes: renames followed, and the merge
//! attributes and settings read. `--index` alone is a patch, as git applies
//! it, and reads none of them.

const ErrorNamespace = @This();
const Self = @This();

const std = @import("std");
const aegis = @import("aegis");
const seam = @import("input.zig");
const under_way = @import("../repo/under_way.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const hash = @import("../hash/hash.zig");
const object = @import("../object/object.zig");
const message = @import("../object/message.zig");
const pretty = @import("../pretty/pretty.zig");
const index_mod = @import("../index/index.zig");
const sparse_index = @import("../index/sparse_index.zig");
const refs_mod = @import("../refs/refs.zig");
const durability = @import("../refs/durability.zig");
const repo_mod = @import("../repo/repo.zig");
const worktree = @import("../checkout/checkout.zig");
const merge = @import("../merge/merge.zig");
const three_way = @import("../merge/three_way.zig");
const diff = @import("../diff/diff.zig");
const hooks = @import("../hooks.zig");
const head_mod = @import("../repo/head.zig");
const fs = @import("../fs/fs.zig");
const disk_names = @import("../fs.zig").disk_names;
const ignore = @import("../patterns.zig").ignore;
const attributes = @import("../patterns.zig").attributes;
const pathspec_mod = @import("../patterns.zig").pathspec;
const odb_mod = @import("../odb/odb.zig");
const abbrev_mod = @import("../odb/abbrev.zig");
const parallax = @import("parallax");
const convert = @import("../checkout/convert.zig");
const Grants = @import("../repo/grants.zig").Grants;
const granted = @import("../repo/granted.zig");
const state_file = @import("../repo/state.zig");
const reset = @import("../worktree/reset.zig");
const sparse_checkout = @import("../worktree/sparse_checkout.zig");
const losses = @import("../worktree/losses.zig");

const Oid = hash.Oid;
const Repository = repo_mod.Repository;
const FoldedNames = @import("../index/folded_names.zig").FoldedNames;
const rule_files = @import("../index/rule_files.zig");
const sparse = @import("../patterns.zig").sparse;
const Index = index_mod.Index;

/// The ref every stash hangs from.
const ref_names = @import("../names.zig").ref;
const c_quote = @import("../text.zig").c_quote;
const order = @import("../text.zig").order;
const ref_name = ref_names.stash;

/// Errors from stashing.
pub const Error = error{
    /// A repository with no working tree has nothing to put aside.
    BareRepository,
    /// `HEAD` has no commit yet, and a stash is made on one.
    NoInitialCommit,
    /// The index holds a conflict, which no tree can record and which a
    /// stash cannot be applied on top of.
    UnmergedIndex,
    /// A path given to `push` matches nothing the index tracks.
    /// `Refusal` names it.
    PathspecUnmatched,
    /// There is no `stash@{n}`.
    NoSuchStash,
    /// The commit is not shaped like a stash: it needs at least two parents.
    NotAStash,
    /// A file the merge would change has changes of its own. `Refusal`
    /// names it.
    LocalChangesWouldBeOverwritten,
    /// An untracked or ignored file, or a directory with something in it,
    /// is where the stash would put a file. `Refusal` names it.
    UntrackedWouldBeOverwritten,
    /// The stash's index changes do not merge onto the index as it is,
    /// which is what git means by "conflicts in index. Try without
    /// --index."
    IndexConflict,
    /// An untracked directory holding a repository of its own, which a stash
    /// would record as a submodule. `Refusal` names it.
    NestedRepository,
    /// `merge.conflictStyle` names no style git has, which git dies on.
    InvalidConflictStyle,
} || pretty.Error || pathspec_mod.Error || pathspec_mod.MatchError || repo_mod.WriteError || refs_mod.TransactionError || worktree.Error || merge.Error || diff.TextError ||
    diff.Error || hooks.Error || refs_mod.LogReadError || fs.LockError || fs.CommitError ||
    ignore.FileError || attributes.Error || convert.Error || state_file.Error || aegis.own.ReadFileError ||
    reset.Error || refs_mod.ReadError || head_mod.Error || under_way.Error || error{NameTooLong};

/// Where a refusal writes the path it is about.
pub const Refusal = struct {
    buffer: [512]u8 = undefined,
    len: usize = 0,

    /// The path, or empty when nothing was refused.
    pub fn path(r: *const Refusal) []const u8 {
        return r.buffer[0..r.len];
    }

    fn set(r: *Refusal, text: []const u8) void {
        r.len = @min(text.len, r.buffer.len);
        @memcpy(r.buffer[0..r.len], text[0..r.len]);
    }
};

/// Which untracked files a stash takes.
pub const Untracked = enum {
    /// None: `git stash`.
    none,
    /// Those no ignore rule excludes: `--include-untracked`.
    include,
    /// Every one, ignored or not: `--all`.
    all,
};

/// How `push` stashes.
pub const PushOptions = struct {
    /// The author and committer of the stash's commits, whose time is the
    /// caller's.
    who: object.Signature,
    /// `-m`: the stash is then `On <branch>: <message>`.
    message: ?[]const u8 = null,
    /// `--keep-index`: what is staged stays, in the index and in the working
    /// tree, one outside a sparse checkout's patterns too, whether the index
    /// is sparse or full.
    keep_index: bool = false,
    untracked: Untracked = .none,
    /// Only these paths: each names a file, a directory, or a glob in which
    /// `*` crosses `/`, as a pathspec does. Empty is everything.
    paths: []const []const u8 = &.{},
    refusal: ?*Refusal = null,
    /// The clean and smudge filters the files go through: with none, a path
    /// a required filter names is refused and every other filter passed
    /// over. Its `reference-transaction` hook is told about the update to
    /// `refs/stash`, and without `paths` about `ORIG_HEAD`, `HEAD` and each
    /// ref of what was under way.
    grants: Grants,
};

/// How `apply` and `pop` restore.
pub const ApplyOptions = struct {
    /// Whom `HEAD`'s log names for the reset `index` makes.
    who: object.Signature,
    /// `--index`: restore the index as it was stashed, not only the working
    /// tree. `null` asks `stash.index`, which is off unless set. Where it
    /// brings a staged change back it also resets as `git stash` does:
    /// `ORIG_HEAD` and `HEAD`'s log record it, `HEAD` staying where it is,
    /// and the cherry-pick, revert or merge under way ends.
    index: ?bool = null,
    /// `--label-ours`, `--label-base` and `--label-theirs`: what the markers
    /// of a conflict call its sides. `null` has git's own words.
    labels: ?merge.Labels = null,
    /// `null` reads `merge.conflictStyle`.
    conflict_style: ?merge.ConflictStyle = null,
    refusal: ?*Refusal = null,
    /// As for `push`, its hook told of `AUTO_MERGE` where the stash changed a
    /// file, of `refs/stash` when it goes, and of what a reset by `index`
    /// moves.
    grants: Grants,
};

/// One stash, with the commits and trees that make it.
pub const Stash = struct {
    /// `W`, the working tree.
    commit: Oid,
    tree: Oid,
    /// The commit `HEAD` was on.
    base: Oid,
    base_tree: Oid,
    /// `I`, the index.
    index_commit: Oid,
    index_tree: Oid,
    /// `U`, the untracked files, when there are any.
    untracked_commit: ?Oid,
    untracked_tree: ?Oid,
};

/// One line of the list.
pub const Entry = struct {
    commit: Oid,
    /// What `git stash list` prints after `stash@{n}: `. Borrowed from the
    /// list.
    message: []const u8,
};

/// Every stash, newest first: `stash@{0}` is `entries[0]`.
pub const List = struct {
    pub const Error = ErrorNamespace.Error;

    gpa: Allocator,
    log: refs_mod.Log,
    entries: []Entry,

    /// Release the list.
    pub fn deinit(l: *List) void {
        l.gpa.free(l.entries);
        l.log.deinit();
        l.* = undefined;
    }
};

/// What bringing a stash back did.
pub const Applied = struct {
    pub const Error = ErrorNamespace.Error;

    gpa: Allocator,
    arena: std.heap.ArenaAllocator.State,
    /// The paths left in conflict, sorted. Each has its stages in the index
    /// and its marked-up content in the working tree.
    conflicts: []const []const u8,
    /// Whether the index was put back as it was stashed, which `--index`
    /// asks for and which is only needed when the stash's index differed.
    index_restored: bool = false,
    /// Whether `pop` dropped the stash, which it does only when nothing
    /// conflicted, and where another process has not dropped it first.
    dropped: bool = false,
    /// Whether the merge's rename processing came out clean:
    /// `merge.Result.renames_clean`.
    renames_clean: bool = true,
    /// In a sparse checkout, the paths left otherwise than the patterns say,
    /// as `three_way.Outcome.despite_patterns` has them. The stash's own
    /// files are not among them: they come back wherever they are.
    despite_patterns: []const []const u8 = &.{},

    /// Whether the merge was clean: every path merged, and no rename
    /// conflict that leaves none conflicted.
    pub fn isClean(a: *const Applied) bool {
        return a.renames_clean and a.conflicts.len == 0;
    }

    /// Release the result.
    pub fn deinit(a: *Applied) void {
        var arena = a.arena.promote(a.gpa);
        arena.deinit();
        a.* = undefined;
    }
};

/// Every stash, newest first.
pub fn list(io: Io, repo: *Repository) Self.Error!List {
    const gpa = repo.allocator();
    var log = try repo.refStore().readLog(gpa, io, ref_name);
    errdefer log.deinit();
    const entries = try gpa.alloc(Entry, log.entries.len);
    for (entries, 0..) |*e, i| {
        const line = log.entries[log.entries.len - 1 - i];
        e.* = .{ .commit = line.new, .message = line.message };
    }
    return .{ .gpa = gpa, .log = log, .entries = entries };
}

/// `stash@{n}`, taken apart.
pub fn get(io: Io, repo: *Repository, n: usize) Self.Error!Stash {
    var l = try list(io, repo);
    defer l.deinit();
    if (n >= l.entries.len) return error.NoSuchStash;
    return inspect(io, repo, l.entries[n].commit);
}

/// A commit shaped like a stash, taken apart.
pub fn inspect(io: Io, repo: *Repository, commit: Oid) Self.Error!Stash {
    const gpa = repo.allocator();
    const found = try repo.objectDatabase().read(io, commit);
    defer repo.objectDatabase().allocator().free(found.bytes);
    if (found.type != .commit) return error.NotAStash;
    var parsed = try object.Commit.parse(gpa, repo.objectFormat(), found.bytes);
    defer parsed.deinit();
    if (parsed.parents.len < 2) return error.NotAStash;
    const untracked: ?Oid = if (parsed.parents.len > 2) parsed.parents[2] else null;
    return .{
        .commit = commit,
        .tree = parsed.tree,
        .base = parsed.parents[0],
        .base_tree = try repo.commitTree(io, parsed.parents[0]),
        .index_commit = parsed.parents[1],
        .index_tree = try repo.commitTree(io, parsed.parents[1]),
        .untracked_commit = untracked,
        .untracked_tree = if (untracked) |u| try repo.commitTree(io, u) else null,
    };
}

/// What `stash@{n}` changed, from the commit it was made on to the working
/// tree it recorded: `git stash show`.
pub fn show(io: Io, repo: *Repository, n: usize, options: diff.TreeOptions) Self.Error!diff.Changes {
    const stash = try get(io, repo, n);
    return diff.tree(repo.allocator(), io, repo.objectDatabase(), .{ .old = stash.base_tree, .new = stash.tree }, options);
}

/// Everything a stash operation carries around: the rules the working tree
/// is read with, and the index.
const Ctx = struct {
    paths: ?*const pathspec_mod.Pathspec = null,
    repo: *Repository,
    io: Io,
    gpa: Allocator,
    arena: Allocator,
    /// The working tree, the repository's to close.
    wt: aegis.own.Unowned(Io.Dir),
    state: Repository.WorktreeState,
    /// `state`'s.
    rules: worktree.Rules,
    locked: Repository.LockedIndex,
    /// Whether `locked` is held: not while a hook is told of `refs/stash`.
    holds_index: bool = false,
    /// What the operation was granted, its filters `state`'s: those of a
    /// merge made while this lasts.
    grants: Grants,
    /// What a file in the working tree is stored as: line endings, clean
    /// filters and LFS, as `addAll` stores it.
    conv: convert.Session,
    /// The pack the files past `core.bigFileThreshold` that nothing
    /// converts are written into as they are read, as `addAll` writes them;
    /// begun by the first and finished with the tree they are in.
    streamed: ?odb_mod.Odb.OpenPack = null,
    /// `takenAbove`'s answer for each directory asked about.
    above: std.StringHashMapUnmanaged(?[]const u8) = .empty,

    fn init(
        ctx: *Ctx,
        arena: Allocator,
        io: Io,
        repo: *Repository,
        grants: Grants,
    ) Error!void {
        const wt = repo.workDirectory() orelse return error.BareRepository;
        ctx.* = .{
            .repo = repo,
            .io = io,
            .gpa = repo.allocator(),
            .arena = arena,
            .wt = .of(wt),
            .state = try repo.loadWorktree(io, .{ .filters = grants.filters }),
            .rules = undefined,
            .locked = undefined,
            .grants = grants,
            .conv = undefined,
        };
        errdefer ctx.state.deinit(io);
        ctx.rules = ctx.state.rules();
        ctx.grants.filters = granted.lent(ctx.rules.filters);
        try ctx.takeIndex();
        ctx.conv = .open(repo.allocator(), io, .{
            .wt = .of(wt),
            .kind = repo.objectFormat(),
            .core = ctx.rules.core,
            .filters = ctx.rules.filters,
            .programs = grants.programs,
            .index = &ctx.locked.index,
            .db = repo.objectDatabase(),
        });
    }

    /// Lock the index and read it as git reads one: full, with no path
    /// marked `skip-worktree` in a sparse checkout whose file is there after
    /// all.
    fn takeIndex(ctx: *Ctx) Error!void {
        const repo = ctx.repo;
        ctx.locked = try repo.lockIndex(ctx.io);
        errdefer ctx.locked.deinit(ctx.io);
        const db = repo.objectDatabase();
        _ = try sparse_checkout.unmarkPresent(ctx.io, repo, &ctx.locked.index);
        try sparse_index.expand(ctx.gpa, ctx.io, &ctx.locked.index, db, null);
        ctx.holds_index = true;
        ctx.rules.behind = rule_files.behind(&ctx.locked.index, db);
    }

    /// Give the index's lock up with nothing written.
    fn leaveIndex(ctx: *Ctx) void {
        ctx.holds_index = false;
        ctx.locked.deinit(ctx.io);
    }

    /// How the working tree is written: as a checkout writes it.
    fn checkoutOptions(ctx: *const Ctx) worktree.CheckoutOptions {
        var rules = ctx.rules;
        // No file of the working tree gives way for being ignored.
        rules.ignore = null;
        return .{ .rules = rules, .programs = ctx.grants.programs };
    }

    fn deinit(ctx: *Ctx) void {
        if (ctx.streamed) |open| ctx.repo.objectDatabase().abortPack(ctx.io, open);
        ctx.conv.deinit(ctx.io);
        if (ctx.holds_index) ctx.locked.deinit(ctx.io);
        ctx.state.deinit(ctx.io);
        ctx.* = undefined;
    }

    fn unmerged(ctx: *Ctx) bool {
        for (ctx.locked.index.entries.items) |e| {
            if (e.stage != 0) return true;
        }
        return false;
    }

    /// What a file is looked at for: to be compared with its entry, or to be
    /// stored, under the index git has made for the tree it goes into.
    const Taking = union(enum) { compared, stored: ?attributes.Behind };

    /// The path in the working tree as a tree entry would have it, or
    /// `null` when nothing but a directory, or nothing at all, is there; what
    /// is past a symbolic link is not the working tree's. An entry whose
    /// recorded stat still matches is taken from the index without reading
    /// the file, which is what git's refreshed index lets it do.
    fn side(ctx: *Ctx, raw_path: []const u8, entry: ?*const index_mod.Entry, how: Taking) Error!?merge.Side {
        const write = how != .compared;
        const checked = try worktree.readable(raw_path, ctx.rules.protect);
        const path = checked.bytes;
        if (try ctx.takenAbove(path) != null) return null;
        const found = (try fs.statAt(ctx.io, ctx.wt.get(), path)) orelse return null;
        if (found.kind == .directory) return null;
        const indexed_mode: ?object.Mode = if (entry) |e| e.mode else null;
        const mode: object.Mode = if (found.kind == .sym_link)
            .symlink
        else if (!ctx.rules.symlinks and indexed_mode == .symlink)
            .symlink
        else if (ctx.rules.file_mode)
            (if (found.executable) .exec else .file)
        else if (indexed_mode == .exec) .exec else .file;

        if (entry) |e| {
            if (e.mode == mode and !ctx.locked.index.isRacy(e.*) and
                e.matchesStat(found.stat, ctx.rules.statCompare()))
            {
                return .{ .mode = mode, .oid = e.oid };
            }
        }
        var scratch: std.heap.ArenaAllocator = .init(ctx.gpa);
        defer scratch.deinit();
        const a = scratch.allocator();
        var applied: ?attributes.Attributes = null;
        if (mode != .symlink) {
            try ctx.state.attributes.enter(ctx.io, .{ .wt = ctx.wt, .behind = switch (how) {
                .compared => ctx.rules.behind,
                .stored => |behind| behind,
            } }, path);
            applied = try ctx.state.attributes.lookup(a, path, .file);
        }
        // With nothing to convert it, read in pieces: to be named, and past
        // the threshold to be stored.
        const conversion: ?worktree.Conversion = if (applied) |each| .{ .session = &ctx.conv, .path = path, .applied = each } else null;
        if (!write and try worktree.namedInPieces(found, conversion)) {
            return .{ .mode = mode, .oid = try worktree.hashFile(ctx.io, ctx.wt.get(), ctx.repo.objectFormat(), checked) };
        }
        if (try worktree.streamsIn(ctx.rules.big_file_bytes, found, conversion)) {
            const db = ctx.repo.objectDatabase();
            const filling = ctx.streamed orelse blk: {
                ctx.streamed = try db.beginPack(ctx.io, worktree.streamedPackOptions(db));
                break :blk ctx.streamed.?;
            };
            return .{ .mode = mode, .oid = try worktree.writeFileInto(ctx.io, ctx.wt.get(), db, filling, checked) };
        }
        const content = if (applied) |each|
            (try ctx.conv.toGitFile(a, .{ .path = path, .size = found.size, .applied = each }, .{ .storing = if (write) .store else .hash_only })).bytes
        else if (found.kind == .sym_link) blk: {
            var buf: [Io.Dir.max_path_bytes]u8 = undefined;
            break :blk try a.dupe(u8, try seam.linkTarget(ctx.io, ctx.wt.get(), path, &buf));
        } else try fs.readFileSized(a, ctx.io, ctx.wt.get(), path, .{ .size = found.size, .max_bytes = 1 << 31 });
        const oid = if (write)
            try ctx.repo.objectDatabase().write(ctx.io, .blob, content)
        else
            hash.Hasher.object(ctx.repo.objectFormat(), "blob", content);
        return .{ .mode = mode, .oid = oid };
    }

    /// The first of the directories above `path` that a file or a symbolic
    /// link stands for, or `null`: as it was when a path of the directory was
    /// first asked about, before a stash writes anything.
    fn takenAbove(ctx: *Ctx, path: []const u8) Error!?[]const u8 {
        const dir = std.Io.Dir.path.dirnamePosix(path) orelse return null;
        if (ctx.above.get(dir)) |known| return known;
        const kept = try ctx.arena.dupe(u8, path);
        const taken = try worktree.notDirectoryAbove(ctx.io, ctx.wt.get(), kept);
        try ctx.above.put(ctx.arena, kept[0..dir.len], taken);
        return taken;
    }

    /// Finish the pack the streamed files went into, if any did.
    fn finishStreamed(ctx: *Ctx) Error!void {
        const open = ctx.streamed orelse return;
        ctx.streamed = null;
        _ = try ctx.repo.objectDatabase().finishPack(ctx.io, open);
    }

    fn stage0(ctx: *Ctx, path: []const u8) ?*index_mod.Entry {
        return ctx.locked.index.findStage(path, 0);
    }
};

fn sameSide(a: ?merge.Side, b: ?merge.Side) bool {
    if (a == null and b == null) return true;
    if (a == null or b == null) return false;
    return a.?.mode == b.?.mode and a.?.oid.eql(b.?.oid);
}

fn entrySide(entry: ?*const index_mod.Entry) ?merge.Side {
    const e = entry orelse return null;
    return .{ .mode = e.mode, .oid = e.oid };
}

fn mapSide(map: *const std.StringHashMapUnmanaged(TreeEntry), path: []const u8) ?merge.Side {
    const e = map.get(path) orelse return null;
    return .{ .mode = e.mode, .oid = e.oid };
}

const TreeEntry = worktree.TreeEntry;

/// `git stash push`: record the index and the working tree — and the
/// untracked files, if asked — as a stash, then put the working tree and
/// the index back to `HEAD`, as git does. `null` when there is nothing to
/// stash, which git reports as "No local changes to save", and then nothing
/// changes.
///
/// A path marked `skip-worktree` or assume-unchanged goes into the stash as
/// the index has it. Its file is no change to stash and, where the index has
/// the path as `HEAD` does, is left as it is. Where it does not, and the
/// file holds something else again, nothing can put the path back without
/// losing that: `error.LocalChangesWouldBeOverwritten`, with nothing changed.
///
/// A stash of everything, one with no `paths`, ends the cherry-pick, revert
/// or merge that was under way, as git's `reset --hard` does here: its refs
/// and its message go, `keep_index` or not, and `HEAD`'s log and `ORIG_HEAD`
/// say `HEAD` was reset. A sequence of picks with more to do keeps those for
/// its `--continue`. The autostash of a merge goes on the list after the new
/// stash, which is then `stash@{1}`. With `paths` all of it stays.
pub fn push(io: Io, repo: *Repository, options: PushOptions) Self.Error!?Oid {
    return durability.toEnd(repo.refStore(), pushSteps, .{ io, repo, options });
}

fn pushSteps(io: Io, repo: *Repository, options: PushOptions) Self.Error!?Oid {
    return save(io, repo, options, .push);
}

/// How `create` makes a stash.
pub const CreateOptions = struct {
    /// As for `push`.
    who: object.Signature,
    /// The stash is then `On <branch>: <message>`, and `WIP on …` when
    /// `null`.
    message: ?[]const u8 = null,
    refusal: ?*Refusal = null,
    /// The filters, as for `push`. No hook runs here.
    grants: Grants,
};

/// `git stash create`: the stash `push` would make of the index and the
/// tracked files, and nothing more. `refs/stash` does not move and the
/// working tree is left as it is. `null` when there is nothing to stash.
pub fn create(io: Io, repo: *Repository, options: CreateOptions) Self.Error!?Oid {
    return save(io, repo, .{
        .who = options.who,
        .message = options.message,
        .refusal = options.refusal,
        .grants = .{ .programs = options.grants.programs, .hooks = null, .filters = options.grants.filters },
    }, .create);
}

/// How `store` puts a stash on the list.
pub const StoreOptions = struct {
    /// Who the line in the list is by, and when.
    who: object.Signature,
    /// The line's message: `-m`. git's `Created via "git stash store".`
    /// when `null`.
    message: ?[]const u8 = null,
    /// Told about the update to `refs/stash` by `reference-transaction`, or
    /// `null` for no hook.
    hooks: ?*hooks.Runner,
};

/// `git stash store`: put a stash commit on the list, as `stash@{0}`. A
/// commit not shaped like a stash is refused.
pub fn store(io: Io, repo: *Repository, commit: Oid, options: StoreOptions) Self.Error!void {
    _ = try inspect(io, repo, commit);
    try under_way.listStash(io, repo, commit, .{
        .who = options.who,
        .message = options.message orelse "Created via \"git stash store\".",
        .hooks = options.hooks,
    });
}

/// What `save` does besides writing the stash's commits.
const Saving = enum {
    /// `push`: the list gains the stash, and what it took is put back to
    /// `HEAD`.
    push,
    /// `create`: nothing.
    create,
    /// `createAutostash`: nothing, but the caller then puts the index and
    /// the working tree back to `HEAD`.
    autostash,
};

/// The one path every stash is made by: `push`'s whole, `create`'s and an
/// autostash's commits alone.
fn save(io: Io, repo: *Repository, options: PushOptions, saving: Saving) Self.Error!?Oid {
    const gpa = repo.allocator();
    var arena_instance: std.heap.ArenaAllocator = .init(gpa);
    defer arena_instance.deinit();
    const arena = arena_instance.allocator();
    var ctx: Ctx = undefined;
    try ctx.init(arena, io, repo, options.grants);
    defer ctx.deinit();
    var parsed_paths = try repo.parsePathspec(arena, io, options.paths, .{ .index = &ctx.locked.index });
    defer parsed_paths.deinit();
    ctx.paths = &parsed_paths;

    const head = (try repo.head(io)) orelse return error.NoInitialCommit;
    gpa.free(head.name);
    if (ctx.unmerged()) return error.UnmergedIndex;

    const head_bytes = try repo.objectDatabase().read(io, head.oid);
    defer gpa.free(head_bytes.bytes);
    const head_commit_bytes = try arena.dupe(u8, head_bytes.bytes);
    const head_commit = try object.Commit.parse(arena, repo.objectFormat(), head_commit_bytes);
    var head_map = try worktree.flatten(arena, io, repo.objectDatabase(), head_commit.tree);

    if (options.untracked == .none) try requireTracked(&ctx, options.paths, options.refusal);

    const found = try findChanges(&ctx, &head_map, options.keep_index);
    var untracked_files: std.ArrayList([]const u8) = .empty;
    if (options.untracked != .none) try collectUntracked(&ctx, options, &untracked_files);
    if (!found.changed and untracked_files.items.len == 0) return null;
    if (saving != .create) {
        try refuseUnwatched(&ctx, &found.unwatched, options.refusal);
        try refuseUnstashed(&ctx, found.displaced.keys(), untracked_files.items, options.refusal);
    }

    // `<branch>: <abbrev> <subject>`, which every message builds on.
    const branch = (try repo.refStore().currentBranch(arena, io)) orelse "(no branch)";
    var abbrev_buf: [hash.max_hex_len]u8 = undefined;
    const abbrev = try abbrev_mod.unique(io, repo.objectDatabase(), head.oid, abbrev_mod.defaultLength(repo.configuration(), repo.objectDatabase()), &abbrev_buf);
    // git's `pp_commit_easy`: the subject in the log's encoding
    const shown = try pretty.reencodeCommit(arena, head_commit_bytes, try message.logOutputEncoding(repo.configuration()));
    const subject = try message.onelineSubject(arena, (try object.Commit.parse(arena, repo.objectFormat(), shown.bytes)).message);
    const label = try arena.print("{s}: {s} {s}", .{ branch, abbrev, subject });

    // `I`: the index as it stands.
    const index_tree = try worktree.writeTree(gpa, io, &ctx.locked.index, repo.objectDatabase());
    const index_commit = try writeCommit(io, repo, index_tree, &.{head.oid}, options.who, try arena.print("index on {s}\n", .{label}));

    // `U`: the untracked files, in a tree of their own, which is empty when
    // they were asked for and there are none.
    var untracked_commit: ?Oid = null;
    if (options.untracked != .none) {
        const tree = try untrackedTree(&ctx, untracked_files.items);
        untracked_commit = try writeCommit(io, repo, tree, &.{}, options.who, try arena.print("untracked files on {s}\n", .{label}));
    }
    const work_tree = try workTree(&ctx, found.updates.items);
    const stash_message = if (options.message) |m|
        try arena.print("On {s}: {s}", .{ branch, m })
    else
        try arena.print("WIP on {s}", .{label});
    var parents: std.ArrayList(Oid) = .empty;
    try parents.appendSlice(arena, &.{ head.oid, index_commit });
    if (untracked_commit) |u| try parents.append(arena, u);
    // `inspect` reads a stash back by these places: what it was made on,
    // the index, then the untracked files.
    aegis.assert.invariant(parents.items.len == 2 + @as(usize, @intFromBool(untracked_commit != null)), "a stash's parents are its base, its index and, when kept, its untracked files");
    const stash_commit = try writeCommit(io, repo, work_tree, parents.items, options.who, stash_message);
    if (saving != .push) return stash_commit;

    // git holds no lock on the index while `refs/stash` moves, so its hook
    // may use the index.
    if (options.grants.hooks != null) ctx.leaveIndex();
    // A log that is gone with its ref still there is cleared first, as git
    // does, so the new stash starts a list rather than joining a broken one.
    if (!try repo.refStore().logExists(gpa, io, ref_name)) try clear(io, repo, .{ .hooks = options.grants.hooks });
    try under_way.listStash(io, repo, stash_commit, .{ .who = options.who, .message = stash_message, .hooks = options.grants.hooks });
    if (options.grants.hooks != null) try ctx.takeIndex();
    try resetAfterPush(&ctx, &head_map, head_commit.tree, index_tree, untracked_files.items, options);
    try ctx.locked.commit(io);
    if (options.paths.len == 0) try endUnderWay(io, repo, options.who, options.grants.hooks);
    return stash_commit;
}

/// What git's `reset --hard` does once the index and the working tree are
/// reset: `ORIG_HEAD` and `HEAD`'s log record it, `HEAD` staying where it is
/// now, and what was under way ends.
fn endUnderWay(io: Io, repo: *Repository, who: object.Signature, runner: ?*hooks.Runner) Error!void {
    var head = try head_mod.read(repo.allocator(), io, repo);
    defer head.deinit(repo.allocator());
    const at = head.oid orelse return error.NoInitialCommit;
    try repo.refStore().root().replace(repo.allocator(), io, .orig_head, .{ .oid = at, .hooks = runner });
    try head_mod.advance(io, repo, head, at, .{ .who = who, .message = "reset: moving to HEAD", .hooks = runner });
    try under_way.endAll(io, repo, .{ .who = who, .hooks = runner });
}

/// A path whose file `push` takes from the disk: `null` where it is gone.
const Update = struct { path: []const u8, side: ?merge.Side };

/// What a stash finds in the working tree.
const Found = struct {
    /// Whether anything differs, in the index or on the disk.
    changed: bool = false,
    /// Every tracked path whose file is not what the index has, which the
    /// working-tree commit takes from the disk.
    updates: std.ArrayList(Update) = .empty,
    /// The paths the index takes unseen (`worktree.unwatched`) and has
    /// otherwise than `HEAD`, to what `HEAD` has there: the reset after the
    /// stash writes them, and the stash does not have their files.
    unwatched: losses.Updates = .empty,
    /// What stands on the disk where a file goes back, other than a file at
    /// its path: a directory there, or a file or a symbolic link where one
    /// above it was.
    displaced: std.array_hash_map.String(void) = .empty,
};

/// Compare every path the stash covers, in the index, in `HEAD` and on the
/// disk. With `keep_index` the paths only the index has go back as well.
fn findChanges(ctx: *Ctx, head_map: *std.StringHashMapUnmanaged(TreeEntry), keep_index: bool) Error!Found {
    var candidates: std.array_hash_map.String(void) = .empty;
    var head_it = head_map.keyIterator();
    while (head_it.next()) |key| {
        if (try ctx.paths.?.matches(ctx.io, key.*)) try candidates.put(ctx.arena, key.*, {});
    }
    for (ctx.locked.index.entries.items) |e| {
        if (try ctx.paths.?.matches(ctx.io, e.path)) try candidates.put(ctx.arena, e.path, {});
    }
    var found: Found = .{};
    for (candidates.keys()) |path| {
        const entry = ctx.stage0(path);
        const in_head = mapSide(head_map, path);
        const head_link = if (in_head) |h| h.mode == .gitlink else false;
        if (entry) |e| if (e.mode == .gitlink) {
            // `HEAD`'s file goes back where the submodule is checked out.
            if (in_head != null and !head_link) try found.displaced.put(ctx.arena, path, {});
            continue;
        };
        // A submodule no longer tracked is no change to stash by itself, but
        // a file standing where it was goes with the rest.
        if (!sameSide(entrySide(entry), in_head) and (entry != null or !head_link)) found.changed = true;
        const goes_back = in_head != null or keep_index;
        // The file of a path the index takes unseen is what the index has.
        if (entry) |e| if (worktree.unwatched(e.*)) {
            if (sameSide(entrySide(e), in_head)) continue;
            try found.unwatched.put(ctx.arena, path, head_map.get(path));
            // The index has no content for one staged with `add -N`, so its
            // file is asked below.
            if (!e.intent_to_add) {
                const there = try fs.statAt(ctx.io, ctx.wt.get(), path) != null;
                if (e.skip_worktree and !there) continue;
                const above = try ctx.takenAbove(path);
                if (above) |taken| if (goes_back) try found.displaced.put(ctx.arena, taken, {});
                // git's `update-index --remove` looks for the file of one
                // marked assume-unchanged that is staged, and takes it out
                // if gone.
                if (!e.skip_worktree and (above != null or !there)) try found.updates.append(ctx.arena, .{ .path = path, .side = null });
                continue;
            }
        };
        if (try ctx.takenAbove(path)) |above| {
            if (goes_back) try found.displaced.put(ctx.arena, above, {});
        } else if (try fs.statAt(ctx.io, ctx.wt.get(), path)) |there| {
            // A directory where a file was is not something a tree can
            // record in its place, and git leaves the entry as the index
            // has it. A submodule's stays where the submodule goes back.
            if (there.kind == .directory) {
                if (entry != null) found.changed = true;
                if (goes_back and (!head_link or keep_index)) try found.displaced.put(ctx.arena, path, {});
                continue;
            }
        }
        const on_disk = try ctx.side(path, entry, .compared);
        // One staged that `HEAD` has not, with no file: git looks for what
        // `HEAD` has or the disk, and keeps the entry as it is staged.
        if (on_disk == null and in_head == null) {
            if (entry != null) found.changed = true;
            continue;
        }
        if (entry != null and !sameSide(on_disk, entrySide(entry))) found.changed = true;
        // An entry that only says a file will be added is in no tree.
        const recorded: ?merge.Side = if (entry) |e| (if (e.intent_to_add) null else entrySide(e)) else null;
        if (!sameSide(on_disk, recorded)) try found.updates.append(ctx.arena, .{ .path = path, .side = on_disk });
    }
    return found;
}

/// Refuse a stash whose reset would be refused, or would lose what it does
/// not hold: a path the index takes unseen, staged otherwise than `HEAD` has
/// it, whose file is not what is staged. One a sparse checkout leaves out is
/// not written. git makes the stash first, and leaves it on the list.
fn refuseUnwatched(ctx: *Ctx, staged: *const losses.Updates, refusal: ?*Refusal) Error!void {
    if (staged.count() == 0) return;
    const index = &ctx.locked.index;
    var left_out: three_way.LeftOut = try .read(ctx.gpa, ctx.io, ctx.repo);
    defer left_out.deinit();
    var written: losses.Updates = .empty;
    for (staged.keys(), staged.values()) |path, want| {
        const out = left_out.enabled and (left_out.patterns == null or left_out.names(path));
        if (out and index.find(path).?.skip_worktree) continue;
        try written.put(ctx.arena, path, want);
    }
    var blocked: three_way.Blocked = .{};
    errdefer if (refusal) |r| if (blocked.len != 0) r.set(blocked.path());
    try losses.refuseUnwatched(ctx.gpa, ctx.io, ctx.repo, .{ .index = index, .updates = &written, .db = ctx.repo.objectDatabase() }, .{
        .rules = ctx.rules,
        .programs = ctx.grants.programs,
        .blocked = &blocked,
    });
}

/// Refuse a stash whose files would go back over something it does not
/// hold: an untracked file in a directory standing where a file goes, or
/// one standing where a directory goes, that the stash was not asked to
/// take. git's stash loses it.
fn refuseUnstashed(ctx: *Ctx, displaced: []const []const u8, untracked: []const []const u8, refusal: ?*Refusal) Error!void {
    if (displaced.len == 0) return;
    const fold = ctx.repo.settings().ignore_case;
    var held: Held = .{ .tracked = .init(ctx.arena, &ctx.locked.index, fold), .untracked = .init(ctx.arena, fold) };
    for (untracked) |path| try held.untracked.put(path);
    for (displaced) |path| {
        const lost = (try unheld(ctx, &held, path)) orelse continue;
        if (refusal) |r| r.set(lost);
        return error.UntrackedWouldBeOverwritten;
    }
}

/// What a stash holds of the files on the disk, by their names.
const Held = struct {
    /// The index's names.
    tracked: FoldedNames,
    /// The untracked files it takes.
    untracked: Names,

    const Names = struct {
        arena: Allocator,
        names: std.HashMapUnmanaged([]const u8, []const u8, Context, std.hash_map.default_max_load_percentage) = .empty,
        context: Context,

        const Context = sparse.Cone.DirContext;

        fn init(arena: Allocator, fold: bool) Names {
            return .{ .arena = arena, .context = .{ .fold = fold } };
        }

        fn put(u: *Names, path: []const u8) Allocator.Error!void {
            try u.names.putContext(u.arena, path, path, u.context);
        }
    };

    /// Whether the file at `path` is one of them. Under
    /// `core.ignoreCase` it may be asked for in another case than the disk
    /// has it, and is the one so named where that is the same file.
    fn has(h: *Held, ctx: *Ctx, path: []const u8) Error!bool {
        if (ctx.stage0(path) != null) return true;
        const names = [_]?[]const u8{ h.untracked.names.getContext(path, h.untracked.context), (try h.tracked.find(path)).entry };
        for (names) |named| {
            const name = named orelse continue;
            if (std.mem.eql(u8, name, path)) return true;
            if (try fs.sameFile(ctx.io, ctx.wt.get(), name, ctx.wt.get(), path)) return true;
        }
        return false;
    }
};

/// The first file at `path` or under it that is not in `held`, or `null`.
fn unheld(ctx: *Ctx, held: *Held, path: []const u8) Error!?[]const u8 {
    const found = (try fs.statAt(ctx.io, ctx.wt.get(), path)) orelse return null;
    if (found.kind != .directory) return if (try held.has(ctx, path)) null else path;
    var dir = try ctx.wt.get().openDir(ctx.io, path, .{ .iterate = true });
    defer dir.close(ctx.io);
    var it: fs.Names = .init(dir, ctx.repo.settings().precompose_unicode);
    while (try it.next(ctx.io)) |item| {
        if (try unheld(ctx, held, try ctx.arena.print("{s}/{s}", .{ path, item.name }))) |lost| return lost;
    }
    return null;
}

/// Refuse a pathspec that names nothing the index tracks.
fn requireTracked(ctx: *Ctx, paths: []const []const u8, refusal: ?*Refusal) Error!void {
    for (paths) |spec| {
        var parsed = try ctx.repo.parsePathspec(ctx.arena, ctx.io, &.{spec}, .{ .index = &ctx.locked.index });
        defer parsed.deinit();
        const hit = for (ctx.locked.index.entries.items) |e| {
            if (try parsed.matches(ctx.io, e.path)) break true;
        } else false;
        if (!hit) {
            if (refusal) |r| r.set(spec);
            return error.PathspecUnmatched;
        }
    }
}

/// The tree of a stash's `U` commit: the untracked files as they are.
fn untrackedTree(ctx: *Ctx, paths: []const []const u8) Error!Oid {
    var temp: Index = .initEmpty(ctx.gpa, ctx.repo.objectFormat());
    defer temp.deinit();
    ctx.state.attributes.leave();
    defer ctx.state.attributes.leave();
    for (paths) |path| {
        // git gathers them in an index that has nothing else.
        const s = (try ctx.side(path, null, .{ .stored = null })) orelse continue;
        try temp.add(.{ .path = path, .oid = s.oid, .mode = s.mode });
    }
    try ctx.finishStreamed();
    return worktree.writeTree(ctx.gpa, ctx.io, &temp, ctx.repo.objectDatabase());
}

/// The files a stash's working tree has not, or has as a link: out of the
/// index by the time git takes the others in.
const Gone = struct {
    paths: std.StringHashMapUnmanaged(void) = .empty,
    node: attributes.Behind.Changes = .{ .find = find },

    fn find(node: *const attributes.Behind.Changes, _: Io, path: []const u8) attributes.Error!?attributes.Behind.Change {
        const g: *const Gone = @alignCast(@fieldParentPtr("node", node)); // find is installed only on a Gone's node
        return if (g.paths.contains(path)) .gone else null;
    }
};

/// The tree of a stash's `W` commit: the index, with every tracked file
/// that is not what the index has taken from the disk.
fn workTree(ctx: *Ctx, updates: []const Update) Error!Oid {
    var temp: Index = .initEmpty(ctx.gpa, ctx.repo.objectFormat());
    defer temp.deinit();
    try temp.addMany(ctx.locked.index.entries.items);
    var gone: Gone = .{};
    for (updates) |u| if (u.side == null or u.side.?.mode == .symlink) try gone.paths.put(ctx.arena, u.path, {});
    ctx.state.attributes.leave();
    defer ctx.state.attributes.leave();
    for (updates) |u| {
        const taken = if (u.side != null) try ctx.side(u.path, ctx.stage0(u.path), .{ .stored = rule_files.behind(&ctx.locked.index, ctx.repo.objectDatabase()).changedBy(&gone.node) }) else null;
        // Gone, then or since it was found.
        const s = taken orelse {
            _ = temp.remove(u.path);
            continue;
        };
        // An entry kept without its file has no room beside a file on the
        // disk where a directory of its path was.
        try temp.takeRoom(u.path);
        try temp.add(.{ .path = u.path, .oid = s.oid, .mode = s.mode });
    }
    try ctx.finishStreamed();
    return worktree.writeTree(ctx.gpa, ctx.io, &temp, ctx.repo.objectDatabase());
}

fn collectUntracked(ctx: *Ctx, options: PushOptions, out: *std.ArrayList([]const u8)) Error!void {
    var status = try worktree.status(ctx.gpa, ctx.io, ctx.wt.get(), .{ .index = &ctx.locked.index, .db = ctx.repo.objectDatabase() }, .{
        .rules = ctx.rules,
        // Only the untracked files are looked at.
        .head_tree = null,
        .programs = ctx.grants.programs,
        .untracked = .all,
        .include_ignored = options.untracked == .all,
    });
    defer status.deinit();
    for (status.entries) |e| {
        if (e.unstaged != .untracked and e.unstaged != .ignored) continue;
        const found = (try fs.statAt(ctx.io, ctx.wt.get(), e.path)) orelse continue;
        if (found.kind == .directory) {
            // A directory reported whole: an ignored one, whose files `--all`
            // takes one by one, or one holding a repository of its own.
            if (disk_names.access(ctx.io, ctx.wt.get(), try ctx.arena.print("{s}/.git", .{e.path}))) |_| {
                if (options.refusal) |r| r.set(e.path);
                return error.NestedRepository;
            } else |err| switch (err) {
                error.FileNotFound => {},
                else => |other| return other,
            }
            try walkFiles(ctx, e.path, options.paths, out, 0);
            continue;
        }
        if (try takesUntracked(ctx, e.path)) try out.append(ctx.arena, try ctx.arena.dupe(u8, e.path));
    }
    order.bytes([]const u8, out.items);
}

/// Whether the pathspec names the untracked file at `path`, and lets a walk
/// into every directory above it that holds nothing tracked.
fn takesUntracked(ctx: *Ctx, path: []const u8) Error!bool {
    const paths = ctx.paths.?;
    var at: usize = 0;
    while (std.mem.findScalarPos(u8, path, at, '/')) |slash| : (at = slash + 1) {
        if (ctx.locked.index.hasDirectory(path[0..slash])) continue;
        if (!try paths.entersUntracked(ctx.io, path[0 .. slash + 1])) return false;
    }
    return paths.matches(ctx.io, path);
}

fn walkFiles(ctx: *Ctx, dir_path: []const u8, specs: []const []const u8, out: *std.ArrayList([]const u8), depth: u32) Error!void {
    if (depth > 64) return;
    var dir = try ctx.wt.get().openDir(ctx.io, dir_path, .{ .iterate = true });
    defer dir.close(ctx.io);
    var it: fs.Names = .init(dir, ctx.repo.settings().precompose_unicode);
    while (try it.next(ctx.io)) |item| {
        const path = try ctx.arena.print("{s}/{s}", .{ dir_path, item.name });
        if (item.kind == .directory) {
            try walkFiles(ctx, path, specs, out, depth + 1);
        } else if (try takesUntracked(ctx, path)) {
            try out.append(ctx.arena, path);
        }
    }
}

/// Put the working tree and the index back the way `git stash push` does
/// after it has saved them: `git reset --hard`, or, with paths, those paths
/// back to `HEAD`; then, with `--keep-index`, the index's own content back
/// into both.
fn resetAfterPush(
    ctx: *Ctx,
    head_map: *std.StringHashMapUnmanaged(TreeEntry),
    head_tree: Oid,
    index_tree: Oid,
    untracked: []const []const u8,
    options: PushOptions,
) Error!void {
    const io = ctx.io;
    if (options.paths.len == 0) {
        for (untracked) |path| {
            fs.deleteFile(io, ctx.wt.get(), path) catch |err| switch (err) {
                error.FileNotFound => {},
                else => |e| return e,
            };
            if (std.Io.Dir.path.dirnamePosix(path)) |parent| try removeEmptyDirectories(io, ctx.wt.get(), parent);
        }
        try reset.toTree(ctx.gpa, io, ctx.repo, .{
            .index = &ctx.locked.index,
            .tree = head_tree,
            .mode = .hard,
            .keep_assumed = true,
            .grants = ctx.grants,
        });
    } else {
        try resetPaths(ctx, head_map, untracked);
    }
    if (options.keep_index and !isEmptyTree(ctx.repo.objectFormat(), index_tree)) try restoreIndex(ctx, index_tree, options);
}

/// Only the named paths back to `HEAD`, in the index and the working tree,
/// and the untracked files the stash took gone.
fn resetPaths(ctx: *Ctx, head_map: *std.StringHashMapUnmanaged(TreeEntry), untracked: []const []const u8) Error!void {
    var paths: std.array_hash_map.String(void) = .empty;
    var head_it = head_map.keyIterator();
    while (head_it.next()) |key| if (try ctx.paths.?.matches(ctx.io, key.*)) try paths.put(ctx.arena, key.*, {});
    for (ctx.locked.index.entries.items) |e| if (try ctx.paths.?.matches(ctx.io, e.path)) try paths.put(ctx.arena, try ctx.arena.dupe(u8, e.path), {});
    for (untracked) |path| try paths.put(ctx.arena, path, {});
    var left_out: three_way.LeftOut = try .read(ctx.gpa, ctx.io, ctx.repo);
    defer left_out.deinit();
    var writes: std.ArrayList(worktree.PathWrite) = .empty;
    var skipped: std.ArrayList([]const u8) = .empty;
    for (paths.keys()) |path| {
        const want = mapSide(head_map, path);
        const entry = ctx.stage0(path);
        if (sameSide(entrySide(entry), want)) {
            // Its file is no part of the stash, there or not.
            if (entry) |e| if (worktree.unwatched(e.*)) continue;
            if (sameSide(try ctx.side(path, entry, .compared), want)) continue;
        }
        if (want == null) if (entry) |e| if (e.mode == .gitlink) {
            try takeSubmodule(ctx, path);
            continue;
        };
        // One marked `skip-worktree` keeps its mark, and in a sparse checkout
        // its file stays away.
        if (entry) |e| if (e.skip_worktree) if (want) |w| {
            if (left_out.enabled) {
                if (try three_way.staysOut(ctx.io, ctx.wt.get(), e.*, &left_out)) {
                    try ctx.locked.index.add(.{ .path = path, .oid = w.oid, .mode = w.mode, .skip_worktree = true });
                    continue;
                }
            } else try skipped.append(ctx.arena, path);
        };
        try writes.append(ctx.arena, .{ .path = path, .blob = if (want) |w| .{ .mode = w.mode, .oid = w.oid } else null });
    }
    // As `reset --hard` writes them: what the working tree gives up is in
    // the stash just written.
    _ = try worktree.writePaths(ctx.gpa, ctx.io, ctx.wt.get(), .{ .index = &ctx.locked.index, .db = ctx.repo.objectDatabase(), .writes = writes.items, .force = true }, ctx.checkoutOptions());
    for (skipped.items) |path| ctx.locked.index.find(path).?.skip_worktree = true;
}

/// What was staged back over `HEAD`, in the index and the working tree, as
/// `--keep-index` leaves it: git's `checkout --no-overlay` of the index's
/// tree, which brings a path it changes into a sparse working tree.
fn restoreIndex(ctx: *Ctx, index_tree: Oid, options: PushOptions) Error!void {
    const io = ctx.io;
    const db = ctx.repo.objectDatabase();
    const index = &ctx.locked.index;
    var index_map = try worktree.flatten(ctx.arena, io, db, index_tree);
    var attrs = try ctx.repo.loadAttrs(io);
    defer attrs.deinit();
    try worktree.addTreeAttributes(ctx.arena, io, db, &attrs, &index_map);
    var checkout_options = ctx.checkoutOptions();
    checkout_options.rules.attrs = &attrs;

    // git checks these out in a command of its own, by the attributes as the
    // files just put back have them.
    var paths = try ctx.repo.parsePathspec(ctx.arena, io, options.paths, .{ .index = index });
    defer paths.deinit();
    var keep: std.array_hash_map.String(void) = .empty;
    var it = index_map.keyIterator();
    while (it.next()) |key| if (try paths.matches(ctx.io, key.*)) try keep.put(ctx.arena, key.*, {});
    for (index.entries.items) |e| if (try paths.matches(ctx.io, e.path)) try keep.put(ctx.arena, try ctx.arena.dupe(u8, e.path), {});
    var writes: std.ArrayList(worktree.PathWrite) = .empty;
    for (keep.keys()) |path| {
        const want = mapSide(&index_map, path);
        const entry = ctx.stage0(path);
        if (sameSide(entrySide(entry), want)) continue;
        if (want == null) if (entry) |e| if (e.mode == .gitlink) {
            try takeSubmodule(ctx, path);
            continue;
        };
        try writes.append(ctx.arena, .{ .path = path, .blob = if (want) |w| .{ .mode = w.mode, .oid = w.oid } else null });
    }
    _ = try worktree.writePaths(ctx.gpa, io, ctx.wt.get(), .{ .index = index, .db = db, .writes = writes.items, .force = true }, checkout_options);
}

/// Take a submodule out of the index, and its directory with it unless it
/// holds anything.
fn takeSubmodule(ctx: *Ctx, path: []const u8) Error!void {
    try worktree.removeGitlink(ctx.io, ctx.wt.get(), path, ctx.rules);
    _ = ctx.locked.index.remove(path);
}

fn isEmptyTree(kind: hash.Kind, oid: Oid) bool {
    return oid.eql(kind.emptyTree());
}

fn removeEmptyDirectories(io: Io, wt: Io.Dir, path: []const u8) Io.Cancelable!void {
    var current = path;
    while (current.len != 0) {
        if (!try fs.removeIfEmpty(io, wt, current)) return;
        current = std.Io.Dir.path.dirnamePosix(current) orelse return;
    }
}

/// A stash commit, written as git writes one: unsigned whatever the
/// configuration says, because git never signs them.
/// A stash's commit, written as git's `commit_tree` writes it: unsigned,
/// its `encoding` as `i18n.commitEncoding` says.
fn writeCommit(io: Io, repo: *Repository, tree: Oid, parents: []const Oid, who: object.Signature, text: []const u8) Error!Oid {
    return repo.writeCommit(io, .{
        .tree = tree,
        .parents = parents,
        .author = who,
        .committer = who,
        .message = text,
        .signing = .{ .sign = .never, .programs = null },
    }, .{});
}

/// `git stash apply stash@{n}`: merge the stash onto the working tree and
/// the index as they are.
pub fn apply(io: Io, repo: *Repository, n: usize, options: ApplyOptions) Self.Error!Applied {
    const stash = try get(io, repo, n);
    return applyEntry(io, repo, stash, options);
}

/// `git stash pop stash@{n}`: apply, then drop the stash if nothing
/// conflicted.
pub fn pop(io: Io, repo: *Repository, n: usize, options: ApplyOptions) Self.Error!Applied {
    return durability.toEnd(repo.refStore(), popSteps, .{ io, repo, n, options });
}

fn popSteps(io: Io, repo: *Repository, n: usize, options: ApplyOptions) Self.Error!Applied {
    const stash = try get(io, repo, n);
    var applied = try applyEntry(io, repo, stash, options);
    errdefer applied.deinit();
    if (applied.isClean()) {
        applied.dropped = try dropCommit(io, repo, .{ .commit = stash.commit, .n = n }, .{ .hooks = options.grants.hooks });
    }
    return applied;
}

/// Apply a stash commit, by name rather than by its place in the list.
pub fn applyEntry(io: Io, repo: *Repository, stash: Stash, options: ApplyOptions) Self.Error!Applied {
    return durability.toEnd(repo.refStore(), applyEntrySteps, .{ io, repo, stash, options });
}

fn applyEntrySteps(io: Io, repo: *Repository, stash: Stash, options: ApplyOptions) Self.Error!Applied {
    return bringBack(io, repo, stash, options, .asked);
}

/// Whom a stash is brought back for: the person who asked for it, or an
/// operation at its end, whose autostash it is. git's `--index` resets for
/// that one too, as `stash.index` has it, and `ORIG_HEAD` then no longer
/// says where the merge or the rebase began: relic leaves that as it is.
const BroughtFor = enum { asked, operation };

fn bringBack(io: Io, repo: *Repository, stash: Stash, options: ApplyOptions, brought_for: BroughtFor) Error!Applied {
    const gpa = repo.allocator();
    var result_arena: std.heap.ArenaAllocator = .init(gpa);
    errdefer result_arena.deinit();
    var arena_instance: std.heap.ArenaAllocator = .init(gpa);
    defer arena_instance.deinit();
    const arena = arena_instance.allocator();
    var ctx: Ctx = undefined;
    try ctx.init(arena, io, repo, options.grants);
    defer ctx.deinit();
    const db = repo.objectDatabase();

    if (ctx.unmerged()) return error.UnmergedIndex;
    const current_tree = try worktree.writeTree(gpa, io, &ctx.locked.index, db);

    // `--index`: the stash's staged changes, merged onto the index as it is.
    const use_index = options.index orelse (try repo.configuration().getBool("stash.index", false));
    const restored_index = if (use_index) try stagedTree(gpa, io, db, stash, current_tree) else null;

    var result = try mergeStash(&ctx, stash, current_tree, options);
    defer result.deinit();

    var current_map = try worktree.flatten(arena, io, db, current_tree);

    // Every path the stash changes in the working tree, decided and checked
    // before anything is written.
    var plan = try planApply(&ctx, stash, &result, &current_map);
    try refuseLosses(&ctx, &plan, options.refusal);

    const checkout_options = ctx.checkoutOptions();
    _ = try worktree.writePaths(gpa, io, ctx.wt.get(), .{ .index = &ctx.locked.index, .db = db, .writes = plan.writes.items }, checkout_options);
    // git's `merge_switch_to_result`: the index is `unpack_trees`' result,
    // which remembers no resolutions, and `AUTO_MERGE` names the tree the
    // merge wrote, conflicts and all. A stash whose files are its base's is
    // "Already up to date." to git, which then merges nothing: both stay as
    // they are.
    const resets = restored_index != null and brought_for == .asked;
    var auto_merge: ?Oid = null;
    if (!stash.base_tree.eql(stash.tree)) {
        ctx.locked.index.dropResolveUndo();
        auto_merge = try merge.conflictedTree(gpa, io, db, &result);
    }
    if (!resets) if (auto_merge) |tree| try repo.refStore().root().write(gpa, io, .auto_merge, .{ .oid = tree, .hooks = options.grants.hooks });

    const result_alloc = result_arena.allocator();
    var conflicts: std.ArrayList([]const u8) = .empty;
    var applied_index = false;
    if (!result.isClean()) {
        // The index is the merge's: what reconciled is staged, and every
        // conflict sits at its stages.
        for (result.conflicts) |c| {
            _ = ctx.locked.index.remove(c.path);
            try conflicts.append(result_alloc, try result_alloc.dupe(u8, c.path));
        }
        for (result.index.entries.items) |e| {
            if (e.stage == 0) continue;
            try ctx.locked.index.add(e);
        }
        order.bytes([]const u8, conflicts.items);
    } else if (restored_index) |tree| {
        // `followPatterns` below marks what the patterns leave out, by what is
        // on the disk.
        _ = try worktree.resetIndex(gpa, io, .{ .index = &ctx.locked.index, .db = db, .tree = tree, .patterns = null });
        applied_index = true;
    } else {
        try unstageUnlessNew(&ctx, &current_map);
    }
    // What is not staged as it was stashed is on the disk alone, and stays
    // there; anything else is git's index after a merge or a reset.
    const unstaged = result.isClean() and !applied_index;
    const despite = try followPatterns(&ctx, result_alloc, if (unstaged) &plan.updates else null);

    _ = try worktree.writePaths(gpa, io, ctx.wt.get(), .{ .index = &ctx.locked.index, .db = db, .writes = plan.untracked.items }, checkout_options);
    try ctx.locked.commit(io);
    // The reset ends what was under way and takes its `AUTO_MERGE`, so this
    // merge's is named after it, as git's is. The index is in place by then:
    // a merge is not ended by a stash that does not come back.
    if (resets) {
        try endUnderWay(io, repo, options.who, options.grants.hooks);
        if (auto_merge) |tree| try repo.refStore().root().write(gpa, io, .auto_merge, .{ .oid = tree, .hooks = options.grants.hooks });
    }

    return .{
        .gpa = gpa,
        .arena = result_arena.state,
        .conflicts = conflicts.items,
        .index_restored = applied_index,
        .renames_clean = result.renames_clean,
        .despite_patterns = despite,
    };
}

/// The sparse patterns applied to the index and the working tree a stash was
/// brought back to, but not to the paths of `except`. The paths left despite
/// them, in `out`.
fn followPatterns(ctx: *Ctx, out: Allocator, except: ?*const losses.Updates) Error![]const []const u8 {
    var left_out: three_way.LeftOut = try .read(ctx.gpa, ctx.io, ctx.repo);
    defer left_out.deinit();
    const patterns = if (left_out.patterns) |*p| p else return &.{};
    var left: worktree.Obstructions = .init(ctx.gpa);
    defer left.deinit();
    var options = ctx.checkoutOptions();
    options.obstructions = &left;
    try worktree.followPatterns(ctx.gpa, ctx.io, ctx.wt.get(), .{ .index = &ctx.locked.index, .db = ctx.repo.objectDatabase(), .patterns = patterns, .except = except }, options);
    return three_way.dupePaths(out, left.despite_patterns.items);
}

/// The stash merged onto the tree the index holds, as git's
/// `do_apply_stash` merges it: with the merge's own settings, the attributes
/// of the working tree and `merge.conflictStyle`. A path the merge refuses
/// goes into `refusal`.
fn mergeStash(ctx: *Ctx, stash: Stash, current_tree: Oid, options: ApplyOptions) Error!merge.Result {
    var blocked: merge.Blocked = .{};
    var merged = three_way.inCore(ctx.gpa, ctx.io, ctx.repo, .{ .base = stash.base_tree, .ours = current_tree, .theirs = stash.tree }, .{
        .blob = .{
            .algorithm = .histogram,
            .conflict_style = options.conflict_style orelse try merge.configuredStyle(ctx.repo.configuration()),
            .labels = options.labels orelse .{
                .ours = if (stash.base_tree.eql(current_tree)) "Version stash was based on" else "Updated upstream",
                .base = "Stash base",
                .theirs = "Stashed changes",
            },
        },
        .grants = ctx.grants,
        .blocked = &blocked,
    }) catch |err| {
        if (options.refusal) |r| if (blocked.len != 0) r.set(blocked.path());
        return err;
    };
    defer merged.deinit();
    return merge.fromOrt(ctx.gpa, ctx.io, ctx.repo.objectDatabase(), &merged);
}

/// The index with the stash's staged changes merged onto it, as `--index`
/// restores it: `null` when there is nothing to restore.
fn stagedTree(gpa: Allocator, io: Io, db: *odb_mod.Odb, stash: Stash, current_tree: Oid) Error!?Oid {
    if (stash.base_tree.eql(stash.index_tree) or current_tree.eql(stash.index_tree)) return null;
    if (!try patchApplies(gpa, io, db, stash.base_tree, current_tree, stash.index_tree)) return error.IndexConflict;
    var staged = try merge.trees(gpa, io, db, .{ .base = stash.base_tree, .ours = current_tree, .theirs = stash.index_tree }, .{ .content_merge = true });
    defer staged.deinit();
    if (!staged.isClean()) return error.IndexConflict;
    // unreachable: a clean merge has no conflict to refuse
    const tree = merge.tree(io, db, &staged) catch |err| switch (err) {
        error.MergeConflict => unreachable,
        else => |e| return e,
    };
    return tree;
}

/// What applying a stash does to the working tree, decided before any of it
/// is done.
const Plan = struct {
    /// The merge's paths, in the index too unless one is in conflict.
    writes: std.ArrayList(worktree.PathWrite) = .empty,
    /// The untracked files, written after them.
    untracked: std.ArrayList(worktree.PathWrite) = .empty,
    /// What each path will hold.
    updates: losses.Updates = .empty,

    fn put(plan: *Plan, arena: Allocator, path: []const u8, want: ?merge.Side, in_index: bool) Allocator.Error!void {
        try plan.writes.append(arena, .{ .path = path, .blob = if (want) |w| .{ .mode = w.mode, .oid = w.oid } else null, .index = in_index });
        try plan.updates.put(arena, path, if (want) |w| .{ .mode = w.mode, .oid = w.oid } else null);
    }

    /// Whether the merge takes the file at `path` away.
    fn removes(plan: *const Plan, path: []const u8) bool {
        const want = plan.updates.get(path) orelse return false;
        return want == null;
    }
};

/// Every path `result` changes against `current`, the tree the index holds,
/// and the stash's untracked files.
fn planApply(ctx: *Ctx, stash: Stash, result: *const merge.Result, current: *const std.StringHashMapUnmanaged(TreeEntry)) Error!Plan {
    const arena = ctx.arena;
    var plan: Plan = .{};
    var settled: std.StringHashMapUnmanaged(void) = .empty;
    for (result.conflicts) |c| {
        try settled.put(arena, c.path, {});
        // What git's merge leaves in the working tree for the path: the
        // marked file, the side a modify/delete kept, a file moved aside
        // from a directory, or nothing.
        if (sameSide(mapSide(current, c.path), c.result)) continue;
        try plan.put(arena, c.path, c.result, false);
    }
    for (result.index.entries.items) |e| {
        if (e.stage != 0) continue;
        try settled.put(arena, e.path, {});
        const want: merge.Side = .{ .mode = e.mode, .oid = e.oid };
        if (sameSide(mapSide(current, e.path), want)) continue;
        try plan.put(arena, e.path, want, true);
    }
    var current_it = current.keyIterator();
    while (current_it.next()) |key| {
        if (!settled.contains(key.*)) try plan.put(arena, key.*, null, true);
    }
    const tree = stash.untracked_tree orelse return plan;
    const files = try worktree.flatten(arena, ctx.io, ctx.repo.objectDatabase(), tree);
    const tracked = try worktree.flatten(arena, ctx.io, ctx.repo.objectDatabase(), stash.tree);
    var it = files.iterator();
    while (it.next()) |pair| {
        const path = pair.key_ptr.*;
        const side: merge.Side = .{ .mode = pair.value_ptr.mode, .oid = pair.value_ptr.oid };
        // A file taken out of the index and kept is in both trees, and the
        // merge brings it back. git's stash stops at it, once all is written.
        if (sameSide(mapSide(&tracked, path), side)) continue;
        try plan.untracked.append(arena, .{ .path = path, .blob = .{ .mode = side.mode, .oid = side.oid }, .index = false });
    }
    return plan;
}

/// Refuse a plan that would write over something the stash must not lose --
/// a tracked file with changes of its own, or anything untracked, at a path
/// or standing where a directory above it goes -- or that writes a file no
/// conversion can be made for. The path goes into `refusal`.
fn refuseLosses(ctx: *Ctx, plan: *Plan, refusal: ?*Refusal) Error!void {
    var blocked: merge.Blocked = .{};
    errdefer if (refusal) |r| if (blocked.len != 0) r.set(blocked.path());
    const index = &ctx.locked.index;
    const wt = ctx.wt.get();
    for (plan.updates.keys(), plan.updates.values()) |path, want| {
        const entry = index.find(path) orelse continue;
        // A submodule's checkout is no file to remove.
        if (want != null or entry.mode != .gitlink or !try isDirectory(ctx, path)) continue;
        blocked.set(path);
        return error.LocalChangesWouldBeOverwritten;
    }
    // The untracked files come back only where nothing is once the merge has
    // taken away what it takes.
    for (plan.untracked.items) |write| {
        if (try trackedInTheWay(ctx, plan, write.path)) |path| {
            blocked.set(path);
            return error.UntrackedWouldBeOverwritten;
        }
    }
    for (plan.untracked.items) |write| {
        const slot = try plan.updates.getOrPut(ctx.arena, write.path);
        if (!slot.found_existing) slot.value_ptr.* = .{ .mode = write.blob.?.mode, .oid = write.blob.?.oid };
    }
    try losses.refuse(ctx.gpa, ctx.io, ctx.repo, .{ .index = index, .updates = &plan.updates, .db = ctx.repo.objectDatabase() }, .{
        .rules = ctx.rules,
        .programs = ctx.grants.programs,
        .blocked = &blocked,
    });
    // A `.gitattributes` the stash brings is on the disk by the time the
    // files after it are written.
    var brought: std.StringHashMapUnmanaged(TreeEntry) = .empty;
    for (plan.updates.keys(), plan.updates.values()) |path, want| {
        if (!std.mem.eql(u8, std.Io.Dir.path.basenamePosix(path), ".gitattributes")) continue;
        try brought.put(ctx.arena, path, want orelse continue);
    }
    var attrs = try ctx.repo.loadAttrs(ctx.io);
    defer attrs.deinit();
    try worktree.addTreeAttributes(ctx.arena, ctx.io, ctx.repo.objectDatabase(), &attrs, &brought);
    for ([_][]const worktree.PathWrite{ plan.writes.items, plan.untracked.items }) |writes| for (writes) |write| {
        const blob = write.blob orelse continue;
        if (blob.mode == .gitlink or blob.mode == .symlink) continue;
        try attrs.enter(ctx.io, ctx.rules.from(wt), write.path);
        ctx.conv.verifyToWorktree(write.path, try attrs.lookup(ctx.arena, write.path, .file)) catch |err| {
            blocked.set(write.path);
            return err;
        };
    };
}

/// The tracked file at `path`, or where a directory above it goes, that the
/// merge leaves there, or `null`.
fn trackedInTheWay(ctx: *Ctx, plan: *const Plan, path: []const u8) Error!?[]const u8 {
    var at: usize = 0;
    while (true) {
        const slash = std.mem.findScalarPos(u8, path, at, '/');
        const prefix = if (slash) |s| path[0..s] else path;
        const found = (try fs.statAt(ctx.io, ctx.wt.get(), prefix)) orelse return null;
        if (found.kind != .directory) return if (ctx.stage0(prefix) != null and !plan.removes(prefix)) prefix else null;
        at = (slash orelse return null) + 1;
    }
}

fn isDirectory(ctx: *Ctx, path: []const u8) Error!bool {
    const found = (try fs.statAt(ctx.io, ctx.wt.get(), path)) orelse return false;
    return found.kind == .directory;
}

/// Whether the stash's index changes, as a patch with three lines of context,
/// apply to the index as it is — which is how git restores the index, with
/// `git apply --cached`, and why it refuses changes a three-way merge would
/// take: a patch needs its context lines unchanged as well. A file the
/// patch adds must not be there; one it removes must be exactly what it
/// removes; a binary file must be exactly its old self; and no line a hunk
/// carries, context included, may have changed since.
fn patchApplies(gpa: Allocator, io: Io, db: *odb_mod.Odb, base: Oid, current: Oid, staged: Oid) Error!bool {
    var arena_instance: std.heap.ArenaAllocator = .init(gpa);
    defer arena_instance.deinit();
    const arena = arena_instance.allocator();
    var base_map = try worktree.flatten(arena, io, db, base);
    var current_map = try worktree.flatten(arena, io, db, current);
    var staged_map = try worktree.flatten(arena, io, db, staged);

    var paths: std.array_hash_map.String(void) = .empty;
    inline for (.{ &base_map, &staged_map }) |map| {
        var it = map.keyIterator();
        while (it.next()) |key| try paths.put(arena, key.*, {});
    }
    for (paths.keys()) |path| {
        const b = mapSide(&base_map, path);
        const s = mapSide(&staged_map, path);
        if (sameSide(b, s)) continue;
        const c = mapSide(&current_map, path);
        const old = b orelse {
            if (c != null) return false;
            continue;
        };
        const new = s orelse {
            if (!sameSide(c, old)) return false;
            continue;
        };
        const now = c orelse return false;
        if (old.oid.eql(new.oid) or old.oid.eql(now.oid)) continue;
        const old_blob = try db.read(io, old.oid);
        defer gpa.free(old_blob.bytes);
        const new_blob = try db.read(io, new.oid);
        defer gpa.free(new_blob.bytes);
        const now_blob = try db.read(io, now.oid);
        defer gpa.free(now_blob.bytes);
        if (attributes.isBinaryForDiff(old_blob.bytes) or attributes.isBinaryForDiff(new_blob.bytes) or attributes.isBinaryForDiff(now_blob.bytes)) return false;

        var patch = try parallax.diffLines(arena, old_blob.bytes, new_blob.bytes, .{ .io = io });
        defer patch.deinit();
        var moved = try parallax.diffLines(arena, old_blob.bytes, now_blob.bytes, .{ .io = io });
        defer moved.deinit();
        const old_len = patch.diff.old.len();
        var hunks = patch.diff.hunks(.{});
        while (hunks.next(.{})) |h| {
            const start = h.old_start;
            const end = h.old_start + h.old_len;
            for (moved.diff.changes) |m| {
                if (m.old_len > 0) {
                    if (m.old_start < end and m.old_start + m.old_len > start) return false;
                    continue;
                }
                // An insertion breaks the run of lines the hunk needs when it
                // lands inside it, or before a hunk that starts the file or
                // after one that ends it, which git anchors there.
                const at = m.old_start;
                if (at > start and at < end) return false;
                if (at == start and start == 0) return false;
                if (at == end and end == old_len) return false;
            }
        }
    }
    return true;
}

/// After a clean merge without `--index`, what the merge staged goes back
/// to the index as it was — except a file that is new, which stays added,
/// so it is not lost as untracked. git's `unstage_changes_unless_new`. A
/// path the merge took away, whose name a new file has as a directory, or
/// whose directory a new file's name, stays gone: an index holds one of them.
fn unstageUnlessNew(ctx: *Ctx, before: *std.StringHashMapUnmanaged(TreeEntry)) Error!void {
    var it = before.iterator();
    while (it.next()) |pair| {
        const path = pair.key_ptr.*;
        const was: merge.Side = .{ .mode = pair.value_ptr.mode, .oid = pair.value_ptr.oid };
        const entry = ctx.stage0(path);
        if (sameSide(entrySide(entry), was)) continue;
        if (entry == null and hasNoRoom(&ctx.locked.index, path)) continue;
        try ctx.locked.index.add(.{ .path = path, .oid = was.oid, .mode = was.mode, .stat = .none });
    }
}

/// Whether `index` has a file where a directory above `path` goes, or files
/// below `path`.
fn hasNoRoom(index: *const index_mod.Index, path: []const u8) bool {
    var at: usize = 0;
    while (std.mem.findScalarPos(u8, path, at, '/')) |slash| : (at = slash + 1) {
        if (index.find(path[0..slash]) != null) return true;
    }
    return index.hasDirectory(path);
}

/// What `drop` and `clear` need.
pub const DropOptions = struct {
    /// Told about the removal of `refs/stash` by `reference-transaction`,
    /// when the last stash goes, or `null` for no hook.
    hooks: ?*hooks.Runner,
};

/// `git stash drop stash@{n}`: take the entry out of the list, and move
/// `refs/stash` if the newest one went. The entry after it takes the
/// dropped one's old value, so the log still reads as a chain, which is
/// git's `reflog delete --updateref --rewrite`; like it, that runs no
/// `reference-transaction` hook. The last stash dropped takes `refs/stash`
/// with it, as `clear` does. Returns the commit dropped.
pub fn drop(io: Io, repo: *Repository, n: usize, options: DropOptions) Self.Error!Oid {
    return durability.toEnd(repo.refStore(), dropSteps, .{ io, repo, n, options });
}

fn dropSteps(io: Io, repo: *Repository, n: usize, options: DropOptions) Self.Error!Oid {
    const commit = blk: {
        var l = try list(io, repo);
        defer l.deinit();
        if (n >= l.entries.len) return error.NoSuchStash;
        break :blk l.entries[n].commit;
    };
    // Another process may have dropped it first.
    if (!try dropCommit(io, repo, .{ .commit = commit, .n = n }, options)) return error.NoSuchStash;
    return commit;
}

/// An entry of the list by what it is, and where it stood.
const Listed = struct { commit: Oid, n: usize };

/// Take the entry that is `listed.commit` out of the list, at
/// `listed.n` or wherever stashes pushed and dropped since have moved it;
/// whether it was there.
fn dropCommit(io: Io, repo: *Repository, listed: Listed, options: DropOptions) Error!bool {
    const gpa = repo.allocator();
    while (true) {
        var arena_instance: std.heap.ArenaAllocator = .init(gpa);
        defer arena_instance.deinit();
        const before = try repo.refStore().read(arena_instance.allocator(), io, ref_name);
        const at = try placeOf(io, repo, listed) orelse return false;
        var dropping: Dropping = .{ .commit = listed.commit, .n = at };
        try repo.refStore().expireLog(gpa, io, &dropping, .{ .name = ref_name, .rewrite = true, .update_ref = true });
        // The list moved between the look and the lock: look again.
        if (!dropping.dropped) continue;
        if (dropping.remaining == 0) if (before) |ref| {
            // The list is empty: a cancel waits until nothing names it.
            const protection = io.swapCancelProtection(.blocked);
            defer _ = io.swapCancelProtection(protection);
            deleteRef(io, repo, ref, options) catch |err| switch (err) {
                // A stash pushed since the last one went has moved the ref,
                // and stays with it.
                error.ExpectedValueMismatch => {},
                else => |e| return e,
            };
        };
        return true;
    }
}

/// Where `listed` stands in the list now, the place it had when it is there
/// still; `null` when it is not in the list.
fn placeOf(io: Io, repo: *Repository, listed: Listed) Error!?usize {
    var l = try list(io, repo);
    defer l.deinit();
    if (listed.n < l.entries.len and l.entries[listed.n].commit.eql(listed.commit)) return listed.n;
    for (l.entries, 0..) |entry, at| if (entry.commit.eql(listed.commit)) return at;
    return null;
}

/// Which entry of the list `dropCommit` takes out, and what it learns doing
/// so.
pub const Dropping = struct {
    commit: Oid,
    n: usize,
    dropped: bool = false,
    remaining: usize = 0,

    pub fn keep(d: *Dropping, entry: refs_mod.LogEntry, nth: usize) Io.Cancelable!bool {
        if (nth != d.n or !entry.new.eql(d.commit)) {
            d.remaining += 1;
            return true;
        }
        d.dropped = true;
        return false;
    }
};

/// `git stash clear`: remove `refs/stash` and the list with it.
pub fn clear(io: Io, repo: *Repository, options: DropOptions) Self.Error!void {
    var arena_instance: std.heap.ArenaAllocator = .init(repo.allocator());
    defer arena_instance.deinit();
    if (try repo.refStore().read(arena_instance.allocator(), io, ref_name)) |current| try deleteRef(io, repo, current, options);
}

/// Remove `refs/stash` while it is `current`, and with it its log, which is
/// the list.
fn deleteRef(io: Io, repo: *Repository, current: refs_mod.Ref, options: DropOptions) Error!void {
    var tx = repo.beginRefs(options.hooks);
    defer tx.deinit(io);
    switch (current) {
        .direct => |oid| try tx.delete(ref_name, .{ .matches = oid }),
        .symbolic => try tx.delete(ref_name, .any),
    }
    try tx.commit(io, null);
}

/// Where an operation keeps the stash it made of the work in its way.
pub const Autostash = union(enum) {
    /// A file in the git directory holding the stash's name: a rebase's
    /// `rebase-merge/autostash`.
    file: []const u8,
    /// A root ref: a merge's `MERGE_AUTOSTASH`.
    ref: ref_names.Root,
};

/// Where a merge keeps its autostash: `MERGE_AUTOSTASH`.
pub const merge_autostash: Autostash = .{ .ref = .merge_autostash };

/// How an autostash is made.
pub const AutostashOptions = struct {
    /// As for `push`.
    who: object.Signature,
    /// The filters, as for `push`, and the `reference-transaction` hook, told
    /// of the root ref the name is kept at.
    grants: Grants,
    /// What the stash is called.
    message: []const u8 = autostash_message,
};

/// What git calls the stash of a merge or a rebase.
const autostash_message = "autostash";

/// Put the index's and the working tree's changes aside before an
/// operation that needs them clean, as git's `create_autostash` does: the
/// stash `create` makes, with `AutostashOptions.message`, its name kept at
/// `place`, then the index and the working tree reset to `HEAD`. Untracked
/// files stay where they are. `null`, with nothing done, when nothing
/// differs from `HEAD`. A path marked `skip-worktree` or assume-unchanged is
/// as `push` has it. A ref at `place` must not be there already. Where
/// the reset fails, nothing is left at `place`: the work is still where it
/// was, or, with some of it reset, on the stash list as `autostash`. Where
/// the name cannot be made durable, nothing is reset either: that is an
/// error of the sync's, and `error.InputOutput` in a reftable.
pub fn createAutostash(io: Io, repo: *Repository, place: Autostash, given: AutostashOptions) Self.Error!?Oid {
    return durability.toEnd(repo.refStore(), createAutostashSteps, .{ io, repo, place, given });
}

fn createAutostashSteps(io: Io, repo: *Repository, place: Autostash, given: AutostashOptions) Self.Error!?Oid {
    var held: granted.Granted = try .init(io, repo, given.grants);
    defer held.deinit(io);
    var options = given;
    options.grants = held.grants();
    const made = (try save(io, repo, autostashPush(options), .autostash)) orelse return null;
    // The name is kept before anything is reset, so the work is never only
    // in an object nothing names.
    switch (place) {
        .file => |sub_path| {
            var buf: [hash.max_hex_len + 1]u8 = undefined;
            const hex = made.hex(buf[0..hash.max_hex_len]);
            buf[hex.len] = '\n';
            // A ref in all but name: the stash is durable before it, and it
            // before the reset takes the work away.
            try repo.objectDatabase().syncBatch(io);
            try state_file.writeSynced(io, repo.gitDirectory(), sub_path, buf[0 .. hex.len + 1], repo.refStore().referenceSync());
        },
        .ref => |root| {
            var tx = repo.beginRefs(options.grants.hooks);
            defer tx.deinit(io);
            try tx.change(root.name(), .{ .direct = made }, .must_not_exist, .{ .no_deref = true });
            try tx.commit(io, null);
            // This ref alone names the work the reset takes away. In a file
            // it is synced and its name is not, as git leaves it; in a table
            // the move above has said whether it is.
            const named: fs.SyncError!void = switch (repo.refStore().refFormat()) {
                .files => if (repo.refStore().referenceSync() != .none) fs.syncDirectory(io, repo.gitDirectory(), ".") else {},
                .reftable => if (durability.isOwed(repo.refStore())) error.InputOutput else {},
            };
            named catch |err| {
                giveUpAutostash(io, repo, place, made, options);
                return err;
            };
        },
    }
    resetToHead(io, repo, options) catch |err| {
        giveUpAutostash(io, repo, place, made, options);
        return err;
    };
    return made;
}

fn autostashPush(options: AutostashOptions) PushOptions {
    return .{ .who = options.who, .message = options.message, .grants = .{ .programs = options.grants.programs, .hooks = null, .filters = options.grants.filters } };
}

/// The index and the working tree back to `HEAD`, once an autostash holds
/// what they had.
fn resetToHead(io: Io, repo: *Repository, options: AutostashOptions) Error!void {
    var locked = try repo.lockIndex(io);
    defer locked.deinit(io);
    const head_tree = (try repo.headTree(io)) orelse return error.NoInitialCommit;
    try reset.toTree(repo.allocator(), io, repo, .{ .index = &locked.index, .tree = head_tree, .mode = .hard, .keep_assumed = true, .grants = options.grants });
    try locked.commit(io);
}

/// Leave nothing at `place` after a reset that failed, whose error is the
/// one to report. A stash made now that is the one made before says nothing
/// was reset, and the name is forgotten; otherwise the stash goes on the
/// list first. git, whose reset failing ends it there, does neither, so no
/// hook is told of them. Where that fails too the name stays, so the work always has
/// one.
fn giveUpAutostash(io: Io, repo: *Repository, place: Autostash, made: Oid, options: AutostashOptions) void {
    // The cancel that stopped the reset does not stop this.
    const protection = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(protection);
    const now: ?Oid = save(io, repo, autostashPush(options), .create) catch null;
    const at = c_quote.forMessage(switch (place) {
        .file => |sub_path| sub_path,
        .ref => |root| root.name(),
    });
    if (now == null or !now.?.eql(made)) {
        store(io, repo, made, .{ .who = options.who, .message = options.message, .hooks = null }) catch |err|
            return std.log.scoped(.relic).warn("the changes put aside are not on the stash list, and stay at {f}: {t}", .{ at, err });
    }
    forgetAutostash(io, repo, place, .{ .made = made, .hooks = null }) catch |err|
        return std.log.scoped(.relic).warn("{f} may stay, which names changes that were put aside: {t}", .{ at, err });
    // The directory made for the name, unless it holds anything else.
    switch (place) {
        .file => |sub_path| if (std.Io.Dir.path.dirnamePosix(sub_path)) |parent| fs.removeLeftoverDir(io, repo.gitDirectory(), parent),
        .ref => {},
    }
}

/// The stash whose name `forgetAutostash` removes, and the hooks told.
const Forgotten = struct { made: Oid, hooks: ?*hooks.Runner };

/// Remove the name kept at `place`.
fn forgetAutostash(io: Io, repo: *Repository, place: Autostash, forgotten: Forgotten) Error!void {
    switch (place) {
        .file => |sub_path| try state_file.remove(io, repo.gitDirectory(), sub_path),
        .ref => |root| {
            var tx = repo.beginRefs(forgotten.hooks);
            defer tx.deinit(io);
            try tx.change(root.name(), null, if (forgotten.hooks == null) .any else .{ .matches = forgotten.made }, .{ .no_deref = true });
            try tx.commit(io, null);
        },
    }
}

/// What became of an autostash at the operation's end, which git tells
/// in one of three messages.
pub const Restored = enum {
    /// It applied cleanly and is gone: "Applied autostash."
    applied,
    /// It applied cleanly, and is on the list as `stash@{0}` too: what was
    /// staged is not staged again, and holds a content that no file it
    /// brought back has, nor `HEAD`'s tree. git drops that content.
    applied_and_stored,
    /// Applying it conflicted or was refused, so it is on the list as
    /// `stash@{0}`, with whatever conflicts it left in the index and the
    /// working tree: "Your local changes are stashed, however applying them
    /// resulted in conflicts."
    conflicted,
    /// It went on the list without being applied: "Autostash exists;
    /// creating a new stash entry."
    stored,
};

/// How an autostash is brought back.
pub const RestoreOptions = struct {
    /// Who the line in the list is by, when it goes there.
    who: object.Signature,
    /// `false` puts it on the list without trying it, as git's
    /// `save_autostash` does when an operation is given up and its work
    /// left as it stands.
    apply: bool = true,
    /// Whether what was staged is staged again, as `ApplyOptions.index`.
    index: ?bool = null,
    /// As `ApplyOptions.labels` and `ApplyOptions.conflict_style`.
    labels: ?merge.Labels = null,
    conflict_style: ?merge.ConflictStyle = null,
    /// What the line in the list says, when it goes there.
    message: []const u8 = autostash_message,
    /// The filters it is applied through, as for `push`, and the
    /// `reference-transaction` hook, told of `AUTO_MERGE`, `refs/stash` and
    /// the root ref the name was kept at.
    grants: Grants,
};

/// Bring back the autostash kept at `place`, and forget the place: git's
/// `apply_autostash`. It is applied as `apply` applies a stash, `--index`
/// as `RestoreOptions.index` says; where that conflicts or is refused, or
/// `apply` is off, it goes on the list with its message, and so it does
/// where only its index has a content: `Restored.applied_and_stored`. `null`
/// when there is none.
pub fn restoreAutostash(io: Io, repo: *Repository, place: Autostash, options: RestoreOptions) Self.Error!?Restored {
    return durability.toEnd(repo.refStore(), restoreAutostashSteps, .{ io, repo, place, options });
}

fn restoreAutostashSteps(io: Io, repo: *Repository, place: Autostash, options: RestoreOptions) Self.Error!?Restored {
    const gpa = repo.allocator();
    const commit: Oid = switch (place) {
        .file => |sub_path| blk: {
            const text = (try state_file.read(gpa, io, repo.gitDirectory(), sub_path)) orelse return null;
            defer gpa.free(text);
            // git's `read_oneliner`, which skips an empty file, then
            // `strbuf_trim`.
            const name = std.mem.trim(u8, text, &std.ascii.whitespace);
            if (name.len == 0) return null;
            break :blk Oid.parse(repo.objectFormat(), name) catch return error.NotAStash;
        },
        .ref => |root| (try repo.refStore().root().read(gpa, io, root)) orelse return null,
    };
    const restored = try restoreStash(io, repo, commit, options);
    try forgetAutostash(io, repo, place, .{ .made = commit, .hooks = options.grants.hooks });
    return restored;
}

/// Bring back an autostash already taken from where it was kept, by its
/// name, as `restoreAutostash` does: git's `apply_autostash_oid`.
pub fn restoreStash(io: Io, repo: *Repository, commit: Oid, options: RestoreOptions) Self.Error!Restored {
    return durability.toEnd(repo.refStore(), restoreStashSteps, .{ io, repo, commit, options });
}

fn restoreStashSteps(io: Io, repo: *Repository, commit: Oid, options: RestoreOptions) Self.Error!Restored {
    const restored: Restored = if (options.apply) try applyAutostash(io, repo, commit, options) else .stored;
    if (restored != .applied) try store(io, repo, commit, .{ .who = options.who, .message = options.message, .hooks = options.grants.hooks });
    return restored;
}

/// Apply the autostash, and say whether it may go. A refusal is as much a
/// failure as a conflict: git's `git stash apply` exits non-zero for either,
/// and the stash is kept.
fn applyAutostash(io: Io, repo: *Repository, commit: Oid, options: RestoreOptions) Error!Restored {
    const stash = try inspect(io, repo, commit);
    var applied = bringBack(io, repo, stash, .{
        .who = options.who,
        .index = options.index,
        .labels = options.labels,
        .conflict_style = options.conflict_style,
        .grants = options.grants,
    }, .operation) catch |err| switch (err) {
        error.UnmergedIndex,
        error.IndexConflict,
        error.LocalChangesWouldBeOverwritten,
        error.UntrackedWouldBeOverwritten,
        error.UnsupportedMergeDriver,
        error.UnsupportedAttribute,
        error.InvalidConflictStyle,
        error.InvalidMergeSetting,
        error.UnknownDiffAlgorithm,
        => return .conflicted,
        else => |e| return e,
    };
    defer applied.deinit();
    if (!applied.isClean()) return .conflicted;
    if (applied.index_restored) return .applied;
    return if (try hasOnlyStaged(io, repo, stash)) .applied_and_stored else .applied;
}

/// Whether the index `stash` recorded has a content that neither a file it
/// recorded nor `HEAD`'s tree has. A submodule's commit is no content of
/// this repository.
fn hasOnlyStaged(io: Io, repo: *Repository, stash: Stash) Error!bool {
    if (stash.index_tree.eql(stash.base_tree)) return false;
    const db = repo.objectDatabase();
    var arena_instance: std.heap.ArenaAllocator = .init(repo.allocator());
    defer arena_instance.deinit();
    const arena = arena_instance.allocator();
    var staged = try diff.tree(repo.allocator(), io, db, .{ .old = stash.tree, .new = stash.index_tree }, .{});
    defer staged.deinit();
    var only: Oid.Set = .empty;
    for (staged.items) |change| {
        const entry = change.new orelse continue;
        if (entry.mode != .gitlink) try only.put(arena, entry.oid, {});
    }
    for ([_]?Oid{ stash.tree, try repo.headTree(io) }) |tree| {
        if (only.count() == 0) return false;
        const held = try worktree.flatten(arena, io, db, tree orelse continue);
        var it = held.valueIterator();
        while (it.next()) |entry| _ = only.remove(entry.oid);
    }
    return only.count() != 0;
}
