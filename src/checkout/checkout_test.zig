//! The working tree against the real git: the same bytes in, the same tree
//! out, and a working tree git calls clean.

const std = @import("std");
const expect = @import("shakedown").expect;
const repo_mod = @import("../repo/repo.zig");
const path_mod = @import("../names.zig").path;
const shakedown = @import("shakedown");
const repeat = @import("shakedown").corpus.repeat;
const builtin = @import("builtin");
const Io = std.Io;

const testgit = @import("../testing/git.zig");
const hash = @import("../hash/hash.zig");
const object = @import("../object/object.zig");
const odb_mod = @import("../odb/odb.zig");
const index_mod = @import("../index/index.zig");
const worktree = @import("checkout.zig");
const convert = @import("convert.zig");
const ignore = @import("../patterns.zig").ignore;
const attributes = @import("../patterns.zig").attributes;
const fs = @import("../fs/fs.zig");
const sparse = @import("../patterns.zig").sparse;
const pathspec = @import("../patterns.zig").pathspec;
const order = @import("../text.zig").order;

const Oid = hash.Oid;

const Harness = struct {
    repo: testgit.Repo,
    git_dir: Io.Dir,
    db: odb_mod.Odb,
    index: index_mod.Index,
    rules: ignore.Stack,
    attrs: attributes.Attrs,

    fn init(gpa: std.mem.Allocator, io: Io, extra: []const []const u8) !Harness {
        var repo = try testgit.Repo.init(gpa, io, extra);
        errdefer repo.deinit();
        const git_dir = try repo.gitDir(io);
        var db = try odb_mod.Odb.open(gpa, io, git_dir, .sha1, .{});
        errdefer db.deinit(io);
        const index = index_mod.Index.initEmpty(gpa, .sha1);
        return .{
            .repo = repo,
            .git_dir = git_dir,
            .db = db,
            .index = index,
            .rules = ignore.init(gpa, .{}),
            .attrs = try attributes.Attrs.init(gpa, .{ .case_fold = false }),
        };
    }

    fn deinit(h: *Harness, io: Io) void {
        h.attrs.deinit();
        h.rules.deinit();
        h.index.deinit();
        h.db.deinit(io);
        h.git_dir.close(io);
        h.repo.deinit();
        h.* = undefined;
    }

    fn reload(h: *Harness, gpa: std.mem.Allocator, io: Io) !void {
        h.index.deinit();
        h.index = try index_mod.Index.read(gpa, io, h.git_dir, "index", .{ .git_dir = .of(h.git_dir), .kind = .sha1, .timestamp_resolution = .nanosecond });
    }

    fn worktreeRules(h: *Harness) worktree.Rules {
        return .folder(&h.rules, &h.attrs, .{ .without = &.{} });
    }
};

test "addAll then writeTree equals git add -A and git write-tree" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var h = try Harness.init(gpa, io, &.{});
    defer h.deinit(io);

    // A shape with nesting, an executable, a symlink and names that test
    // git's tree sort rule.
    try h.repo.writeFile(io, "a.c", "int main(void) { return 0; }\n");
    try h.repo.writeFile(io, "a/b.c", "nested\n");
    try h.repo.writeFile(io, "a0", "after the tree\n");
    try h.repo.writeFile(io, "deep/one/two/three.txt", "deep\n");
    try h.repo.writeFile(io, "run.sh", "#!/bin/sh\necho hi\n");
    // Neither an executable bit nor a symlink is a thing a Windows working
    // tree has: there is no POSIX mode, and a link needs a privilege the
    // runner does not hand out. git turns `core.fileMode` and
    // `core.symlinks` off there for the same reason. The two entries are
    // left out of the shape rather than asserted, and everything else in
    // the tree is compared as it is everywhere else.
    const has_exec_bit = Io.File.Permissions.has_executable_bit;
    if (has_exec_bit) {
        try h.repo.dir.setFilePermissions(io, "run.sh", @fromBackingInt(@intCast(@as(std.posix.mode_t, 0o755))), .{});
    }
    var has_link = true;
    h.repo.dir.symLink(io, "a.c", "link.c", .{}) catch {
        has_link = false;
    };
    try h.repo.writeFile(io, ".gitignore", "*.log\n");
    try h.repo.writeFile(io, "skip.log", "ignored\n");

    const outcome = try worktree.addAll(gpa, io, h.repo.dir, .{ .index = &h.index, .db = &h.db }, .{
        .rules = h.worktreeRules(),
        .programs = null,
    });
    try std.testing.expect(outcome.added >= 6);

    const tree = try worktree.writeTree(gpa, io, &h.index, &h.db);
    var hex: [hash.max_hex_len]u8 = undefined;
    const ours = try gpa.dupe(u8, tree.hex(&hex));
    defer gpa.free(ours);

    try h.repo.exec(io, &.{ "add", "-A" });
    const theirs = try h.repo.line(io, &.{"write-tree"});
    defer gpa.free(theirs);
    try std.testing.expectEqualStrings(theirs, ours);

    // The ignored file is in neither.
    const listed = try h.repo.run(io, &.{"ls-files"});
    defer gpa.free(listed);
    try std.testing.expect(std.mem.find(u8, listed, "skip.log") == null);
    try std.testing.expect(h.index.find("skip.log") == null);
    if (has_link) try std.testing.expect(h.index.find("link.c").?.mode == .symlink);
    if (has_exec_bit) try std.testing.expect(h.index.find("run.sh").?.mode == .exec);

    // And git reads the index this wrote back to the same entries.
    try h.index.write(io, h.git_dir, "index", .{ .lock = .{ .sync = .per_file } });
    const after = try h.repo.run(io, &.{ "ls-files", "-s" });
    defer gpa.free(after);
    const before = try h.repo.run(io, &.{ "ls-files", "-s" });
    defer gpa.free(before);
    try std.testing.expectEqualStrings(before, after);
    try h.repo.exec(io, &.{ "fsck", "--no-progress", "--no-dangling" });
}

// POSIX read bits are not Windows ACLs: taking them away on Windows does
// not make a file unreadable. These fixtures skip there, and under root,
// whose permission to read survives chmod(000).
fn makeUnreadable(io: Io, dir: Io.Dir, path: []const u8) !struct { err: Io.File.OpenError } {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    try dir.setFilePermissions(io, path, @fromBackingInt(@intCast(@as(std.posix.mode_t, 0))), .{});
    if (dir.openFile(io, path, .{})) |file| {
        file.close(io);
        return error.SkipZigTest;
    } else |err| switch (err) {
        error.AccessDenied, error.PermissionDenied => return .{ .err = err },
        else => return err,
    }
}

test "ignore-errors reports unreadable files, keeps their entries and stages the rest as git does" {
    // Windows needs ACL changes, not chmod, to deny reading a file.
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    for ([_]worktree.NewBlobs{ .loose, .pack }) |new_blobs| {
        var h = try Harness.init(gpa, io, &.{});
        defer h.deinit(io);
        try h.repo.writeFile(io, "a-unreadable", "old\n");
        _ = try worktree.addAll(gpa, io, h.repo.dir, .{ .index = &h.index, .db = &h.db }, .{ .rules = .folder(null, null, .{ .without = &.{} }), .programs = null });
        const old = h.index.find("a-unreadable").?.*;
        try h.index.write(io, h.git_dir, "index", .{ .lock = .{ .sync = .per_file } });

        try h.repo.writeFile(io, "a-unreadable", "changed and unreadable\n");
        try h.repo.writeFile(io, "b/new-unreadable", "also unreadable\n");
        try h.repo.writeFile(io, "0-good", "before\n");
        try h.repo.writeFile(io, "z-good", "after\n");
        const first_error = (try makeUnreadable(io, h.repo.dir, "a-unreadable")).err;
        defer h.repo.dir.setFilePermissions(io, "a-unreadable", .default_file, .{}) catch {};
        const second_error = (try makeUnreadable(io, h.repo.dir, "b/new-unreadable")).err;
        defer h.repo.dir.setFilePermissions(io, "b/new-unreadable", .default_file, .{}) catch {};

        var report: worktree.AddErrorReport = .init(gpa);
        defer report.deinit();
        const outcome = try worktree.addAll(gpa, io, h.repo.dir, .{ .index = &h.index, .db = &h.db }, .{
            .rules = h.worktreeRules(),
            .new_blobs = new_blobs,
            .ignore_errors = true,
            .error_report = &report,
            .programs = null,
        });
        try expect.equal(@as(u32, 2), outcome.skipped_errors);
        try expect.equal(@as(u32, 2), outcome.added);
        try expect.equal(@as(u32, 0), outcome.removed);
        try expect.equal(@as(u32, 2), outcome.hashed);
        try expect.equal(@as(usize, 2), report.failures.items.len);
        try std.testing.expectEqualStrings("a-unreadable", report.failures.items[0].path);
        try expect.equal(first_error, report.failures.items[0].err);
        try std.testing.expectEqualStrings("b/new-unreadable", report.failures.items[1].path);
        try expect.equal(second_error, report.failures.items[1].err);
        try std.testing.expect(old.oid.eql(h.index.find("a-unreadable").?.oid));
        try std.testing.expectEqualDeep(old.stat, h.index.find("a-unreadable").?.stat);
        try std.testing.expect(h.index.find("b/new-unreadable") == null);
        try std.testing.expect(h.index.find("0-good") != null);
        try std.testing.expect(h.index.find("z-good") != null);
        // The bytes really reached the database, including when the rest
        // were put into one pack around the failed files.
        const blob = try h.db.read(io, h.index.find("z-good").?.oid);
        defer gpa.free(blob.bytes);
        try std.testing.expectEqualStrings("after\n", blob.bytes);

        h.repo.report_failures = false;
        try expect.failure(error.GitFailed, h.repo.exec(io, &.{ "add", "-A", "--ignore-errors" }));
        const theirs = try h.repo.line(io, &.{"write-tree"});
        defer gpa.free(theirs);
        const ours = try worktree.writeTree(gpa, io, &h.index, &h.db);
        var hex: [hash.max_hex_len]u8 = undefined;
        try std.testing.expectEqualStrings(theirs, ours.hex(&hex));
    }
}

test "without ignore-errors the first unreadable file stops add" {
    // Windows needs ACL changes, not chmod, to deny reading a file.
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var h = try Harness.init(gpa, io, &.{});
    defer h.deinit(io);
    try h.repo.writeFile(io, "a-unreadable", "cannot read\n");
    try h.repo.writeFile(io, "z-good", "would have been staged\n");
    const read_error = (try makeUnreadable(io, h.repo.dir, "a-unreadable")).err;
    defer h.repo.dir.setFilePermissions(io, "a-unreadable", .default_file, .{}) catch {};
    var report: worktree.AddErrorReport = .init(gpa);
    defer report.deinit();
    try expect.failure(read_error, worktree.addAll(gpa, io, h.repo.dir, .{ .index = &h.index, .db = &h.db }, .{
        .error_report = &report,
        .rules = .folder(null, null, .{ .without = &.{} }),
        .programs = null,
    }));
    try expect.equal(@as(usize, 0), report.failures.items.len);
    try std.testing.expect(h.index.find("a-unreadable") == null);
    try std.testing.expect(h.index.find("z-good") == null);
}

test "an add that stops part way leaves the index as it was, naming no object the pack it gave up was to hold" {
    // Windows needs ACL changes, not chmod, to deny reading a file.
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    for ([_]worktree.NewBlobs{ .loose, .pack }) |new_blobs| {
        var h = try Harness.init(gpa, io, &.{});
        defer h.deinit(io);
        const lib: Step = .{ .repository = "lib" };
        try lib.take(io, &h.repo);
        for ([_][]const u8{ "changed", "touched", "z-unreadable" }) |path| try h.repo.writeFile(io, path, "one\n");
        try h.repo.exec(io, &.{ "add", "-A" });
        try h.reload(gpa, io);
        const before = try gpa.dupe(index_mod.Entry, h.index.entries.items);
        defer gpa.free(before);

        const more: Step = .{ .commit = "lib" };
        try more.take(io, &h.repo);
        try h.repo.writeFile(io, "changed", "the second\n");
        try fs.setTimestamps(io, h.repo.dir, "touched", .{ .modify_timestamp = .{ .new = .{ .nanoseconds = 1_000_000_000 * std.time.ns_per_s } } });
        try h.repo.writeFile(io, "new", "new\n");
        try h.repo.writeFile(io, "z-unreadable", "cannot be read\n");
        const read_error = (try makeUnreadable(io, h.repo.dir, "z-unreadable")).err;
        defer h.repo.dir.setFilePermissions(io, "z-unreadable", .default_file, .{}) catch {};
        try expect.failure(read_error, worktree.addAll(gpa, io, h.repo.dir, .{ .index = &h.index, .db = &h.db }, .{ .new_blobs = new_blobs, .rules = .folder(null, null, .{ .without = &.{} }), .programs = null }));
        try expect.equal(before.len, h.index.entries.items.len);
        for (before, h.index.entries.items) |was, is| {
            try std.testing.expectEqualStrings(was.path, is.path);
            try std.testing.expect(was.oid.eql(is.oid));
            try expect.equal(was.stat, is.stat);
        }
    }
}

test "an add that meets a path the index does not take leaves the entries it has as they were" {
    // A link needs a privilege on Windows.
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var h = try Harness.init(gpa, io, &.{});
    defer h.deinit(io);
    try h.repo.writeFile(io, "changed", "one\n");
    try h.repo.exec(io, &.{ "add", "-A" });
    try h.reload(gpa, io);
    const before = h.index.find("changed").?.oid;
    try h.repo.writeFile(io, "changed", "the second\n");
    try h.repo.dir.symLink(io, "changed", ".gitmodules", .{});
    try expect.failure(error.UnsafePath, worktree.addAll(gpa, io, h.repo.dir, .{ .index = &h.index, .db = &h.db }, .{ .rules = h.worktreeRules(), .programs = null }));
    try expect.equal(@as(usize, 1), h.index.entries.items.len);
    try std.testing.expect(h.index.find("changed").?.oid.eql(before));
}

test "add.ignoreErrors and add.ignore-errors decide git add's default as git reads them" {
    // Windows needs ACL changes, not chmod, to deny reading a file.
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    const settings = [_][]const []const u8{
        &.{},
        &.{ "add.ignoreErrors", "true" },
        &.{ "add.ignore-errors", "yes" },
        &.{ "add.ignoreErrors", "false" },
        &.{ "add.ignoreErrors", "true", "add.ignore-errors", "false" },
        &.{ "add.ignore-errors", "false", "add.ignoreErrors", "on" },
    };
    for (settings) |pairs| {
        var repo = try testgit.Repo.init(gpa, io, &.{});
        defer repo.deinit();
        var at: usize = 0;
        while (at < pairs.len) : (at += 2) try repo.exec(io, &.{ "config", "--add", pairs[at], pairs[at + 1] });
        try repo.writeFile(io, "a-unreadable", "cannot read\n");
        try repo.writeFile(io, "z-good", "staged when errors are ignored\n");
        _ = try makeUnreadable(io, repo.dir, "a-unreadable");
        defer repo.dir.setFilePermissions(io, "a-unreadable", .default_file, .{}) catch {};
        repo.report_failures = false;
        var ran = try repo.capture(io, &.{ "add", "-A" });
        defer ran.deinit(gpa);
        // 1 where it went on past the file, 128 where it stopped there.
        try ran.expectEnd(&.{ 1, 128 });
        const listed = try repo.run(io, &.{ "ls-files", "z-good" });
        defer gpa.free(listed);

        var native = try repo_mod.Repository.open(gpa, io, repo.dir, .{});
        defer native.deinit(io);
        try expect.equal(listed.len != 0, try worktree.ignoreErrorsConfigured(native.configuration()));
    }
}

test "the stat shortcut means a warm addAll hashes nothing" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var h = try Harness.init(gpa, io, &.{});
    defer h.deinit(io);

    for (0..60) |i| {
        var buf: [64]u8 = undefined;
        const path = try std.mem.print(&buf, "d{d}/f{d}.txt", .{ i % 6, i });
        try h.repo.writeFile(io, path, "contents\n");
        // This fixture is deliberately non-racy. The clock can give the
        // file and index writes the same tick, even with subsecond times.
        try fs.setTimestamps(io, h.repo.dir, path, .{
            .modify_timestamp = .{ .new = .{ .nanoseconds = 1_000_000_000 * std.time.ns_per_s } },
        });
    }

    const cold = try worktree.addAll(gpa, io, h.repo.dir, .{ .index = &h.index, .db = &h.db }, .{ .rules = h.worktreeRules(), .programs = null });
    try expect.equal(@as(u32, 60), cold.added);
    try expect.equal(@as(u32, 60), cold.hashed);

    // Write and read back, so the index has a real modification time,
    // strictly later than the fixture files on any clock resolution.
    try h.index.write(io, h.git_dir, "index", .{ .lock = .{ .sync = .per_file } });
    try h.reload(gpa, io);

    const warm = try worktree.addAll(gpa, io, h.repo.dir, .{ .index = &h.index, .db = &h.db }, .{ .rules = h.worktreeRules(), .programs = null });
    try expect.equal(@as(u32, 0), warm.added);
    try expect.equal(@as(u32, 0), warm.modified);
    try expect.equal(@as(u32, 60), warm.unchanged);
    try expect.equal(@as(u32, 0), warm.hashed);
}

test "the racy rule notices a file rewritten inside one second" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var h = try Harness.init(gpa, io, &.{});
    defer h.deinit(io);

    // Same length, different content, written without waiting: the stat
    // alone cannot tell them apart.
    try h.repo.writeFile(io, "racy.txt", "AAAA\n");
    _ = try worktree.addAll(gpa, io, h.repo.dir, .{ .index = &h.index, .db = &h.db }, .{ .rules = h.worktreeRules(), .programs = null });
    try h.index.write(io, h.git_dir, "index", .{ .lock = .{ .sync = .per_file } });
    try h.reload(gpa, io);

    const before = h.index.find("racy.txt").?.oid;
    try h.repo.writeFile(io, "racy.txt", "BBBB\n");

    const outcome = try worktree.addAll(gpa, io, h.repo.dir, .{ .index = &h.index, .db = &h.db }, .{ .rules = h.worktreeRules(), .programs = null });
    const after = h.index.find("racy.txt").?.oid;
    try std.testing.expect(!before.eql(after));
    try expect.equal(@as(u32, 1), outcome.modified);

    const expected = hash.Hasher.object(.sha1, "blob", "BBBB\n");
    try std.testing.expect(after.eql(expected));
}

test "a racily clean entry is smudged on the way out only when its file changed, as git smudges" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var h = try Harness.init(gpa, io, &.{});
    defer h.deinit(io);

    try h.repo.writeFile(io, "same.txt", "AAAA\n");
    try h.repo.writeFile(io, "other.txt", "CCCC\n");
    _ = try worktree.addAll(gpa, io, h.repo.dir, .{ .index = &h.index, .db = &h.db }, .{ .rules = h.worktreeRules(), .programs = null });
    // Both entries racy: the index is dated to their own second.
    const same = h.index.find("same.txt").?.stat;
    h.index.racy_cutoff_sec = same.mtime_sec;
    h.index.racy_cutoff_nsec = same.mtime_nsec;
    try std.testing.expect(h.index.isRacy(h.index.find("same.txt").?.*));
    // other.txt rewritten with the same size and the same time: a stat
    // cannot tell, the content can.
    const other_stat = try statOf(io, h.repo.dir, "other.txt");
    try h.repo.writeFile(io, "other.txt", "DDDD\n");
    try fs.setTimestamps(io, h.repo.dir, "other.txt", .{ .modify_timestamp = .{ .new = .{ .nanoseconds = @as(i96, other_stat.mtime_sec) * std.time.ns_per_s + other_stat.mtime_nsec } } });

    var check: worktree.RacyCheck = .{ .gpa = gpa, .io = io, .wt = .of(h.repo.dir), .rules = h.worktreeRules() };
    try h.index.write(io, h.git_dir, "index", .{ .lock = .{ .sync = .per_file }, .format = .{ .racy = check.racy() } });
    var back = try index_mod.Index.read(gpa, io, h.git_dir, "index", .{ .git_dir = .of(h.git_dir), .kind = .sha1, .timestamp_resolution = .nanosecond });
    defer back.deinit();
    try expect.equal(@as(u64, 5), back.find("same.txt").?.stat.size);
    try expect.equal(@as(u64, 0), back.find("other.txt").?.stat.size);
    // The index just written is the cutoff now, as git's write takes it.
    try expect.equal(back.racy_cutoff_sec, h.index.racy_cutoff_sec);
    try expect.equal(back.racy_cutoff_nsec, h.index.racy_cutoff_nsec);

    // Without the check every racy entry is smudged.
    h.index.racy_cutoff_sec = same.mtime_sec;
    h.index.racy_cutoff_nsec = same.mtime_nsec;
    try h.index.write(io, h.git_dir, "index", .{ .lock = .{ .sync = .per_file } });
    var all = try index_mod.Index.read(gpa, io, h.git_dir, "index", .{ .git_dir = .of(h.git_dir), .kind = .sha1, .timestamp_resolution = .nanosecond });
    defer all.deinit();
    try expect.equal(@as(u64, 0), all.find("same.txt").?.stat.size);
}

test "a smudged entry matches no file, one emptied since among them, as git's racy check has it" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var h = try Harness.init(gpa, io, &.{});
    defer h.deinit(io);

    try h.repo.writeFile(io, "emptied.txt", "AAAA\n");
    try h.repo.writeFile(io, "empty.txt", "");
    _ = try worktree.addAll(gpa, io, h.repo.dir, .{ .index = &h.index, .db = &h.db }, .{ .rules = h.worktreeRules(), .programs = null });
    // Emptied within the tick it was staged in, then smudged by a write of
    // the index: the recorded stat is the empty file's own, and the index is
    // newer than both.
    try h.repo.writeFile(io, "emptied.txt", "");
    const entry = h.index.find("emptied.txt").?;
    entry.stat = try statOf(io, h.repo.dir, "emptied.txt");
    try expect.equal(@as(u32, 0), entry.stat.size);
    h.index.racy_cutoff_sec = entry.stat.mtime_sec + 10;
    try std.testing.expect(!h.index.isRacy(entry.*));

    // By the stat alone, and with the content read.
    for ([_]bool{ true, false }) |stat_only| {
        var options: worktree.StatusOptions = .{ .rules = h.worktreeRules(), .head_tree = null, .programs = null };
        if (stat_only) options.stat_only = .report;
        var status = try worktree.status(gpa, io, h.repo.dir, .{ .index = &h.index, .db = &h.db }, options);
        defer status.deinit();
        try expect.equal(worktree.Change.modified, status.find("emptied.txt").?.unstaged);
        // A file staged empty is its own entry's.
        if (status.find("empty.txt")) |empty| try expect.equal(worktree.Change.unmodified, empty.unstaged);
    }
    try std.testing.expect(try worktree.differsFromIndex(gpa, io, h.repo.dir, .{ .index = &h.index, .entry = entry.*, .programs = null }, h.worktreeRules()));

    const outcome = try worktree.addAll(gpa, io, h.repo.dir, .{ .index = &h.index, .db = &h.db }, .{ .rules = h.worktreeRules(), .programs = null });
    try expect.equal(@as(u32, 1), outcome.modified);
    try expect.equal(@as(u32, 1), outcome.unchanged);
    try std.testing.expect(h.index.find("emptied.txt").?.oid.eql(hash.Hasher.object(.sha1, "blob", "")));
}

test "an entry smudged as the index is written stays smudged in the index kept, so its file is looked at again" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    // The file rewritten with the same size, and cut to nothing, which is
    // the size a smudged entry has.
    for ([_][]const u8{ "BBBB\n", "" }) |now| {
        var h = try Harness.init(gpa, io, &.{});
        defer h.deinit(io);
        var rules = h.worktreeRules();
        // What moves is the content alone: the status-change time is not
        // for the caller to put back.
        rules.trust_ctime = false;
        try h.repo.writeFile(io, "f", "AAAA\n");
        _ = try worktree.addAll(gpa, io, h.repo.dir, .{ .index = &h.index, .db = &h.db }, .{ .rules = rules, .programs = null });
        // The entry racy: the index is dated to its own second.
        const added = h.index.find("f").?.stat;
        h.index.racy_cutoff_sec = added.mtime_sec;
        h.index.racy_cutoff_nsec = added.mtime_nsec;
        try h.repo.writeFile(io, "f", now);
        try fs.setTimestamps(io, h.repo.dir, "f", .{ .modify_timestamp = .{ .new = .{ .nanoseconds = @as(i96, added.mtime_sec) * std.time.ns_per_s + added.mtime_nsec } } });

        // Written twice, the second time long after the entry's second.
        try h.index.write(io, h.git_dir, "index", .{ .lock = .{ .sync = .per_file } });
        h.index.racy_cutoff_sec = added.mtime_sec + 10;
        try std.testing.expect(!h.index.isRacy(h.index.find("f").?.*));
        try h.index.write(io, h.git_dir, "index", .{ .lock = .{ .sync = .per_file } });
        var back = try index_mod.Index.read(gpa, io, h.git_dir, "index", .{ .git_dir = .of(h.git_dir), .kind = .sha1, .timestamp_resolution = .nanosecond });
        defer back.deinit();
        try expect.equal(@as(u64, 0), back.find("f").?.stat.size);

        h.index.racy_cutoff_sec = added.mtime_sec + 10;
        const outcome = try worktree.addAll(gpa, io, h.repo.dir, .{ .index = &h.index, .db = &h.db }, .{ .rules = rules, .programs = null });
        try expect.equal(@as(u32, 1), outcome.modified);
        try std.testing.expect(h.index.find("f").?.oid.eql(hash.Hasher.object(.sha1, "blob", now)));
    }
}

test "sparse checkout keeps a racily clean modified file" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var h = try Harness.init(gpa, io, &.{});
    defer h.deinit(io);

    try h.repo.writeFile(io, "outside.txt", "AAAA\n");
    _ = try worktree.addAll(gpa, io, h.repo.dir, .{ .index = &h.index, .db = &h.db }, .{ .rules = h.worktreeRules(), .programs = null });
    try h.index.write(io, h.git_dir, "index", .{ .lock = .{ .sync = .per_file } });
    try h.reload(gpa, io);

    try h.repo.writeFile(io, "outside.txt", "BBBB\n");
    const found = (try fs.statAt(io, h.repo.dir, "outside.txt")).?;
    // Model the ambiguous same-size, same-timestamp observation which the
    // racy-index rule requires callers to verify by content.
    h.index.find("outside.txt").?.stat = found.stat;
    h.index.racy_cutoff_sec = found.stat.mtime_sec;
    h.index.racy_cutoff_nsec = found.stat.mtime_nsec;

    var patterns = try sparse.Patterns.init(gpa, .{ .case_fold = false });
    defer patterns.deinit();
    const out = try worktree.applySparse(gpa, io, h.repo.dir, .{ .index = &h.index, .db = &h.db, .patterns = &patterns }, .{ .rules = .folder(null, null, .{ .without = &.{} }), .programs = null });

    try expect.equal(@as(u32, 1), out.kept_dirty);
    var buf: [16]u8 = undefined;
    try std.testing.expectEqualStrings("BBBB\n", try h.repo.dir.readFile(io, "outside.txt", &buf));
    try std.testing.expect(!h.index.find("outside.txt").?.skip_worktree);
}

test "a deletion is staged and the cache tree stays true" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var h = try Harness.init(gpa, io, &.{});
    defer h.deinit(io);

    try h.repo.writeFile(io, "keep.txt", "keep\n");
    try h.repo.writeFile(io, "dir/gone.txt", "gone\n");
    try h.repo.writeFile(io, "dir/stay.txt", "stay\n");
    _ = try worktree.addAll(gpa, io, h.repo.dir, .{ .index = &h.index, .db = &h.db }, .{ .rules = h.worktreeRules(), .programs = null });
    _ = try worktree.writeTree(gpa, io, &h.index, &h.db);

    try h.repo.dir.deleteFile(io, "dir/gone.txt");
    const outcome = try worktree.addAll(gpa, io, h.repo.dir, .{ .index = &h.index, .db = &h.db }, .{ .rules = h.worktreeRules(), .programs = null });
    try expect.equal(@as(u32, 1), outcome.removed);
    try std.testing.expect(h.index.find("dir/gone.txt") == null);

    const ours = try worktree.writeTree(gpa, io, &h.index, &h.db);
    var hex: [hash.max_hex_len]u8 = undefined;
    const ours_text = try gpa.dupe(u8, ours.hex(&hex));
    defer gpa.free(ours_text);

    try h.repo.exec(io, &.{ "add", "-A" });
    const theirs = try h.repo.line(io, &.{"write-tree"});
    defer gpa.free(theirs);
    try std.testing.expectEqualStrings(theirs, ours_text);
}

test "checkout sets the tree and leaves untracked and ignored files alone" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var h = try Harness.init(gpa, io, &.{});
    defer h.deinit(io);

    try h.repo.writeFile(io, "a.txt", "first\n");
    try h.repo.writeFile(io, "dir/b.txt", "second\n");
    try h.repo.writeFile(io, "gone.txt", "will go\n");
    try h.repo.exec(io, &.{ "add", "-A" });
    try h.repo.exec(io, &.{ "commit", "-q", "-m", "one" });
    const first_tree_text = try h.repo.line(io, &.{ "rev-parse", "HEAD^{tree}" });
    defer gpa.free(first_tree_text);
    const first_tree = try Oid.parse(.sha1, first_tree_text);

    try h.repo.writeFile(io, "a.txt", "second version\n");
    try h.repo.dir.deleteFile(io, "gone.txt");
    try h.repo.writeFile(io, "dir/c.txt", "new file\n");
    try h.repo.exec(io, &.{ "add", "-A" });
    try h.repo.exec(io, &.{ "commit", "-q", "-m", "two" });

    // Things checkout must not touch.
    try h.repo.writeFile(io, "untracked.txt", "mine\n");
    try h.repo.writeFile(io, ".gitignore", "*.log\n");
    try h.repo.writeFile(io, "build.log", "noise\n");

    try h.reload(gpa, io);
    const outcome = try worktree.checkout(gpa, io, h.repo.dir, .{ .index = &h.index, .db = &h.db, .tree = first_tree, .mode = .replace_staged }, .{
        .rules = h.worktreeRules(),
        .programs = null,
    });
    try std.testing.expect(outcome.written >= 2);
    try std.testing.expect(outcome.removed >= 1);

    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("first\n", try h.repo.dir.readFile(io, "a.txt", &buf));
    try std.testing.expectEqualStrings("will go\n", try h.repo.dir.readFile(io, "gone.txt", &buf));
    try expect.failure(error.FileNotFound, h.repo.dir.access(io, "dir/c.txt", .{}));
    try std.testing.expectEqualStrings("mine\n", try h.repo.dir.readFile(io, "untracked.txt", &buf));
    try std.testing.expectEqualStrings("noise\n", try h.repo.dir.readFile(io, "build.log", &buf));

    // The index this wrote describes exactly that tree, and git agrees.
    try h.index.write(io, h.git_dir, "index", .{ .lock = .{ .sync = .per_file } });
    const written = try h.repo.line(io, &.{"write-tree"});
    defer gpa.free(written);
    try std.testing.expectEqualStrings(first_tree_text, written);

    // And git calls the working tree clean against that tree.
    try h.repo.exec(io, &.{ "reset", "-q", "--soft", "HEAD~1" });
    const porcelain = try h.repo.run(io, &.{ "status", "--porcelain", "--untracked-files=no" });
    defer gpa.free(porcelain);
    try std.testing.expectEqualStrings("", porcelain);
}

test "the entries a checkout or a write of paths removes go in one pass over the index" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    // Twice the files, each other one removed: twice the entries moved.
    for ([_]usize{ 40, 80 }) |count| {
        var h = try Harness.init(gpa, io, &.{});
        defer h.deinit(io);
        const names = try gpa.alloc([8]u8, count);
        defer gpa.free(names);
        for (names, 0..) |*name, i| {
            _ = try std.mem.print(name, "d/f{d:0>5}", .{i});
            if (i % 2 == 0) try h.repo.writeFile(io, name, name);
        }
        const options: worktree.AddOptions = .{ .rules = h.worktreeRules(), .programs = null };
        _ = try worktree.addAll(gpa, io, h.repo.dir, .{ .index = &h.index, .db = &h.db }, options);
        const half = try worktree.writeTree(gpa, io, &h.index, &h.db);
        for (names, 0..) |*name, i| if (i % 2 == 1) try h.repo.writeFile(io, name, name);
        _ = try worktree.addAll(gpa, io, h.repo.dir, .{ .index = &h.index, .db = &h.db }, options);
        const full = try worktree.writeTree(gpa, io, &h.index, &h.db);

        var before = h.index.entries_moved;
        const out = try worktree.checkout(gpa, io, h.repo.dir, .{ .index = &h.index, .db = &h.db, .tree = half, .mode = .replace_staged }, .{ .rules = h.worktreeRules(), .programs = null });
        try expect.equal(@as(usize, count / 2), out.removed);
        try std.testing.expect(h.index.entries_moved - before <= count);
        try std.testing.expect((try worktree.writeTree(gpa, io, &h.index, &h.db)).eql(half));

        _ = try worktree.checkout(gpa, io, h.repo.dir, .{ .index = &h.index, .db = &h.db, .tree = full, .mode = .replace_staged }, .{ .rules = h.worktreeRules(), .programs = null });
        try expect.equal(count, h.index.entries.items.len);
        const writes = try gpa.alloc(worktree.PathWrite, count / 2);
        defer gpa.free(writes);
        // Last first: the paths are the caller's, in any order.
        for (writes, 0..) |*w, i| w.* = .{ .path = &names[count - 1 - 2 * i], .blob = null };
        before = h.index.entries_moved;
        const written = try worktree.writePaths(gpa, io, h.repo.dir, .{ .index = &h.index, .db = &h.db, .writes = writes }, .{ .rules = h.worktreeRules(), .programs = null });
        try expect.equal(@as(usize, count / 2), written.removed);
        try std.testing.expect(h.index.entries_moved - before <= count);
        try std.testing.expect((try worktree.writeTree(gpa, io, &h.index, &h.db)).eql(half));
    }
}

test "checkout replaces a tracked directory with a file" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var h = try Harness.init(gpa, io, &.{});
    defer h.deinit(io);

    try h.repo.writeFile(io, "a/child.txt", "old\n");
    try h.repo.exec(io, &.{ "add", "-A" });
    try h.repo.exec(io, &.{ "commit", "-q", "-m", "directory" });

    try h.repo.dir.deleteFile(io, "a/child.txt");
    try h.repo.dir.deleteDir(io, "a");
    try h.repo.writeFile(io, "a", "new file\n");
    try h.repo.exec(io, &.{ "add", "-A" });
    try h.repo.exec(io, &.{ "commit", "-q", "-m", "file" });
    const target_text = try h.repo.line(io, &.{ "rev-parse", "HEAD^{tree}" });
    defer gpa.free(target_text);
    const target = try Oid.parse(.sha1, target_text);

    try h.repo.exec(io, &.{ "reset", "-q", "--hard", "HEAD~1" });
    try h.reload(gpa, io);
    const out = try worktree.checkout(gpa, io, h.repo.dir, .{ .index = &h.index, .db = &h.db, .tree = target, .mode = .replace_staged }, .{ .rules = .folder(null, null, .{ .without = &.{} }), .programs = null });

    try expect.equal(@as(u32, 1), out.written);
    try expect.equal(@as(u32, 1), out.removed);
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("new file\n", try h.repo.dir.readFile(io, "a", &buf));
    try std.testing.expect(h.index.find("a/child.txt") == null);
    try std.testing.expect(h.index.find("a") != null);
}

test "checkout refuses a directory-to-file conflict before deleting tracked files" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var h = try Harness.init(gpa, io, &.{});
    defer h.deinit(io);

    try h.repo.writeFile(io, "a/child.txt", "tracked\n");
    try h.repo.exec(io, &.{ "add", "-A" });
    try h.repo.exec(io, &.{ "commit", "-q", "-m", "directory" });
    try h.repo.dir.deleteFile(io, "a/child.txt");
    try h.repo.dir.deleteDir(io, "a");
    try h.repo.writeFile(io, "a", "replacement\n");
    try h.repo.exec(io, &.{ "add", "-A" });
    try h.repo.exec(io, &.{ "commit", "-q", "-m", "file" });
    const target_text = try h.repo.line(io, &.{ "rev-parse", "HEAD^{tree}" });
    defer gpa.free(target_text);
    const target = try Oid.parse(.sha1, target_text);

    try h.repo.exec(io, &.{ "reset", "-q", "--hard", "HEAD~1" });
    try h.repo.writeFile(io, "a/mine.txt", "untracked\n");
    try h.reload(gpa, io);
    try expect.failure(
        error.UntrackedWouldBeOverwritten,
        worktree.checkout(gpa, io, h.repo.dir, .{ .index = &h.index, .db = &h.db, .tree = target, .mode = .replace_staged }, .{ .rules = .folder(null, null, .{ .without = &.{} }), .programs = null }),
    );

    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("tracked\n", try h.repo.dir.readFile(io, "a/child.txt", &buf));
    try std.testing.expectEqualStrings("untracked\n", try h.repo.dir.readFile(io, "a/mine.txt", &buf));
    try std.testing.expect(h.index.find("a/child.txt") != null);
}

test "status agrees with git on every path" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var h = try Harness.init(gpa, io, &.{});
    defer h.deinit(io);

    try h.repo.writeFile(io, "unchanged.txt", "same\n");
    try h.repo.writeFile(io, "modified.txt", "before\n");
    try h.repo.writeFile(io, "deleted.txt", "gone\n");
    try h.repo.writeFile(io, "staged.txt", "staged\n");
    try h.repo.exec(io, &.{ "add", "-A" });
    try h.repo.exec(io, &.{ "commit", "-q", "-m", "base" });

    try h.repo.writeFile(io, "modified.txt", "after\n");
    try h.repo.dir.deleteFile(io, "deleted.txt");
    try h.repo.writeFile(io, "staged.txt", "changed and staged\n");
    try h.repo.exec(io, &.{ "add", "staged.txt" });
    try h.repo.writeFile(io, "untracked.txt", "new\n");
    try h.repo.writeFile(io, ".gitignore", "*.log\n");
    try h.repo.writeFile(io, "noise.log", "ignored\n");
    try h.repo.exec(io, &.{ "add", ".gitignore" });

    try h.reload(gpa, io);
    try ignore.addDirectory(&h.rules, io, .{ .wt = .of(h.repo.dir), .behind = null }, "");
    const head_tree_text = try h.repo.line(io, &.{ "rev-parse", "HEAD^{tree}" });
    defer gpa.free(head_tree_text);

    var result = try worktree.status(gpa, io, h.repo.dir, .{ .index = &h.index, .db = &h.db }, .{
        .rules = h.worktreeRules(),
        .head_tree = try Oid.parse(.sha1, head_tree_text),
        .programs = null,
    });
    defer result.deinit();

    try expect.equal(worktree.Change.unmodified, result.find("modified.txt").?.staged);
    try expect.equal(worktree.Change.modified, result.find("modified.txt").?.unstaged);
    try expect.equal(worktree.Change.deleted, result.find("deleted.txt").?.unstaged);
    try expect.equal(worktree.Change.modified, result.find("staged.txt").?.staged);
    try expect.equal(worktree.Change.unmodified, result.find("staged.txt").?.unstaged);
    try expect.equal(worktree.Change.untracked, result.find("untracked.txt").?.unstaged);
    try expect.equal(worktree.Change.added, result.find(".gitignore").?.staged);
    try std.testing.expect(result.find("unchanged.txt") == null);
    try std.testing.expect(result.find("noise.log") == null);
    try std.testing.expect(!result.isClean());

    // Every path git reports is a path this reports, and the other way
    // round.
    const porcelain = try h.repo.run(io, &.{ "status", "--porcelain", "--untracked-files=all" });
    defer gpa.free(porcelain);
    var lines = std.mem.splitScalar(u8, porcelain, '\n');
    var counted: usize = 0;
    while (lines.next()) |line| {
        if (line.len < 4) continue;
        const path = line[3..];
        try std.testing.expect(result.find(path) != null);
        counted += 1;
    }
    try expect.equal(counted, result.entries.len);
}

test "list is the index's paths plus the untracked ones" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var h = try Harness.init(gpa, io, &.{});
    defer h.deinit(io);

    try h.repo.writeFile(io, "tracked.txt", "a\n");
    try h.repo.writeFile(io, "dir/tracked.txt", "b\n");
    try h.repo.exec(io, &.{ "add", "-A" });
    try h.repo.writeFile(io, "untracked.txt", "c\n");
    try h.repo.writeFile(io, ".gitignore", "*.log\n");
    try h.repo.writeFile(io, "x.log", "d\n");

    try h.reload(gpa, io);
    try ignore.addDirectory(&h.rules, io, .{ .wt = .of(h.repo.dir), .behind = null }, "");

    var listing = try worktree.list(gpa, io, h.repo.dir, .{ .index = &h.index, .db = &h.db }, h.worktreeRules());
    defer listing.deinit();

    const expected = try h.repo.run(io, &.{ "ls-files", "--cached", "--others", "--exclude-standard" });
    defer gpa.free(expected);

    var count: usize = 0;
    var lines = std.mem.splitScalar(u8, expected, '\n');
    while (lines.next()) |path| {
        if (path.len == 0) continue;
        var found = false;
        for (listing.paths) |ours| {
            if (std.mem.eql(u8, ours, path)) found = true;
        }
        if (!found) {
            std.debug.print("missing from list: {s}\n", .{path});
            return error.TestUnexpectedResult;
        }
        count += 1;
    }
    try expect.equal(count, listing.paths.len);
}

test "a conflicted path is neither staged as deleted nor untracked, to status and to list, as git has it" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var h = try Harness.init(gpa, io, &.{});
    defer h.deinit(io);
    try h.repo.writeFile(io, "both", "base\n");
    try h.repo.writeFile(io, "dir/gone", "base\n");
    try h.repo.exec(io, &.{ "add", "-A" });
    try h.repo.exec(io, &.{ "commit", "-q", "-m", "base" });
    try h.repo.exec(io, &.{ "checkout", "-q", "-b", "side" });
    try h.repo.writeFile(io, "both", "theirs\n");
    try h.repo.writeFile(io, "dir/gone", "theirs\n");
    try h.repo.writeFile(io, "added", "theirs\n");
    try h.repo.exec(io, &.{ "add", "-A" });
    try h.repo.exec(io, &.{ "commit", "-q", "-m", "theirs" });
    try h.repo.exec(io, &.{ "checkout", "-q", "main" });
    try h.repo.writeFile(io, "both", "ours\n");
    try h.repo.writeFile(io, "added", "ours\n");
    try h.repo.dir.deleteTree(io, "dir");
    try h.repo.exec(io, &.{ "add", "-A" });
    try h.repo.exec(io, &.{ "commit", "-q", "-m", "ours" });
    var merged = try h.repo.capture(io, &.{ "merge", "-q", "side" });
    defer merged.deinit(gpa);
    try std.testing.expect(merged.code != 0);
    try h.repo.writeFile(io, "mine", "untracked\n");

    try h.reload(gpa, io);
    var result = try worktree.status(gpa, io, h.repo.dir, .{ .index = &h.index, .db = &h.db }, .{
        .rules = h.worktreeRules(),
        .head_tree = try treeNamed(gpa, io, &h.repo, "HEAD"),
        .programs = null,
    });
    defer result.deinit();
    var ours: std.ArrayList(u8) = .empty;
    defer ours.deinit(gpa);
    for (result.entries) |entry| {
        try ours.print(gpa, "{s}{s}\n", .{ entry.path, if (entry.conflicted) " unmerged" else "" });
        if (!entry.conflicted) continue;
        try expect.equal(worktree.Change.unmodified, entry.staged);
        try expect.equal(worktree.Change.unmodified, entry.unstaged);
    }
    const porcelain = try h.repo.run(io, &.{ "status", "--porcelain=v2", "--untracked-files=all" });
    defer gpa.free(porcelain);
    var paths: std.ArrayList([]u8) = .empty;
    defer {
        for (paths.items) |path| gpa.free(path);
        paths.deinit(gpa);
    }
    var lines = std.mem.tokenizeScalar(u8, porcelain, '\n');
    while (lines.next()) |line| {
        const path = line[std.mem.findScalarLast(u8, line, ' ').? + 1 ..];
        const text = try gpa.print("{s}{s}\n", .{ path, if (line[0] == 'u') " unmerged" else "" });
        errdefer gpa.free(text);
        try paths.append(gpa, text);
    }
    order.bytes([]u8, paths.items);
    const theirs = try std.mem.concat(gpa, u8, paths.items);
    defer gpa.free(theirs);
    try std.testing.expectEqualStrings(theirs, ours.items);

    var listing = try worktree.list(gpa, io, h.repo.dir, .{ .index = &h.index, .db = &h.db }, h.worktreeRules());
    defer listing.deinit();
    const tracked = try joined(gpa, listing.tracked());
    defer gpa.free(tracked);
    const cached = try h.repo.run(io, &.{ "ls-files", "--cached", "--deduplicate" });
    defer gpa.free(cached);
    try std.testing.expectEqualStrings(cached, tracked);
    const untracked = try joined(gpa, listing.untracked());
    defer gpa.free(untracked);
    try std.testing.expectEqualStrings("mine\n", untracked);
}

test "core.autocrlf with text=auto stores the blob git stores" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var repo = try testgit.Repo.init(gpa, io, &.{});
    defer repo.deinit();
    // The repository's own config decides, so the fixed settings must not
    // override it.
    repo.defaults = &.{ "-c", "user.name=Fixture", "-c", "user.email=fixture@example.com", "-c", "commit.gpgsign=false" };
    try repo.setConfig(io, "core.autocrlf", "true");
    try repo.setConfig(io, "core.safecrlf", "false");

    try repo.writeFile(io, ".gitattributes", "* text=auto\n");
    try repo.writeFile(io, "crlf.txt", "one\r\ntwo\r\nthree\r\n");
    try repo.writeFile(io, "lf.txt", "one\ntwo\n");
    // A lone carriage return makes git's check-in rule call it binary.
    try repo.writeFile(io, "lone.bin", "one\rtwo\r\n");
    try repo.writeFile(io, "zero.bin", "a\x00b\r\n");

    const git_dir = try repo.gitDir(io);
    defer git_dir.close(io);
    var db = try odb_mod.Odb.open(gpa, io, git_dir, .sha1, .{});
    defer db.deinit(io);
    var index = index_mod.Index.initEmpty(gpa, .sha1);
    defer index.deinit();
    var rules = ignore.init(gpa, .{});
    defer rules.deinit();
    var attrs = try attributes.Attrs.init(gpa, .{ .case_fold = false });
    defer attrs.deinit();

    var settings: worktree.Rules = .folder(&rules, &attrs, .{ .without = &.{} });
    settings.core.autocrlf = .true;
    _ = try worktree.addAll(gpa, io, repo.dir, .{ .index = &index, .db = &db }, .{
        .rules = settings,
        .programs = null,
    });
    const ours = try worktree.writeTree(gpa, io, &index, &db);
    var hex: [hash.max_hex_len]u8 = undefined;
    const ours_text = try gpa.dupe(u8, ours.hex(&hex));
    defer gpa.free(ours_text);

    try repo.exec(io, &.{ "add", "-A" });
    const theirs = try repo.line(io, &.{"write-tree"});
    defer gpa.free(theirs);
    try std.testing.expectEqualStrings(theirs, ours_text);

    // And the blob for the CRLF file really is the LF-normalised one.
    const normalised = hash.Hasher.object(.sha1, "blob", "one\ntwo\nthree\n");
    try std.testing.expect(index.find("crlf.txt").?.oid.eql(normalised));
    const kept = hash.Hasher.object(.sha1, "blob", "one\rtwo\r\n");
    try std.testing.expect(index.find("lone.bin").?.oid.eql(kept));
}

test "core.safecrlf refuses irreversible staging and reports warnings" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var h = try Harness.init(gpa, io, &.{});
    defer h.deinit(io);
    try h.attrs.addText("*.txt text\n", .{ .base = "", .source = "info/attributes", .precedence = attributes.info_precedence });
    try h.repo.writeFile(io, "mixed.txt", "one\r\ntwo\n");

    var rules = h.worktreeRules();
    rules.core.safecrlf = .true;
    try expect.failure(
        error.IrreversibleConversion,
        worktree.addAll(gpa, io, h.repo.dir, .{ .index = &h.index, .db = &h.db }, .{ .rules = rules, .programs = null }),
    );
    try std.testing.expect(h.index.find("mixed.txt") == null);

    rules.core.safecrlf = .warn;
    const warned = try worktree.addAll(gpa, io, h.repo.dir, .{ .index = &h.index, .db = &h.db }, .{ .rules = rules, .programs = null });
    try expect.equal(@as(u32, 1), warned.safecrlf_warnings);
    try std.testing.expect(h.index.find("mixed.txt") != null);
}

test "core.safecrlf refuses the files git add refuses, whose endings are all of one kind" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var h = try Harness.init(gpa, io, &.{});
    defer h.deinit(io);
    inline for (.{ "true", "input" }) |autocrlf| {
        for ([_]struct { path: []const u8, bytes: []const u8 }{
            .{ .path = "lf.txt", .bytes = "one\ntwo\n" },
            .{ .path = "crlf.txt", .bytes = "one\r\ntwo\r\n" },
        }) |file| {
            try h.repo.writeFile(io, file.path, file.bytes);
            var theirs = try h.repo.capture(io, &.{ "-c", "core.autocrlf=" ++ autocrlf, "-c", "core.safecrlf=true", "add", "--", file.path });
            defer theirs.deinit(gpa);

            var index = index_mod.Index.initEmpty(gpa, .sha1);
            defer index.deinit();
            var rules = h.worktreeRules();
            rules.core.autocrlf = @field(attributes.CoreSettings.AutoCrlf, autocrlf);
            rules.core.safecrlf = .true;
            const added = worktree.addAll(gpa, io, h.repo.dir, .{ .index = &index, .db = &h.db }, .{ .rules = rules, .programs = null });
            if (theirs.code == 0) _ = try added else try expect.failure(error.IrreversibleConversion, added);
            try expect.equal(theirs.code == 0, index.find(file.path) != null);
            try h.repo.dir.deleteFile(io, file.path);
        }
    }
}

test "a tree naming .git is refused rather than written" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var h = try Harness.init(gpa, io, &.{});
    defer h.deinit(io);

    const blob = try h.db.write(io, .blob, "payload\n");
    var inner: object.Tree.Builder = .init(gpa, .sha1);
    defer inner.deinit();
    try inner.add(.file, "config", blob);
    const inner_bytes = try inner.build();
    defer gpa.free(inner_bytes);
    const inner_tree = try h.db.write(io, .tree, inner_bytes);

    // `git~1` is the NTFS short name for `.git`, and it reaches the same
    // directory. A tree may carry it; a working tree must never receive it.
    var outer: object.Tree.Builder = .init(gpa, .sha1);
    defer outer.deinit();
    try outer.add(.tree, "git~1", inner_tree);
    const outer_bytes = try outer.build();
    defer gpa.free(outer_bytes);
    const outer_tree = try h.db.write(io, .tree, outer_bytes);

    try expect.failure(error.UnsafePath, worktree.checkout(gpa, io, h.repo.dir, .{ .index = &h.index, .db = &h.db, .tree = outer_tree, .mode = .replace_staged }, .{ .rules = h.worktreeRules(), .programs = null }));
    // Nothing of the tree was written. On a volume that makes 8.3 names (windows-11-arm's
    // runners) `git~1` reaches `.git`, whose own config is there, so the check is that no
    // entry of that name was made and that `.git/config` is not the tree's.
    var entries = h.repo.dir.iterate();
    while (try entries.next(io)) |entry| try std.testing.expect(!std.ascii.eqlIgnoreCase(entry.name, "git~1"));
    const config = try h.git_dir.readFileAlloc(io, "config", gpa, .limited(1 << 20));
    defer gpa.free(config);
    try std.testing.expect(!std.mem.eql(u8, config, "payload\n"));
}

test "resetIndex puts the index back and leaves the files alone" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var h = try Harness.init(gpa, io, &.{});
    defer h.deinit(io);

    try h.repo.writeFile(io, "kept.txt", "one\n");
    try h.repo.writeFile(io, "changed.txt", "one\n");
    try h.repo.exec(io, &.{ "add", "-A" });
    try h.repo.exec(io, &.{ "commit", "-q", "-m", "one" });
    const head_tree_text = try h.repo.line(io, &.{ "rev-parse", "HEAD^{tree}" });
    defer gpa.free(head_tree_text);

    // Stage a change and a new file, then put the index back.
    try h.repo.writeFile(io, "changed.txt", "two\n");
    try h.repo.writeFile(io, "added.txt", "new\n");
    try h.reload(gpa, io);
    _ = try worktree.addAll(gpa, io, h.repo.dir, .{ .index = &h.index, .db = &h.db }, .{ .rules = h.worktreeRules(), .programs = null });

    const outcome = try worktree.resetIndex(gpa, io, .{ .index = &h.index, .db = &h.db, .tree = try Oid.parse(.sha1, head_tree_text), .patterns = null });
    try expect.equal(@as(u32, 1), outcome.removed);
    try expect.equal(@as(u32, 1), outcome.updated);
    try h.index.write(io, h.git_dir, "index", .{ .lock = .{ .sync = .per_file } });

    // The files are exactly where they were.
    var buf: [16]u8 = undefined;
    try std.testing.expectEqualStrings("two\n", try h.repo.dir.readFile(io, "changed.txt", &buf));
    try std.testing.expectEqualStrings("new\n", try h.repo.dir.readFile(io, "added.txt", &buf));

    // And git says the same thing it says after `git reset`.
    const ours = try h.repo.run(io, &.{ "status", "--porcelain", "--untracked-files=all" });
    defer gpa.free(ours);
    try h.repo.exec(io, &.{ "reset", "-q" });
    const theirs = try h.repo.run(io, &.{ "status", "--porcelain", "--untracked-files=all" });
    defer gpa.free(theirs);
    try std.testing.expectEqualStrings(theirs, ours);

    // The cache tree is the tree that was reset to, so write-tree is free.
    const written = try worktree.writeTree(gpa, io, &h.index, &h.db);
    var hex: [hash.max_hex_len]u8 = undefined;
    try std.testing.expectEqualStrings(head_tree_text, written.hex(&hex));
}

test "checkout and writePaths apply every .gitattributes on the way down, as git does" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    const Repository = repo_mod.Repository;
    const files = [_]struct { path: []const u8, bytes: []const u8 }{
        .{ .path = ".gitattributes", .bytes = "*.txt text\n" },
        .{ .path = "sub/.gitattributes", .bytes = "*.txt eol=crlf\n" },
        .{ .path = "sub/deeper/.gitattributes", .bytes = "b.txt eol=lf\n" },
        .{ .path = "top.txt", .bytes = "a\nb\n" },
        .{ .path = "sub/x.txt", .bytes = "a\nb\n" },
        .{ .path = "sub/deeper/b.txt", .bytes = "a\nb\n" },
        .{ .path = "sub/deeper/c.txt", .bytes = "a\nb\n" },
    };

    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    var here = try testgit.Repo.init(gpa, io, &.{});
    defer here.deinit();
    inline for (.{ &git, &here }) |r| {
        for (files) |f| try r.writeFile(io, f.path, f.bytes);
        try r.exec(io, &.{ "add", "." });
        try r.exec(io, &.{ "commit", "-q", "-m", "attributes" });
        for (files) |f| try r.dir.deleteFile(io, f.path);
    }
    try git.exec(io, &.{ "checkout", "--", "." });

    var repo = try Repository.open(gpa, io, here.dir, .{});
    defer repo.deinit(io);
    var state = try repo.loadWorktree(io, .{ .filters = .none });
    defer state.deinit(io);
    const rules = state.rules();
    var index = try repo.openIndex(io);
    defer index.deinit();
    const tree = (try repo.headTree(io)).?;
    // The deleted files come back, as `git checkout -- .` brings them.
    _ = try worktree.checkout(gpa, io, here.dir, .{ .index = &index, .db = repo.objectDatabase(), .tree = tree, .mode = .force }, .{ .rules = rules, .programs = null });
    // What `enter` loaded is given back.
    try expect.equal(@as(usize, 0), state.attributes.levels.items.len);

    for (files) |f| {
        const a = try git.readFile(io, f.path);
        defer gpa.free(a);
        const b = try here.readFile(io, f.path);
        defer gpa.free(b);
        std.testing.expectEqualStrings(a, b) catch |err| {
            std.debug.print("{s} differs\n", .{f.path});
            return err;
        };
    }
    const crlf = try here.readFile(io, "sub/deeper/c.txt");
    defer gpa.free(crlf);
    try std.testing.expectEqualStrings("a\r\nb\r\n", crlf);

    // One path on its own, with the files that decide it already there.
    try git.dir.deleteFile(io, "sub/deeper/c.txt");
    try git.exec(io, &.{ "checkout", "--", "sub/deeper/c.txt" });
    try here.dir.deleteFile(io, "sub/deeper/c.txt");
    const entry = index.find("sub/deeper/c.txt").?;
    _ = try worktree.writePaths(gpa, io, here.dir, .{ .index = &index, .db = repo.objectDatabase(), .writes = &.{
        .{ .path = "sub/deeper/c.txt", .blob = .{ .mode = entry.mode, .oid = entry.oid } },
    } }, .{ .rules = rules, .programs = null });
    const a = try git.readFile(io, "sub/deeper/c.txt");
    defer gpa.free(a);
    const b = try here.readFile(io, "sub/deeper/c.txt");
    defer gpa.free(b);
    try std.testing.expectEqualStrings(a, b);
}

/// The paths git lists under the heading that starts with `heading`, one
/// per tab-indented line.
fn listedUnder(gpa: std.mem.Allocator, text: []const u8, heading: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    const at = std.mem.find(u8, text, heading) orelse return out.toOwnedSlice(gpa);
    var lines = std.mem.splitScalar(u8, text[at..], '\n');
    _ = lines.next();
    while (lines.next()) |line| {
        if (line.len == 0 or line[0] != '\t') break;
        try out.appendSlice(gpa, line[1..]);
        try out.append(gpa, '\n');
    }
    return out.toOwnedSlice(gpa);
}

fn joined(gpa: std.mem.Allocator, paths: []const []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    for (paths) |p| {
        try out.appendSlice(gpa, p);
        try out.append(gpa, '\n');
    }
    return out.toOwnedSlice(gpa);
}

test "checkout refuses to lose local changes or untracked files, lists them as git does, and touches nothing" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var h = try Harness.init(gpa, io, &.{});
    defer h.deinit(io);

    try h.repo.writeFile(io, ".gitignore", "*.log\n");
    try h.repo.writeFile(io, "keep", "keep\n");
    try h.repo.writeFile(io, "change", "one\n");
    try h.repo.writeFile(io, "gone", "gone\n");
    try h.repo.exec(io, &.{ "add", "-A" });
    try h.repo.exec(io, &.{ "commit", "-q", "-m", "a" });
    try h.repo.writeFile(io, "change", "two\n");
    try h.repo.dir.deleteFile(io, "gone");
    try h.repo.writeFile(io, "new.txt", "new\n");
    try h.repo.writeFile(io, "dir/f", "f\n");
    try h.repo.writeFile(io, "build.log", "tracked log\n");
    try h.repo.exec(io, &.{ "add", "-A", "-f" });
    try h.repo.exec(io, &.{ "commit", "-q", "-m", "b" });
    try h.repo.exec(io, &.{ "tag", "b" });
    const target_text = try h.repo.line(io, &.{ "rev-parse", "HEAD^{tree}" });
    defer gpa.free(target_text);
    const target = try Oid.parse(.sha1, target_text);
    try h.repo.exec(io, &.{ "checkout", "-q", "HEAD~1" });

    // Local changes where the target changes the file, and where it does
    // not; untracked files where it puts one, ignored and not.
    try h.repo.writeFile(io, "change", "mine\n");
    try h.repo.writeFile(io, "keep", "mine too\n");
    try h.repo.writeFile(io, "new.txt", "mine\n");
    try h.repo.writeFile(io, "dir", "a file where a directory goes\n");
    try h.repo.writeFile(io, "build.log", "an ignored log\n");

    var git = try h.repo.capture(io, &.{ "checkout", "-q", "b" });
    defer git.deinit(gpa);
    try std.testing.expect(git.code != 0);
    const git_changed = try listedUnder(gpa, git.stderr, "error: Your local changes to the following files would be overwritten");
    defer gpa.free(git_changed);
    const git_untracked = try listedUnder(gpa, git.stderr, "error: The following untracked working tree files would be overwritten");
    defer gpa.free(git_untracked);

    try h.reload(gpa, io);
    var ignore_rules = ignore.init(gpa, .{});
    defer ignore_rules.deinit();
    var obstructions: worktree.Obstructions = .init(gpa);
    defer obstructions.deinit();
    try expect.failure(error.LocalChangesWouldBeOverwritten, worktree.checkout(gpa, io, h.repo.dir, .{ .index = &h.index, .db = &h.db, .tree = target, .mode = .replace_staged }, .{
        .obstructions = &obstructions,
        .rules = .folder(&ignore_rules, null, .{ .without = &.{} }),
        .programs = null,
    }));
    const ours_changed = try joined(gpa, obstructions.changed.items);
    defer gpa.free(ours_changed);
    const ours_untracked = try joined(gpa, obstructions.untracked.items);
    defer gpa.free(ours_untracked);
    try std.testing.expectEqualStrings(git_changed, ours_changed);
    try std.testing.expectEqualStrings(git_untracked, ours_untracked);

    // Nothing was touched.
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("mine\n", try h.repo.dir.readFile(io, "change", &buf));
    try std.testing.expectEqualStrings("mine\n", try h.repo.dir.readFile(io, "new.txt", &buf));

    // With the obstructions gone the checkout goes through, keeping the
    // change the target does not touch and replacing the ignored file, as
    // git's does.
    try h.repo.writeFile(io, "change", "one\n");
    try h.repo.dir.deleteFile(io, "new.txt");
    try h.repo.dir.deleteFile(io, "dir");
    _ = try worktree.checkout(gpa, io, h.repo.dir, .{ .index = &h.index, .db = &h.db, .tree = target, .mode = .replace_staged }, .{ .rules = .folder(&ignore_rules, null, .{ .without = &.{} }), .programs = null });
    try std.testing.expectEqualStrings("mine too\n", try h.repo.dir.readFile(io, "keep", &buf));
    try std.testing.expectEqualStrings("tracked log\n", try h.repo.dir.readFile(io, "build.log", &buf));
    try std.testing.expectEqualStrings("two\n", try h.repo.dir.readFile(io, "change", &buf));
}

test "paths that join or leave the index move its entries once, not once each" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var moved: [2]u64 = undefined;
    for ([_]usize{ 64, 128 }, &moved) |n, *cost| {
        var h = try Harness.init(gpa, io, &.{});
        defer h.deinit(io);
        // Those that go and those that come all sort before those that stay.
        var name: [32]u8 = undefined;
        for (0..n) |i| {
            try h.repo.writeFile(io, try std.mem.print(&name, "b/{d}", .{i}), "goes\n");
            try h.repo.writeFile(io, try std.mem.print(&name, "z/{d}", .{i}), "stays\n");
        }
        try h.repo.exec(io, &.{ "add", "-A" });
        try h.repo.exec(io, &.{ "commit", "-q", "-m", "a" });
        try h.repo.dir.deleteTree(io, "b");
        for (0..n) |i| try h.repo.writeFile(io, try std.mem.print(&name, "a/{d}", .{i}), "comes\n");
        try h.repo.exec(io, &.{ "add", "-A" });
        try h.repo.exec(io, &.{ "commit", "-q", "-m", "b" });
        const target = try treeNamed(gpa, io, &h.repo, "HEAD");
        try h.repo.exec(io, &.{ "reset", "-q", "--hard", "HEAD~1" });
        try h.reload(gpa, io);

        const out = try worktree.checkout(gpa, io, h.repo.dir, .{ .index = &h.index, .db = &h.db, .tree = target, .mode = .replace_staged }, .{ .rules = .folder(null, null, .{ .without = &.{} }), .programs = null });
        try expect.equal(@as(u32, @intCast(n)), out.removed);
        try expect.equal(@as(u32, @intCast(n)), out.written);
        try expect.equal(2 * n, h.index.entries.items.len);

        // The same by name, back again.
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const oid = try h.db.write(io, .blob, "goes\n");
        const writes = try arena.allocator().alloc(worktree.PathWrite, 2 * n);
        for (0..n) |i| {
            writes[2 * i] = .{ .path = try arena.allocator().print("a/{d}", .{i}), .blob = null };
            writes[2 * i + 1] = .{ .path = try arena.allocator().print("b/{d}", .{i}), .blob = .{ .mode = .file, .oid = oid } };
        }
        _ = try worktree.writePaths(gpa, io, h.repo.dir, .{ .index = &h.index, .db = &h.db, .writes = writes }, .{ .rules = .folder(null, null, .{ .without = &.{} }), .programs = null });
        try expect.equal(2 * n, h.index.entries.items.len);
        try std.testing.expect(h.index.find("a/0") == null);
        try std.testing.expect(h.index.find("b/0") != null);
        cost.* = h.index.entries_moved;
        try h.index.write(io, h.git_dir, "index", .{ .lock = .{ .sync = .per_file } });
        const status = try h.repo.run(io, &.{ "status", "--porcelain" });
        defer gpa.free(status);
        try std.testing.expectEqualStrings("", status);
    }
    // Twice the paths, twice the moves.
    try std.testing.expect(moved[1] <= 2 * moved[0]);
}

/// The paths a checkout of `target` in `h` is refused for, one a line,
/// changed ones first, with git's rules for the file as the caller has them.
fn refusedPaths(gpa: std.mem.Allocator, io: Io, h: *Harness, target: Oid) ![]u8 {
    try h.reload(gpa, io);
    var obstructions: worktree.Obstructions = .init(gpa);
    defer obstructions.deinit();
    _ = worktree.checkout(gpa, io, h.repo.dir, .{ .index = &h.index, .db = &h.db, .tree = target, .mode = .replace_staged }, .{
        .rules = h.worktreeRules(),
        .obstructions = &obstructions,
        .programs = null,
    }) catch |err| switch (err) {
        error.LocalChangesWouldBeOverwritten, error.UntrackedWouldBeOverwritten => {
            const changed = try joined(gpa, obstructions.changed.items);
            defer gpa.free(changed);
            const untracked = try joined(gpa, obstructions.untracked.items);
            defer gpa.free(untracked);
            return std.mem.concat(gpa, u8, &.{ changed, untracked });
        },
        else => |e| return e,
    };
    return gpa.dupe(u8, "");
}

/// The name of the tree `rev` has.
fn treeNamed(gpa: std.mem.Allocator, io: Io, repo: *testgit.Repo, comptime rev: []const u8) !Oid {
    const text = try repo.line(io, &.{ "rev-parse", rev ++ "^{tree}" });
    defer gpa.free(text);
    return Oid.parse(.sha1, text);
}

test "checkout refuses to lose a file standing at a skip-worktree path, as git does" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var h = try Harness.init(gpa, io, &.{});
    defer h.deinit(io);
    try h.repo.writeFile(io, "changes", "one\n");
    try h.repo.writeFile(io, "goes", "goes\n");
    try h.repo.writeFile(io, "stays", "stays\n");
    try h.repo.exec(io, &.{ "add", "-A" });
    try h.repo.exec(io, &.{ "commit", "-q", "-m", "a" });
    try h.repo.writeFile(io, "changes", "two\n");
    try h.repo.exec(io, &.{ "rm", "-q", "goes" });
    try h.repo.exec(io, &.{ "commit", "-q", "-am", "b" });
    try h.repo.exec(io, &.{ "tag", "b" });
    const target = try treeNamed(gpa, io, &h.repo, "b");
    try h.repo.exec(io, &.{ "checkout", "-q", "HEAD~1" });
    try h.repo.exec(io, &.{ "update-index", "--skip-worktree", "changes", "goes", "stays" });
    for ([_][]const u8{ "changes", "goes", "stays" }) |path| try h.repo.writeFile(io, path, "mine\n");

    var git = try h.repo.capture(io, &.{ "checkout", "-q", "b" });
    defer git.deinit(gpa);
    try std.testing.expect(git.code != 0);
    const theirs = try listedUnder(gpa, git.stderr, "error: Your local changes to the following files would be overwritten");
    defer gpa.free(theirs);
    const ours = try refusedPaths(gpa, io, &h, target);
    defer gpa.free(ours);
    try std.testing.expectEqualStrings(theirs, ours);
    var buf: [16]u8 = undefined;
    for ([_][]const u8{ "changes", "goes", "stays" }) |path| try std.testing.expectEqualStrings("mine\n", try h.repo.dir.readFile(io, path, &buf));

    // As the index has them there is nothing to lose, and the tree is put.
    try h.repo.writeFile(io, "changes", "one\n");
    try h.repo.writeFile(io, "goes", "goes\n");
    const none = try refusedPaths(gpa, io, &h, target);
    defer gpa.free(none);
    try std.testing.expectEqualStrings("", none);
    try std.testing.expectEqualStrings("two\n", try h.repo.dir.readFile(io, "changes", &buf));
    try expect.failure(error.FileNotFound, h.repo.dir.access(io, "goes", .{}));
    try std.testing.expectEqualStrings("mine\n", try h.repo.dir.readFile(io, "stays", &buf));
}

test "a checkout reads the ignore files as the one before it left them" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var ours = try testgit.Repo.init(gpa, io, &.{});
    defer ours.deinit();
    try ours.writeFile(io, "sub/.gitignore", "*.log\n");
    try ours.exec(io, &.{ "add", "-A" });
    try ours.exec(io, &.{ "commit", "-q", "-m", "one" });
    try ours.exec(io, &.{ "tag", "one" });
    try ours.writeFile(io, "sub/.gitignore", "*.tmp\n");
    try ours.writeFile(io, "sub/a.log", "two\n");
    try ours.exec(io, &.{ "add", "-A" });
    try ours.exec(io, &.{ "commit", "-q", "-m", "two" });
    try ours.exec(io, &.{ "tag", "two" });
    try ours.writeFile(io, "sub/b.log", "three\n");
    try ours.exec(io, &.{ "add", "-A" });
    try ours.exec(io, &.{ "commit", "-q", "-m", "three" });
    try ours.exec(io, &.{ "tag", "three" });
    try ours.exec(io, &.{ "checkout", "-q", "one" });
    // Both are ignored now, and `b.log` no longer once `two` is there.
    try ours.writeFile(io, "sub/a.log", "mine\n");
    try ours.writeFile(io, "sub/b.log", "mine\n");
    var theirs = try testgit.Repo.copyOf(gpa, io, &ours);
    defer theirs.deinit();
    try theirs.exec(io, &.{ "checkout", "-q", "two" });
    var refused = try theirs.capture(io, &.{ "checkout", "-q", "three" });
    defer refused.deinit(gpa);
    try std.testing.expect(refused.code != 0);

    var repo = try repo_mod.Repository.open(gpa, io, ours.dir, .{});
    defer repo.deinit(io);
    var state = try repo.loadWorktree(io, .{ .filters = .none });
    defer state.deinit(io);
    var locked = try repo.lockIndex(io);
    defer locked.deinit(io);
    const db = repo.objectDatabase();
    _ = try worktree.checkout(gpa, io, ours.dir, .{ .index = &locked.index, .db = db, .tree = try treeNamed(gpa, io, &ours, "two"), .mode = .replace_staged }, .{ .rules = state.rules(), .programs = null });
    try expect.failure(error.UntrackedWouldBeOverwritten, worktree.checkout(gpa, io, ours.dir, .{ .index = &locked.index, .db = db, .tree = try treeNamed(gpa, io, &ours, "three"), .mode = .replace_staged }, .{ .rules = state.rules(), .programs = null }));
    for ([_][]const u8{ "sub/a.log", "sub/b.log", "sub/.gitignore" }) |path| {
        const a = try theirs.readFile(io, path);
        defer gpa.free(a);
        const b = try ours.readFile(io, path);
        defer gpa.free(b);
        try std.testing.expectEqualStrings(a, b);
    }
}

test "a status keeps what each changed file would be stored as, under the name git gives it" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    try git.setConfig(io, "core.bigFileThreshold", "64");
    try git.writeFile(io, ".gitattributes", "*.dos text eol=crlf\n");
    for ([_][]const u8{ "a.dos", "plain", "touched", "gone", "sub/large", "added" }) |path| try git.writeFile(io, path, "one\n");
    try git.exec(io, &.{ "add", "-A" });
    try git.exec(io, &.{ "commit", "-q", "-m", "one" });
    try git.writeFile(io, "a.dos", "one\r\ntwo\r\n");
    try git.writeFile(io, "plain", "two\n");
    try git.writeFile(io, "sub/large", repeat("0123456789", 20));
    try git.writeFile(io, "untracked", "new\n");
    try git.dir.deleteFile(io, "gone");
    try git.dir.deleteFile(io, "touched");
    try git.writeFile(io, "touched", "one\n");
    // Staged and changed again: what the disk has is kept, not the index's.
    try git.writeFile(io, "added", "staged\n");
    try git.exec(io, &.{ "add", "added" });
    try git.writeFile(io, "added", "and more\n");

    var repo = try repo_mod.Repository.open(gpa, io, git.dir, .{});
    defer repo.deinit(io);
    var state = try repo.loadWorktree(io, .{ .filters = .none });
    defer state.deinit(io);
    for ([_]bool{ true, false }) |asked| {
        var index = try repo.openIndex(io);
        defer index.deinit();
        var result = try worktree.status(gpa, io, git.dir, .{ .index = &index, .db = repo.objectDatabase() }, .{
            .rules = state.rules(),
            .head_tree = try repo.headTree(io),
            .changed_content = asked,
            .programs = null,
        });
        defer result.deinit();
        try std.testing.expect(result.find("touched") == null);
        try expect.equal(worktree.Change.deleted, result.find("gone").?.unstaged);
        try std.testing.expect(result.find("gone").?.changed == null);
        try std.testing.expect(result.find("untracked").?.changed == null);
        for ([_]struct { path: []const u8, stored: ?[]const u8 }{
            .{ .path = "a.dos", .stored = "one\ntwo\n" },
            .{ .path = "plain", .stored = "two\n" },
            .{ .path = "added", .stored = "and more\n" },
            .{ .path = "sub/large", .stored = null },
        }) |file| {
            const entry = result.find(file.path).?;
            try expect.equal(worktree.Change.modified, entry.unstaged);
            if (!asked) {
                try std.testing.expect(entry.changed == null);
                continue;
            }
            const named = try git.line(io, &.{ "hash-object", file.path });
            defer gpa.free(named);
            const changed = entry.changed.?;
            try expect.equal(object.Mode.file, changed.mode);
            try std.testing.expect(changed.oid.eql(try Oid.parse(.sha1, named)));
            switch (changed.content) {
                .bytes => |bytes| try std.testing.expectEqualStrings(file.stored.?, bytes),
                .large => |size| {
                    try std.testing.expect(file.stored == null);
                    try expect.equal(@as(u64, 200), size);
                },
            }
        }
    }
}

/// One thing done to a working tree.
const Step = union(enum) {
    /// A file holding its own path.
    file: []const u8,
    text: struct { path: []const u8, bytes: []const u8 },
    dir: []const u8,
    /// A link to `elsewhere`, a directory holding `x`.
    link: []const u8,
    /// A repository of its own, with a commit.
    repository: []const u8,
    /// Another commit in one.
    commit: []const u8,
    /// A submodule recorded in the index alone.
    gitlink: []const u8,
    remove: []const u8,

    fn take(step: Step, io: Io, repo: *testgit.Repo) !void {
        switch (step) {
            .file => |path| try repo.writeFile(io, path, path),
            .text => |file| try repo.writeFile(io, file.path, file.bytes),
            .commit => |path| try repo.exec(io, &.{ "-C", path, "commit", "-q", "--allow-empty", "-m", "more" }),
            .dir => |path| try repo.dir.createDirPath(io, path),
            .link => |path| {
                try repo.writeFile(io, "elsewhere/x", "elsewhere\n");
                try repo.dir.symLink(io, "elsewhere", path, .{ .is_directory = true });
            },
            .repository => |path| {
                try repo.exec(io, &.{ "init", "-q", path });
                var name: [64]u8 = undefined;
                try repo.writeFile(io, try std.mem.print(&name, "{s}/inner", .{path}), "inner\n");
                try repo.exec(io, &.{ "-C", path, "add", "inner" });
                try repo.exec(io, &.{ "-C", path, "commit", "-q", "-m", "inner" });
            },
            .gitlink => |path| {
                var info: [128]u8 = undefined;
                try repo.exec(io, &.{ "update-index", "--add", "--cacheinfo", try std.mem.print(&info, "160000,1111111111111111111111111111111111111111,{s}", .{path}) });
            },
            .remove => |path| try repo.dir.deleteTree(io, path),
        }
    }
};

/// A prefix to stage from: a commit, what the user did since, and the path
/// `git add -A` is given.
const Under = struct {
    base: []const Step = &.{},
    mine: []const Step = &.{},
    prefix: []const u8,
    /// More pathspecs, given after it.
    also: []const []const u8 = &.{},
    deletions: bool = true,
    /// Refused, naming this path.
    refused: ?[]const u8 = null,
    /// Refused as naming nothing, as it was given.
    unmatched: ?[]const u8 = null,
};

fn expectStagedAsGit(gpa: std.mem.Allocator, io: Io, case: Under) !void {
    var ours = try testgit.Repo.init(gpa, io, &.{});
    defer ours.deinit();
    try ours.writeFile(io, "keep", "keep\n");
    for (case.base) |step| try step.take(io, &ours);
    try ours.exec(io, &.{ "add", "-A", "-f" });
    try ours.exec(io, &.{ "commit", "-q", "-m", "a" });
    var theirs = try testgit.Repo.copyOfUnrefreshed(gpa, io, &ours);
    defer theirs.deinit();
    for (case.mine) |step| {
        try step.take(io, &ours);
        try step.take(io, &theirs);
    }
    // git refuses an ignored path it was given, having staged the rest.
    const args = try std.mem.concat(gpa, []const u8, &.{ &.{ "add", if (case.deletions) "-A" else "--ignore-removal", case.prefix }, case.also });
    defer gpa.free(args);
    var git = try theirs.capture(io, args);
    defer git.deinit(gpa);

    var native = try repo_mod.Repository.open(gpa, io, ours.dir, .{});
    defer native.deinit(io);
    var state = try native.loadWorktree(io, .{ .filters = .none });
    defer state.deinit(io);
    var paths = try pathspec.parse(gpa, args[2..]);
    defer paths.deinit();
    var refusal: worktree.Refusal = .{};
    {
        var locked = try native.lockIndex(io);
        defer locked.deinit(io);
        const result = worktree.addAll(gpa, io, ours.dir, .{ .index = &locked.index, .db = native.objectDatabase() }, .{
            .rules = state.rules(),
            .paths = &paths,
            .stage_deletions = case.deletions,
            .refusal = &refusal,
            .programs = null,
        });
        try expect.equal(case.refused != null or case.unmatched != null, git.code == 128);
        if (case.refused orelse case.unmatched) |path| {
            try expect.failure(if (case.refused != null) error.UnsafePath else error.PathspecUnmatched, result);
            try std.testing.expectEqualStrings(path, refusal.path());
            if (case.unmatched != null) try std.testing.expect(std.mem.find(u8, git.stderr, path) != null);
        } else {
            _ = try result;
            try locked.commit(io);
        }
    }
    const expected = try theirs.run(io, &.{ "ls-files", "-s" });
    defer gpa.free(expected);
    const actual = try ours.run(io, &.{ "ls-files", "-s" });
    defer gpa.free(actual);
    try std.testing.expectEqualStrings(expected, actual);
}

test "a prefix is staged as git add stages it, under every rule on the way down to it" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    const rules = [_]Step{
        .{ .text = .{ .path = ".gitignore", .bytes = "*.log\nbuild/\nsrc/\n" } },
        .{ .text = .{ .path = "one/.gitignore", .bytes = "skip\n!keep.log\n" } },
        .{ .text = .{ .path = ".gitattributes", .bytes = "*.txt text\n" } },
        .{ .text = .{ .path = "one/.gitattributes", .bytes = "*.dat text\nraw.txt -text\n" } },
    };
    const files = [_]Step{
        .{ .text = .{ .path = "one/two/a.txt", .bytes = "a\r\n" } },
        .{ .text = .{ .path = "one/two/raw.txt", .bytes = "a\r\n" } },
        .{ .text = .{ .path = "one/two/b.dat", .bytes = "b\r\n" } },
        .{ .file = "one/two/x.log" },
        .{ .file = "one/two/keep.log" },
        .{ .file = "one/two/skip" },
        .{ .file = "build/deep/out" },
        .{ .file = "other" },
    };
    const cases = [_]Under{
        .{ .base = &rules, .mine = &files, .prefix = "one/two" },
        .{ .base = &rules, .mine = &files, .prefix = "one" },
        .{ .base = &rules, .mine = &files, .prefix = "one/two/a.txt" },
        .{ .base = &rules, .mine = &files, .prefix = "one/two/b.dat" },
        // Ignored, by its own name or one above it.
        .{ .base = &rules, .mine = &files, .prefix = "one/two/skip" },
        .{ .base = &rules, .mine = &files, .prefix = "build" },
        .{ .base = &rules, .mine = &files, .prefix = "build/deep" },
        .{ .base = &rules, .mine = &files, .prefix = "build/deep/out" },
        // An ignored directory the index has a file in.
        .{ .base = &(rules ++ [_]Step{.{ .file = "src/t" }}), .mine = &.{ .{ .text = .{ .path = "src/t", .bytes = "new\n" } }, .{ .file = "src/n" } }, .prefix = "src" },
        .{ .base = &(rules ++ [_]Step{.{ .file = "src/t" }}), .mine = &.{ .{ .text = .{ .path = "src/t", .bytes = "new\n" } }, .{ .file = "src/n" } }, .prefix = "src/n" },
        // A submodule, and a repository the index has nothing for.
        .{ .base = &.{.{ .repository = "lib" }}, .mine = &.{.{ .commit = "lib" }}, .prefix = "lib" },
        .{ .base = &.{.{ .repository = "lib" }}, .mine = &.{.{ .commit = "lib" }}, .prefix = "lib/inner", .refused = "lib" },
        .{ .mine = &.{.{ .repository = "lib" }}, .prefix = "lib" },
        .{ .mine = &.{.{ .repository = "lib" }}, .prefix = "lib/inner" },
        // A file where a directory was, and a directory where a file was.
        .{ .base = &.{.{ .file = "a" }}, .mine = &.{ .{ .remove = "a" }, .{ .file = "a/b.txt" } }, .prefix = "a/b.txt" },
        .{ .base = &.{.{ .file = "a" }}, .mine = &.{ .{ .remove = "a" }, .{ .file = "a/b.txt" } }, .prefix = "a", .deletions = false },
        .{ .base = &.{ .{ .file = "a/b/c" }, .{ .file = "a/d" } }, .mine = &.{ .{ .remove = "a" }, .{ .file = "a" } }, .prefix = "a", .deletions = false },
        .{ .base = &.{.{ .file = "h/1" }}, .mine = &.{ .{ .remove = "h" }, .{ .file = "h" } }, .prefix = "h/1" },
    };
    for (cases, 0..) |case, n| expectStagedAsGit(gpa, io, case) catch |err| {
        std.debug.print("case {d}\n", .{n});
        return err;
    };
}

test "a prefix past a symbolic link is refused and stages nothing, as git add refuses it" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    try expectStagedAsGit(gpa, io, .{ .mine = &.{.{ .link = "ln" }}, .prefix = "ln/x", .refused = "ln" });
    try expectStagedAsGit(gpa, io, .{
        .base = &.{.{ .file = "d/x" }},
        .mine = &.{ .{ .remove = "d" }, .{ .link = "d" } },
        .prefix = "d/x",
        .refused = "d",
    });
}

test "pathspecs are staged as git add stages them: globs, exclusions and several at once" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    const files = [_]Step{
        .{ .file = "a.txt" },
        .{ .file = "b.dat" },
        .{ .file = "sub/a.txt" },
        .{ .file = "sub/deep/c.txt" },
        .{ .file = "sub/deep/d.dat" },
        .{ .file = "other/e.txt" },
        .{ .text = .{ .path = ".gitignore", .bytes = "other/\n*.log\n" } },
        .{ .file = "sub/f.log" },
    };
    const gone = [_]Step{ .{ .remove = "a.txt" }, .{ .remove = "sub/deep" }, .{ .file = "sub/new.txt" }, .{ .file = "sub/new.dat" } };
    const cases = [_]Under{
        .{ .mine = &files, .prefix = "*.txt" },
        .{ .mine = &files, .prefix = "." },
        .{ .mine = &files, .prefix = ".", .also = &.{":(exclude)sub"} },
        .{ .mine = &files, .prefix = "sub", .also = &.{":(exclude)*.dat"} },
        .{ .mine = &files, .prefix = "sub/" },
        .{ .mine = &files, .prefix = "sub/deep/d.dat", .also = &.{"b.dat"} },
        .{ .mine = &files, .prefix = ":(glob)*.txt" },
        .{ .mine = &files, .prefix = ":(glob)**/*.txt" },
        .{ .mine = &files, .prefix = ":(literal)a.txt" },
        .{ .mine = &files, .prefix = ":(icase)SUB/A.TXT" },
        .{ .base = &files, .mine = &gone, .prefix = "*.txt" },
        .{ .base = &files, .mine = &gone, .prefix = "*.txt", .deletions = false },
        .{ .base = &files, .mine = &gone, .prefix = "sub", .also = &.{":(exclude)sub/deep/c.txt"} },
        // A submodule is named by itself, and by what a glob finds.
        .{ .base = &.{ .{ .repository = "lib" }, .{ .file = "a" } }, .mine = &.{ .{ .commit = "lib" }, .{ .text = .{ .path = "a", .bytes = "new\n" } } }, .prefix = "l*" },
        .{ .base = &.{ .{ .repository = "lib" }, .{ .file = "a" } }, .mine = &.{ .{ .commit = "lib" }, .{ .text = .{ .path = "a", .bytes = "new\n" } } }, .prefix = ".", .also = &.{":(exclude)lib"} },
        .{ .base = &.{.{ .repository = "lib" }}, .mine = &.{.{ .commit = "lib" }}, .prefix = "keep", .also = &.{"lib/inner"}, .refused = "lib" },
    };
    for (cases, 0..) |case, n| expectStagedAsGit(gpa, io, case) catch |err| {
        std.debug.print("case {d}\n", .{n});
        return err;
    };
    if (builtin.target.os.tag == .windows) return;
    try expectStagedAsGit(gpa, io, .{ .mine = &.{.{ .link = "ln" }}, .prefix = "keep", .also = &.{"ln/x"}, .refused = "ln" });
}

test "a path that matches nothing refuses the add and is named, and one that names what is not staged does not, as git add has it" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    const base = [_]Step{
        .{ .file = "a" },
        .{ .file = "gone" },
        .{ .file = "d/x" },
        .{ .text = .{ .path = ".gitignore", .bytes = "*.o\n" } },
    };
    const mine = [_]Step{
        .{ .text = .{ .path = "a", .bytes = "changed\n" } },
        .{ .remove = "gone" },
        .{ .file = "x.new" },
        .{ .file = "z.o" },
        .{ .file = "e/z.o" },
    };
    const cases = [_]Under{
        .{ .prefix = "nosuch", .unmatched = "nosuch" },
        .{ .prefix = "a", .also = &.{ "nosuch", "nor/this" }, .unmatched = "nosuch" },
        .{ .prefix = "a", .also = &.{ "gone", "*.zz" }, .unmatched = "*.zz" },
        .{ .prefix = "a/", .unmatched = "a/" },
        .{ .prefix = "a/b", .unmatched = "a/b" },
        .{ .prefix = ":(top)nosuch", .unmatched = ":(top)nosuch" },
        .{ .prefix = ":!a", .also = &.{"nosuch"}, .unmatched = "nosuch" },
        // What is ignored is found by its own name only.
        .{ .prefix = "*.o", .unmatched = "*.o" },
        .{ .prefix = ":(icase)Z.O", .unmatched = ":(icase)Z.O" },
        .{ .prefix = "z.o" },
        .{ .prefix = "a", .also = &.{"z.o"} },
        // So is a directory with nothing to stage.
        .{ .prefix = "e*", .unmatched = "e*" },
        .{ .prefix = "e" },
        .{ .prefix = "e/" },
        // A file of the index counts though an exclusion takes it back, and
        // a new one does not.
        .{ .prefix = "a*", .also = &.{":!a"} },
        .{ .prefix = "*.new", .also = &.{":!x.new"}, .unmatched = "*.new" },
        .{ .prefix = "gone" },
        .{ .prefix = "gone", .deletions = false },
        .{ .prefix = "d" },
        .{ .prefix = "x*" },
        .{ .prefix = ":!a" },
        .{ .prefix = ":(top)" },
    };
    for (cases) |case| {
        // git's `lstat` on Windows takes the `/` off, and finds the file.
        if (builtin.target.os.tag == .windows and std.mem.eql(u8, case.prefix, "a/")) continue;
        var each = case;
        each.base = &base;
        each.mine = &mine;
        errdefer std.debug.print("git add {s}, and {d} more\n", .{ case.prefix, case.also.len });
        try expectStagedAsGit(gpa, io, each);
    }
    try expectStagedAsGit(gpa, io, .{ .mine = &.{.{ .repository = "lib" }}, .prefix = "lib/*" });
}

test "an untracked file in an ignored directory the index has files in is ignored, to status, list and add, as git has it" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var h = try Harness.init(gpa, io, &.{});
    defer h.deinit(io);
    try h.repo.writeFile(io, ".gitignore", "src/\n");
    try h.repo.writeFile(io, "src/tracked", "tracked\n");
    try h.repo.exec(io, &.{ "add", "-A", "-f" });
    try h.repo.exec(io, &.{ "commit", "-q", "-m", "a" });
    try h.repo.writeFile(io, "src/new", "new\n");
    try h.repo.writeFile(io, "src/deep/new", "new\n");
    try h.reload(gpa, io);

    var result = try worktree.status(gpa, io, h.repo.dir, .{ .index = &h.index, .db = &h.db }, .{
        .rules = h.worktreeRules(),
        .head_tree = try treeNamed(gpa, io, &h.repo, "HEAD"),
        .programs = null,
    });
    defer result.deinit();
    const porcelain = try h.repo.run(io, &.{ "status", "--porcelain", "--untracked-files=all" });
    defer gpa.free(porcelain);
    try std.testing.expectEqualStrings("", porcelain);
    try expect.equal(@as(usize, 0), result.entries.len);
    var listing = try worktree.list(gpa, io, h.repo.dir, .{ .index = &h.index, .db = &h.db }, h.worktreeRules());
    defer listing.deinit();
    try expect.equal(@as(usize, 0), listing.untracked().len);
    const out = try worktree.addAll(gpa, io, h.repo.dir, .{ .index = &h.index, .db = &h.db }, .{ .rules = h.worktreeRules(), .programs = null });
    try expect.equal(@as(u32, 0), out.added);
}

test "a change, a deletion or a moved submodule at an assume-unchanged path is neither reported nor staged, as git leaves it" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var h = try Harness.init(gpa, io, &.{});
    defer h.deinit(io);
    const lib: Step = .{ .repository = "lib" };
    try lib.take(io, &h.repo);
    for ([_][]const u8{ "changed", "deleted", "d/f" }) |path| try h.repo.writeFile(io, path, "one\n");
    try h.repo.exec(io, &.{ "add", "-A" });
    try h.repo.exec(io, &.{ "commit", "-q", "-m", "a" });
    try h.repo.exec(io, &.{ "update-index", "--assume-unchanged", "changed", "deleted", "d/f", "lib" });
    try h.repo.writeFile(io, "changed", "two\n");
    try h.repo.dir.deleteFile(io, "deleted");
    try h.repo.dir.deleteTree(io, "d");
    const more: Step = .{ .commit = "lib" };
    try more.take(io, &h.repo);
    const before = try h.repo.run(io, &.{ "ls-files", "-s" });
    defer gpa.free(before);

    try h.reload(gpa, io);
    var result = try worktree.status(gpa, io, h.repo.dir, .{ .index = &h.index, .db = &h.db }, .{
        .rules = h.worktreeRules(),
        .head_tree = try treeNamed(gpa, io, &h.repo, "HEAD"),
        .programs = null,
    });
    defer result.deinit();
    const porcelain = try h.repo.run(io, &.{ "status", "--porcelain" });
    defer gpa.free(porcelain);
    try std.testing.expectEqualStrings("", porcelain);
    try expect.equal(@as(usize, 0), result.entries.len);

    const out = try worktree.addAll(gpa, io, h.repo.dir, .{ .index = &h.index, .db = &h.db }, .{ .rules = h.worktreeRules(), .programs = null });
    try expect.equal(@as(u32, 0), out.modified);
    try expect.equal(@as(u32, 0), out.removed);
    try h.index.write(io, h.git_dir, "index", .{ .lock = .{ .sync = .per_file } });
    const ours = try h.repo.run(io, &.{ "ls-files", "-s" });
    defer gpa.free(ours);
    try std.testing.expectEqualStrings(before, ours);
    try h.repo.exec(io, &.{ "add", "-A" });
    const theirs = try h.repo.run(io, &.{ "ls-files", "-s" });
    defer gpa.free(theirs);
    try std.testing.expectEqualStrings(theirs, ours);
}

test "a path restored to what the index has keeps its assume-unchanged mark, and one restored to other content loses it, as git's does" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var source = try testgit.Repo.init(gpa, io, &.{});
    defer source.deinit();
    try source.writeFile(io, "a", "one\n");
    try source.exec(io, &.{ "add", "a" });
    try source.exec(io, &.{ "commit", "-q", "-m", "one" });
    try source.exec(io, &.{ "tag", "same" });
    try source.writeFile(io, "a", "two\n");
    try source.exec(io, &.{ "commit", "-q", "-am", "two" });
    try source.exec(io, &.{ "tag", "other" });
    try source.exec(io, &.{ "checkout", "-q", "same" });
    try source.exec(io, &.{ "update-index", "--assume-unchanged", "a" });

    const Disk = enum { same, changed, gone };
    // From the index, from `HEAD`, and from two other commits.
    for ([_]?[]const u8{ null, "HEAD", "same", "other" }) |from| for (std.enums.values(Disk)) |disk| {
        errdefer std.debug.print("from {s}, the file {t}\n", .{ from orelse "the index", disk });
        var git = try testgit.Repo.copyOf(gpa, io, &source);
        defer git.deinit();
        var ours = try testgit.Repo.copyOf(gpa, io, &source);
        defer ours.deinit();
        for ([_]*testgit.Repo{ &git, &ours }) |r| switch (disk) {
            .same => {},
            .changed => try r.writeFile(io, "a", "mine\n"),
            .gone => try r.dir.deleteFile(io, "a"),
        };
        try git.exec(io, if (from) |rev| &.{ "checkout", "-q", rev, "--", "a" } else &.{ "checkout", "-q", "--", "a" });

        const named = try gpa.print("{s}:a", .{from orelse ""});
        defer gpa.free(named);
        const blob = try ours.line(io, &.{ "rev-parse", named });
        defer gpa.free(blob);
        var repo = try repo_mod.Repository.open(gpa, io, ours.dir, .{});
        defer repo.deinit(io);
        var locked = try repo.lockIndex(io);
        defer locked.deinit(io);
        _ = try worktree.writePaths(gpa, io, ours.dir, .{ .index = &locked.index, .db = repo.objectDatabase(), .writes = &.{
            .{ .path = "a", .blob = .{ .mode = .file, .oid = try Oid.parse(.sha1, blob) } },
        } }, .{ .rules = .folder(null, null, .{ .without = &.{} }), .programs = null });
        try locked.commit(io);

        const theirs_index = try git.run(io, &.{ "ls-files", "-v", "-s" });
        defer gpa.free(theirs_index);
        const our_index = try ours.run(io, &.{ "ls-files", "-v", "-s" });
        defer gpa.free(our_index);
        try std.testing.expectEqualStrings(theirs_index, our_index);
        const bytes = try ours.readFile(io, "a");
        defer gpa.free(bytes);
        try std.testing.expectEqualStrings(if (from != null and std.mem.eql(u8, from.?, "other")) "two\n" else "one\n", bytes);
    };
}

test "a checkout told the tree it stands on keeps or refuses what is staged as git checkout does, and one told to replaces it as read-tree -m -u does" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var source = try testgit.Repo.init(gpa, io, &.{});
    defer source.deinit();
    for ([_][]const u8{ "a", "b", "g", "d/x" }) |path| try source.writeFile(io, path, path);
    try source.exec(io, &.{ "add", "-A" });
    try source.exec(io, &.{ "commit", "-q", "-m", "base" });
    try source.exec(io, &.{ "checkout", "-q", "-b", "topic" });
    try source.writeFile(io, "a", "topic's\n");
    try source.writeFile(io, "n", "topic's\n");
    try source.dir.deleteFile(io, "g");
    try source.exec(io, &.{ "add", "-A" });
    try source.exec(io, &.{ "commit", "-q", "-m", "topic" });
    try source.exec(io, &.{ "checkout", "-q", "main" });

    const Work = struct {
        path: []const u8,
        /// Null takes the path out of the index and off the disk.
        staged: ?[]const u8,
        /// Written once it is staged.
        after: ?[]const u8 = null,
        /// Staged with `add -N`.
        coming: bool = false,
        /// By a switch. A replacement is refused where the file is not what
        /// is staged.
        refused: bool = false,
    };
    for ([_]Work{
        .{ .path = "a", .staged = "mine\n", .refused = true },
        .{ .path = "a", .staged = "topic's\n" },
        .{ .path = "a", .staged = null, .refused = true },
        .{ .path = "b", .staged = "mine\n" },
        .{ .path = "b", .staged = "mine\n", .after = "mine again\n" },
        .{ .path = "b", .staged = null },
        .{ .path = "g", .staged = "mine\n", .refused = true },
        .{ .path = "g", .staged = null },
        .{ .path = "n", .staged = "mine\n", .refused = true },
        .{ .path = "n", .staged = "topic's\n" },
        .{ .path = "q", .staged = "mine\n" },
        .{ .path = "q", .staged = "mine\n", .coming = true },
        .{ .path = "d/y", .staged = "mine\n" },
    }) |work| for ([_]bool{ true, false }) |two_way| {
        errdefer std.debug.print("{s}: {s} staged, {s}\n", .{ work.path, work.staged orelse "nothing", if (two_way) "switched" else "replaced" });
        var git = try testgit.Repo.copyOf(gpa, io, &source);
        defer git.deinit();
        var ours = try testgit.Repo.copyOf(gpa, io, &source);
        defer ours.deinit();
        for ([_]*testgit.Repo{ &git, &ours }) |r| {
            if (work.staged) |bytes| {
                try r.writeFile(io, work.path, bytes);
                try r.exec(io, if (work.coming) &.{ "add", "-N", work.path } else &.{ "add", work.path });
            } else try r.exec(io, &.{ "rm", "-q", work.path });
            if (work.after) |bytes| try r.writeFile(io, work.path, bytes);
        }
        const refused = if (two_way) work.refused else work.after != null or work.coming;
        const args: []const []const u8 = if (two_way) &.{ "read-tree", "-m", "-u", "main", "topic" } else &.{ "read-tree", "-m", "-u", "topic" };
        var said = try git.capture(io, args);
        defer said.deinit(gpa);
        try expect.equal(refused, said.code != 0);

        {
            var repo = try repo_mod.Repository.open(gpa, io, ours.dir, .{});
            defer repo.deinit(io);
            var locked = try repo.lockIndex(io);
            defer locked.deinit(io);
            var state = try repo.loadWorktree(io, .{ .filters = .none });
            defer state.deinit(io);
            var obstructions: worktree.Obstructions = .init(gpa);
            defer obstructions.deinit();
            const result = worktree.checkout(gpa, io, ours.dir, .{
                .index = &locked.index,
                .db = repo.objectDatabase(),
                .tree = try treeNamed(gpa, io, &ours, "topic"),
                .mode = if (two_way) .{ .switch_from = try repo.headTree(io) } else .replace_staged,
            }, .{ .rules = state.rules(), .obstructions = &obstructions, .programs = null });
            if (refused) {
                try expect.failure(error.LocalChangesWouldBeOverwritten, result);
                try std.testing.expectEqualStrings(work.path, obstructions.first().?);
            } else {
                _ = try result;
                try locked.commit(io);
            }
        }
        const theirs = try standing(gpa, io, &git);
        defer gpa.free(theirs);
        const left = try standing(gpa, io, &ours);
        defer gpa.free(left);
        try std.testing.expectEqualStrings(theirs, left);
        // The cache tree says no more than the index holds.
        try expectSameLine(gpa, io, &git, &ours, &.{"write-tree"});
        try ours.exec(io, &.{ "fsck", "--no-progress", "--no-dangling" });
    };
}

fn expectSameLine(gpa: std.mem.Allocator, io: Io, git: *testgit.Repo, ours: *testgit.Repo, args: []const []const u8) !void {
    const theirs = try git.line(io, args);
    defer gpa.free(theirs);
    const left = try ours.line(io, args);
    defer gpa.free(left);
    try std.testing.expectEqualStrings(theirs, left);
}

/// What git and relic are asked to go through: a commit, the change to the
/// one that is checked out, and what the user did in between.
const Way = struct {
    base: []const Step = &.{},
    target: []const Step,
    mine: []const Step = &.{},
    ignored: []const u8 = "",
    force: bool = false,
};

/// Every file under `dir` with what it holds, and what the index has, its
/// marks with it.
fn standing(gpa: std.mem.Allocator, io: Io, repo: *testgit.Repo) ![]u8 {
    var lines: std.ArrayList([]u8) = .empty;
    defer {
        for (lines.items) |line| gpa.free(line);
        lines.deinit(gpa);
    }
    var walker = try repo.dir.walk(gpa);
    defer walker.deinit();
    while (try walker.next(io)) |item| {
        if (std.mem.startsWith(u8, item.path, ".git") or std.mem.find(u8, item.path, "/.git") != null or std.mem.find(u8, item.path, "\\.git") != null) continue;
        const text = if (item.kind == .file) try repo.readFile(io, item.path) else try gpa.dupe(u8, "");
        defer gpa.free(text);
        try lines.append(gpa, try gpa.print("{t} {s}: {s}", .{ item.kind, item.path, text }));
    }
    order.bytes([]u8, lines.items);
    const index = try repo.run(io, &.{ "ls-files", "-s", "-v" });
    defer gpa.free(index);
    const files = try std.mem.join(gpa, "\n", lines.items);
    defer gpa.free(files);
    return std.mem.concat(gpa, u8, &.{ files, "\n", index });
}

/// Whether relic refused to check out `b` in `repo`.
fn refusesCheckout(gpa: std.mem.Allocator, io: Io, repo: *testgit.Repo, force: bool) !bool {
    const target = try treeNamed(gpa, io, repo, "b");
    var native = try repo_mod.Repository.open(gpa, io, repo.dir, .{});
    defer native.deinit(io);
    var locked = try native.lockIndex(io);
    defer locked.deinit(io);
    var state = try native.loadWorktree(io, .{ .filters = .none });
    defer state.deinit(io);
    _ = worktree.checkout(gpa, io, repo.dir, .{ .index = &locked.index, .db = native.objectDatabase(), .tree = target, .mode = if (force) .force else .replace_staged }, .{
        .rules = state.rules(),
        .programs = null,
    }) catch |err| switch (err) {
        error.LocalChangesWouldBeOverwritten, error.UntrackedWouldBeOverwritten => return true,
        else => |e| return e,
    };
    try locked.commit(io);
    return false;
}

fn expectGitsWay(gpa: std.mem.Allocator, io: Io, way: Way) !void {
    var ours = try testgit.Repo.init(gpa, io, &.{});
    defer ours.deinit();
    try ours.writeFile(io, "keep", "keep\n");
    for (way.base) |step| try step.take(io, &ours);
    try ours.exec(io, &.{ "add", "-A" });
    try ours.exec(io, &.{ "commit", "-q", "-m", "a" });
    for (way.target) |step| {
        try step.take(io, &ours);
        // The recorded submodule has no directory for this to find.
        if (step != .gitlink) try ours.exec(io, &.{ "add", "-A" });
    }
    try ours.exec(io, &.{ "commit", "-q", "-m", "b" });
    try ours.exec(io, &.{ "tag", "b" });
    try ours.exec(io, &.{ "reset", "-q", "--hard", "HEAD~1" });
    try ours.writeFile(io, ".git/info/exclude", way.ignored);
    var theirs = try testgit.Repo.copyOf(gpa, io, &ours);
    defer theirs.deinit();
    for (way.mine) |step| {
        try step.take(io, &ours);
        try step.take(io, &theirs);
    }
    const before = try standing(gpa, io, &ours);
    defer gpa.free(before);

    var git = try theirs.capture(io, if (way.force) &.{ "checkout", "-q", "-f", "b" } else &.{ "checkout", "-q", "b" });
    defer git.deinit(gpa);
    const refused = try refusesCheckout(gpa, io, &ours, way.force);
    try expect.equal(git.code != 0, refused);
    const expected = try standing(gpa, io, &theirs);
    defer gpa.free(expected);
    const actual = try standing(gpa, io, &ours);
    defer gpa.free(actual);
    try std.testing.expectEqualStrings(expected, actual);
    if (refused) try std.testing.expectEqualStrings(before, actual);
}

test "a checkout, forced or not, refuses to lose what a file marked assume-unchanged or skip-worktree has, and leaves one marked skip-worktree that stays, and the mark of one it changes, as git's does" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var source = try testgit.Repo.init(gpa, io, &.{});
    defer source.deinit();
    for ([_][]const u8{ "a", "away", "d/b", "stays" }) |path| try source.writeFile(io, path, "one\n");
    try source.exec(io, &.{ "add", "-A" });
    try source.exec(io, &.{ "commit", "-q", "-m", "a" });
    for ([_][]const u8{ "a", "d/b" }) |path| try source.writeFile(io, path, "two\n");
    try source.exec(io, &.{ "commit", "-q", "-am", "b" });
    try source.exec(io, &.{ "tag", "b" });
    try source.exec(io, &.{ "reset", "-q", "--hard", "HEAD~1" });

    const Disk = enum { as_indexed, gone, changed, executable, directory, file_above };
    for ([_][]const u8{ "--assume-unchanged", "--skip-worktree" }) |mark| for (std.enums.values(Disk)) |disk| for ([_]bool{ true, false }) |force| {
        if (disk == .executable and !Io.File.Permissions.has_executable_bit) continue;
        errdefer std.debug.print("{s}, the file {t}, forced: {}\n", .{ mark, disk, force });
        var theirs = try testgit.Repo.copyOf(gpa, io, &source);
        defer theirs.deinit();
        var ours = try testgit.Repo.copyOf(gpa, io, &source);
        defer ours.deinit();
        for ([_]*testgit.Repo{ &theirs, &ours }) |r| {
            try r.exec(io, &.{ "update-index", mark, "a", "away", "d/b", "stays" });
            try r.writeFile(io, "stays", "mine\n");
            try r.dir.deleteFile(io, "away");
            switch (disk) {
                .as_indexed => {},
                .gone => try r.dir.deleteFile(io, "a"),
                .changed => try r.writeFile(io, "a", "mine\n"),
                .executable => if (Io.File.Permissions.has_executable_bit) try r.dir.setFilePermissions(io, "a", .fromMode(0o755), .{}),
                .directory => {
                    try r.dir.deleteFile(io, "a");
                    try r.dir.createDirPath(io, "a");
                },
                .file_above => {
                    try r.dir.deleteTree(io, "d");
                    try r.writeFile(io, "d", "mine\n");
                },
            }
        }
        const before = try standing(gpa, io, &ours);
        defer gpa.free(before);

        var git = try theirs.capture(io, if (force) &.{ "checkout", "-q", "-f", "b" } else &.{ "checkout", "-q", "b" });
        defer git.deinit(gpa);
        const refused = try refusesCheckout(gpa, io, &ours, force);
        try expect.equal(git.code != 0, refused);
        try expect.equal(disk != .as_indexed and disk != .gone, refused);
        const expected = try standing(gpa, io, &theirs);
        defer gpa.free(expected);
        const actual = try standing(gpa, io, &ours);
        defer gpa.free(actual);
        try std.testing.expectEqualStrings(expected, actual);
        if (refused) try std.testing.expectEqualStrings(before, actual);
    };
}

test "a .git in another case is the repository's own under core.ignoreCase, to status, list and add, as in git" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    try git.setConfig(io, "core.ignoreCase", "true");
    try git.writeFile(io, "a", "a\n");
    try git.exec(io, &.{ "add", "a" });
    try git.exec(io, &.{ "commit", "-q", "-m", "a" });
    // Where the filesystem folds case the directory itself is renamed, and
    // is found all the same; elsewhere another one stands beside it.
    try git.dir.rename(".git", git.dir, ".GIT", io);
    if (git.dir.access(io, ".git", .{})) |_| {} else |err| switch (err) {
        error.FileNotFound => {
            try git.dir.rename(".GIT", git.dir, ".git", io);
            try git.writeFile(io, ".GIT/x", "x\n");
        },
        else => |e| return e,
    }
    // A directory with nothing else in it holds nothing.
    try git.writeFile(io, "new/.GIT/x", "x\n");
    for ([_][]const u8{ "-uall", "-unormal" }) |untracked| {
        const theirs = try git.run(io, &.{ "status", "--porcelain", untracked });
        defer gpa.free(theirs);
        try std.testing.expectEqualStrings("", theirs);
    }

    var repo = try repo_mod.Repository.open(gpa, io, git.dir, .{});
    defer repo.deinit(io);
    var state = try repo.loadWorktree(io, .{ .filters = .none });
    defer state.deinit(io);
    var index = try repo.openIndex(io);
    defer index.deinit();
    const inputs: worktree.Inputs = .{ .index = &index, .db = repo.objectDatabase() };
    for (std.enums.values(worktree.StatusOptions.Untracked)) |untracked| {
        var status = try worktree.status(gpa, io, git.dir, inputs, .{ .rules = state.rules(), .head_tree = try repo.headTree(io), .untracked = untracked, .programs = null });
        defer status.deinit();
        try expect.equal(@as(usize, 0), status.entries.len);
    }
    var listing = try worktree.list(gpa, io, git.dir, inputs, state.rules());
    defer listing.deinit();
    try expect.equal(@as(usize, 0), listing.untracked().len);
    const added = try worktree.addAll(gpa, io, git.dir, inputs, .{ .rules = state.rules(), .programs = null });
    try expect.equal(@as(u32, 0), added.added);
    try expect.equal(@as(u32, 0), added.unsafe_paths);
}

test "a repository in a directory a checkout has a file for stays, whatever the case of its .git, and the checkout is refused" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    for ([_][]const u8{ ".git", ".GIT" }) |name| {
        errdefer std.debug.print("under {s}\n", .{name});
        var repo = try testgit.Repo.init(gpa, io, &.{});
        defer repo.deinit();
        try repo.setConfig(io, "core.ignoreCase", "true");
        try repo.writeFile(io, ".gitignore", "*.log\n");
        try repo.writeFile(io, "d", "a file\n");
        try repo.exec(io, &.{ "add", "-A" });
        try repo.exec(io, &.{ "commit", "-q", "-m", "b" });
        try repo.exec(io, &.{ "tag", "b" });
        try repo.exec(io, &.{ "rm", "-q", "d" });
        try repo.writeFile(io, "d/a", "a\n");
        try repo.exec(io, &.{ "add", "-A" });
        try repo.exec(io, &.{ "commit", "-q", "-m", "a" });
        // All it holds is ignored, which would otherwise give way.
        const held = try gpa.print("d/{s}/x.log", .{name});
        defer gpa.free(held);
        try repo.writeFile(io, held, "x\n");
        try std.testing.expect(try refusesCheckout(gpa, io, &repo, false));
        for ([_][]const u8{ held, "d/a" }) |path| try repo.dir.access(io, path, .{});
    }
}

extern "c" fn mkfifoat(dir: std.c.fd_t, path: [*:0]const u8, mode: std.c.mode_t) c_int;

fn makeFifo(dir: Io.Dir, name: [*:0]const u8) !void {
    switch (builtin.target.os.tag) {
        .windows, .wasi => return error.SkipZigTest,
        .linux => {
            const linux = std.os.linux;
            if (linux.errno(linux.mknodat(dir.handle, name, linux.S.IFIFO | 0o600, 0)) != .SUCCESS) return error.NoFifo;
        },
        else => if (mkfifoat(dir.handle, name, 0o600) != 0) return error.NoFifo,
    }
}

test "a FIFO is never opened: not listed where the index has nothing, a change where it has a file, as git has it" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    try git.writeFile(io, "empty", "");
    try git.writeFile(io, "full", "full\n");
    try git.writeFile(io, "kept", "kept\n");
    try git.exec(io, &.{ "add", "-A" });
    try git.exec(io, &.{ "commit", "-q", "-m", "files" });
    try git.writeFile(io, "meant", "");
    try git.exec(io, &.{ "add", "-N", "meant" });
    for ([_][:0]const u8{ "empty", "full", "meant" }) |path| {
        try git.dir.deleteFile(io, path);
        try makeFifo(git.dir, path);
    }
    try makeFifo(git.dir, "pipe");
    try git.writeFile(io, ".git/info/exclude", "*.log\n");
    try makeFifo(git.dir, "pipe.log");
    const theirs = try git.run(io, &.{ "status", "--porcelain", "--ignored" });
    defer gpa.free(theirs);
    try std.testing.expectEqualStrings(" M empty\n M full\n A meant\n", theirs);

    var repo = try repo_mod.Repository.open(gpa, io, git.dir, .{});
    defer repo.deinit(io);
    var state = try repo.loadWorktree(io, .{ .filters = .none });
    defer state.deinit(io);
    var index = try repo.openIndex(io);
    defer index.deinit();
    const inputs: worktree.Inputs = .{ .index = &index, .db = repo.objectDatabase() };
    for ([_]bool{ false, true }) |contents| {
        var status = try worktree.status(gpa, io, git.dir, inputs, .{
            .rules = state.rules(),
            .head_tree = try repo.headTree(io),
            .include_ignored = true,
            .added_content = contents,
            .changed_content = contents,
            .programs = null,
        });
        defer status.deinit();
        try expect.equal(@as(usize, 3), status.entries.len);
        try expect.equal(worktree.Change.modified, status.find("empty").?.unstaged);
        try expect.equal(worktree.Change.modified, status.find("full").?.unstaged);
        try expect.equal(worktree.Change.added, status.find("meant").?.unstaged);
        for (status.entries) |entry| try std.testing.expect(entry.changed == null and entry.added == null);
    }
    for ([_][]const u8{ "empty", "full" }) |path| {
        try std.testing.expect(try worktree.differsFromIndex(gpa, io, git.dir, .{ .index = &index, .entry = index.find(path).?.*, .programs = null }, state.rules()));
    }
    var listing = try worktree.list(gpa, io, git.dir, inputs, state.rules());
    defer listing.deinit();
    try expect.equal(@as(usize, 0), listing.untracked().len);
}

test "a directory where the index has a file is not listed itself, whatever it holds, as git status has it" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    const Tracked = enum { plain, conflicted, skipped, assumed };
    const Below = struct { steps: []const Step, ignored: []const u8 = "" };
    const below = [_]Below{
        .{ .steps = &.{.{ .dir = "a" }} },
        .{ .steps = &.{.{ .file = "a/d/f" }} },
        .{ .steps = &.{ .{ .file = "a/f" }, .{ .file = "a/x.o" } }, .ignored = "*.o\n" },
        .{ .steps = &.{.{ .file = "a/x.o" }}, .ignored = "*.o\n" },
        .{ .steps = &.{.{ .file = "a/f" }}, .ignored = "a/\n" },
        .{ .steps = &.{.{ .repository = "a" }} },
        .{ .steps = &.{.{ .repository = "a" }}, .ignored = "a/\n" },
        .{ .steps = &.{.{ .repository = "a/r" }} },
    };
    var source = try testgit.Repo.init(gpa, io, &.{});
    defer source.deinit();
    try source.writeFile(io, "a", "a\n");
    try source.exec(io, &.{ "add", "-A" });
    try source.exec(io, &.{ "commit", "-q", "-m", "a" });
    for (std.enums.values(Tracked)) |tracked| for (below, 0..) |case, n| {
        var git = try testgit.Repo.copyOf(gpa, io, &source);
        defer git.deinit();
        switch (tracked) {
            .plain => {},
            .conflicted => {
                const blob = try git.line(io, &.{ "rev-parse", "HEAD:a" });
                defer gpa.free(blob);
                const entries = try gpa.print("0 {0s}\ta\n100644 {0s} 2\ta\n100644 {0s} 3\ta\n", .{blob});
                defer gpa.free(entries);
                gpa.free(try git.runInput(io, &.{ "update-index", "--index-info" }, entries));
            },
            .skipped => try git.exec(io, &.{ "update-index", "--skip-worktree", "a" }),
            .assumed => try git.exec(io, &.{ "update-index", "--assume-unchanged", "a" }),
        }
        try git.writeFile(io, ".git/info/exclude", case.ignored);
        try git.dir.deleteFile(io, "a");
        for (case.steps) |step| try step.take(io, &git);
        for ([_]worktree.StatusOptions.Untracked{ .normal, .all }) |untracked| for ([_]bool{ false, true }) |ignored| {
            errdefer std.debug.print("{t}, case {d}, {t}, ignored: {}\n", .{ tracked, n, untracked, ignored });
            const theirs = try git.run(io, &.{ "status", "--porcelain", if (untracked == .all) "-uall" else "-unormal", if (ignored) "--ignored" else "--no-ignored" });
            defer gpa.free(theirs);
            var repo = try repo_mod.Repository.open(gpa, io, git.dir, .{});
            defer repo.deinit(io);
            var state = try repo.loadWorktree(io, .{ .filters = .none });
            defer state.deinit(io);
            var index = try repo.openIndex(io);
            defer index.deinit();
            var result = try worktree.status(gpa, io, git.dir, .{ .index = &index, .db = repo.objectDatabase() }, .{ .rules = state.rules(), .head_tree = try repo.headTree(io), .untracked = untracked, .include_ignored = ignored, .programs = null });
            defer result.deinit();
            var ours: std.ArrayList(u8) = .empty;
            defer ours.deinit(gpa);
            // git lists the ignored paths after the others.
            for ([_]bool{ false, true }) |last| for (result.entries) |entry| {
                if ((entry.unstaged == .ignored) != last) continue;
                const letters = if (entry.conflicted) "AA" else switch (entry.unstaged) {
                    .deleted => " D",
                    .type_changed => " T",
                    .untracked => "??",
                    .ignored => "!!",
                    else => "  ",
                };
                try ours.print(gpa, "{s} {s}\n", .{ letters, entry.path });
            };
            try std.testing.expectEqualStrings(theirs, ours.items);
        };
    };
}

test "what gives way to a checkout, and what stops it with nothing touched, is what git's lets go" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    // A link needs a privilege Windows may not grant.
    const links = builtin.target.os.tag != .windows;
    const ways = [_]Way{
        // An ignored file or link where a directory goes.
        .{ .target = &.{.{ .file = "out/x" }}, .mine = &.{.{ .file = "out" }}, .ignored = "out\n" },
        .{ .target = &.{.{ .file = "out/x" }}, .mine = &.{.{ .link = "out" }}, .ignored = "out\n" },
        .{ .target = &.{.{ .file = "out/x" }}, .mine = &.{.{ .file = "out" }} },
        // What a directory holds where a file goes.
        .{ .base = &.{.{ .file = "d/t" }}, .target = &.{ .{ .remove = "d" }, .{ .file = "d" } }, .mine = &.{ .{ .file = "d/a.o" }, .{ .file = "d/build/a" } }, .ignored = "*.o\nbuild/\n" },
        .{ .base = &.{.{ .file = "d/t" }}, .target = &.{ .{ .remove = "d" }, .{ .file = "d" } }, .mine = &.{ .{ .file = "d/a.o" }, .{ .file = "d/mine" } }, .ignored = "*.o\n" },
        .{ .base = &.{.{ .file = "d/t" }}, .target = &.{ .{ .remove = "d" }, .{ .file = "d" } }, .mine = &.{.{ .repository = "d/tool" }}, .ignored = "tool\n" },
        .{ .base = &.{.{ .file = "d/t" }}, .target = &.{ .{ .remove = "d" }, .{ .file = "d" } }, .mine = &.{.{ .repository = "d/tool" }} },
        .{ .target = &.{.{ .file = "tool" }}, .mine = &.{.{ .file = "tool/a" }}, .ignored = "tool/\n" },
        // A tracked file whose directory is something else now.
        .{ .base = &.{.{ .file = "d/t" }}, .target = &.{.{ .remove = "d" }}, .mine = &.{ .{ .remove = "d" }, .{ .file = "d" } } },
        .{ .base = &.{.{ .file = "d/x" }}, .target = &.{.{ .remove = "d" }}, .mine = &.{ .{ .remove = "d" }, .{ .link = "d" } } },
        // Whatever stands where a submodule goes.
        .{ .target = &.{.{ .gitlink = "sub" }}, .mine = &.{.{ .file = "sub/mine" }} },
        .{ .target = &.{.{ .gitlink = "sub" }}, .mine = &.{.{ .repository = "sub" }} },
        .{ .target = &.{.{ .gitlink = "sub" }}, .mine = &.{.{ .file = "sub" }} },
        .{ .target = &.{.{ .gitlink = "sub" }}, .mine = &.{.{ .file = "sub" }}, .ignored = "sub\n" },
        .{ .base = &.{.{ .file = "sub" }}, .target = &.{ .{ .remove = "sub" }, .{ .gitlink = "sub" } } },
        // Names that differ in case alone: the same file where the
        // filesystem folds case, and two where it does not.
        .{ .base = &.{.{ .file = "Foo.txt" }}, .target = &.{ .{ .remove = "Foo.txt" }, .{ .file = "foo.txt" } } },
        .{ .base = &.{.{ .file = "Foo.txt" }}, .target = &.{ .{ .remove = "Foo.txt" }, .{ .file = "foo.txt" } }, .force = true },
        .{ .base = &.{.{ .file = "Foo.txt" }}, .target = &.{ .{ .remove = "Foo.txt" }, .{ .file = "foo.txt" } }, .mine = &.{.{ .text = .{ .path = "Foo.txt", .bytes = "mine\n" } }} },
        .{ .base = &.{.{ .file = "Dir/a" }}, .target = &.{ .{ .remove = "Dir" }, .{ .file = "dir/a" } } },
        .{ .base = &.{.{ .file = "Dir/a" }}, .target = &.{ .{ .remove = "Dir" }, .{ .file = "dir/a" } }, .mine = &.{.{ .file = "Dir/mine" }} },
        .{ .base = &.{.{ .file = "Out" }}, .target = &.{ .{ .remove = "Out" }, .{ .file = "out/x" } } },
        .{ .base = &.{.{ .file = "D/t" }}, .target = &.{ .{ .remove = "D" }, .{ .file = "d" } } },
        .{ .base = &.{.{ .file = "D/t" }}, .target = &.{ .{ .remove = "D" }, .{ .file = "d" } }, .mine = &.{.{ .file = "D/mine" }} },
        // A forced one replaces the same ignored files.
        .{ .target = &.{.{ .file = "out/x" }}, .mine = &.{.{ .file = "out" }}, .ignored = "out\n", .force = true },
        .{ .base = &.{.{ .file = "d/t" }}, .target = &.{ .{ .remove = "d" }, .{ .file = "d" } }, .mine = &.{ .{ .file = "d/a.o" }, .{ .file = "d/build/a" } }, .ignored = "*.o\nbuild/\n", .force = true },
        .{ .target = &.{.{ .gitlink = "sub" }}, .mine = &.{.{ .file = "sub/mine" }}, .force = true },
    };
    for (ways, 0..) |way, n| {
        const linked = for (way.mine) |step| {
            if (step == .link) break true;
        } else false;
        if (linked and !links) continue;
        expectGitsWay(gpa, io, way) catch |err| {
            std.debug.print("way {d}\n", .{n});
            return err;
        };
    }
}

/// A repository stopped in a merge: `both` changed on both sides, `gone`
/// deleted on ours and `dir/gone` too, `added` added on both.
fn conflictedFixture(gpa: std.mem.Allocator, io: Io) !testgit.Repo {
    var repo = try testgit.Repo.init(gpa, io, &.{});
    errdefer repo.deinit();
    for ([_][]const u8{ "both", "gone", "dir/gone", "keep" }) |path| try repo.writeFile(io, path, "base\n");
    try repo.exec(io, &.{ "add", "-A" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "base" });
    try repo.exec(io, &.{ "checkout", "-q", "-b", "side" });
    for ([_][]const u8{ "both", "gone", "dir/gone", "added" }) |path| try repo.writeFile(io, path, "theirs\n");
    try repo.exec(io, &.{ "add", "-A" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "theirs" });
    try repo.exec(io, &.{ "checkout", "-q", "main" });
    for ([_][]const u8{ "both", "added" }) |path| try repo.writeFile(io, path, "ours\n");
    try repo.exec(io, &.{ "rm", "-q", "gone", "dir/gone" });
    try repo.exec(io, &.{ "add", "-A" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "ours" });
    try repo.exec(io, &.{ "tag", "b" });
    var merged = try repo.capture(io, &.{ "merge", "-q", "side" });
    defer merged.deinit(gpa);
    try std.testing.expect(merged.code != 0);
    return repo;
}

test "a forced checkout ends a conflict: no stage of it left, and its file gone where the tree has none, as read-tree --reset -u does" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var ours = try conflictedFixture(gpa, io);
    defer ours.deinit();
    var theirs = try testgit.Repo.copyOf(gpa, io, &ours);
    defer theirs.deinit();
    try std.testing.expect(!try refusesCheckout(gpa, io, &ours, true));
    try theirs.exec(io, &.{ "read-tree", "--reset", "-u", "b" });
    const expected = try standing(gpa, io, &theirs);
    defer gpa.free(expected);
    const actual = try standing(gpa, io, &ours);
    defer gpa.free(actual);
    try std.testing.expectEqualStrings(expected, actual);
}

test "writePaths leaves a path it brings the index along for at stage zero alone" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var repo = try conflictedFixture(gpa, io);
    defer repo.deinit();
    var native = try repo_mod.Repository.open(gpa, io, repo.dir, .{});
    defer native.deinit(io);
    var index = try native.openIndex(io);
    defer index.deinit();
    const db = native.objectDatabase();
    const oid = try db.write(io, .blob, "settled\n");
    _ = try worktree.writePaths(gpa, io, repo.dir, .{ .index = &index, .db = db, .writes = &.{
        .{ .path = "both", .blob = .{ .mode = .file, .oid = oid } },
        .{ .path = "added", .blob = .{ .mode = .file, .oid = oid }, .index = false },
        .{ .path = "gone", .blob = null },
    } }, .{ .rules = .folder(null, null, .{ .without = &.{} }), .programs = null });
    try std.testing.expect(index.find("both").?.oid.eql(oid));
    for ([_]u2{ 1, 2, 3 }) |stage| {
        try std.testing.expect(index.findStage("both", stage) == null);
        try std.testing.expect(index.findStage("gone", stage) == null);
    }
    try std.testing.expect(index.find("added") == null);
    try std.testing.expect(index.findStage("added", 2) != null);
    // The sides that left the index are remembered.
    const undo = index.resolve_undo.?;
    try expect.equal(@as(usize, 2), undo.entries.items.len);
    try std.testing.expectEqualStrings("both", undo.entries.items[0].path);
    try std.testing.expectEqualStrings("gone", undo.entries.items[1].path);
}

test "resetIndex takes a conflict out of the index and remembers its sides, as git reset does" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var ours = try conflictedFixture(gpa, io);
    defer ours.deinit();
    var theirs = try testgit.Repo.copyOf(gpa, io, &ours);
    defer theirs.deinit();
    try theirs.exec(io, &.{ "reset", "-q" });
    {
        var native = try repo_mod.Repository.open(gpa, io, ours.dir, .{});
        defer native.deinit(io);
        var locked = try native.lockIndex(io);
        defer locked.deinit(io);
        _ = try worktree.resetIndex(gpa, io, .{ .index = &locked.index, .db = native.objectDatabase(), .tree = try treeNamed(gpa, io, &ours, "HEAD"), .patterns = null });
        try locked.commit(io);
    }
    const expected = try theirs.run(io, &.{ "ls-files", "--resolve-undo" });
    defer gpa.free(expected);
    const actual = try ours.run(io, &.{ "ls-files", "--resolve-undo" });
    defer gpa.free(actual);
    try std.testing.expect(expected.len != 0);
    try std.testing.expectEqualStrings(expected, actual);
    const their_index = try standing(gpa, io, &theirs);
    defer gpa.free(their_index);
    const our_index = try standing(gpa, io, &ours);
    defer gpa.free(our_index);
    try std.testing.expectEqualStrings(their_index, our_index);
}

/// `git checkout <rev> -- e` in `repo`: what `rev` has at `e` and below it.
fn restoreE(gpa: std.mem.Allocator, io: Io, repo: *testgit.Repo, rev: []const u8) !void {
    var arena_instance: std.heap.ArenaAllocator = .init(gpa);
    defer arena_instance.deinit();
    const arena = arena_instance.allocator();
    const name = try repo.line(io, &.{ "rev-parse", try arena.print("{s}^{{tree}}", .{rev}) });
    defer gpa.free(name);
    const tree = try Oid.parse(.sha1, name);
    var native = try repo_mod.Repository.open(gpa, io, repo.dir, .{});
    defer native.deinit(io);
    var locked = try native.lockIndex(io);
    defer locked.deinit(io);
    var state = try native.loadWorktree(io, .{ .filters = .none });
    defer state.deinit(io);
    const flat = try worktree.flatten(arena, io, native.objectDatabase(), tree);
    var writes: std.ArrayList(worktree.PathWrite) = .empty;
    var it = flat.iterator();
    while (it.next()) |item| {
        const path = item.key_ptr.*;
        if (!std.mem.eql(u8, path, "e") and !std.mem.startsWith(u8, path, "e/")) continue;
        try writes.append(arena, .{ .path = path, .blob = .{ .mode = item.value_ptr.mode, .oid = item.value_ptr.oid } });
    }
    _ = try worktree.writePaths(gpa, io, repo.dir, .{
        .index = &locked.index,
        .db = native.objectDatabase(),
        .writes = writes.items,
        .force = true,
        .replace_directories = true,
    }, .{ .rules = state.rules(), .programs = null });
    try locked.commit(io);
}

test "a path restored puts a file where a directory stands and a directory where a file does, as git checkout of a path does, and leaves a directory with an untracked file in it" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    // `file` has a file `e`, and `directory` a file `e/f`.
    var source = try testgit.Repo.init(gpa, io, &.{});
    defer source.deinit();
    try source.writeFile(io, "a", "a\n");
    try source.writeFile(io, "e", "a file\n");
    try source.exec(io, &.{ "add", "-A" });
    try source.exec(io, &.{ "commit", "-q", "-m", "file" });
    try source.exec(io, &.{ "branch", "file" });
    try source.dir.deleteFile(io, "e");
    try source.writeFile(io, "e/f", "in a directory\n");
    try source.exec(io, &.{ "add", "-A" });
    try source.exec(io, &.{ "commit", "-q", "-m", "directory" });
    try source.exec(io, &.{ "branch", "directory" });

    const Restore = struct {
        /// The branch checked out, and the one `e` is restored from.
        onto: []const u8 = "directory",
        from: []const u8 = "file",
        /// Taken out of the index before `mine`, its file left.
        untrack: ?[]const u8 = null,
        /// Left in conflict in the index.
        conflict: ?[]const u8 = null,
        mine: []const Step = &.{},
        ignored: []const u8 = "",
        /// git deletes it.
        kept: bool = false,
    };
    const cases = [_]Restore{
        .{},
        .{ .mine = &.{.{ .text = .{ .path = "e/f", .bytes = "mine\n" } }} },
        .{ .mine = &.{.{ .remove = "e/f" }} },
        .{ .mine = &.{.{ .dir = "e/x/y" }} },
        .{ .mine = &.{ .{ .file = "e/a.o" }, .{ .file = "e/build/a" } }, .ignored = "*.o\nbuild/\n" },
        .{ .mine = &.{ .{ .file = "e/a.o" }, .{ .file = "e/mine" } }, .ignored = "*.o\n", .kept = true },
        .{ .mine = &.{.{ .file = "e/x/mine" }}, .kept = true },
        .{ .mine = &.{.{ .repository = "e/tool" }}, .kept = true },
        .{ .untrack = "e/f", .kept = true },
        .{ .conflict = "e/f" },
        // From the branch that is checked out.
        .{ .onto = "file", .mine = &.{ .{ .remove = "e" }, .{ .dir = "e" } } },
        .{ .onto = "file", .mine = &.{ .{ .remove = "e" }, .{ .file = "e/mine" } }, .kept = true },
        .{ .onto = "file", .mine = &.{ .{ .remove = "e" }, .{ .file = "e/mine" } }, .ignored = "mine\n" },
        // A directory over a file.
        .{ .onto = "file", .from = "directory" },
        .{ .onto = "file", .from = "directory", .mine = &.{.{ .text = .{ .path = "e", .bytes = "mine\n" } }} },
        .{ .onto = "file", .from = "directory", .untrack = "e" },
        .{ .onto = "file", .from = "directory", .conflict = "e" },
        .{ .from = "directory", .mine = &.{ .{ .remove = "e" }, .{ .file = "e" } } },
    };
    for (cases, 0..) |case, n| {
        errdefer std.debug.print("restore case {d}\n", .{n});
        var ours = try testgit.Repo.copyOf(gpa, io, &source);
        defer ours.deinit();
        var theirs = try testgit.Repo.copyOf(gpa, io, &source);
        defer theirs.deinit();
        for ([_]*testgit.Repo{ &ours, &theirs }) |repo| {
            try repo.exec(io, &.{ "checkout", "-q", case.onto });
            try repo.writeFile(io, ".git/info/exclude", case.ignored);
            if (case.untrack orelse case.conflict) |path| try repo.exec(io, &.{ "rm", "-q", "--cached", path });
            if (case.conflict) |path| {
                const blob = try repo.line(io, &.{ "rev-parse", "HEAD:a" });
                defer gpa.free(blob);
                const entries = try gpa.print("100644 {0s} 1\t{1s}\n100644 {0s} 2\t{1s}\n100644 {0s} 3\t{1s}\n", .{ blob, path });
                defer gpa.free(entries);
                gpa.free(try repo.runInput(io, &.{ "update-index", "--index-info" }, entries));
            }
            for (case.mine) |step| try step.take(io, repo);
        }
        const before = try standing(gpa, io, &ours);
        defer gpa.free(before);
        try theirs.exec(io, &.{ "checkout", "-q", case.from, "--", "e" });
        const restored = restoreE(gpa, io, &ours, case.from);
        if (case.kept) try expect.failure(error.UntrackedWouldBeOverwritten, restored) else try restored;
        const expected = if (case.kept) try gpa.dupe(u8, before) else try standing(gpa, io, &theirs);
        defer gpa.free(expected);
        const actual = try standing(gpa, io, &ours);
        defer gpa.free(actual);
        try std.testing.expectEqualStrings(expected, actual);
    }
}

test "empty directories inside a directory give way with it, as git's checkout takes them" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    for ([_]bool{ false, true }) |force| try expectGitsWay(gpa, io, .{
        .base = &.{.{ .file = "d/t" }},
        .target = &.{ .{ .remove = "d" }, .{ .file = "d" } },
        .mine = &.{ .{ .dir = "d/e/f" }, .{ .dir = "d/g" } },
        .force = force,
    });
}

test "a populated submodule stays where the tree has a file, and the checkout is refused" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var repo = try testgit.Repo.init(gpa, io, &.{});
    defer repo.deinit();
    const module: Step = .{ .repository = "sub" };
    try module.take(io, &repo);
    try repo.exec(io, &.{ "-c", "advice.addEmbeddedRepo=false", "add", "sub" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "a" });
    const blob = try repo.runInput(io, &.{ "hash-object", "-w", "--stdin" }, "file\n");
    defer gpa.free(blob);
    var info: [128]u8 = undefined;
    try repo.exec(io, &.{ "update-index", "--cacheinfo", try std.mem.print(&info, "100644,{s},sub", .{std.mem.trimEnd(u8, blob, "\n")}) });
    try repo.exec(io, &.{ "commit", "-q", "-m", "b" });
    try repo.exec(io, &.{ "tag", "b" });
    try repo.exec(io, &.{ "reset", "-q", "HEAD~1" });
    for ([_]bool{ false, true }) |force| {
        try std.testing.expect(try refusesCheckout(gpa, io, &repo, force));
        try repo.dir.access(io, "sub/.git", .{});
        try repo.dir.access(io, "sub/inner", .{});
    }
}

test "a forced checkout overwrites local changes and untracked files, as read-tree --reset -u does" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var h = try Harness.init(gpa, io, &.{});
    defer h.deinit(io);

    try h.repo.writeFile(io, "change", "one\n");
    try h.repo.exec(io, &.{ "add", "-A" });
    try h.repo.exec(io, &.{ "commit", "-q", "-m", "a" });
    try h.repo.writeFile(io, "change", "two\n");
    try h.repo.writeFile(io, "new.txt", "new\n");
    try h.repo.exec(io, &.{ "add", "-A" });
    try h.repo.exec(io, &.{ "commit", "-q", "-m", "b" });
    const target_text = try h.repo.line(io, &.{ "rev-parse", "HEAD^{tree}" });
    defer gpa.free(target_text);
    const target = try Oid.parse(.sha1, target_text);
    try h.repo.exec(io, &.{ "checkout", "-q", "HEAD~1" });
    try h.repo.writeFile(io, "change", "mine\n");
    try h.repo.writeFile(io, "new.txt", "mine\n");

    try h.reload(gpa, io);
    _ = try worktree.checkout(gpa, io, h.repo.dir, .{ .index = &h.index, .db = &h.db, .tree = target, .mode = .force }, .{ .rules = .folder(null, null, .{ .without = &.{} }), .programs = null });
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("two\n", try h.repo.dir.readFile(io, "change", &buf));
    try std.testing.expectEqualStrings("new\n", try h.repo.dir.readFile(io, "new.txt", &buf));
    try h.index.write(io, h.git_dir, "index", .{ .lock = .{ .sync = .per_file } });
    // The index is the target and the working tree matches it; only
    // `HEAD`, which a checkout does not move, is behind.
    const status = try h.repo.run(io, &.{ "status", "--porcelain" });
    defer gpa.free(status);
    try std.testing.expectEqualStrings("M  change\nA  new.txt\n", status);
}

test "a file whose stat went stale is compared as it would be added, under the attributes above it" {
    // Touched, or written in the same tick of a coarse clock as the index:
    // the stat stops matching and the content decides. git reads it the
    // way it would add it, so a CRLF checkout and an expanded `$Id$` under
    // a directory's `.gitattributes` are no change; a changed line is.
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    try testgit.requireGit(gpa, io);
    var h = try Harness.init(gpa, io, &.{});
    defer h.deinit(io);

    try h.repo.writeFile(io, "sub/.gitattributes", "*.txt text eol=crlf\nid.txt ident\n");
    try h.repo.writeFile(io, "sub/crlf.txt", "one\ntwo\n");
    try h.repo.writeFile(io, "sub/id.txt", "$Id$\nx\n");
    try h.repo.exec(io, &.{ "add", "-A" });
    try h.repo.exec(io, &.{ "commit", "-q", "-m", "base" });
    for ([_][]const u8{ "sub/crlf.txt", "sub/id.txt" }) |path| try h.repo.dir.deleteFile(io, path);
    try h.repo.exec(io, &.{ "checkout", "--", "." });
    const crlf = try h.repo.readFile(io, "sub/crlf.txt");
    defer gpa.free(crlf);
    try std.testing.expectEqualStrings("one\r\ntwo\r\n", crlf);
    const id = try h.repo.readFile(io, "sub/id.txt");
    defer gpa.free(id);
    try std.testing.expect(std.mem.startsWith(u8, id, "$Id: "));

    const long_ago: Io.File.SetTimestampsOptions = .{ .modify_timestamp = .{ .new = .{ .nanoseconds = 1_000_000_000 * std.time.ns_per_s } } };
    for ([_][]const u8{ "sub/crlf.txt", "sub/id.txt" }) |path| try fs.setTimestamps(io, h.repo.dir, path, long_ago);
    try h.reload(gpa, io);
    for ([_][]const u8{ "sub/crlf.txt", "sub/id.txt" }) |path| {
        const entry = h.index.find(path).?;
        try std.testing.expect(!entry.stat.matches(try statOf(io, h.repo.dir, path), .{ .resolution = .nanosecond }));
        try std.testing.expect(!try worktree.differsFromIndex(gpa, io, h.repo.dir, .{ .index = &h.index, .entry = entry.*, .programs = null }, h.worktreeRules()));
    }
    // What it entered to read them, it gave back.
    try std.testing.expect(!h.attrs.entered_any);
    const status = try h.repo.run(io, &.{ "status", "--porcelain" });
    defer gpa.free(status);
    try std.testing.expectEqualStrings("", status);

    try h.repo.writeFile(io, "sub/crlf.txt", "one\r\nTWO\r\n");
    const changed = h.index.find("sub/crlf.txt").?;
    try std.testing.expect(try worktree.differsFromIndex(gpa, io, h.repo.dir, .{ .index = &h.index, .entry = changed.*, .programs = null }, h.worktreeRules()));
}

test "a touched file whose blob has CRLF endings is no change, to a checkout that changes it, as in git" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var h = try Harness.init(gpa, io, &.{});
    defer h.deinit(io);
    try h.repo.writeFile(io, "a.txt", "one\r\ntwo\r\n");
    try h.repo.exec(io, &.{ "add", "-A" });
    try h.repo.exec(io, &.{ "commit", "-q", "-m", "crlf" });
    try h.repo.writeFile(io, ".gitattributes", "* text=auto\n");
    try h.repo.exec(io, &.{ "add", ".gitattributes" });
    try h.repo.exec(io, &.{ "commit", "-q", "-m", "auto" });
    try h.repo.exec(io, &.{ "branch", "auto" });
    try h.repo.writeFile(io, "a.txt", "one\r\nTWO\r\n");
    try h.repo.exec(io, &.{ "commit", "-q", "-a", "-m", "change" });
    try h.repo.exec(io, &.{ "tag", "change" });
    try h.repo.exec(io, &.{ "checkout", "-q", "auto" });
    try fs.setTimestamps(io, h.repo.dir, "a.txt", .{ .modify_timestamp = .{ .new = .{ .nanoseconds = 1_000_000_000 * std.time.ns_per_s } } });
    try h.reload(gpa, io);
    const entry = h.index.find("a.txt").?;
    try std.testing.expect(!entry.stat.matches(try statOf(io, h.repo.dir, "a.txt"), .{ .resolution = .nanosecond }));
    try std.testing.expect(!try worktree.differsFromIndex(gpa, io, h.repo.dir, .{ .index = &h.index, .entry = entry.*, .db = &h.db, .programs = null }, h.worktreeRules()));
    _ = try worktree.checkout(gpa, io, h.repo.dir, .{
        .index = &h.index,
        .db = &h.db,
        .tree = try treeNamed(gpa, io, &h.repo, "change"),
        .mode = .replace_staged,
    }, .{ .rules = h.worktreeRules(), .programs = null });
    const now = try h.repo.readFile(io, "a.txt");
    defer gpa.free(now);
    try std.testing.expectEqualStrings("one\r\nTWO\r\n", now);
}

test "a submodule sparse patterns leave out loses its empty directory, and keeps one that holds something, as git's sparse-checkout does" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var h = try Harness.init(gpa, io, &.{});
    defer h.deinit(io);
    try h.repo.writeFile(io, "A/a", "a\n");
    try h.repo.writeFile(io, "B/b", "b\n");
    try h.repo.exec(io, &.{ "add", "-A" });
    const commit = "160000,1111111111111111111111111111111111111111,";
    try h.repo.exec(io, &.{ "update-index", "--add", "--cacheinfo", commit ++ "sub", "--cacheinfo", commit ++ "E/sub", "--cacheinfo", commit ++ "full" });
    try h.repo.exec(io, &.{ "commit", "-q", "-m", "one" });
    try h.repo.dir.createDirPath(io, "sub");
    try h.repo.dir.createDirPath(io, "E/sub");
    try h.repo.writeFile(io, "full/x", "x\n");
    var theirs = try testgit.Repo.copyOf(gpa, io, &h.repo);
    defer theirs.deinit();
    try theirs.exec(io, &.{ "sparse-checkout", "set", "--no-cone", "/A/" });

    try h.reload(gpa, io);
    var narrow = try sparse.Patterns.fromText(gpa, "/A/\n", .{});
    defer narrow.deinit();
    const out = try worktree.applySparse(gpa, io, h.repo.dir, .{ .index = &h.index, .db = &h.db, .patterns = &narrow }, .{ .rules = h.worktreeRules(), .programs = null });
    try expect.equal(@as(u32, 4), out.skipped);
    try expect.equal(@as(u32, 0), out.kept_dirty);
    try h.index.write(io, h.git_dir, "index", .{ .lock = .{ .sync = .per_file } });
    try h.repo.setConfig(io, "core.sparseCheckout", "true");
    const expected = try theirs.run(io, &.{ "ls-files", "-t" });
    defer gpa.free(expected);
    const actual = try h.repo.run(io, &.{ "ls-files", "-t" });
    defer gpa.free(actual);
    try std.testing.expectEqualStrings(expected, actual);
    for ([_]*testgit.Repo{ &h.repo, &theirs }) |r| {
        for ([_][]const u8{ "sub", "E", "B" }) |path| try std.testing.expect(try fs.statAt(io, r.dir, path) == null);
        try std.testing.expect(try fs.statAt(io, r.dir, "full/x") != null);
    }
}

test "a checkout that changes the attributes compares a file under the ones it has, not the ones it brings, as git does" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    const Case = struct { before: []const u8, after: []const u8, edited: ?[]const u8 };
    for ([_]Case{
        // Endings changed by hand are a change, though the tree checked out
        // would normalise them.
        .{ .before = "# none\n", .after = "*.txt text\n", .edited = "one\r\n" },
        // A file only touched is none, though the tree checked out keeps
        // endings as they are.
        .{ .before = "*.txt text eol=crlf\n", .after = "*.txt -text\n", .edited = null },
    }) |case| {
        var h = try Harness.init(gpa, io, &.{});
        defer h.deinit(io);
        try h.repo.writeFile(io, ".gitattributes", case.before);
        try h.repo.writeFile(io, "a.txt", "one\n");
        try h.repo.exec(io, &.{ "add", "-A" });
        try h.repo.exec(io, &.{ "commit", "-q", "-m", "before" });
        try h.repo.exec(io, &.{ "branch", "before" });
        try h.repo.writeFile(io, ".gitattributes", case.after);
        try h.repo.writeFile(io, "a.txt", "two\n");
        try h.repo.exec(io, &.{ "commit", "-q", "-a", "-m", "after" });
        try h.repo.exec(io, &.{ "tag", "after" });
        try h.repo.exec(io, &.{ "checkout", "-q", "before" });
        if (case.edited) |text| try h.repo.writeFile(io, "a.txt", text);
        try fs.setTimestamps(io, h.repo.dir, "a.txt", .{ .modify_timestamp = .{ .new = .{ .nanoseconds = 1_000_000_000 * std.time.ns_per_s } } });
        try h.reload(gpa, io);
        const standing_text = try h.repo.readFile(io, "a.txt");
        defer gpa.free(standing_text);
        try std.testing.expectEqualStrings("one\r\n", standing_text);

        const result = worktree.checkout(gpa, io, h.repo.dir, .{
            .index = &h.index,
            .db = &h.db,
            .tree = try treeNamed(gpa, io, &h.repo, "after"),
            .mode = .replace_staged,
        }, .{ .rules = h.worktreeRules(), .programs = null });
        if (case.edited != null) try expect.failure(error.LocalChangesWouldBeOverwritten, result) else _ = try result;
        const now = try h.repo.readFile(io, "a.txt");
        defer gpa.free(now);
        try std.testing.expectEqualStrings(case.edited orelse "two\n", now);
    }
}

fn statOf(io: Io, dir: Io.Dir, path: []const u8) !fs.Stat {
    return (try fs.statAt(io, dir, path)).?.stat;
}

test "a staging scan owns each name when allocation stops" {
    const io = std.testing.io;
    var folder = std.testing.tmpDir(.{ .iterate = true });
    defer folder.cleanup();
    try folder.dir.writeFile(io, .{ .sub_path = "file", .data = "contents\n" });
    {
        var no_resize = shakedown.alloc.NoResize.init(std.testing.allocator);
        try std.testing.checkAllAllocationFailures(no_resize.allocator(), stagingAllocationCase, .{folder.dir});
    }
}

fn stagingAllocationCase(gpa: std.mem.Allocator, wt: Io.Dir) !void {
    const io = std.testing.io;
    var private = std.testing.tmpDir(.{ .iterate = true });
    defer private.cleanup();
    try private.dir.createDirPath(io, "objects");
    var db = try odb_mod.Odb.open(gpa, io, private.dir, .sha1, .{});
    defer db.deinit(io);
    var staged = index_mod.Index.initEmpty(gpa, .sha1);
    defer staged.deinit();
    _ = try worktree.addAll(gpa, io, wt, .{ .index = &staged, .db = &db }, .{ .rules = .folder(null, null, .{ .without = &.{} }), .programs = null });
}

test "a directory that staging cannot open is not reported as deleted" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var folder = std.testing.tmpDir(.{ .iterate = true });
    defer folder.cleanup();
    try folder.dir.createDirPath(io, "blocked");
    try folder.dir.writeFile(io, .{ .sub_path = "blocked/file", .data = "still present\n" });
    var private = std.testing.tmpDir(.{ .iterate = true });
    defer private.cleanup();
    try private.dir.createDirPath(io, "objects");
    var db = try odb_mod.Odb.open(gpa, io, private.dir, .sha1, .{});
    defer db.deinit(io);
    var staged = index_mod.Index.initEmpty(gpa, .sha1);
    defer staged.deinit();
    _ = try worktree.addAll(gpa, io, folder.dir, .{ .index = &staged, .db = &db }, .{ .rules = .folder(null, null, .{ .without = &.{} }), .programs = null });
    // `blocked` cannot be opened, as the walk names it.
    const plan = [_]shakedown.IoPlan.Entry{.{ .at = .{ .nth = .{ .call = .dirOpenDir, .n = 1, .path = .{ .exact = "blocked" } } }, .fault = .{ .fail = error.AccessDenied }, .times = 0 }};
    const faults = try shakedown.FaultIo.init(gpa, io, .{ .plan = &plan, .track_paths = false });
    defer faults.deinit();
    const refused = faults.io();
    try expect.failure(error.AccessDenied, worktree.addAll(gpa, refused, folder.dir, .{ .index = &staged, .db = &db }, .{ .rules = .folder(null, null, .{ .without = &.{} }), .programs = null }));
    try std.testing.expect(staged.find("blocked/file") != null);
}

test "a working tree is read as deep as core.maxTreeDepth lets a tree be, and no partial result comes from a deeper one" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var folder = std.testing.tmpDir(.{ .iterate = true });
    defer folder.cleanup();
    const path = repeat("d/", 66) ++ "file";
    try folder.dir.createDirPath(io, std.Io.Dir.path.dirnamePosix(path).?);
    try folder.dir.writeFile(io, .{ .sub_path = path, .data = "deep\n" });
    var private = std.testing.tmpDir(.{ .iterate = true });
    defer private.cleanup();
    try private.dir.createDirPath(io, "objects");
    var db = try odb_mod.Odb.open(gpa, io, private.dir, .sha1, .{ .max_tree_depth = 64 });
    defer db.deinit(io);
    var staged = index_mod.Index.initEmpty(gpa, .sha1);
    defer staged.deinit();
    try expect.failure(error.TreeTooDeep, worktree.addAll(gpa, io, folder.dir, .{ .index = &staged, .db = &db }, .{ .rules = .folder(null, null, .{ .without = &.{} }), .programs = null }));
    try expect.failure(error.TreeTooDeep, worktree.status(gpa, io, folder.dir, .{ .index = &staged, .db = &db }, .{ .rules = .folder(null, null, .{ .without = &.{} }), .head_tree = null, .programs = null }));
    for ([_]worktree.StatusOptions.Untracked{ .normal, .all }) |untracked| {
        try expect.failure(error.TreeTooDeep, worktree.status(gpa, io, folder.dir, .{ .index = &staged, .db = &db }, .{ .rules = .folder(null, null, .{ .without = &.{} }), .head_tree = null, .programs = null, .untracked = untracked }));
    }

    // git's default is 2048.
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    try git.writeFile(io, path, "deep\n");
    var repo = try repo_mod.Repository.open(gpa, io, git.dir, .{});
    defer repo.deinit(io);
    var index = try repo.openIndex(io);
    defer index.deinit();
    const rules: worktree.Rules = .folder(null, null, .{ .without = &.{} });
    const inputs: worktree.Inputs = .{ .index = &index, .db = repo.objectDatabase() };
    {
        var listed = try worktree.list(gpa, io, git.dir, inputs, rules);
        defer listed.deinit();
        try expect.equal(1, listed.paths.len);
        try std.testing.expectEqualStrings(path, listed.paths[0]);
        var found = try worktree.status(gpa, io, git.dir, inputs, .{ .rules = rules, .head_tree = null, .programs = null, .untracked = .normal });
        defer found.deinit();
        try expect.equal(1, found.entries.len);
        try std.testing.expectEqualStrings("d/", found.entries[0].path);
    }
    _ = try worktree.addAll(gpa, io, git.dir, inputs, .{ .rules = rules, .programs = null });
    const tree = try worktree.writeTree(gpa, io, &index, repo.objectDatabase());
    try git.exec(io, &.{ "add", "-A" });
    const theirs = try git.line(io, &.{"write-tree"});
    defer gpa.free(theirs);
    var hex: [hash.max_hex_len]u8 = undefined;
    try std.testing.expectEqualStrings(theirs, tree.hex(&hex));
    var after = try worktree.status(gpa, io, git.dir, inputs, .{ .rules = rules, .head_tree = tree, .programs = null });
    defer after.deinit();
    try expect.equal(0, after.entries.len);
}

test "status and listing refuse a directory they could not read" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var folder = std.testing.tmpDir(.{ .iterate = true });
    defer folder.cleanup();
    try folder.dir.createDirPath(io, "blocked");
    try folder.dir.writeFile(io, .{ .sub_path = "blocked/file", .data = "untracked\n" });
    var private = std.testing.tmpDir(.{ .iterate = true });
    defer private.cleanup();
    try private.dir.createDirPath(io, "objects");
    var db = try odb_mod.Odb.open(gpa, io, private.dir, .sha1, .{});
    defer db.deinit(io);
    var staged = index_mod.Index.initEmpty(gpa, .sha1);
    defer staged.deinit();
    // `blocked` cannot be opened, as the walk names it.
    const plan = [_]shakedown.IoPlan.Entry{.{ .at = .{ .nth = .{ .call = .dirOpenDir, .n = 1, .path = .{ .exact = "blocked" } } }, .fault = .{ .fail = error.AccessDenied }, .times = 0 }};
    const faults = try shakedown.FaultIo.init(gpa, io, .{ .plan = &plan, .track_paths = false });
    defer faults.deinit();
    const refused = faults.io();
    try expect.failure(error.AccessDenied, worktree.status(gpa, refused, folder.dir, .{ .index = &staged, .db = &db }, .{ .rules = .folder(null, null, .{ .without = &.{} }), .head_tree = null, .programs = null }));
    try expect.failure(error.AccessDenied, worktree.list(gpa, refused, folder.dir, .{ .index = &staged, .db = &db }, .folder(null, null, .{ .without = &.{} })));
}

test "checkout writes files with git's modes, trimmed by the umask as git's are" {
    if (!Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var h = try Harness.init(gpa, io, &.{});
    defer h.deinit(io);
    try h.repo.writeFile(io, "plain.txt", "one\n");
    try h.repo.writeFile(io, "run.sh", "#!/bin/sh\n");
    try h.repo.exec(io, &.{ "add", "-A" });
    try h.repo.exec(io, &.{ "update-index", "--chmod=+x", "run.sh" });
    try h.repo.exec(io, &.{ "commit", "-q", "-m", "one" });
    const tree_text = try h.repo.line(io, &.{ "rev-parse", "HEAD^{tree}" });
    defer gpa.free(tree_text);
    try h.repo.dir.deleteFile(io, "plain.txt");
    try h.repo.dir.deleteFile(io, "run.sh");
    try h.repo.exec(io, &.{ "rm", "-q", "--cached", "plain.txt", "run.sh" });
    try h.reload(gpa, io);

    const mask: std.posix.mode_t = std.c.umask(0o027);
    defer _ = std.c.umask(mask);
    _ = try worktree.checkout(gpa, io, h.repo.dir, .{ .index = &h.index, .db = &h.db, .tree = try Oid.parse(.sha1, tree_text), .mode = .replace_staged }, .{ .rules = h.worktreeRules(), .programs = null });
    const plain = try h.repo.dir.statFile(io, "plain.txt", .{});
    const run = try h.repo.dir.statFile(io, "run.sh", .{});
    try expect.equal(@as(std.posix.mode_t, 0o640), @as(std.posix.mode_t, @intCast(@backingInt(plain.permissions))) & 0o777);
    try expect.equal(@as(std.posix.mode_t, 0o750), @as(std.posix.mode_t, @intCast(@backingInt(run.permissions))) & 0o777);
}

test "an executable file is written as one when core.fileMode is off, by every way of writing it, as git writes it" {
    if (!Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var h = try Harness.init(gpa, io, &.{});
    defer h.deinit(io);
    try h.repo.writeFile(io, "run.sh", "#!/bin/sh\n");
    try h.repo.exec(io, &.{ "add", "-A" });
    try h.repo.exec(io, &.{ "update-index", "--chmod=+x", "run.sh" });
    try h.repo.exec(io, &.{ "commit", "-q", "-m", "one" });
    try h.repo.setConfig(io, "core.fileMode", "false");
    const tree = try treeNamed(gpa, io, &h.repo, "HEAD");
    try h.reload(gpa, io);
    const oid = h.index.find("run.sh").?.oid;
    var rules = h.worktreeRules();
    rules.file_mode = false;

    var wide = try sparse.Patterns.fromText(gpa, "/*\n", .{});
    defer wide.deinit();
    const Writer = enum { git, checkout, paths, entry, sparse };
    for ([_]Writer{ .git, .checkout, .paths, .entry, .sparse }) |way| {
        h.repo.dir.deleteFile(io, "run.sh") catch |err| if (err != error.FileNotFound) return err;
        switch (way) {
            .git => try h.repo.exec(io, &.{ "checkout", "-q", "--", "run.sh" }),
            .checkout => _ = try worktree.checkout(gpa, io, h.repo.dir, .{ .index = &h.index, .db = &h.db, .tree = tree, .mode = .force }, .{ .rules = rules, .programs = null }),
            .paths => _ = try worktree.writePaths(gpa, io, h.repo.dir, .{ .index = &h.index, .db = &h.db, .writes = &.{
                .{ .path = "run.sh", .blob = .{ .mode = .exec, .oid = oid } },
            } }, .{ .rules = rules, .programs = null }),
            .entry => {
                var conv: convert.Session = .open(gpa, io, .{ .wt = .of(h.repo.dir), .kind = .sha1, .filters = rules.filters, .programs = null });
                defer conv.deinit(io);
                _ = try worktree.writeEntry(gpa, io, h.repo.dir, .{ .db = &h.db, .conv = &conv, .path = "run.sh", .mode = .exec, .oid = oid, .rules = rules });
            },
            .sparse => {
                h.index.find("run.sh").?.skip_worktree = true;
                _ = try worktree.applySparse(gpa, io, h.repo.dir, .{ .index = &h.index, .db = &h.db, .patterns = &wide }, .{ .rules = rules, .programs = null });
            },
        }
        const run = try h.repo.dir.statFile(io, "run.sh", .{});
        expect.equal(@as(std.posix.mode_t, 0o100), @as(std.posix.mode_t, @intCast(@backingInt(run.permissions))) & 0o100) catch |err| {
            std.debug.print("way {t}\n", .{way});
            return err;
        };
    }
}

test "checkout writes the same files, index and error whatever the number of tasks" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var h = try Harness.init(gpa, io, &.{});
    defer h.deinit(io);
    // More files than one batch holds, and a folder that refuses writes.
    const plan = [_]shakedown.IoPlan.Entry{.{ .at = .{ .nth = .{ .call = .dirCreateFile, .n = 1, .path = .{ .prefix = "locked/" } } }, .fault = .{ .fail = error.AccessDenied }, .times = 0 }};
    const faults = try shakedown.FaultIo.init(gpa, io, .{ .plan = &plan, .track_paths = false });
    defer faults.deinit();
    var name: [64]u8 = undefined;
    var text: [64]u8 = undefined;
    for (0..1500) |i| {
        const folder = if (i % 50 == 0) "locked" else "open";
        try h.repo.writeFile(io, try std.mem.print(&name, "{s}/d{d}/f{d}", .{ folder, i % 7, i }), try std.mem.print(&text, "{d} first\n", .{i}));
    }
    try h.repo.exec(io, &.{ "add", "-A" });
    try h.repo.exec(io, &.{ "commit", "-q", "-m", "one" });
    const first_text = try h.repo.line(io, &.{ "rev-parse", "HEAD^{tree}" });
    defer gpa.free(first_text);
    const first = try Oid.parse(.sha1, first_text);
    for (0..1500) |i| {
        const folder = if (i % 50 == 0) "locked" else "open";
        try h.repo.writeFile(io, try std.mem.print(&name, "{s}/d{d}/f{d}", .{ folder, i % 7, i }), try std.mem.print(&text, "{d} second\n", .{i}));
    }
    try h.repo.exec(io, &.{ "commit", "-q", "-am", "two" });

    var seen: ?[]u8 = null;
    defer if (seen) |s| gpa.free(s);
    for ([_]usize{ 1, 2, 7 }) |workers| {
        try h.repo.exec(io, &.{ "reset", "-q", "--hard", "HEAD" });
        try h.reload(gpa, io);
        const result = worktree.checkout(gpa, faults.io(), h.repo.dir, .{ .index = &h.index, .db = &h.db, .tree = first, .mode = .replace_staged }, .{ .rules = h.worktreeRules(), .workers = workers, .programs = null });
        // What came back, what the index holds and what the files say.
        var record: std.Io.Writer.Allocating = .init(gpa);
        defer record.deinit();
        if (result) |_| try record.writer.writeAll("ok\n") else |err| try record.writer.print("{s}\n", .{@errorName(err)});
        var hex: [hash.max_hex_len]u8 = undefined;
        for (h.index.entries.items) |entry| try record.writer.print("{s} {s}\n", .{ entry.path, entry.oid.hex(&hex) });
        for (0..1500) |i| {
            const folder = if (i % 50 == 0) "locked" else "open";
            var buf: [64]u8 = undefined;
            try record.writer.writeAll(try h.repo.dir.readFile(io, try std.mem.print(&name, "{s}/d{d}/f{d}", .{ folder, i % 7, i }), &buf));
        }
        if (seen) |s| {
            try std.testing.expectEqualStrings(s, record.written());
        } else {
            try std.testing.expect(std.mem.startsWith(u8, record.written(), "AccessDenied\n"));
            seen = try gpa.dupe(u8, record.written());
        }
    }
}

/// A tree object's bytes from raw entries, in the order given: a hostile
/// tree may hold a name twice, which `Tree.Builder` refuses to write.
fn rawTree(gpa: std.mem.Allocator, io: Io, db: *odb_mod.Odb, entries: []const struct { mode: []const u8, name: []const u8, oid: Oid }) !Oid {
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(gpa);
    for (entries) |e| {
        try bytes.print(gpa, "{s} {s}\x00", .{ e.mode, e.name });
        try bytes.appendSlice(gpa, e.oid.raw());
    }
    return db.write(io, .tree, bytes.items);
}

/// `a/hooks/post-checkout`, an executable, under a tree named `a`.
fn hookTree(gpa: std.mem.Allocator, io: Io, db: *odb_mod.Odb) !Oid {
    const script = try db.write(io, .blob, "#!/bin/sh\necho owned\n");
    const hooks = try rawTree(gpa, io, db, &.{.{ .mode = "100755", .name = "post-checkout", .oid = script }});
    return rawTree(gpa, io, db, &.{.{ .mode = "40000", .name = "hooks", .oid = hooks }});
}

fn expectNoHook(io: Io, h: *Harness) !void {
    try expect.failure(error.FileNotFound, h.git_dir.access(io, "hooks/post-checkout", .{}));
}

test "a tree holding a link and a directory of one name is refused before anything is written, and git writes no hook either" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var h = try Harness.init(gpa, io, &.{});
    defer h.deinit(io);
    const link = try h.db.write(io, .blob, ".git");
    const a = try hookTree(gpa, io, &h.db);
    // `120000 a -> .git` and then `40000 a`: written in order, the hook
    // would land in `.git/hooks`.
    const tree = try rawTree(gpa, io, &h.db, &.{
        .{ .mode = "120000", .name = "a", .oid = link },
        .{ .mode = "40000", .name = "a", .oid = a },
    });
    var refusal: worktree.Refusal = .{};
    try expect.failure(error.UnsafePath, worktree.checkout(gpa, io, h.repo.dir, .{ .index = &h.index, .db = &h.db, .tree = tree, .mode = .replace_staged }, .{
        .rules = h.worktreeRules(),
        .refusal = &refusal,
        .programs = null,
    }));
    try expect.equal(path_mod.Reason.path_collision, refusal.reason.?);
    try std.testing.expectEqualStrings("a", refusal.path());
    try expect.failure(error.FileNotFound, h.repo.dir.access(io, "a", .{}));
    try expectNoHook(io, &h);

    var hex: [hash.max_hex_len]u8 = undefined;
    var git = try h.repo.capture(io, &.{ "read-tree", "-u", "--reset", tree.hex(&hex) });
    git.deinit(gpa);
    try expectNoHook(io, &h);
}

test "a link and a directory whose names a folding filesystem makes one are refused, and nothing reaches .git on any filesystem" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    for ([_]bool{ true, false }) |ignore_case| {
        var h = try Harness.init(gpa, io, &.{});
        defer h.deinit(io);
        const link = try h.db.write(io, .blob, ".git");
        const a = try hookTree(gpa, io, &h.db);
        const tree = try rawTree(gpa, io, &h.db, &.{
            .{ .mode = "120000", .name = "A", .oid = link },
            .{ .mode = "40000", .name = "a", .oid = a },
        });
        var rules = h.worktreeRules();
        rules.ignore_case = ignore_case;
        var refusal: worktree.Refusal = .{};
        const result = worktree.checkout(gpa, io, h.repo.dir, .{ .index = &h.index, .db = &h.db, .tree = tree, .mode = .replace_staged }, .{ .rules = rules, .refusal = &refusal, .programs = null });
        if (ignore_case) {
            try expect.failure(error.UnsafePath, result);
            try expect.equal(path_mod.Reason.path_collision, refusal.reason.?);
        } else if (result) |_| {} else |err| switch (err) {
            // A filesystem that folds case anyway: the link is found on the
            // way down and the write past it refused, or, where a link
            // could not be made, the file written in its place stands in
            // the way.
            error.UnsafePath => try expect.equal(path_mod.Reason.beyond_symlink, refusal.reason.?),
            error.NotDir => {},
            else => return err,
        }
        try expectNoHook(io, &h);
    }
}

test "an index entry no checkout would write is refused, not removed, when the tree goes without it" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var h = try Harness.init(gpa, io, &.{});
    defer h.deinit(io);
    try h.repo.writeFile(io, "f", "tracked\n");
    try h.repo.exec(io, &.{ "add", "-A" });
    try h.repo.exec(io, &.{ "commit", "-q", "-m", "one" });
    const tree_text = try h.repo.line(io, &.{ "rev-parse", "HEAD^{tree}" });
    defer gpa.free(tree_text);
    const tree = try Oid.parse(.sha1, tree_text);
    try h.reload(gpa, io);

    // An index another program wrote, naming the repository's own config:
    // `add` refuses such a path, so it goes in as a hostile file would.
    const blob = try h.db.write(io, .blob, "x\n");
    try h.index.entries.insert(gpa, 0, .{ .path = try gpa.dupe(u8, ".git/config"), .oid = blob, .mode = .file });

    try expect.failure(error.UnsafePath, worktree.checkout(gpa, io, h.repo.dir, .{ .index = &h.index, .db = &h.db, .tree = tree, .mode = .force }, .{ .rules = h.worktreeRules(), .programs = null }));
    try h.repo.dir.access(io, ".git/config", .{});
}

test "a gitlink replaces what the caller last saw at its path and nothing else" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var h = try Harness.init(gpa, io, &.{});
    defer h.deinit(io);
    const wt = h.repo.dir;
    const rules = h.worktreeRules();
    var conv: convert.Session = .open(gpa, io, .{ .wt = .of(wt), .kind = .sha1, .filters = rules.filters, .programs = null });
    defer conv.deinit(io);
    const path = try path_mod.checked("sub", .{ .use = .worktree, .protect = rules.protect });
    var options: worktree.WriteEntryOptions = .{ .db = &h.db, .conv = &conv, .path = "sub", .mode = .gitlink, .oid = .zero(.sha1), .rules = rules };

    try h.repo.writeFile(io, "sub", "seen\n");
    options.replacing = try worktree.Standing.at(io, wt, .sha1, path);
    try h.repo.writeFile(io, "sub", "changed\n");
    try expect.failure(error.LocalChangesWouldBeOverwritten, worktree.writeEntry(gpa, io, wt, options));
    const kept = try h.repo.readFile(io, "sub");
    defer gpa.free(kept);
    try std.testing.expectEqualStrings("changed\n", kept);

    options.replacing = try worktree.Standing.at(io, wt, .sha1, path);
    _ = try worktree.writeEntry(gpa, io, wt, options);
    try expect.equal(Io.File.Kind.directory, (try fs.statAt(io, wt, "sub")).?.kind);

    // A directory stays as it is, and one that has come since is not taken.
    try h.repo.writeFile(io, "sub/mine", "mine\n");
    options.replacing = .absent;
    try expect.failure(error.LocalChangesWouldBeOverwritten, worktree.writeEntry(gpa, io, wt, options));
    options.replacing = .directory;
    _ = try worktree.writeEntry(gpa, io, wt, options);
    try wt.access(io, "sub/mine", .{});
}

test "nothing stands as it was at a path with no directory above it" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try path_mod.checked("d/f", .{ .use = .worktree, .protect = .{} });
    const was = try worktree.Standing.at(io, tmp.dir, .sha1, path);
    try std.testing.expect(was == .absent);
    try expect.failure(error.LocalChangesWouldBeOverwritten, was.require(io, tmp.dir, path));
    try tmp.dir.createDirPath(io, "d");
    try was.require(io, tmp.dir, path);
}

test "nothing stands as it was at a path whose directory has become a link" {
    // A link needs a privilege Windows may not grant.
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "elsewhere");
    try tmp.dir.symLink(io, "elsewhere", "d", .{ .is_directory = true });
    const path = try path_mod.checked("d/f", .{ .use = .worktree, .protect = .{} });
    try expect.failure(error.LocalChangesWouldBeOverwritten, worktree.Standing.require(.absent, io, tmp.dir, path));
}

test "nothing is written or removed past a symbolic link in the working tree, and a forced checkout replaces the link as git's does" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var h = try Harness.init(gpa, io, &.{});
    defer h.deinit(io);
    try h.repo.writeFile(io, "d/f", "tracked\n");
    try h.repo.exec(io, &.{ "add", "-A" });
    try h.repo.exec(io, &.{ "commit", "-q", "-m", "one" });
    const tree_text = try h.repo.line(io, &.{ "rev-parse", "HEAD^{tree}" });
    defer gpa.free(tree_text);
    const tree = try Oid.parse(.sha1, tree_text);

    // `d` is now an untracked link to a directory beside it.
    try h.repo.exec(io, &.{ "rm", "-q", "--cached", "d/f" });
    try h.repo.dir.deleteTree(io, "d");
    try h.repo.writeFile(io, "elsewhere/keep", "mine\n");
    h.repo.dir.symLink(io, "elsewhere", "d", .{ .is_directory = true }) catch |err| switch (err) {
        // A link needs a privilege Windows may not grant.
        error.AccessDenied, error.PermissionDenied => return error.SkipZigTest,
        else => |e| return e,
    };
    try h.reload(gpa, io);

    var refusal: worktree.Refusal = .{};
    const options: worktree.CheckoutOptions = .{ .rules = h.worktreeRules(), .refusal = &refusal, .programs = null };
    try expect.failure(error.UnsafePath, worktree.writePaths(gpa, io, h.repo.dir, .{ .index = &h.index, .db = &h.db, .writes = &.{
        .{ .path = "d/f", .blob = .{ .mode = .file, .oid = (try h.db.write(io, .blob, "tracked\n")) } },
    } }, options));
    try expect.equal(path_mod.Reason.beyond_symlink, refusal.reason.?);
    try expect.failure(error.FileNotFound, h.repo.dir.access(io, "elsewhere/f", .{}));

    // Removing `d/keep` removes nothing: it is not the working tree's.
    try worktree.removeEntry(io, h.repo.dir, "d/keep", .{});
    try h.repo.dir.access(io, "elsewhere/keep", .{});

    _ = try worktree.checkout(gpa, io, h.repo.dir, .{ .index = &h.index, .db = &h.db, .tree = tree, .mode = .force }, options);
    const d = (try fs.statAt(io, h.repo.dir, "d")).?;
    try expect.equal(Io.File.Kind.directory, d.kind);
    try h.repo.dir.access(io, "d/f", .{});
    try expect.failure(error.FileNotFound, h.repo.dir.access(io, "elsewhere/f", .{}));
    try h.repo.dir.access(io, "elsewhere/keep", .{});
}

test "a wider sparse pattern brings a link back as a link and a submodule back as its empty directory, as git does" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var h = try Harness.init(gpa, io, &.{});
    defer h.deinit(io);
    // A link needs a privilege on Windows, where git writes it as a file.
    const links = builtin.target.os.tag != .windows;
    try h.repo.writeFile(io, "top", "top\n");
    try h.repo.writeFile(io, "dir/file", "file\n");
    if (links) try h.repo.dir.symLink(io, "file", "dir/link", .{});
    try h.repo.exec(io, &.{ "add", "-A" });
    // A submodule's commit, which this repository's objects do not hold.
    try h.repo.exec(io, &.{ "update-index", "--add", "--cacheinfo", "160000,1111111111111111111111111111111111111111,dir/sub" });
    try h.repo.exec(io, &.{ "commit", "-q", "-m", "one" });
    try h.reload(gpa, io);

    try h.git_dir.createDirPath(io, "info");
    try h.git_dir.writeFile(io, .{ .sub_path = "info/sparse-checkout", .data = "/*\n!/dir/\n" });
    var narrow = (try sparse.Patterns.load(gpa, io, h.git_dir, .{ .case_fold = false })).?;
    defer narrow.deinit();
    _ = try worktree.applySparse(gpa, io, h.repo.dir, .{ .index = &h.index, .db = &h.db, .patterns = &narrow }, .{ .rules = .folder(null, null, .{ .without = &.{} }), .programs = null });
    try expect.failure(error.FileNotFound, h.repo.dir.access(io, "dir/file", .{}));
    try h.repo.dir.deleteTree(io, "dir");

    try h.git_dir.writeFile(io, .{ .sub_path = "info/sparse-checkout", .data = "/*\n" });
    var wide = (try sparse.Patterns.load(gpa, io, h.git_dir, .{ .case_fold = false })).?;
    defer wide.deinit();
    const back = try worktree.applySparse(gpa, io, h.repo.dir, .{ .index = &h.index, .db = &h.db, .patterns = &wide }, .{ .rules = h.worktreeRules(), .programs = null });
    try expect.equal(@as(u32, if (links) 3 else 2), back.restored);
    try expect.equal(Io.File.Kind.directory, (try fs.statAt(io, h.repo.dir, "dir/sub")).?.kind);
    if (links) {
        try expect.equal(Io.File.Kind.sym_link, (try fs.statAt(io, h.repo.dir, "dir/link")).?.kind);
        var buf: [16]u8 = undefined;
        try std.testing.expectEqualStrings("file", buf[0..try h.repo.dir.readLink(io, "dir/link", &buf)]);
    }

    // git calls the result clean.
    try h.index.write(io, h.git_dir, "index", .{ .lock = .{ .sync = .per_file } });
    try h.repo.setConfig(io, "core.sparseCheckout", "true");
    const status = try h.repo.run(io, &.{ "status", "--porcelain" });
    defer gpa.free(status);
    try std.testing.expectEqualStrings("", status);
}

test "a tree with names only Windows refuses checks out elsewhere as git checks it out" {
    // git itself refuses these names on Windows.
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var h = try Harness.init(gpa, io, &.{});
    defer h.deinit(io);
    const names = [_][]const u8{ "drivers/i2c/aux.c", "a\tb", "t.", "v1 ", "con", "x:y" };
    for (names) |path| try h.repo.writeFile(io, path, "kernel\n");
    try h.repo.exec(io, &.{ "add", "-A" });
    try h.repo.exec(io, &.{ "commit", "-q", "-m", "one" });
    const tree_text = try h.repo.line(io, &.{ "rev-parse", "HEAD^{tree}" });
    defer gpa.free(tree_text);
    for (names) |path| try h.repo.dir.deleteFile(io, path);
    try h.repo.exec(io, &.{ "rm", "-q", "--cached", "-r", "." });
    try h.reload(gpa, io);

    const out = try worktree.checkout(gpa, io, h.repo.dir, .{ .index = &h.index, .db = &h.db, .tree = try Oid.parse(.sha1, tree_text), .mode = .replace_staged }, .{ .rules = h.worktreeRules(), .programs = null });
    try expect.equal(@as(u32, names.len), out.written);
    try h.index.write(io, h.git_dir, "index", .{ .lock = .{ .sync = .per_file } });
    const status = try h.repo.run(io, &.{ "status", "--porcelain" });
    defer gpa.free(status);
    try std.testing.expectEqualStrings("", status);
}

/// What `git check-attr -a` says of `path`, and what relic's lookup says,
/// each as sorted `name: value` lines.
fn expectCheckAttr(gpa: std.mem.Allocator, io: Io, h: *Harness, path: []const u8) !void {
    const said = try h.repo.run(io, &.{ "check-attr", "-a", "--", path });
    defer gpa.free(said);
    var theirs: std.ArrayList([]const u8) = .empty;
    defer theirs.deinit(gpa);
    var lines = std.mem.splitScalar(u8, said, '\n');
    while (lines.next()) |line| if (line.len != 0) try theirs.append(gpa, line[path.len + 2 ..]);

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    try h.attrs.enter(io, .{ .wt = .of(h.repo.dir), .behind = null }, path);
    const found = try h.attrs.lookup(a, path, .file);
    var ours: std.ArrayList([]const u8) = .empty;
    for (found.items) |item| {
        const value = switch (item.state) {
            .set => "set",
            .unset => "unset",
            .value => |v| v,
            .unspecified => continue,
        };
        try ours.append(a, try a.print("{s}: {s}", .{ item.name, value }));
    }
    order.bytes([]const u8, theirs.items);
    order.bytes([]const u8, ours.items);
    expect.equal(theirs.items.len, ours.items.len) catch |err| {
        std.debug.print("{s}: git {any}, relic {any}\n", .{ path, theirs.items, ours.items });
        return err;
    };
    for (theirs.items, ours.items) |x, y| try std.testing.expectEqualStrings(x, y);
}

test "attributes resolve as git check-attr resolves them: the last assignment of a line, macros once and only when set, and only from the top" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var h = try Harness.init(gpa, io, &.{});
    defer h.deinit(io);
    try h.repo.writeFile(io, ".gitattributes",
        \\[attr]m x y=1
        \\[attr]n p
        \\* a -a m -x
        \\sub/* !m
        \\val/* m=foo
        \\top/* n
        \\
    );
    // A macro further down is git's "not allowed", and ignored.
    try h.repo.writeFile(io, "sub/.gitattributes", "[attr]inner z\n* inner\n");
    // info/attributes outranks the root's file, its macro too.
    try h.git_dir.createDirPath(io, "info");
    try h.git_dir.writeFile(io, .{ .sub_path = "info/attributes", .data = "[attr]n q\n" });
    try h.attrs.loadGlobal(io, h.git_dir, null, null);
    // A .gitattributes that is a link is not followed.
    if (builtin.target.os.tag != .windows) {
        try h.repo.writeFile(io, "elsewhere.attrs", "* evil\n");
        try h.repo.dir.createDirPath(io, "link");
        try h.repo.dir.symLink(io, "../elsewhere.attrs", "link/.gitattributes", .{});
        try expectCheckAttr(gpa, io, &h, "link/f");
    }
    for ([_][]const u8{ "f", "sub/f", "val/f", "top/f" }) |path| try expectCheckAttr(gpa, io, &h, path);
}

/// The ignore lines the glob differentials below share: git's line grammar
/// at its edges, the probes the glob design names, and a pattern far longer
/// than one match takes on the stack.
const glob_lines = "tabbed\t\nspaced   \nkept\\ \n\\#hash\n\\!bang\n*.log\n!keep.log\nbuild/\n/root-only\n" ++
    "doc/*.txt\nsr**/wild.zig\na/**/z\n[[:upper:]]*.c\nx[abc\n" ++ "long/" ++ repeat("*", 1100) ++ "z\n";

test "ignore rules decide every path as git check-ignore decides it" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var h = try Harness.init(gpa, io, &.{});
    defer h.deinit(io);
    try h.repo.writeFile(io, ".gitignore", glob_lines);
    try h.repo.dir.createDirPath(io, "build");
    // git init sets core.ignoreCase where the filesystem folds case, and
    // git folds the patterns then.
    const fold = try h.repo.line(io, &.{ "config", "--bool", "--default", "false", "core.ignorecase" });
    defer gpa.free(fold);
    var rules = ignore.init(gpa, .{ .case_fold = std.mem.eql(u8, fold, "true") });
    defer rules.deinit();
    try rules.addText(glob_lines, .{ .group = .directory, .source = ".gitignore" });

    const all_paths = [_]struct { []const u8, bool }{
        .{ "tabbed", false },     .{ "spaced", false },          .{ "kept ", false },
        .{ "#hash", false },      .{ "!bang", false },           .{ "a.log", false },
        .{ "keep.log", false },   .{ "sub/keep.log", false },    .{ "build", true },
        .{ "build/x.o", false },  .{ "root-only", false },       .{ "sub/root-only", false },
        .{ "doc/a.txt", false },  .{ "other/doc/a.txt", false }, .{ "src/worktree/wild.zig", false },
        .{ "srwild.zig", false }, .{ "src/wild.zig", false },    .{ "a/b/c/z", false },
        .{ "a/z", false },        .{ "Upper.c", false },         .{ "lower.c", false },
        .{ "x[abc", false },      .{ "long/xyz", false },        .{ "long/x/z", false },
        .{ "long/xy", false },
    };
    var kept: [all_paths.len]struct { []const u8, bool } = undefined;
    var kept_len: usize = 0;
    for (all_paths) |p| {
        kept[kept_len] = p;
        kept_len += 1;
    }
    const paths = kept[0..kept_len];
    var input: std.ArrayList(u8) = .empty;
    defer input.deinit(gpa);
    for (paths) |p| try input.print(gpa, "{s}\x00", .{p[0]});
    // `-z`: source, line, pattern and path, each ended by a NUL, the first
    // three empty when nothing matched; nothing is quoted.
    const said = try h.repo.answer(io, &.{ "check-ignore", "--no-index", "--stdin", "-z", "-v", "-n" }, input.items, &.{ 0, 1 });
    defer gpa.free(said);
    var fields = std.mem.splitScalar(u8, said, 0);
    for (paths) |p| {
        _ = fields.next() orelse "";
        const line_text = fields.next() orelse "";
        const pattern = fields.next() orelse "";
        const path = fields.next() orelse "";
        std.testing.expectEqualStrings(p[0], path) catch |err| {
            std.debug.print("git check-ignore said:\n{s}\n", .{said});
            return err;
        };
        const decided: ?u32 = if (line_text.len == 0) null else try std.fmt.parseUnsigned(u32, line_text, 10);
        // A `!` pattern re-included the path.
        const theirs = decided != null and pattern[0] != '!';
        const ours = rules.matchPath(p[0], if (p[1]) .dir else .file);
        expect.equal(theirs, ours.excluded) catch |err| {
            std.debug.print("{s}: git line {s}, {s}\n", .{ p[0], line_text, pattern });
            return err;
        };
        try expect.equal(decided, if (ours.by) |by| by.line else null);
    }
}

test "attributes match globs as git check-attr matches them" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var h = try Harness.init(gpa, io, &.{});
    defer h.deinit(io);
    // Sixty-five brackets: more than one match holds on the stack.
    // git folds the patterns where git init found a folding filesystem.
    const fold = try h.repo.line(io, &.{ "config", "--bool", "--default", "false", "core.ignorecase" });
    defer gpa.free(fold);
    const folded: attributes.Attrs = try .init(gpa, .{ .case_fold = std.mem.eql(u8, fold, "true") });
    h.attrs.deinit();
    h.attrs = folded;
    const many = repeat("[ab]", 65);
    try h.repo.writeFile(io, ".gitattributes", "*.txt t1\nsr**/wild.zig probe\n[[:upper:]]*.c upper\n" ++
        many ++ " many\nx[abc broken\na/**/z deep\n*.C\tfolded\n");
    for ([_][]const u8{
        "f.txt",   "src/worktree/wild.zig", "srwild.zig",           "src/wild.zig", "Upper.c",
        "lower.c", repeat("a", 65),         repeat("a", 64) ++ "c", "x[abc",        "a/b/c/z",
        "a/z",     "UPPER.C",
    }) |path| {
        try expectCheckAttr(gpa, io, &h, path);
    }
}

test "pathspecs choose the files git ls-files lists" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var h = try Harness.init(gpa, io, &.{});
    defer h.deinit(io);
    const files = [_][]const u8{ "src/worktree/wild.zig", "src/a.zig", "srcx/b.zig", "docs/README.md", "Upper.c", "top.zig" };
    for (files) |path| try h.repo.writeFile(io, path, "x\n");
    try h.repo.exec(io, &.{ "add", "-A" });
    const long = "src/" ++ repeat("*", 1100) ++ ".zig";
    for ([_][]const u8{
        // git_fnmatch matches what follows the literal prefix as a pattern
        // of its own: `**` after `sr` spans components.
        ":(glob)sr**/wild.zig", ":(glob)src**/wild.zig", ":(glob)src/*.zig",
        "*.zig",                "src/*.zig",             ":(icase)SRC/*",
        ":(exclude)*.md",       long,                    ":(glob)" ++ long,
        "[[:upper:]]*",
    }) |spec| {
        const said = try h.repo.run(io, &.{ "ls-files", "--", spec });
        defer gpa.free(said);
        var p = try pathspec.parse(gpa, &.{spec});
        defer p.deinit();
        var ours: std.ArrayList(u8) = .empty;
        defer ours.deinit(gpa);
        var sorted = files;
        order.bytes([]const u8, &sorted);
        for (sorted) |path| if (try p.matches(io, path)) try ours.print(gpa, "{s}\n", .{path});
        std.testing.expectEqualStrings(said, ours.items) catch |err| {
            std.debug.print("pathspec {s}\n", .{spec});
            return err;
        };
    }
}

test "without core.symlinks a link written as a file stays a link to status and add, as git keeps it" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var h = try Harness.init(gpa, io, &.{});
    defer h.deinit(io);
    try h.repo.writeFile(io, "target", "t\n");
    const link = try h.db.write(io, .blob, "target");
    const file = try h.db.write(io, .blob, "t\n");
    var builder: object.Tree.Builder = .init(gpa, .sha1);
    defer builder.deinit();
    try builder.add(.symlink, "link", link);
    try builder.add(.file, "target", file);
    const bytes = try builder.build();
    defer gpa.free(bytes);
    const tree = try h.db.write(io, .tree, bytes);

    var rules = h.worktreeRules();
    rules.symlinks = false;
    const out = try worktree.checkout(gpa, io, h.repo.dir, .{ .index = &h.index, .db = &h.db, .tree = tree, .mode = .force }, .{ .rules = rules, .programs = null });
    try expect.equal(@as(u32, 1), out.symlinks_as_files);
    // Every stat stale, so the content is what decides.
    for (h.index.entries.items) |*entry| entry.stat = .none;

    var st = try worktree.status(gpa, io, h.repo.dir, .{ .index = &h.index, .db = &h.db }, .{ .rules = rules, .head_tree = tree, .programs = null });
    defer st.deinit();
    try std.testing.expect(st.isClean());
    const added = try worktree.addAll(gpa, io, h.repo.dir, .{ .index = &h.index, .db = &h.db }, .{ .rules = rules, .programs = null });
    try expect.equal(@as(u32, 0), added.modified);
    try expect.equal(object.Mode.symlink, h.index.find("link").?.mode);

    // git, told the same, calls it clean.
    try h.index.write(io, h.git_dir, "index", .{ .lock = .{ .sync = .per_file } });
    try h.repo.setConfig(io, "core.symlinks", "false");
    var hex: [hash.max_hex_len]u8 = undefined;
    const commit = try h.repo.line(io, &.{ "commit-tree", tree.hex(&hex), "-m", "links" });
    defer gpa.free(commit);
    try h.repo.exec(io, &.{ "update-ref", "HEAD", commit });
    const said = try h.repo.run(io, &.{ "status", "--porcelain" });
    defer gpa.free(said);
    try std.testing.expectEqualStrings("", said);
}

test "status.showUntrackedFiles lists untracked files as git status lists them under each mode" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    try git.writeFile(io, "tracked", "t\n");
    try git.exec(io, &.{ "add", "tracked" });
    try git.exec(io, &.{ "commit", "-qm", "one" });
    try git.writeFile(io, "loose", "l\n");
    try git.writeFile(io, "dir/a", "a\n");
    try git.writeFile(io, "dir/deeper/b", "b\n");
    for ([_]?[]const u8{ null, "no", "normal", "all", "false", "true", "off", "1" }) |mode| {
        if (mode) |m| try git.setConfig(io, "status.showUntrackedFiles", m);
        var repo = try repo_mod.Repository.open(gpa, io, git.dir, .{});
        defer repo.deinit(io);
        const theirs = try git.run(io, &.{ "status", "--porcelain" });
        defer gpa.free(theirs);
        var index = try repo.openIndex(io);
        defer index.deinit();
        var state = try repo.loadWorktree(io, .{ .filters = .none });
        defer state.deinit(io);
        var result = try worktree.status(gpa, io, git.dir, .{ .index = &index, .db = repo.objectDatabase() }, .{
            .rules = state.rules(),
            .head_tree = try repo.headTree(io),
            .untracked = try worktree.StatusOptions.Untracked.configured(repo.configuration()),
            .programs = null,
        });
        defer result.deinit();
        var ours: std.ArrayList(u8) = .empty;
        defer ours.deinit(gpa);
        for (result.entries) |entry| if (entry.unstaged == .untracked) try ours.print(gpa, "?? {s}\n", .{entry.path});
        std.testing.expectEqualStrings(theirs, ours.items) catch |err| {
            std.debug.print("status.showUntrackedFiles={?s}\n", .{mode});
            return err;
        };
    }
    try git.setConfig(io, "status.showUntrackedFiles", "some");
    var repo = try repo_mod.Repository.open(gpa, io, git.dir, .{});
    defer repo.deinit(io);
    try expect.failure(error.InvalidUntrackedMode, worktree.StatusOptions.Untracked.configured(repo.configuration()));
}

test "attr.tree reads the attributes from a tree in place of the working tree's, as git's check-attr reads them" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    try git.writeFile(io, ".gitattributes", "*.txt text\n");
    try git.writeFile(io, "a.txt", "a\n");
    try git.writeFile(io, "sub/b.txt", "b\n");
    try git.writeFile(io, "sub/.gitattributes", "*.txt diff=sub\n");
    try git.exec(io, &.{ "add", "-A" });
    try git.exec(io, &.{ "commit", "-qm", "one" });
    try git.exec(io, &.{ "tag", "one" });
    try git.writeFile(io, ".gitattributes", "*.txt -text eol=crlf\n*.bin binary\n");
    try git.writeFile(io, "sub/.gitattributes", "b.txt foo=bar\n");
    try git.exec(io, &.{ "commit", "-qam", "two" });
    try git.exec(io, &.{ "tag", "-a", "-m", "annotated", "two-annotated" });
    // the working tree says something else again
    try git.writeFile(io, ".gitattributes", "*.txt diff=worktree\n");
    try git.writeFile(io, "sub/.gitattributes", "");

    const paths = [_][]const u8{ "a.txt", "sub/b.txt", "c.bin" };
    const short = try git.line(io, &.{ "rev-parse", "--short=7", "one" });
    defer gpa.free(short);
    const named = [_]?[]const u8{ null, "one", "HEAD", "two-annotated", "refs/tags/one", "nonexistent", "HEAD~1", "main^", "one^{tree}", "two-annotated^{}", "HEAD:sub", "HEAD:a.txt", "main@{1}", ":/one", "HEAD~9", short };
    for (named) |tree| {
        if (tree) |t| try git.setConfig(io, "attr.tree", t);
        var args: std.ArrayList([]const u8) = .empty;
        defer args.deinit(gpa);
        try args.appendSlice(gpa, &.{ "check-attr", "text", "eol", "diff", "foo", "binary", "--" });
        try args.appendSlice(gpa, &paths);
        const theirs = try git.run(io, args.items);
        defer gpa.free(theirs);

        var repo = try repo_mod.Repository.open(gpa, io, git.dir, .{});
        defer repo.deinit(io);
        var attrs = try repo.loadAttrs(io);
        defer attrs.deinit();
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        var ours: std.ArrayList(u8) = .empty;
        defer ours.deinit(gpa);
        for (paths) |path| {
            try attrs.enter(io, .{ .wt = .of(git.dir), .behind = null }, path);
            const found = try attrs.lookup(arena.allocator(), path, .file);
            for ([_][]const u8{ "text", "eol", "diff", "foo", "binary" }) |name| {
                const shown: []const u8 = if (found.get(name)) |state| switch (state) {
                    .set => "set",
                    .unset => "unset",
                    .unspecified => "unspecified",
                    .value => |v| v,
                } else "unspecified";
                try ours.print(gpa, "{s}: {s}: {s}\n", .{ path, name, shown });
            }
        }
        std.testing.expectEqualStrings(theirs, ours.items) catch |err| {
            std.debug.print("attr.tree={?s}\n", .{tree});
            return err;
        };
    }
}

/// `git add -A` in a copy of `git`, and `addAll` in it with `state`: the
/// blobs the two indexes name are the same.
fn expectAddsAlike(gpa: std.mem.Allocator, io: Io, git: *testgit.Repo, repo: *repo_mod.Repository, state: *repo_mod.Repository.WorktreeState) !void {
    var theirs = try testgit.Repo.copyOfUnrefreshed(gpa, io, git);
    defer theirs.deinit();
    try theirs.exec(io, &.{ "add", "-A" });
    {
        var locked = try repo.lockIndex(io);
        defer locked.deinit(io);
        _ = try worktree.addAll(gpa, io, git.dir, .{ .index = &locked.index, .db = repo.objectDatabase() }, .{ .rules = state.rules(), .programs = null });
        try locked.commit(io);
    }
    const want = try theirs.run(io, &.{ "ls-files", "-s" });
    defer gpa.free(want);
    const got = try git.run(io, &.{ "ls-files", "-s" });
    defer gpa.free(got);
    try std.testing.expectEqualStrings(want, got);
}

test "with attr.tree an add and a status take that tree's attributes through the whole walk, and again after it" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    // The tree has attributes, or none at all, where the working tree has.
    for ([_]bool{ true, false }) |named| {
        errdefer std.debug.print("the tree has attributes: {}\n", .{named});
        var git = try testgit.Repo.init(gpa, io, &.{});
        defer git.deinit();
        if (named) try git.writeFile(io, "sub/.gitattributes", "*.txt text\n");
        try git.writeFile(io, "plain", "x\n");
        try git.exec(io, &.{ "add", "-A" });
        try git.exec(io, &.{ "commit", "-qm", "one" });
        try git.exec(io, &.{ "tag", "one" });
        try git.setConfig(io, "attr.tree", "one");
        try git.writeFile(io, ".gitattributes", "*.txt text\n");
        try git.writeFile(io, "sub/.gitattributes", "*.txt -text\n");
        for ([_][]const u8{ "a.txt", "a/x.txt", "sub/x.txt", "z/x.txt" }) |path| try git.writeFile(io, path, "one\r\ntwo\r\n");

        var repo = try repo_mod.Repository.open(gpa, io, git.dir, .{});
        defer repo.deinit(io);
        var state = try repo.loadWorktree(io, .{ .filters = .none });
        defer state.deinit(io);
        try expectAddsAlike(gpa, io, &git, &repo, &state);
        {
            var index = try repo.openIndex(io);
            defer index.deinit();
            var result = try worktree.status(gpa, io, git.dir, .{ .index = &index, .db = repo.objectDatabase() }, .{ .rules = state.rules(), .head_tree = try repo.headTree(io), .programs = null });
            defer result.deinit();
            for (result.entries) |entry| try expect.equal(worktree.Change.unmodified, entry.unstaged);
        }
        // The same state serves the next one.
        for ([_][]const u8{ "a.txt", "sub/x.txt" }) |path| try git.writeFile(io, path, "three\r\nfour\r\n");
        try expectAddsAlike(gpa, io, &git, &repo, &state);
    }
}

test "an add and a status read the .gitattributes there are now, not those a lookup before them entered" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    try git.writeFile(io, ".gitattributes", "* -text\n");
    try git.writeFile(io, "sub/.gitattributes", "*.x -text\n");
    try git.writeFile(io, "f", "one\r\n");
    try git.writeFile(io, "sub/g.x", "one\r\n");
    try git.exec(io, &.{ "add", "-A" });
    try git.exec(io, &.{ "commit", "-qm", "one" });
    var repo = try repo_mod.Repository.open(gpa, io, git.dir, .{});
    defer repo.deinit(io);
    var state = try repo.loadWorktree(io, .{ .filters = .none });
    defer state.deinit(io);

    // As a diff's driver looks a path up, and leaves its directories in.
    try state.attributes.enter(io, .{ .wt = .of(git.dir), .behind = null }, "sub/g.x");
    try git.writeFile(io, ".gitattributes", "* text=auto\n");
    try git.writeFile(io, "sub/.gitattributes", "");
    try git.writeFile(io, "f", "one\r\ntwo\r\n");
    try git.writeFile(io, "sub/g.x", "one\r\ntwo\r\n");
    try expectAddsAlike(gpa, io, &git, &repo, &state);

    // A status that asks a file monitor goes path by path: nothing it
    // entered stays for the next.
    for ([_][]const u8{ "* -text\n", "* text=auto\n" }) |attributes_text| {
        try git.writeFile(io, ".gitattributes", attributes_text);
        // Written again, so its time says nothing and its content decides.
        try git.writeFile(io, "f", "one\r\ntwo\r\n");
        const theirs = try git.run(io, &.{ "status", "--porcelain", "--no-renames", "-uno" });
        defer gpa.free(theirs);
        var index = try repo.openIndex(io);
        defer index.deinit();
        index.fsmonitor_token = try gpa.dupe(u8, "token");
        index.fsmonitor_refreshed = true;
        var result = try worktree.status(gpa, io, git.dir, .{ .index = &index, .db = repo.objectDatabase() }, .{ .rules = state.rules(), .head_tree = try repo.headTree(io), .untracked = .no, .programs = null });
        defer result.deinit();
        for (result.entries) |entry| {
            if (!std.mem.eql(u8, entry.path, "f")) continue;
            const git_says = std.mem.find(u8, theirs, "MM f\n") != null or std.mem.find(u8, theirs, " M f\n") != null;
            try expect.equal(git_says, entry.unstaged == .modified);
        }
        try std.testing.expect(!state.attributes.entered_any);
    }
}

test "attr.tree=HEAD gives a bare repository the attributes of its head, as git documents it" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var git = try testgit.Repo.init(gpa, io, &.{"--bare"});
    defer git.deinit();
    const blob = try git.runInput(io, &.{ "hash-object", "-w", "--stdin" }, "*.txt diff=bare\nsub/* text\n");
    defer gpa.free(blob);
    const listing = try gpa.print("100644 blob {s}\t.gitattributes\n", .{std.mem.trimEnd(u8, blob, "\n")});
    defer gpa.free(listing);
    const tree = try git.runInput(io, &.{"mktree"}, listing);
    defer gpa.free(tree);
    const commit = try git.line(io, &.{ "commit-tree", std.mem.trimEnd(u8, tree, "\n"), "-m", "one" });
    defer gpa.free(commit);
    try git.exec(io, &.{ "update-ref", "refs/heads/main", commit });

    const paths = [_][]const u8{ "a.txt", "sub/b" };
    for ([_]?[]const u8{ null, "HEAD" }) |source| {
        if (source) |s| try git.setConfig(io, "attr.tree", s);
        const theirs = try git.run(io, &.{ "check-attr", "diff", "text", "--", "a.txt", "sub/b" });
        defer gpa.free(theirs);

        var repo = try repo_mod.Repository.open(gpa, io, git.dir, .{});
        defer repo.deinit(io);
        var attrs = try repo.loadAttrs(io);
        defer attrs.deinit();
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        var ours: std.ArrayList(u8) = .empty;
        defer ours.deinit(gpa);
        for (paths) |path| {
            const found = try attrs.lookup(arena.allocator(), path, .file);
            for ([_][]const u8{ "diff", "text" }) |name| {
                const shown: []const u8 = if (found.get(name)) |state| switch (state) {
                    .set => "set",
                    .unset => "unset",
                    .unspecified => "unspecified",
                    .value => |v| v,
                } else "unspecified";
                try ours.print(gpa, "{s}: {s}: {s}\n", .{ path, name, shown });
            }
        }
        std.testing.expectEqualStrings(theirs, ours.items) catch |err| {
            std.debug.print("attr.tree={?s}\n", .{source});
            return err;
        };
    }
}

test "diff.autoRefreshIndex: a file whose stat alone changed is refreshed into the index, or listed as git diff --name-status lists it" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    try git.writeFile(io, "touched", "same\n");
    try git.writeFile(io, "changed", "before\n");
    try git.writeFile(io, "kept", "kept\n");
    // long before the index, so none is racily clean
    const long_ago: Io.File.SetTimestampsOptions = .{ .modify_timestamp = .{ .new = .{ .nanoseconds = 1_000_000_000 * std.time.ns_per_s } } };
    for ([_][]const u8{ "touched", "changed", "kept" }) |path| try fs.setTimestamps(io, git.dir, path, long_ago);
    try git.exec(io, &.{ "add", "-A" });
    try git.exec(io, &.{ "commit", "-qm", "one" });
    // the same bytes written again: a new stat, the same content
    try git.writeFile(io, "touched", "same\n");
    try git.writeFile(io, "changed", "after\n");
    const dirty = try git.run(io, &.{ "diff-files", "--name-only" });
    defer gpa.free(dirty);
    try std.testing.expectEqualStrings("changed\ntouched\n", dirty);

    for ([_][]const u8{ "false", "true" }) |setting| {
        try git.setConfig(io, "diff.autoRefreshIndex", setting);
        const theirs = try git.run(io, &.{ "-c", "diff.autoRefreshIndex=false", "diff", "--name-status" });
        defer gpa.free(theirs);
        var repo = try repo_mod.Repository.open(gpa, io, git.dir, .{});
        defer repo.deinit(io);
        var locked = try repo.lockIndex(io);
        defer locked.deinit(io);
        const stat_only = try worktree.StatusOptions.StatOnly.configured(repo.configuration());
        var state = try repo.loadWorktree(io, .{ .filters = .none });
        defer state.deinit(io);
        var result = try worktree.status(gpa, io, git.dir, .{ .index = &locked.index, .db = repo.objectDatabase() }, .{
            .rules = state.rules(),
            .head_tree = try repo.headTree(io),
            .untracked = .no,
            .stat_only = stat_only,
            .programs = null,
        });
        defer result.deinit();
        var ours: std.ArrayList(u8) = .empty;
        defer ours.deinit(gpa);
        for (result.entries) |entry| if (entry.unstaged == .modified) try ours.print(gpa, "M\t{s}\n", .{entry.path});
        switch (stat_only) {
            .report => {
                try std.testing.expectEqualStrings(theirs, ours.items);
                try std.testing.expect(!locked.index.stat_refreshed);
            },
            .refresh => {
                try std.testing.expectEqualStrings("M\tchanged\n", ours.items);
                try std.testing.expect(locked.index.stat_refreshed);
                try locked.commit(io);
                // as git's own refresh leaves it: only the changed file
                // differs by its stat now
                const after = try git.run(io, &.{ "diff-files", "--name-only" });
                defer gpa.free(after);
                try std.testing.expectEqualStrings("changed\n", after);
            },
        }
    }
}

/// Three conflicts from one merge -- two files both sides changed, one a
/// side deleted -- each resolved in the working tree as `resolve` says, and
/// a local change to a path the merge did not touch.
fn resolvedFixture(gpa: std.mem.Allocator, io: Io, b_resolved: bool, attributes_text: ?[]const u8) !testgit.Repo {
    var repo = try testgit.Repo.init(gpa, io, &.{});
    errdefer repo.deinit();
    for ([_][]const u8{ "a.txt", "b.txt", "gone.txt", "other.txt" }) |path| try repo.writeFile(io, path, "base\n");
    try repo.exec(io, &.{ "add", "." });
    try repo.exec(io, &.{ "commit", "-qm", "base" });
    try repo.exec(io, &.{ "checkout", "-qb", "side" });
    try repo.writeFile(io, "a.txt", "side\n");
    try repo.writeFile(io, "b.txt", "side\n");
    try repo.exec(io, &.{ "rm", "-q", "gone.txt" });
    try repo.exec(io, &.{ "commit", "-qam", "side" });
    try repo.exec(io, &.{ "checkout", "-q", "main" });
    for ([_][]const u8{ "a.txt", "b.txt", "gone.txt" }) |path| try repo.writeFile(io, path, "main\n");
    try repo.exec(io, &.{ "commit", "-qam", "main" });
    repo.report_failures = false;
    repo.exec(io, &.{ "merge", "-q", "side" }) catch |err| std.debug.assert(err == error.GitFailed);
    repo.report_failures = true;
    try repo.writeFile(io, "a.txt", "resolved\n");
    if (b_resolved) try repo.writeFile(io, "b.txt", "resolved\n");
    try repo.dir.deleteFile(io, "gone.txt");
    try repo.writeFile(io, "other.txt", "a local change\n");
    if (attributes_text) |text| try repo.writeFile(io, ".gitattributes", text);
    return repo;
}

/// The index's entries and what is left unstaged, as git lists them.
fn resolvedState(gpa: std.mem.Allocator, io: Io, repo: *testgit.Repo) ![]u8 {
    const staged = try repo.run(io, &.{ "ls-files", "-s" });
    defer gpa.free(staged);
    const unstaged = try repo.run(io, &.{ "diff", "--name-status" });
    defer gpa.free(unstaged);
    return std.mem.concat(gpa, u8, &.{ staged, "--\n", unstaged });
}

test "add --resolved stages the resolved conflicts and nothing else, and refuses a file still holding a marker, as git 2.56's does" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const Case = struct { b_resolved: bool, prefix: []const u8 = "", attributes_text: ?[]const u8 = null };
    for ([_]Case{
        .{ .b_resolved = true },
        .{ .b_resolved = false },
        .{ .b_resolved = false, .prefix = "a.txt" },
        .{ .b_resolved = false, .attributes_text = "b.txt conflict-marker-size=10\n" },
    }, 0..) |case, n| {
        var theirs = try resolvedFixture(gpa, io, case.b_resolved, case.attributes_text);
        defer theirs.deinit();
        var ours = try resolvedFixture(gpa, io, case.b_resolved, case.attributes_text);
        defer ours.deinit();

        theirs.report_failures = false;
        var ran = try theirs.capture(io, if (case.prefix.len == 0) &.{ "add", "--resolved" } else &.{ "add", "--resolved", case.prefix });
        defer ran.deinit(gpa);

        var repo = try repo_mod.Repository.open(gpa, io, ours.dir, .{});
        defer repo.deinit(io);
        var locked = try repo.lockIndex(io);
        defer locked.deinit(io);
        var state = try repo.loadWorktree(io, .{ .filters = .none });
        defer state.deinit(io);
        var paths = try pathspec.parse(gpa, &.{if (case.prefix.len == 0) "." else case.prefix});
        defer paths.deinit();
        var outcome = try worktree.addResolved(gpa, io, ours.dir, .{ .index = &locked.index, .db = repo.objectDatabase() }, .{ .rules = state.rules(), .paths = if (case.prefix.len == 0) null else &paths, .programs = null });
        defer outcome.deinit();
        for ([_][]const u8{ "nosuch", "*.nosuch" }) |given| {
            var nothing = try pathspec.parse(gpa, &.{ "a.txt", given });
            defer nothing.deinit();
            var refusal: worktree.Refusal = .{};
            try expect.failure(error.PathspecUnmatched, worktree.addResolved(gpa, io, ours.dir, .{ .index = &locked.index, .db = repo.objectDatabase() }, .{ .rules = state.rules(), .paths = &nothing, .refusal = &refusal, .programs = null }));
            try std.testing.expectEqualStrings(given, refusal.path());
            var said = try theirs.capture(io, &.{ "add", "--resolved", "a.txt", given });
            defer said.deinit(gpa);
            try expect.equal(@as(u8, 128), said.code);
        }
        if (outcome.unresolved.len == 0) try locked.commit(io);

        expect.equal(ran.code != 0, outcome.unresolved.len != 0) catch |err| {
            std.debug.print("case {d}: git exited {d}: {s}\n", .{ n, ran.code, ran.stderr });
            return err;
        };
        for (outcome.unresolved) |path| try std.testing.expect(std.mem.find(u8, ran.stderr, path) != null);
        const expected = try resolvedState(gpa, io, &theirs);
        defer gpa.free(expected);
        const actual = try resolvedState(gpa, io, &ours);
        defer gpa.free(actual);
        std.testing.expectEqualStrings(expected, actual) catch |err| {
            std.debug.print("case {d}: git said {s}\n", .{ n, ran.stderr });
            return err;
        };
    }
}

test "a conflicted submodule is staged as the commit it has checked out, and refused with its stages kept where it has none, as in git" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    for ([_]bool{ true, false }) |populated| for ([_]bool{ true, false }) |resolved| {
        var theirs = try conflictedSubmodule(gpa, io, populated);
        defer theirs.deinit();
        var ours = try conflictedSubmodule(gpa, io, populated);
        defer ours.deinit();
        theirs.report_failures = false;
        var ran = try theirs.capture(io, &.{ "add", if (resolved) "--resolved" else "-A" });
        defer ran.deinit(gpa);
        try expect.equal(populated, ran.code == 0);

        var repo = try repo_mod.Repository.open(gpa, io, ours.dir, .{});
        defer repo.deinit(io);
        var locked = try repo.lockIndex(io);
        defer locked.deinit(io);
        var refusal: worktree.Refusal = .{};
        var state = try repo.loadWorktree(io, .{ .filters = .none });
        defer state.deinit(io);
        const options: worktree.AddOptions = .{ .rules = state.rules(), .refusal = &refusal, .programs = null };
        const inputs: worktree.Inputs = .{ .index = &locked.index, .db = repo.objectDatabase() };
        const failed: ?anyerror = if (resolved) blk: {
            var outcome = worktree.addResolved(gpa, io, ours.dir, inputs, options) catch |err| break :blk err;
            outcome.deinit();
            break :blk null;
        } else if (worktree.addAll(gpa, io, ours.dir, inputs, options)) |_| null else |err| err;
        if (populated) {
            try expect.equal(@as(?anyerror, null), failed);
        } else {
            try expect.equal(@as(?anyerror, error.NoCommitCheckedOut), failed);
            try std.testing.expectEqualStrings("sub", refusal.path());
        }
        // Written either way: the stages of a refused one are still there.
        try locked.commit(io);
        const expected = try theirs.run(io, &.{ "ls-files", "-s" });
        defer gpa.free(expected);
        const actual = try ours.run(io, &.{ "ls-files", "-s" });
        defer gpa.free(actual);
        try std.testing.expectEqualStrings(expected, actual);
    };
}

/// A repository whose index has a submodule `sub` at stages 1 to 3, its
/// directory empty or holding a repository with a commit.
fn conflictedSubmodule(gpa: std.mem.Allocator, io: Io, populated: bool) !testgit.Repo {
    var repo = try testgit.Repo.init(gpa, io, &.{});
    errdefer repo.deinit();
    try repo.writeFile(io, "keep", "keep\n");
    try repo.exec(io, &.{ "add", "keep" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "base" });
    const none = try repo.runInput(io, &.{ "update-index", "--index-info" }, "160000 1111111111111111111111111111111111111111 1\tsub\n" ++
        "160000 2222222222222222222222222222222222222222 2\tsub\n" ++
        "160000 3333333333333333333333333333333333333333 3\tsub\n");
    gpa.free(none);
    try repo.dir.createDirPath(io, "sub");
    if (populated) {
        try repo.exec(io, &.{ "init", "-q", "sub" });
        try repo.exec(io, &.{ "-C", "sub", "commit", "-q", "--allow-empty", "-m", "sub" });
    }
    return repo;
}

test "a cancel that lands in waiting for the write tasks is returned, though every file was written" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var h = try Harness.init(gpa, io, &.{});
    defer h.deinit(io);
    try h.repo.writeFile(io, "seed", "seed\n");
    try h.repo.exec(io, &.{ "add", "-A" });
    try h.repo.exec(io, &.{ "commit", "-q", "-m", "zero" });
    // More files than are written on the calling task alone.
    var name: [32]u8 = undefined;
    for (0..120) |i| try h.repo.writeFile(io, try std.mem.print(&name, "f/{d}", .{i}), "x\n");
    try h.repo.exec(io, &.{ "add", "-A" });
    try h.repo.exec(io, &.{ "commit", "-q", "-m", "one" });
    const tree_text = try h.repo.line(io, &.{ "rev-parse", "HEAD^{tree}" });
    defer gpa.free(tree_text);
    try h.repo.exec(io, &.{ "reset", "-q", "--hard", "HEAD~1" });
    try h.reload(gpa, io);
    const Write = struct {
        fn run(harness: *Harness, tree: Oid, run_io: Io) !void {
            _ = try worktree.checkout(std.testing.allocator, run_io, harness.repo.dir, .{ .index = &harness.index, .db = &harness.db, .tree = tree, .mode = .replace_staged }, .{ .rules = harness.worktreeRules(), .workers = 2, .programs = null });
        }
    };
    var held: HeldTasks = .init(io, .{});
    var task = try io.concurrent(Write.run, .{ &h, try Oid.parse(.sha1, tree_text), held.io() });
    // The cancel lands while the checkout waits for a write task still
    // writing, which then finishes untouched by it.
    held.state.awaiting.waitUncancelable(io);
    try expect.failure(error.Canceled, task.cancel(io));
}

/// An Io whose group tasks run with their cancel protection blocked and
/// are slowed at each file they make, and which says when its caller waits
/// for such a task still running: the moment a cancel lands in the wait for
/// tasks past every cancelation point they will meet, which timing alone
/// rarely shows.
const HeldTasks = shakedown.Layer(struct {
    running: std.atomic.Value(u32) = .init(0),
    awaiting: Io.Event = .unset,
}, .{ .groupConcurrent = heldConcurrent, .groupAwait = heldAwait, .dirCreateFile = heldCreateFile });

threadlocal var in_held_task = false;

const Held = struct {
    layer: *HeldTasks,
    start: *const fn (*const anyopaque) void,
    context: []u8,
    alignment: std.mem.Alignment,

    const gpa = std.heap.smp_allocator;

    fn run(context: *const anyopaque) void {
        const b: *const *Held = @ptrCast(@alignCast(context));
        const self = b.*;
        const base = self.layer.base;
        const was = base.vtable.swapCancelProtection(base.userdata, .blocked);
        in_held_task = true;
        self.start(self.context.ptr);
        in_held_task = false;
        _ = base.vtable.swapCancelProtection(base.userdata, was);
        _ = self.layer.state.running.fetchSub(1, .release);
        gpa.rawFree(self.context, self.alignment, @returnAddress());
        gpa.destroy(self);
    }
};

fn heldConcurrent(userdata: ?*anyopaque, group: *Io.Group, context: []const u8, alignment: std.mem.Alignment, start: *const fn (*const anyopaque) void) Io.ConcurrentError!void {
    const l = HeldTasks.of(userdata);
    const len = @max(context.len, 1);
    const copy = (Held.gpa.rawAlloc(len, alignment, @returnAddress()) orelse return error.ConcurrencyUnavailable)[0..len];
    @memcpy(copy[0..context.len], context);
    const b = Held.gpa.create(Held) catch {
        Held.gpa.rawFree(copy, alignment, @returnAddress());
        return error.ConcurrencyUnavailable;
    };
    b.* = .{ .layer = l, .start = start, .context = copy, .alignment = alignment };
    _ = l.state.running.fetchAdd(1, .acquire);
    l.base.vtable.groupConcurrent(l.base.userdata, group, std.mem.asBytes(&b), .of(*Held), Held.run) catch |err| {
        _ = l.state.running.fetchSub(1, .release);
        Held.gpa.rawFree(copy, alignment, @returnAddress());
        Held.gpa.destroy(b);
        return err;
    };
}

fn heldAwait(userdata: ?*anyopaque, group: *Io.Group, token: *anyopaque) Io.Cancelable!void {
    const l = HeldTasks.of(userdata);
    if (l.state.running.load(.acquire) != 0) l.state.awaiting.set(l.base);
    return l.base.vtable.groupAwait(l.base.userdata, group, token);
}

fn heldCreateFile(userdata: ?*anyopaque, dir: Io.Dir, sub_path: []const u8, options: Io.Dir.CreateFileOptions) Io.File.OpenError!Io.File {
    const l = HeldTasks.of(userdata);
    if (in_held_task) try l.base.sleep(.fromMilliseconds(100), .awake);
    return l.base.vtable.dirCreateFile(l.base.userdata, dir, sub_path, options);
}

test "a checkout that cannot convert a file of the tree is refused before anything is touched" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    for ([_][]const u8{ "z.txt working-tree-encoding=SHIFT-JIS\n", "z.txt filter=must\n" }) |decides| for ([_]bool{ false, true }) |force| {
        var git = try testgit.Repo.init(gpa, io, &.{});
        defer git.deinit();
        try git.writeFile(io, "a.txt", "old\n");
        try git.writeFile(io, "gone.txt", "gone\n");
        try git.exec(io, &.{ "add", "-A" });
        try git.exec(io, &.{ "commit", "-q", "-m", "base" });
        try git.exec(io, &.{ "checkout", "-q", "-b", "topic" });
        try git.exec(io, &.{ "rm", "-q", "gone.txt" });
        try git.writeFile(io, "a.txt", "new\n");
        try git.writeFile(io, ".gitattributes", decides);
        try git.exec(io, &.{ "add", "-A" });
        const blob = blob: {
            try git.writeFile(io, "z", "z\n");
            const name = try git.line(io, &.{ "hash-object", "-w", "z" });
            errdefer gpa.free(name);
            try git.dir.deleteFile(io, "z");
            break :blob name;
        };
        defer gpa.free(blob);
        const entry = try gpa.print("100644,{s},z.txt", .{blob});
        defer gpa.free(entry);
        try git.exec(io, &.{ "update-index", "--add", "--cacheinfo", entry });
        try git.exec(io, &.{ "commit", "-q", "-m", "topic" });
        const topic = try treeNamed(gpa, io, &git, "topic");
        try git.exec(io, &.{ "checkout", "-q", "-f", "main" });
        try git.setConfig(io, "filter.must.required", "true");

        var repo = try repo_mod.Repository.open(gpa, io, git.dir, .{});
        defer repo.deinit(io);
        var state = try repo.loadWorktree(io, .{ .filters = .none });
        defer state.deinit(io);
        var index = try repo.openIndex(io);
        defer index.deinit();
        var refusal: worktree.Refusal = .{};
        try expect.failure(error.UnsupportedAttribute, worktree.checkout(gpa, io, git.dir, .{ .index = &index, .db = repo.objectDatabase(), .tree = topic, .mode = if (force) .force else .replace_staged }, .{ .rules = state.rules(), .refusal = &refusal, .programs = null }));
        try std.testing.expectEqualStrings("z.txt", refusal.path());
        const status = try git.run(io, &.{ "status", "--porcelain" });
        defer gpa.free(status);
        try std.testing.expectEqualStrings("", status);
        try std.testing.expect(index.find("gone.txt") != null);
    };
}

test "resetIndex marks a path that comes back outside a sparse checkout, as git reset does" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    for ([_][]const []const u8{ &.{ "--cone", "in" }, &.{ "--no-cone", "/*", "!/out/" } }) |patterns| {
        errdefer std.debug.print("{s}\n", .{patterns[0]});
        var theirs = try testgit.Repo.init(gpa, io, &.{});
        defer theirs.deinit();
        for ([_][]const u8{ "in/f", "out/gone", "out/kept" }) |path| try theirs.writeFile(io, path, path);
        try theirs.exec(io, &.{ "add", "-A" });
        try theirs.exec(io, &.{ "commit", "-q", "-m", "one" });
        const set = try std.mem.concat(gpa, []const u8, &.{ &.{ "sparse-checkout", "set" }, patterns });
        defer gpa.free(set);
        try theirs.exec(io, set);
        try theirs.exec(io, &.{ "rm", "-q", "--cached", "--sparse", "in/f", "out/gone" });
        var ours = try testgit.Repo.copyOf(gpa, io, &theirs);
        defer ours.deinit();
        try theirs.exec(io, &.{ "reset", "-q" });
        {
            var native = try repo_mod.Repository.open(gpa, io, ours.dir, .{});
            defer native.deinit(io);
            var state = try native.loadWorktree(io, .{ .filters = .none });
            defer state.deinit(io);
            var locked = try native.lockIndex(io);
            defer locked.deinit(io);
            const outcome = try worktree.resetIndex(gpa, io, .{ .index = &locked.index, .db = native.objectDatabase(), .tree = try treeNamed(gpa, io, &ours, "HEAD"), .patterns = state.rules().sparse });
            try expect.equal(@as(u32, 2), outcome.updated);
            try locked.commit(io);
        }
        for ([_][]const []const u8{ &.{ "ls-files", "-s", "-t" }, &.{ "status", "--porcelain" } }) |args| {
            const expected = try theirs.run(io, args);
            defer gpa.free(expected);
            const actual = try ours.run(io, args);
            defer gpa.free(actual);
            try std.testing.expectEqualStrings(expected, actual);
        }
    }
}
