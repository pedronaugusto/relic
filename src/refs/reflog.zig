//! The per-ref log git writes beside every ref it moves, as the files
//! backend keeps it: `logs/<ref>` under the ref's directory.
//!
//! A commit that writes no reflog leaves a repository whose users will find
//! `git reflog` empty and whose `git gc` cannot see the objects a reset left
//! behind. The line is
//! `old SP new SP Name <email> SP secs SP ±hhmm [TAB msg] LF`.
//!
//! Private to `refs`: everything else reads and writes a log through
//! `refs.Store`, which knows whether the refs are files or a reftable stack,
//! so no caller can read the files of a repository whose logs are in its
//! tables.

const ErrorNamespace = @This();
const Self = @This();

const std = @import("std");
const expect = @import("shakedown").expect;
const aegis = @import("aegis");
const shakedown = @import("shakedown");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const hash = @import("../hash/hash.zig");
const object = @import("../object/object.zig");
const fs = @import("../fs/fs.zig");
const decimal = @import("../text.zig").decimal;

const Oid = hash.Oid;

/// Errors from appending to a log.
pub const AppendError = errors: {
    break :errors Io.File.OpenError || Io.Writer.Error ||
        fs.AppendLinesError || Io.File.StatError ||
        Io.Dir.CreateDirError || Io.Dir.CreateDirPathError || Allocator.Error ||
        fs.SyncError || fs.RemoveEmptyTreeError;
};

/// Errors from reading a log.
pub const ReadError = error{
    /// A line that is not `old new ident` with the right shapes.
    MalformedReflogEntry,
} || Allocator.Error || aegis.own.ReadFileError || object.Signature.ParseError;

/// One line of a log.
pub const Entry = struct {
    old: Oid,
    new: Oid,
    who: object.Signature,
    /// Everything after the tab, without the newline. Empty when there was
    /// no tab. Borrowed from the log's bytes.
    message: []const u8,
};

/// When a ref update writes a log entry.
///
/// `core.logAllRefUpdates` decides, and the three values mean different
/// things: `false` appends only where a log file already exists, `true`
/// creates one under `refs/heads`, `refs/remotes`, `refs/notes` and for
/// `HEAD`, and `always` creates one for anything under `refs/`. A
/// repository reads the setting (`Repository.reflogPolicy`).
pub const Policy = enum { never, existing_only, standard, always };

/// Whether a log should be written for `ref` under `policy`, given whether a
/// log file is already there.
pub fn shouldLog(policy: Policy, ref: []const u8, log_exists: bool) bool {
    return settled(policy, ref) orelse log_exists;
}

/// `shouldLog` where `policy` and the name alone say, `null` where it is
/// whether the ref has a log: the refs most written are settled here, with
/// no log looked for.
pub fn settled(policy: Policy, ref: []const u8) ?bool {
    const made = switch (policy) {
        .never => return false,
        .existing_only => false,
        .always => std.mem.startsWith(u8, ref, "refs/") or std.mem.eql(u8, ref, "HEAD"),
        .standard => std.mem.eql(u8, ref, "HEAD") or
            std.mem.startsWith(u8, ref, "refs/heads/") or
            std.mem.startsWith(u8, ref, "refs/remotes/") or
            std.mem.startsWith(u8, ref, "refs/notes/"),
    };
    return if (made) true else null;
}

/// A log message as git writes one: every run of whitespace, newlines
/// included, becomes one space, and none is left at either end. The result
/// is the caller's.
pub fn normalizeMessage(gpa: Allocator, message: []const u8) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var was_space = true;
    for (message) |c| {
        // C's `isspace`, which is what git asks.
        const space = c == ' ' or c == '\t' or c == '\n' or c == '\r' or c == 0x0b or c == 0x0c;
        if (was_space and space) continue;
        was_space = space;
        try out.append(gpa, if (space) ' ' else c);
    }
    while (out.items.len > 0 and out.items[out.items.len - 1] == ' ') out.items.len -= 1;
    return out.toOwnedSlice(gpa);
}

/// The path of a ref's log under the git directory: `logs/<ref>`.
/// The result is the caller's.
pub fn pathFor(gpa: Allocator, ref: []const u8) Allocator.Error![]u8 {
    return gpa.print("logs/{s}", .{ref});
}

/// Whether a log already exists for `ref`: a file, as git's
/// `files_reflog_exists` asks, not the directory the logs of refs below that
/// name were in.
pub fn exists(gpa: Allocator, io: Io, git_dir: Io.Dir, ref: []const u8) (Allocator.Error || Io.Cancelable)!bool {
    const path = try pathFor(gpa, ref);
    defer gpa.free(path);
    const stat = fs.statFollowing(io, git_dir, path) catch |err| return switch (err) {
        error.Canceled => error.Canceled,
        else => false,
    };
    return stat.kind == .file;
}

/// `entry` as its line of a log, into a writer that fails only for memory.
fn writeEntry(w: *Io.Writer, entry: Entry) Allocator.Error!void {
    var hex: [hash.max_hex_len]u8 = undefined;
    w.writeAll(entry.old.hex(&hex)) catch return error.OutOfMemory;
    w.writeByte(' ') catch return error.OutOfMemory;
    w.writeAll(entry.new.hex(&hex)) catch return error.OutOfMemory;
    w.writeByte(' ') catch return error.OutOfMemory;
    // A reflog's ident is git's lenient one, which refuses no name.
    entry.who.write(w, .lenient) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
        // unreachable: lenient refuses nothing
        error.InvalidSignature => unreachable,
    };
    if (entry.message.len != 0) {
        w.writeByte('\t') catch return error.OutOfMemory;
        // A message is one line: a newline inside it would make one entry
        // read as two.
        for (entry.message) |c| {
            if (c == '\n' or c == '\r') {
                w.writeByte(' ') catch return error.OutOfMemory;
            } else {
                w.writeByte(c) catch return error.OutOfMemory;
            }
        }
    }
    w.writeByte('\n') catch return error.OutOfMemory;
}

/// The bytes of a whole log, `log`, with a line for `entry` at its end, the
/// message collapsed as a transaction's is, and the newline between that a
/// last line cut short lacks. The result is the caller's.
pub fn withEntry(gpa: Allocator, log: []const u8, entry: Entry) Allocator.Error![]u8 {
    const message = try normalizeMessage(gpa, entry.message);
    defer gpa.free(message);
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    for ([_][]const u8{ log, fs.missingNewline(log) }) |text| out.writer.writeAll(text) catch return error.OutOfMemory;
    try writeEntry(&out.writer, .{ .old = entry.old, .new = entry.new, .who = entry.who, .message = message });
    return out.toOwnedSlice();
}

pub const WholeOptions = struct { ref: []const u8, entries: []const Entry, shared: fs.Shared = .umask, sync: fs.Sync = .none };

/// Write `logs/<ref>`, which is not there yet, whole: a line for each of
/// `entries`, oldest first, in one write and one sync, and with none an
/// empty log. The directories and permissions are `append`'s.
pub fn writeWhole(gpa: Allocator, io: Io, git_dir: Io.Dir, options: WholeOptions) AppendError!void {
    const path = try pathFor(gpa, options.ref);
    defer gpa.free(path);
    var lines: std.Io.Writer.Allocating = .init(gpa);
    defer lines.deinit();
    for (options.entries) |entry| {
        const message = try normalizeMessage(gpa, entry.message);
        defer gpa.free(message);
        try writeEntry(&lines.writer, .{ .old = entry.old, .new = entry.new, .who = entry.who, .message = message });
    }
    const file = try start(io, git_dir, path, .{ .exclusive = true, .lock = .exclusive }, options.shared);
    defer file.close(io);
    try file.writePositionalAll(io, lines.written(), 0);
    try fs.syncFile(io, file, .{ .policy = options.sync });
}

pub const AppendOptions = struct { ref: []const u8, old: Oid, new: Oid, who: object.Signature, message: []const u8 = "", shared: fs.Shared = .umask, sync: fs.Sync = .none };

/// Append one line to `logs/<ref>`, making the directories it needs, which
/// with a log it starts are given the permissions `core.sharedRepository`
/// asks for, as git gives them.
///
/// The log is opened for appending rather than replaced: several processes
/// appending a line each interleave lines, never halves of one, because a
/// line is written in a single call.
pub fn append(gpa: Allocator, io: Io, git_dir: Io.Dir, options: AppendOptions) AppendError!void {
    const shared = options.shared;
    const path = try pathFor(gpa, options.ref);
    defer gpa.free(path);

    var line: std.Io.Writer.Allocating = .init(gpa);
    defer line.deinit();
    try writeEntry(&line.writer, .{ .old = options.old, .new = options.new, .who = options.who, .message = options.message });

    // The file's exclusive advisory lock is held from before its end is
    // looked at to after the write, as `fs.appendLines` asks.
    const file = git_dir.openFile(io, path, .{ .mode = .read_write, .lock = .exclusive }) catch |err| switch (err) {
        error.FileNotFound, error.IsDir => try start(io, git_dir, path, .{ .truncate = false, .read = true, .lock = .exclusive }, shared),
        else => |e| return e,
    };
    defer file.close(io);
    try fs.appendLines(io, file, line.written());
    // A log is a reference to git's `core.fsync`.
    try fs.syncFile(io, file, .{ .policy = options.sync });
}

/// Create the log at `path`, the directories it needs made, and those the
/// logs of refs below its name left empty taken out of its place, as git's
/// `raceproof_create_file` does both for one. `error.IsDir` where such a
/// log is still there.
fn start(io: Io, git_dir: Io.Dir, path: []const u8, flags: Io.Dir.CreateFileOptions, shared: fs.Shared) (Io.File.OpenError || Io.Dir.CreateDirError || Io.Dir.CreateDirPathError || fs.RemoveEmptyTreeError)!Io.File {
    var tries: usize = 0;
    while (true) : (tries += 1) {
        if (std.Io.Dir.path.dirnamePosix(path)) |parent| {
            fs.makeDirs(io, git_dir, parent, shared) catch |err| switch (err) {
                error.PathAlreadyExists => {},
                else => |e| return e,
            };
        }
        if (!try fs.removeEmptyTree(io, git_dir, path)) return error.IsDir;
        const file = git_dir.createFile(io, path, flags) catch |err| switch (err) {
            // Another writer took the directory away as empty in between.
            error.FileNotFound => if (tries == 3) return error.FileNotFound else continue,
            else => |e| return e,
        };
        errdefer file.close(io);
        try fs.adjustShared(io, git_dir, path, shared);
        return file;
    }
}

/// Every entry in `logs/<ref>`, oldest first.
///
/// The returned entries borrow `bytes`, which is the caller's and must
/// outlive them.
pub const Log = struct {
    pub const Error = ErrorNamespace.Error;

    gpa: Allocator,
    bytes: []u8,
    entries: []Entry,
    /// The lines left out as no entry, which git's reader passes over
    /// without a word: one damaged line costs `@{n}` its count here too,
    /// and this says it happened.
    skipped: u32 = 0,

    /// Release the log.
    pub fn deinit(log: *Log) void {
        log.gpa.free(log.entries);
        log.gpa.free(log.bytes);
        log.* = undefined;
    }

    /// The entry `HEAD@{n}` names: `n` steps back from the tip, so `0` is
    /// the newest entry's *new* value and `n` is the *old* value of the
    /// entry `n - 1` steps back.
    ///
    /// Returns `null` when the log does not go back that far, which is what
    /// git reports rather than guessing.
    pub fn at(log: *const Log, n: usize) ?Oid {
        if (log.entries.len == 0) return null;
        if (n == 0) return log.entries[log.entries.len - 1].new;
        if (n > log.entries.len) return null;
        return log.entries[log.entries.len - n].old;
    }
};

/// Read `logs/<ref>`. An absent log is an empty one, and so is a directory
/// of other refs' logs at its name. A line that is not an
/// entry is left out, as git's `show_one_reflog_ent` leaves it out, so one
/// damaged line does not take the rest of the log with it.
pub fn read(gpa: Allocator, io: Io, git_dir: Io.Dir, ref: []const u8, kind: hash.Kind) Self.ReadError!Log {
    const path = try pathFor(gpa, ref);
    defer gpa.free(path);
    const bytes = (try fs.readFileAlloc(gpa, io, git_dir, path, 1 << 28)) orelse
        return .{ .gpa = gpa, .bytes = try gpa.alloc(u8, 0), .entries = try gpa.alloc(Entry, 0) };
    errdefer gpa.free(bytes);

    var entries: std.ArrayList(Entry) = .empty;
    errdefer entries.deinit(gpa);

    var skipped: u32 = 0;
    var lines: Lines = .{ .bytes = bytes };
    while (lines.next()) |line| {
        // A line git cannot parse is one it skips, and the log's other entries stand.
        const entry = parseLine(line, kind) orelse {
            skipped +|= 1;
            continue;
        };
        try entries.append(gpa, entry);
    }
    return .{ .gpa = gpa, .bytes = bytes, .entries = try entries.toOwnedSlice(gpa), .skipped = skipped };
}

/// Errors from expiring a log.
pub const ExpireError = errors: {
    break :errors ReadError || fs.LockError || fs.CommitError;
};

/// git's `files_reflog_expire` over `logs/<ref>`: keep the entries
/// `keeper.keep(entry, nth)` says to, through `logs/<ref>.lock`, `nth`
/// being how far back the entry is, `0` the newest, which is what
/// `<ref>@{n}` counts.
/// With `rewrite` each kept entry's old value becomes the new value of the
/// one kept before it, the null name for the first, so the log still reads
/// as a chain, and `keeper` is asked about each entry with that old value.
/// A line that is not an entry goes, as git's rewrite drops it,
/// and a log every entry of which goes is left empty, as git leaves it.
/// `keep` returns `Io.Cancelable!bool`: a cancel it meets stops the expiry
/// with the log as it was, the lock let go unwritten.
///
/// Returns the newest kept entry's new value, or `null` when none was kept
/// or there is no log, which is left as it is. The caller holds the ref's
/// own lock, as git holds it, so the log and the ref move together.
pub const ExpireOptions = struct { ref: []const u8, kind: hash.Kind, shared: fs.Shared = .umask, sync: fs.Sync = .none, rewrite: bool = false, pid_file: bool = false };

pub fn expire(
    gpa: Allocator,
    io: Io,
    git_dir: Io.Dir,
    keeper: anytype,
    options: ExpireOptions,
) ExpireError!?Oid {
    const ref = options.ref;
    const kind = options.kind;
    const shared = options.shared;
    const rewrite = options.rewrite;
    const path = try pathFor(gpa, ref);
    defer gpa.free(path);
    if (!try exists(gpa, io, git_dir, ref)) return null;
    var buffer: [4096]u8 = undefined;
    var lock = try fs.LockFile.open(gpa, io, git_dir, .{ .sub_path = path, .buffer = &buffer }, .{ .shared = shared, .sync = options.sync, .write_pid = options.pid_file });
    defer lock.deinit(io);
    // Read under the lock: an append that took it first is in the file.
    const bytes = (try fs.readFileAlloc(gpa, io, git_dir, path, 1 << 28)) orelse try gpa.alloc(u8, 0);
    defer gpa.free(bytes);

    var count: usize = 0;
    var counting: Lines = .{ .bytes = bytes };
    while (counting.next()) |line| {
        // A line git cannot parse is one it skips, and the log's other entries stand.
        if (parseLine(line, kind) != null) count += 1;
    }

    const hex_len = kind.hexLen();
    var hex: [hash.max_hex_len]u8 = undefined;
    var last_kept: ?Oid = null;
    var seen: usize = 0;
    var lines: Lines = .{ .bytes = bytes };
    while (lines.next()) |line| {
        // A line git cannot parse is one it skips, and the log's other entries stand.
        var entry = parseLine(line, kind) orelse continue;
        seen += 1;
        // git's `expire_reflog_ent` asks about a rewritten entry with the
        // old value it will have: the last kept one's new value.
        if (rewrite) entry.old = last_kept orelse Oid.zero(kind);
        if (!try keeper.keep(entry, count - seen)) continue;
        const w = &lock;
        if (rewrite) {
            const old = last_kept orelse Oid.zero(kind);
            try w.writeAll(old.hex(&hex));
            try w.writeAll(line[hex_len..]);
        } else {
            try w.writeAll(line);
        }
        try w.writeByte('\n');
        last_kept = entry.new;
    }
    try lock.commit(io);
    return last_kept;
}

/// Errors from `create`.
pub const CreateError = Allocator.Error || Io.File.OpenError || Io.Dir.CreateDirError || Io.Dir.CreateDirPathError || fs.RemoveEmptyTreeError;

/// Make an empty `logs/<ref>` where there is none, as git's
/// `files_create_reflog` does: the directories it needs, and the file,
/// given the permissions `core.sharedRepository` asks for.
pub fn create(gpa: Allocator, io: Io, git_dir: Io.Dir, ref: []const u8, shared: fs.Shared) CreateError!void {
    const path = try pathFor(gpa, ref);
    defer gpa.free(path);
    const file = start(io, git_dir, path, .{ .exclusive = true }, shared) catch |err| switch (err) {
        error.PathAlreadyExists => return,
        else => |e| return e,
    };
    file.close(io);
}

/// Errors from `delete`.
pub const DeleteError = Allocator.Error || Io.Dir.DeleteFileError;

/// Remove `logs/<ref>`, as git's `files_delete_reflog` does. A log that is
/// not there is no error, and a directory at its name is not a log.
pub fn delete(gpa: Allocator, io: Io, git_dir: Io.Dir, ref: []const u8) DeleteError!void {
    const path = try pathFor(gpa, ref);
    defer gpa.free(path);
    fs.deleteFile(io, git_dir, path) catch |err| switch (err) {
        error.FileNotFound, error.NotDir, error.IsDir => {},
        else => |e| return e,
    };
}

/// A log's lines, each without its newline: a last line with none is no
/// line, as git's reader skips it.
const Lines = struct {
    bytes: []const u8,
    at: usize = 0,

    fn next(l: *Lines) ?[]const u8 {
        const end = std.mem.findScalarPos(u8, l.bytes, l.at, '\n') orelse return null;
        defer l.at = end + 1;
        return l.bytes[l.at..end];
    }
};

/// git's `show_one_reflog_ent`: `old SP new SP name <email> SP time SP
/// ±hhmm`, the time a nonzero `strtoumax`, the zone's sign and four digits
/// read by `strtol`, then the message after one tab, or straight after the
/// zone where no tab follows it. Anything else is a line git skips.
fn parseLine(line: []const u8, kind: hash.Kind) ?Entry {
    const hex_len = kind.hexLen();
    if (line.len < hex_len * 2 + 2) return null;
    const old = Oid.parse(kind, line[0..hex_len]) catch return null;
    if (line[hex_len] != ' ') return null;
    const new = Oid.parse(kind, line[hex_len + 1 ..][0..hex_len]) catch return null;
    if (line[hex_len * 2 + 1] != ' ') return null;
    const rest = line[hex_len * 2 + 2 ..];
    const email_end = std.mem.findScalar(u8, rest, '>') orelse return null;
    if (email_end + 1 >= rest.len or rest[email_end + 1] != ' ') return null;
    const after = rest[email_end + 2 ..];
    const time = decimal.strtoul(after, 10, 64);
    if (time.value == 0) return null;
    const message = after[time.end..];
    if (message.len < 6 or message[0] != ' ' or (message[1] != '+' and message[1] != '-')) return null;
    for (message[2..6]) |c| if (!std.ascii.isDigit(c)) return null;
    const hhmm = decimal.strtol(message[1..], 10, 64).value;
    const minutes = @divTrunc(hhmm, 100) * 60 + @rem(hhmm, 100);
    const text = if (message.len > 6 and message[6] == '\t') message[7..] else message[6..];
    var who = object.Signature.parse(rest[0 .. email_end + 1]) catch return null;
    who.when_secs = std.math.cast(i64, time.value) orelse std.math.maxInt(i64);
    who.offset_minutes = std.math.cast(i16, minutes) orelse 0;
    return .{ .old = old, .new = new, .who = who, .message = text };
}

test "an appended entry reads back" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    const zero: Oid = .zero(.sha1);
    const one = try Oid.parse(.sha1, &@as([40]u8, @splat('1')));
    const two = try Oid.parse(.sha1, &@as([40]u8, @splat('2')));
    const who: object.Signature = .{
        .name = "Ada",
        .email = "ada@example.com",
        .when_secs = 1_700_000_000,
        .offset_minutes = 0,
    };
    try append(gpa, io, tmp.dir, .{ .ref = "refs/heads/main", .old = zero, .new = one, .who = who, .message = "commit (initial): first", .shared = .umask });
    try append(gpa, io, tmp.dir, .{ .ref = "refs/heads/main", .old = one, .new = two, .who = who, .message = "commit: second", .shared = .umask });

    var raw: [512]u8 = undefined;
    const text = try tmp.dir.readFile(io, "logs/refs/heads/main", &raw);
    try std.testing.expect(std.mem.startsWith(u8, text, "0000000000000000000000000000000000000000 1111"));
    try std.testing.expect(std.mem.find(u8, text, "Ada <ada@example.com> 1700000000 +0000\tcommit (initial): first\n") != null);

    var log = try read(gpa, io, tmp.dir, "refs/heads/main", .sha1);
    defer log.deinit();
    try expect.equal(@as(usize, 2), log.entries.len);
    try std.testing.expect(log.entries[1].new.eql(two));
    try std.testing.expectEqualStrings("commit: second", log.entries[1].message);

    // HEAD@{0} is the tip; HEAD@{1} is where it was before the last move.
    try std.testing.expect(log.at(0).?.eql(two));
    try std.testing.expect(log.at(1).?.eql(one));
    try std.testing.expect(log.at(2).?.eql(zero));
    try std.testing.expect(log.at(3) == null);
}

test "a log that is not there is deleted, whatever the ref is called" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_][]const u8{ "refs/heads/gone", "refs/heads/a|b", "refs/heads/\"quoted\"" }) |ref| {
        try delete(std.testing.allocator, std.testing.io, tmp.dir, ref);
    }
}

test "a malformed line leaves the other entries readable, as git skips it" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "logs/refs/heads");
    const zero = &@as([40]u8, @splat('0'));
    const one = &@as([40]u8, @splat('1'));
    const two = &@as([40]u8, @splat('2'));
    try tmp.dir.writeFile(io, .{ .sub_path = "logs/refs/heads/main", .data = zero ++ " " ++ one ++ " A <a@b> 1 +0000\tfirst\n" ++
        "not an entry\n" ++
        one ++ " " ++ two ++ " A <a@b> 2 +0000\tsecond\n" });
    var log = try read(gpa, io, tmp.dir, "refs/heads/main", .sha1);
    defer log.deinit();
    try expect.equal(@as(usize, 2), log.entries.len);
    try std.testing.expectEqualStrings("second", log.entries[1].message);
    try expect.equal(@as(u32, 1), log.skipped);
}

test "a log line reads as git's show_one_reflog_ent reads it, and one it skips is skipped" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "logs/refs/heads");
    const zero = &@as([40]u8, @splat('0'));
    const one = &@as([40]u8, @splat('1'));
    const lead = zero ++ " " ++ one ++ " ";
    try tmp.dir.writeFile(io, .{ .sub_path = "logs/refs/heads/main", .data = lead ++ "A <a@b> 7 +0130\ttab\n" ++
        lead ++ "A <a@b> 8 -0200 no tab\n" ++
        lead ++ "A <a@b> 0 +0000\tzero time\n" ++
        lead ++ "A <a@b>  9 +0000\ttwo spaces\n" ++
        lead ++ "A <a@b> 9 0000\tno sign\n" ++
        lead ++ "A <a@b> 9 +000\tshort zone\n" ++
        lead ++ "A <a@b>9 +0000\tno space\n" ++
        lead ++ "A <a@b> 10 +0000\tno newline" });
    var log = try read(gpa, io, tmp.dir, "refs/heads/main", .sha1);
    defer log.deinit();
    // The spaces `strtoumax` skips before a number are skipped.
    try expect.equal(@as(usize, 3), log.entries.len);
    try std.testing.expectEqualStrings("tab", log.entries[0].message);
    try expect.equal(@as(i16, 90), log.entries[0].who.offset_minutes);
    try std.testing.expectEqualStrings("A", log.entries[0].who.name);
    try std.testing.expectEqualStrings(" no tab", log.entries[1].message);
    try expect.equal(@as(i16, -120), log.entries[1].who.offset_minutes);
    try std.testing.expectEqualStrings("two spaces", log.entries[2].message);
    try expect.equal(@as(i64, 9), log.entries[2].who.when_secs);
}

test "the policy decides which refs get a log" {
    try std.testing.expect(shouldLog(.standard, "refs/heads/main", false));
    try std.testing.expect(!shouldLog(.standard, "refs/tags/v1", false));
    try std.testing.expect(shouldLog(.standard, "refs/tags/v1", true));
    try std.testing.expect(shouldLog(.always, "refs/tags/v1", false));
    try std.testing.expect(!shouldLog(.existing_only, "refs/heads/main", false));
    try std.testing.expect(shouldLog(.existing_only, "refs/heads/main", true));
    try std.testing.expect(!shouldLog(.never, "HEAD", true));
}

test "fuzz: any bytes are entries or a named error" {
    try shakedown.check(std.testing.allocator, {}, fuzzLog, .{});
}

fn fuzzLog(_: void, case: *shakedown.Case) anyerror!void {
    const gpa = std.testing.allocator;
    var scratch: [1024]u8 = undefined;
    const input = scratch[0..shakedown.gen.intRange(case.source, usize, 0, scratch.len)];
    case.source.bytes(input);
    var lines = std.mem.splitScalar(u8, input, '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        _ = parseLine(line, .sha1);
    }
    _ = gpa;
}

test "a log message is collapsed the way git collapses it" {
    const gpa = std.testing.allocator;
    const out = try normalizeMessage(gpa, "  commit:  first\tline\n\nmore  \n");
    defer gpa.free(out);
    try std.testing.expectEqualStrings("commit: first line more", out);
}

/// All errors reported by this namespace.
pub const Error = AppendError || ReadError || ExpireError || CreateError || DeleteError || Allocator.Error || Self.ReadError;
