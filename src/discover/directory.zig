//! What a git directory is, as git's setup asks before it trusts one: its
//! `HEAD` names a ref under `refs/` or an object, and its `objects` and
//! `refs` are there, in the common directory a linked worktree's
//! `commondir` names. One reader of `commondir` for every caller.

const Self = @This();

const std = @import("std");
const expect = @import("../testing/expect.zig");
const Io = std.Io;
const fs = @import("../fs/fs.zig");
const discover_input = @import("input.zig");

/// All errors reported by this namespace.
pub const Error = error{
    /// `commondir` names a directory that cannot be opened.
    BrokenCommonDir,
} || Io.Dir.OpenError;

/// git's `validate_headref`: `HEAD` is a link to a name under `refs/`, a
/// file `ref: refs/...` (spaces allowed after the colon), or a file that
/// starts with an object name of either hash.
pub fn validHead(io: Io, dir: Io.Dir) Io.Cancelable!bool {
    var buf: [discover_input.Limit.head.bytes()]u8 = undefined;
    if (discover_input.link(io, dir, "HEAD", .head, &buf)) |target| {
        return std.mem.startsWith(u8, target, "refs/");
    } else |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => {},
    }
    const text = discover_input.file(io, dir, "HEAD", .head, &buf) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => return false,
    };
    if (std.mem.startsWith(u8, text, "ref:")) {
        const rest = std.mem.trimStart(u8, text["ref:".len..], " \t\n\r\x0b\x0c");
        if (std.mem.startsWith(u8, rest, "refs/")) return true;
    }
    return startsWithHex(text, 40) or startsWithHex(text, 64);
}

/// Whether `text` starts with `n` hex digits, the end or anything but a
/// hex digit after them: git's `get_oid_hex_any`.
fn startsWithHex(text: []const u8, n: usize) bool {
    if (text.len < n) return false;
    for (text[0..n]) |c| if (!std.ascii.isHex(c)) return false;
    return text.len == n or !std.ascii.isHex(text[n]);
}

/// The directory `git_dir`'s `commondir` names, opened, or `null` when it
/// has none: a linked worktree's shared directory. A relative name is taken
/// from `git_dir`, as git's `get_common_dir_noenv` takes it.
pub fn openCommon(io: Io, git_dir: Io.Dir) Self.Error!?fs.OwnedDir {
    var buf: [discover_input.Limit.commondir.bytes()]u8 = undefined;
    // One that is there but cannot be read is an error, as git dies on it
    // ("failed to read"), never a repository without one.
    const text = discover_input.file(io, git_dir, "commondir", .commondir, &buf) catch |err| return switch (err) {
        error.FileNotFound => null,
        error.Canceled => error.Canceled,
        else => error.BrokenCommonDir,
    };
    const target = std.mem.trimEnd(u8, text, "\r\n");
    if (target.len == 0) return error.BrokenCommonDir;
    const opened = if (std.Io.Dir.path.isAbsolute(target))
        Io.Dir.openDirAbsolute(io, target, .{ .iterate = true })
    else
        git_dir.openDir(io, target, .{ .iterate = true });
    return fs.OwnedDir.init(opened catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return error.BrokenCommonDir,
        else => |e| return e,
    });
}

/// git's `is_git_directory`: a valid `HEAD`, and `objects` and `refs` in
/// the common directory (`git_dir` itself unless `commondir` names
/// another). A `commondir` that names nothing is not a git directory.
pub fn isGitDirectory(io: Io, dir: Io.Dir) Io.Cancelable!bool {
    if (!try validHead(io, dir)) return false;
    var common = openCommon(io, dir) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => return false,
    };
    defer if (common) |*c| c.deinit(io);
    const where = if (common) |*c| c.borrow().* else dir;
    inline for (.{ "objects", "refs" }) |name| where.access(io, name, .{}) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => return false,
    };
    return true;
}

test "a commondir that is there but cannot be read is an error, never a repository without one" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "commondir");
    try expect.failure(error.BrokenCommonDir, openCommon(io, tmp.dir));
    try tmp.dir.deleteDir(io, "commondir");
    try std.testing.expect((try openCommon(io, tmp.dir)) == null);
}

// The input seam's own tests, reached from here as preflight's test imports ask.
test {
    _ = @import("input.zig");
}
