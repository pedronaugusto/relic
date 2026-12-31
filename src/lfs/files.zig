//! The files Git LFS keeps: `git lfs ls-files`.
//!
//! A file is one of them when its blob is a pointer, whatever the attributes
//! say of its path now, as git-lfs has it. An empty file has no pointer and
//! is never listed.

const ErrorNamespace = @This();
const Self = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const core = @import("relic_core");
const diff = core.diff;
const fs = core.fs.engine;
const hash = core.hash;
const index_mod = core.index;
const object_walk = core.walk.object.walk;
const repo_mod = core.repo;
const rev_walk = core.walk.engine;
const worktree = core.worktree.engine;
const lfs = @import("lfs.zig");
const lfs_settings = @import("settings.zig");
const pointers = @import("pointers.zig");

const Oid = hash.Oid;
const Repository = repo_mod.Repository;

/// Errors from listing the files.
pub const Error = pointers.Error || diff.Error || rev_walk.Error || index_mod.ReadError || worktree.Error ||
    lfs.Store.OpenError || lfs_settings.Settings.LoadRepoError || lfs.Lfs.LoadError;

/// Which files are listed.
pub const Which = union(enum) {
    /// The files `HEAD` and the index hold, a path in both as the index has
    /// it: `git lfs ls-files`.
    checked_out,
    /// The files of one commit, tag or tree: `git lfs ls-files <ref>`.
    tree: Oid,
    /// Those of a commit, and the last version of every file deleted in its
    /// history: `git lfs ls-files --deleted <ref>`.
    with_deleted: Oid,
    /// Every version in a history: `git lfs ls-files --all`, and
    /// `git lfs ls-files <from> <to>` with `from` in `exclude`.
    history: History,

    pub const History = struct {
        /// Where the history is walked from; `null` for `HEAD` and every
        /// ref.
        tips: ?[]const Oid = null,
        /// What these reach is left out.
        exclude: []const Oid = &.{},
    };
};

/// How the files are chosen.
pub const Options = struct {
    /// `--include`: when there are any, only a path one of these names.
    include: []const lfs.FetchPattern = &.{},
    /// `--exclude`: no path one of these names.
    exclude: []const lfs.FetchPattern = &.{},
};

/// One version of a file.
pub const File = struct {
    path: []const u8,
    /// The SHA-256 of the content, in lower-case hexadecimal.
    oid: [64]u8,
    size: u64,
    /// The pointer's blob.
    blob: Oid,
    /// The working tree's file has the size the pointer names, which
    /// git-lfs marks `*`: its content is there, and not its pointer.
    in_working_tree: bool,
    /// The object is in the store, at that size: git-lfs's `downloaded`.
    in_store: bool,
};

/// What `list` found.
pub const Listing = struct {
    pub const Error = ErrorNamespace.Error;

    arena: std.heap.ArenaAllocator,
    /// By path; in a history, by the first commit found that has each, and
    /// each blob once, by one path it is at.
    files: []const File,

    pub fn deinit(l: *Listing) void {
        l.arena.deinit();
        l.* = undefined;
    }
};

/// The files `which` holds that are kept in LFS.
pub fn list(gpa: Allocator, io: Io, repo: *Repository, which: Which, options: Options) Self.Error!Listing {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();
    var settings: lfs_settings.Settings = try .loadRepo(gpa, io, repo);
    defer settings.deinit();
    var loaded = try lfs.Lfs.load(gpa, &settings, .{ .common_dir = .of(repo.commonDirectory()), .shared = repo.sharedPermissions() });
    defer loaded.deinit();

    var c: Collector = .{
        .a = a,
        .io = io,
        .repo = repo,
        .store = &loaded.store,
        .paths = .{ .fetch_include = options.include, .fetch_exclude = options.exclude },
    };
    switch (which) {
        .checked_out => {
            {
                var index = try repo.openIndex(io);
                defer index.deinit();
                for (index.entries.items) |entry| {
                    // Our side of a conflict is HEAD's.
                    if (entry.stage != 0 or (entry.mode != .file and entry.mode != .exec)) continue;
                    try c.add(entry.path, entry.oid);
                }
            }
            if (try repo.headTree(io)) |tree| try c.addTree(gpa, tree);
        },
        .tree => |oid| try c.addTree(gpa, try treeOf(io, repo, oid)),
        .with_deleted => |oid| {
            try c.addTree(gpa, try treeOf(io, repo, oid));
            try c.addDeleted(gpa, oid);
        },
        .history => |history| {
            try c.addHistory(gpa, history);
            return .{ .arena = arena, .files = c.files.items };
        },
    }
    std.mem.sortUnstable(File, c.files.items, {}, byPath);
    return .{ .arena = arena, .files = c.files.items };
}

fn byPath(_: void, x: File, y: File) bool {
    return std.mem.lessThan(u8, x.path, y.path);
}

fn treeOf(io: Io, repo: *Repository, oid: Oid) Error!Oid {
    return (try repo.objectDatabase().peelTo(io, oid, .tree)) orelse error.UnexpectedObjectType;
}

const Collector = struct {
    a: Allocator,
    io: Io,
    repo: *Repository,
    store: *const lfs.Store,
    paths: lfs.Settings,
    files: std.ArrayList(File) = .empty,
    /// The paths looked at: the first version shown of each is the one
    /// listed.
    seen: std.StringHashMapUnmanaged(void) = .empty,

    /// The file at `path`, unless a version of it was shown before.
    fn add(c: *Collector, path: []const u8, blob: Oid) Error!void {
        const gop = try c.seen.getOrPut(c.a, path);
        if (gop.found_existing) return;
        gop.key_ptr.* = try c.a.dupe(u8, path);
        try c.addVersion(gop.key_ptr.*, blob);
    }

    /// `path` outlives the collector.
    fn addVersion(c: *Collector, path: []const u8, blob: Oid) Error!void {
        if (!c.paths.fetchAllowed(path)) return;
        const named = (try pointers.readBlob(c.io, c.repo.objectDatabase(), blob)) orelse return;
        try c.files.append(c.a, .{
            .path = path,
            .oid = named.oid,
            .size = named.size,
            .blob = blob,
            .in_working_tree = try c.inWorkingTree(path, named.size),
            .in_store = try c.store.contains(c.io, &.{ .oid = named.oid, .size = named.size }),
        });
    }

    fn inWorkingTree(c: *Collector, path: []const u8, size: u64) Error!bool {
        const wt = c.repo.workDirectory() orelse return false;
        if (!try worktree.realLeadingPath(c.io, wt, path)) return false;
        const found = (try fs.statAt(c.io, wt, path)) orelse return false;
        return found.kind == .file and found.size == size;
    }

    fn addTree(c: *Collector, gpa: Allocator, tree: Oid) Error!void {
        var all = try diff.tree(gpa, c.io, c.repo.objectDatabase(), .{ .new = tree }, .{});
        defer all.deinit();
        for (all.items) |item| {
            const file = item.new orelse continue;
            if (file.mode == .file or file.mode == .exec) try c.add(file.path, file.oid);
        }
    }

    /// The last version of each file a commit of `tip`'s history deleted.
    fn addDeleted(c: *Collector, gpa: Allocator, tip: Oid) Error!void {
        const db = c.repo.objectDatabase();
        const commit = (try db.peelTo(c.io, tip, .any)) orelse return;
        if ((try db.readHeader(c.io, commit)).type != .commit) return;
        var walk = rev_walk.Walk.init(gpa, db);
        defer walk.deinit();
        try walk.push(commit);
        while (try walk.next(c.io)) |at| {
            // git log shows no diff for a merge, and a root deletes nothing.
            if (at.parents.len != 1) continue;
            var changes = try diff.tree(gpa, c.io, db, .{ .old = try treeOf(c.io, c.repo, at.parents[0]), .new = try treeOf(c.io, c.repo, at.oid) }, .{});
            defer changes.deinit();
            for (changes.items) |change| {
                if (change.status != .deleted) continue;
                const old = change.old orelse continue;
                if (old.mode == .file or old.mode == .exec) try c.add(old.path, old.oid);
            }
        }
    }

    fn addHistory(c: *Collector, gpa: Allocator, history: Which.History) Error!void {
        const tips = history.tips orelse try c.everyTip(gpa);
        // A bitmap answers with no paths.
        var collected = try object_walk.missing(gpa, c.io, c.repo.objectDatabase(), tips, .{ .exclude = history.exclude, .use_bitmaps = false, .whole_edges = true });
        defer collected.deinit();
        for (collected.entries) |entry| {
            if (entry.hint.len == 0) continue;
            if ((try c.repo.objectDatabase().readHeader(c.io, entry.oid)).type != .blob) continue;
            try c.addVersion(try c.a.dupe(u8, entry.hint), entry.oid);
        }
    }

    fn everyTip(c: *Collector, gpa: Allocator) Error![]const Oid {
        var tips: std.ArrayList(Oid) = .empty;
        if (try c.repo.head(c.io)) |head| {
            defer c.repo.allocator().free(head.name);
            try tips.append(c.a, head.oid);
        }
        var refs = try c.repo.refStore().list(gpa, c.io, "refs/");
        defer refs.deinit();
        for (refs.entries) |ref| {
            const resolved = (try c.repo.refStore().resolve(c.a, c.io, ref.name)) orelse continue;
            try tips.append(c.a, resolved.oid);
        }
        return tips.items;
    }
};
