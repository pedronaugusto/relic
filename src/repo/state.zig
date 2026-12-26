//! The state files an operation keeps in the git directory while it is
//! under way (`MERGE_MSG`, `rebase-merge/`, `sequencer/`, `BISECT_LOG`, …):
//! one owner for writing, reading and removing them.

const Self = @This();

const builtin = @import("builtin");
const std = @import("std");
const expect = @import("shakedown").expect;
const aegis = @import("aegis");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const fs = @import("../fs/fs.zig");
const quote = @import("../text.zig").quote;
const shakedown = @import("shakedown");
const io_mod = @import("../testing/io.zig");
const hash = @import("../hash/hash.zig");

/// All errors reported by this namespace.
pub const Error = fs.AtomicWriteError || Io.Dir.CreateDirPathError || Io.Dir.DeleteFileError;

/// Errors from `append`.
pub const AppendError = Io.File.OpenError || fs.AppendLinesError;

/// Replace the state file `sub_path` under `dir` with `bytes`, making the
/// directories above it. State files are written unsynced, as git writes
/// them.
pub fn write(io: Io, dir: Io.Dir, sub_path: []const u8, bytes: []const u8) Self.Error!void {
    if (std.Io.Dir.path.dirnamePosix(sub_path)) |parent| {
        dir.createDirPath(io, parent) catch |err| switch (err) {
            error.PathAlreadyExists => {},
            else => |e| return e,
        };
    }
    try fs.atomicWrite(io, dir, sub_path, bytes, .{ .prefix = ".relic-", .sync = .none });
}

/// `write`, and the file and the names that lead to it below `dir` durable
/// when it returns, unless `sync` is `none`: for a state file that alone
/// names work about to be reset.
pub fn writeSynced(io: Io, dir: Io.Dir, sub_path: []const u8, bytes: []const u8, sync: fs.Sync) Self.Error!void {
    if (sync == .none) return write(io, dir, sub_path, bytes);
    if (std.Io.Dir.path.dirnamePosix(sub_path)) |parent| try dir.createDirPath(io, parent);
    try fs.atomicWrite(io, dir, sub_path, bytes, .{ .prefix = ".relic-", .sync = sync });
    var above: ?[]const u8 = sub_path;
    while (above) |path| {
        above = std.Io.Dir.path.dirnamePosix(path);
        try fs.syncDirectory(io, dir, above orelse ".");
    }
}

/// Add `lines` to the end of the state file `sub_path` under `dir`, made
/// when it is missing, as git appends to its logs. Of what is there only the
/// last byte is read, and an append that fails takes back what it wrote.
pub fn append(io: Io, dir: Io.Dir, sub_path: []const u8, lines: []const u8) AppendError!void {
    const file = try dir.createFile(io, sub_path, .{ .truncate = false, .read = true, .lock = .exclusive });
    defer file.close(io);
    try fs.appendLines(io, file, lines);
}

/// The state file `sub_path` under `dir`, or `null`. The bytes are the
/// caller's.
pub fn read(gpa: Allocator, io: Io, dir: Io.Dir, sub_path: []const u8) aegis.own.ReadFileError!?[]u8 {
    return fs.readFileAlloc(gpa, io, dir, sub_path, 64 << 20);
}

/// Remove the state file `sub_path` under `dir`, which need not exist.
pub fn remove(io: Io, dir: Io.Dir, sub_path: []const u8) Self.Error!void {
    dir.deleteFile(io, sub_path) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => {},
        else => |e| return e,
    };
}

/// Whether the state file or directory `sub_path` under `dir` is there. A
/// cancel that lands here is returned, before the caller decides on the
/// answer; any other failure to look reads as not there, as git's
/// `file_exists` reads it.
pub fn exists(io: Io, dir: Io.Dir, sub_path: []const u8) Io.Cancelable!bool {
    dir.access(io, sub_path, .{}) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => return false,
    };
    return true;
}

/// A one-line state file's value as git's `read_oneliner` takes it: one
/// `\n` off the end, and then one `\r`.
pub fn oneliner(bytes: []const u8) []const u8 {
    var v = bytes;
    if (v.len > 0 and v[v.len - 1] == '\n') {
        v = v[0 .. v.len - 1];
        if (v.len > 0 and v[v.len - 1] == '\r') v = v[0 .. v.len - 1];
    }
    return v;
}

/// An object name at the start of a state file's value, as git's
/// `get_oid_hex` reads it: the format's hex digits and whatever follows
/// them left unread. `null` where they are not all there.
pub fn oidHex(format: hash.Kind, text: []const u8) ?hash.Oid {
    const n = format.hexLen();
    if (text.len < n) return null;
    return hash.Oid.parse(format, text[0..n]) catch null;
}

/// The author an operation stopped with, as `rebase-merge/author-script` and
/// `rebase-apply/author-script` keep it: `GIT_AUTHOR_NAME`,
/// `GIT_AUTHOR_EMAIL` and `GIT_AUTHOR_DATE`, each single-quoted on its own
/// line. The date is as written: `@<seconds> <zone>` where rebase wrote it,
/// the mail's own date where `am` did, for git's `parse_date` to read.
pub const AuthorScript = struct {
    name: []const u8,
    email: []const u8,
    date: []const u8,

    /// The file is not one git reads: `read_author_script` refuses it.
    pub const ParseError = error{MalformedState} || Allocator.Error;

    /// git's `read_author_script` over `parse_key_value_squoted`, as strict
    /// as git is: the text as a C string, each `KEY=` up to the first `=`
    /// left in it (a blank line folds into the next key, which is then
    /// unknown), the value to the line's end one single-quoted word, each
    /// of the three exactly once and nothing else. What it returns is
    /// `arena`'s.
    pub fn parse(arena: Allocator, text_in: []const u8) ParseError!AuthorScript {
        var buf = text_in[0 .. std.mem.findScalar(u8, text_in, 0) orelse text_in.len];
        var found: [3]?[]const u8 = .{ null, null, null };
        const keys = [_][]const u8{ "GIT_AUTHOR_NAME", "GIT_AUTHOR_EMAIL", "GIT_AUTHOR_DATE" };
        while (buf.len > 0) {
            const eq = std.mem.findScalar(u8, buf, '=') orelse return error.MalformedState;
            const nl = std.mem.findScalarPos(u8, buf, eq, '\n') orelse buf.len;
            const key = buf[0..eq];
            const value = (try quote.sqDequote(arena, buf[eq + 1 .. nl])) orelse return error.MalformedState;
            buf = buf[@min(nl + 1, buf.len)..];
            const slot = for (keys, 0..) |k, i| {
                if (std.mem.eql(u8, key, k)) break i;
            } else return error.MalformedState;
            if (found[slot] != null) return error.MalformedState;
            found[slot] = value;
        }
        return .{
            .name = found[0] orelse return error.MalformedState,
            .email = found[1] orelse return error.MalformedState,
            .date = found[2] orelse return error.MalformedState,
        };
    }
};

test "an author script reads as git's read_author_script reads it, and is refused where git refuses it" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const ok = try AuthorScript.parse(a, "GIT_AUTHOR_NAME='A O'\\''Neil'\nGIT_AUTHOR_EMAIL='a@b'\nGIT_AUTHOR_DATE='@1700000000 +0100'\n");
    try std.testing.expectEqualStrings("A O'Neil", ok.name);
    try std.testing.expectEqualStrings("a@b", ok.email);
    try std.testing.expectEqualStrings("@1700000000 +0100", ok.date);
    // any order; no newline at the end
    const reordered = try AuthorScript.parse(a, "GIT_AUTHOR_DATE='Mon, 1 Jan 2024 10:00:00 +0000'\nGIT_AUTHOR_EMAIL='a@b'\nGIT_AUTHOR_NAME='A'");
    try std.testing.expectEqualStrings("Mon, 1 Jan 2024 10:00:00 +0000", reordered.date);
    for ([_][]const u8{
        "GIT_AUTHOR_NAME='A'\nGIT_AUTHOR_EMAIL='a@b'\n",
        "GIT_AUTHOR_NAME='A'\nGIT_AUTHOR_NAME='B'\nGIT_AUTHOR_EMAIL='a@b'\nGIT_AUTHOR_DATE='@1 +0000'\n",
        "GIT_AUTHOR_NAME='A'\nGIT_AUTHOR_EMAIL='a@b'\nGIT_AUTHOR_DATE='@1 +0000'\nGIT_COMMITTER_NAME='C'\n",
        "GIT_AUTHOR_NAME='A'\n\nGIT_AUTHOR_EMAIL='a@b'\nGIT_AUTHOR_DATE='@1 +0000'\n",
        "GIT_AUTHOR_NAME='A'\nGIT_AUTHOR_EMAIL='a@b'\nGIT_AUTHOR_DATE='@1 +0000'\n\n",
        "GIT_AUTHOR_NAME=A\nGIT_AUTHOR_EMAIL='a@b'\nGIT_AUTHOR_DATE='@1 +0000'\n",
        "GIT_AUTHOR_NAME='A' \nGIT_AUTHOR_EMAIL='a@b'\nGIT_AUTHOR_DATE='@1 +0000'\n",
    }) |bad| try expect.failure(error.MalformedState, AuthorScript.parse(a, bad));
}

test "fuzz: any bytes are an author script or a named error" {
    try shakedown.check(std.testing.allocator, {}, fuzzAuthorScript, .{});
}

fn fuzzAuthorScript(_: void, case: *shakedown.Case) anyerror!void {
    var input: [256]u8 = undefined;
    const text = input[0..shakedown.gen.intRange(case.source, usize, 0, input.len)];
    case.source.bytes(text);
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    _ = AuthorScript.parse(arena.allocator(), text) catch |err| switch (err) {
        error.MalformedState => return,
        error.OutOfMemory => return err,
    };
}

test "a one-line state file reads as read_oneliner and get_oid_hex read it" {
    try std.testing.expectEqualStrings("a", oneliner("a\r\n"));
    try std.testing.expectEqualStrings("a\n", oneliner("a\n\n"));
    try std.testing.expectEqualStrings("a\r", oneliner("a\r"));
    try std.testing.expectEqualStrings(" a ", oneliner(" a \n"));
    const hex = "1234567890123456789012345678901234567890";
    try std.testing.expect(oidHex(.sha1, hex ++ " trailing") != null);
    try std.testing.expect(oidHex(.sha1, hex[0..39]) == null);
    try std.testing.expect(oidHex(.sha1, " " ++ hex) == null);
}

test "an append that fails takes back what it wrote though the task is canceled" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "LOG", .data = "first\n" });
    // The disk takes three bytes and then no more, and the cancel comes as
    // they are taken back.
    const plan = [_]shakedown.IoPlan.Entry{
        .{ .at = .{ .nth = .{ .call = .fileWritePositional, .n = 1 } }, .fault = .{ .short = 3 }, .times = 1 },
        .{ .at = .{ .nth = .{ .call = .fileWritePositional, .n = 2 } }, .fault = .{ .fail = error.NoSpaceLeft }, .times = 1 },
        .{ .at = .{ .nth = .{ .call = .fileSetLength, .n = 1 } }, .fault = .cancel, .times = 1 },
    };
    const faults = try shakedown.FaultIo.init(gpa, std.testing.io, .{ .plan = &plan });
    defer faults.deinit();
    try expect.failure(error.NoSpaceLeft, append(faults.io(), tmp.dir, "LOG", "second\n"));
    try expect.equal(@as(u64, 1), faults.count(.fileSetLength));
    const held = (try read(gpa, std.testing.io, tmp.dir, "LOG")).?;
    defer gpa.free(held);
    try std.testing.expectEqualStrings("first\n", held);
}

test "an append writes only what it adds, and a failed one adds nothing" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const faults = try shakedown.FaultIo.init(gpa, std.testing.io, .{ .trace = .all });
    defer faults.deinit();
    const io = faults.io();
    try append(io, tmp.dir, "LOG", "first\n");
    const long = try gpa.alloc(u8, 1 << 20);
    defer gpa.free(long);
    @memset(long, 'x');
    long[long.len - 1] = '\n';
    try append(io, tmp.dir, "LOG", long);
    faults.reset();
    try append(io, tmp.dir, "LOG", "last\n");
    try expect.equal(@as(u64, "last\n".len), io_mod.moved(faults, .fileWritePositional));
    // Whether the last line was whole, on the handle the write uses.
    try expect.equal(@as(u64, 1), io_mod.moved(faults, .fileReadPositional));
    try expect.equal(@as(u64, 1), faults.count(.dirCreateFile));
    try expect.equal(@as(u64, 0), faults.count(.dirOpenFile));

    const plan = [_]shakedown.IoPlan.Entry{.{ .at = .{ .nth = .{ .call = .fileWritePositional, .n = 1 } }, .fault = .{ .fail = error.NoSpaceLeft } }};
    try faults.setPlan(&plan);
    try expect.failure(error.NoSpaceLeft, append(io, tmp.dir, "LOG", "lost\n"));
    const held = (try read(gpa, std.testing.io, tmp.dir, "LOG")).?;
    defer gpa.free(held);
    try expect.equal("first\n".len + long.len + "last\n".len, held.len);
    try std.testing.expect(std.mem.endsWith(u8, held, "x\nlast\n"));

    // After a line cut short, one write adds its newline and the new line;
    // on Windows two, where std writes one slice at a call.
    try faults.setPlan(&.{});
    try tmp.dir.writeFile(io, .{ .sub_path = "CUT", .data = "whole\ncu" });
    faults.reset();
    try append(io, tmp.dir, "CUT", "last\n");
    try expect.equal(@as(u64, if (builtin.target.os.tag == .windows) 2 else 1), faults.count(.fileWritePositional));
    const cut = (try read(gpa, std.testing.io, tmp.dir, "CUT")).?;
    defer gpa.free(cut);
    try std.testing.expectEqualStrings("whole\ncu\nlast\n", cut);
}
