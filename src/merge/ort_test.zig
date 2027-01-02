//! The merge against git's own: every result compared with what
//! `git merge-tree --write-tree -z --messages` prints for the same two
//! commits -- the tree, each conflicted path's stages, and every message
//! with its paths and its kind.

const std = @import("std");
const expect = @import("shakedown").expect;
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const hash = @import("../hash/hash.zig");
const odb_mod = @import("../odb/odb.zig");
const ort = @import("ort.zig");
const octopus = @import("octopus.zig");
const testgit = @import("../testing/git.zig");
const order = @import("../text.zig").order;
const shakedown = @import("shakedown");

const Oid = hash.Oid;

/// What `merge-tree -z --messages` prints, made from a result.
fn render(gpa: Allocator, result: *const ort.Result) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    const w = &out.writer;
    var hex: [hash.max_hex_len]u8 = undefined;
    try w.print("{s}\x00", .{result.tree.hex(&hex)});
    for (result.conflicted) |c| {
        for (c.stages, 1..) |stage, n| {
            const entry = stage orelse continue;
            try w.print("{o:0>6} {s} {d}\t{s}\x00", .{ entry.mode, entry.oid.hex(&hex), n, c.path });
        }
    }
    try w.writeByte(0);
    for (result.messages) |msg| {
        try w.print("{d}\x00", .{msg.paths.len});
        for (msg.paths) |p| try w.print("{s}\x00", .{p});
        try w.print("{s}\x00{s}\n\x00", .{ msg.kind.description(), msg.text });
    }
    return out.toOwnedSlice();
}

fn visible(gpa: Allocator, bytes: []const u8) ![]u8 {
    const out = try gpa.dupe(u8, bytes);
    for (out) |*c| {
        if (c.* == 0) c.* = '|';
        if (c.* == '\n') c.* = '~';
    }
    return out;
}

/// `a` and `b` as git's `rev-parse` names them, from one process of git's.
fn revParsePair(gpa: Allocator, io: Io, repo: *testgit.Repo, a: []const u8, b: []const u8) ![2]Oid {
    const text = try repo.run(io, &.{ "rev-parse", a, b });
    defer gpa.free(text);
    var names = std.mem.tokenizeScalar(u8, text, '\n');
    var oids: [2]Oid = undefined;
    for (&oids) |*oid| oid.* = try Oid.parse(.sha1, names.next() orelse return error.TestUnexpectedResult);
    if (names.next() != null) return error.TestUnexpectedResult;
    return oids;
}

/// The submodule at `sub/`, opened the way a caller would open it.
const SubOpener = struct {
    gpa: Allocator,
    io: Io,
    repo: *testgit.Repo,
    db: ?odb_mod.Odb = null,
    git_dir: ?Io.Dir = null,
    tips: std.ArrayList(Oid) = .empty,
    interface: ort.Submodules = .{ .vtable = &.{ .open = open } },

    fn deinit(o: *SubOpener) void {
        if (o.db) |*db| db.deinit(o.io);
        if (o.git_dir) |d| d.close(o.io);
        o.tips.deinit(o.gpa);
        o.* = undefined;
    }

    fn open(interface: *ort.Submodules, path: []const u8) ort.Submodules.OpenError!?ort.SubmoduleHistory {
        const o: *SubOpener = @fieldParentPtr("interface", interface);
        if (!std.mem.eql(u8, path, "sub")) return null;
        if (o.db) |*db| return .{ .db = db, .tips = o.tips.items };
        const git_dir = o.repo.dir.openDir(o.io, "sub/.git", .{}) catch return null;
        o.git_dir = git_dir;
        o.db = odb_mod.Odb.open(o.gpa, o.io, git_dir, .sha1, .{}) catch return null;
        const refs = o.repo.run(o.io, &.{ "-C", "sub", "for-each-ref", "--format=%(objectname)" }) catch return null;
        defer o.gpa.free(refs);
        var it = std.mem.tokenizeScalar(u8, refs, '\n');
        while (it.next()) |line| o.tips.append(o.gpa, Oid.parse(.sha1, line) catch continue) catch return null;
        return .{ .db = &o.db.?, .tips = o.tips.items };
    }
};

/// The merge of `ours` into `theirs` both ways, against git's.
fn expectSameMerge(gpa: Allocator, io: Io, repo: *testgit.Repo, ours: []const u8, theirs: []const u8, options: ort.Options) !void {
    try expectSameMergeOf(gpa, io, repo, ours, theirs, try revParsePair(gpa, io, repo, ours, theirs), options);
}

/// `expectSameMerge`, with the commits `ours` and `theirs` name already
/// read from git: a history merged several ways asks once.
fn expectSameMergeOf(gpa: Allocator, io: Io, repo: *testgit.Repo, ours: []const u8, theirs: []const u8, tips: [2]Oid, options: ort.Options) !void {
    const git = try repo.runToEnd(io, &.{ "merge-tree", "--write-tree", "-z", "--messages", ours, theirs });
    defer gpa.free(git.stdout);
    defer gpa.free(git.stderr);
    const expected = git.stdout;
    // On a few histories an assertion stops git's merge before it writes a
    // tree, and it prints none. There the merge has to stop too, on the
    // same checks. Git exits 1 on a merge with conflicts, and prints its tree.
    const stopped = expected.len == 0;
    try if (stopped) testgit.expectStopped(git.term, git.stderr) else testgit.expectEnd(git.term, git.stderr, &.{ 0, 1 });

    const git_dir = try repo.gitDir(io);
    defer git_dir.close(io);
    var db = try odb_mod.Odb.open(gpa, io, git_dir, .sha1, .{});
    defer db.deinit(io);
    var opts = options;
    opts.labels.ours = ours;
    opts.labels.theirs = theirs;
    const merged = ort.commits(gpa, io, &db, .{ .ours = tips[0], .theirs = tips[1], .bases = null }, opts);
    if (stopped) {
        if (merged) |r| {
            var result = r;
            result.deinit();
        } else |_| {}
        expect.failure(error.DirectoryRenameLostStage, merged) catch |err| {
            std.debug.print("git's merge-tree of {s} and {s} failed without a tree: {s}\n", .{ ours, theirs, git.stderr });
            return err;
        };
        return;
    }
    var result = try merged;
    defer result.deinit();
    const got = try render(gpa, &result);
    defer gpa.free(got);
    if (!std.mem.eql(u8, expected, got)) {
        const e = try visible(gpa, expected);
        defer gpa.free(e);
        const g = try visible(gpa, got);
        defer gpa.free(g);
        std.debug.print("merge of {s} and {s} differs\ngit:  {s}\nours: {s}\n", .{ ours, theirs, e, g });
        return error.TestExpectedEqual;
    } // git exits 1 on an unclean merge, whether or not a path is left
    // conflicted: a directory rename split conflicts with none.
    if ((git.term.exited == 0) != result.isClean()) {
        std.debug.print("merge of {s} and {s}: git ended {any}, ours clean is {}\n", .{ ours, theirs, git.term, result.isClean() });
        return error.TestExpectedEqual;
    }
}

fn commitAll(io: Io, repo: *testgit.Repo, msg: []const u8) !void {
    try repo.exec(io, &.{ "add", "-A" });
    try repo.exec(io, &.{ "commit", "-q", "--allow-empty", "-m", msg });
}

fn lines(gpa: Allocator, prefix: []const u8, n: usize) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    for (0..n) |i| try out.print(gpa, "{s} line {d}\n", .{ prefix, i });
    return out.toOwnedSlice(gpa);
}

test "renames, exact and edited, merge with the other side's changes as git's do" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var repo = try testgit.Repo.init(gpa, io, &.{});
    defer repo.deinit();

    const body = try lines(gpa, "body", 20);
    defer gpa.free(body);
    try repo.writeFile(io, "a.txt", body);
    try repo.writeFile(io, "dir/b.txt", body[0 .. body.len / 2]);
    try repo.writeFile(io, "gone.txt", "short\n");
    try commitAll(io, &repo, "base");
    try repo.exec(io, &.{ "branch", "topic" });
    // main edits in place; topic renames, one with an edit.
    const edited = try std.mem.replaceOwned(u8, gpa, body, "body line 3\n", "body line three\n");
    defer gpa.free(edited);
    try repo.writeFile(io, "a.txt", edited);
    try repo.writeFile(io, "dir/b.txt", "changed wholly\n");
    try commitAll(io, &repo, "main edits");
    try repo.exec(io, &.{ "checkout", "-q", "topic" });
    try repo.exec(io, &.{ "mv", "a.txt", "renamed.txt" });
    const tail = try std.mem.replaceOwned(u8, gpa, body, "body line 19\n", "body line nineteen\n");
    defer gpa.free(tail);
    try repo.writeFile(io, "renamed.txt", tail);
    try repo.exec(io, &.{ "mv", "dir/b.txt", "moved-b.txt" });
    try repo.exec(io, &.{ "rm", "-q", "gone.txt" });
    try commitAll(io, &repo, "topic renames");

    try expectSameMerge(gpa, io, &repo, "main", "topic", .{});
    try expectSameMerge(gpa, io, &repo, "topic", "main", .{});
}

test "of two sources alike, a rename is taken from the one git's walk of the trees meets first" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const body = try lines(gpa, "body", 20);
    defer gpa.free(body);
    const edited = try std.mem.concat(gpa, u8, &.{ body, "an edit\n" });
    defer gpa.free(edited);
    // In a tree `foo-bar` and `foo.h` come before the directory `foo`, and
    // `foo0` after it.
    for ([_][]const u8{ "foo-bar", "foo.h", "foo0" }) |beside| {
        // Moved as it was, and moved with a change of its own.
        for ([_][]const u8{ body, edited }) |moved| {
            var repo = try testgit.Repo.init(gpa, io, &.{});
            defer repo.deinit();
            try repo.writeFile(io, beside, body);
            try repo.writeFile(io, "foo/x", body);
            try commitAll(io, &repo, "base");
            try repo.exec(io, &.{ "branch", "topic" });
            try repo.exec(io, &.{ "rm", "-rq", beside, "foo" });
            try repo.writeFile(io, "new", moved);
            try commitAll(io, &repo, "main moves one of them");
            try repo.exec(io, &.{ "checkout", "-q", "topic" });
            const changed = try std.mem.concat(gpa, u8, &.{ "first\n", body });
            defer gpa.free(changed);
            try repo.writeFile(io, beside, changed);
            try repo.writeFile(io, "foo/z", "z\n");
            try commitAll(io, &repo, "topic changes the file");

            try expectSameMerge(gpa, io, &repo, "main", "topic", .{});
            try expectSameMerge(gpa, io, &repo, "topic", "main", .{});
        }
    }
}

const Strategy = enum { ort, octopus };

/// The most bytes held to merge `files` files of `text`, each given a first
/// line on one side and a last line on the other.
fn peakOfMerge(gpa: Allocator, io: Io, strategy: Strategy, files: usize, text: []const u8) !usize {
    var repo = try testgit.Repo.init(gpa, io, &.{});
    defer repo.deinit();
    const headed = try std.mem.concat(gpa, u8, &.{ "first\n", text });
    defer gpa.free(headed);
    const tailed = try std.mem.concat(gpa, u8, &.{ text, "last\n" });
    defer gpa.free(tailed);
    for ([_][]const u8{ "base", "main", "topic" }, [_][]const u8{ text, headed, tailed }) |name, bytes| {
        if (std.mem.eql(u8, name, "topic")) try repo.exec(io, &.{ "checkout", "-q", "topic" });
        for (0..files) |i| {
            var path: [16]u8 = undefined;
            try repo.writeFile(io, try std.mem.print(&path, "f{d}", .{i}), bytes);
        }
        try commitAll(io, &repo, name);
        if (std.mem.eql(u8, name, "base")) try repo.exec(io, &.{ "branch", "topic" });
    }
    try expectSameMerge(gpa, io, &repo, "main", "topic", .{});

    const tips = try revParsePair(gpa, io, &repo, "main", "topic");
    // Whether an allocation grows in place follows from what lies beside it.
    var no_resize = shakedown.alloc.NoResize.init(gpa);
    var counting: shakedown.alloc.Counting = .init(no_resize.allocator());
    const counted = counting.allocator();
    const git_dir = try repo.gitDir(io);
    defer git_dir.close(io);
    var db = try odb_mod.Odb.open(counted, io, git_dir, .sha1, .{});
    defer db.deinit(io);
    switch (strategy) {
        .ort => {
            var result = try ort.commits(counted, io, &db, .{ .ours = tips[0], .theirs = tips[1], .bases = null }, .{});
            defer result.deinit();
            try std.testing.expect(result.isClean());
        },
        .octopus => {
            var result = try octopus.commits(counted, io, &db, .{ .head = tips[0], .heads = &.{tips[1]} }, .{});
            defer result.deinit();
            try std.testing.expect(result.tree != null);
        },
    }
    return counting.peak_bytes;
}

test "a merge holds one file's texts at a time, however many files both sides changed" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const text = try lines(gpa, "body", 16 << 10);
    defer gpa.free(text);
    for ([_]Strategy{ .ort, .octopus }) |strategy| {
        const few = try peakOfMerge(gpa, io, strategy, 2, text);
        const many = try peakOfMerge(gpa, io, strategy, 8, text);
        // Six more files, of three texts or more each, and there is room for
        // one text.
        if (many > few + text.len) {
            std.debug.print("{t}: 2 files: {d} bytes at most, 8 files: {d}\n", .{ strategy, few, many });
            return error.TestUnexpectedResult;
        }
    }
}

test "a directory rename split is unclean with no path conflicted, as git's merge says" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var repo = try testgit.Repo.init(gpa, io, &.{});
    defer repo.deinit();

    try repo.writeFile(io, "dir/a", "a\n");
    try repo.writeFile(io, "dir/b", "b\n");
    try commitAll(io, &repo, "base");
    try repo.exec(io, &.{ "branch", "topic" });
    try repo.writeFile(io, "dir/c", "c\n");
    try commitAll(io, &repo, "main adds");
    try repo.exec(io, &.{ "checkout", "-q", "topic" });
    try repo.exec(io, &.{ "rm", "-q", "dir/a", "dir/b" });
    try repo.writeFile(io, "x/a", "a\n");
    try repo.writeFile(io, "y/b", "b\n");
    try commitAll(io, &repo, "topic splits dir");

    try expectSameMerge(gpa, io, &repo, "main", "topic", .{});
    try expectSameMerge(gpa, io, &repo, "topic", "main", .{});

    const git_dir = try repo.gitDir(io);
    defer git_dir.close(io);
    var db = try odb_mod.Odb.open(gpa, io, git_dir, .sha1, .{});
    defer db.deinit(io);
    const tips = try revParsePair(gpa, io, &repo, "main", "topic");
    var result = try ort.commits(gpa, io, &db, .{ .ours = tips[0], .theirs = tips[1], .bases = null }, .{});
    defer result.deinit();
    try expect.equal(0, result.conflicted.len);
    try std.testing.expect(!result.isClean());
}

/// Three commits through fast-import, each with one file at `depth`
/// directories down: the base's, ours changing it on `main`, theirs on
/// `topic`. A path that long is past what a checkout could write.
fn deepHistory(gpa: Allocator, io: Io, repo: *testgit.Repo, depth: usize) !void {
    var path: std.ArrayList(u8) = .empty;
    defer path.deinit(gpa);
    for (0..depth) |_| try path.appendSlice(gpa, "d/");
    try path.appendSlice(gpa, "f");
    var stream: std.ArrayList(u8) = .empty;
    defer stream.deinit(gpa);
    const sides = [_]struct { ref: []const u8, text: []const u8, from: []const u8 }{
        .{ .ref = "main", .text = "a\nb\nc\n", .from = "" },
        .{ .ref = "main", .text = "A\nb\nc\n", .from = ":2" },
        .{ .ref = "topic", .text = "a\nb\nC\n", .from = ":2" },
    };
    for (sides, 0..) |side, i| {
        try stream.print(gpa, "blob\nmark :{d}\ndata {d}\n{s}\n", .{ 2 * i + 1, side.text.len, side.text });
        try stream.print(gpa, "commit refs/heads/{s}\nmark :{d}\ncommitter A <a@example.com> 1700000000 +0000\ndata 2\nc\n", .{ side.ref, 2 * i + 2 });
        if (side.from.len != 0) try stream.print(gpa, "from {s}\n", .{side.from});
        try stream.print(gpa, "M 100644 :{d} {s}\n\n", .{ 2 * i + 1, path.items });
    }
    gpa.free(try repo.runInput(io, &.{ "fast-import", "--quiet" }, stream.items));
}

test "trees nested to git's depth limit merge, and deeper ones are refused by name" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    for ([_]usize{ 2040, 2100 }) |depth| {
        var repo = try testgit.Repo.init(gpa, io, &.{});
        defer repo.deinit();
        try deepHistory(gpa, io, &repo, depth);
        const git_dir = try repo.gitDir(io);
        defer git_dir.close(io);
        var db = try odb_mod.Odb.open(gpa, io, git_dir, .sha1, .{});
        defer db.deinit(io);
        const tips = try revParsePair(gpa, io, &repo, "main", "topic");
        const merged = ort.commits(gpa, io, &db, .{ .ours = tips[0], .theirs = tips[1], .bases = null }, .{});
        if (depth > db.maxTreeDepth()) {
            try expect.failure(error.TreeTooDeep, merged);
        } else {
            var result = try merged;
            defer result.deinit();
            try std.testing.expect(result.isClean());
        }
    }
}

test "rename/rename, rename/delete and rename/add conflicts are git's" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var repo = try testgit.Repo.init(gpa, io, &.{});
    defer repo.deinit();

    const one = try lines(gpa, "one", 12);
    defer gpa.free(one);
    const two = try lines(gpa, "two", 12);
    defer gpa.free(two);
    const three = try lines(gpa, "three", 12);
    defer gpa.free(three);
    try repo.writeFile(io, "one", one);
    try repo.writeFile(io, "two", two);
    try repo.writeFile(io, "three", three);
    try commitAll(io, &repo, "base");
    try repo.exec(io, &.{ "branch", "topic" });
    try repo.exec(io, &.{ "mv", "one", "one-main" });
    try repo.exec(io, &.{ "mv", "two", "two-moved" });
    try repo.writeFile(io, "added", three);
    try commitAll(io, &repo, "main");
    try repo.exec(io, &.{ "checkout", "-q", "topic" });
    try repo.exec(io, &.{ "mv", "one", "one-topic" });
    try repo.exec(io, &.{ "rm", "-q", "two" });
    try repo.exec(io, &.{ "mv", "three", "added" });
    const more = try std.mem.concat(gpa, u8, &.{ three, "more\n" });
    defer gpa.free(more);
    try repo.writeFile(io, "added", more);
    try commitAll(io, &repo, "topic");

    try expectSameMerge(gpa, io, &repo, "main", "topic", .{});
    try expectSameMerge(gpa, io, &repo, "topic", "main", .{});
}

test "a rename both ways that a directory rename lands on a directory stops where git's merge stops" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var repo = try testgit.Repo.init(gpa, io, &.{});
    defer repo.deinit();

    try repo.writeFile(io, "lib/a.txt", "one\ntwo\nthree\n");
    try repo.writeFile(io, "lib/util/f5.txt", "x\ny\nz\n");
    try commitAll(io, &repo, "base");
    try repo.exec(io, &.{ "branch", "topic" });
    // main moves the whole of lib/, so lib/util/f5.txt goes with it.
    try repo.exec(io, &.{ "mv", "lib", "moved" });
    try commitAll(io, &repo, "main");
    try repo.exec(io, &.{ "checkout", "-q", "topic" });
    // topic renames lib/util/f5.txt to lib/util, a file where its
    // directory was, which main's move then carries to moved/util -- a
    // directory on main's side.
    try repo.exec(io, &.{ "rm", "-q", "lib/util/f5.txt" });
    try repo.writeFile(io, "lib/util", "x\ny\nz\n");
    try commitAll(io, &repo, "topic");

    // Merged into topic, git's merge fails without a tree, and so does this.
    const git = try repo.runToEnd(io, &.{ "merge-tree", "--write-tree", "topic", "main" });
    defer gpa.free(git.stdout);
    defer gpa.free(git.stderr);
    try testgit.expectStopped(git.term, git.stderr);
    try std.testing.expectEqualStrings("", git.stdout);
    try expectSameMerge(gpa, io, &repo, "topic", "main", .{});
    // Merged into main the file is on the other side, and both finish.
    try expectSameMerge(gpa, io, &repo, "main", "topic", .{});
}

test "a rename a directory rename lands on a directory, whose source is also moved aside, stops where git's merge stops" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var repo = try testgit.Repo.init(gpa, io, &.{});
    defer repo.deinit();

    try repo.writeFile(io, "docs", "x\ny\nz\n");
    try repo.writeFile(io, "src/core/f5.txt/inner.txt", "x\ny\nz\n");
    try repo.writeFile(io, "src/other.txt", "y\n");
    try commitAll(io, &repo, "base");
    try repo.exec(io, &.{ "branch", "topic" });
    // main renames docs to src/core/f5.txt, where a directory was, and
    // makes docs a directory.
    try repo.exec(io, &.{ "rm", "-rq", "docs", "src/core" });
    try repo.writeFile(io, "docs/f1.txt", "x\ny\nz\n");
    try repo.writeFile(io, "docs/f3.txt", "w\n");
    try repo.writeFile(io, "src/core/f5.txt", "x\ny\nz\n");
    try commitAll(io, &repo, "main");
    try repo.exec(io, &.{ "checkout", "-q", "topic" });
    // topic moves src/ to moved1/, which carries main's rename onto its
    // directory moved1/core/f5.txt.
    try repo.exec(io, &.{ "mv", "src", "moved1" });
    try commitAll(io, &repo, "topic");

    const git = try repo.runToEnd(io, &.{ "merge-tree", "--write-tree", "main", "topic" });
    defer gpa.free(git.stdout);
    defer gpa.free(git.stderr);
    try testgit.expectStopped(git.term, git.stderr);
    try std.testing.expectEqualStrings("", git.stdout);
    try expectSameMerge(gpa, io, &repo, "main", "topic", .{});
    try expectSameMerge(gpa, io, &repo, "topic", "main", .{});
}

/// A random history for the merge to meet: files in a few directories,
/// then each side renaming, moving whole directories, editing, deleting,
/// adding, changing modes and types, and putting files where directories
/// were and the other way round.
const Scenario = struct {
    gpa: Allocator,
    io: Io,
    repo: *testgit.Repo,
    random: std.Random,
    files: std.array_hash_map.String(void) = .empty,
    arena: std.heap.ArenaAllocator,
    /// Fewer names and more duplication: renames that tie, basenames
    /// shared across directories, identical files, empty ones.
    crowded: bool = false,
    /// The commits the scenario makes, for one `git fast-import` (`import`):
    /// each the working tree whole, as `git add -A` and `git commit` record
    /// it, rather than two processes of git's a commit and one more a
    /// checkout.
    stream: std.ArrayList(u8) = .empty,
    /// Each commit's tree, by its mark less one, for `restore`.
    trees: std.ArrayList([]const Entry) = .empty,

    /// A path of a commit's tree: its mode (a file, an executable or a
    /// symbolic link) and its bytes (a link's target).
    const Entry = struct { path: []const u8, mode: u32, bytes: []const u8 };

    // `src-gen` and `lib.txt` come before `src` and `lib` in a tree, and
    // after them in byte order.
    const dirs = [_][]const u8{ "", "src", "src/core", "docs", "lib", "lib/util", "assets", "src-gen", "lib.txt" };
    const words = [_][]const u8{ "alpha", "beta", "gamma", "delta", "epsilon", "zeta", "eta", "theta", "iota", "kappa" };

    fn text(s: *Scenario, n_in: usize) ![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        const a = s.arena.allocator();
        var n = n_in;
        if (s.crowded) switch (s.random.uintLessThan(u8, 8)) {
            0 => return "",
            1 => return "same content\nin several files\n",
            2 => return "binary\x00data\n",
            3 => n *= 4,
            else => {},
        };
        for (0..n) |_| {
            try out.print(a, "{s} {s} {d}\n", .{ words[s.random.uintLessThan(usize, words.len)], words[s.random.uintLessThan(usize, words.len)], s.random.uintLessThan(u32, 40) });
        }
        return out.items;
    }

    fn pathIn(s: *Scenario, dir: []const u8) ![]const u8 {
        const a = s.arena.allocator();
        const name = try a.print("f{d}.txt", .{s.random.uintLessThan(u32, if (s.crowded) 6 else 30)});
        if (dir.len == 0) return name;
        return a.print("{s}/{s}", .{ dir, name });
    }

    /// The files a step picks from: what `git add -A` and `git ls-files`
    /// list, read from the working tree, every file and symbolic link
    /// outside `.git` in the index's order (bytewise), for no process
    /// start. No ignore rule hides one: none is written, and
    /// `core.excludesFile` is empty. git stages the tree where a step
    /// reads the index (the mode change) and before each commit.
    fn refresh(s: *Scenario) !void {
        s.files.clearRetainingCapacity();
        const a = s.arena.allocator();
        var paths: std.ArrayList([]const u8) = .empty;
        defer paths.deinit(s.gpa);
        var walker = try s.repo.dir.walkSelectively(s.gpa);
        defer walker.deinit();
        while (try walker.next(s.io)) |entry| switch (entry.kind) {
            .directory => if (!std.mem.eql(u8, entry.path, ".git")) try walker.enter(s.io, entry),
            .file, .sym_link => {
                const path = try a.dupe(u8, entry.path);
                std.mem.replaceScalar(u8, path, std.Io.Dir.path.sep, '/');
                try paths.append(s.gpa, path);
            },
            else => {},
        };
        order.bytes([]const u8, paths.items);
        for (paths.items) |path| try s.files.put(a, path, {});
    }

    /// The working tree as `git add -A` stages it: every file outside
    /// `.git`, executable or not, and every symbolic link, in the index's
    /// order.
    fn tree(s: *Scenario) ![]const Entry {
        try s.refresh();
        const a = s.arena.allocator();
        const entries = try a.alloc(Entry, s.files.count());
        for (s.files.keys(), entries) |path, *entry| {
            const stat = try s.repo.dir.statFile(s.io, path, .{ .follow_symlinks = false });
            if (stat.kind == .sym_link) {
                var buf: [Io.Dir.max_path_bytes]u8 = undefined;
                const n = try s.repo.dir.readLink(s.io, path, &buf);
                entry.* = .{ .path = path, .mode = 0o120000, .bytes = try a.dupe(u8, buf[0..n]) };
                continue;
            }
            entry.* = .{ .path = path, .mode = if (executable(stat)) 0o100755 else 0o100644, .bytes = try s.read(path) };
        }
        return entries;
    }

    fn executable(stat: Io.File.Stat) bool {
        return if (comptime Io.File.Permissions.has_executable_bit) stat.permissions.toMode() & 0o100 != 0 else false;
    }

    /// A commit of the working tree on `ref`, its parents the commits
    /// `parents` marks, saying `message` (as `git commit -m` stores it), by
    /// the fixture's identity at the fixture's date; its mark.
    fn commit(s: *Scenario, ref: []const u8, parents: []const usize, message: []const u8) !usize {
        const a = s.arena.allocator();
        const entries = try s.tree();
        try s.trees.append(a, entries);
        const mark = s.trees.items.len;
        const who = "Fixture <fixture@example.com> 1700000000 +0000";
        try s.stream.print(a, "commit refs/heads/{s}\nmark :{d}\nauthor {s}\ncommitter {s}\ndata {d}\n{s}\n\n", .{ ref, mark, who, who, message.len + 1, message });
        for (parents, 0..) |parent, i| try s.stream.print(a, "{s} :{d}\n", .{ if (i == 0) "from" else "merge", parent });
        try s.stream.appendSlice(a, "deleteall\n");
        for (entries) |entry| try s.stream.print(a, "M {o} inline {s}\ndata {d}\n{s}\n", .{ entry.mode, entry.path, entry.bytes.len, entry.bytes });
        try s.stream.appendSlice(a, "\n");
        return mark;
    }

    /// The working tree made the tree of the commit `mark` names, as `git
    /// checkout -f` and `git clean -fdx` leave it.
    fn restore(s: *Scenario, mark: usize) !void {
        var names: std.ArrayList([]const u8) = .empty;
        defer names.deinit(s.gpa);
        var it = s.repo.dir.iterate();
        while (try it.next(s.io)) |entry| {
            if (std.mem.eql(u8, entry.name, ".git")) continue;
            try names.append(s.gpa, try s.arena.allocator().dupe(u8, entry.name));
        }
        for (names.items) |name| try s.repo.dir.deleteTree(s.io, name);
        for (s.trees.items[mark - 1]) |entry| {
            if (std.Io.Dir.path.dirname(entry.path)) |parent| try s.repo.dir.createDirPath(s.io, parent);
            switch (entry.mode) {
                0o120000 => try s.repo.dir.symLink(s.io, entry.bytes, entry.path, .{}),
                else => {
                    try s.repo.dir.writeFile(s.io, .{ .sub_path = entry.path, .data = entry.bytes });
                    if (entry.mode == 0o100755) try s.makeExecutable(entry.path);
                },
            }
        }
    }

    fn makeExecutable(s: *Scenario, path: []const u8) !void {
        if (comptime Io.File.Permissions.has_executable_bit) try s.repo.dir.setFilePermissions(s.io, path, .fromMode(0o755), .{});
    }

    /// The commits made, written by one `git fast-import`.
    fn import(s: *Scenario) !void {
        try s.stream.appendSlice(s.arena.allocator(), "done\n");
        s.gpa.free(try s.repo.runInput(s.io, &.{ "fast-import", "--quiet", "--done" }, s.stream.items));
    }

    fn pick(s: *Scenario) ?[]const u8 {
        if (s.files.count() == 0) return null;
        return s.files.keys()[s.random.uintLessThan(usize, s.files.count())];
    }

    fn remove(s: *Scenario, path: []const u8) !void {
        s.repo.dir.deleteFile(s.io, path) catch |err| if (err != error.FileNotFound) return err;
    }

    fn write(s: *Scenario, path: []const u8, bytes: []const u8) !void {
        // A file where a directory stands takes its place, and the other
        // way round.
        if (try isDirectory(s, path)) try s.repo.dir.deleteTree(s.io, path);
        var at: usize = 0;
        while (std.mem.findScalarPos(u8, path, at, '/')) |slash| {
            const prefix = path[0..slash];
            if (!try isDirectory(s, prefix)) s.repo.dir.deleteFile(s.io, prefix) catch |err| if (err != error.FileNotFound) return err;
            at = slash + 1;
        }
        s.repo.dir.deleteFile(s.io, path) catch |err| if (err != error.FileNotFound) return err;
        try s.repo.writeFile(s.io, path, bytes);
    }

    fn isDirectory(s: *Scenario, path: []const u8) !bool {
        var d = s.repo.dir.openDir(s.io, path, .{}) catch return false;
        d.close(s.io);
        return true;
    }

    fn read(s: *Scenario, path: []const u8) ![]u8 {
        return s.repo.dir.readFileAlloc(s.io, path, s.arena.allocator(), .limited(1 << 20)) catch "";
    }

    fn edit(s: *Scenario, bytes: []const u8) ![]u8 {
        var out: std.ArrayList(u8) = .empty;
        const a = s.arena.allocator();
        var it = std.mem.splitScalar(u8, bytes, '\n');
        while (it.next()) |line| {
            if (line.len == 0) continue;
            switch (s.random.uintLessThan(u8, 10)) {
                0 => {},
                1 => try out.print(a, "{s} edited\n", .{line}),
                2 => try out.print(a, "{s}\ninserted {d}\n", .{ line, s.random.uintLessThan(u32, 9) }),
                else => try out.print(a, "{s}\n", .{line}),
            }
        }
        return out.items;
    }

    fn operate(s: *Scenario, count: usize) !void {
        for (0..count) |_| {
            try s.refresh();
            const path = s.pick() orelse return;
            switch (s.random.uintLessThan(u8, 12)) {
                0, 1 => try s.write(path, try s.edit(try s.read(path))),
                2 => try s.remove(path),
                3, 4 => {
                    // A rename, perhaps with an edit.
                    const target = try s.pathIn(dirs[s.random.uintLessThan(usize, dirs.len)]);
                    var bytes = try s.read(path);
                    if (s.random.boolean()) bytes = try s.edit(bytes);
                    try s.remove(path);
                    try s.write(target, bytes);
                },
                5 => {
                    // A whole directory moved.
                    const dir = std.Io.Dir.path.dirnamePosix(path) orelse continue;
                    const a = s.arena.allocator();
                    const to = try a.print("moved{d}/{s}", .{ s.random.uintLessThan(u32, 3), std.Io.Dir.path.basenamePosix(dir) });
                    for (s.files.keys()) |f| {
                        if (!std.mem.startsWith(u8, f, dir) or f.len <= dir.len or f[dir.len] != '/') continue;
                        const bytes = try s.read(f);
                        try s.remove(f);
                        try s.write(try a.print("{s}{s}", .{ to, f[dir.len..] }), bytes);
                    }
                },
                6, 7 => try s.write(try s.pathIn(dirs[s.random.uintLessThan(usize, dirs.len)]), try s.text(4 + s.random.uintLessThan(usize, 8))),
                8 => {
                    if (builtin.target.os.tag == .windows) continue;
                    // The file made executable, as `update-index --chmod=+x`
                    // and `checkout` leave it. A symlink has no executable
                    // bit to set.
                    const stat = try s.repo.dir.statFile(s.io, path, .{ .follow_symlinks = false });
                    if (stat.kind == .sym_link) continue;
                    try s.makeExecutable(path);
                },
                9 => {
                    if (builtin.target.os.tag == .windows) continue;
                    try s.remove(path);
                    try s.repo.dir.symLink(s.io, "target", path, .{});
                },
                10 => {
                    // A directory where a file was.
                    const a = s.arena.allocator();
                    try s.remove(path);
                    try s.write(try a.print("{s}/inner.txt", .{path}), try s.text(3));
                },
                11 => {
                    // A file where a directory was.
                    const dir = std.Io.Dir.path.dirnamePosix(path) orelse continue;
                    try s.write(dir, try s.text(3));
                },
                else => unreachable,
            }
        }
    }
};

fn runScenario(gpa: Allocator, io: Io, seed: u64, crowded: bool) !void {
    var repo = try testgit.Repo.init(gpa, io, &.{});
    defer repo.deinit();
    var prng: std.Random.DefaultPrng = .init(seed);
    var s: Scenario = .{ .gpa = gpa, .io = io, .repo = &repo, .random = prng.random(), .arena = .init(gpa), .crowded = crowded };
    defer s.arena.deinit();

    for (0..12) |_| try s.write(try s.pathIn(Scenario.dirs[s.random.uintLessThan(usize, Scenario.dirs.len)]), try s.text(6 + s.random.uintLessThan(usize, 10)));
    const base = try s.commit("main", &.{}, "base");
    try s.operate(1 + s.random.uintLessThan(usize, 5));
    _ = try s.commit("main", &.{base}, "main");
    try s.restore(base);
    try s.operate(1 + s.random.uintLessThan(usize, 5));
    _ = try s.commit("topic", &.{base}, "topic");
    try s.import();

    const tips = try revParsePair(gpa, io, &repo, "main", "topic");
    const reversed: [2]Oid = .{ tips[1], tips[0] };
    expectSameMergeOf(gpa, io, &repo, "main", "topic", tips, .{}) catch |err| {
        std.debug.print("seed {d}\n", .{seed});
        {
            const human = try repo.answer(io, &.{ "merge-tree", "--write-tree", "--messages", "main", "topic" }, "", &.{ 0, 1 });
            defer gpa.free(human);
            std.debug.print("human:\n{s}\n", .{human});
            const ver = try repo.run(io, &.{"version"});
            defer gpa.free(ver);
            std.debug.print("{s}\n", .{ver});
        }
        for ([_][]const u8{ "main~1", "main", "topic" }) |rev| {
            const t = try repo.run(io, &.{ "ls-tree", "-r", rev });
            defer gpa.free(t);
            std.debug.print("== {s}\n{s}", .{ rev, t });
        }
        return err;
    };
    expectSameMergeOf(gpa, io, &repo, "topic", "main", reversed, .{}) catch |err| {
        std.debug.print("seed {d} reversed\n", .{seed});
        for ([_][]const u8{ "main~1", "main", "topic" }) |rev| {
            const t = try repo.run(io, &.{ "ls-tree", "-r", rev });
            defer gpa.free(t);
            std.debug.print("== {s}\n{s}", .{ rev, t });
        }
        return err;
    };
    try repo.configure(io, &.{.{ .set = .{ .name = "merge.directoryRenames", .value = "true" } }});
    expectSameMergeOf(gpa, io, &repo, "main", "topic", tips, .{ .directory_renames = .on }) catch |err| {
        std.debug.print("seed {d}, directory renames on\n", .{seed});
        return err;
    };
}

fn checkScenario(seed: u64, crowded: bool) !void {
    if (seed >= scenario_count) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    try runScenario(gpa, io, seed, crowded);
}

test "random histories merge to git's trees, stages and messages: seed 0, sparse" {
    try checkScenario(0, false);
}

test "random histories merge to git's trees, stages and messages: seed 1, sparse" {
    try checkScenario(1, false);
}

test "random histories merge to git's trees, stages and messages: seed 2, sparse" {
    try checkScenario(2, false);
}

test "random histories merge to git's trees, stages and messages: seed 3, sparse" {
    try checkScenario(3, false);
}

test "random histories merge to git's trees, stages and messages: seed 4, sparse" {
    try checkScenario(4, false);
}

test "random histories merge to git's trees, stages and messages: seed 5, sparse" {
    try checkScenario(5, false);
}

test "random histories merge to git's trees, stages and messages: seed 6, sparse" {
    try checkScenario(6, false);
}

test "random histories merge to git's trees, stages and messages: seed 7, sparse" {
    try checkScenario(7, false);
}

test "random histories merge to git's trees, stages and messages: seed 8, sparse" {
    try checkScenario(8, false);
}

test "random histories merge to git's trees, stages and messages: seed 9, sparse" {
    try checkScenario(9, false);
}

test "random histories merge to git's trees, stages and messages: seed 10, sparse" {
    try checkScenario(10, false);
}

test "random histories merge to git's trees, stages and messages: seed 11, sparse" {
    try checkScenario(11, false);
}

test "random histories merge to git's trees, stages and messages: seed 12, sparse" {
    try checkScenario(12, false);
}

test "random histories merge to git's trees, stages and messages: seed 13, sparse" {
    try checkScenario(13, false);
}

test "random histories merge to git's trees, stages and messages: seed 14, sparse" {
    try checkScenario(14, false);
}

test "random histories merge to git's trees, stages and messages: seed 15, sparse" {
    try checkScenario(15, false);
}

test "random histories merge to git's trees, stages and messages: seed 16, sparse" {
    try checkScenario(16, false);
}

test "random histories merge to git's trees, stages and messages: seed 17, sparse" {
    try checkScenario(17, false);
}

test "random histories merge to git's trees, stages and messages: seed 18, sparse" {
    try checkScenario(18, false);
}

test "random histories merge to git's trees, stages and messages: seed 19, sparse" {
    try checkScenario(19, false);
}

test "random histories merge to git's trees, stages and messages: seed 20, sparse" {
    try checkScenario(20, false);
}

test "random histories merge to git's trees, stages and messages: seed 21, sparse" {
    try checkScenario(21, false);
}

test "random histories merge to git's trees, stages and messages: seed 22, sparse" {
    try checkScenario(22, false);
}

test "random histories merge to git's trees, stages and messages: seed 23, sparse" {
    try checkScenario(23, false);
}

test "random histories merge to git's trees, stages and messages: seed 24, sparse" {
    try checkScenario(24, false);
}

test "random histories merge to git's trees, stages and messages: seed 25, sparse" {
    try checkScenario(25, false);
}

test "random histories merge to git's trees, stages and messages: seed 26, sparse" {
    try checkScenario(26, false);
}

test "random histories merge to git's trees, stages and messages: seed 27, sparse" {
    try checkScenario(27, false);
}

test "random histories merge to git's trees, stages and messages: seed 28, sparse" {
    try checkScenario(28, false);
}

test "random histories merge to git's trees, stages and messages: seed 29, sparse" {
    try checkScenario(29, false);
}

test "random histories merge to git's trees, stages and messages: seed 30, sparse" {
    try checkScenario(30, false);
}

test "random histories merge to git's trees, stages and messages: seed 31, sparse" {
    try checkScenario(31, false);
}

test "random histories merge to git's trees, stages and messages: seed 32, sparse" {
    try checkScenario(32, false);
}

test "random histories merge to git's trees, stages and messages: seed 33, sparse" {
    try checkScenario(33, false);
}

test "random histories merge to git's trees, stages and messages: seed 34, sparse" {
    try checkScenario(34, false);
}

test "random histories merge to git's trees, stages and messages: seed 35, sparse" {
    try checkScenario(35, false);
}

test "random histories merge to git's trees, stages and messages: seed 36, sparse" {
    try checkScenario(36, false);
}

test "random histories merge to git's trees, stages and messages: seed 37, sparse" {
    try checkScenario(37, false);
}

test "random histories merge to git's trees, stages and messages: seed 38, sparse" {
    try checkScenario(38, false);
}

test "random histories merge to git's trees, stages and messages: seed 39, sparse" {
    try checkScenario(39, false);
}

test "random histories merge to git's trees, stages and messages: seed 0, crowded" {
    try checkScenario(0, true);
}

test "random histories merge to git's trees, stages and messages: seed 1, crowded" {
    try checkScenario(1, true);
}

test "random histories merge to git's trees, stages and messages: seed 2, crowded" {
    try checkScenario(2, true);
}

test "random histories merge to git's trees, stages and messages: seed 3, crowded" {
    try checkScenario(3, true);
}

test "random histories merge to git's trees, stages and messages: seed 4, crowded" {
    try checkScenario(4, true);
}

test "random histories merge to git's trees, stages and messages: seed 5, crowded" {
    try checkScenario(5, true);
}

test "random histories merge to git's trees, stages and messages: seed 6, crowded" {
    try checkScenario(6, true);
}

test "random histories merge to git's trees, stages and messages: seed 7, crowded" {
    try checkScenario(7, true);
}

test "random histories merge to git's trees, stages and messages: seed 8, crowded" {
    try checkScenario(8, true);
}

test "random histories merge to git's trees, stages and messages: seed 9, crowded" {
    try checkScenario(9, true);
}

test "random histories merge to git's trees, stages and messages: seed 10, crowded" {
    try checkScenario(10, true);
}

test "random histories merge to git's trees, stages and messages: seed 11, crowded" {
    try checkScenario(11, true);
}

test "random histories merge to git's trees, stages and messages: seed 12, crowded" {
    try checkScenario(12, true);
}

test "random histories merge to git's trees, stages and messages: seed 13, crowded" {
    try checkScenario(13, true);
}

test "random histories merge to git's trees, stages and messages: seed 14, crowded" {
    try checkScenario(14, true);
}

test "random histories merge to git's trees, stages and messages: seed 15, crowded" {
    try checkScenario(15, true);
}

test "random histories merge to git's trees, stages and messages: seed 16, crowded" {
    try checkScenario(16, true);
}

test "random histories merge to git's trees, stages and messages: seed 17, crowded" {
    try checkScenario(17, true);
}

test "random histories merge to git's trees, stages and messages: seed 18, crowded" {
    try checkScenario(18, true);
}

test "random histories merge to git's trees, stages and messages: seed 19, crowded" {
    try checkScenario(19, true);
}

test "random histories merge to git's trees, stages and messages: seed 20, crowded" {
    try checkScenario(20, true);
}

test "random histories merge to git's trees, stages and messages: seed 21, crowded" {
    try checkScenario(21, true);
}

test "random histories merge to git's trees, stages and messages: seed 22, crowded" {
    try checkScenario(22, true);
}

test "random histories merge to git's trees, stages and messages: seed 23, crowded" {
    try checkScenario(23, true);
}

test "random histories merge to git's trees, stages and messages: seed 24, crowded" {
    try checkScenario(24, true);
}

test "random histories merge to git's trees, stages and messages: seed 25, crowded" {
    try checkScenario(25, true);
}

test "random histories merge to git's trees, stages and messages: seed 26, crowded" {
    try checkScenario(26, true);
}

test "random histories merge to git's trees, stages and messages: seed 27, crowded" {
    try checkScenario(27, true);
}

test "random histories merge to git's trees, stages and messages: seed 28, crowded" {
    try checkScenario(28, true);
}

test "random histories merge to git's trees, stages and messages: seed 29, crowded" {
    try checkScenario(29, true);
}

test "random histories merge to git's trees, stages and messages: seed 30, crowded" {
    try checkScenario(30, true);
}

test "random histories merge to git's trees, stages and messages: seed 31, crowded" {
    try checkScenario(31, true);
}

test "random histories merge to git's trees, stages and messages: seed 32, crowded" {
    try checkScenario(32, true);
}

test "random histories merge to git's trees, stages and messages: seed 33, crowded" {
    try checkScenario(33, true);
}

test "random histories merge to git's trees, stages and messages: seed 34, crowded" {
    try checkScenario(34, true);
}

test "random histories merge to git's trees, stages and messages: seed 35, crowded" {
    try checkScenario(35, true);
}

test "random histories merge to git's trees, stages and messages: seed 36, crowded" {
    try checkScenario(36, true);
}

test "random histories merge to git's trees, stages and messages: seed 37, crowded" {
    try checkScenario(37, true);
}

test "random histories merge to git's trees, stages and messages: seed 38, crowded" {
    try checkScenario(38, true);
}

test "random histories merge to git's trees, stages and messages: seed 39, crowded" {
    try checkScenario(39, true);
}

const scenario_count = testgit.corpusCases(40);

/// Two branches that each merged the other once, with more changes after,
/// so the merge has two bases to merge first.
fn runCrissCross(gpa: Allocator, io: Io, seed: u64) !void {
    var repo = try testgit.Repo.init(gpa, io, &.{});
    defer repo.deinit();
    var prng: std.Random.DefaultPrng = .init(seed);
    var s: Scenario = .{ .gpa = gpa, .io = io, .repo = &repo, .random = prng.random(), .arena = .init(gpa), .crowded = seed % 2 == 1 };
    defer s.arena.deinit();

    for (0..12) |_| try s.write(try s.pathIn(Scenario.dirs[s.random.uintLessThan(usize, Scenario.dirs.len)]), try s.text(6 + s.random.uintLessThan(usize, 10)));
    const base = try s.commit("main", &.{}, "base");
    try s.operate(1 + s.random.uintLessThan(usize, 4));
    const main_one = try s.commit("main", &.{base}, "main one");
    try s.restore(base);
    try s.operate(1 + s.random.uintLessThan(usize, 4));
    const topic_one = try s.commit("topic", &.{base}, "topic one");
    // `merge -s ours main-one`: the merge commit keeps topic's tree.
    const merged = try s.commit("topic", &.{ topic_one, main_one }, "Merge branch 'main-one' into topic");
    try s.operate(1 + s.random.uintLessThan(usize, 3));
    _ = try s.commit("topic", &.{merged}, "topic two");
    try s.restore(main_one);
    // `merge -s ours topic~1`, which never fast-forwards: main's tree.
    const main_merged = try s.commit("main", &.{ main_one, merged }, "Merge commit 'topic~1'");
    try s.operate(1 + s.random.uintLessThan(usize, 3));
    _ = try s.commit("main", &.{main_merged}, "main two");
    try s.import();

    const tips = try revParsePair(gpa, io, &repo, "main", "topic");
    expectSameMergeOf(gpa, io, &repo, "main", "topic", tips, .{}) catch |err| {
        std.debug.print("criss-cross seed {d}\n", .{seed});
        return err;
    };
    expectSameMergeOf(gpa, io, &repo, "topic", "main", .{ tips[1], tips[0] }, .{}) catch |err| {
        std.debug.print("criss-cross seed {d} reversed\n", .{seed});
        return err;
    };
    // At verbosity 5 git keeps the inner merges' messages too.
    try repo.isolated.?.put("GIT_MERGE_VERBOSITY", "5");
    expectSameMergeOf(gpa, io, &repo, "main", "topic", tips, .{ .inner_messages = true }) catch |err| {
        std.debug.print("criss-cross seed {d} with the inner merges' messages\n", .{seed});
        return err;
    };
}

fn checkCrissCross(seed: u64) !void {
    if (seed >= criss_cross_count) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    try runCrissCross(gpa, io, seed);
}

test "criss-cross histories merge their bases first, as git's recursive merge does: seed 0" {
    try checkCrissCross(0);
}

test "criss-cross histories merge their bases first, as git's recursive merge does: seed 1" {
    try checkCrissCross(1);
}

test "criss-cross histories merge their bases first, as git's recursive merge does: seed 2" {
    try checkCrissCross(2);
}

test "criss-cross histories merge their bases first, as git's recursive merge does: seed 3" {
    try checkCrissCross(3);
}

test "criss-cross histories merge their bases first, as git's recursive merge does: seed 4" {
    try checkCrissCross(4);
}

test "criss-cross histories merge their bases first, as git's recursive merge does: seed 5" {
    try checkCrissCross(5);
}

test "criss-cross histories merge their bases first, as git's recursive merge does: seed 6" {
    try checkCrissCross(6);
}

test "criss-cross histories merge their bases first, as git's recursive merge does: seed 7" {
    try checkCrissCross(7);
}

test "criss-cross histories merge their bases first, as git's recursive merge does: seed 8" {
    try checkCrissCross(8);
}

test "criss-cross histories merge their bases first, as git's recursive merge does: seed 9" {
    try checkCrissCross(9);
}

test "criss-cross histories merge their bases first, as git's recursive merge does: seed 10" {
    try checkCrissCross(10);
}

test "criss-cross histories merge their bases first, as git's recursive merge does: seed 11" {
    try checkCrissCross(11);
}

test "criss-cross histories merge their bases first, as git's recursive merge does: seed 12" {
    try checkCrissCross(12);
}

test "criss-cross histories merge their bases first, as git's recursive merge does: seed 13" {
    try checkCrissCross(13);
}

test "criss-cross histories merge their bases first, as git's recursive merge does: seed 14" {
    try checkCrissCross(14);
}

test "criss-cross histories merge their bases first, as git's recursive merge does: seed 15" {
    try checkCrissCross(15);
}

test "criss-cross histories merge their bases first, as git's recursive merge does: seed 16" {
    try checkCrissCross(16);
}

test "criss-cross histories merge their bases first, as git's recursive merge does: seed 17" {
    try checkCrissCross(17);
}

test "criss-cross histories merge their bases first, as git's recursive merge does: seed 18" {
    try checkCrissCross(18);
}

test "criss-cross histories merge their bases first, as git's recursive merge does: seed 19" {
    try checkCrissCross(19);
}

test "criss-cross histories merge their bases first, as git's recursive merge does: seed 20" {
    try checkCrissCross(20);
}

test "criss-cross histories merge their bases first, as git's recursive merge does: seed 21" {
    try checkCrissCross(21);
}

test "criss-cross histories merge their bases first, as git's recursive merge does: seed 22" {
    try checkCrissCross(22);
}

test "criss-cross histories merge their bases first, as git's recursive merge does: seed 23" {
    try checkCrissCross(23);
}

test "criss-cross histories merge their bases first, as git's recursive merge does: seed 24" {
    try checkCrissCross(24);
}

test "criss-cross histories merge their bases first, as git's recursive merge does: seed 25" {
    try checkCrissCross(25);
}

test "criss-cross histories merge their bases first, as git's recursive merge does: seed 26" {
    try checkCrissCross(26);
}

test "criss-cross histories merge their bases first, as git's recursive merge does: seed 27" {
    try checkCrissCross(27);
}

test "criss-cross histories merge their bases first, as git's recursive merge does: seed 28" {
    try checkCrissCross(28);
}

test "criss-cross histories merge their bases first, as git's recursive merge does: seed 29" {
    try checkCrissCross(29);
}

const criss_cross_count = testgit.corpusCases(30);

test "submodules merge by fast-forward, or say which merge would join them, as git's do" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    // The messages a submodule conflict gets here are git 2.45's.
    var repo = try testgit.Repo.init(gpa, io, &.{});
    defer repo.deinit();

    try repo.writeFile(io, "top", "top\n");
    try commitAll(io, &repo, "base");
    try repo.exec(io, &.{ "init", "-q", "-b", "main", "sub" });
    try repo.writeFile(io, "sub/s", "s1\n");
    try repo.exec(io, &.{ "-C", "sub", "add", "-A" });
    try repo.exec(io, &.{ "-C", "sub", "commit", "-q", "-m", "s1" });
    try repo.exec(io, &.{ "submodule", "add", "-q", "./sub", "sub" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "add sub" });
    // In the submodule: `left` and `right` from `main`, `ahead` after
    // `left`, and `joined`, a merge of the two.
    try repo.exec(io, &.{ "-C", "sub", "checkout", "-q", "-b", "left", "main" });
    try repo.writeFile(io, "sub/left", "l\n");
    try repo.exec(io, &.{ "-C", "sub", "add", "-A" });
    try repo.exec(io, &.{ "-C", "sub", "commit", "-q", "-m", "left" });
    try repo.exec(io, &.{ "-C", "sub", "checkout", "-q", "-b", "ahead" });
    try repo.writeFile(io, "sub/ahead", "a\n");
    try repo.exec(io, &.{ "-C", "sub", "add", "-A" });
    try repo.exec(io, &.{ "-C", "sub", "commit", "-q", "-m", "ahead" });
    try repo.exec(io, &.{ "-C", "sub", "checkout", "-q", "-b", "right", "main" });
    try repo.writeFile(io, "sub/right", "r\n");
    try repo.exec(io, &.{ "-C", "sub", "add", "-A" });
    try repo.exec(io, &.{ "-C", "sub", "commit", "-q", "-m", "right" });
    try repo.exec(io, &.{ "-C", "sub", "checkout", "-q", "-b", "joined" });
    try repo.exec(io, &.{ "-C", "sub", "merge", "-q", "--no-edit", "left" });
    // In the superproject: one branch per submodule commit.
    for ([_][]const u8{ "left", "ahead", "right" }) |name| {
        try repo.exec(io, &.{ "-C", "sub", "checkout", "-q", name });
        try repo.exec(io, &.{ "checkout", "-q", "-b", name, "main" });
        try repo.exec(io, &.{ "add", "sub" });
        try repo.exec(io, &.{ "commit", "-q", "-m", name });
    }
    try repo.exec(io, &.{ "checkout", "-q", "main" });

    {
        // Closed before the submodule's repository is moved below: Windows
        // refuses to rename a directory with a file in it held open.
        var opener: SubOpener = .{ .gpa = gpa, .io = io, .repo = &repo };
        defer opener.deinit();
        const subs = &opener.interface;
        try expectSameMerge(gpa, io, &repo, "left", "ahead", .{ .submodules = subs });
        try expectSameMerge(gpa, io, &repo, "left", "right", .{ .submodules = subs });
    }
    // Without the submodule's history, git calls it not checked out.
    try repo.dir.rename("sub/.git", repo.dir, "sub/.git-away", io);
    try expectSameMerge(gpa, io, &repo, "ahead", "right", .{});
    try repo.dir.rename("sub/.git-away", repo.dir, "sub/.git", io);
}

test "a rename search too big for merge.renameLimit is skipped as git skips it" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var repo = try testgit.Repo.init(gpa, io, &.{});
    defer repo.deinit();

    var names: [4][]u8 = undefined;
    for (&names, 0..) |*name, i| name.* = try gpa.print("file{d}", .{i});
    defer for (names) |name| gpa.free(name);
    for (names) |name| {
        const body = try lines(gpa, name, 10);
        defer gpa.free(body);
        try repo.writeFile(io, name, body);
    }
    try commitAll(io, &repo, "base");
    try repo.exec(io, &.{ "branch", "topic" });
    for (names) |name| {
        const body = try lines(gpa, name, 11);
        defer gpa.free(body);
        try repo.writeFile(io, name, body);
    }
    try commitAll(io, &repo, "main edits");
    try repo.exec(io, &.{ "checkout", "-q", "topic" });
    for (names) |name| {
        const body = try lines(gpa, name, 10);
        defer gpa.free(body);
        const edited = try std.mem.concat(gpa, u8, &.{ "first\n", body });
        defer gpa.free(edited);
        try repo.dir.deleteFile(io, name);
        const moved = try gpa.print("moved-{s}", .{name});
        defer gpa.free(moved);
        try repo.writeFile(io, moved, edited);
    }
    try commitAll(io, &repo, "topic renames");

    try repo.configure(io, &.{.{ .set = .{ .name = "merge.renameLimit", .value = "2" } }});
    try expectSameMerge(gpa, io, &repo, "main", "topic", .{ .rename_limit = 2 });
    try repo.configure(io, &.{.{ .set = .{ .name = "merge.renameLimit", .value = "4" } }});
    try expectSameMerge(gpa, io, &repo, "main", "topic", .{ .rename_limit = 4 });
}

const diff = @import("../diff/diff.zig");

fn renderNameStatus(gpa: Allocator, changes: *const diff.Changes) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    const w = &out.writer;
    for (changes.items) |c| {
        switch (c.status) {
            .renamed, .copied => try w.print("{c}{d:0>3}\x00{s}\x00{s}\x00", .{ c.letter(), c.similarity, c.old.?.path, c.new.?.path }),
            else => try w.print("{c}\x00{s}\x00", .{ c.letter(), c.path() }),
        }
    }
    return out.toOwnedSlice();
}

/// `main~1` and `main` diffed by git with `flags` and by this package with
/// `options`, `trees` theirs as git names them.
fn expectSameDiff(gpa: Allocator, io: Io, repo: *testgit.Repo, trees: [2]Oid, flags: []const []const u8, options: diff.RenameOptions) !void {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(gpa);
    try argv.appendSlice(gpa, &.{ "diff-tree", "-r", "-z", "--name-status" });
    try argv.appendSlice(gpa, flags);
    try argv.appendSlice(gpa, &.{ "main~1", "main" });
    const expected = try repo.run(io, argv.items);
    defer gpa.free(expected);

    const git_dir = try repo.gitDir(io);
    defer git_dir.close(io);
    var db = try odb_mod.Odb.open(gpa, io, git_dir, .sha1, .{});
    defer db.deinit(io);
    var changes = try diff.tree(gpa, io, &db, .{ .old = trees[0], .new = trees[1] }, .{ .renames = options });
    defer changes.deinit();
    const got = try renderNameStatus(gpa, &changes);
    defer gpa.free(got);
    if (!std.mem.eql(u8, expected, got)) {
        const e = try visible(gpa, expected);
        defer gpa.free(e);
        const g = try visible(gpa, got);
        defer gpa.free(g);
        std.debug.print("diff {s} differs\ngit:  {s}\nours: {s}\n", .{ flags[flags.len - 1], e, g });
        return error.TestExpectedEqual;
    }
}

fn runDiffScenario(gpa: Allocator, io: Io, seed: u64) !void {
    var repo = try testgit.Repo.init(gpa, io, &.{});
    defer repo.deinit();
    var prng: std.Random.DefaultPrng = .init(seed);
    var s: Scenario = .{ .gpa = gpa, .io = io, .repo = &repo, .random = prng.random(), .arena = .init(gpa), .crowded = seed % 2 == 1 };
    defer s.arena.deinit();
    for (0..14) |_| try s.write(try s.pathIn(Scenario.dirs[s.random.uintLessThan(usize, Scenario.dirs.len)]), try s.text(6 + s.random.uintLessThan(usize, 10)));
    const base = try s.commit("main", &.{}, "base");
    try s.operate(2 + s.random.uintLessThan(usize, 6));
    _ = try s.commit("main", &.{base}, "changes");
    try s.import();

    errdefer std.debug.print("diff seed {d}\n", .{seed});
    const trees = try revParsePair(gpa, io, &repo, "main~1^{tree}", "main^{tree}");
    try expectSameDiff(gpa, io, &repo, trees, &.{"-M"}, .{});
    try expectSameDiff(gpa, io, &repo, trees, &.{"-M30%"}, .{ .threshold = 30 });
    try expectSameDiff(gpa, io, &repo, trees, &.{"-C"}, .{ .detect_copies = true });
    try expectSameDiff(gpa, io, &repo, trees, &.{ "-C", "--find-copies-harder" }, .{ .detect_copies = true, .find_copies_harder = true });
}

fn checkDiffScenario(seed: u64) !void {
    if (seed >= diff_scenario_count) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    try testgit.requireGit(gpa, io);
    try runDiffScenario(gpa, io, seed);
}

test "diff -M, -M30%, -C and --find-copies-harder pair what git's do: seed 0" {
    try checkDiffScenario(0);
}

test "diff -M, -M30%, -C and --find-copies-harder pair what git's do: seed 1" {
    try checkDiffScenario(1);
}

test "diff -M, -M30%, -C and --find-copies-harder pair what git's do: seed 2" {
    try checkDiffScenario(2);
}

test "diff -M, -M30%, -C and --find-copies-harder pair what git's do: seed 3" {
    try checkDiffScenario(3);
}

test "diff -M, -M30%, -C and --find-copies-harder pair what git's do: seed 4" {
    try checkDiffScenario(4);
}

test "diff -M, -M30%, -C and --find-copies-harder pair what git's do: seed 5" {
    try checkDiffScenario(5);
}

test "diff -M, -M30%, -C and --find-copies-harder pair what git's do: seed 6" {
    try checkDiffScenario(6);
}

test "diff -M, -M30%, -C and --find-copies-harder pair what git's do: seed 7" {
    try checkDiffScenario(7);
}

test "diff -M, -M30%, -C and --find-copies-harder pair what git's do: seed 8" {
    try checkDiffScenario(8);
}

test "diff -M, -M30%, -C and --find-copies-harder pair what git's do: seed 9" {
    try checkDiffScenario(9);
}

test "diff -M, -M30%, -C and --find-copies-harder pair what git's do: seed 10" {
    try checkDiffScenario(10);
}

test "diff -M, -M30%, -C and --find-copies-harder pair what git's do: seed 11" {
    try checkDiffScenario(11);
}

test "diff -M, -M30%, -C and --find-copies-harder pair what git's do: seed 12" {
    try checkDiffScenario(12);
}

test "diff -M, -M30%, -C and --find-copies-harder pair what git's do: seed 13" {
    try checkDiffScenario(13);
}

test "diff -M, -M30%, -C and --find-copies-harder pair what git's do: seed 14" {
    try checkDiffScenario(14);
}

test "diff -M, -M30%, -C and --find-copies-harder pair what git's do: seed 15" {
    try checkDiffScenario(15);
}

test "diff -M, -M30%, -C and --find-copies-harder pair what git's do: seed 16" {
    try checkDiffScenario(16);
}

test "diff -M, -M30%, -C and --find-copies-harder pair what git's do: seed 17" {
    try checkDiffScenario(17);
}

test "diff -M, -M30%, -C and --find-copies-harder pair what git's do: seed 18" {
    try checkDiffScenario(18);
}

test "diff -M, -M30%, -C and --find-copies-harder pair what git's do: seed 19" {
    try checkDiffScenario(19);
}

test "diff -M, -M30%, -C and --find-copies-harder pair what git's do: seed 20" {
    try checkDiffScenario(20);
}

test "diff -M, -M30%, -C and --find-copies-harder pair what git's do: seed 21" {
    try checkDiffScenario(21);
}

test "diff -M, -M30%, -C and --find-copies-harder pair what git's do: seed 22" {
    try checkDiffScenario(22);
}

test "diff -M, -M30%, -C and --find-copies-harder pair what git's do: seed 23" {
    try checkDiffScenario(23);
}

test "diff -M, -M30%, -C and --find-copies-harder pair what git's do: seed 24" {
    try checkDiffScenario(24);
}

test "diff -M, -M30%, -C and --find-copies-harder pair what git's do: seed 25" {
    try checkDiffScenario(25);
}

test "diff -M, -M30%, -C and --find-copies-harder pair what git's do: seed 26" {
    try checkDiffScenario(26);
}

test "diff -M, -M30%, -C and --find-copies-harder pair what git's do: seed 27" {
    try checkDiffScenario(27);
}

test "diff -M, -M30%, -C and --find-copies-harder pair what git's do: seed 28" {
    try checkDiffScenario(28);
}

test "diff -M, -M30%, -C and --find-copies-harder pair what git's do: seed 29" {
    try checkDiffScenario(29);
}

test "diff -M, -M30%, -C and --find-copies-harder pair what git's do: seed 30" {
    try checkDiffScenario(30);
}

test "diff -M, -M30%, -C and --find-copies-harder pair what git's do: seed 31" {
    try checkDiffScenario(31);
}

test "diff -M, -M30%, -C and --find-copies-harder pair what git's do: seed 32" {
    try checkDiffScenario(32);
}

test "diff -M, -M30%, -C and --find-copies-harder pair what git's do: seed 33" {
    try checkDiffScenario(33);
}

test "diff -M, -M30%, -C and --find-copies-harder pair what git's do: seed 34" {
    try checkDiffScenario(34);
}

test "diff -M, -M30%, -C and --find-copies-harder pair what git's do: seed 35" {
    try checkDiffScenario(35);
}

test "diff -M, -M30%, -C and --find-copies-harder pair what git's do: seed 36" {
    try checkDiffScenario(36);
}

test "diff -M, -M30%, -C and --find-copies-harder pair what git's do: seed 37" {
    try checkDiffScenario(37);
}

test "diff -M, -M30%, -C and --find-copies-harder pair what git's do: seed 38" {
    try checkDiffScenario(38);
}

test "diff -M, -M30%, -C and --find-copies-harder pair what git's do: seed 39" {
    try checkDiffScenario(39);
}

test "diff -M, -M30%, -C and --find-copies-harder pair what git's do: seed 40" {
    try checkDiffScenario(40);
}

test "diff -M, -M30%, -C and --find-copies-harder pair what git's do: seed 41" {
    try checkDiffScenario(41);
}

test "diff -M, -M30%, -C and --find-copies-harder pair what git's do: seed 42" {
    try checkDiffScenario(42);
}

test "diff -M, -M30%, -C and --find-copies-harder pair what git's do: seed 43" {
    try checkDiffScenario(43);
}

test "diff -M, -M30%, -C and --find-copies-harder pair what git's do: seed 44" {
    try checkDiffScenario(44);
}

test "diff -M, -M30%, -C and --find-copies-harder pair what git's do: seed 45" {
    try checkDiffScenario(45);
}

test "diff -M, -M30%, -C and --find-copies-harder pair what git's do: seed 46" {
    try checkDiffScenario(46);
}

test "diff -M, -M30%, -C and --find-copies-harder pair what git's do: seed 47" {
    try checkDiffScenario(47);
}

test "diff -M, -M30%, -C and --find-copies-harder pair what git's do: seed 48" {
    try checkDiffScenario(48);
}

test "diff -M, -M30%, -C and --find-copies-harder pair what git's do: seed 49" {
    try checkDiffScenario(49);
}

test "diff -M, -M30%, -C and --find-copies-harder pair what git's do: seed 50" {
    try checkDiffScenario(50);
}

test "diff -M, -M30%, -C and --find-copies-harder pair what git's do: seed 51" {
    try checkDiffScenario(51);
}

test "diff -M, -M30%, -C and --find-copies-harder pair what git's do: seed 52" {
    try checkDiffScenario(52);
}

test "diff -M, -M30%, -C and --find-copies-harder pair what git's do: seed 53" {
    try checkDiffScenario(53);
}

test "diff -M, -M30%, -C and --find-copies-harder pair what git's do: seed 54" {
    try checkDiffScenario(54);
}

test "diff -M, -M30%, -C and --find-copies-harder pair what git's do: seed 55" {
    try checkDiffScenario(55);
}

test "diff -M, -M30%, -C and --find-copies-harder pair what git's do: seed 56" {
    try checkDiffScenario(56);
}

test "diff -M, -M30%, -C and --find-copies-harder pair what git's do: seed 57" {
    try checkDiffScenario(57);
}

test "diff -M, -M30%, -C and --find-copies-harder pair what git's do: seed 58" {
    try checkDiffScenario(58);
}

test "diff -M, -M30%, -C and --find-copies-harder pair what git's do: seed 59" {
    try checkDiffScenario(59);
}

const diff_scenario_count = testgit.corpusCases(60);

/// A tree written as its bytes are, `entries` in order whatever they name:
/// `hash-object -t tree --literally`.
fn literalTree(gpa: Allocator, io: Io, repo: *testgit.Repo, entries: []const struct { name: []const u8, blob: Oid }) !Oid {
    var raw: std.ArrayList(u8) = .empty;
    defer raw.deinit(gpa);
    for (entries) |e| {
        try raw.print(gpa, "100644 {s}\x00", .{e.name});
        try raw.appendSlice(gpa, e.blob.bytes[0..20]);
    }
    const text = try repo.runInput(io, &.{ "hash-object", "-t", "tree", "--literally", "-w", "--stdin" }, raw.items);
    defer gpa.free(text);
    return Oid.parse(.sha1, std.mem.trimEnd(u8, text, "\n"));
}

test "a tree naming a path twice is refused, as git 2.56's merge refuses it" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var repo = try testgit.Repo.init(gpa, io, &.{});
    defer repo.deinit();
    var blobs: [3]Oid = undefined;
    for (&blobs, [_][]const u8{ "x\n", "y\n", "z\n" }) |*b, content| {
        const text = try repo.runInput(io, &.{ "hash-object", "-w", "--stdin" }, content);
        defer gpa.free(text);
        b.* = try Oid.parse(.sha1, std.mem.trimEnd(u8, text, "\n"));
    }
    const base = try literalTree(gpa, io, &repo, &.{.{ .name = "a", .blob = blobs[0] }});
    const ours = try literalTree(gpa, io, &repo, &.{ .{ .name = "a", .blob = blobs[1] }, .{ .name = "a", .blob = blobs[2] } });
    const theirs = try literalTree(gpa, io, &repo, &.{ .{ .name = "a", .blob = blobs[0] }, .{ .name = "b", .blob = blobs[2] } });
    var hex: [3][40]u8 = undefined;
    var commits: [3][]u8 = undefined;
    for (&commits, [_]Oid{ base, ours, theirs }, 0..) |*c, tree, i| c.* = try repo.line(io, &.{ "commit-tree", "-m", "t", tree.hex(&hex[i]) });
    defer for (commits) |c| gpa.free(c);
    repo.report_failures = false;
    try expect.failure(error.GitFailed, repo.exec(io, &.{ "merge-tree", "--write-tree", "--merge-base", commits[0], commits[1], commits[2] }));

    const git_dir = try repo.gitDir(io);
    defer git_dir.close(io);
    var db = try odb_mod.Odb.open(gpa, io, git_dir, .sha1, .{});
    defer db.deinit(io);
    try expect.failure(error.DuplicateTreeEntry, ort.trees(gpa, io, &db, .{ .base = base, .ours = ours, .theirs = theirs }, .{}));
}
