//! git's `rm` (`builtin/rm.c`): the index entries a pathspec names
//! removed, and unless `cached` their files, a submodule's working tree
//! and its `.gitmodules` section with them, after `check_local_mod` has
//! found no change the removal would lose.

const Self = @This();
const std = @import("std");
const aegis = @import("aegis");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const hash = @import("../hash/hash.zig");
const Oid = hash.Oid;
const object = @import("../object/object.zig");
const index_mod = @import("../index/index.zig");
const repo_mod = @import("../repo/repo.zig");
const checkout = @import("../checkout/checkout.zig");
const Grants = @import("../repo/grants.zig").Grants;
const granted = @import("../repo/granted.zig");
const fs = @import("../fs/fs.zig");
const disk_names = @import("../fs.zig").disk_names;
const sparse_index = @import("../index/sparse_index.zig");
const odb_mod = @import("../odb/odb.zig");
const pathspec_mod = @import("../patterns.zig").pathspec;
const sparse_checkout = @import("../worktree/sparse_checkout.zig");
const Cone = @import("cone.zig").Cone;
const submodule = @import("../submodule/submodule.zig");
const Repository = repo_mod.Repository;
const Index = index_mod.Index;

/// What `remove` is asked: `git rm`'s options.
pub const Options = struct {
    /// The pathspecs, as git reads them at the top of the working tree.
    pathspecs: []const []const u8,
    /// `--cached`: the index entries alone; the files stay.
    cached: bool = false,
    /// `-f`: no check for changes the removal would lose.
    force: bool = false,
    /// `-r`: a pathspec that names a directory takes what is under it.
    recursive: bool = false,
    /// `--ignore-unmatch`: a pathspec that names nothing is no failure.
    ignore_unmatch: bool = false,
    /// `-n`: report what would go, and remove nothing.
    dry_run: bool = false,
    /// `--sparse`: entries outside the sparse-checkout cone may go too.
    sparse: bool = false,
    /// What looks into a submodule for what its removal would lose, always
    /// `for_removal`: no `ignore` and no setting leaves anything out, as git
    /// looks for it. `null` is the removal's own: the programs of `grants`,
    /// and each submodule's configured filters unless `grants` have none.
    /// Options given are the whole answer.
    submodules: ?submodule.StatusProbe.ProbeOptions = null,
    /// The filters a file whose stat changed is compared through, and
    /// `.gitmodules` staged through. With none a required one is refused and
    /// any other passed over. No hook runs here.
    grants: Grants,
};

/// What `remove` did, or refused. Release it with `deinit`.
pub const Outcome = struct {
    pub const Error = Self.Error;

    arena: std.heap.ArenaAllocator,
    /// The paths taken out of the index, in index order: git's `rm '<path>'`
    /// lines. A file past a symbolic link on the disk is not the working
    /// tree's: its path is here and the file stays.
    removed: []const []const u8 = &.{},
    /// Pathspecs that named only entries outside the sparse-checkout cone:
    /// git's advice to use `--sparse`, and its exit status 1. Pathspecs that
    /// only exclude name everything else together, as an empty one here.
    sparse_only: []const []const u8 = &.{},
    /// When `check_local_mod` refused: the files whose staged content is
    /// neither the file's nor `HEAD`'s, those with changes staged, and
    /// those with local changes. Nothing was removed.
    staged_and_local: []const []const u8 = &.{},
    staged: []const []const u8 = &.{},
    local: []const []const u8 = &.{},

    pub fn refused(o: *const Outcome) bool {
        return o.staged_and_local.len + o.staged.len + o.local.len != 0;
    }

    pub fn deinit(o: *Outcome) void {
        o.arena.deinit();
        o.* = undefined;
    }
};

/// Failures of `remove`.
pub const Error = repo_mod.Error || Repository.LockIndexError || Repository.WriteIndexError || checkout.Error || pathspec_mod.Error || pathspec_mod.MatchError ||
    submodule.Error || sparse_index.Error || sparse_checkout.UnmarkPresentError || Cone.LoadError || Io.Dir.DeleteTreeError || Io.Dir.DeleteFileError || error{
    /// No pathspec: git's "No pathspec was given".
    NoPathspec,
    /// A pathspec that names no entry, without `ignore_unmatch`: git's
    /// "pathspec did not match any files".
    PathspecUnmatched,
    /// A pathspec that names a directory, without `recursive`: git's "not
    /// removing recursively without -r".
    NotRecursive,
    /// A submodule among the paths while `.gitmodules` has changes not
    /// staged: git's "please stage your changes to .gitmodules".
    GitmodulesNotStaged,
    /// The first file could not be removed: git stops before anything is
    /// written.
    RemoveFailed,
};

const Picked = struct { path: []const u8, gitlink: bool };

/// git's `rm`. A path in conflict goes without `force`, as in git: the index
/// remembers its three sides, which `git checkout --merge` puts back and no
/// `gc` drops, and what a person wrote in its file goes with it. `cached`
/// leaves the file.
pub fn remove(gpa: Allocator, io: Io, repo: *Repository, options: Options) Self.Error!Outcome {
    if (options.pathspecs.len == 0) return error.NoPathspec;
    var outcome: Outcome = .{ .arena = .init(gpa) };
    errdefer outcome.deinit();
    const arena = outcome.arena.allocator();
    var locked = try repo.lockIndex(io);
    defer locked.deinit(io);
    const index = &locked.index;
    var cone: Cone = try .load(gpa, io, repo);
    defer cone.deinit();
    _ = try sparse_checkout.unmarkPresent(io, repo, index);
    try sparse_index.expand(gpa, io, index, repo.objectDatabase(), null);
    var spec = try repo.parsePathspec(gpa, io, options.pathspecs, .{ .index = index });
    defer spec.deinit();
    const wt: ?Io.Dir = repo.workDirectory();

    // Every entry the pathspec names, once a path.
    const seen = try arena.alloc(pathspec_mod.How, spec.items.len);
    @memset(seen, .none);
    var picked: std.ArrayList(Picked) = .empty;
    // `matches_skip_worktree`: which pathspecs an entry out of the cone
    // answers. One is out by the patterns too, though a file there took its
    // mark away.
    const sparse_seen = try arena.alloc(pathspec_mod.How, spec.items.len);
    @memset(sparse_seen, .none);
    for (index.items(), 0..) |entry, i| {
        if (i > 0 and std.mem.eql(u8, index.items()[i - 1].path, entry.path)) continue;
        if (!options.sparse and (entry.skip_worktree or !cone.includes(entry.path, false))) {
            _ = try spec.howSeen(io, entry.path, .{}, sparse_seen);
            continue;
        }
        if (try spec.howSeen(io, entry.path, .{}, seen) == .none) continue;
        try picked.append(arena, .{ .path = entry.path, .gitlink = entry.mode == .gitlink });
    }
    var sparse_only: std.ArrayList([]const u8) = .empty;
    var seen_any = false;
    for (seen, sparse_seen, 0..) |how, sparse, i| {
        if (how != .none) {
            seen_any = true;
        } else if (options.ignore_unmatch) {
            continue;
        } else if (sparse != .none) {
            // Where each pathspec is an exclusion the last item is the one
            // for everything else, which git gives no text.
            try sparse_only.append(arena, if (i < options.pathspecs.len) options.pathspecs[i] else "");
        } else return error.PathspecUnmatched;
        if (!options.recursive and how == .recursively) return error.NotRecursive;
    }
    outcome.sparse_only = try sparse_only.toOwnedSlice(arena);
    if (!seen_any) return outcome;

    var state = try repo.loadWorktree(io, .{ .filters = options.grants.filters });
    defer state.deinit(io);
    var rules = state.rules();
    // `.gitmodules` is staged whether or not a rule ignores it.
    rules.ignore = null;
    for (picked.items) |p| if (p.gitlink) {
        if (!try submodule.gitmodulesStaged(gpa, io, repo, index, .{ .grants = .{ .programs = options.grants.programs, .hooks = null, .filters = granted.lent(rules.filters) } })) return error.GitmodulesNotStaged;
        break;
    };

    if (wt) |work| {
        if (!options.cached) try absorbIfNeeded(gpa, io, repo, work, picked.items, if (options.submodules) |given| given.open else null);
        if (!options.force) {
            const check: LocalCheck = .{ .gpa = gpa, .arena = arena, .io = io, .repo = repo, .index = index, .work = .of(work), .rules = rules, .options = &options };
            if (try check.run(picked.items, &outcome)) return outcome;
        }
    }

    outcome.removed = try takeOut(arena, index, picked.items);
    if (options.dry_run) return outcome;

    if (!options.cached) if (wt) |work| {
        // `stage_updated_gitmodules`.
        if (try removeFiles(gpa, io, repo, work, index, outcome.removed, picked.items)) {
            var gitmodules = try pathspec_mod.parse(gpa, &.{".gitmodules"});
            defer gitmodules.deinit();
            _ = try checkout.addAll(gpa, io, work, .{ .index = index, .db = repo.objectDatabase() }, .{ .rules = rules, .programs = options.grants.programs, .paths = &gitmodules, .sparse = true, .stage_deletions = false });
        }
    };
    try locked.commit(io);
    return outcome;
}

/// The picked paths out of the index together, every stage of each, in the
/// index's own order, as they were picked, a conflict's stages remembered.
/// The result is theirs, in `arena`.
fn takeOut(arena: Allocator, index: *Index, picked: []const Picked) Allocator.Error![]const []const u8 {
    const paths = try arena.alloc([]const u8, picked.len);
    for (picked, paths) |p, *path| path.* = try arena.dupe(u8, p.path);
    try index.resolveMany(paths);
    return paths;
}

/// The working tree's side of the removal: the file or the submodule at
/// each of `paths`, and a submodule's `.gitmodules` section. Whether
/// `.gitmodules` changed.
fn removeFiles(gpa: Allocator, io: Io, repo: *Repository, work: Io.Dir, index: *const Index, paths: []const []const u8, picked: []const Picked) Self.Error!bool {
    var any_removed = false;
    var gitmodules_changed = false;
    // The directory last found to be the working tree's own: the paths are
    // sorted, so a directory's files cost one look at what is above them.
    var own: []const u8 = "";
    for (paths, picked) |path, p| {
        const parent = std.Io.Dir.path.dirnamePosix(path) orelse "";
        const inside = std.mem.eql(u8, parent, own) or try checkout.realLeadingPath(io, work, path);
        if (inside) own = parent;
        if (p.gitlink) {
            if (inside) try disk_names.deleteTree(io, work, path);
            any_removed = true;
            if (try submodule.removeFromGitmodules(gpa, io, repo, index, path)) gitmodules_changed = true;
            continue;
        }
        if (!inside or try removePath(io, work, path)) {
            any_removed = true;
        } else if (!any_removed) return error.RemoveFailed;
    }
    return gitmodules_changed;
}

/// `submodules_absorb_gitdir_if_needed`: a submodule about to go, and each
/// one inside it, whose `.git` is a directory has it moved into the
/// superproject first. One behind a symbolic link is
/// `error.SymlinkInPath`, as git refuses it.
fn absorbIfNeeded(gpa: Allocator, io: Io, repo: *Repository, work: Io.Dir, picked: []const Picked, open: ?Repository.OpenOptions) Self.Error!void {
    var paths: std.ArrayList([]const u8) = .empty;
    defer paths.deinit(gpa);
    for (picked) |p| {
        if (!p.gitlink) continue;
        var dir = disk_names.openDir(io, work, p.path, .{}) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => continue,
        };
        defer dir.close(io);
        if (try fs.statAt(io, dir, ".git") == null) continue;
        try paths.append(gpa, p.path);
    }
    if (paths.items.len == 0) return;
    _ = try submodule.absorbGitDirs(gpa, io, repo, .{ .paths = paths.items, .open = open });
}

/// `check_local_mod`: what the removal of each picked path would lose. It
/// looks at the path itself, through whatever the disk has above it, and
/// at no other.
const LocalCheck = struct {
    gpa: Allocator,
    /// The outcome's.
    arena: Allocator,
    io: Io,
    repo: *Repository,
    index: *const Index,
    /// The working tree, the caller's.
    work: aegis.own.Unowned(Io.Dir),
    rules: checkout.Rules,
    options: *const Options,

    /// Each path's local change (the file is not what the index holds, or a
    /// submodule has something its commit does not) and staged change (the
    /// index is not `HEAD`), sorted into git's three refusals. Whether any
    /// was found.
    fn run(c: *const LocalCheck, picked: []const Picked, outcome: *Outcome) Self.Error!bool {
        const cached = c.options.cached;
        var scratch: std.heap.ArenaAllocator = .init(c.gpa);
        defer scratch.deinit();
        var head: Head = .{ .arena = scratch.allocator(), .io = c.io, .db = c.repo.objectDatabase(), .root = try c.repo.headTree(c.io) };
        var asked: ?submodule.StatusProbe = null;
        defer if (asked) |*probe| probe.deinit();
        var both: std.ArrayList([]const u8) = .empty;
        var staged_only: std.ArrayList([]const u8) = .empty;
        var local_only: std.ArrayList([]const u8) = .empty;
        for (picked) |p| {
            // A conflicted path goes unasked, but for our side's submodule
            // with something in its directory (`get_ours_cache_pos`).
            const entry = (c.index.find(p.path) orelse c.index.findStage(p.path, 2) orelse continue).*;
            if (entry.stage != 0 and entry.mode != .gitlink) continue;
            // A file already gone from the working tree, or one that is now
            // a directory, is nothing to lose.
            const found = (try fs.statAt(c.io, c.work.get(), p.path)) orelse continue;
            if (found.kind == .directory and entry.mode != .gitlink) continue;
            if (entry.stage != 0 and found.kind == .directory and try isEmptyDirectory(c.io, c.work.get(), p.path)) continue;
            const local = if (entry.mode == .gitlink) try c.submoduleChanged(&asked, entry, found) else try c.fileChanged(entry);
            const in_head = try head.find(p.path);
            const staged = in_head == null or in_head.?.mode != entry.mode or !in_head.?.oid.eql(entry.oid);
            if (local and staged) {
                if (!cached or !entry.intent_to_add) try both.append(c.arena, try c.arena.dupe(u8, p.path));
            } else if (!cached) {
                if (staged) try staged_only.append(c.arena, try c.arena.dupe(u8, p.path));
                if (local) try local_only.append(c.arena, try c.arena.dupe(u8, p.path));
            }
        }
        outcome.staged_and_local = try both.toOwnedSlice(c.arena);
        outcome.staged = try staged_only.toOwnedSlice(c.arena);
        outcome.local = try local_only.toOwnedSlice(c.arena);
        return outcome.refused();
    }

    fn fileChanged(c: *const LocalCheck, entry: index_mod.Entry) Self.Error!bool {
        // An intent to add has no content the index could give back.
        if (entry.intent_to_add) return true;
        // git's `ie_match_stat` takes it as the index has it. An entry out
        // of the sparse checkout is on the disk after all, or it would not
        // be asked, and git's index reader has it as any other then.
        if (entry.assume_valid) return false;
        return checkout.differsFromIndex(c.gpa, c.io, c.work.get(), .{
            .index = c.index,
            .entry = entry,
            .db = c.repo.objectDatabase(),
            .programs = c.options.grants.programs,
        }, c.rules);
    }

    /// `ie_match_stat` and `bad_to_remove_submodule`: another commit checked
    /// out, or anything in the directory a clone would not bring back.
    /// `asked` asks each submodule `for_removal`; made for the first one.
    fn submoduleChanged(c: *const LocalCheck, asked: *?submodule.StatusProbe, entry: index_mod.Entry, found: fs.Entry) Self.Error!bool {
        if (found.kind != .directory) return true;
        if (asked.* == null) {
            var options: submodule.StatusProbe.ProbeOptions = c.options.submodules orelse .{
                .programs = c.options.grants.programs,
                .filters = if (c.options.grants.filters == .none) .none else .configured,
            };
            options.for_removal = true;
            asked.* = try submodule.StatusProbe.init(c.gpa, c.io, c.repo, c.index, options);
        }
        const state = try asked.*.?.probe().inspect(c.io, entry.path, entry.oid);
        return !state.isClean();
    }
};

/// `HEAD`'s tree asked path by path, each directory of it read once, when
/// the first path in it is asked for.
const Head = struct {
    /// Holds what was read.
    arena: Allocator,
    io: Io,
    db: *odb_mod.Odb,
    /// `null` on an unborn branch, which has nothing.
    root: ?Oid,
    entries: std.StringHashMapUnmanaged(checkout.TreeEntry) = .empty,
    read: std.StringHashMapUnmanaged(void) = .empty,

    fn find(h: *Head, path: []const u8) Self.Error!?checkout.TreeEntry {
        try h.readDirectory(std.Io.Dir.path.dirnamePosix(path) orelse "");
        return h.entries.get(path);
    }

    fn readDirectory(h: *Head, dir: []const u8) Self.Error!void {
        if (h.read.contains(dir)) return;
        try h.read.put(h.arena, try h.arena.dupe(u8, dir), {});
        const root = h.root orelse return;
        const oid = if (dir.len == 0) root else blk: {
            const above = (try h.find(dir)) orelse return;
            if (above.mode != .tree) return;
            break :blk above.oid;
        };
        const found = try h.db.read(h.io, oid);
        defer h.db.allocator().free(found.bytes);
        if (found.type != .tree) return;
        const tree: object.Tree = .parse(h.db.objectFormat(), found.bytes);
        var it = tree.iterate();
        while (try it.next()) |entry| {
            const path = if (dir.len == 0) try h.arena.dupe(u8, entry.name) else try h.arena.print("{s}/{s}", .{ dir, entry.name });
            try h.entries.put(h.arena, path, .{ .mode = entry.mode, .oid = entry.oid });
        }
    }
};

/// git's `is_empty_dir`.
fn isEmptyDirectory(io: Io, work: Io.Dir, path: []const u8) Self.Error!bool {
    var dir = try disk_names.openDir(io, work, path, .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    return try it.next(io) == null;
}

/// `remove_path`: the file, then each directory above it left empty.
/// Whether the file went; a cancel is the caller's.
fn removePath(io: Io, work: Io.Dir, path: []const u8) Io.Cancelable!bool {
    fs.deleteFile(io, work, path) catch |err| switch (err) {
        error.FileNotFound => {},
        error.Canceled => return error.Canceled,
        else => return false,
    };
    var dir = std.Io.Dir.path.dirname(path);
    while (dir) |d| : (dir = std.Io.Dir.path.dirname(d)) {
        if (!try fs.removeIfEmpty(io, work, d)) break;
    }
    return true;
}

test "the paths a removal takes leave the index in one pass over its entries" {
    const gpa = std.testing.allocator;
    var moved: [2]u64 = undefined;
    for ([_]usize{ 32, 64 }, &moved) |n, *cost| {
        var arena_instance: std.heap.ArenaAllocator = .init(gpa);
        defer arena_instance.deinit();
        const arena = arena_instance.allocator();
        var index: Index = .initEmpty(gpa, .sha1);
        defer index.deinit();
        const oid = try Oid.parse(.sha1, "e69de29bb2d1d6434b8b29ae775ad8c2e48c5391");
        const entries = try arena.alloc(index_mod.Entry, 2 * n);
        for (0..n) |i| {
            entries[i] = .{ .path = try arena.print("a/{d:0>3}", .{i}), .oid = oid, .mode = .file };
            entries[n + i] = .{ .path = try arena.print("z/{d:0>3}", .{i}), .oid = oid, .mode = .file };
        }
        try index.addMany(entries);
        const picked = try arena.alloc(Picked, n);
        for (index.items()[0..n], picked) |entry, *p| p.* = .{ .path = entry.path, .gitlink = false };

        const before = index.entries_moved;
        const taken = try takeOut(arena, &index, picked);
        cost.* = index.entries_moved - before;
        try std.testing.expect(taken.len == n and index.items().len == n);
        try std.testing.expectEqualStrings("a/000", taken[0]);
        try std.testing.expectEqualStrings("z/000", index.items()[0].path);
    }
    // Twice the paths, twice the moves.
    try std.testing.expect(moved[1] <= 2 * moved[0]);
}
