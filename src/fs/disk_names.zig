//! How long a name Windows is given may be, and which names no file there
//! has: decided here for every path that comes from a repository or a peer,
//! before the system is asked.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const expect = @import("shakedown").expect;

/// The longest path, in bytes: git for Windows' `MAX_LONG_PATH`, past which
/// it refuses one under `core.longPaths` too.
pub const max_path = 4096;

/// The longest name of one file or directory, in UTF-16 code units.
const max_component = 255;

/// The longest target a link is made with, in bytes. A link holds its
/// target twice, and one like `C:name` with the directory it is read from.
pub const max_link_target = 3800;

/// Whether this system is Windows and `path` is longer than it is given.
pub fn tooLong(path: []const u8) bool {
    return tooLongOn(builtin.target.os.tag, path);
}

fn tooLongOn(system: std.Target.Os.Tag, path: []const u8) bool {
    return system == .windows and path.len > max_path;
}

/// Whether `component` is longer than a name on NTFS.
pub fn componentTooLong(component: []const u8) bool {
    if (component.len <= max_component) return false;
    var units: usize = 0;
    for (component) |c| {
        // A sequence's first byte is its first unit; one of four bytes is
        // a surrogate pair.
        if (c & 0xc0 != 0x80) units += 1;
        if (c >= 0xf0) units += 1;
        if (units > max_component) return true;
    }
    return false;
}

/// The name of the file beside others that `base` and `extension` make,
/// written into `buf`, or `null` where it is longer than the name of a file,
/// so that no file has it.
pub fn beside(buf: *[Io.Dir.max_name_bytes]u8, base: []const u8, extension: []const u8) ?[]const u8 {
    if (base.len > buf.len or extension.len > buf.len - base.len) return null;
    @memcpy(buf[0..base.len], base);
    @memcpy(buf[base.len..][0..extension.len], extension);
    const name = buf[0 .. base.len + extension.len];
    return if (componentTooLong(name)) null else name;
}

/// Whether this system is Windows and no file there has the name `path`:
/// one too long, or with a character no name holds.
pub fn noFile(path: []const u8) bool {
    return builtin.target.os.tag == .windows and unnameable(path);
}

fn unnameable(path: []const u8) bool {
    if (path.len > max_path) return true;
    var it = std.mem.tokenizeAny(u8, path[devicePrefix(path)..], "/\\");
    while (it.next()) |component| {
        if (componentTooLong(component)) return true;
        for (component, 0..) |c, i| switch (c) {
            0...0x1f, '<', '>', '"', '|', '?', '*' => return true,
            // The one after a drive's letter; any other names a stream.
            ':' => if (i != 1 or component.len != 2) return true,
            else => {},
        };
    }
    return false;
}

/// How much of `path` is the prefix Windows takes a path as it stands
/// after, or a device's: `\\?\`, `\??\` and `\\.\`.
fn devicePrefix(path: []const u8) usize {
    if (path.len < 4 or !isSep(path[0]) or !isSep(path[3])) return 0;
    const verbatim = path[1] == '?' and path[2] == '?';
    return if (verbatim or (isSep(path[1]) and (path[2] == '?' or path[2] == '.'))) 4 else 0;
}

fn isSep(c: u8) bool {
    return c == '/' or c == '\\';
}

/// Open the directory `sub_path` names, absolute or in `dir`;
/// `NameTooLong` for a name longer than this system is given.
pub fn openDir(io: Io, dir: Io.Dir, sub_path: []const u8, options: Io.Dir.OpenOptions) Io.Dir.OpenError!Io.Dir {
    if (tooLong(sub_path)) return error.NameTooLong;
    return dir.openDir(io, sub_path, options);
}

/// `openDir` of a file.
pub fn openFile(io: Io, dir: Io.Dir, sub_path: []const u8, options: Io.Dir.OpenFileOptions) Io.File.OpenError!Io.File {
    if (tooLong(sub_path)) return error.NameTooLong;
    return dir.openFile(io, sub_path, options);
}

/// Remove the empty directory `sub_path`; `FileNotFound` for a name no file
/// on this system can have.
pub fn deleteDir(io: Io, dir: Io.Dir, sub_path: []const u8) Io.Dir.DeleteDirError!void {
    if (noFile(sub_path)) return error.FileNotFound;
    return dir.deleteDir(io, sub_path);
}

/// Remove `sub_path` and all below it, if it is there.
pub fn deleteTree(io: Io, dir: Io.Dir, sub_path: []const u8) Io.Dir.DeleteTreeError!void {
    if (noFile(sub_path)) return;
    return dir.deleteTree(io, sub_path);
}

/// Whether anything stands at `sub_path`, a link followed.
pub fn access(io: Io, dir: Io.Dir, sub_path: []const u8) Io.Dir.AccessError!void {
    if (noFile(sub_path)) return error.FileNotFound;
    return dir.access(io, sub_path, .{});
}

/// Make the symbolic link `sub_path` to `target`; `NameTooLong` for a target
/// longer than a link on this system holds.
pub fn symLink(io: Io, dir: Io.Dir, target: []const u8, sub_path: []const u8) Io.Dir.SymLinkError!void {
    if (builtin.target.os.tag == .windows and target.len > max_link_target) return error.NameTooLong;
    return dir.symLink(io, target, sub_path, .{});
}

/// `text`, `times` over.
fn over(comptime text: []const u8, comptime times: usize) *const [text.len * times]u8 {
    const said: [times][text.len]u8 = comptime @splat(text[0..text.len].*);
    return comptime @ptrCast(&said);
}

test "a component is counted in UTF-16 units" {
    try std.testing.expect(!componentTooLong(over("a", 255)));
    try std.testing.expect(componentTooLong(over("a", 256)));
    // Two bytes and one unit each, and four bytes and two units each.
    try std.testing.expect(!componentTooLong(over("\u{e9}", 255)));
    try std.testing.expect(componentTooLong(over("\u{e9}", 256)));
    try std.testing.expect(!componentTooLong(over("\u{1f600}", 127)));
    try std.testing.expect(componentTooLong(over("\u{1f600}", 128)));
}

test "a name beside another is made up to the longest a file has, and none past it" {
    var buf: [Io.Dir.max_name_bytes]u8 = undefined;
    try std.testing.expectEqualStrings("pack-1.keep", beside(&buf, "pack-1", ".keep").?);
    const base = over("a", max_component);
    try expect.equal(@as(usize, max_component), beside(&buf, base[0 .. max_component - ".keep".len], ".keep").?.len);
    try std.testing.expect(beside(&buf, base[0 .. max_component - ".keep".len + 1], ".keep") == null);
    try std.testing.expect(beside(&buf, over("a", 40_000), ".keep") == null);
    try std.testing.expect(beside(&buf, "a", over("b", 40_000)) == null);
}

test "a name no file on Windows has is told from one a file can have" {
    for ([_][]const u8{ "a", "dir/a b.txt", "C:/x/y", "C:\\x", "aux.c", "\\\\?\\C:\\x", "\\??\\C:\\x", "//./pipe/x", "\u{e9}/x", over("a", 255), over("a/", 2048) }) |path| try std.testing.expect(!unnameable(path));
    for ([_][]const u8{ "a?", "d/a*b", "a:b", "x\x01", "\\\\?\\a?", "a|b", "<", over("a", 256), "d/" ++ over("a", 256), over("a/", 2049) }) |path| try std.testing.expect(unnameable(path));
}

test "a path of the longest length is given to Windows and one a byte longer is not, and any is to another system" {
    const longest = over("a/", max_path / 2);
    for ([_]std.Target.Os.Tag{ .windows, .linux, .macos }) |system| {
        try std.testing.expect(!tooLongOn(system, longest));
        try expect.equal(system == .windows, tooLongOn(system, longest ++ "a"));
    }
}

test "only Windows is held to its lengths, in a removal and a link" {
    const io = std.testing.io;
    const windows = builtin.target.os.tag == .windows;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try expect.equal(windows, tooLong(over("a", 40_000)));
    try std.testing.expect(!tooLong(over("a/", 2048)));
    for ([_][]const u8{ over("a", 40_000), over("a/", 20_000), over("a", 256), "a?b" }) |path| {
        try expect.equal(windows, noFile(path));
        if (!windows) continue;
        try expect.failure(error.FileNotFound, deleteDir(io, tmp.dir, path));
        try expect.failure(error.FileNotFound, access(io, tmp.dir, path));
        try deleteTree(io, tmp.dir, path);
    }
    // Longer than a link holds on any system: no link, and nothing left.
    try std.testing.expect(std.meta.isError(symLink(io, tmp.dir, over("t", 5000), "link")));
    try expect.failure(error.FileNotFound, tmp.dir.statFile(io, "link", .{ .follow_symlinks = false }));
}

/// All errors reported by this namespace.
pub const Error = Io.Dir.DeleteDirError || Io.Dir.DeleteTreeError || Io.Dir.AccessError || Io.Dir.SymLinkError || Io.Dir.OpenError || Io.File.OpenError;
