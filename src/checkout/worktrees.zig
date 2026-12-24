//! Linked worktrees: the administrative directory git keeps and the `.git`
//! file it puts in the destination.
//!
//! What is on the disk, measured against git rather than read from a
//! document: `<common>/worktrees/<id>/` holding `HEAD`, `gitdir`,
//! `commondir`, `index` and `logs/HEAD`, and a `.git` *file* in
//! the destination whose only line is `gitdir: <absolute path>`. With
//! `worktree.useRelativePaths` both paths are relative: the
//! `gitdir` file's to the administrative directory, the `.git` file's to
//! the working tree; both are read either way. In a
//! repository whose refs are a reftable stack, `HEAD` is in
//! a stack of the worktree's own under `reftable/`, and the `HEAD` file is
//! the placeholder git leaves there.

const date = @import("../text.zig").date;
const ErrorNamespace = @This();
const Self = @This();

const std = @import("std");
const expect = @import("shakedown").expect;
const aegis = @import("aegis");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const hash = @import("../hash/hash.zig");
const fs = @import("../fs/fs.zig");
const input = @import("input.zig");
const gitfile = @import("../discover.zig").gitfile;
const gitlink = @import("../discover.zig").gitlink;
const format = @import("../discover.zig").format;
const Index = @import("../index/index.zig").Index;
const safe_path = @import("../names.zig").path;
const ref_names = @import("../names.zig").ref;
const refs_mod = @import("../refs/refs.zig");

const Oid = hash.Oid;

/// Errors from managing linked worktrees.
pub const Error = error{
    /// A worktree of that name is already registered.
    WorktreeExists,
    /// No worktree of that name is registered.
    WorktreeNotFound,
    /// The worktree has a `locked` file beside it, so it is not pruned or
    /// removed. `lockReason` says why, when a reason was given.
    WorktreeLocked,
    /// The working tree holds a submodule's, or `<common>/worktrees/<id>/`
    /// the `modules` its submodules' repositories are in: git's "working
    /// trees containing submodules cannot be moved or removed".
    WorktreeHasSubmodules,
    /// The destination is not empty, and `add` will not write into a
    /// directory that already holds something.
    DestinationNotEmpty,
    /// A name that cannot be a directory under `worktrees/`, or a path to
    /// write into one of its files that holds a newline.
    InvalidWorktreeName,
    /// `AddOptions.branch` is no name git's `check-ref-format` takes.
    InvalidBranchName,
    /// The administrative directory is there but does not hold what a
    /// worktree needs, or the working tree it names has a `.git` that does
    /// not point back at it: git's "validation failed", which `remove` and
    /// `move` stop at rather than touch a directory that is not this
    /// worktree's.
    CorruptWorktree,
} || Allocator.Error || Io.Dir.OpenError || aegis.own.ReadFileError ||
    Io.Dir.CreateDirError || Io.Dir.CreateDirPathError || Io.Dir.DeleteFileError ||
    Io.Dir.DeleteTreeError || Io.Dir.RenameError || Io.Dir.WriteFileError ||
    Io.File.OpenError || Io.Writer.Error || Io.File.SyncError ||
    Io.Dir.Iterator.Error || Io.Dir.RealPathError || refs_mod.ReadError ||
    refs_mod.TransactionError || refs_mod.CreateError || fs.AtomicWriteError;

/// One registered worktree.
pub const Entry = struct {
    /// The directory name under `worktrees/`. Owned by the listing.
    name: []const u8,
    /// The absolute path of the working tree, from the admin directory's
    /// `gitdir` file with the trailing `/.git` removed, a relative one taken
    /// from the admin directory. Owned by the listing.
    path: []const u8,
    /// What its `HEAD` holds: a branch name, or `null` when detached.
    /// Owned by the listing.
    branch: ?[]const u8,
    /// The object its `HEAD` resolves to, when it is detached or the branch
    /// exists.
    head: ?Oid,
    /// Whether a `locked` file sits beside it.
    locked: bool,
    /// The text of that file, when it has any. Owned by the listing.
    lock_reason: ?[]const u8,
    /// Whether the working tree the `gitdir` file names is gone, or not to
    /// be reached from here, which is what makes it prunable, as git says.
    prunable: bool,
};

/// Every registered worktree.
pub const Listing = struct {
    pub const Error = ErrorNamespace.Error;

    gpa: Allocator,
    arena: std.heap.ArenaAllocator.State,
    entries: []Entry,

    /// Release the listing.
    pub fn deinit(l: *Listing) void {
        var arena = l.arena.promote(l.gpa);
        arena.deinit();
        l.* = undefined;
    }

    /// The entry named `name`, or `null`.
    pub fn find(l: *const Listing, name: []const u8) ?Entry {
        for (l.entries) |entry| {
            if (std.mem.eql(u8, entry.name, name)) return entry;
        }
        return null;
    }

    /// The entry whose working tree is at `path`, or `null`.
    pub fn findPath(l: *const Listing, path: []const u8) ?Entry {
        for (l.entries) |entry| {
            if (std.mem.eql(u8, entry.path, path)) return entry;
        }
        return null;
    }
};

/// Every worktree registered under the repository's `worktrees/`, each
/// one's `HEAD` read through `refs`, the repository's ref store, as
/// `worktrees/<name>/HEAD`.
///
/// The main working tree is not one of these: it has no administrative
/// directory, and a caller that wants it in a list adds it. One whose
/// `gitdir` file cannot be read is left out, as in git's list: where its
/// working tree is, nothing says.
pub fn list(gpa: Allocator, io: Io, refs: *const refs_mod.Store) Self.Error!Listing {
    const common_dir = refs.commonDir();
    var arena_instance: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena_instance.deinit();
    const arena = arena_instance.allocator();

    var entries: std.ArrayList(Entry) = .empty;

    const worktrees_dir = common_dir.openDir(io, "worktrees", .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return .{
            .gpa = gpa,
            .arena = arena_instance.state,
            .entries = &.{},
        },
        else => |e| return e,
    };
    defer worktrees_dir.close(io);

    // ids as git's `readdir` gives them: composed under
    // `core.precomposeUnicode` on macOS
    var it: fs.Names = .init(worktrees_dir, refs.precomposeUnicode());
    while (try it.next(io)) |dir_entry| {
        if (dir_entry.kind != .directory) continue;
        // What this process has run out of says nothing of the worktree,
        // which is not left out for it: its branch is checked out.
        const admin = worktrees_dir.openDir(io, dir_entry.name, .{ .iterate = true }) catch |err| switch (err) {
            error.Canceled, error.SystemResources, error.ProcessFdQuotaExceeded, error.SystemFdQuotaExceeded => |e| return e,
            else => continue,
        };
        defer admin.close(io);

        const named = (namedTree(arena, io, admin) catch |err| switch (err) {
            error.Canceled, error.OutOfMemory, error.SystemResources, error.ProcessFdQuotaExceeded, error.SystemFdQuotaExceeded => |e| return e,
            else => continue,
        }) orelse continue;

        // A worktree whose `.git` file is gone is one git prunes: the
        // directory it pointed at has been deleted by hand. One that cannot
        // be asked for, under a directory this process may not search, is
        // the same to git, and still holds its branch.
        const prunable = if (std.Io.Dir.accessAbsolute(io, named.gitfile, .{})) |_| false else |err| switch (err) {
            error.Canceled, error.SystemResources => |e| return e,
            else => true,
        };

        // A reason longer than anyone reads is left out; the lock holds.
        const lock_text: ?[]const u8 = fs.readFileAlloc(arena, io, admin, "locked", max_lock_reason) catch |err| switch (err) {
            error.StreamTooLong => "",
            else => |e| return e,
        };
        var branch: ?[]const u8 = null;
        var head: ?Oid = null;
        const head_name = try arena.print("worktrees/{s}/HEAD", .{dir_entry.name});
        const value = refs.read(arena, io, head_name) catch |err| switch (err) {
            // A `HEAD` that is no ref, or a directory whose name no ref can
            // carry: a worktree with nothing checked out.
            error.MalformedRef, error.InvalidRefName => null,
            else => |e| return e,
        };
        if (value) |v| switch (v) {
            .symbolic => |target| {
                branch = if (std.mem.startsWith(u8, target, "refs/heads/")) target["refs/heads/".len..] else target;
                head = refs.readOid(arena, io, target) catch |err| switch (err) {
                    error.MalformedRef, error.SymbolicRefLoop, error.InvalidRefName => null,
                    else => |e| return e,
                };
            },
            .direct => |oid| head = oid,
        };

        try entries.append(arena, .{
            .name = try arena.dupe(u8, dir_entry.name),
            .path = named.work,
            .branch = branch,
            .head = head,
            .locked = lock_text != null,
            .lock_reason = if (lock_text) |text| std.mem.trim(u8, text, " \t\r\n") else null,
            .prunable = prunable,
        });
    }

    // Unique: a directory holds a name once.
    std.mem.sortUnstable(Entry, entries.items, {}, lessThanName);
    return .{ .gpa = gpa, .arena = arena_instance.state, .entries = entries.items };
}

/// The longest lock reason `list` gives.
const max_lock_reason = 1 << 20;

fn lessThanName(_: void, a: Entry, b: Entry) bool {
    return std.mem.order(u8, a.name, b.name) == .lt;
}

/// Where an administrative directory's `gitdir` file says the worktree is.
const Named = struct {
    /// The working tree's `.git` file, absolute.
    gitfile: []const u8,
    /// The working tree, absolute: the `.git` file's directory.
    work: []const u8,
};

/// Read `admin`'s `gitdir` file, a relative path in it taken from `admin`
/// as git's `worktree.useRelativePaths` writes it. `null` when there is no
/// such file. Both paths are `arena`'s.
/// The `gitdir` file of a working tree's administrative directory, or
/// null where there is none: where the working tree's `.git` file is, as
/// `worktree add` wrote it.
fn readGitdir(arena: Allocator, io: Io, admin: Io.Dir) aegis.own.ReadFileError!?[]u8 {
    // the gitdir file this program, or git, wrote into the repository's own directory
    return input.file(io, admin, "gitdir", arena, .gitdir) catch |err| switch (err) {
        error.FileNotFound, error.NotDir, error.IsDir => return null,
        else => |e| return e,
    };
}

fn namedTree(arena: Allocator, io: Io, admin: Io.Dir) Self.Error!?Named {
    const text = (try readGitdir(arena, io, admin)) orelse return null;
    const written = std.mem.trim(u8, text, " \t\r\n");
    if (written.len == 0) return null;
    const dot_git = if (std.Io.Dir.path.isAbsolute(written)) written else blk: {
        var buf: [4096]u8 = undefined;
        break :blk try std.Io.Dir.path.resolveAllocPosix(arena, &.{ try fs.realPath(io, admin, &buf), written });
    };
    // The `gitdir` file names the destination's `.git` *file*; the
    // working tree is its parent.
    const work = if (std.mem.endsWith(u8, dot_git, "/.git")) dot_git[0 .. dot_git.len - "/.git".len] else dot_git;
    return .{ .gitfile = dot_git, .work = work };
}

/// What `validate` finds of a working tree.
const Standing = enum {
    /// Nothing is at its path, which a file above it makes so too.
    gone,
    /// Its `.git` file points back at the administrative directory.
    ours,
    /// Something else is there.
    other,
};

/// git's `validate_worktree`: whether the working tree's `.git` file points
/// back at `admin`. A working tree that is gone is valid, there being
/// nothing of it to touch.
fn validate(arena: Allocator, io: Io, admin: Io.Dir, named: Named) Self.Error!Standing {
    // Not followed, as git's `file_exists` does not: a link that leads
    // nowhere is there.
    const found = fs.statAt(io, .cwd(), named.work) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => return .other,
    };
    if (found == null) return .gone;
    var work = Io.Dir.openDirAbsolute(io, named.work, .{}) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => return .other,
    };
    defer work.close(io);
    const target = (try gitfile.read(arena, io, work, ".git")) orelse return .other;
    var target_dir = gitfile.open(io, work, target, .{}) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => return .other,
    };
    defer target_dir.deinit(io);
    var target_buf: [4096]u8 = undefined;
    var admin_buf: [4096]u8 = undefined;
    const same = std.mem.eql(u8, try fs.realPath(io, target_dir.borrow().*, &target_buf), try fs.realPath(io, admin, &admin_buf));
    return if (same) .ours else .other;
}

/// git's `validate_no_submodules`, for a working tree that is there: the
/// repositories of a linked worktree's submodules are in its administrative
/// directory's `modules`, which counts even empty, and one checked out in
/// place is where the index has a gitlink.
fn hasSubmodules(arena: Allocator, io: Io, common_dir: Io.Dir, admin: Io.Dir, named: Named) Self.Error!bool {
    var work = Io.Dir.openDirAbsolute(io, named.work, .{}) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return false,
        else => |e| return e,
    };
    defer work.close(io);
    if (admin.statFile(io, "modules", .{})) |stat| {
        if (stat.kind == .directory) return true;
    } else |err| switch (err) {
        error.FileNotFound, error.NotDir => {},
        error.Canceled => return error.Canceled,
        // What cannot be looked at may be one.
        else => return true,
    }
    const kind = (format.read(arena, io, common_dir, null) catch |err| return unreadable(err)).kind;
    // Only the entries' names and modes are asked, so no clock is measured.
    const index = Index.read(arena, io, admin, "index", .{ .kind = kind, .timestamp_resolution = .nanosecond }) catch |err| return unreadable(err);
    for (index.items()) |entry| {
        if (entry.mode == .gitlink and try gitlink.isRepository(arena, io, work, entry.path)) return true;
    }
    return false;
}

/// A worktree's configuration or index that would not read.
fn unreadable(err: anyerror) ErrorNamespace.Error {
    return switch (err) {
        error.Canceled => error.Canceled,
        error.OutOfMemory => error.OutOfMemory,
        else => error.CorruptWorktree,
    };
}

/// What `add` is asked to create.
pub const AddOptions = struct {
    /// The object `HEAD` will point at when detached.
    detach_at: ?Oid = null,
    /// The branch `HEAD` will point at, without `refs/heads/`. Exactly one
    /// of this and `detach_at` is used; `detach_at` wins, and neither is
    /// `error.CorruptWorktree`.
    branch: ?[]const u8 = null,
    /// git for Windows' `core.hideDotFiles`, for the worktree's `.git` file.
    hide_dot_files: fs.HideDotFiles = .dot_git_only,
    /// Write the worktree's two paths relative, as
    /// `worktree.useRelativePaths` asks:
    /// `Repository.useRelativeWorktreePaths` is the answer to give here.
    relative_paths: bool = false,
};

/// Where a new worktree lives.
pub const Added = struct {
    /// The name under `worktrees/`. Owned by the caller.
    name: []const u8,
    /// The administrative directory, opened, the caller's.
    admin_dir: fs.OwnedDir,
    /// The destination directory, opened, the caller's.
    work_dir: fs.OwnedDir,
};

/// Register a worktree in `dest_dir`, which the caller has made and which
/// must be empty, as git's `worktree add` refuses one that is not, and
/// write every file git writes, leaving the working tree itself empty.
///
/// The worktree's refs are laid down in the format of `refs`, the
/// repository's ref store, and its `HEAD` written through a store of its
/// own: in the files format a file, in a reftable a stack of the
/// worktree's, behind the placeholder git leaves. No `ORIG_HEAD` is
/// written: git's comes from the checkout's reset, which
/// `git worktree add --no-checkout` leaves out.
///
/// A `locked` file stands in the administrative directory until the rest is
/// there, as git's does, so that a prune running beside this leaves it. A
/// call that fails or is canceled takes back what it made.
///
/// The checkout is a separate call, because it needs an object database and
/// an index and this does not: `worktree.engine.checkout` into `Added.work_dir`.
pub const AddInputs = struct { name: []const u8, dest_dir: aegis.own.Unowned(Io.Dir) };

pub fn add(
    gpa: Allocator,
    io: Io,
    refs: *const refs_mod.Store,
    inputs: AddInputs,
    options: AddOptions,
) Self.Error!Added {
    const name = inputs.name;
    const dest_dir = inputs.dest_dir.get();
    const common_dir = refs.commonDir();
    try checkId(name);
    if (options.detach_at == null) {
        if (options.branch) |branch| {
            var ref_buf: [512]u8 = undefined;
            const ref = std.mem.print(&ref_buf, "refs/heads/{s}", .{branch}) catch return error.InvalidBranchName;
            if (!ref_names.checkFormat(ref, .{})) return error.InvalidBranchName;
        } else return error.CorruptWorktree;
    }

    const owned_name = try gpa.dupe(u8, name);
    errdefer gpa.free(owned_name);
    var opened_work_dir = fs.OwnedDir.init(try dest_dir.openDir(io, ".", .{ .iterate = true }));
    errdefer opened_work_dir.deinit(io);
    {
        var it = opened_work_dir.borrow().*.iterate();
        if (try it.next(io) != null) return error.DestinationNotEmpty;
    }

    common_dir.createDirPath(io, "worktrees") catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => |e| return e,
    };
    var worktrees_dir = try common_dir.openDir(io, "worktrees", .{ .iterate = true });
    defer worktrees_dir.close(io);

    worktrees_dir.createDir(io, name, .default_dir) catch |err| switch (err) {
        error.PathAlreadyExists => return error.WorktreeExists,
        else => |e| return e,
    };
    // Declared before the handle on it, which goes first.
    errdefer fs.removeLeftoverTree(io, worktrees_dir, name);
    var admin = fs.OwnedDir.init(try worktrees_dir.openDir(io, name, .{ .iterate = true }));
    errdefer admin.deinit(io);
    const admin_dir = admin.borrow().*;
    try writeLine(io, admin_dir, "locked", "initializing");

    // `commondir` is relative to the administrative directory, which is what
    // makes a repository movable as a whole.
    try writeLine(io, admin_dir, "commondir", "../..");

    var arena_instance: std.heap.ArenaAllocator = .init(gpa);
    defer arena_instance.deinit();
    const paths = try pathsBetween(arena_instance.allocator(), io, admin_dir, dest_dir, options.relative_paths);
    try writeLine(io, admin_dir, "gitdir", paths.gitdir);

    try refs_mod.create(io, admin_dir, refs.refFormat(), .{ .worktree = true, .shared = refs.sharedPermissions() });
    var own = try refs.sibling(admin.borrow().*);
    defer own.deinit();
    {
        // Adding a worktree takes no hooks, and tells none.
        var tx = own.begin(gpa, null);
        defer tx.deinit(io);
        if (options.detach_at) |oid| {
            try tx.change("HEAD", .{ .direct = oid }, .any, .{ .no_deref = true });
        } else {
            const target = try std.mem.concat(gpa, u8, &.{ "refs/heads/", options.branch.? });
            defer gpa.free(target);
            try tx.update("HEAD", .{ .symbolic = target }, .any);
        }
        try tx.commit(io, null);
    }

    // An empty `logs/HEAD`, as git starts one, so the first ref update in
    // the new worktree has somewhere to go. A reftable stack keeps its logs
    // in its tables.
    if (refs.refFormat() == .files) try own.createLog(gpa, io, "HEAD");

    // And the `.git` file in the destination, which is what makes the
    // directory a worktree at all.
    // Made only where there is still none, so that the one written, and
    // taken back, is this one.
    const claimed = dest_dir.createFile(io, ".git", .{ .exclusive = true }) catch |err| switch (err) {
        error.PathAlreadyExists => return error.DestinationNotEmpty,
        else => |e| return e,
    };
    claimed.close(io);
    errdefer fs.removeLeftoverTree(io, dest_dir, ".git");
    try gitfile.write(io, dest_dir, paths.gitfile, options.hide_dot_files);
    try admin_dir.deleteFile(io, "locked");

    return .{ .name = owned_name, .admin_dir = admin.move(), .work_dir = opened_work_dir.move() };
}

fn writeLine(io: Io, dir: Io.Dir, name: []const u8, text: []const u8) Error!void {
    // Each of these files is one line, which git and `list` read back
    // trimmed of its newline; a path holding one cannot be written there.
    if (std.mem.findScalar(u8, text, '\n') != null) return error.InvalidWorktreeName;
    var buf: [4300]u8 = undefined;
    const line = std.mem.print(&buf, "{s}\n", .{text}) catch return error.InvalidWorktreeName;
    // Whole or not at all: a prune takes a worktree whose `gitdir` is empty.
    try fs.atomicWrite(io, dir, name, line, .{ .prefix = "tmp_" });
}

/// How `remove` behaves.
pub const RemoveOptions = struct {
    /// Whether to remove a worktree with a `locked` file, or with
    /// submodules, whose repositories go with it. Without this they are
    /// `error.WorktreeLocked` and `error.WorktreeHasSubmodules`.
    force: bool = false,
    /// Whether to delete the working tree's files as well as the
    /// administrative directory.
    delete_files: bool = true,
};

/// Remove a worktree: its administrative directory, and its files.
///
/// The working tree is removed only when its `.git` points back at the
/// administrative directory, as git's `validate_worktree` checks, so a
/// `gitdir` file naming some other directory is `error.CorruptWorktree`
/// and nothing goes; one with submodules goes only with `force`, as git's.
/// Unlike `git worktree remove`, this does not look for
/// local changes or untracked files first: that takes the worktree's index
/// and a status, which are the caller's to run before asking.
pub fn remove(
    gpa: Allocator,
    io: Io,
    common_dir: Io.Dir,
    name: []const u8,
    options: RemoveOptions,
) Self.Error!void {
    try checkId(name);
    var worktrees_dir = common_dir.openDir(io, "worktrees", .{ .iterate = true }) catch |err|
        return notFound(err);
    defer worktrees_dir.close(io);

    var admin = worktrees_dir.openDir(io, name, .{ .iterate = true }) catch |err|
        return notFound(err);
    var admin_open = true;
    defer if (admin_open) admin.close(io);

    if (!options.force) {
        if (admin.access(io, "locked", .{})) |_| {
            return error.WorktreeLocked;
        } else |err| switch (err) {
            error.FileNotFound => {},
            else => |other| return other,
        }
    }

    // As git's delete_git_work_tree: a working tree that will not go is
    // reported, after the administrative directory has gone all the same.
    var files_error: ?Io.Dir.DeleteTreeError = null;
    if (options.delete_files or !options.force) {
        var arena_instance: std.heap.ArenaAllocator = .init(gpa);
        defer arena_instance.deinit();
        const arena = arena_instance.allocator();
        if (try namedTree(arena, io, admin)) |named| {
            const standing: Standing = if (options.delete_files) try validate(arena, io, admin, named) else .gone;
            if (standing == .other) return error.CorruptWorktree;
            if (!options.force and try hasSubmodules(arena, io, common_dir, admin, named)) return error.WorktreeHasSubmodules;
            // One that is gone has no files to delete.
            if (standing == .ours) deleteFiles(io, named.work) catch |err| switch (err) {
                // Stopped: the worktree stays registered, its `.git` file
                // too, for a removal asked again to finish.
                error.Canceled => return error.Canceled,
                else => files_error = err,
            };
        }
    }

    admin.close(io);
    admin_open = false;
    try worktrees_dir.deleteTree(io, name);
    if (files_error) |err| return err;
}

/// Delete the working tree at `path`, its `.git` file after everything else:
/// that file is what says the rest is this worktree's to delete, so a
/// removal that stopped can be asked again.
fn deleteFiles(io: Io, path: []const u8) Io.Dir.DeleteTreeError!void {
    const cwd: Io.Dir = .cwd();
    open: {
        var work = cwd.openDir(io, path, .{ .iterate = true, .follow_symlinks = false }) catch |err| switch (err) {
            // A link to it: the link goes, and nothing behind it.
            error.FileNotFound, error.NotDir, error.SymLinkLoop => break :open,
            else => |e| return e,
        };
        defer work.close(io);
        // Again until a pass finds nothing: names may be passed over while
        // others go.
        var again = true;
        while (again) {
            again = false;
            var it = work.iterate();
            while (try it.next(io)) |entry| {
                if (std.mem.eql(u8, entry.name, ".git")) continue;
                try work.deleteTree(io, entry.name);
                again = true;
            }
        }
    }
    // The file and the directory go together, a cancel waiting: without the
    // one, the other is nobody's.
    try io.checkCancel();
    const protection = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(protection);
    try cwd.deleteTree(io, path);
}

/// What `prune` is asked: git's `worktree prune` options.
pub const PruneOptions = struct {
    /// `--expire`: a worktree whose working tree is gone goes only when its
    /// `index` is no newer than this, or missing; `null` takes every one,
    /// git's default.
    expire: ?date.Expiry = null,
    /// `-n`: what would go is reported, and nothing goes.
    dry_run: bool = false,
    /// `core.ignoreCase`: two worktrees at paths that differ only in case
    /// are one, as git's `fspathcmp` compares them.
    ignore_case: bool = false,
};

/// Why `prune` takes an administrative directory away, as git's
/// `should_prune_worktree` and `prune_dups` say it.
pub const PruneReason = enum {
    /// "not a valid directory": an entry of `worktrees/` that is no
    /// directory.
    not_a_directory,
    /// "gitdir file does not exist".
    no_gitdir,
    /// "unable to read gitdir file".
    unreadable_gitdir,
    /// "invalid gitdir file": empty, line endings aside.
    invalid_gitdir,
    /// "gitdir file points to non-existent location", and its `index` is
    /// no newer than the expiry.
    gone,
    /// "duplicate entry": a second worktree at a path the main one or
    /// another holds.
    duplicate,
};

/// One administrative directory `prune` took away, or with `dry_run`
/// would have.
pub const Pruned = struct { id: []const u8, reason: PruneReason };

/// What `prune` did. Release it with `deinit`.
pub const PruneOutcome = struct {
    pub const Error = ErrorNamespace.Error;

    gpa: Allocator,
    arena: std.heap.ArenaAllocator.State,
    /// In git's order: the directory's, then the duplicates by path.
    pruned: []const Pruned,
    /// Worktrees left because they carry a `locked` file.
    skipped_locked: u32,

    pub fn deinit(outcome: *PruneOutcome) void {
        var arena = outcome.arena.promote(outcome.gpa);
        arena.deinit();
        outcome.* = undefined;
    }
};

/// git's `worktree prune` (`prune_worktrees`): each administrative
/// directory that holds no worktree goes, unless a `locked` file keeps it;
/// then each worktree at a path the main working tree or an earlier one
/// holds; then `worktrees/` itself when it is empty.
pub fn prune(gpa: Allocator, io: Io, refs: *const refs_mod.Store, options: PruneOptions) Self.Error!PruneOutcome {
    var arena_instance: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena_instance.deinit();
    const arena = arena_instance.allocator();
    const common_dir = refs.commonDir();
    var pruned: std.ArrayList(Pruned) = .empty;
    var skipped_locked: u32 = 0;
    const worktrees_dir = common_dir.openDir(io, "worktrees", .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return .{ .gpa = gpa, .arena = arena_instance.state, .pruned = &.{}, .skipped_locked = 0 },
        else => |e| return e,
    };
    defer worktrees_dir.close(io);

    // The worktrees that stay, by the `.git` their `gitdir` file names;
    // the main one first, its id `null`.
    var kept: std.ArrayList(Kept) = .empty;
    var common_buf: [4096]u8 = undefined;
    try kept.append(arena, .{ .path = try arena.dupe(u8, try fs.realPath(io, common_dir, &common_buf)), .id = null });
    var it: fs.Names = .init(worktrees_dir, refs.precomposeUnicode());
    while (try it.next(io)) |entry| {
        const id = try arena.dupe(u8, entry.name);
        const verdict = try judge(arena, io, worktrees_dir, entry.name, options.expire);
        switch (verdict) {
            .locked => skipped_locked += 1,
            .keep => |path| try kept.append(arena, .{ .path = path, .id = id }),
            .prune => |reason| try pruned.append(arena, .{ .id = id, .reason = reason }),
        }
    }
    // `prune_dups`: by path, the main working tree ahead of any linked
    // one, then by id; each after the first at a path goes.
    // Total: no two linked working trees share an id.
    std.mem.sortUnstable(Kept, kept.items, options.ignore_case, Kept.less);
    for (kept.items[1..], 1..) |k, i| {
        if (pathOrder(k.path, kept.items[i - 1].path, options.ignore_case) == .eq) try pruned.append(arena, .{ .id = k.id.?, .reason = .duplicate });
    }
    if (!options.dry_run) {
        for (pruned.items) |p| {
            worktrees_dir.deleteTree(io, p.id) catch |err| switch (err) {
                error.NotDir => try worktrees_dir.deleteFile(io, p.id),
                else => |e| return e,
            };
        }
        // git's `delete_worktrees_dir_if_empty`: a directory that still holds something, or any other failure, is let be.
        _ = try fs.removeIfEmpty(io, common_dir, "worktrees");
    }
    return .{ .gpa = gpa, .arena = arena_instance.state, .pruned = pruned.items, .skipped_locked = skipped_locked };
}

/// A worktree `prune` keeps, by its `.git`; `id` `null` for the main one.
const Kept = struct {
    path: []const u8,
    id: ?[]const u8,

    fn less(ignore_case: bool, a: Kept, b: Kept) bool {
        const by_path = pathOrder(a.path, b.path, ignore_case);
        if (by_path != .eq) return by_path == .lt;
        if (a.id == null) return b.id != null;
        if (b.id == null) return false;
        return std.mem.order(u8, a.id.?, b.id.?) == .lt;
    }
};

/// git's `fspathcmp`.
fn pathOrder(a: []const u8, b: []const u8, ignore_case: bool) std.math.Order {
    if (!ignore_case) return std.mem.order(u8, a, b);
    for (a[0..@min(a.len, b.len)], b[0..@min(a.len, b.len)]) |x, y| {
        const order = std.math.order(std.ascii.toLower(x), std.ascii.toLower(y));
        if (order != .eq) return order;
    }
    return std.math.order(a.len, b.len);
}

const Verdict = union(enum) { locked, keep: []const u8, prune: PruneReason };

/// git's `should_prune_worktree` for the entry `entry` of `worktrees/`.
fn judge(arena: Allocator, io: Io, worktrees_dir: Io.Dir, name: []const u8, expire: ?date.Expiry) Self.Error!Verdict {
    var admin = worktrees_dir.openDir(io, name, .{}) catch |err| switch (err) {
        error.NotDir, error.FileNotFound => return .{ .prune = .not_a_directory },
        else => |e| return e,
    };
    defer admin.close(io);
    const locked = if (admin.access(io, "locked", .{})) |_| true else |err| switch (err) {
        error.FileNotFound => false,
        else => |e| return e,
    };
    if (locked) return .locked;
    const read = readGitdir(arena, io, admin) catch |err| switch (err) {
        error.OutOfMemory, error.Canceled => |e| return e,
        else => return .{ .prune = .unreadable_gitdir },
    };
    const text = read orelse return .{ .prune = .no_gitdir };
    const written = std.mem.trimEnd(u8, text, "\r\n");
    if (written.len == 0) return .{ .prune = .invalid_gitdir };
    const dot_git = if (std.Io.Dir.path.isAbsolute(written)) written else blk: {
        var buf: [4096]u8 = undefined;
        break :blk try std.Io.Dir.path.resolveAllocPosix(arena, &.{ try fs.realPath(io, admin, &buf), written });
    };
    if (std.Io.Dir.accessAbsolute(io, dot_git, .{})) |_| {} else |access_err| {
        if (access_err == error.Canceled) return error.Canceled;
        const stat = admin.statFile(io, "index", .{}) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => return .{ .prune = .gone },
        };
        if (expire == null or date.instant(stat.mtime).compare(expire.?) != .gt) return .{ .prune = .gone };
    }
    return .{ .keep = dot_git };
}

/// A worktree's id names a directory under `worktrees/`, so every entry
/// point holds it to the rules of a name written to the disk: one
/// component, never `.` or `..`, nothing a platform would take for another
/// name.
fn checkId(name: []const u8) ErrorNamespace.Error!void {
    if (safe_path.checkComponent(name, .worktree, .{}) != null) return error.InvalidWorktreeName;
}

/// A worktree's directory that would not open: no such worktree, or a
/// cancel, which is returned as itself.
fn notFound(err: Io.Dir.OpenError) ErrorNamespace.Error {
    return if (err == error.Canceled) error.Canceled else error.WorktreeNotFound;
}

/// Put a `locked` file beside a worktree, with an optional reason.
pub fn lock(io: Io, common_dir: Io.Dir, name: []const u8, reason: []const u8) Self.Error!void {
    try checkId(name);
    var worktrees_dir = common_dir.openDir(io, "worktrees", .{ .iterate = true }) catch |err|
        return notFound(err);
    defer worktrees_dir.close(io);
    var admin = worktrees_dir.openDir(io, name, .{}) catch |err| return notFound(err);
    defer admin.close(io);
    try admin.writeFile(io, .{ .sub_path = "locked", .data = reason });
}

/// Remove the `locked` file.
pub fn unlock(io: Io, common_dir: Io.Dir, name: []const u8) Self.Error!void {
    try checkId(name);
    var worktrees_dir = common_dir.openDir(io, "worktrees", .{ .iterate = true }) catch |err|
        return notFound(err);
    defer worktrees_dir.close(io);
    var admin = worktrees_dir.openDir(io, name, .{}) catch |err| return notFound(err);
    defer admin.close(io);
    admin.deleteFile(io, "locked") catch |err| switch (err) {
        error.FileNotFound => {},
        else => |e| return e,
    };
}

/// What `repair` is asked.
pub const RepairInputs = struct {
    name: []const u8,
    /// Where the working tree is now.
    dest_dir: aegis.own.Unowned(Io.Dir),
    /// git for Windows' `core.hideDotFiles`, for the worktree's `.git` file.
    hide_dot_files: fs.HideDotFiles = .dot_git_only,
    /// As `AddOptions.relative_paths`.
    relative_paths: bool = false,
};

/// Point a worktree's administrative directory at a new location, after the
/// working tree has been moved.
///
/// Only the two files that carry a path are rewritten: `gitdir` in the
/// administrative directory, and the `.git` file in the destination.
pub fn repair(gpa: Allocator, io: Io, common_dir: Io.Dir, inputs: RepairInputs) Self.Error!void {
    const name = inputs.name;
    try checkId(name);
    var worktrees_dir = common_dir.openDir(io, "worktrees", .{ .iterate = true }) catch |err|
        return notFound(err);
    defer worktrees_dir.close(io);
    var admin = worktrees_dir.openDir(io, name, .{}) catch |err| return notFound(err);
    defer admin.close(io);
    try connect(gpa, io, admin, .{ .dir = inputs.dest_dir, .hide = inputs.hide_dot_files, .relative = inputs.relative_paths });
}

/// The two paths of a worktree, as they are written.
const Paths = struct {
    /// The administrative directory's `gitdir`: the working tree's `.git`.
    gitdir: []const u8,
    /// The `.git` file's: the administrative directory.
    gitfile: []const u8,
};

/// The paths `admin` and `work` name each other by: absolute, or each from
/// the directory its file is in.
fn pathsBetween(arena: Allocator, io: Io, admin: Io.Dir, work: Io.Dir, relative: bool) Self.Error!Paths {
    const admin_abs = try fs.realPathAlloc(arena, io, admin, ".");
    const git_abs = try arena.print("{s}/.git", .{try fs.realPathAlloc(arena, io, work, ".")});
    if (!relative) return .{ .gitdir = git_abs, .gitfile = admin_abs };
    return .{
        .gitdir = try gitfile.relativePath(arena, git_abs, admin_abs),
        .gitfile = try gitfile.relativePath(arena, admin_abs, std.mem.cutSuffix(u8, git_abs, "/.git").?),
    };
}

/// A working tree to `connect`, and how.
const Work = struct { dir: aegis.own.Unowned(Io.Dir), hide: fs.HideDotFiles, relative: bool };

/// Write the two paths of the worktree of `admin`. `gitdir` is written last,
/// whole: until then it says what it did.
fn connect(gpa: Allocator, io: Io, admin: Io.Dir, work: Work) Self.Error!void {
    var arena_instance: std.heap.ArenaAllocator = .init(gpa);
    defer arena_instance.deinit();
    const paths = try pathsBetween(arena_instance.allocator(), io, admin, work.dir.get(), work.relative);
    // A cancel between the two waits: a `.git` file cut short is no
    // worktree's.
    try io.checkCancel();
    const protection = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(protection);
    try gitfile.write(io, work.dir.get(), paths.gitfile, work.hide);
    try writeLine(io, admin, "gitdir", paths.gitdir);
}

/// Move a worktree's files to `new_dest` and repair the two paths.
///
/// The worktree is whole at the old place or at the new one: a cancel that
/// lands once the files move waits, and where the paths cannot be written
/// the files go back. A `locked` file stands in the administrative
/// directory meanwhile, so that no prune takes a worktree whose `gitdir`
/// names the place it has left; one that was there already is
/// `error.WorktreeLocked`. It stays where the files could not go back.
///
/// One with submodules is `error.WorktreeHasSubmodules`, as git refuses it.
/// The move itself is a rename, so it fails across filesystems rather than
/// copying: a worktree that has to cross a device is one the caller should
/// remove and add again.
pub const MoveInputs = struct {
    name: []const u8,
    new_parent: aegis.own.Unowned(Io.Dir),
    new_name: []const u8,
    /// git for Windows' `core.hideDotFiles`, for the worktree's `.git` file.
    hide_dot_files: fs.HideDotFiles = .dot_git_only,
    /// As `AddOptions.relative_paths`. The paths are written as this says,
    /// whichever way they were before, as git's move writes them.
    relative_paths: bool = false,
};

pub fn move(
    gpa: Allocator,
    io: Io,
    common_dir: Io.Dir,
    inputs: MoveInputs,
) Self.Error!void {
    const name = inputs.name;
    const new_parent = inputs.new_parent.get();
    const new_name = inputs.new_name;
    try checkId(name);
    try checkId(new_name);
    var worktrees_dir = common_dir.openDir(io, "worktrees", .{}) catch |err| return notFound(err);
    defer worktrees_dir.close(io);
    var admin = worktrees_dir.openDir(io, name, .{}) catch |err| return notFound(err);
    defer admin.close(io);
    if (admin.access(io, "locked", .{})) |_| return error.WorktreeLocked else |err| switch (err) {
        error.FileNotFound => {},
        else => |other| return other,
    }
    var arena_instance: std.heap.ArenaAllocator = .init(gpa);
    defer arena_instance.deinit();
    const arena = arena_instance.allocator();
    const named = try namedTree(arena, io, admin) orelse return error.CorruptWorktree;
    if (try validate(arena, io, admin, named) == .other) return error.CorruptWorktree;
    // The submodules' `.git` files and `core.worktree` name each other by
    // paths this does not rewrite.
    if (try hasSubmodules(arena, io, common_dir, admin, named)) return error.WorktreeHasSubmodules;

    try io.checkCancel();
    const protection = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(protection);
    const held = admin.createFile(io, "locked", .{ .exclusive = true }) catch |err| switch (err) {
        error.PathAlreadyExists => return error.WorktreeLocked,
        else => |e| return e,
    };
    held.close(io);
    var settled = true;
    defer if (settled) fs.removeLeftover(io, admin, "locked");

    const cwd: Io.Dir = .cwd();
    // `validate` read it: the path the `.git` file goes back to.
    const pointed = try gitfile.read(arena, io, cwd, named.gitfile);
    try cwd.rename(named.work, new_parent, new_name, io);
    arrive(gpa, io, admin, pointed, inputs) catch |failed| {
        new_parent.rename(new_name, cwd, named.work, io) catch {
            settled = false;
        };
        return failed;
    };
}

/// Connect the working tree `move` has put in its new place. Where that
/// fails its `.git` file holds `pointed` again, as `gitdir` still does what
/// it held.
fn arrive(gpa: Allocator, io: Io, admin: Io.Dir, pointed: ?[]const u8, inputs: MoveInputs) Self.Error!void {
    var work = try inputs.new_parent.get().openDir(io, inputs.new_name, .{});
    defer work.close(io);
    connect(gpa, io, admin, .{ .dir = .of(work), .hide = inputs.hide_dot_files, .relative = inputs.relative_paths }) catch |failed| {
        if (pointed) |path| try gitfile.write(io, work, path, inputs.hide_dot_files);
        return failed;
    };
}

test "every entry point refuses a worktree id that is not one name under worktrees/" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_][]const u8{ "..", ".", "a/b", "../escape", "" }) |id| {
        try expect.failure(error.InvalidWorktreeName, lock(io, tmp.dir, id, ""));
        try expect.failure(error.InvalidWorktreeName, unlock(io, tmp.dir, id));
    }
}
