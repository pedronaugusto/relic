//! relic beside git in a repository one of whose files is damaged: emptied,
//! cut, zeroed, changed, written over or gone, as a full disk, a lost write
//! or a hand leaves it. What each says of `HEAD`, the refs, the history, the
//! status and a file is compared.
//! Where relic is meant to answer otherwise is in `on_purpose`.

const std = @import("std");
const expect = @import("shakedown").expect;
const Io = std.Io;
const Allocator = std.mem.Allocator;
const testing = std.testing;

const testgit = @import("git.zig");
const Repository = @import("../repo/repo.zig").Repository;
const worktree = @import("../checkout/checkout.zig");
const rev_parse = @import("../repo/rev_parse.zig");
const Walk = @import("../walk/walk.zig").Walk;
const order = @import("../text.zig").order;

const Damage = enum {
    emptied,
    cut,
    zeroed,
    changed,
    written_over,
    gone,
    directory,

    /// The bytes left of `sound`; null where no file is.
    fn of(d: Damage, arena: Allocator, sound: []const u8) !?[]const u8 {
        switch (d) {
            .emptied => return "",
            .cut => return sound[0 .. sound.len / 2],
            .zeroed => {
                const all = try arena.alloc(u8, sound.len);
                @memset(all, 0);
                return all;
            },
            .changed => {
                const all = try arena.dupe(u8, sound);
                all[all.len / 2] ^= 0x15;
                return all;
            },
            .written_over => return "what another program wrote\n",
            .gone, .directory => return null,
        }
    }
};

const Question = enum {
    head,
    refs,
    log,
    status,
    file,

    fn typed(q: Question) []const []const u8 {
        return switch (q) {
            .head => &.{ "rev-parse", "--verify", "HEAD^{commit}" },
            .refs => &.{ "for-each-ref", "--format=%(objectname) %(refname)" },
            .log => &.{ "log", "--format=%H" },
            .status => &.{ "status", "--porcelain=v1", "--no-renames", "--untracked-files=all" },
            .file => &.{ "cat-file", "blob", "HEAD:d/b" },
        };
    }
};

/// Where relic's answer is not git's, and is meant not to be.
const OnPurpose = struct {
    path: []const u8,
    damages: []const Damage,
    questions: []const Question,
    /// relic's error where git answers; null where relic answers and git stops.
    relic: ?anyerror,
    seen: bool = false,

    fn find(all: []OnPurpose, path: []const u8, damage: Damage, q: Question, relic: ?anyerror) bool {
        for (all) |*one| {
            if (!std.mem.eql(u8, one.path, path) or !same(one.relic, relic)) continue;
            if (std.mem.findScalar(Damage, one.damages, damage) == null) continue;
            if (std.mem.findScalar(Question, one.questions, q) == null) continue;
            one.seen = true;
            return true;
        }
        return false;
    }

    /// Unwrapped, as Zig 0.17.1's own x86_64 backend, a Debug build's on
    /// Linux, compares two optional errors by a byte that is in neither.
    fn same(a: ?anyerror, b: ?anyerror) bool {
        const one = a orelse return b == null;
        const other = b orelse return false;
        return one == other;
    }
};

/// The files git may meet damaged, whose names the fixture decides.
const Named = struct {
    /// `HEAD`'s commit.
    commit: []const u8,
    pack_index: []const u8,
};

/// `size` is what a stat says of an empty directory.
fn onPurpose(named: Named, size: u64) [7]OnPurpose {
    // Each less than what git asks of such a file with SHA-1 names: a header
    // of 8 bytes and four chunks of 12, the fan-out, a hash; the fan-out and
    // two hashes.
    const graph_mapped = size >= 8 + 4 * 12 + 4 * 256 + 20;
    const index_mapped = size >= 4 * 256 + 2 * 20;
    return .{
        // git's status takes a HEAD that names no ref, and a branch it cannot
        // read, for a branch with no commit yet: every file is then new.
        .{ .path = ".git/HEAD", .damages = &.{.cut}, .questions = &.{.status}, .relic = error.InvalidRefName },
        .{ .path = ".git/refs/heads/main", .damages = &.{ .emptied, .cut, .zeroed, .changed, .written_over }, .questions = &.{.status}, .relic = error.MalformedRef },
        // git leaves the index's checksum to fsck.
        .{ .path = ".git/index", .damages = &.{ .cut, .changed }, .questions = &.{.status}, .relic = error.ChecksumMismatch },
        // git looks at the lines its search comes by, relic at all of them.
        // `refs/replace/` is asked for before any object is read.
        .{ .path = ".git/packed-refs", .damages = &.{.changed}, .questions = &.{ .head, .log, .status, .file }, .relic = error.ReplaceRefsUnreadable },
        // The object's header says that it is a commit, and no more of it is
        // read for its name. Whatever reads the commit fails.
        .{ .path = named.commit, .damages = &.{.changed}, .questions = &.{.head}, .relic = null },
        // git takes the size a directory has for a file's: too small, it
        // passes over it as relic does, and else it maps it, which no system
        // lets it, and dies. The size is the filesystem's: 64 bytes on APFS,
        // 4096 on ext4, none on Windows.
        .{ .path = ".git/objects/info/commit-graph", .damages = &.{.directory}, .questions = &.{ .head, .log, .status }, .relic = null, .seen = !graph_mapped },
        .{ .path = named.pack_index, .damages = &.{.directory}, .questions = &.{ .head, .log, .status, .file }, .relic = null, .seen = !index_mapped },
    };
}

/// relic's answer to `q` in the words of git's.
fn answer(q: Question, arena: Allocator, io: Io, dir: Io.Dir) anyerror![]const u8 {
    const gpa = testing.allocator;
    var repo = try Repository.open(gpa, io, dir, .{ .discover = false });
    defer repo.deinit(io);
    var out: Io.Writer.Allocating = .init(arena);
    const w = &out.writer;
    switch (q) {
        .head => try w.print("{f}\n", .{try rev_parse.resolve(gpa, io, repo.revisionSource(), "HEAD^{commit}", .{})}),
        .refs => {
            var all = try repo.refStore().list(gpa, io, "refs/");
            defer all.deinit();
            for (all.entries) |ref| switch (ref.target) {
                .direct => |oid| try w.print("{f} {s}\n", .{ oid, ref.name }),
                .symbolic => |to| try w.print("-> {s} {s}\n", .{ to, ref.name }),
            };
            // `all.broken` is what git names in a warning.
        },
        .log => {
            var walk: Walk = .init(gpa, repo.objectDatabase());
            defer walk.deinit();
            try walk.push(try rev_parse.resolve(gpa, io, repo.revisionSource(), "HEAD", .{}));
            while (try walk.next(io)) |commit| try w.print("{f}\n", .{commit.oid});
        },
        .status => {
            var index = try repo.openIndex(io);
            defer index.deinit();
            var state = try repo.loadWorktree(io, .{ .filters = .none });
            defer state.deinit(io);
            var status = try worktree.status(gpa, io, repo.workDirectory() orelse return error.BareRepository, .{ .index = &index, .db = repo.objectDatabase() }, .{ .rules = state.rules(), .head_tree = try repo.headTree(io), .untracked = .all, .programs = null });
            defer status.deinit();
            for (status.entries) |entry| try w.print("{s}\n", .{entry.path});
        },
        .file => {
            const blob = try repo.objectDatabase().read(io, try rev_parse.resolve(gpa, io, repo.revisionSource(), "HEAD:d/b", .{}));
            defer gpa.free(blob.bytes);
            try w.writeAll(blob.bytes);
        },
    }
    return if (q == .status) sorted(arena, out.written()) else out.written();
}

/// git's answer with what relic's does not say taken off: of a status line
/// the two letters.
fn said(q: Question, arena: Allocator, text: []const u8) ![]const u8 {
    if (q != .status) return text;
    var out: std.ArrayList(u8) = .empty;
    var lines = std.mem.tokenizeScalar(u8, text, '\n');
    while (lines.next()) |line| try out.print(arena, "{s}\n", .{line[3..]});
    return sorted(arena, out.items);
}

fn sorted(arena: Allocator, text: []const u8) ![]const u8 {
    var lines: std.ArrayList([]const u8) = .empty;
    var it = std.mem.tokenizeScalar(u8, text, '\n');
    while (it.next()) |line| try lines.append(arena, line);
    order.bytes([]const u8, lines.items);
    // A path removed from the index and in the working tree is two lines in
    // git's and one entry in relic's.
    var kept_lines: std.ArrayList([]const u8) = .empty;
    for (lines.items, 0..) |line, i| if (i == 0 or !std.mem.eql(u8, line, lines.items[i - 1])) try kept_lines.append(arena, line);
    return std.mem.join(arena, "\n", kept_lines.items);
}

/// Two commits in a pack with a commit-graph beside it, two in loose
/// objects, a packed branch and tag, a loose branch, and a change staged,
/// one not, and a file git does not track.
fn fixture(io: Io) !testgit.Repo {
    var git = try testgit.Repo.init(testing.allocator, io, &.{});
    errdefer git.deinit();
    try git.writeFile(io, "a", "one\n");
    try git.writeFile(io, "d/b", "bee\n");
    try git.writeFile(io, "d/c", "sea\n");
    try git.exec(io, &.{ "add", "-A" });
    try git.exec(io, &.{ "commit", "-q", "-m", "one" });
    try git.exec(io, &.{ "tag", "-a", "-m", "v1", "v1" });
    try git.exec(io, &.{ "branch", "old" });
    try git.writeFile(io, "a", "two\n");
    try git.exec(io, &.{ "commit", "-q", "-am", "two" });
    try git.exec(io, &.{ "pack-refs", "--all" });
    try git.exec(io, &.{ "repack", "-q", "-a", "-d" });
    try git.exec(io, &.{ "commit-graph", "write", "--reachable" });
    try git.writeFile(io, "d/b", "bees\n");
    try git.exec(io, &.{ "commit", "-q", "-am", "three" });
    try git.writeFile(io, "d/c", "seas\n");
    try git.exec(io, &.{ "commit", "-q", "-am", "four" });
    try git.writeFile(io, "d/c", "seven seas\n");
    try git.exec(io, &.{ "add", "d/c" });
    try git.writeFile(io, "a", "three\n");
    try git.writeFile(io, "untracked", "mine\n");
    return git;
}

/// The path of the object `name` names.
fn loose(arena: Allocator, io: Io, git: *testgit.Repo, name: []const u8) ![]const u8 {
    const hex = std.mem.trim(u8, try kept(arena, try git.run(io, &.{ "rev-parse", name })), "\r\n");
    return arena.print(".git/objects/{s}/{s}", .{ hex[0..2], hex[2..] });
}

fn kept(arena: Allocator, bytes: []u8) ![]const u8 {
    defer testing.allocator.free(bytes);
    return arena.dupe(u8, bytes);
}

fn packFile(arena: Allocator, io: Io, git: *testgit.Repo, ending: []const u8) ![]const u8 {
    var dir = try git.dir.openDir(io, ".git/objects/pack", .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    while (try it.next(io)) |entry| if (std.mem.endsWith(u8, entry.name, ending)) return arena.print(".git/objects/pack/{s}", .{entry.name});
    return error.FileNotFound;
}

/// What a stat says of an empty directory where the repository is: git's
/// reads take it for a file's size, on Windows too, where git opens one.
fn emptyDirectorySize(io: Io, dir: Io.Dir) !u64 {
    try dir.createDir(io, ".git/empty", .default_dir);
    const found = try dir.statFile(io, ".git/empty", .{});
    try dir.deleteDir(io, ".git/empty");
    return found.size;
}

fn put(io: Io, dir: Io.Dir, path: []const u8, bytes: ?[]const u8, damage: Damage) !void {
    dir.deleteFile(io, path) catch |err| switch (err) {
        error.FileNotFound => {},
        else => dir.deleteDir(io, path) catch return err,
    };
    if (bytes) |all| try dir.writeFile(io, .{ .sub_path = path, .data = all }) else if (damage == .directory) try dir.createDir(io, path, .default_dir);
}

test "a repository with one file damaged answers as git does" {
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var git = try fixture(io);
    defer git.deinit();
    git.report_failures = false;
    const files = [_][]const u8{
        ".git/HEAD",
        ".git/config",
        ".git/index",
        ".git/packed-refs",
        ".git/refs/heads/main",
        ".git/logs/HEAD",
        ".git/info/exclude",
        ".git/objects/info/commit-graph",
        try packFile(arena, io, &git, ".pack"),
        try packFile(arena, io, &git, ".idx"),
        try loose(arena, io, &git, "HEAD"),
        try loose(arena, io, &git, "HEAD^{tree}"),
        try loose(arena, io, &git, "HEAD:d/b"),
    };
    var on_purpose = onPurpose(.{ .commit = files[10], .pack_index = files[9] }, try emptyDirectorySize(io, git.dir));
    var apart: u32 = 0;
    var asked: u32 = 0;
    for (files) |path| {
        const sound = try kept(arena, try git.readFile(io, path));
        for (std.enums.values(Damage)) |damage| {
            try put(io, git.dir, path, try damage.of(arena, sound), damage);
            for (std.enums.values(Question)) |q| {
                asked += 1;
                var theirs = try git.capture(io, q.typed());
                defer theirs.deinit(testing.allocator);
                const ours = answer(q, arena, io, git.dir) catch |err| {
                    if (err == error.OutOfMemory) return err;
                    if (theirs.code != 0 or OnPurpose.find(&on_purpose, path, damage, q, err)) continue;
                    apart += 1;
                    std.debug.print("{s} {t}, {t}: relic {t}, git answers {d} bytes; {s}\n", .{ path, damage, q, err, theirs.stdout.len, std.mem.trimEnd(u8, theirs.stderr, "\n") });
                    continue;
                };
                const wanted = try said(q, arena, theirs.stdout);
                if (theirs.code == 0 and std.mem.eql(u8, wanted, ours)) continue;
                if (theirs.code != 0 and OnPurpose.find(&on_purpose, path, damage, q, null)) continue;
                apart += 1;
                std.debug.print("{s} {t}, {t}: relic answers {d} bytes, git ({d}) {d} bytes; {s}\n", .{ path, damage, q, ours.len, theirs.code, wanted.len, std.mem.trimEnd(u8, theirs.stderr, "\n") });
                if (theirs.code == 0) std.debug.print("--- relic\n{s}\n--- git\n{s}\n---\n", .{ ours, wanted });
            }
        }
        try put(io, git.dir, path, sound, .gone);
    }
    for (on_purpose) |one| if (!one.seen) {
        apart += 1;
        std.debug.print("{s}: relic no longer answers otherwise than git, {any}\n", .{ one.path, one.relic });
    };
    errdefer std.debug.print("{d} of {d} answers are not git's\n", .{ apart, asked });
    try expect.equal(0, apart);
}

test "a directory in the place of config.worktree or core.excludesFile stops relic where it stops git" {
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var git = try fixture(io);
    defer git.deinit();
    git.report_failures = false;
    // The harness's own `core.excludesFile` would stand before the repository's.
    git.defaults = &.{};
    try git.exec(io, &.{ "config", "extensions.worktreeConfig", "true" });
    const top = try git.dir.realPathFileAlloc(io, ".", arena);
    try git.exec(io, &.{ "config", "core.excludesFile", try arena.print("{s}/excludes", .{top}) });
    // git opens the configuration as a stream, which fails for a directory
    // everywhere; of the excludes it reads the bytes the size says.
    const has_size = try emptyDirectorySize(io, git.dir) != 0;
    for ([_][]const u8{ ".git/config.worktree", "excludes" }, [_]bool{ true, has_size }) |path, stops| {
        errdefer std.debug.print("with a directory at {s}\n", .{path});
        const without = try answer(.status, arena, io, git.dir);
        try git.dir.createDir(io, path, .default_dir);
        var theirs = try git.capture(io, Question.status.typed());
        defer theirs.deinit(testing.allocator);
        try expect.equal(stops, theirs.code != 0);
        if (stops) try expect.failure(error.IsDir, answer(.status, arena, io, git.dir)) else {
            const ours = try answer(.status, arena, io, git.dir);
            try testing.expectEqualStrings(try said(.status, arena, theirs.stdout), ours);
            try testing.expectEqualStrings(without, ours);
        }
        try git.dir.deleteDir(io, path);
    }
}

const Without = enum { absent, directory, skipped };

test "a file is taken in by the .gitattributes the index has where the working tree has none" {
    const io = testing.io;
    const gpa = testing.allocator;
    var apart: usize = 0;
    for (std.enums.values(Without)) |how| for ([_][]const u8{ "", "sub/" }) |under| {
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var git = try testgit.Repo.init(gpa, io, &.{});
        defer git.deinit();
        const attrs_path = try arena.print("{s}.gitattributes", .{under});
        const path = try arena.print("{s}x.txt", .{under});
        try git.writeFile(io, attrs_path, "x.txt text\n");
        try git.writeFile(io, path, "a\nb\n");
        try git.exec(io, &.{ "add", "-A" });
        try git.exec(io, &.{ "commit", "-q", "-m", "one" });
        if (how == .skipped) try git.exec(io, &.{ "update-index", "--skip-worktree", attrs_path });
        try git.dir.deleteFile(io, attrs_path);
        if (how == .directory) try git.dir.createDir(io, attrs_path, .default_dir);
        try git.writeFile(io, path, "a\r\nb\r\nc\r\n");
        var repo = try Repository.open(gpa, io, git.dir, .{ .discover = false });
        defer repo.deinit(io);
        var index = try repo.openIndex(io);
        defer index.deinit();
        var state = try repo.loadWorktree(io, .{ .filters = .none });
        defer state.deinit(io);
        _ = try worktree.addAll(gpa, io, repo.workDirectory().?, .{ .index = &index, .db = repo.objectDatabase() }, .{ .rules = state.rules(), .programs = null, .stage_deletions = false });
        const ours = try arena.print("{f}", .{index.find(path).?.oid});
        try git.exec(io, &.{ "add", "--", path });
        const theirs = std.mem.trim(u8, try kept(arena, try git.run(io, &.{ "rev-parse", try arena.print(":{s}", .{path}) })), "\r\n");
        if (std.mem.eql(u8, ours, theirs)) continue;
        apart += 1;
        std.debug.print("apart: {t} at \"{s}\": relic {s}, git {s}\n", .{ how, under, ours, theirs });
    };
    try expect.equal(0, apart);
}

test "a .gitignore that is skip-worktree and not there is read from the index" {
    const io = testing.io;
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    try git.writeFile(io, "sub/.gitignore", "*.log\n");
    try git.writeFile(io, "sub/x", "x\n");
    try git.exec(io, &.{ "add", "-A" });
    try git.exec(io, &.{ "commit", "-q", "-m", "one" });
    try git.exec(io, &.{ "update-index", "--skip-worktree", "sub/.gitignore" });
    try git.dir.deleteFile(io, "sub/.gitignore");
    try git.writeFile(io, "sub/a.log", "log\n");
    var theirs = try git.capture(io, Question.status.typed());
    defer theirs.deinit(gpa);
    try theirs.expectEnd(&.{0});
    try testing.expectEqualStrings(try said(.status, arena, theirs.stdout), try answer(.status, arena, io, git.dir));
}
