//! git's `mv` (`builtin/mv.c`): files, directories and submodules renamed
//! in the working tree and the index together, a submodule's `.gitmodules`
//! path and `.git` file following it, after every source has been checked
//! the way git checks it.

const Self = @This();
const std = @import("std");
const aegis = @import("aegis");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const repo_mod = @import("../repo/repo.zig");
const index_mod = @import("../index/index.zig");
const sparse_index = @import("../index/sparse_index.zig");
const checkout = @import("../checkout/checkout.zig");
const filter = @import("../checkout/filter.zig");
const program = @import("../process.zig").program;
const fs = @import("../fs/fs.zig");
const patterns = @import("../patterns.zig");
const pathspec_mod = patterns.pathspec;
const sparse = patterns.sparse;
const sparse_checkout = @import("../worktree/sparse_checkout.zig");
const submodule = @import("../submodule/submodule.zig");
const order = @import("../text.zig").order;
const Repository = repo_mod.Repository;
const Index = index_mod.Index;

/// What `move` is asked: `git mv`'s operands and options.
pub const Options = struct {
    /// What moves, as git reads each at the top of the working tree.
    sources: []const []const u8,
    /// Where: the new name of a single source, or a directory the sources
    /// move into.
    destination: []const u8,
    /// `-f`: a file in the way is overwritten.
    force: bool = false,
    /// `-k`: a source git would refuse is passed over, and the rest move. A
    /// directory that cannot be renamed on the disk stays whole, with its
    /// entries, where git 2.56 moves the entries and removes the directory.
    skip_errors: bool = false,
    /// `-n`: report what would move, and move nothing.
    dry_run: bool = false,
    /// `--sparse`: entries outside the sparse-checkout cone may move too.
    sparse: bool = false,
    /// The filter drivers and relic's own LFS a file that comes into the
    /// cone is written through, one whose stat changed is compared through,
    /// and `.gitmodules` is staged through, as `Repository.loadFilters`
    /// gives them. `null` passes every driver over and refuses a required
    /// one.
    filters: ?*const filter.Drivers,
    /// The permission to run the filters' programs.
    programs: ?program.Programs,
};

/// Why git refuses a source: each of `mv`'s "%s, source=%s,
/// destination=%s" messages, and the two it dies with on its own.
pub const Reason = enum {
    /// "bad source": neither on the disk nor in the index.
    bad_source,
    /// "can not move directory into itself".
    into_itself,
    /// "destination already exists" (a directory) or "destination exists".
    destination_exists,
    /// "Cannot overwrite": under `force`, something other than a file.
    cannot_overwrite,
    /// "source directory is empty": no entry under it.
    source_empty,
    /// "not under version control".
    not_tracked,
    /// "conflicted".
    conflicted,
    /// "multiple sources for the same target".
    multiple_sources,
    /// "destination directory does not exist": a destination ending `/`,
    /// or one whose leading directory is not there for a move on the disk.
    destination_directory_missing,
    /// "destination is not a directory": the destination's leading
    /// directory is something else.
    destination_parent_not_directory,
    /// "destination is beyond a symbolic link".
    beyond_symlink,
    /// "destination exists in the index", outside the cone under `sparse`.
    destination_in_index,
    /// "destination '%s' is not a directory": several sources and a
    /// destination that is not one. `source` is empty.
    not_a_directory,
    /// "cannot move both '%s' and its parent directory '%s'": `source` is
    /// the path, `destination` the directory.
    with_parent,
};

/// A source git refuses, and where it was to go.
pub const Refusal = struct { reason: Reason, source: []const u8, destination: []const u8 };

/// One rename: git's "Renaming %s to %s".
pub const Rename = struct { source: []const u8, destination: []const u8 };

/// What `move` did, or refused. Release it with `deinit`.
pub const Outcome = struct {
    pub const Error = Self.Error;

    arena: std.heap.ArenaAllocator,
    /// What moved, or under `dry_run` would, in git's order: each source,
    /// then for a directory each entry under it.
    renamed: []const Rename = &.{},
    /// The refusal that stopped the move before anything changed.
    refusal: ?Refusal = null,
    /// Under `skip_errors`, the sources git's checks passed over. One the
    /// filesystem would not rename is only missing from `renamed`.
    skipped: []const Refusal = &.{},
    /// Paths outside the sparse-checkout cone, which only `sparse` moves:
    /// git's advice to use `--sparse`. Without `skip_errors` nothing moved,
    /// and git exits 1.
    sparse_only: []const []const u8 = &.{},
    /// Files moved out of the cone with local changes, which stay on the
    /// disk: git's advice on moving a dirty path.
    dirty: []const []const u8 = &.{},
    stopped_on_sparse: bool = false,

    /// Whether git would fail: a refusal, or paths outside the cone
    /// without `skip_errors`.
    pub fn refused(o: *const Outcome) bool {
        return o.refusal != null or o.stopped_on_sparse;
    }

    pub fn deinit(o: *Outcome) void {
        o.arena.deinit();
        o.* = undefined;
    }
};

/// Failures of `move`.
pub const Error = repo_mod.Error || Repository.LockIndexError || Repository.WriteIndexError || checkout.Error || pathspec_mod.Error ||
    submodule.Error || sparse_index.Error || sparse.Error || sparse_checkout.Error || fs.StatError || Io.Dir.RenameError ||
    Io.Dir.CreateDirPathError || error{
    /// No source: git's usage message.
    NoSource,
    /// A submodule among the sources while `.gitmodules` has changes not
    /// staged: git's "please stage your changes to .gitmodules".
    GitmodulesNotStaged,
    /// A directory the index holds as an entry that is not a gitlink:
    /// git's "Directory %s is in index and no submodule?".
    DirectoryNotSubmodule,
    /// A directory whose destination is inside it as the filesystem
    /// folds case (`mv dir Dir` under `core.ignoreCase`): git's "renaming
    /// '%s' failed: Invalid argument".
    DirectoryIntoItself,
};

/// What each source is moved as: git's `update_mode`.
const Mode = packed struct {
    working_directory: bool = false,
    index: bool = false,
    sparse: bool = false,
    skip_worktree_dir: bool = false,
    move_via_parent_dir: bool = false,
};

const Gitfile = union(enum) {
    /// The submodule's `.git` is a directory of its own.
    with_git_dir,
    /// The git directory its `.git` file names, absolute.
    path: []const u8,
};

const Item = struct {
    source: []const u8,
    destination: []const u8,
    mode: Mode = .{},
    gitfile: ?Gitfile = null,
    /// The directory among the sources it moves with; its own `source` in
    /// the list.
    dir: ?[]const u8 = null,
    /// Its file has changes, and it leaves the cone.
    dirty: bool = false,
    /// The file as it was when `dirty` was asked, `null` when none was there.
    seen: ?fs.Stat = null,
    /// `putBack` has it under its old name again.
    back: bool = false,
};

/// git's `mv`. One that fails part way puts back what it renamed on the
/// disk, and the index is as it was; a file `force` had it overwrite is
/// gone, one written into the cone stays, and one that left the cone
/// without changes is not on the disk.
pub fn move(gpa: Allocator, io: Io, repo: *Repository, options: Options) Self.Error!Outcome {
    if (options.sources.len == 0) return error.NoSource;
    var outcome: Outcome = .{ .arena = .init(gpa) };
    errdefer outcome.deinit();
    const wt = repo.workDirectory() orelse return error.BareRepository;
    const ignore_case = repo.settings().ignore_case;

    var locked = try repo.lockIndex(io);
    defer locked.deinit(io);
    const settings = try sparse_checkout.settings(io, repo);
    // As git reads the index: a file outside the cone that is on the disk
    // after all is one like any other, and moves with what it holds.
    if (settings.enabled and !try repo.configuration().getBool("sparse.expectfilesoutsideofpatterns", false))
        _ = try sparse_index.clearSkipFromPresent(gpa, io, wt, &locked.index, repo.objectDatabase());
    try sparse_index.expand(gpa, io, &locked.index, repo.objectDatabase(), null);

    var cone_patterns: ?sparse.Patterns = if (settings.enabled)
        try sparse.Patterns.load(gpa, io, repo.gitDirectory(), .{ .case_fold = ignore_case, .cone = settings.cone })
    else
        null;
    defer if (cone_patterns) |*p| p.deinit();

    var mover: Mover = .{
        .gpa = gpa,
        .io = io,
        .repo = repo,
        .wt = .of(wt),
        .index = &locked.index,
        .arena = outcome.arena.allocator(),
        .options = options,
        .cone = .{ .patterns = if (cone_patterns) |*p| p else null },
        .cone_mode = settings.enabled and settings.cone,
        .ignore_case = ignore_case,
        .outcome = &outcome,
    };
    if (try mover.place()) |refusal| {
        outcome.refusal = refusal;
        return outcome;
    }
    if (try mover.check()) |refusal| {
        outcome.refusal = refusal;
        return outcome;
    }
    if (mover.parentAndChild()) |refusal| {
        outcome.refusal = refusal;
        return outcome;
    }
    if (outcome.sparse_only.len != 0 and !options.skip_errors) {
        outcome.stopped_on_sparse = true;
        return outcome;
    }
    if (options.dry_run) {
        var renamed: std.ArrayList(Rename) = .empty;
        for (mover.items.items) |item| try renamed.append(mover.arena, .{ .source = item.source, .destination = item.destination });
        outcome.renamed = try renamed.toOwnedSlice(mover.arena);
        return outcome;
    }
    // Once the index is in place it says where everything went.
    errdefer if (!locked.lock.finished) mover.putBack();
    try mover.apply();
    try locked.commit(io);
    return outcome;
}

/// One `mv`, between its phases: where each source goes, the checks, and
/// the moves.
const Mover = struct {
    gpa: Allocator,
    io: Io,
    repo: *Repository,
    /// The working tree, the caller's.
    wt: aegis.own.Unowned(Io.Dir),
    index: *Index,
    /// The outcome's: every path here lives as long as it.
    arena: Allocator,
    options: Options,
    cone: Cone,
    /// `core.sparseCheckout` with `core.sparseCheckoutCone`.
    cone_mode: bool,
    ignore_case: bool,
    outcome: *Outcome,
    items: std.ArrayList(Item) = .empty,
    /// What the destination is moved as: git's `dst_mode`.
    dst_mode: Mode = .{},
    trimmed: []const []const u8 = &.{},
    sparse_only: std.ArrayList([]const u8) = .empty,
    skipped: std.ArrayList(Refusal) = .empty,
    src_for_dst: std.StringHashMapUnmanaged(void) = .empty,
    moved_dirs: std.ArrayList([]const u8) = .empty,
    dirty: std.ArrayList([]const u8) = .empty,
    /// What was renamed on the disk, in order.
    on_disk: std.ArrayList(Item) = .empty,
    /// The submodules pointed at their new path, one inside a directory that
    /// was renamed among them.
    relinked: std.ArrayList(Item) = .empty,
    /// What comes into the cone, to be written.
    coming: std.ArrayList(checkout.PathWrite) = .empty,

    /// The operands as git's `internal_prefix_pathspec` leaves them, and
    /// where each source goes. Each source loses its trailing slashes; the
    /// destination keeps its own, so that `mv file no-such-dir/` fails,
    /// unless one directory moves to a name that is not one.
    fn place(m: *Mover) Self.Error!?Refusal {
        const arena = m.arena;
        const trimmed = try arena.alloc([]const u8, m.options.sources.len);
        for (m.options.sources, trimmed) |source, *t| {
            t.* = std.mem.trimEnd(u8, source, "/");
            try m.items.append(arena, .{ .source = try pathspec_mod.normalize(arena, t.*), .destination = "" });
        }
        m.trimmed = trimmed;
        const one_dir = m.options.sources.len == 1 and try isDirectory(m.io, m.wt.get(), m.items.items[0].source) and
            !try isDirectory(m.io, m.wt.get(), try pathspec_mod.normalize(arena, m.options.destination));
        const destination = try pathspec_mod.normalize(arena, if (one_dir) std.mem.trimEnd(u8, m.options.destination, "/") else m.options.destination);
        const dst_w_slash = try addSlash(arena, destination);

        if (destination.len == 0) {
            for (m.items.items, trimmed) |*item, t| item.destination = try pathspec_mod.normalize(arena, std.Io.Dir.path.basenamePosix(t));
        } else if (if (try lstat(m.io, m.wt.get(), std.mem.trimEnd(u8, destination, "/"))) |found| found.kind == .directory else false) {
            try m.into(dst_w_slash);
        } else if (!m.cone.includes(dst_w_slash, false) and emptyDirHasSparseContents(m.index, dst_w_slash)) {
            try m.into(dst_w_slash);
            m.dst_mode.skip_worktree_dir = true;
        } else if (m.items.items.len != 1) {
            return .{ .reason = .not_a_directory, .source = "", .destination = destination };
        } else {
            m.items.items[0].destination = destination;
            // A file outside the cone, in cone mode only.
            if (!m.cone.includes(destination, true)) m.dst_mode.sparse = true;
        }
        return null;
    }

    fn into(m: *Mover, dir_slash: []const u8) Allocator.Error!void {
        for (m.items.items, m.trimmed) |*item, t| item.destination = try std.mem.concat(m.arena, u8, &.{ dir_slash, std.Io.Dir.path.basenamePosix(t) });
    }

    /// The checks, as git makes them: a refusal stops everything unless
    /// `skip_errors`, which drops the source instead. A directory's entries
    /// join the list as it is checked.
    fn check(m: *Mover) Self.Error!?Refusal {
        var i: usize = 0;
        while (i < m.items.items.len) {
            switch (try m.checkOne(i)) {
                .keep => {
                    i += 1;
                    continue;
                },
                .drop => {},
                .bad => |reason| {
                    const item = m.items.items[i];
                    const refusal: Refusal = .{ .reason = reason, .source = item.source, .destination = item.destination };
                    if (!m.options.skip_errors) return refusal;
                    try m.skipped.append(m.arena, refusal);
                },
            }
            _ = m.items.orderedRemove(i);
        }
        m.outcome.skipped = m.skipped.items;
        m.outcome.sparse_only = try m.sparse_only.toOwnedSlice(m.arena);
        return null;
    }

    fn checkOne(m: *Mover, i: usize) Self.Error!Verdict {
        const options = m.options;
        const index = m.index;
        const item = &m.items.items[i];
        const src = item.source;
        const dst = item.destination;
        var is_dir = false;
        if (try lstat(m.io, m.wt.get(), src)) |found| {
            if (std.mem.startsWith(u8, dst, src) and (dst.len == src.len or dst[src.len] == '/')) return .{ .bad = .into_itself };
            if (found.kind == .directory and try lstat(m.io, m.wt.get(), dst) != null) return .{ .bad = .destination_exists };
            is_dir = found.kind == .directory;
        } else if (index.find(src)) |entry| {
            if (!entry.skip_worktree) return .{ .bad = .bad_source };
            if (!options.sparse) {
                try m.sparse_only.append(m.arena, src);
                return .keep;
            }
            if (index.find(dst) != null and !options.force) return .{ .bad = .destination_exists };
            if (m.src_for_dst.contains(dst)) return .{ .bad = .multiple_sources };
            // What comes into the cone is written, where something the
            // index does not have may stand, at its path or above it.
            if (m.cone_mode and m.cone.includes(dst, false)) {
                if (!options.force and try lstat(m.io, m.wt.get(), dst) != null) return .{ .bad = .destination_exists };
                if (try checkout.notDirectoryAbove(m.io, m.wt.get(), dst)) |above|
                    return .{ .bad = if (try symlinkLeads(m.io, m.wt.get(), dst[0 .. above.len + 1])) .beyond_symlink else .destination_parent_not_directory };
            }
            item.mode.sparse = true;
            try m.src_for_dst.put(m.arena, dst, {});
            return .keep;
        } else if (!m.cone.includes(try addSlash(m.arena, src), false) and emptyDirHasSparseContents(index, src)) {
            item.mode.skip_worktree_dir = true;
            is_dir = true;
        } else return .{ .bad = .bad_source };

        if (is_dir) return m.checkDirectory(i);

        const entry = anyStage(index, src) orelse return .{ .bad = .not_tracked };
        if (entry.stage != 0) return .{ .bad = .conflicted };
        if (try lstat(m.io, m.wt.get(), dst)) |found| if (!m.ignore_case or !std.ascii.eqlIgnoreCase(src, dst)) {
            if (!options.force) return .{ .bad = .destination_exists };
            // Only files can overwrite each other.
            return if (found.kind == .file or found.kind == .sym_link) .keep else .{ .bad = .cannot_overwrite };
        };
        if (m.src_for_dst.contains(dst)) return .{ .bad = .multiple_sources };
        if (dst[dst.len - 1] == '/') return .{ .bad = .destination_directory_missing };
        if (try symlinkLeads(m.io, m.wt.get(), dst)) return .{ .bad = .beyond_symlink };
        if (try m.leadingRefused(item.mode, dst)) |reason| return .{ .bad = reason };
        if (options.sparse and (m.dst_mode.skip_worktree_dir or m.dst_mode.sparse) and index.find(dst) != null and !options.force)
            return .{ .bad = .destination_in_index };
        // The cone last, so that the advice to use `--sparse` is what a
        // move only it would allow gets.
        var skip_sparse = false;
        if (!options.sparse and !m.cone.includes(src, false)) {
            try m.sparse_only.append(m.arena, src);
            skip_sparse = true;
        }
        if (!options.sparse and !m.cone.includes(dst, false)) {
            try m.sparse_only.append(m.arena, dst);
            skip_sparse = true;
        }
        if (skip_sparse) return .drop;
        try m.src_for_dst.put(m.arena, dst, {});
        return .keep;
    }

    /// A move on the disk needs the destination's leading directory, which
    /// is checked first so that a dry run reports what the rename would
    /// meet, as git 2.56 checks a file's; a directory's is checked too.
    fn leadingRefused(m: *const Mover, mode: Mode, dst: []const u8) fs.StatError!?Reason {
        if (!needsWorktreeRename(mode, m.dst_mode)) return null;
        const slash = std.mem.findScalarLast(u8, dst, '/') orelse return null;
        const found = (try lstat(m.io, m.wt.get(), dst[0..slash])) orelse return .destination_directory_missing;
        return if (found.kind == .directory) null else .destination_parent_not_directory;
    }

    /// What stands against a directory's new name, asked before the
    /// directory is renamed whole.
    fn directoryRefused(m: *const Mover, item: Item) fs.StatError!?Reason {
        if (m.src_for_dst.contains(item.destination)) return .multiple_sources;
        if (try symlinkLeads(m.io, m.wt.get(), item.destination)) return .beyond_symlink;
        return m.leadingRefused(item.mode, item.destination);
    }

    /// A directory: a submodule, or the entries under it, each of which
    /// joins the list to move with it.
    fn checkDirectory(m: *Mover, i: usize) Self.Error!Verdict {
        const src = m.items.items[i].source;
        const dst = m.items.items[i].destination;
        if (m.index.find(src)) |entry| {
            if (entry.mode != .gitlink) return error.DirectoryNotSubmodule;
            if (try m.directoryRefused(m.items.items[i])) |reason| return .{ .bad = reason };
            if (!try submodule.gitmodulesStaged(m.gpa, m.io, m.repo, m.index, .{ .filters = m.options.filters, .programs = m.options.programs })) return error.GitmodulesNotStaged;
            m.items.items[i].gitfile = if (try submodule.gitDirOf(m.arena, m.io, m.repo, src)) |path| .{ .path = path } else .with_git_dir;
            try m.src_for_dst.put(m.arena, dst, {});
            return .keep;
        }
        const range = underDirectory(m.index, try addSlash(m.arena, src));
        if (range.len == 0) return .{ .bad = .source_empty };
        if (try m.directoryRefused(m.items.items[i])) |reason| return .{ .bad = reason };
        try m.moved_dirs.append(m.arena, src);
        try m.src_for_dst.put(m.arena, dst, {});
        m.items.items[i].mode.working_directory = true;
        const dst_slash = try addSlash(m.arena, dst);
        for (range) |entry| {
            // One marked out of the working tree whose file is there all the
            // same goes along with it, as one named by itself does.
            const absent = entry.skip_worktree and try lstat(m.io, m.wt.get(), entry.path) == null;
            try m.items.append(m.arena, .{
                .source = try m.arena.dupe(u8, entry.path),
                .destination = try std.mem.concat(m.arena, u8, &.{ dst_slash, entry.path[src.len + 1 ..] }),
                .mode = .{ .move_via_parent_dir = true, .sparse = absent, .index = !absent },
                .dir = src,
            });
        }
        return .keep;
    }

    /// A path and a directory above it, both named: git dies, `-k` or not.
    fn parentAndChild(m: *const Mover) ?Refusal {
        for (m.items.items) |item| {
            if (item.mode.move_via_parent_dir) continue;
            var above = item.source;
            while (std.mem.findScalarLast(u8, above, '/')) |slash| {
                if (slash == 0) break;
                above = above[0..slash];
                for (m.moved_dirs.items) |dir| if (samePath(dir, above, m.ignore_case)) {
                    return .{ .reason = .with_parent, .source = item.source, .destination = above };
                };
            }
        }
        return null;
    }

    /// The moves: the working tree, `.gitmodules` and a submodule's `.git`
    /// file, then the index, and across the cone under `sparse`.
    fn apply(m: *Mover) Self.Error!void {
        const io = m.io;
        const arena = m.arena;
        const wt = m.wt.get();
        try m.verifyDestinations();
        var rules = try m.repo.worktreeRules(m.options.filters);
        var attrs = try m.repo.loadAttrs(io);
        defer attrs.deinit();
        rules.attrs = &attrs;
        rules.required_filters = try m.repo.requiredFilters(arena);
        var renamed: std.ArrayList(Rename) = .empty;
        var gitmodules_modified = false;
        // The items whose entry takes a new name.
        var joining: std.ArrayList(Item) = .empty;
        // The sources the disk kept. A directory's entries stay with it.
        var stayed: std.StringHashMapUnmanaged(void) = .empty;
        // The directories whose files leave one by one.
        var emptied: std.ArrayList([]const u8) = .empty;
        for (m.items.items) |item| {
            const mode = item.mode;
            if (item.dir) |dir| if (stayed.contains(dir)) continue;
            if (!try m.renameOnDisk(item)) {
                try stayed.put(arena, item.source, {});
                continue;
            }
            try renamed.append(arena, .{ .source = item.source, .destination = item.destination });
            if (item.gitfile) |gitfile| {
                try m.relinked.append(arena, item);
                if (try submodule.moveInGitmodules(m.gpa, io, m.repo, m.index, .{ .old = item.source, .new = item.destination })) gitmodules_modified = true;
                switch (gitfile) {
                    .with_git_dir => {},
                    .path => |git_dir| try submodule.connectGitDir(m.gpa, io, m.repo, item.destination, git_dir),
                }
            }
            if (mode.working_directory or mode.skip_worktree_dir) {
                if (!needsWorktreeRename(mode, m.dst_mode)) try emptied.append(arena, item.source);
                continue;
            }
            try joining.append(arena, try m.leaving(item, rules));
        }
        m.outcome.renamed = try renamed.toOwnedSlice(arena);
        m.outcome.skipped = m.skipped.items;
        try renameEntries(arena, m.index, joining.items);
        for (joining.items) |item| try m.settle(item, rules);
        if (m.coming.items.len != 0) _ = try checkout.writePaths(m.gpa, io, wt, .{
            .index = m.index,
            .db = m.repo.objectDatabase(),
            .writes = m.coming.items,
        }, .{ .rules = rules, .programs = m.options.programs });
        // `stage_updated_gitmodules`, before anything is removed.
        if (gitmodules_modified) _ = try checkout.addAll(m.gpa, io, wt, .{ .index = m.index, .db = m.repo.objectDatabase() }, .{ .rules = rules, .programs = m.options.programs, .prefix = ".gitmodules", .stage_deletions = false });

        // `remove_empty_src_dirs`: a directory everything moved out of goes,
        // but for what no entry has, which git takes with it.
        for (emptied.items) |dir| {
            if (underDirectory(m.index, try addSlash(arena, dir)).len != 0) continue;
            _ = fs.removeEmptyTree(io, wt, dir) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                else => std.log.warn("unable to remove '{s}': {t}", .{ dir, err }),
            };
        }
    }

    /// Refuse a name no index holds before anything takes it on the disk.
    fn verifyDestinations(m: *const Mover) Self.Error!void {
        for (m.items.items) |item| {
            if (item.mode.working_directory or item.mode.skip_worktree_dir) continue;
            try m.index.verifyPath(entryAs(m.index, item));
        }
    }

    /// The rename on the disk `item` asks for, if it asks for one. `false`
    /// when it cannot be made and `skip_errors` passes it over.
    fn renameOnDisk(m: *Mover, item: Item) Self.Error!bool {
        if (!needsWorktreeRename(item.mode, m.dst_mode)) return true;
        // Under `core.ignoreCase` a directory renamed by case alone is
        // moved into the directory itself, which the filesystem refuses.
        if (item.mode.working_directory and m.ignore_case and std.ascii.startsWithIgnoreCase(item.destination, item.source) and
            item.destination.len > item.source.len and item.destination[item.source.len] == '/')
        {
            if (!m.options.skip_errors) return error.DirectoryIntoItself;
            try m.skipped.append(m.arena, .{ .reason = .into_itself, .source = item.source, .destination = item.destination });
            return false;
        }
        m.renameKept(item) catch |err| switch (err) {
            error.Canceled, error.OutOfMemory => |e| return e,
            else => |e| return if (m.options.skip_errors) false else e,
        };
        return true;
    }

    /// Rename `item` on the disk, remembered for `putBack`.
    fn renameKept(m: *Mover, item: Item) (Allocator.Error || Io.Dir.RenameError)!void {
        try m.on_disk.ensureUnusedCapacity(m.arena, 1);
        try fs.rename(m.io, m.wt.get(), item.source, item.destination);
        m.on_disk.appendAssumeCapacity(item);
    }

    /// Put back what was renamed on the disk, the last first, then the
    /// `.gitmodules` path and `.git` file of each submodule that is where it
    /// was. Nothing cancels it, and what will not go back is said and left.
    fn putBack(m: *Mover) void {
        const io = m.io;
        const protection = io.swapCancelProtection(.blocked);
        defer _ = io.swapCancelProtection(protection);
        var left = m.on_disk.items.len;
        while (left > 0) {
            left -= 1;
            const item = &m.on_disk.items[left];
            if (m.renameBack(item.*)) |_| {
                item.back = true;
            } else |err| std.log.warn("unable to move '{s}' back to '{s}': {t}", .{ item.destination, item.source, err });
        }
        for (m.relinked.items) |item| {
            if (!m.whereItWas(item)) continue;
            m.relinkBack(item) catch |err| std.log.warn("unable to connect the submodule '{s}' again: {t}", .{ item.source, err });
        }
    }

    /// Rename `item` back, unless something else took its old name since.
    fn renameBack(m: *const Mover, item: Item) (fs.StatError || Io.Dir.RenameError || Io.Dir.CreateDirPathError)!void {
        const io = m.io;
        const wt = m.wt.get();
        if (try lstat(io, wt, item.source)) |there| {
            // A filesystem that folds case finds the file itself.
            const moved = (try lstat(io, wt, item.destination)) orelse return error.FileNotFound;
            if (!std.meta.eql(moved.stat, there.stat)) return error.PathAlreadyExists;
        }
        if (std.Io.Dir.path.dirnamePosix(item.source)) |parent| try fs.makeDirs(io, wt, parent, m.repo.sharedPermissions());
        try fs.rename(io, wt, item.destination, item.source);
    }

    /// Whether a submodule is at its old path: it was not renamed on the
    /// disk, or it, or the directory it moved with, went back.
    fn whereItWas(m: *const Mover, item: Item) bool {
        for (m.on_disk.items) |renamed| {
            if (std.mem.eql(u8, renamed.source, item.dir orelse item.source)) return renamed.back;
        }
        return true;
    }

    fn relinkBack(m: *const Mover, item: Item) Self.Error!void {
        const io = m.io;
        _ = try submodule.moveInGitmodules(m.gpa, io, m.repo, m.index, .{ .old = item.destination, .new = item.source });
        switch (item.gitfile orelse return) {
            .with_git_dir => {},
            .path => |git_dir| try submodule.connectGitDir(m.gpa, io, m.repo, item.source, git_dir),
        }
    }

    /// `item`, and whether its file holds changes if it is about to leave
    /// the cone.
    fn leaving(m: *const Mover, item: Item, rules: checkout.Rules) Self.Error!Item {
        var out = item;
        if (item.mode.sparse or !(m.dst_mode.skip_worktree_dir or m.dst_mode.sparse)) return out;
        const found = (try lstat(m.io, m.wt.get(), item.source)) orelse return out;
        out.seen = found.stat;
        out.dirty = try m.changed((m.index.find(item.source) orelse unreachable).*, rules);
        return out;
    }

    /// Whether the file at an entry's path holds something other than the
    /// entry says. One a filter cannot be run for counts as changed, as
    /// git's refresh counts it.
    fn changed(m: *const Mover, entry: index_mod.Entry, rules: checkout.Rules) Self.Error!bool {
        return checkout.differsFromIndex(m.gpa, m.io, m.wt.get(), .{
            .index = m.index,
            .entry = entry,
            .db = m.repo.objectDatabase(),
            .programs = m.options.programs,
        }, rules) catch |err| switch (err) {
            error.UnsupportedAttribute, error.FilterFailed, error.FilterCapability, error.FilterReply => true,
            else => |e| return e,
        };
    }

    /// What an entry's new name asks for once it has it: the file's stat,
    /// and under `sparse` in cone mode the move across the cone.
    fn settle(m: *Mover, item: Item, rules: checkout.Rules) Self.Error!void {
        const io = m.io;
        const wt = m.wt.get();
        const index = m.index;
        const src = item.source;
        const dst = item.destination;
        const entry = index.find(dst) orelse unreachable;
        // git's `refresh_cache_entry`: the stat the rename gave the file,
        // when its content is still what the entry says.
        const at_dst = try lstat(io, wt, dst);
        if (at_dst) |found| {
            if (!try m.changed(entry.*, rules)) entry.stat = found.stat;
        }
        if (!m.options.sparse or !m.cone_mode) return;
        if (item.mode.sparse and m.cone.includes(dst, false)) {
            // From outside the cone into it. What was put there since the
            // look stays, as a change to the entry.
            entry.skip_worktree = false;
            if (at_dst == null or m.options.force) try m.coming.append(m.arena, .{ .path = dst, .blob = .{ .mode = entry.mode, .oid = entry.oid } });
        } else if ((m.dst_mode.skip_worktree_dir or m.dst_mode.sparse) and !item.mode.sparse and !m.cone.includes(dst, false)) {
            // From inside the cone out of it: a clean file goes, a dirty
            // one moves and stays, and so does one written since it was
            // looked at.
            const now = try lstat(io, wt, src);
            const as_seen = if (now) |found| if (item.seen) |seen| std.meta.eql(found.stat, seen) else false else true;
            if (!item.dirty and as_seen) {
                entry.skip_worktree = true;
                if (now != null) fs.deleteFile(io, wt, src) catch |err| switch (err) {
                    error.Canceled => return error.Canceled,
                    else => std.log.warn("unable to unlink '{s}': {t}", .{ src, err }),
                };
            } else {
                try m.dirty.append(m.arena, dst);
                m.outcome.dirty = m.dirty.items;
                if (std.Io.Dir.path.dirnamePosix(dst)) |parent| try fs.makeDirs(io, wt, parent, m.repo.sharedPermissions());
                try m.renameKept(item);
            }
        }
    }
};

/// The entry at `item`'s source as it will be at its destination. The
/// checks let no item through without one.
fn entryAs(index: *const Index, item: Item) index_mod.Entry {
    var entry = (index.find(item.source) orelse unreachable).*;
    entry.path = item.destination;
    entry.shared_at = 0;
    return entry;
}

/// The entry of every one of `items` at its new name, whole, as git's
/// `rename_index_entry_at` moves one, in place of what would collide with it
/// there: every stage of the name, the entries under it as a directory, and
/// one for a directory above it. They leave together and join together, one
/// pass over the entries each.
fn renameEntries(arena: Allocator, index: *Index, items: []const Item) Self.Error!void {
    if (items.len == 0) return;
    const joining = try arena.alloc(index_mod.Entry, items.len);
    var gone: std.array_hash_map.String(void) = .empty;
    var under: std.StringHashMapUnmanaged(void) = .empty;
    for (items, joining) |item, *entry| {
        entry.* = entryAs(index, item);
        try gone.put(arena, item.source, {});
        var name = item.destination;
        try gone.put(arena, name, {});
        while (std.Io.Dir.path.dirnamePosix(name)) |parent| : (name = parent) try gone.put(arena, parent, {});
        if (index.hasDirectory(item.destination)) try under.put(arena, item.destination, {});
    }
    if (under.count() != 0) for (index.items()) |entry| {
        var name = entry.path;
        while (std.Io.Dir.path.dirnamePosix(name)) |parent| : (name = parent) {
            if (under.contains(parent)) break;
        } else continue;
        try gone.put(arena, try arena.dupe(u8, entry.path), {});
    };
    const paths = try arena.dupe([]const u8, gone.keys());
    order.bytes([]const u8, paths);
    index.removeMany(paths);
    try index.addMany(joining);
}

const Verdict = union(enum) {
    /// The source stays in the list.
    keep,
    /// It leaves the list without a refusal: the cone's advice covers it.
    drop,
    bad: Reason,
};

/// The sparse-checkout patterns, asked as git's `path_in_sparse_checkout`
/// asks them: everything is in when there are none.
const Cone = struct {
    patterns: ?*const sparse.Patterns,

    /// Whether `path` is in. `cone_only` is git's
    /// `path_in_cone_mode_sparse_checkout`: patterns that are not a cone
    /// leave everything in.
    fn includes(c: Cone, path: []const u8, cone_only: bool) bool {
        const p = c.patterns orelse return true;
        if (path.len == 0 or (cone_only and p.cone == null)) return true;
        // A path ending in a slash is asked about as git asks it: as a
        // file in that directory.
        if (path[path.len - 1] == '/') {
            var buf: [4096]u8 = undefined;
            if (path.len + 1 > buf.len) return true;
            @memcpy(buf[0..path.len], path);
            buf[path.len] = '-';
            return p.includes(buf[0 .. path.len + 1], .file);
        }
        return p.includes(path, .file);
    }
};

/// `path/` unless `path` is empty or already ends in one: git's
/// `add_slash`.
fn addSlash(arena: Allocator, path: []const u8) Allocator.Error![]const u8 {
    if (path.len == 0 or path[path.len - 1] == '/') return path;
    return std.mem.concat(arena, u8, &.{ path, "/" });
}

/// What `stat` says, following a symbolic link: git's `is_directory`.
fn isDirectory(io: Io, wt: Io.Dir, path: []const u8) Io.Cancelable!bool {
    if (path.len == 0) return true;
    const stat = wt.statFile(io, path, .{}) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => return false,
    };
    return stat.kind == .directory;
}

/// git's `needs_worktree_rename`: whether a move renames on the disk, not
/// only in the index or outside the sparse cone.
fn needsWorktreeRename(mode: Mode, dst_mode: Mode) bool {
    return !(mode.index or mode.sparse or mode.skip_worktree_dir) and !(dst_mode.skip_worktree_dir or dst_mode.sparse);
}

/// git's `has_symlink_leading_path`: whether a directory above `path` is a
/// symbolic link on the disk.
fn symlinkLeads(io: Io, wt: Io.Dir, path: []const u8) fs.StatError!bool {
    var at: usize = 0;
    while (std.mem.findScalarPos(u8, path, at, '/')) |slash| : (at = slash + 1) {
        const found = (try lstat(io, wt, path[0..slash])) orelse return false;
        if (found.kind == .sym_link) return true;
    }
    return false;
}

/// What `lstat` says of `path`, or `null` when there is nothing there.
fn lstat(io: Io, wt: Io.Dir, path: []const u8) fs.StatError!?fs.Entry {
    if (path.len == 0) return null;
    return fs.statAt(io, wt, path) catch |err| switch (err) {
        error.NotDir => null,
        else => |e| return e,
    };
}

/// The entries under `dir_slash`, a directory with its slash.
fn underDirectory(index: *const Index, dir_slash: []const u8) []const index_mod.Entry {
    const entries = index.items();
    var first: usize = 0;
    while (first < entries.len and std.mem.order(u8, entries[first].path, dir_slash) == .lt) first += 1;
    var last = first;
    while (last < entries.len and std.mem.startsWith(u8, entries[last].path, dir_slash)) last += 1;
    return entries[first..last];
}

/// git's `empty_dir_has_sparse_contents`: whether the first entry under
/// the directory is outside the working tree.
fn emptyDirHasSparseContents(index: *const Index, dir: []const u8) bool {
    var buf: [4096]u8 = undefined;
    if (dir.len + 1 > buf.len) return false;
    @memcpy(buf[0..dir.len], dir);
    const with_slash = if (dir.len != 0 and dir[dir.len - 1] == '/') dir else blk: {
        buf[dir.len] = '/';
        break :blk buf[0 .. dir.len + 1];
    };
    if (index.find(with_slash) != null) return false;
    const under = underDirectory(index, with_slash);
    return under.len != 0 and under[0].skip_worktree;
}

/// The entry for `path` at its lowest stage: git's `index_file_exists`.
fn anyStage(index: *const Index, path: []const u8) ?*const index_mod.Entry {
    var stage: u3 = 0;
    while (stage < 4) : (stage += 1) if (index.findStage(path, @intCast(stage))) |entry| return entry;
    return null;
}

fn samePath(a: []const u8, b: []const u8, ignore_case: bool) bool {
    return if (ignore_case) std.ascii.eqlIgnoreCase(a, b) else std.mem.eql(u8, a, b);
}

test "the entries a move renames leave and join the index in one pass over it each" {
    const gpa = std.testing.allocator;
    var moved: [2]u64 = undefined;
    for ([_]usize{ 32, 64 }, &moved) |n, *cost| {
        var arena_instance: std.heap.ArenaAllocator = .init(gpa);
        defer arena_instance.deinit();
        const arena = arena_instance.allocator();
        var index: Index = .initEmpty(gpa, .sha1);
        defer index.deinit();
        const entries = try arena.alloc(index_mod.Entry, 2 * n);
        const items = try arena.alloc(Item, n);
        for (0..n) |i| {
            const oid: @import("../hash/hash.zig").Oid = try .parse(.sha1, "e69de29bb2d1d6434b8b29ae775ad8c2e48c5391");
            entries[i] = .{ .path = try arena.print("b/{d:0>3}", .{i}), .oid = oid, .mode = .file };
            entries[n + i] = .{ .path = try arena.print("z/{d:0>3}", .{i}), .oid = oid, .mode = .file };
            items[i] = .{ .source = entries[i].path, .destination = try arena.print("a/{d:0>3}", .{i}) };
        }
        try index.addMany(entries);

        const before = index.entries_moved;
        try renameEntries(arena, &index, items);
        cost.* = index.entries_moved - before;
        try std.testing.expect(index.items().len == 2 * n);
        try std.testing.expectEqualStrings("a/000", index.items()[0].path);
        try std.testing.expectEqualStrings("z/000", index.items()[n].path);
    }
    // Twice the entries, twice the moves.
    try std.testing.expect(moved[1] <= 2 * moved[0]);
}

test "an entry a move renames takes the place of what stands in its way" {
    const gpa = std.testing.allocator;
    var arena_instance: std.heap.ArenaAllocator = .init(gpa);
    defer arena_instance.deinit();
    var index: Index = .initEmpty(gpa, .sha1);
    defer index.deinit();
    const oid: @import("../hash/hash.zig").Oid = try .parse(.sha1, "e69de29bb2d1d6434b8b29ae775ad8c2e48c5391");
    for ([_][]const u8{ "a", "b", "d/x/one", "d/x/two", "e", "k" }) |path| try index.add(.{ .path = path, .oid = oid, .mode = .file });
    try renameEntries(arena_instance.allocator(), &index, &.{
        .{ .source = "a", .destination = "d/x" },
        .{ .source = "b", .destination = "e/f" },
    });
    const left = [_][]const u8{ "d/x", "e/f", "k" };
    try std.testing.expect(index.items().len == left.len);
    for (left, index.items()) |path, entry| try std.testing.expectEqualStrings(path, entry.path);
}
