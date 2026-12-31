//! Whether what Git LFS keeps is whole: `git lfs fsck`.
//!
//! Two things are looked at. The objects: each one a pointer names is in the
//! store and is the content its name says. The pointers: each file a
//! commit's own attributes give to LFS is a pointer there, written as
//! git-lfs writes one. As for git-lfs, only the `.gitattributes` of the
//! commit count, and a path `lfs.fetchexclude` names is not looked for in
//! the store.
//!
//! Nothing is changed unless `Options.move_corrupt` asks for it, where
//! git-lfs moves a corrupt object aside unless told `--dry-run`.

const ErrorNamespace = @This();
const Self = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const core = @import("relic_core");
const attributes = core.patterns.attributes;
const diff = core.diff;
const fs = core.fs.engine;
const hash = core.hash;
const index_mod = core.index;
const repo_mod = core.repo;
const worktree = core.worktree.engine;
const lfs = @import("lfs.zig");
const lfs_input = @import("input.zig");
const lfs_settings = @import("settings.zig");
const pointers = @import("pointers.zig");

const Oid = hash.Oid;
const Repository = repo_mod.Repository;

/// Errors from the check itself. What it finds wrong is in the `Report`.
pub const Error = pointers.Error || diff.Error || index_mod.ReadError || worktree.Error || error{NameTooLong} ||
    Io.Dir.CreateDirPathError || Io.Dir.RenameError || lfs_settings.Settings.LoadRepoError || lfs.Lfs.LoadError;

/// What is checked, and what is done about it.
pub const Options = struct {
    /// The commits whose files are checked; `null` for `HEAD`, and the
    /// objects of the index with it. For a range, those a walk gives.
    commits: ?[]const Oid = null,
    /// `--objects`.
    objects: bool = true,
    /// `--pointers`.
    pointers: bool = true,
    /// Move an object that is not what its name says to `bad` in the store,
    /// so that the next fetch brings it anew.
    move_corrupt: bool = false,
};

/// An object of the store that something is wrong with.
pub const Object = struct {
    /// The SHA-256 a pointer names, in lower-case hexadecimal.
    oid: [64]u8,
    /// The size the pointer says.
    size: u64,
    /// A path the pointer is at.
    path: []const u8,
};

/// A file of a commit that something is wrong with.
pub const File = struct {
    commit: Oid,
    path: []const u8,
    blob: Oid,
};

/// Why an object could not be read.
pub const Unreadable = lfs.Store.OpenError || Io.File.Reader.Error;

/// One thing wrong.
pub const Problem = union(enum) {
    /// The store has no such object.
    missing: Object,
    /// The object is there and could not be read.
    unreadable: struct {
        object: Object,
        reason: Unreadable,
    },
    /// The object is not the content its name says.
    corrupt: struct {
        object: Object,
        /// It was moved to `bad` (`Options.move_corrupt`).
        moved: bool,
    },
    /// The object is right and the pointer says another size, so a checkout
    /// does not take it. git-lfs says nothing of one.
    wrong_size: struct {
        object: Object,
        stored: u64,
    },
    /// The attributes give the file to LFS, and it is no pointer: git-lfs's
    /// `unexpectedGitObject`.
    not_a_pointer: File,
    /// The pointer is not written as git-lfs writes it: git-lfs's
    /// `nonCanonicalPointer`. Each blob once.
    not_canonical: File,
};

/// What the check found.
pub const Report = struct {
    pub const Error = ErrorNamespace.Error;

    arena: std.heap.ArenaAllocator,
    /// The objects' first, then the files', each by path.
    problems: []const Problem,
    /// How many objects were looked for in the store.
    objects: usize,

    pub fn deinit(r: *Report) void {
        r.arena.deinit();
        r.* = undefined;
    }

    /// Whether nothing is wrong.
    pub fn ok(r: *const Report) bool {
        return r.problems.len == 0;
    }
};

/// Check what LFS keeps for `options.commits`.
pub fn check(gpa: Allocator, io: Io, repo: *Repository, options: Options) Self.Error!Report {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();
    var checked: Checked = .{ .a = a, .gpa = gpa, .io = io, .repo = repo, .options = &options };

    var settings: lfs_settings.Settings = try .loadRepo(gpa, io, repo);
    defer settings.deinit();
    var loaded = try lfs.Lfs.load(gpa, &settings, .{ .common_dir = .of(repo.commonDirectory()), .shared = repo.sharedPermissions() });
    defer loaded.deinit();
    checked.paths = .{ .fetch_exclude = loaded.settings.fetch_exclude };

    if (options.commits) |commits| {
        for (commits) |commit| try checked.addCommit(commit);
    } else {
        if (options.objects) {
            var index = try repo.openIndex(io);
            defer index.deinit();
            for (index.entries.items) |entry| {
                if (entry.stage == 0 and (entry.mode == .file or entry.mode == .exec)) try checked.addObject(entry.path, entry.oid);
            }
        }
        if (try repo.head(io)) |head| {
            defer repo.allocator().free(head.name);
            try checked.addCommit(head.oid);
        }
    }

    std.mem.sortUnstable(Object, checked.objects.items, {}, byPath);
    for (checked.objects.items) |object| {
        if (try inStore(io, &loaded.store, object, options.move_corrupt)) |problem| try checked.problems.append(a, problem);
    }
    try checked.problems.appendSlice(a, checked.files.items);
    return .{ .arena = arena, .problems = checked.problems.items, .objects = checked.objects.items.len };
}

fn byPath(_: void, x: Object, y: Object) bool {
    return switch (std.mem.order(u8, x.path, y.path)) {
        .lt => true,
        .gt => false,
        .eq => std.mem.lessThan(u8, &x.oid, &y.oid),
    };
}

const Checked = struct {
    a: Allocator,
    gpa: Allocator,
    io: Io,
    repo: *Repository,
    options: *const Options,
    paths: lfs.Settings = .{},
    /// Each object once, under the first path it was found at.
    objects: std.ArrayList(Object) = .empty,
    named: std.StringHashMapUnmanaged(void) = .empty,
    files: std.ArrayList(Problem) = .empty,
    problems: std.ArrayList(Problem) = .empty,
    /// The blobs whose pointer is not canonical, each reported once.
    reported: Oid.Set = .empty,

    fn addObject(c: *Checked, path: []const u8, blob: Oid) Error!void {
        if (!c.paths.fetchAllowed(path)) return;
        const named = (try pointers.readBlob(c.io, c.repo.objectDatabase(), blob)) orelse return;
        const gop = try c.named.getOrPut(c.a, &named.oid);
        if (gop.found_existing) return;
        gop.key_ptr.* = try c.a.dupe(u8, &named.oid);
        try c.objects.append(c.a, .{ .oid = named.oid, .size = named.size, .path = try c.a.dupe(u8, path) });
    }

    fn addCommit(c: *Checked, commit: Oid) Error!void {
        const db = c.repo.objectDatabase();
        const tree = (try db.peelTo(c.io, commit, .tree)) orelse return error.UnexpectedObjectType;
        var all = try diff.tree(c.gpa, c.io, db, .{ .new = tree }, .{});
        defer all.deinit();
        if (c.options.objects) for (all.items) |item| {
            const file = item.new orelse continue;
            if (file.mode == .file or file.mode == .exec) try c.addObject(file.path, file.oid);
        };
        if (c.options.pointers) try c.checkPointers(commit, all.items);
    }

    fn checkPointers(c: *Checked, commit: Oid, items: []const diff.Change) Error!void {
        const db = c.repo.objectDatabase();
        var scratch_state: std.heap.ArenaAllocator = .init(c.gpa);
        defer scratch_state.deinit();
        const scratch = scratch_state.allocator();
        var lookups: std.heap.ArenaAllocator = .init(c.gpa);
        defer lookups.deinit();

        var own: std.StringHashMapUnmanaged(worktree.TreeEntry) = .empty;
        for (items) |item| {
            const file = item.new orelse continue;
            if (!std.mem.eql(u8, std.Io.Dir.path.basenamePosix(file.path), ".gitattributes")) continue;
            try own.put(scratch, file.path, .{ .mode = file.mode, .oid = file.oid });
        }
        var attrs: attributes.Attrs = try .init(c.gpa, .{ .case_fold = false });
        defer attrs.deinit();
        try worktree.addTreeAttributes(scratch, c.io, db, &attrs, &own);

        for (items) |item| {
            const file = item.new orelse continue;
            if (file.mode != .file and file.mode != .exec) continue;
            _ = lookups.reset(.retain_capacity);
            const found = try attrs.lookup(lookups.allocator(), file.path, .file);
            if (!std.mem.eql(u8, found.value("filter") orelse continue, "lfs")) continue;
            const header = try db.readHeader(c.io, file.oid);
            // An empty file is its own pointer.
            if (header.size == 0) continue;
            const canonical: ?bool = if (header.size >= lfs.pointer_size_cutoff) null else blk: {
                const read = try db.read(c.io, file.oid);
                defer db.allocator().free(read.bytes);
                const pointer = lfs.Pointer.recognize(read.bytes) orelse break :blk null;
                var buf: [lfs.Pointer.max_encoded_len]u8 = undefined;
                var w: Io.Writer = .fixed(&buf);
                pointer.encode(&w) catch break :blk false;
                break :blk std.mem.eql(u8, w.buffered(), read.bytes);
            };
            if (canonical orelse false) continue;
            if (canonical != null and (try c.reported.getOrPut(c.a, file.oid)).found_existing) continue;
            const wrong: File = .{ .commit = commit, .path = try c.a.dupe(u8, file.path), .blob = file.oid };
            try c.files.append(c.a, if (canonical == null) .{ .not_a_pointer = wrong } else .{ .not_canonical = wrong });
        }
    }
};

/// What is wrong with the store's copy of `object`, if anything is.
fn inStore(io: Io, store: *const lfs.Store, object: Object, move_corrupt: bool) Error!?Problem {
    var path_buf: [lfs.Store.max_path]u8 = undefined;
    const path = try store.objectPath(&path_buf, &object.oid);
    const base = store.base.get();
    const actual = actual: {
        const file = base.openFile(io, path, .{}) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => return .{ .missing = object },
            error.Canceled => |e| return e,
            else => |e| return .{ .unreadable = .{ .object = object, .reason = e } },
        };
        defer file.close(io);
        var buf: [64 * 1024]u8 = undefined;
        var reader = lfs_input.stream(io, file, &buf);
        break :actual lfs.hashOnly(&reader.interface) catch |err| switch (err) {
            error.ReadFailed => switch (reader.err.?) {
                error.Canceled => |e| return e,
                else => |e| return .{ .unreadable = .{ .object = object, .reason = e } },
            },
        };
    };
    if (std.mem.eql(u8, &actual.oid, &object.oid)) {
        if (actual.size == object.size) return null;
        return .{ .wrong_size = .{ .object = object, .stored = actual.size } };
    }
    if (move_corrupt) {
        var dir_buf: [lfs.Store.max_path]u8 = undefined;
        const dir = std.mem.print(&dir_buf, "{s}/bad", .{store.root}) catch return error.NameTooLong;
        try store.makeDirs(io, dir);
        var bad_buf: [lfs.Store.max_path]u8 = undefined;
        const bad = std.mem.print(&bad_buf, "{s}/{s}", .{ dir, &object.oid }) catch return error.NameTooLong;
        try fs.rename(io, base, path, bad);
    }
    return .{ .corrupt = .{ .object = object, .moved = move_corrupt } };
}
