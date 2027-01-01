//! `check` against `git lfs fsck`: the same faults, named by both.

const std = @import("std");
const Io = std.Io;

const core = @import("relic_core");
const repo_mod = core.repo;
const lfsfsck = @import("fsck.zig");
const testgit = @import("../testing/git.zig");
const testlfs = @import("../testing/lfs.zig");

const testing = std.testing;

/// Commit `bytes` at `path` as they are, past every filter.
fn put(gpa: std.mem.Allocator, io: Io, r: *testgit.Repo, path: []const u8, bytes: []const u8) !void {
    const named = try r.runInput(io, &.{ "hash-object", "-w", "--stdin" }, bytes);
    defer gpa.free(named);
    const info = try gpa.print("100644,{s},{s}", .{ std.mem.trimEnd(u8, named, "\r\n"), path });
    defer gpa.free(info);
    try r.exec(io, &.{ "update-index", "--add", "--cacheinfo", info });
}

fn pointerTo(gpa: std.mem.Allocator, content: []const u8, size: usize, end: []const u8) ![]u8 {
    return gpa.print("version https://git-lfs.github.com/spec/v1\noid sha256:{s}\nsize {d}\n{s}", .{ &testlfs.sha256Hex(content), size, end });
}

/// Put `content` into the store under the name of `name_of`.
fn store(gpa: std.mem.Allocator, io: Io, r: *testgit.Repo, name_of: []const u8, content: []const u8) !void {
    const oid = testlfs.sha256Hex(name_of);
    const path = try gpa.print(".git/lfs/objects/{s}/{s}/{s}", .{ oid[0..2], oid[2..4], &oid });
    defer gpa.free(path);
    try r.writeFile(io, path, content);
}

test "each fault is found, and what git-lfs finds with it" {
    const gpa = testing.allocator;
    const io = testing.io;
    var r = try testgit.Repo.init(gpa, io, &.{});
    defer r.deinit();
    try testlfs.requireGitLfs(gpa, io, &r.isolated.?);
    try put(gpa, io, &r, ".gitattributes", "*.dat filter=lfs -text\n");
    // An empty store holds nothing wrong.
    try r.exec(io, &.{ "commit", "-q", "-m", "attributes" });
    var repo = try repo_mod.Repository.open(gpa, io, r.dir, .{});
    defer repo.deinit(io);
    {
        var report = try lfsfsck.check(gpa, io, &repo, .{});
        defer report.deinit();
        try testing.expect(report.ok());
        gpa.free(try testlfs.git(gpa, io, r.dir, &r.isolated.?, &.{ "lfs", "fsck" }, true));
    }

    const files = [_]struct { path: []const u8, of: []const u8, size: usize, end: []const u8 = "" }{
        .{ .path = "corrupt.dat", .of = "hello", .size = 5 },
        .{ .path = "good.dat", .of = "good", .size = 4 },
        .{ .path = "loose.dat", .of = "good", .size = 4, .end = "\n" },
        // Not one the attributes give to LFS: only its object is checked.
        .{ .path = "loose.txt", .of = "good", .size = 4, .end = "\n\n" },
        .{ .path = "missing.dat", .of = "missing", .size = 7 },
        .{ .path = "size.dat", .of = "sized", .size = 9 },
    };
    for (files) |file| {
        const text = try pointerTo(gpa, file.of, file.size, file.end);
        defer gpa.free(text);
        try put(gpa, io, &r, file.path, text);
    }
    try put(gpa, io, &r, "empty.dat", "");
    try put(gpa, io, &r, "raw.dat", "content of its own");
    try put(gpa, io, &r, "raw.txt", "content of its own");
    // Under its own attributes the directory's files are not LFS's.
    try put(gpa, io, &r, "own/.gitattributes", "*.dat -filter\n");
    try put(gpa, io, &r, "own/raw.dat", "content of its own");
    try r.exec(io, &.{ "commit", "-q", "-m", "faults" });
    try store(gpa, io, &r, "hello", "hellO");
    try store(gpa, io, &r, "good", "good");
    try store(gpa, io, &r, "sized", "sized");
    // The index's own object is looked for too.
    const staged = try pointerTo(gpa, "staged", 6, "");
    defer gpa.free(staged);
    try put(gpa, io, &r, "staged.dat", staged);

    const Kind = std.meta.Tag(lfsfsck.Problem);
    const want = [_]struct { Kind, []const u8 }{
        .{ .corrupt, "corrupt.dat" },
        .{ .missing, "missing.dat" },
        .{ .wrong_size, "size.dat" },
        .{ .missing, "staged.dat" },
        .{ .not_canonical, "loose.dat" },
        .{ .not_a_pointer, "raw.dat" },
    };
    for ([_]bool{ false, true }) |move| {
        var report = try lfsfsck.check(gpa, io, &repo, .{ .move_corrupt = move });
        defer report.deinit();
        try testing.expectEqual(5, report.objects);
        try testing.expectEqual(want.len, report.problems.len);
        for (want, report.problems) |expected, problem| {
            try testing.expectEqual(expected[0], std.meta.activeTag(problem));
            const path = switch (problem) {
                .missing => |object| object.path,
                inline .unreadable, .wrong_size => |found| found.object.path,
                .corrupt => |found| path: {
                    try testing.expectEqual(move, found.moved);
                    break :path found.object.path;
                },
                .not_a_pointer, .not_canonical => |file| file.path,
            };
            try testing.expectEqualStrings(expected[1], path);
        }
        if (!move) {
            const said = try theirReport(gpa, io, &r);
            defer gpa.free(said);
            for ([_][]const u8{ "corruptObject: corrupt.dat", "openError: missing.dat", "openError: staged.dat", "nonCanonicalPointer", "unexpectedGitObject: \"raw.dat\"" }) |line| {
                if (std.mem.find(u8, said, line) != null) continue;
                std.debug.print("git-lfs does not say {s}:\n{s}\n", .{ line, said });
                return error.TestUnexpectedResult;
            }
            for ([_][]const u8{ "good.dat", "empty.dat", "own/raw.dat", "raw.txt", "size.dat" }) |path| try testing.expect(std.mem.find(u8, said, path) == null);
        }
    }

    // Moved aside, the object is missing, and its bytes are kept.
    var report = try lfsfsck.check(gpa, io, &repo, .{ .pointers = false });
    defer report.deinit();
    try testing.expectEqual(Kind.missing, std.meta.activeTag(report.problems[0]));
    const bad = try gpa.print(".git/lfs/bad/{s}", .{&testlfs.sha256Hex("hello")});
    defer gpa.free(bad);
    const kept = try r.readFile(io, bad);
    defer gpa.free(kept);
    try testing.expectEqualStrings("hellO", kept);
}

/// What `git lfs fsck --dry-run` prints; it exits with 1, having found
/// something.
fn theirReport(gpa: std.mem.Allocator, io: Io, r: *testgit.Repo) ![]u8 {
    const program = core.process.program;
    var root_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try r.dir.realPath(io, &root_buf)];
    var outcome = try program.run(gpa, io, .{ .environ = &r.isolated.? }, .{ .argv = &.{ "git", "lfs", "fsck", "--dry-run" }, .cwd = .{ .path = root } }, .{});
    defer outcome.deinit(gpa);
    try testgit.expectRefusal(outcome.term, outcome.stderr);
    return std.mem.concat(gpa, u8, &.{ outcome.stdout, outcome.stderr });
}

test "a path that is not fetched has no object to miss, and its pointer is checked" {
    const gpa = testing.allocator;
    const io = testing.io;
    var r = try testgit.Repo.init(gpa, io, &.{});
    defer r.deinit();
    try put(gpa, io, &r, ".gitattributes", "*.dat filter=lfs -text\n");
    const text = try pointerTo(gpa, "elsewhere", 9, "\n");
    defer gpa.free(text);
    try put(gpa, io, &r, "a.dat", text);
    try r.exec(io, &.{ "commit", "-q", "-m", "one" });
    try r.exec(io, &.{ "config", "lfs.fetchexclude", "a.dat" });
    var repo = try repo_mod.Repository.open(gpa, io, r.dir, .{});
    defer repo.deinit(io);
    var report = try lfsfsck.check(gpa, io, &repo, .{});
    defer report.deinit();
    try testing.expectEqual(0, report.objects);
    try testing.expectEqual(1, report.problems.len);
    try testing.expectEqualStrings("a.dat", report.problems[0].not_canonical.path);
}
