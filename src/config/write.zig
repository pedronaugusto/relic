//! Writing one configuration file, as git's
//! `repo_config_set_multivar_in_file_gently` writes it: take `<file>.lock`,
//! read the file again under it, apply only the edits asked for to its
//! lossless form, keep its mode, and put the result in its place. What
//! another process wrote since this one read the file stays. Edits worked
//! out from what the file said say so (`prepareSeen`), and are not applied
//! to a file that says something else.
//!
//! Reached only from `config` and `repo`: `Repository.writeConfig` is the
//! one public way to write a repository's configuration, and it checks the
//! file a write would leave before the write lands.

const ErrorNamespace = @This();
const std = @import("std");
const expect = @import("shakedown").expect;
const aegis = @import("aegis");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const config = @import("config.zig");
const fs = @import("../fs/fs.zig");

/// One change to a configuration file.
pub const Edit = union(enum) {
    /// `git config <name> <value>`: the last setting of `name` rewritten in
    /// place, or a new one at the end of its section.
    set: struct { name: []const u8, value: []const u8 },
    /// `git config --add <name> <value>`: a new setting beside the others.
    add: struct { name: []const u8, value: []const u8 },
    /// `git config --fixed-value <name> <value> <old>`: every setting of
    /// `name` that is `old` made `value` where it stands. None is no edit.
    replace: struct { name: []const u8, old: []const u8, value: []const u8 },
    /// `git config --unset-all <name>`; with `value`, git's
    /// `--fixed-value`, only the settings that hold it.
    unset: struct { name: []const u8, value: ?[]const u8 = null },
    /// `git config --remove-section`, the header matched as spelled.
    remove_section: struct { section: []const u8, subsection: ?[]const u8 = null },
    /// git's `repo_config_rename_section`, as `git branch -m` renames a
    /// branch's: every header of `old`, a full name, written as `new`'s.
    rename_section: struct { old: []const u8, new: []const u8 },
    /// git's `repo_config_copy_section`, as `git branch -c` copies a
    /// branch's: each section `old` followed by a copy of it as `new`.
    copy_section: struct { old: []const u8, new: []const u8 },
};

/// Errors from writing a configuration file.
pub const Error = errors: {
    break :errors config.Config.SectionError || fs.LockError || fs.CommitError ||
        aegis.own.ReadFileError;
};

/// Errors from `prepareSeen`.
pub const SeenError = Error || error{
    /// The file no longer holds what the edits were worked out from:
    /// another process wrote it since. Nothing is written.
    ConfigChanged,
};

/// What a write did beside setting values.
pub const Outcome = struct {
    /// How many sections the `remove_section` edits found and removed.
    sections_removed: usize = 0,
};

/// A write prepared and not yet in place: the file's lock held, and what
/// the file will hold.
pub const Pending = struct {
    pub const Error = ErrorNamespace.Error;

    gpa: Allocator,
    /// The file's directory, lent by `prepare`'s caller, who keeps and
    /// closes it.
    dir: aegis.own.Unowned(Io.Dir),
    /// The name `prepare` was given, which may be a link to the file written.
    /// The caller's.
    sub_path: []const u8,
    lock: fs.LockFile,
    /// The lock's write buffer, which must not move while the lock lives.
    buffer: []u8,
    /// The file as it will be. Owned.
    bytes: []u8,
    outcome: Outcome,

    /// What the file will hold once `commit` puts it in place.
    pub fn contents(p: *const Pending) []const u8 {
        return p.bytes;
    }

    /// Errors from `commit`.
    pub const CommitError = fs.CommitError || Io.Dir.StatFileError || error{WriteFailed};

    /// Put the new file in place, with the mode the old one had, as git
    /// gives it.
    pub fn commit(p: *Pending, io: Io) CommitError!void {
        if (std.Io.File.Permissions.has_executable_bit) {
            if (p.dir.get().statFile(io, p.sub_path, .{})) |st| {
                p.dir.get().setFilePermissions(io, p.lock.lock_name, st.permissions, .{}) catch |err| switch (err) {
                    error.Canceled => return error.Canceled,
                    else => std.log.warn("cannot preserve configuration permissions: {s}", .{@errorName(err)}),
                };
            } else |err| switch (err) {
                // A file not there yet has no mode to carry over: the lock keeps its own.
                error.FileNotFound => {},
                else => |other| return other,
            }
        }
        try p.lock.writeAll(p.bytes);
        try p.lock.commit(io);
    }

    /// Release the write, giving the lock up and leaving the file as it was
    /// when it was not committed.
    pub fn deinit(p: *Pending, io: Io) void {
        p.lock.deinit(io);
        p.gpa.free(p.buffer);
        p.gpa.free(p.bytes);
        p.* = undefined;
    }
};

/// Steps one to four of a write: check every key, take `<sub_path>.lock`
/// in `dir` (made with the permissions `shared` asks for), read the file
/// again under it -- a file that is not there is an empty one -- and apply
/// `edits` to it. Where `sub_path` is a symbolic link, the file it leads to
/// is the one locked and replaced, and the link stays (`fs.LockFile`).
/// Nothing is written until `Pending.commit`.
pub fn prepare(
    gpa: Allocator,
    io: Io,
    dir: Io.Dir,
    sub_path: []const u8,
    level: config.Level,
    lock_options: LockOptions,
    edits: []const Edit,
) Error!Pending {
    return prepareOver(gpa, io, dir, sub_path, level, lock_options, null, edits) catch |err| switch (err) {
        error.ConfigChanged => aegis.assert.never("nothing was expected of the file"),
        else => |e| return e,
    };
}

/// `prepare`, for edits that rest on what the file said: a section it has or
/// has not, the value an edit takes out, how many there are of a setting.
/// `seen` is the file's whole text as the caller read it, empty for one that
/// was not there, and the text read under the lock must be the same, so
/// everything the caller saw in it still holds when the edits are applied,
/// and until `Pending.commit` puts them in place or `Pending.deinit` lets
/// the lock go. A file that differs is `ConfigChanged`: read it again and
/// work the edits out again.
pub fn prepareSeen(
    gpa: Allocator,
    io: Io,
    dir: Io.Dir,
    sub_path: []const u8,
    level: config.Level,
    lock_options: LockOptions,
    seen: []const u8,
    edits: []const Edit,
) SeenError!Pending {
    return prepareOver(gpa, io, dir, sub_path, level, lock_options, seen, edits);
}

fn prepareOver(
    gpa: Allocator,
    io: Io,
    dir: Io.Dir,
    sub_path: []const u8,
    level: config.Level,
    lock_options: LockOptions,
    seen: ?[]const u8,
    edits: []const Edit,
) SeenError!Pending {
    for (edits) |edit| switch (edit) {
        .set => |e| _ = try config.checkKey(e.name),
        .unset => |e| _ = try config.checkKey(e.name),
        .add => |e| _ = try config.checkKey(e.name),
        .replace => |e| _ = try config.checkKey(e.name),
        .remove_section, .rename_section, .copy_section => {},
    };
    const buffer = try gpa.alloc(u8, 16 * 1024);
    errdefer gpa.free(buffer);
    var lock = try fs.LockFile.open(gpa, io, dir, .{ .sub_path = sub_path, .buffer = buffer }, .{ .shared = lock_options.shared, .sync = .none, .write_pid = lock_options.pid_file, .on_contention = lock_options.on_contention });
    errdefer lock.deinit(io);

    const text = (try fs.readFileNoDirectory(gpa, io, dir, sub_path, config.max_file_bytes)) orelse try gpa.alloc(u8, 0);
    defer gpa.free(text);
    if (seen) |was| if (!std.mem.eql(u8, was, text)) return error.ConfigChanged;
    var file = try config.Config.parseText(gpa, text, level);
    defer file.deinit();
    // The one file read is the one written.
    file.files.items[0].writable = true;
    var outcome: Outcome = .{};
    for (edits) |edit| switch (edit) {
        .set => |e| try file.setIn(level, e.name, e.value),
        .unset => |e| if (e.value) |v| try file.unsetValueIn(level, e.name, v) else try file.unsetIn(level, e.name),
        .add => |e| try file.addIn(level, e.name, e.value),
        .replace => |e| try file.replaceIn(level, e.name, .{ .old = e.old, .new = e.value }),
        .remove_section => |e| if (try file.removeSectionIn(level, e.section, e.subsection)) {
            outcome.sections_removed += 1;
        },
        .rename_section => |e| _ = try file.renameSectionIn(level, e.old, e.new),
        .copy_section => |e| _ = try file.copySectionIn(level, e.old, e.new),
    };
    const bytes = try file.renderWritable();
    return .{ .gpa = gpa, .dir = .of(dir), .sub_path = sub_path, .lock = lock, .buffer = buffer, .bytes = bytes, .outcome = outcome };
}

/// How a configuration file's lock is taken: with the permissions
/// `core.sharedRepository` asks for, and naming its holder in a
/// `~pid.lock` beside it under `core.lockfilePid`, waiting for a holder as
/// `core.configLockTimeout` says: git's default, a second, wherever no
/// repository says otherwise.
pub const LockOptions = struct {
    shared: fs.Shared = .umask,
    pid_file: bool = false,
    on_contention: fs.OnContention = .{ .wait = aegis.units.Duration(.millisecond, u32).literal("1s").toIoDuration() },
};

/// A whole write of one file: `prepare`, then put it in place.
pub fn editFile(
    gpa: Allocator,
    io: Io,
    dir: Io.Dir,
    sub_path: []const u8,
    level: config.Level,
    lock_options: LockOptions,
    edits: []const Edit,
) Error!Outcome {
    var pending = try prepare(gpa, io, dir, sub_path, level, lock_options, edits);
    defer pending.deinit(io);
    pending.commit(io) catch |err| switch (err) {
        error.WriteFailed => return error.WriteFailed,
        else => |e| return e,
    };
    return pending.outcome;
}

test "an edit lands in the file as it is under the lock, every other line kept" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "config", .data = "# kept\n[core]\n\tbare = false\n[gone \"x\"]\n\ta = 1\n" });
    const outcome = try editFile(gpa, io, tmp.dir, "config", .local, .{}, &.{
        .{ .set = .{ .name = "core.bare", .value = "true" } },
        .{ .set = .{ .name = "remote.origin.url", .value = "/a b" } },
        .{ .remove_section = .{ .section = "gone", .subsection = "x" } },
        .{ .unset = .{ .name = "missing.value" } },
        .{ .remove_section = .{ .section = "gone", .subsection = "y" } },
    });
    try expect.equal(@as(usize, 1), outcome.sections_removed);
    var buf: [256]u8 = undefined;
    try std.testing.expectEqualStrings(
        "# kept\n[core]\n\tbare = true\n[remote \"origin\"]\n\turl = /a b\n",
        try tmp.dir.readFile(io, "config", &buf),
    );
    // A file that is not there starts empty.
    _ = try editFile(gpa, io, tmp.dir, "config.worktree", .worktree, .{}, &.{.{ .set = .{ .name = "core.sparseCheckout", .value = "true" } }});
    try std.testing.expectEqualStrings("[core]\n\tsparseCheckout = true\n", try tmp.dir.readFile(io, "config.worktree", &buf));
    // A key git refuses is refused before the lock is taken.
    try expect.failure(error.InvalidKey, editFile(gpa, io, tmp.dir, "config", .local, .{}, &.{.{ .set = .{ .name = "nodot", .value = "x" } }}));
    try expect.failure(error.FileNotFound, tmp.dir.access(io, "config.lock", .{}));
}

test "edits worked out from a file are applied only while it holds what was seen, and hold until they are in place" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const seen = "[remote \"o\"]\n\turl = a\n";
    const added = seen ++ "\turl = b\n";
    const edits = [_]Edit{.{ .rename_section = .{ .old = "remote.o", .new = "remote.n" } }};
    var buf: [256]u8 = undefined;

    // A file that is not there yet was seen as an empty one.
    try expect.failure(error.ConfigChanged, prepareSeen(gpa, io, tmp.dir, "config", .local, .{}, seen, &edits));
    {
        var pending = try prepareSeen(gpa, io, tmp.dir, "config", .local, .{}, "", &.{.{ .set = .{ .name = "remote.o.url", .value = "a" } }});
        defer pending.deinit(io);
        try pending.commit(io);
    }
    try std.testing.expectEqualStrings(seen, try tmp.dir.readFile(io, "config", &buf));

    // Any other text is refused, the file as it was and its lock let go.
    try tmp.dir.writeFile(io, .{ .sub_path = "config", .data = added });
    try expect.failure(error.ConfigChanged, prepareSeen(gpa, io, tmp.dir, "config", .local, .{}, seen, &edits));
    try std.testing.expectEqualStrings(added, try tmp.dir.readFile(io, "config", &buf));
    try expect.failure(error.FileNotFound, tmp.dir.access(io, "config.lock", .{}));

    // From the check to the commit the lock keeps every other writer out.
    var pending = try prepareSeen(gpa, io, tmp.dir, "config", .local, .{}, added, &edits);
    defer pending.deinit(io);
    try expect.failure(error.LockHeld, editFile(gpa, io, tmp.dir, "config", .local, .{ .on_contention = .fail }, &edits));
    try std.testing.expectEqualStrings(added, try tmp.dir.readFile(io, "config", &buf));
    try pending.commit(io);
    try std.testing.expectEqualStrings("[remote \"n\"]\n\turl = a\n\turl = b\n", try tmp.dir.readFile(io, "config", &buf));
}

test "a value is replaced where it stands, by its bytes, and the others stay" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "config", .data = "[remote \"o\"]\n\turl = a ; first\n\turl = \"b c\"\n\turl = a\n\tfetch = a\n[remote \"O\"]\n\turl = a\n" });
    _ = try editFile(gpa, io, tmp.dir, "config", .local, .{}, &.{
        .{ .replace = .{ .name = "remote.o.url", .old = "a", .value = "x#y" } },
        .{ .replace = .{ .name = "remote.o.url", .old = "b c", .value = "z" } },
        .{ .replace = .{ .name = "remote.o.url", .old = "none", .value = "never" } },
    });
    var buf: [256]u8 = undefined;
    try std.testing.expectEqualStrings(
        "[remote \"o\"]\n\turl = \"x#y\" ; first\n\turl = z\n\turl = \"x#y\"\n\tfetch = a\n[remote \"O\"]\n\turl = a\n",
        try tmp.dir.readFile(io, "config", &buf),
    );
}

test "a configuration file that is a symbolic link stays one, and the file it names takes the edit, as with git config" {
    const testgit = @import("../testing/git.zig");
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    const text = try git.readFile(io, ".git/config");
    defer gpa.free(text);
    try git.writeFile(io, "shared/config", text);
    try git.dir.deleteFile(io, ".git/config");
    // Two links, each relative to where it stands.
    git.dir.symLink(io, "shared/config", "through", .{}) catch |err| switch (err) {
        error.AccessDenied, error.PermissionDenied => return error.SkipZigTest,
        else => |e| return e,
    };
    try git.dir.symLink(io, "../through", ".git/config", .{});
    try git.exec(io, &.{ "config", "probe.theirs", "git" });

    var git_dir = try git.gitDir(io);
    defer git_dir.close(io);
    // Windows spells a link's target with its own separator.
    var config_buffer: [Io.Dir.max_path_bytes]u8 = undefined;
    const config_link = config_buffer[0..try git_dir.readLink(io, "config", &config_buffer)];
    var through_buffer: [Io.Dir.max_path_bytes]u8 = undefined;
    const through_link = through_buffer[0..try git.dir.readLink(io, "through", &through_buffer)];
    _ = try editFile(gpa, io, git_dir, "config", .local, .{}, &.{.{ .set = .{ .name = "probe.ours", .value = "relic" } }});
    var buffer: [Io.Dir.max_path_bytes]u8 = undefined;
    try std.testing.expectEqualStrings(config_link, buffer[0..try git_dir.readLink(io, "config", &buffer)]);
    try std.testing.expectEqualStrings(through_link, buffer[0..try git.dir.readLink(io, "through", &buffer)]);
    const written = try git.readFile(io, "shared/config");
    defer gpa.free(written);
    const expected = try gpa.print("{s}[probe]\n\ttheirs = git\n\tours = relic\n", .{text});
    defer gpa.free(expected);
    try std.testing.expectEqualStrings(expected, written);
    const read = try git.line(io, &.{ "config", "probe.ours" });
    defer gpa.free(read);
    try std.testing.expectEqualStrings("relic", read);
    try expect.failure(error.FileNotFound, git.dir.access(io, "shared/config.lock", .{}));

    // A link to a file that is not there yet makes the file.
    try git.dir.symLink(io, "../shared/worktree", ".git/config.worktree", .{});
    _ = try editFile(gpa, io, git_dir, "config.worktree", .worktree, .{}, &.{.{ .set = .{ .name = "probe.made", .value = "yes" } }});
    const made = try git.readFile(io, "shared/worktree");
    defer gpa.free(made);
    try std.testing.expectEqualStrings("[probe]\n\tmade = yes\n", made);
}
