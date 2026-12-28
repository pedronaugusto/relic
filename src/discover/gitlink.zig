//! A gitlink's directory in the working tree: whether a repository is there,
//! and which commit it has checked out.
//!
//! A gitlink names a commit in another repository, and the superproject's
//! walk never descends into its directory. What the walk asks instead is
//! git's `resolve_gitlink_ref`: whether `<path>/.git` is a git directory —
//! the directory itself, or a `.git` file naming one — and what that
//! repository's `HEAD` resolves to. A directory holding no repository is a
//! submodule nobody populated, and git calls that unchanged; so is one whose
//! `HEAD` does not resolve, because git cannot compare a commit it cannot
//! name.

const ErrorNamespace = @This();
const Self = @This();

const std = @import("std");
const expect = @import("shakedown").expect;
const aegis = @import("aegis");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const shakedown = @import("shakedown");

const hash = @import("../hash/hash.zig");
const refs_mod = @import("../refs/refs.zig");
const repository_format = @import("format.zig");
const gitfile = @import("gitfile.zig");
const directory = @import("directory.zig");
const fs = @import("../fs/fs.zig");
const disk_names = @import("../fs.zig").disk_names;
const discover_input = @import("input.zig");

const Oid = hash.Oid;

/// Errors from looking at a gitlink's directory: the filesystem's. A ref
/// that does not parse is a `HEAD` that names nothing, not an error.
pub const Error = Allocator.Error || aegis.own.ReadFileError || Io.Dir.OpenError || Io.Dir.Iterator.Error ||
    refs_mod.ReadError;

/// A submodule's repository, found from its working tree.
pub const GitDir = struct {
    pub const Error = ErrorNamespace.Error;

    /// Its `.git` directory, wherever that is.
    git_dir: fs.OwnedDir,
    /// Where its shared state lives when a `commondir` file names another
    /// directory than `git_dir`; `null` where it is `git_dir` itself.
    common_dir: ?fs.OwnedDir,
    /// Whether `<path>/.git` was a file naming the directory rather than the
    /// directory itself, which is what an absorbed submodule has.
    via_file: bool,

    /// Close both directories.
    pub fn deinit(g: *GitDir, io: Io) void {
        if (g.common_dir) |*common| common.deinit(io);
        g.git_dir.deinit(io);
        g.* = undefined;
    }

    /// Its `.git` directory, lent until it is closed.
    pub fn gitDirectory(g: *GitDir) Io.Dir {
        return g.git_dir.borrow().*;
    }

    /// Where its shared state lives, lent until it is closed.
    pub fn commonDirectory(g: *GitDir) Io.Dir {
        return if (g.common_dir) |*common| common.borrow().* else g.git_dir.borrow().*;
    }

    /// A store over its refs, which borrows the two directories, in the
    /// format the repository's own configuration names: the hash its
    /// objects are named with, and loose files and `packed-refs` or a
    /// stack under `reftable/`. What is on the disk has no say.
    ///
    /// It is for reading, as `head` does: what is written through it is
    /// synced by relic's default and not by that repository's `core.fsync`.
    pub fn refStore(g: *GitDir, gpa: Allocator, io: Io) repository_format.ReadError!refs_mod.Store {
        const format = try repository_format.read(gpa, io, g.commonDirectory(), null);
        return refs_mod.Store.init(gpa, format.kind, g.gitDirectory(), g.commonDirectory(), .{ .format = format.ref_storage });
    }
};

/// Open the repository whose working tree is `path` under `wt`, or `null`
/// when `<path>/.git` is neither a git directory nor a file naming one.
///
/// A `.git` file's `gitdir:` line is read relative to the directory the file
/// is in, which is how git writes it for a submodule, or as an absolute path,
/// which is how it writes it for a linked worktree.
pub fn open(gpa: Allocator, io: Io, wt: Io.Dir, path: []const u8) Self.Error!?GitDir {
    var work = (if (path.len == 0) wt.openDir(io, ".", .{}) else disk_names.openDir(io, wt, path, .{})) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => return null,
    };
    defer work.close(io);

    var via_file = false;
    var git_dir: fs.OwnedDir = if (work.openDir(io, ".git", .{ .iterate = true })) |dir| fs.OwnedDir.init(dir) else |open_err| blk: {
        if (open_err == error.Canceled) return error.Canceled;
        const target = (gitfile.read(gpa, io, work, ".git") catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Canceled => return error.Canceled,
            else => return null,
        }) orelse return null;
        defer gpa.free(target);
        via_file = true;
        break :blk gitfile.open(io, work, target, .{ .iterate = true }) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => return null,
        };
    };
    const is_git = directory.isGitDirectory(io, git_dir.borrow().*) catch |err| {
        git_dir.deinit(io);
        return err;
    };
    if (!is_git) {
        git_dir.deinit(io);
        return null;
    }
    // `isGitDirectory` opened it already: one that does not open is not a
    // git directory, and was refused there.
    const common = directory.openCommon(io, git_dir.borrow().*) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => null,
    };
    return .{ .git_dir = git_dir.move(), .common_dir = common, .via_file = via_file };
}

/// Whether the directory `path` under `wt` holds a repository of its own:
/// `<path>/.git` is a git directory, or a `.git` file naming one. This is
/// git's `is_nonbare_repository_dir`, which is how its walk of a working
/// tree tells a repository inside it from a directory to descend into.
///
/// Never inlined: such a walk asks from every level of its recursion, and
/// the path's buffer would be on the stack once for each.
pub noinline fn isRepository(gpa: Allocator, io: Io, wt: Io.Dir, path: []const u8) Self.Error!bool {
    // Almost every directory has no `.git` at all, and one access says so
    // without opening anything.
    var buf: [4096]u8 = undefined;
    const dot_git = std.mem.print(&buf, "{s}/.git", .{path}) catch return false;
    disk_names.access(io, wt, dot_git) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => return false,
    };
    var found = (try open(gpa, io, wt, path)) orelse {
        // git's `is_nonbare_repository_dir`: a `.git` file that is there and
        // cannot be opened or read is taken for a repository all the same,
        // so `clean` and the walks leave what is beside it alone.
        const st = wt.statFile(io, dot_git, .{}) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => return false,
        };
        if (st.kind != .file) return false;
        const file = wt.openFile(io, dot_git, .{}) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => return true,
        };
        defer file.close(io);
        var probe: [discover_input.Limit.probe.bytes()]u8 = undefined;
        _ = discover_input.head(io, file, .probe, &probe) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => return true,
        };
        return false;
    };
    found.deinit(io);
    return true;
}

/// Whether `<path>/.git` is there and is no repository: a file naming a
/// directory that is gone, a file or a directory holding neither. git's
/// status and `diff-index` stop at such a submodule, where one with no
/// `.git` is only not populated.
pub fn isBroken(gpa: Allocator, io: Io, wt: Io.Dir, path: []const u8) Self.Error!bool {
    var buf: [4096]u8 = undefined;
    const dot_git = std.mem.print(&buf, "{s}/.git", .{path}) catch return false;
    disk_names.access(io, wt, dot_git) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => return false,
    };
    var found = (try open(gpa, io, wt, path)) orelse return true;
    found.deinit(io);
    return false;
}

/// The commit `HEAD` resolves to in the repository whose working tree is
/// `path`, or `null` when there is no repository there, its format is one
/// this release does not read, or its `HEAD` does not name a commit.
pub fn head(gpa: Allocator, io: Io, wt: Io.Dir, path: []const u8) Self.Error!?Oid {
    var found = (try open(gpa, io, wt, path)) orelse return null;
    defer found.deinit(io);
    var store = found.refStore(gpa, io) catch |err| switch (err) {
        // A configuration that names no format this release reads, which
        // git's `resolve_gitlink_ref` cannot resolve either.
        error.UnsupportedRepositoryVersion,
        error.UnsupportedExtension,
        error.UnknownObjectFormat,
        error.UnsupportedRefStorage,
        error.NotABoolean,
        error.NotAnInteger,
        error.OutOfRange,
        error.MalformedSectionHeader,
        error.InvalidVariableName,
        error.MalformedValue,
        error.IncludeTooDeep,
        error.RemoteUrlInConditionalInclude,
        error.InvalidKey,
        error.UnexpandablePath,
        error.RelativeIncludeOutsideFile,
        => return null,
        else => |e| return e,
    };
    defer store.deinit();
    const resolved = (store.head(gpa, io) catch |err| switch (err) {
        error.MalformedRef, error.MalformedPackedRefs, error.SymbolicRefLoop, error.InvalidRefName => return null,
        else => |e| return e,
    }) orelse return null;
    gpa.free(resolved.name);
    return resolved.oid;
}

const testgit = @import("../testing/git.zig");

test "a gitlink's refs are read in the format its own configuration names, whatever else its directory holds" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    for (try testgit.refFormats(gpa, io)) |format| {
        var r = try testgit.Repo.init(gpa, io, format.initArgs());
        defer r.deinit();
        try r.exec(io, &.{ "commit", "-q", "--allow-empty", "-m", "one" });
        // A stack a files repository never reads, which a reader probing
        // the disk would take for its refs.
        if (format == .files) try r.writeFile(io, ".git/reftable/tables.list", "");
        const text = try r.line(io, &.{ "rev-parse", "HEAD" });
        defer gpa.free(text);
        const ours = (try head(gpa, io, r.dir, "")) orelse return error.TestExpectedHead;
        try std.testing.expect(ours.eql(try Oid.parse(.sha1, text)));
    }
}

test "a gitlink's format refusals are no commit, and its filesystem refusals are errors" {
    const Probe = struct {
        fn store(g: *GitDir, io: Io) !void {
            var refs = try g.refStore(std.testing.allocator, io);
            defer refs.deinit();
        }
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // Every open refused, and every other call failing.
    const faults = try shakedown.FaultIo.init(std.testing.allocator, Io.failing, .{});
    defer faults.deinit();
    const io = faults.io();
    var g: GitDir = .{ .git_dir = fs.OwnedDir.init(try tmp.dir.openDir(std.testing.io, ".", .{})), .common_dir = null, .via_file = false };
    defer g.deinit(std.testing.io);
    for ([_]Io.File.OpenError{ error.AccessDenied, error.Canceled, error.FileNotFound }) |err| {
        const plan = [_]shakedown.IoPlan.Entry{.{ .at = .{ .nth = .{ .call = .dirOpenFile, .n = 1 } }, .fault = .{ .fail = err }, .times = 0 }};
        try faults.setPlan(&plan);
        // No configuration is a version 0 repository's.
        if (err == error.FileNotFound) try Probe.store(&g, io) else try expect.failure(err, Probe.store(&g, io));
    }

    const real = std.testing.io;
    try tmp.dir.writeFile(real, .{ .sub_path = "config", .data = "[core]\n\trepositoryformatversion = 1\n[extensions]\n\tunknown = yes\n" });
    try expect.failure(error.UnsupportedExtension, Probe.store(&g, real));
}
