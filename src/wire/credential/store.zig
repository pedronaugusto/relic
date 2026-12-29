//! git's `credential-store`, in process: credentials kept in plain text,
//! one URL a line, in `~/.git-credentials` and git's XDG `credentials`
//! file, or the one `--file` names.
//!
//! A line is a URL with the username and password in it, every part
//! percent-encoded as git encodes it; a line that is not one, or lacks
//! either, is left as it is. `get` answers with the first line, file by
//! file, whose parts include every part asked about; `store` puts the
//! credential first in the first file there is (the first named, made,
//! when none is), dropping each line it replaces; `erase` drops every line
//! that matches, password included, from every file. A file is rewritten
//! under its lock, waited for `credentialStore.lockTimeoutMS`, and made
//! readable by its owner alone, as git's `umask(077)` makes it; one named
//! by a symbolic link is rewritten where the link leads, and the link
//! stays.

const Self = @This();

const std = @import("std");
const aegis = @import("aegis");
const input = @import("../input.zig");
const SecretBytes = aegis.SecretBytes;
const Allocator = std.mem.Allocator;
const Io = std.Io;

const fs = @import("../../fs/fs.zig");
const disk_names = @import("../../fs.zig").disk_names;
const parts_mod = @import("parts.zig");

pub const Error = error{
    /// A file could not be locked within the timeout: git's "unable to
    /// get credential storage lock in <n> ms".
    LockTimeout,
} || Allocator.Error || Io.Cancelable || fs.LockFile.OpenError || fs.CommitError || Io.File.OpenError || Io.File.StatError || Io.File.Reader.Error || Io.Writer.Error;

/// The parts of a credential the helper is handed, borrowed.
pub const Credential = struct {
    protocol: ?[]const u8 = null,
    host: ?[]const u8 = null,
    path: ?[]const u8 = null,
    username: ?[]const u8 = null,
    password: ?[]const u8 = null,
};

/// What `get` found, in the caller's allocator; the caller wipes the
/// password.
pub const Found = struct { username: []u8, password: SecretBytes };

/// Which files, and how long a lock is waited for.
pub const Files = struct {
    /// In git's order; a relative one is from the process's directory.
    paths: []const []const u8,
    /// Zero or less tries the lock once.
    lock_timeout: Io.Duration = .fromMilliseconds(1000),
};

/// git's files for `credential-store` with no `--file`:
/// `~/.git-credentials`, then `$XDG_CONFIG_HOME/git/credentials` (else
/// `~/.config/git/credentials`); either is left out when its directory
/// cannot be named. `arena`'s.
pub fn defaultFiles(arena: Allocator, environ: *const std.process.Environ.Map) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    const home = environ.get("HOME");
    if (home) |h| try out.append(arena, try fs.beneath(arena, h, ".git-credentials"));
    if (environ.get("XDG_CONFIG_HOME")) |xdg| if (xdg.len != 0) {
        try out.append(arena, try fs.beneath(arena, xdg, "git/credentials"));
        return out.items;
    };
    if (home) |h| try out.append(arena, try fs.beneath(arena, h, ".config/git/credentials"));
    return out.items;
}

/// The file's text, or `null` when it cannot be read for not being there
/// or for want of permission, which git passes over: `gpa`'s, read
/// straight into storage that is wiped as it grows and when it is let go.
fn readFile(gpa: Allocator, io: Io, path: []const u8) Self.Error!?SecretBytes {
    const file = disk_names.openFile(io, .cwd(), path, .{}) catch |err| switch (err) {
        error.FileNotFound, error.AccessDenied, error.PermissionDenied => return null,
        else => |e| return e,
    };
    defer file.close(io);
    const size = std.math.cast(usize, (try file.stat(io)).size) orelse return error.OutOfMemory;
    // The whole file and a last read that finds its end, as it stands now.
    var text = try SecretBytes.init(gpa, size +| 1);
    errdefer text.deinit(gpa);
    var into = SecretBytes.Writer.init(&text, gpa);
    // No buffer of the reader's: each read lands in `text`'s own storage.
    var reader = input.file(file, io, &.{});
    _ = reader.interface.streamRemaining(&into.interface) catch |err| switch (err) {
        error.ReadFailed => return reader.err.?,
        // The writer fails only for want of memory.
        error.WriteFailed => return error.OutOfMemory,
    };
    into.interface.flush() catch return error.OutOfMemory;
    return text;
}

/// One line of a file: its text, and the credential in it when it holds
/// one with a username and a password.
fn entryOf(gpa: Allocator, line: []const u8) Allocator.Error!?parts_mod.UrlParts {
    var parts = parts_mod.UrlParts.read(gpa, line, false) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    if (parts.username == null or parts.password == null) {
        parts.deinit(gpa);
        return null;
    }
    return parts;
}

/// git's `lookup_credential`: the first line, file by file, that holds
/// a credential with every part of `want`'s but its password.
pub fn get(gpa: Allocator, io: Io, files: Files, want: Credential) Self.Error!?Found {
    for (files.paths) |path| {
        var text = (try readFile(gpa, io, path)) orelse continue;
        defer text.deinit(gpa);
        var lines = std.mem.splitScalar(u8, text.expose(), '\n');
        while (lines.next()) |line| {
            var entry = (try entryOf(gpa, line)) orelse continue;
            defer entry.deinit(gpa);
            if (!parts_mod.credentialMatch(want, &entry, false)) continue;
            const username = try gpa.dupe(u8, entry.username.?);
            var password: SecretBytes = undefined;
            entry.password.?.moveInto(&password);
            entry.password = null;
            return .{ .username = username, .password = password };
        }
    }
    return null;
}

/// git's `store_credential`: nothing for a credential without a protocol,
/// a host or a path, a username and a password; else its line first in
/// the first file that is there, or the first named.
pub fn store(gpa: Allocator, io: Io, files: Files, c: Credential) Self.Error!void {
    if (c.protocol == null or (c.host == null and c.path == null) or c.username == null or c.password == null) return;
    if (files.paths.len == 0) return;
    var line = try SecretBytes.init(gpa, 0);
    defer line.deinit(gpa);
    try writeLine(gpa, &line, c);
    const target = for (files.paths) |path| {
        if (try exists(io, path)) break path;
    } else files.paths[0];
    try rewrite(gpa, io, target, files.lock_timeout, .{ .first = line.expose(), .drop = c, .match_password = false });
}

/// git's `remove_credential`: nothing for a pattern with none of the
/// protocol, host, path and username; else every matching line, password
/// included, from every file that is there.
pub fn erase(gpa: Allocator, io: Io, files: Files, c: Credential) Self.Error!void {
    if (c.protocol == null and c.host == null and c.path == null and c.username == null) return;
    for (files.paths) |path| {
        if (!try exists(io, path)) continue;
        try rewrite(gpa, io, path, files.lock_timeout, .{ .first = null, .drop = c, .match_password = true });
    }
}

/// Whether `path` is there; a cancel that lands in asking is returned, where
/// it would pick another file to store in or leave one unerased.
fn exists(io: Io, path: []const u8) Io.Cancelable!bool {
    disk_names.access(io, .cwd(), path) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => return false,
    };
    return true;
}

const Rewrite = struct { first: ?[]const u8, drop: Credential, match_password: bool };

/// git's `rewrite_credential_file`: under the lock of the file `path`
/// leads to, `how.first` and then every line but those matching `how.drop`.
fn rewrite(gpa: Allocator, io: Io, path: []const u8, timeout: Io.Duration, how: Rewrite) Self.Error!void {
    const dir_name = Io.Dir.path.dirname(path) orelse ".";
    var dir = try disk_names.openDir(io, .cwd(), dir_name, .{});
    defer dir.close(io);
    var buffer: [4096]u8 = undefined;
    var lock = fs.LockFile.open(gpa, io, dir, .{ .sub_path = Io.Dir.path.basename(path), .buffer = &buffer }, .{
        .on_contention = .{ .wait = timeout },
        .sync = .none,
        .private = true,
    }) catch |err| return switch (err) {
        error.LockHeld => error.LockTimeout,
        else => |e| e,
    };
    defer lock.deinit(io);
    const w = &lock;
    if (how.first) |line| {
        try w.writeAll(line);
        try w.writeByte('\n');
    }
    var read = try readFile(gpa, io, path);
    defer if (read) |*text| text.deinit(gpa);
    if (read) |*text| {
        var lines = std.mem.splitScalar(u8, text.expose(), '\n');
        while (lines.next()) |line| {
            // The text after the last newline is no line: git's getline.
            if (lines.index == null and line.len == 0) break;
            if (try entryOf(gpa, line)) |entry_const| {
                var entry = entry_const;
                defer entry.deinit(gpa);
                if (parts_mod.credentialMatch(how.drop, &entry, how.match_password)) continue;
            }
            try w.writeAll(line);
            try w.writeByte('\n');
        }
    }
    try lock.commit(io);
}

/// A credential as `store` keeps it: `protocol://user:password@host/path`, each
/// part encoded, after `line`'s live bytes.
fn writeLine(gpa: Allocator, line: *SecretBytes, c: Credential) Allocator.Error!void {
    try parts_mod.appendParts(gpa, line, &.{ c.protocol.?, "://" });
    try encode(gpa, line, c.username.?, false);
    try parts_mod.appendParts(gpa, line, &.{":"});
    try encode(gpa, line, c.password.?, false);
    try parts_mod.appendParts(gpa, line, &.{"@"});
    if (c.host) |host| try encode(gpa, line, host, false);
    if (c.path) |path| {
        try parts_mod.appendParts(gpa, line, &.{"/"});
        try encode(gpa, line, path, true);
    }
}

/// git's `strbuf_addstr_urlencode`: every byte but RFC 3986's unreserved
/// ones -- and, for a path, its reserved ones -- as `%xx`.
fn encode(gpa: Allocator, line: *SecretBytes, text: []const u8, reserved_too: bool) Allocator.Error!void {
    for (text) |c| {
        const plain = std.ascii.isAlphanumeric(c) or std.mem.findScalar(u8, "-._~", c) != null or
            (reserved_too and std.mem.findScalar(u8, "!*'();:@&=+$,/?#[]", c) != null);
        // In lower case, as git's `strbuf_addf("%%%02x")`.
        if (plain) {
            try parts_mod.appendParts(gpa, line, &.{&.{c}});
        } else {
            const hex = std.fmt.hex(c);
            try parts_mod.appendParts(gpa, line, &.{ "%", &hex });
        }
    }
}

const shakedown = @import("shakedown");
const testing_io = @import("../../testing/io.zig");

test "a cancel that lands in asking whether a credentials file is there is returned, not taken for no file" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(std.testing.io, ".", gpa);
    defer gpa.free(base);
    const path = try Io.Dir.path.join(gpa, &.{ base, "credentials" });
    defer gpa.free(path);
    const Erase = struct {
        dir: Io.Dir,
        paths: []const []const u8,
        pub fn setUp(e: *@This(), _: *shakedown.FaultIo) !void {
            try e.dir.writeFile(std.testing.io, .{ .sub_path = "credentials", .data = "https://u:p@example.com\n" });
        }
        pub fn run(e: *@This(), io: Io) !void {
            try erase(std.testing.allocator, io, .{ .paths = e.paths }, .{ .protocol = "https", .host = "example.com" });
        }
        pub fn check(_: *@This(), io: Io, result: anyerror!void, injected: ?shakedown.Injected) !void {
            try testing_io.cancelKept(io, result, injected);
        }
        pub fn tearDown(_: *@This()) void {}
    };
    var e: Erase = .{ .dir = tmp.dir, .paths = &.{path} };
    try testing_io.everyCancel(gpa, std.testing.io, &e);
}

test "a held lock is given up at once when the timeout is zero or negative" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(base);
    const path = try Io.Dir.path.join(gpa, &.{ base, "credentials" });
    defer gpa.free(path);
    const kept = "https://u:p@example.com\n";
    try tmp.dir.writeFile(io, .{ .sub_path = "credentials", .data = kept });
    try tmp.dir.writeFile(io, .{ .sub_path = "credentials.lock", .data = "" });
    for ([_]Io.Duration{ .zero, .fromMilliseconds(-1), .fromSeconds(-3600) }) |timeout| {
        const files: Files = .{ .paths = &.{path}, .lock_timeout = timeout };
        try std.testing.expectError(error.LockTimeout, erase(gpa, io, files, .{ .protocol = "https", .host = "example.com" }));
    }
    var buffer: [64]u8 = undefined;
    try std.testing.expectEqualStrings(kept, try tmp.dir.readFile(io, "credentials", &buffer));
}
