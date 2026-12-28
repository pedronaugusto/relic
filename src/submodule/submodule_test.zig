//! Submodules against the real git.
//!
//! Every fixture is three repositories `git submodule add` put together: a
//! superproject with `vendor/lib`, which has `deep/inner` of its own, both
//! recorded with a url relative to the superproject's. What this does to one
//! clone is compared with what git does to a twin cloned from the same
//! place, through `git submodule status`, `git status --porcelain=v2`, the
//! configuration files byte for byte, and `git fsck`.

const suite = @import("../testing/helpers.zig");
const std = @import("std");
const expect = @import("shakedown").expect;
const fs_mod = @import("../fs/fs.zig");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const testgit = @import("../testing/git.zig");
const hash = @import("../hash/hash.zig");
const object = @import("../object/object.zig");
const repo_mod = @import("../repo/repo.zig");
const worktree = @import("../checkout/checkout.zig");
const submodule = @import("submodule.zig");
const changes = @import("changes.zig");
const gitmodules_mod = @import("../config/gitmodules.zig");
const hooks_mod = @import("../hooks.zig");
const program = @import("../process.zig").program;
const Grants = @import("../repo/grants.zig").Grants;
const merging = @import("../commit/merging.zig");
const three_way = @import("../merge/three_way.zig");
const rebase_mod = @import("../rebase/rebase.zig");
const pull = @import("../transport/pull.zig");
const remove = @import("../stage/remove.zig");
const order = @import("../text.zig").order;
const Oid = hash.Oid;
const Repository = repo_mod.Repository;
const testing = std.testing;

const who: object.Signature = .{
    .name = "Fixture",
    .email = "fixture@example.com",
    .when_secs = 1_700_000_000,
    .offset_minutes = 0,
};

fn absolute(gpa: Allocator, io: Io, dir: Io.Dir) ![]u8 {
    var buf: [4096]u8 = undefined;
    const len = try dir.realPath(io, &buf);
    const out = try gpa.dupe(u8, buf[0..len]);
    if (builtin.target.os.tag == .windows) std.mem.replaceScalar(u8, out, '\\', '/');
    return out;
}

/// `inner`, `lib` holding it at `deep/inner`, and `super` holding `lib` at
/// `vendor/lib`, populated all the way down: three repositories beside each
/// other in one directory, so `../inner` is a url from one to another.
///
/// git builds them once for the test process (`builtFixture`), and each
/// fixture is a copy: building them is three clones of submodules, by a shell
/// script, and some thirty other processes of git's.
const Fixture = struct {
    /// The directory they are in, and their environment.
    owner: testgit.Repo,
    inner: testgit.Repo,
    lib: testgit.Repo,
    super: testgit.Repo,

    fn init(gpa: Allocator, io: Io) !Fixture {
        const built = try builtFixture(io);
        var owner = try testgit.Repo.copyOfUnrefreshed(gpa, io, &built.fixture.owner);
        errdefer owner.deinit();
        try owner.moveNames(io, &built.fixture.owner, &owner);
        var f = try open(owner, io);
        errdefer for (f.repositories()) |repo| repo.dir.close(io);
        for (f.repositories()) |repo| try repo.refresh(io, true);
        return f;
    }

    fn open(owner: testgit.Repo, io: Io) !Fixture {
        var dirs: [3]Io.Dir = undefined;
        for ([_][]const u8{ "inner", "lib", "super" }, &dirs, 0..) |name, *dir, n| {
            errdefer for (dirs[0..n]) |made| made.close(io);
            dir.* = try owner.dir.openDir(io, name, .{ .iterate = true });
        }
        var f: Fixture = .{ .owner = owner, .inner = owner, .lib = owner, .super = owner };
        for (f.repositories(), dirs) |repo, dir| repo.dir = dir;
        return f;
    }

    fn repositories(f: *Fixture) [3]*testgit.Repo {
        return .{ &f.inner, &f.lib, &f.super };
    }

    /// The fixture as git builds it, in `owner`'s directory.
    fn build(owner: *testgit.Repo, io: Io) !Fixture {
        for ([_][]const u8{ "inner", "lib", "super" }) |name| try owner.exec(io, &.{ "init", "-q", "-b", "main", name });
        var f = try open(owner.*, io);
        errdefer for (f.repositories()) |repo| repo.dir.close(io);
        try f.inner.writeFile(io, "i.txt", "inner\n");
        try f.inner.exec(io, &.{ "add", "-A" });
        try f.inner.exec(io, &.{ "commit", "-q", "-m", "inner" });

        try f.lib.writeFile(io, "l.txt", "lib\n");
        try f.lib.exec(io, &.{ "add", "-A" });
        try f.lib.exec(io, &.{ "submodule", "add", "-q", "../inner", "deep/inner" });
        try f.lib.exec(io, &.{ "commit", "-q", "-m", "lib" });

        try f.super.writeFile(io, "s.txt", "super\n");
        try f.super.exec(io, &.{ "add", "-A" });
        try f.super.exec(io, &.{ "commit", "-q", "-m", "super" });
        try f.super.exec(io, &.{ "submodule", "add", "-q", "../lib", "vendor/lib" });
        try f.super.exec(io, &.{ "commit", "-q", "-m", "add lib" });
        try f.super.exec(io, &.{ "submodule", "update", "-q", "--init", "--recursive" });
        return f;
    }

    /// Whether each repository's branch is at the commit git built it with.
    fn asBuilt(f: *Fixture, io: Io, built: *BuiltFixture) !bool {
        for (f.repositories(), built.fixture.repositories()) |repo, as| for ([_][]const u8{ ".git/HEAD", ".git/refs/heads/main" }) |path| {
            const now = try repo.readFile(io, path);
            defer repo.gpa.free(now);
            const then = try as.readFile(io, path);
            defer as.gpa.free(then);
            if (!std.mem.eql(u8, now, then)) return false;
        };
        return true;
    }

    fn deinit(f: *Fixture) void {
        for (f.repositories()) |repo| repo.dir.close(testing.io);
        f.owner.deinit();
        f.* = undefined;
    }
};

/// The fixture git built and its two clones of `super`, kept for the copies.
const BuiltFixture = struct {
    fixture: Fixture,
    /// Without its submodules, and with every one.
    clones: [2]Clone,
};

var built_fixture: ?BuiltFixture = null;

fn builtFixture(io: Io) !*BuiltFixture {
    if (built_fixture) |*built| return built;
    // Kept to the run's end, past every test's leak check.
    const gpa = std.heap.page_allocator;
    var owner = try testgit.Repo.init(gpa, io, &.{});
    errdefer owner.deinit();
    // The directory is no repository, only what holds three.
    try owner.dir.deleteTree(io, ".git");
    var fixture = try Fixture.build(&owner, io);
    var alone = try Clone.init(gpa, io, &fixture.super, false);
    errdefer alone.deinit(io);
    built_fixture = .{ .fixture = fixture, .clones = .{ alone, try Clone.init(gpa, io, &fixture.super, true) } };
    return &built_fixture.?;
}

/// A clone of a repository, in a directory of its own beside the others.
const Clone = struct {
    owner: testgit.Repo,
    git: testgit.Repo,

    fn init(gpa: Allocator, io: Io, from: *testgit.Repo, recursive: bool) !Clone {
        var owner = try testgit.Repo.init(gpa, io, &.{});
        errdefer owner.deinit();
        const url = try absolute(gpa, io, from.dir);
        defer gpa.free(url);
        if (recursive) {
            try owner.exec(io, &.{ "clone", "-q", "--recurse-submodules", url, "c" });
        } else {
            try owner.exec(io, &.{ "clone", "-q", url, "c" });
        }
        var git = owner;
        git.dir = try owner.dir.openDir(io, "c", .{ .iterate = true });
        return .{ .owner = owner, .git = git };
    }

    /// A clone of `f`'s `super`: a copy of the one git made where `f` is still
    /// as built, and git's own where a test has committed to it.
    fn of(gpa: Allocator, io: Io, f: *Fixture, recursive: bool) !Clone {
        const built = try builtFixture(io);
        if (!try f.asBuilt(io, built)) return init(gpa, io, &f.super, recursive);
        var owner = try testgit.Repo.copyOfUnrefreshed(gpa, io, &built.clones[@intFromBool(recursive)].owner);
        errdefer owner.deinit();
        try owner.moveNames(io, &built.fixture.owner, &f.owner);
        var git = owner;
        git.dir = try owner.dir.openDir(io, "c", .{ .iterate = true });
        errdefer git.dir.close(io);
        try git.refresh(io, true);
        return .{ .owner = owner, .git = git };
    }

    fn deinit(c: *Clone, io: Io) void {
        c.git.dir.close(io);
        c.owner.deinit();
        c.* = undefined;
    }

    fn open(c: *Clone, gpa: Allocator, io: Io) !Repository {
        return Repository.open(gpa, io, c.git.dir, .{ .discover = false });
    }
};

/// `git submodule status --recursive`, with the describe name git adds in
/// parentheses taken off each line.
fn gitSubmoduleStatus(gpa: Allocator, io: Io, git: *testgit.Repo) ![]u8 {
    const out = try git.run(io, &.{ "submodule", "status", "--recursive" });
    defer gpa.free(out);
    var kept: std.ArrayList(u8) = .empty;
    errdefer kept.deinit(gpa);
    var lines = std.mem.splitScalar(u8, out, '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        const end = std.mem.find(u8, line, " (") orelse line.len;
        try kept.appendSlice(gpa, line[0..end]);
        try kept.append(gpa, '\n');
    }
    return kept.toOwnedSlice(gpa);
}

/// This package's `submodule.status`, printed the way git prints it.
fn relicSubmoduleStatus(gpa: Allocator, io: Io, repo: *Repository) ![]u8 {
    var result = try submodule.status(gpa, io, repo, .{ .recursive = true });
    defer result.deinit();
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    for (result.entries) |entry| {
        var hex: [hash.max_hex_len]u8 = undefined;
        const line = try gpa.print("{c}{s} {s}\n", .{ @backingInt(entry.state), entry.oid.hex(&hex), entry.path });
        defer gpa.free(line);
        try out.appendSlice(gpa, line);
    }
    return out.toOwnedSlice(gpa);
}

fn expectSubmoduleStatusAgrees(gpa: Allocator, io: Io, git: *testgit.Repo, repo: *Repository) !void {
    const theirs = try gitSubmoduleStatus(gpa, io, git);
    defer gpa.free(theirs);
    const ours = try relicSubmoduleStatus(gpa, io, repo);
    defer gpa.free(ours);
    try testing.expectEqualStrings(theirs, ours);
}

fn changeLetter(change: worktree.Change) u8 {
    return switch (change) {
        .unmodified, .untracked, .ignored => '.',
        .added => 'A',
        .modified => 'M',
        .deleted => 'D',
        .type_changed => 'T',
        .renamed => 'R',
        .copied => 'C',
    };
}

/// `git status --porcelain=v2 --untracked-files=all`, reduced to what a
/// status entry here carries: `XY <sub> path` for a changed path and
/// `? path` for an untracked one, sorted.
fn gitPorcelainV2(gpa: Allocator, io: Io, git: *testgit.Repo) ![]u8 {
    const out = try git.run(io, &.{ "status", "--porcelain=v2", "--untracked-files=all" });
    defer gpa.free(out);
    var lines: std.ArrayList([]const u8) = .empty;
    defer {
        for (lines.items) |l| gpa.free(l);
        lines.deinit(gpa);
    }
    var it = std.mem.splitScalar(u8, out, '\n');
    while (it.next()) |line| {
        if (line.len == 0) continue;
        if (line[0] == '?') {
            try lines.append(gpa, try gpa.dupe(u8, line));
            continue;
        }
        if (line[0] != '1') continue;
        var fields = std.mem.splitScalar(u8, line, ' ');
        _ = fields.next();
        const xy = fields.next().?;
        const sub = fields.next().?;
        for (0..5) |_| _ = fields.next();
        const path = fields.rest();
        try lines.append(gpa, try gpa.print("{s} {s} {s}", .{ xy, sub, path }));
    }
    return joinSorted(gpa, lines.items);
}

/// `worktree.status` in `repo`, with the probe `submodule.StatusProbe`
/// gives it, reduced the same way.
fn relicPorcelainV2(gpa: Allocator, io: Io, repo: *Repository, options: submodule.StatusProbe.ProbeOptions) ![]u8 {
    var index = try repo.openIndex(io);
    defer index.deinit();
    var state = try repo.loadWorktree(io, .{ .filters = .none });
    defer state.deinit(io);
    const rules = state.rules();
    var probe = try submodule.StatusProbe.init(gpa, io, repo, &index, options);
    defer probe.deinit();
    var result = try worktree.status(gpa, io, repo.workDirectory().?, .{ .index = &index, .db = repo.objectDatabase() }, .{
        .rules = rules,
        .head_tree = try repo.headTree(io),
        .untracked = .all,
        .submodules = probe.probe(),
        .programs = null,
    });
    defer result.deinit();

    var lines: std.ArrayList([]const u8) = .empty;
    defer {
        for (lines.items) |l| gpa.free(l);
        lines.deinit(gpa);
    }
    for (result.entries) |entry| {
        if (entry.unstaged == .untracked) {
            try lines.append(gpa, try gpa.print("? {s}", .{entry.path}));
            continue;
        }
        var sub: [4]u8 = "N...".*;
        if (entry.submodule) |found| {
            sub = .{
                'S',
                if (found.new_commits) 'C' else '.',
                if (found.modified_content) 'M' else '.',
                if (found.untracked_content) 'U' else '.',
            };
        }
        try lines.append(gpa, try gpa.print("{c}{c} {s} {s}", .{
            changeLetter(entry.staged), changeLetter(entry.unstaged), &sub, entry.path,
        }));
    }
    return joinSorted(gpa, lines.items);
}

fn joinSorted(gpa: Allocator, lines: [][]const u8) ![]u8 {
    order.bytes([]const u8, lines);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    for (lines) |line| {
        try out.appendSlice(gpa, line);
        try out.append(gpa, '\n');
    }
    return out.toOwnedSlice(gpa);
}

fn expectPorcelainV2Agrees(gpa: Allocator, io: Io, git: *testgit.Repo, options: submodule.StatusProbe.ProbeOptions) !void {
    var repo = try Repository.open(gpa, io, git.dir, .{ .discover = false });
    defer repo.deinit(io);
    const theirs = try gitPorcelainV2(gpa, io, git);
    defer gpa.free(theirs);
    const ours = try relicPorcelainV2(gpa, io, &repo, options);
    defer gpa.free(ours);
    try testing.expectEqualStrings(theirs, ours);
}

fn readAt(gpa: Allocator, io: Io, dir: Io.Dir, path: []const u8) ![]u8 {
    return dir.readFileAlloc(io, path, gpa, .limited(1 << 20));
}

fn expectSameFile(gpa: Allocator, io: Io, a: Io.Dir, b: Io.Dir, path: []const u8) !void {
    const left = try readAt(gpa, io, a, path);
    defer gpa.free(left);
    const right = try readAt(gpa, io, b, path);
    defer gpa.free(right);
    testing.expectEqualStrings(left, right) catch |err| {
        std.debug.print("{s} differs\n", .{path});
        return err;
    };
}

/// Open the repository again, for a test that changed its configuration
/// through git: a `Repository` holds what it read at open.
fn reopen(gpa: Allocator, io: Io, repo: *Repository, dir: Io.Dir) !void {
    repo.deinit(io);
    repo.* = try Repository.open(gpa, io, dir, .{ .discover = false });
}

fn fsck(io: Io, git: *testgit.Repo) !void {
    try git.exec(io, &.{ "fsck", "--no-progress", "--no-dangling" });
}

//=========================================================================
// .gitmodules and the layout
//=========================================================================

test "the fixture's layout is git's: a .git file, core.worktree, and modules nested in modules" {
    const gpa = testing.allocator;
    const io = testing.io;
    var f = try Fixture.init(gpa, io);
    defer f.deinit();

    const dot_git = try readAt(gpa, io, f.super.dir, "vendor/lib/.git");
    defer gpa.free(dot_git);
    try testing.expectEqualStrings("gitdir: ../../.git/modules/vendor/lib\n", dot_git);
    const nested = try readAt(gpa, io, f.super.dir, "vendor/lib/deep/inner/.git");
    defer gpa.free(nested);
    try testing.expectEqualStrings("gitdir: ../../../../.git/modules/vendor/lib/modules/deep/inner\n", nested);

    // A submodule's repository opens through its `.git` file.
    var repo = try Repository.open(gpa, io, f.super.dir, .{ .discover = false });
    defer repo.deinit(io);
    var lib_dir = try f.super.dir.openDir(io, "vendor/lib", .{});
    defer lib_dir.close(io);
    var lib = try Repository.open(gpa, io, lib_dir, .{ .discover = false });
    defer lib.deinit(io);
    const lib_head = (try lib.head(io)).?;
    gpa.free(lib_head.name);

    var index = try repo.openIndex(io);
    defer index.deinit();
    var listing = try submodule.list(gpa, io, &repo, &index, null);
    defer listing.deinit();
    try expect.equal(@as(usize, 1), listing.entries.len);
    try testing.expectEqualStrings("vendor/lib", listing.entries[0].path);
    try testing.expectEqualStrings("vendor/lib", listing.entries[0].name().?);
    const recorded = try f.super.line(io, &.{ "rev-parse", "HEAD:vendor/lib" });
    defer gpa.free(recorded);
    try testing.expect(listing.entries[0].recorded.?.eql(try Oid.parse(.sha1, recorded)));
}

test ".gitmodules is read from the index, then from HEAD, when the working tree has none" {
    const gpa = testing.allocator;
    const io = testing.io;
    var f = try Fixture.init(gpa, io);
    defer f.deinit();
    var repo = try Repository.open(gpa, io, f.super.dir, .{ .discover = false });
    defer repo.deinit(io);

    try f.super.dir.deleteFile(io, ".gitmodules");
    {
        var index = try repo.openIndex(io);
        defer index.deinit();
        var modules = try submodule.loadGitmodules(gpa, io, &repo, &index);
        defer modules.deinit();
        try testing.expect(modules.byPath("vendor/lib") != null);
    }
    try f.super.exec(io, &.{ "rm", "-q", "--cached", ".gitmodules" });
    {
        var index = try repo.openIndex(io);
        defer index.deinit();
        var modules = try submodule.loadGitmodules(gpa, io, &repo, &index);
        defer modules.deinit();
        try testing.expect(modules.byPath("vendor/lib") != null);
    }
    try f.super.exec(io, &.{ "commit", "-q", "-m", "no gitmodules" });
    {
        var index = try repo.openIndex(io);
        defer index.deinit();
        var modules = try submodule.loadGitmodules(gpa, io, &repo, &index);
        defer modules.deinit();
        try expect.equal(@as(usize, 0), modules.submodules.len);
        // And a gitlink nothing names is refused by name, as git refuses it.
        var refusal: submodule.Refusal = .{};
        try expect.failure(error.NoSubmoduleMapping, submodule.status(gpa, io, &repo, .{ .refusal = &refusal }));
        try testing.expectEqualStrings("vendor/lib", refusal.path());
    }
}

//=========================================================================
// Gitlinks in the working tree
//=========================================================================

test "a moved submodule is staged as git add -A stages it, and the tree is git's" {
    const gpa = testing.allocator;
    const io = testing.io;
    var f = try Fixture.init(gpa, io);
    defer f.deinit();
    var repo = try Repository.open(gpa, io, f.super.dir, .{ .discover = false });
    defer repo.deinit(io);

    var lib = f.super;
    lib.dir = try f.super.dir.openDir(io, "vendor/lib", .{});
    defer lib.dir.close(io);
    try lib.exec(io, &.{ "commit", "-q", "--allow-empty", "-m", "moved" });
    // Something in the directory that is not the submodule's business.
    try f.super.writeFile(io, "vendor/lib/untracked.txt", "x\n");

    var index = try repo.openIndex(io);
    defer index.deinit();
    var state = try repo.loadWorktree(io, .{ .filters = .none });
    defer state.deinit(io);
    const outcome = try worktree.addAll(gpa, io, repo.workDirectory().?, .{ .index = &index, .db = repo.objectDatabase() }, .{ .rules = state.rules(), .programs = null });
    try expect.equal(@as(u32, 1), outcome.gitlinks_moved);
    try testing.expect(index.find("vendor/lib/untracked.txt") == null);
    const tree = try worktree.writeTree(gpa, io, &index, repo.objectDatabase());

    try f.super.exec(io, &.{ "add", "-A" });
    const theirs = try f.super.line(io, &.{"write-tree"});
    defer gpa.free(theirs);
    var hex: [hash.max_hex_len]u8 = undefined;
    try testing.expectEqualStrings(theirs, tree.hex(&hex));
}

test "an unpopulated submodule stays recorded, and a removed one is staged as removed" {
    const gpa = testing.allocator;
    const io = testing.io;
    var f = try Fixture.init(gpa, io);
    defer f.deinit();
    var c = try Clone.of(gpa, io, &f, false);
    defer c.deinit(io);
    var repo = try c.open(gpa, io);
    defer repo.deinit(io);

    // Unpopulated, with a file git does not look at in the empty directory.
    try c.git.writeFile(io, "vendor/lib/junk", "junk\n");
    {
        var index = try repo.openIndex(io);
        defer index.deinit();
        var state = try repo.loadWorktree(io, .{ .filters = .none });
        defer state.deinit(io);
        _ = try worktree.addAll(gpa, io, repo.workDirectory().?, .{ .index = &index, .db = repo.objectDatabase() }, .{ .rules = state.rules(), .programs = null });
        try testing.expect(index.find("vendor/lib").?.mode == .gitlink);
        try testing.expect(index.find("vendor/lib/junk") == null);
        const tree = try worktree.writeTree(gpa, io, &index, repo.objectDatabase());
        try testing.expect(tree.eql((try repo.headTree(io)).?));

        var listing = try worktree.list(gpa, io, repo.workDirectory().?, .{ .index = &index, .db = repo.objectDatabase() }, state.rules());
        defer listing.deinit();
        const others = try c.git.run(io, &.{ "ls-files", "-o" });
        defer gpa.free(others);
        try expect.equal(@as(usize, 0), listing.untracked().len);
        try testing.expectEqualStrings("", others);
    }
    try expectPorcelainV2Agrees(gpa, io, &c.git, .{ .programs = null });

    // Gone altogether: git stages the gitlink's removal.
    try c.git.dir.deleteTree(io, "vendor/lib");
    try expectPorcelainV2Agrees(gpa, io, &c.git, .{ .programs = null });
    {
        var index = try repo.openIndex(io);
        defer index.deinit();
        var state = try repo.loadWorktree(io, .{ .filters = .none });
        defer state.deinit(io);
        _ = try worktree.addAll(gpa, io, repo.workDirectory().?, .{ .index = &index, .db = repo.objectDatabase() }, .{ .rules = state.rules(), .programs = null });
        try testing.expect(index.find("vendor/lib") == null);
        const tree = try worktree.writeTree(gpa, io, &index, repo.objectDatabase());
        try c.git.exec(io, &.{ "add", "-A" });
        const theirs = try c.git.line(io, &.{"write-tree"});
        defer gpa.free(theirs);
        var hex: [hash.max_hex_len]u8 = undefined;
        try testing.expectEqualStrings(theirs, tree.hex(&hex));
    }
}

test "checkout makes an empty directory for a gitlink and takes an empty one away" {
    const gpa = testing.allocator;
    const io = testing.io;
    var f = try Fixture.init(gpa, io);
    defer f.deinit();
    var c = try Clone.of(gpa, io, &f, false);
    defer c.deinit(io);
    var repo = try c.open(gpa, io);
    defer repo.deinit(io);

    const before_text = try c.git.line(io, &.{ "rev-parse", "HEAD~1^{tree}" });
    defer gpa.free(before_text);
    const before = try Oid.parse(.sha1, before_text);
    const with_lib = (try repo.headTree(io)).?;

    var index = try repo.openIndex(io);
    defer index.deinit();
    var state = try repo.loadWorktree(io, .{ .filters = .none });
    defer state.deinit(io);
    _ = try worktree.checkout(gpa, io, repo.workDirectory().?, .{ .index = &index, .db = repo.objectDatabase(), .tree = before, .mode = .replace_staged }, .{ .rules = state.rules(), .programs = null });
    try testing.expect((try fs_mod.statAt(io, repo.workDirectory().?, "vendor/lib")) == null);
    const outcome = try worktree.checkout(gpa, io, repo.workDirectory().?, .{ .index = &index, .db = repo.objectDatabase(), .tree = with_lib, .mode = .replace_staged }, .{ .rules = state.rules(), .programs = null });
    try expect.equal(@as(u32, 1), outcome.gitlinks);
    const found = (try fs_mod.statAt(io, repo.workDirectory().?, "vendor/lib")).?;
    try expect.equal(Io.File.Kind.directory, found.kind);
    try index.write(io, repo.gitDirectory(), "index", .{ .lock = repo.indexLock() });
    try expectPorcelainV2Agrees(gpa, io, &c.git, .{ .programs = null });
}

//=========================================================================
// Status
//=========================================================================

test "the superproject's status reports each submodule state as git status --porcelain=v2 does" {
    const gpa = testing.allocator;
    const io = testing.io;
    var f = try Fixture.init(gpa, io);
    defer f.deinit();
    var lib = f.super;
    lib.dir = try f.super.dir.openDir(io, "vendor/lib", .{});
    defer lib.dir.close(io);
    var inner = f.super;
    inner.dir = try f.super.dir.openDir(io, "vendor/lib/deep/inner", .{});
    defer inner.dir.close(io);

    try expectPorcelainV2Agrees(gpa, io, &f.super, .{ .programs = null });

    // Untracked content.
    try lib.writeFile(io, "u.txt", "u\n");
    try expectPorcelainV2Agrees(gpa, io, &f.super, .{ .programs = null });
    // Modified content too.
    try lib.writeFile(io, "l.txt", "changed\n");
    try expectPorcelainV2Agrees(gpa, io, &f.super, .{ .programs = null });
    try lib.exec(io, &.{ "checkout", "-q", "l.txt" });
    try lib.dir.deleteFile(io, "u.txt");

    // Only a submodule of the submodule has an untracked file: untracked
    // content above, not modified.
    try inner.writeFile(io, "x.txt", "x\n");
    try expectPorcelainV2Agrees(gpa, io, &f.super, .{ .programs = null });
    try inner.dir.deleteFile(io, "x.txt");
    // Modified two levels down is modified at the top.
    try inner.writeFile(io, "i.txt", "changed\n");
    try expectPorcelainV2Agrees(gpa, io, &f.super, .{ .programs = null });
    try inner.exec(io, &.{ "checkout", "-q", "i.txt" });

    // New commits, and each ignore setting over all three kinds of change.
    try lib.exec(io, &.{ "commit", "-q", "--allow-empty", "-m", "moved" });
    try lib.writeFile(io, "u.txt", "u\n");
    try lib.writeFile(io, "l.txt", "changed\n");
    try expectPorcelainV2Agrees(gpa, io, &f.super, .{ .programs = null });
    for ([_][]const u8{ "all", "dirty", "untracked", "none" }) |value| {
        try f.super.setConfig(io, "submodule.vendor/lib.ignore", value);
        try expectPorcelainV2Agrees(gpa, io, &f.super, .{ .programs = null });
    }
    try f.super.exec(io, &.{ "config", "--unset", "submodule.vendor/lib.ignore" });
    // From .gitmodules, and from diff.ignoreSubmodules, which the file beats.
    try f.super.setConfig(io, "diff.ignoreSubmodules", "dirty");
    try expectPorcelainV2Agrees(gpa, io, &f.super, .{ .programs = null });
    try f.super.exec(io, &.{ "config", "-f", ".gitmodules", "submodule.vendor/lib.ignore", "untracked" });
    try expectPorcelainV2Agrees(gpa, io, &f.super, .{ .programs = null });
    try f.super.exec(io, &.{ "config", "--unset", "diff.ignoreSubmodules" });
    try f.super.exec(io, &.{ "checkout", "-q", ".gitmodules" });

    // A staged gitlink change shows whatever the setting says.
    try f.super.exec(io, &.{ "add", "vendor/lib" });
    try f.super.setConfig(io, "submodule.vendor/lib.ignore", "all");
    try expectPorcelainV2Agrees(gpa, io, &f.super, .{ .programs = null });
    try f.super.exec(io, &.{ "config", "--unset", "submodule.vendor/lib.ignore" });
    try expectPorcelainV2Agrees(gpa, io, &f.super, .{ .programs = null });

    // `--ignore-submodules=all` beats everything, the staged change too.
    const theirs = try f.super.run(io, &.{ "status", "--porcelain=v2", "--untracked-files=all", "--ignore-submodules=all" });
    defer gpa.free(theirs);
    var repo = try Repository.open(gpa, io, f.super.dir, .{ .discover = false });
    defer repo.deinit(io);
    const ours = try relicPorcelainV2(gpa, io, &repo, .{ .ignore = .all, .programs = null });
    defer gpa.free(ours);
    try testing.expectEqualStrings(theirs, ours);
}

test "git submodule status and this agree in every state" {
    const gpa = testing.allocator;
    const io = testing.io;
    var f = try Fixture.init(gpa, io);
    defer f.deinit();

    var c = try Clone.of(gpa, io, &f, false);
    defer c.deinit(io);
    var repo = try c.open(gpa, io);
    defer repo.deinit(io);
    // Not initialised.
    try expectSubmoduleStatusAgrees(gpa, io, &c.git, &repo);
    // Initialised, not populated.
    try c.git.exec(io, &.{ "submodule", "init" });
    repo.deinit(io);
    repo = try c.open(gpa, io);
    try expectSubmoduleStatusAgrees(gpa, io, &c.git, &repo);
    // Populated, recursively: the nested one is listed under its parent.
    try c.git.exec(io, &.{ "submodule", "update", "-q", "--init", "--recursive" });
    try expectSubmoduleStatusAgrees(gpa, io, &c.git, &repo);
    // Moved, at both depths.
    var lib = c.git;
    lib.dir = try c.git.dir.openDir(io, "vendor/lib", .{});
    defer lib.dir.close(io);
    try lib.exec(io, &.{ "commit", "-q", "--allow-empty", "-m", "moved" });
    var inner = c.git;
    inner.dir = try c.git.dir.openDir(io, "vendor/lib/deep/inner", .{});
    defer inner.dir.close(io);
    try inner.exec(io, &.{ "commit", "-q", "--allow-empty", "-m", "moved too" });
    try expectSubmoduleStatusAgrees(gpa, io, &c.git, &repo);

    // Unmerged in the superproject: two sides moving it to two commits
    // neither of which descends from the other.
    const recorded = try c.git.line(io, &.{ "rev-parse", "HEAD:vendor/lib" });
    defer gpa.free(recorded);
    try c.git.exec(io, &.{ "checkout", "-q", "-b", "other" });
    try c.git.exec(io, &.{ "add", "vendor/lib" });
    try c.git.exec(io, &.{ "commit", "-q", "-m", "one side" });
    try c.git.exec(io, &.{ "checkout", "-q", "main" });
    try lib.exec(io, &.{ "checkout", "-q", "--detach", recorded });
    try lib.exec(io, &.{ "commit", "-q", "--allow-empty", "-m", "the other side" });
    try c.git.exec(io, &.{ "add", "vendor/lib" });
    try c.git.exec(io, &.{ "commit", "-q", "-m", "other side" });
    c.git.report_failures = false;
    c.git.exec(io, &.{ "merge", "-q", "other" }) catch {};
    c.git.report_failures = true;
    const unmerged = try c.git.run(io, &.{ "ls-files", "-u" });
    defer gpa.free(unmerged);
    try testing.expect(unmerged.len > 0);
    const theirs = try c.git.run(io, &.{ "submodule", "status" });
    defer gpa.free(theirs);
    var result = try submodule.status(gpa, io, &repo, .{});
    defer result.deinit();
    try expect.equal(submodule.State.conflict, result.entries[0].state);
    try testing.expect(std.mem.startsWith(u8, theirs, "U0000000000000000000000000000000000000000 vendor/lib"));
}

//=========================================================================
// init, sync, deinit, absorbgitdirs
//=========================================================================

test "init writes .git/config byte for byte as git submodule init writes it" {
    const gpa = testing.allocator;
    const io = testing.io;
    var f = try Fixture.init(gpa, io);
    defer f.deinit();
    try f.super.exec(io, &.{ "config", "-f", ".gitmodules", "submodule.vendor/lib.update", "rebase" });
    try f.super.exec(io, &.{ "commit", "-q", "-am", "rebase it" });

    var ours = try Clone.of(gpa, io, &f, false);
    defer ours.deinit(io);
    var theirs = try Clone.of(gpa, io, &f, false);
    defer theirs.deinit(io);
    var repo = try ours.open(gpa, io);
    defer repo.deinit(io);

    const outcome = try submodule.init(gpa, io, &repo, .{});
    try expect.equal(@as(u32, 1), outcome.registered);
    try expect.equal(@as(u32, 1), outcome.activated);
    try theirs.git.exec(io, &.{ "submodule", "init" });
    try expectSameFile(gpa, io, ours.git.dir, theirs.git.dir, ".git/config");
    // What was written is what the repository now reads.
    try testing.expect(repo.configuration().get("submodule.vendor/lib.url") != null);
    try expectSubmoduleStatusAgrees(gpa, io, &ours.git, &repo);

    // A second run changes nothing.
    const again = try submodule.init(gpa, io, &repo, .{});
    try expect.equal(@as(u32, 0), again.registered + again.activated);
    try expectSameFile(gpa, io, ours.git.dir, theirs.git.dir, ".git/config");
}

test "a name holding a quote and a backslash is registered, synced and removed as git does" {
    const gpa = testing.allocator;
    const io = testing.io;
    var f = try Fixture.init(gpa, io);
    defer f.deinit();
    try f.super.exec(io, &.{ "config", "-f", ".gitmodules", "--rename-section", "submodule.vendor/lib", "submodule.we\"ird\\name" });
    try f.super.exec(io, &.{ "commit", "-q", "-am", "rename it" });

    var ours = try Clone.of(gpa, io, &f, false);
    defer ours.deinit(io);
    var theirs = try Clone.of(gpa, io, &f, false);
    defer theirs.deinit(io);
    var repo = try ours.open(gpa, io);
    defer repo.deinit(io);

    const outcome = try submodule.init(gpa, io, &repo, .{});
    try expect.equal(@as(u32, 1), outcome.registered);
    try theirs.git.exec(io, &.{ "submodule", "init" });
    try expectSameFile(gpa, io, ours.git.dir, theirs.git.dir, ".git/config");
    try testing.expect(repo.configuration().get("submodule.we\"ird\\name.url") != null);

    for ([_]*testgit.Repo{ &ours.git, &theirs.git }) |g| {
        try g.exec(io, &.{ "config", "-f", ".gitmodules", "submodule.we\"ird\\name.url", "../elsewhere/lib" });
    }
    _ = try submodule.sync(gpa, io, &repo, .{});
    try theirs.git.exec(io, &.{ "submodule", "sync", "-q" });
    try expectSameFile(gpa, io, ours.git.dir, theirs.git.dir, ".git/config");

    const removed = try submodule.deinit(gpa, io, &repo, .{ .force = true, .programs = null });
    try expect.equal(@as(u32, 1), removed.unregistered);
    try theirs.git.exec(io, &.{ "submodule", "deinit", "-q", "-f", "--all" });
    // git finds the section to remove with `--get-regexp` over the name,
    // where `\n` is not a backslash and an `n`, so it leaves this one
    // behind; the section `git config --remove-section` names is the one
    // taken here.
    try theirs.git.exec(io, &.{ "config", "--remove-section", "submodule.we\"ird\\name" });
    try expectSameFile(gpa, io, ours.git.dir, theirs.git.dir, ".git/config");
    try testing.expect(repo.configuration().get("submodule.we\"ird\\name.url") == null);
}

test "a relative url resolves against the default remote, or against the superproject itself" {
    const gpa = testing.allocator;
    const io = testing.io;
    // git resolves a relative url against the default remote's url from 2.51
    // on; an older one against the superproject's own path.
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    try git.exec(io, &.{ "update-index", "--add", "--cacheinfo", "160000," ++ @as([40]u8, @splat('1')) ++ ",a" });
    try git.writeFile(io, ".gitmodules", "[submodule \"a\"]\n\tpath = a\n\turl = ../x/y\n");
    try git.exec(io, &.{ "add", ".gitmodules" });
    try git.exec(io, &.{ "commit", "-q", "-m", "a" });

    const Case = struct { setup: []const []const []const u8 };
    const cases = [_]Case{
        // No remote at all: the superproject's own path.
        .{ .setup = &.{} },
        // One remote, whatever its name.
        .{ .setup = &.{&.{ "remote", "add", "upstream", "https://h/p/q.git" }} },
        // Two, and no origin: the path again.
        .{ .setup = &.{&.{ "remote", "add", "other", "user@host:r/s" }} },
        // The branch's own remote.
        .{ .setup = &.{&.{ "config", "branch.main.remote", "other" }} },
        // Detached, with two: origin, which is not there.
        .{ .setup = &.{&.{ "checkout", "-q", "--detach" }} },
    };
    for (cases) |case| {
        for (case.setup) |args| try git.exec(io, args);
        var repo = try Repository.open(gpa, io, git.dir, .{ .discover = false });
        defer repo.deinit(io);
        _ = try submodule.init(gpa, io, &repo, .{});
        const ours = try git.line(io, &.{ "config", "submodule.a.url" });
        defer gpa.free(ours);
        try git.exec(io, &.{ "config", "--remove-section", "submodule.a" });
        try git.exec(io, &.{ "submodule", "init", "-q" });
        const theirs = try git.line(io, &.{ "config", "submodule.a.url" });
        defer gpa.free(theirs);
        try testing.expectEqualStrings(theirs, ours);
        try git.exec(io, &.{ "config", "--remove-section", "submodule.a" });
    }
}

test "git 2.56, sync sets the url of the submodule's remote whose url is the .gitmodules one after url.<base>.insteadOf, as git submodule sync does" {
    const gpa = testing.allocator;
    const io = testing.io;
    var f = try Fixture.init(gpa, io);
    defer f.deinit();
    var ours = try Clone.of(gpa, io, &f, true);
    defer ours.deinit(io);
    var theirs = try Clone.of(gpa, io, &f, true);
    defer theirs.deinit(io);

    // `.gitmodules` names `alias:lib`, which the submodule rewrites to the
    // url its remote `mine` has; its `origin` is the one a branch would
    // pick. git 2.55 compared the url unrewritten and took `origin`.
    for ([_]*testgit.Repo{ &ours.git, &theirs.git }) |g| {
        try g.exec(io, &.{ "config", "-f", ".gitmodules", "submodule.vendor/lib.url", "alias:lib" });
        try g.exec(io, &.{ "-C", "vendor/lib", "config", "url.file:///nowhere/.insteadOf", "alias:" });
        try g.exec(io, &.{ "-C", "vendor/lib", "remote", "add", "mine", "file:///nowhere/lib" });
    }
    var repo = try ours.open(gpa, io);
    defer repo.deinit(io);
    _ = try submodule.sync(gpa, io, &repo, .{});
    try theirs.git.exec(io, &.{ "submodule", "sync", "-q" });

    try expectSameFile(gpa, io, ours.git.dir, theirs.git.dir, ".git/config");
    try expectSameFile(gpa, io, ours.git.dir, theirs.git.dir, ".git/modules/vendor/lib/config");
    const set = try theirs.git.line(io, &.{ "-C", "vendor/lib", "config", "remote.mine.url" });
    defer gpa.free(set);
    try testing.expectEqualStrings("alias:lib", set);
}

test "sync rewrites both urls as git submodule sync --recursive does" {
    const gpa = testing.allocator;
    const io = testing.io;
    var f = try Fixture.init(gpa, io);
    defer f.deinit();
    var ours = try Clone.of(gpa, io, &f, true);
    defer ours.deinit(io);
    var theirs = try Clone.of(gpa, io, &f, true);
    defer theirs.deinit(io);

    // The superproject's .gitmodules points somewhere else now, and the
    // submodule's own does too.
    for ([_]*testgit.Repo{ &ours.git, &theirs.git }) |g| {
        try g.exec(io, &.{ "config", "-f", ".gitmodules", "submodule.vendor/lib.url", "../elsewhere/lib" });
        try g.exec(io, &.{ "config", "-f", "vendor/lib/.gitmodules", "submodule.deep/inner.url", "../../moved/inner" });
    }
    var repo = try ours.open(gpa, io);
    defer repo.deinit(io);
    const outcome = try submodule.sync(gpa, io, &repo, .{ .recursive = true });
    try expect.equal(@as(u32, 2), outcome.synced);
    try expect.equal(@as(u32, 2), outcome.remotes);
    try theirs.git.exec(io, &.{ "submodule", "sync", "-q", "--recursive" });

    try expectSameFile(gpa, io, ours.git.dir, theirs.git.dir, ".git/config");
    try expectSameFile(gpa, io, ours.git.dir, theirs.git.dir, ".git/modules/vendor/lib/config");
    try expectSameFile(gpa, io, ours.git.dir, theirs.git.dir, ".git/modules/vendor/lib/modules/deep/inner/config");
}

test "deinit leaves what git submodule deinit leaves, and refuses local changes without force" {
    const gpa = testing.allocator;
    const io = testing.io;
    var f = try Fixture.init(gpa, io);
    defer f.deinit();
    var ours = try Clone.of(gpa, io, &f, true);
    defer ours.deinit(io);
    var theirs = try Clone.of(gpa, io, &f, true);
    defer theirs.deinit(io);
    var repo = try ours.open(gpa, io);
    defer repo.deinit(io);

    // An untracked file is a local change to git, and to this.
    try ours.git.writeFile(io, "vendor/lib/u.txt", "u\n");
    try theirs.git.writeFile(io, "vendor/lib/u.txt", "u\n");
    var refusal: submodule.Refusal = .{};
    try expect.failure(error.LocalModifications, submodule.deinit(gpa, io, &repo, .{ .refusal = &refusal, .programs = null }));
    try testing.expectEqualStrings("vendor/lib", refusal.path());
    theirs.git.report_failures = false;
    try expect.failure(error.GitFailed, theirs.git.exec(io, &.{ "submodule", "deinit", "-q", "--all" }));
    theirs.git.report_failures = true;

    const outcome = try submodule.deinit(gpa, io, &repo, .{ .force = true, .programs = null });
    try expect.equal(@as(u32, 1), outcome.cleared);
    try expect.equal(@as(u32, 1), outcome.unregistered);
    try theirs.git.exec(io, &.{ "submodule", "deinit", "-q", "-f", "--all" });

    try expectSameFile(gpa, io, ours.git.dir, theirs.git.dir, ".git/config");
    try expectSameFile(gpa, io, ours.git.dir, theirs.git.dir, ".git/modules/vendor/lib/config");
    var empty = try ours.git.dir.openDir(io, "vendor/lib", .{ .iterate = true });
    defer empty.close(io);
    var it = empty.iterate();
    try testing.expect(try it.next(io) == null);
    try expectSubmoduleStatusAgrees(gpa, io, &ours.git, &repo);
    const status_ours = try ours.git.run(io, &.{ "status", "--porcelain=v2" });
    defer gpa.free(status_ours);
    const status_theirs = try theirs.git.run(io, &.{ "status", "--porcelain=v2" });
    defer gpa.free(status_theirs);
    try testing.expectEqualStrings(status_theirs, status_ours);
    try fsck(io, &ours.git);
}

/// `deinit` refuses `vendor/lib` in both clones, and changes nothing.
fn expectDeinitRefused(io: Io, repo: *Repository, theirs: *Clone) !void {
    var refusal: submodule.Refusal = .{};
    try expect.failure(error.LocalModifications, submodule.deinit(testing.allocator, io, repo, .{ .refusal = &refusal, .programs = null }));
    try testing.expectEqualStrings("vendor/lib", refusal.path());
    theirs.git.report_failures = false;
    defer theirs.git.report_failures = true;
    try expect.failure(error.GitFailed, theirs.git.exec(io, &.{ "submodule", "deinit", "-q", "--all" }));
}

fn expectContent(gpa: Allocator, io: Io, dir: Io.Dir, path: []const u8, bytes: []const u8) !void {
    const found = try readAt(gpa, io, dir, path);
    defer gpa.free(found);
    try testing.expectEqualStrings(bytes, found);
}

test "deinit refuses a submodule's directory that holds files and no repository, as git submodule deinit does" {
    const gpa = testing.allocator;
    const io = testing.io;
    var f = try Fixture.init(gpa, io);
    defer f.deinit();
    var ours = try Clone.of(gpa, io, &f, false);
    defer ours.deinit(io);
    var theirs = try Clone.of(gpa, io, &f, false);
    defer theirs.deinit(io);
    var repo = try ours.open(gpa, io);
    defer repo.deinit(io);
    for ([_]*testgit.Repo{ &ours.git, &theirs.git }) |g| {
        try g.exec(io, &.{ "submodule", "init", "-q" });
        try g.writeFile(io, "vendor/lib/notes", "mine\n");
    }
    try reopen(gpa, io, &repo, ours.git.dir);
    try expectDeinitRefused(io, &repo, &theirs);
    try expectContent(gpa, io, ours.git.dir, "vendor/lib/notes", "mine\n");

    // A `.git` file that names nothing is no repository either.
    for ([_]*testgit.Repo{ &ours.git, &theirs.git }) |g| try g.writeFile(io, "vendor/lib/.git", "gitdir: ../../.git/modules/gone\n");
    try expectDeinitRefused(io, &repo, &theirs);
    try expectContent(gpa, io, ours.git.dir, "vendor/lib/notes", "mine\n");
    try expectSameFile(gpa, io, ours.git.dir, theirs.git.dir, ".git/config");

    const outcome = try submodule.deinit(gpa, io, &repo, .{ .force = true, .programs = null });
    try expect.equal(@as(u32, 1), outcome.cleared);
    try theirs.git.exec(io, &.{ "submodule", "deinit", "-q", "-f", "--all" });
    try expectSameFile(gpa, io, ours.git.dir, theirs.git.dir, ".git/config");
    try expect.failure(error.FileNotFound, ours.git.dir.statFile(io, "vendor/lib/notes", .{}));
}

test "deinit refuses a submodule whose own submodule has changes, whatever its settings ignore" {
    const gpa = testing.allocator;
    const io = testing.io;
    var f = try Fixture.init(gpa, io);
    defer f.deinit();
    var ours = try Clone.of(gpa, io, &f, true);
    defer ours.deinit(io);
    var theirs = try Clone.of(gpa, io, &f, true);
    defer theirs.deinit(io);
    var repo = try ours.open(gpa, io);
    defer repo.deinit(io);
    for ([_]*testgit.Repo{ &ours.git, &theirs.git }) |g| try g.writeFile(io, "vendor/lib/deep/inner/i.txt", "edited\n");
    for ([_][]const u8{ "untracked", "dirty", "all" }) |when| {
        for ([_]*testgit.Repo{ &ours.git, &theirs.git }) |g| {
            try g.exec(io, &.{ "-C", "vendor/lib", "config", "submodule.deep/inner.ignore", when });
        }
        try expectDeinitRefused(io, &repo, &theirs);
        try expectContent(gpa, io, ours.git.dir, "vendor/lib/deep/inner/i.txt", "edited\n");
    }
}

// git's check does not see these, and its deinit removes them.
test "deinit refuses a submodule whose own unpopulated submodule holds files" {
    const gpa = testing.allocator;
    const io = testing.io;
    var f = try Fixture.init(gpa, io);
    defer f.deinit();
    var ours = try Clone.of(gpa, io, &f, false);
    defer ours.deinit(io);
    try ours.git.exec(io, &.{ "submodule", "update", "-q", "--init" });
    try ours.git.writeFile(io, "vendor/lib/deep/inner/notes", "mine\n");
    var repo = try ours.open(gpa, io);
    defer repo.deinit(io);
    try expect.failure(error.LocalModifications, submodule.deinit(gpa, io, &repo, .{ .programs = null }));
    try expectContent(gpa, io, ours.git.dir, "vendor/lib/deep/inner/notes", "mine\n");
}

test "deinit of a submodule with its .git directory in place finds the changes in the submodule inside it" {
    const gpa = testing.allocator;
    const io = testing.io;
    var f = try Fixture.init(gpa, io);
    defer f.deinit();
    var ours = try Clone.of(gpa, io, &f, false);
    defer ours.deinit(io);
    var theirs = try Clone.of(gpa, io, &f, false);
    defer theirs.deinit(io);
    const lib_url = try absolute(gpa, io, f.lib.dir);
    defer gpa.free(lib_url);
    const recorded = try ours.git.line(io, &.{ "rev-parse", "HEAD:vendor/lib" });
    defer gpa.free(recorded);
    for ([_]*testgit.Repo{ &ours.git, &theirs.git }) |g| {
        try g.dir.deleteDir(io, "vendor/lib");
        try g.exec(io, &.{ "clone", "-q", lib_url, "vendor/lib" });
        try g.exec(io, &.{ "-C", "vendor/lib", "checkout", "-q", "--detach", recorded });
        try g.exec(io, &.{ "-C", "vendor/lib", "submodule", "update", "-q", "--init" });
        try g.exec(io, &.{ "submodule", "init", "-q" });
        try g.writeFile(io, "vendor/lib/deep/inner/i.txt", "edited\n");
    }
    var repo = try ours.open(gpa, io);
    defer repo.deinit(io);
    try expectDeinitRefused(io, &repo, &theirs);
    // Refused, nothing has moved: the change is there, in a repository git
    // still opens.
    try expectContent(gpa, io, ours.git.dir, "vendor/lib/deep/inner/i.txt", "edited\n");
    const inner_status = try ours.git.line(io, &.{ "-C", "vendor/lib/deep/inner", "status", "--porcelain" });
    defer gpa.free(inner_status);
    try testing.expectEqualStrings(" M i.txt", inner_status);
    try expect.equal(Io.File.Kind.directory, (try ours.git.dir.statFile(io, "vendor/lib/.git", .{})).kind);

    for ([_]*testgit.Repo{ &ours.git, &theirs.git }) |g| try g.exec(io, &.{ "-C", "vendor/lib/deep/inner", "checkout", "-q", "--", "i.txt" });
    const outcome = try submodule.deinit(gpa, io, &repo, .{ .programs = null });
    try expect.equal(@as(u32, 1), outcome.absorbed);
    try expect.equal(@as(u32, 1), outcome.cleared);
    try theirs.git.exec(io, &.{ "submodule", "deinit", "-q", "--all" });
    try expectSameFile(gpa, io, ours.git.dir, theirs.git.dir, ".git/config");
    try expectSameFile(gpa, io, ours.git.dir, theirs.git.dir, ".git/modules/vendor/lib/config");
    try expectSameFile(gpa, io, ours.git.dir, theirs.git.dir, ".git/modules/vendor/lib/modules/deep/inner/config");
}

test "absorbgitdirs moves nested .git directories where git moves them" {
    const gpa = testing.allocator;
    const io = testing.io;
    var f = try Fixture.init(gpa, io);
    defer f.deinit();
    var ours = try Clone.of(gpa, io, &f, false);
    defer ours.deinit(io);
    var theirs = try Clone.of(gpa, io, &f, false);
    defer theirs.deinit(io);

    // The layout from before absorbing existed: each submodule a clone
    // made in place, its `.git` a directory in its working tree.
    const lib_url = try absolute(gpa, io, f.lib.dir);
    defer gpa.free(lib_url);
    const inner_url = try absolute(gpa, io, f.inner.dir);
    defer gpa.free(inner_url);
    const recorded = try ours.git.line(io, &.{ "rev-parse", "HEAD:vendor/lib" });
    defer gpa.free(recorded);
    for ([_]*testgit.Repo{ &ours.git, &theirs.git }) |g| {
        try g.dir.deleteDir(io, "vendor/lib");
        try g.exec(io, &.{ "clone", "-q", lib_url, "vendor/lib" });
        var lib = g.*;
        lib.dir = try g.dir.openDir(io, "vendor/lib", .{});
        defer lib.dir.close(io);
        try lib.exec(io, &.{ "checkout", "-q", "--detach", recorded });
        try lib.dir.deleteDir(io, "deep/inner");
        try lib.exec(io, &.{ "clone", "-q", inner_url, "deep/inner" });
        try g.exec(io, &.{ "submodule", "init", "-q" });
    }

    var repo = try ours.open(gpa, io);
    defer repo.deinit(io);
    const outcome = try submodule.absorbGitDirs(gpa, io, &repo, .{});
    try expect.equal(@as(u32, 2), outcome.moved);
    try theirs.git.exec(io, &.{ "submodule", "absorbgitdirs" });

    try expectSameFile(gpa, io, ours.git.dir, theirs.git.dir, "vendor/lib/.git");
    try expectSameFile(gpa, io, ours.git.dir, theirs.git.dir, "vendor/lib/deep/inner/.git");
    try expectSameFile(gpa, io, ours.git.dir, theirs.git.dir, ".git/modules/vendor/lib/config");
    try expectSameFile(gpa, io, ours.git.dir, theirs.git.dir, ".git/modules/vendor/lib/modules/deep/inner/config");
    try expectSubmoduleStatusAgrees(gpa, io, &ours.git, &repo);
    try expectPorcelainV2Agrees(gpa, io, &ours.git, .{ .programs = null });

    // Absorbing twice moves nothing.
    const again = try submodule.absorbGitDirs(gpa, io, &repo, .{});
    try expect.equal(@as(u32, 0), again.moved + again.reconnected);
}

//=========================================================================
// update
//=========================================================================

test "update brings a deinitialised submodule back without a fetch, as git does" {
    const gpa = testing.allocator;
    const io = testing.io;
    var f = try Fixture.init(gpa, io);
    defer f.deinit();
    var ours = try Clone.of(gpa, io, &f, true);
    defer ours.deinit(io);
    var theirs = try Clone.of(gpa, io, &f, true);
    defer theirs.deinit(io);
    for ([_]*testgit.Repo{ &ours.git, &theirs.git }) |g| {
        try g.exec(io, &.{ "submodule", "deinit", "-q", "--all" });
    }

    var repo = try ours.open(gpa, io);
    defer repo.deinit(io);

    const outcome = try submodule.update(gpa, io, &repo, .{ .hooks = null, .init = true, .recursive = true, .who = who, .programs = null });
    // Both levels come back from `modules/`, the nested one from inside
    // its parent's repository.
    try expect.equal(@as(u32, 2), outcome.reconnected);
    try expect.equal(@as(u32, 2), outcome.updated);
    try theirs.git.exec(io, &.{ "submodule", "update", "-q", "--init", "--recursive" });

    try expectSameFile(gpa, io, ours.git.dir, theirs.git.dir, ".git/config");
    try expectSameFile(gpa, io, ours.git.dir, theirs.git.dir, "vendor/lib/.git");
    try expectSameFile(gpa, io, ours.git.dir, theirs.git.dir, ".git/modules/vendor/lib/config");
    try expectSameFile(gpa, io, ours.git.dir, theirs.git.dir, ".git/modules/vendor/lib/HEAD");
    try expectSubmoduleStatusAgrees(gpa, io, &ours.git, &repo);
    try expectPorcelainV2Agrees(gpa, io, &ours.git, .{ .programs = null });
    const status_theirs = try theirs.git.run(io, &.{ "status", "--porcelain=v2" });
    defer gpa.free(status_theirs);
    const status_ours = try ours.git.run(io, &.{ "status", "--porcelain=v2" });
    defer gpa.free(status_ours);
    try testing.expectEqualStrings(status_theirs, status_ours);
    var lib = ours.git;
    lib.dir = try ours.git.dir.openDir(io, "vendor/lib", .{});
    defer lib.dir.close(io);
    try fsck(io, &lib);
    const lib_status = try lib.run(io, &.{ "status", "--porcelain" });
    defer gpa.free(lib_status);
    try testing.expectEqualStrings("", lib_status);
    const reflog = try lib.run(io, &.{ "reflog", "-1", "--format=%gs" });
    defer gpa.free(reflog);
    try testing.expect(std.mem.startsWith(u8, reflog, "checkout: moving from "));
}

test "update checks out the recorded commit, and refuses what it will not do by name" {
    const gpa = testing.allocator;
    const io = testing.io;
    var f = try Fixture.init(gpa, io);
    defer f.deinit();
    var c = try Clone.of(gpa, io, &f, true);
    defer c.deinit(io);
    var repo = try c.open(gpa, io);
    defer repo.deinit(io);
    var lib = c.git;
    lib.dir = try c.git.dir.openDir(io, "vendor/lib", .{});
    defer lib.dir.close(io);

    // HEAD moved on: update puts it back, detached at the recorded commit.
    try lib.exec(io, &.{ "checkout", "-q", "-b", "moved" });
    try lib.writeFile(io, "l.txt", "moved on\n");
    try lib.exec(io, &.{ "commit", "-q", "-am", "moved on" });
    const recorded = try c.git.line(io, &.{ "rev-parse", "HEAD:vendor/lib" });
    defer gpa.free(recorded);
    const outcome = try submodule.update(gpa, io, &repo, .{ .hooks = null, .who = who, .programs = null });
    try expect.equal(@as(u32, 1), outcome.updated);
    const head = try lib.line(io, &.{ "rev-parse", "HEAD" });
    defer gpa.free(head);
    try testing.expectEqualStrings(recorded, head);
    const l = try readAt(gpa, io, lib.dir, "l.txt");
    defer gpa.free(l);
    try testing.expectEqualStrings("lib\n", l);
    try expectPorcelainV2Agrees(gpa, io, &c.git, .{ .programs = null });
    try expect.equal(@as(u32, 1), (try submodule.update(gpa, io, &repo, .{ .hooks = null, .programs = null })).unchanged);

    // A local change in the way is refused without force, and gone with it.
    try lib.exec(io, &.{ "checkout", "-q", "moved" });
    try lib.writeFile(io, "l.txt", "local\n");
    var refusal: submodule.Refusal = .{};
    try expect.failure(error.LocalModifications, submodule.update(gpa, io, &repo, .{ .hooks = null, .refusal = &refusal, .programs = null }));
    try testing.expectEqualStrings("vendor/lib", refusal.path());
    _ = try submodule.update(gpa, io, &repo, .{ .hooks = null, .force = true, .programs = null });
    const lib_status = try lib.run(io, &.{ "status", "--porcelain" });
    defer gpa.free(lib_status);
    try testing.expectEqualStrings("", lib_status);

    // merge and rebase are named, not run, without their options.
    try c.git.setConfig(io, "submodule.vendor/lib.update", "rebase");
    try reopen(gpa, io, &repo, c.git.dir);
    try lib.exec(io, &.{ "checkout", "-q", "moved" });
    try expect.failure(error.UnsupportedUpdate, submodule.update(gpa, io, &repo, .{ .hooks = null, .refusal = &refusal, .programs = null }));
    try testing.expectEqualStrings("rebase", refusal.setting());
    // none skips it.
    try c.git.setConfig(io, "submodule.vendor/lib.update", "none");
    try reopen(gpa, io, &repo, c.git.dir);
    try expect.equal(@as(u32, 1), (try submodule.update(gpa, io, &repo, .{ .hooks = null, .programs = null })).skipped);

    // A commit the submodule does not have needs a fetch.
    try c.git.exec(io, &.{ "config", "--unset", "submodule.vendor/lib.update" });
    try reopen(gpa, io, &repo, c.git.dir);
    try c.git.exec(io, &.{ "update-index", "--cacheinfo", "160000," ++ @as([40]u8, @splat('1')) ++ ",vendor/lib" });
    try expect.failure(error.CommitMissing, submodule.update(gpa, io, &repo, .{ .hooks = null, .refusal = &refusal, .programs = null }));
    try testing.expectEqualStrings(&@as([40]u8, @splat('1')), refusal.setting());
}

test "update and a status run a submodule's own filters, required and not, as git does" {
    const gpa = testing.allocator;
    const io = testing.io;
    var f = try Fixture.init(gpa, io);
    defer f.deinit();
    // The blob is what the filter stores.
    try f.lib.writeFile(io, ".gitattributes", "*.up filter=up\n");
    try f.lib.writeFile(io, "a.up", "HELLO\n");
    try f.lib.exec(io, &.{ "add", "-A" });
    try f.lib.exec(io, &.{ "commit", "-q", "-m", "filtered" });
    try f.super.exec(io, &.{ "submodule", "update", "-q", "--remote", "vendor/lib" });
    try f.super.exec(io, &.{ "commit", "-q", "-am", "lib filtered" });
    var ours = try Clone.of(gpa, io, &f, true);
    defer ours.deinit(io);
    var theirs = try Clone.of(gpa, io, &f, true);
    defer theirs.deinit(io);

    const clean = try testgit.fixtureCommand(gpa, suite.path(.process_fixture), "upper");
    defer gpa.free(clean);
    const smudge = try testgit.fixtureCommand(gpa, suite.path(.process_fixture), "lower");
    defer gpa.free(smudge);
    for ([_][]const u8{ "true", "false" }) |required| {
        for ([_]*testgit.Repo{ &ours.git, &theirs.git }) |g| {
            try g.exec(io, &.{ "-C", "vendor/lib", "config", "filter.up.clean", clean });
            try g.exec(io, &.{ "-C", "vendor/lib", "config", "filter.up.smudge", smudge });
            try g.exec(io, &.{ "-C", "vendor/lib", "config", "filter.up.required", required });
            try g.exec(io, &.{ "checkout", "-q", "HEAD~1" });
            try g.exec(io, &.{ "submodule", "update", "-q" });
            try g.exec(io, &.{ "checkout", "-q", "-" });
        }
        var repo = try ours.open(gpa, io);
        defer repo.deinit(io);
        const programs: program.Programs = .{ .environ = ours.git.environMap() };
        const outcome = try submodule.update(gpa, io, &repo, .{ .hooks = null, .who = who, .programs = programs });
        try expect.equal(@as(u32, 1), outcome.updated);
        try theirs.git.exec(io, &.{ "submodule", "update", "-q" });
        try expectSameFile(gpa, io, ours.git.dir, theirs.git.dir, "vendor/lib/a.up");
        try expectContent(gpa, io, ours.git.dir, "vendor/lib/a.up", "hello\n");

        // Written again as it was, so that only its content can say it is
        // unchanged.
        try ours.git.writeFile(io, "vendor/lib/a.up", "hello\n");
        try expectPorcelainV2Agrees(gpa, io, &ours.git, .{ .programs = programs });
    }
}

test "update with no filters writes a submodule's files as they are stored, and refuses one under a required filter" {
    const gpa = testing.allocator;
    const io = testing.io;
    var f = try Fixture.init(gpa, io);
    defer f.deinit();
    try f.lib.writeFile(io, ".gitattributes", "*.up filter=up\n");
    try f.lib.writeFile(io, "a.up", "HELLO\n");
    try f.lib.exec(io, &.{ "add", "-A" });
    try f.lib.exec(io, &.{ "commit", "-q", "-m", "filtered" });
    try f.super.exec(io, &.{ "submodule", "update", "-q", "--remote", "vendor/lib" });
    try f.super.exec(io, &.{ "commit", "-q", "-am", "lib filtered" });
    const smudge = try testgit.fixtureCommand(gpa, suite.path(.process_fixture), "lower");
    defer gpa.free(smudge);
    for ([_][]const u8{ "true", "false" }) |required| {
        var ours = try Clone.of(gpa, io, &f, true);
        defer ours.deinit(io);
        const g = &ours.git;
        // The filter comes once git has left the filtered file behind: a file
        // as old as its index is cleaned to be compared, and there is no
        // `clean`.
        try g.exec(io, &.{ "checkout", "-q", "HEAD~1" });
        try g.exec(io, &.{ "submodule", "update", "-q" });
        try g.exec(io, &.{ "checkout", "-q", "-" });
        try g.exec(io, &.{ "-C", "vendor/lib", "config", "filter.up.smudge", smudge });
        try g.exec(io, &.{ "-C", "vendor/lib", "config", "filter.up.required", required });
        var repo = try ours.open(gpa, io);
        defer repo.deinit(io);
        const programs: program.Programs = .{ .environ = g.environMap() };
        const updated = submodule.update(gpa, io, &repo, .{ .who = who, .programs = programs, .filters = .none, .hooks = null });
        if (std.mem.eql(u8, required, "true")) {
            try expect.failure(error.UnsupportedAttribute, updated);
            continue;
        }
        try expect.equal(@as(u32, 1), (try updated).updated);
        try expectContent(gpa, io, g.dir, "vendor/lib/a.up", "HELLO\n");
    }
}

test "a submodule is read with the person's excludes and filters" {
    const gpa = testing.allocator;
    const io = testing.io;
    var f = try Fixture.init(gpa, io);
    defer f.deinit();
    // The blob is what the filter stores.
    try f.lib.writeFile(io, ".gitattributes", "*.up filter=up\n");
    try f.lib.writeFile(io, "a.up", "HELLO\n");
    try f.lib.exec(io, &.{ "add", "-A" });
    try f.lib.exec(io, &.{ "commit", "-q", "-m", "filtered" });
    try f.super.exec(io, &.{ "submodule", "update", "-q", "--remote", "vendor/lib" });
    try f.super.exec(io, &.{ "commit", "-q", "-am", "lib filtered" });

    // Both are in the person's own file alone. The harness's settings have
    // a `core.excludesFile`, which would win over it.
    f.super.defaults = &.{};
    const clean = try testgit.fixtureCommand(gpa, suite.path(.process_fixture), "upper");
    defer gpa.free(clean);
    try f.super.exec(io, &.{ "config", "--global", "filter.up.clean", clean });
    try f.super.exec(io, &.{ "config", "--global", "core.excludesFile", "~/ignored" });
    const home = f.super.home.?.dir;
    try home.writeFile(io, .{ .sub_path = "ignored", .data = "*.skip\n" });
    try f.super.writeFile(io, "vendor/lib/a.up", "hello\n");
    try f.super.writeFile(io, "vendor/lib/x.skip", "x\n");
    try f.super.writeFile(io, "vendor/lib/deep/inner/y.skip", "y\n");

    const home_path = try absolute(gpa, io, home);
    defer gpa.free(home_path);
    var repo = try Repository.open(gpa, io, f.super.dir, .{
        .discover = false,
        .user_config = .{ .global = .{ .dir = .of(home), .sub_path = ".gitconfig" }, .home = home_path },
    });
    defer repo.deinit(io);
    const programs: program.Programs = .{ .environ = f.super.environMap() };
    // Opened with nothing of the person's, the submodule has both changes.
    // Read before git's status, which may write the index.
    const without = try relicPorcelainV2(gpa, io, &repo, .{ .programs = programs, .open = .{} });
    defer gpa.free(without);
    try testing.expectEqualStrings(".M S.MU vendor/lib\n", without);
    const ours = try relicPorcelainV2(gpa, io, &repo, .{ .programs = programs });
    defer gpa.free(ours);
    const theirs = try gitPorcelainV2(gpa, io, &f.super);
    defer gpa.free(theirs);
    try testing.expectEqualStrings("", theirs);
    try testing.expectEqualStrings(theirs, ours);
}

test "a !command update runs only with the permission to run programs" {
    const gpa = testing.allocator;
    const io = testing.io;
    var f = try Fixture.init(gpa, io);
    defer f.deinit();
    var c = try Clone.of(gpa, io, &f, true);
    defer c.deinit(io);
    var repo = try c.open(gpa, io);
    defer repo.deinit(io);
    var lib = c.git;
    lib.dir = try c.git.dir.openDir(io, "vendor/lib", .{});
    defer lib.dir.close(io);
    try lib.exec(io, &.{ "commit", "-q", "--allow-empty", "-m", "moved on" });

    const command = try testgit.fixtureCommand(gpa, suite.path(.process_fixture), "touch ran-");
    defer gpa.free(command);
    const update = try gpa.print("!{s}", .{command});
    defer gpa.free(update);
    try c.git.setConfig(io, "submodule.vendor/lib.update", update);
    try reopen(gpa, io, &repo, c.git.dir);
    // Without the permission, a named refusal carrying the setting.
    var refusal: submodule.Refusal = .{};
    try expect.failure(error.UpdateCommandRefused, submodule.update(gpa, io, &repo, .{ .hooks = null, .refusal = &refusal, .programs = null }));
    try testing.expectEqualStrings("submodule.vendor/lib.update", refusal.setting());

    // With it, the command runs in the submodule with the commit as its
    // argument, as git runs it: the fixture creates `ran-` and `<commit>`.
    var environ = try testgit.programEnviron(gpa);
    defer environ.deinit();
    _ = try submodule.update(gpa, io, &repo, .{ .hooks = null, .programs = .{ .environ = &environ } });
    const recorded = try c.git.line(io, &.{ "rev-parse", "HEAD:vendor/lib" });
    defer gpa.free(recorded);
    try lib.dir.access(io, recorded, .{});
    try lib.dir.access(io, "ran-", .{});
}

test "git 2.56, update --merge and --rebase merge the recorded commit into the submodule's branch and rebase it there, and stop where git stops" {
    const gpa = testing.allocator;
    const io = testing.io;
    const Case = struct {
        strategy: gitmodules_mod.Update,
        flag: []const u8,
        /// The local commit and the recorded one change the same line.
        conflict: bool = false,
        refused: ?anyerror = null,
    };
    const cases = [_]Case{
        .{ .strategy = .merge, .flag = "--merge" },
        .{ .strategy = .rebase, .flag = "--rebase" },
        .{ .strategy = .merge, .flag = "--merge", .conflict = true, .refused = error.MergeStopped },
        .{ .strategy = .rebase, .flag = "--rebase", .conflict = true, .refused = error.RebaseStopped },
    };
    for (cases) |case| {
        var f = try Fixture.init(gpa, io);
        defer f.deinit();
        var env = try testgit.datedEnv(gpa, who.when_secs);
        defer env.deinit();
        var twins: [2]Clone = undefined;
        twins[0] = try Clone.of(gpa, io, &f, true);
        defer twins[0].deinit(io);
        twins[1] = try Clone.of(gpa, io, &f, true);
        defer twins[1].deinit(io);

        // Upstream, lib moves on and the superproject records it.
        try f.lib.writeFile(io, if (case.conflict) "l.txt" else "u.txt", "upstream\n");
        try f.lib.exec(io, &.{ "add", "-A" });
        try f.lib.exec(io, &.{ "commit", "-q", "-m", "upstream" });
        var super_lib = f.super;
        super_lib.dir = try f.super.dir.openDir(io, "vendor/lib", .{});
        defer super_lib.dir.close(io);
        try super_lib.exec(io, &.{ "pull", "-q", "--no-rebase", "origin" });
        try f.super.exec(io, &.{ "commit", "-q", "-am", "record lib" });

        // Each twin: a local commit on a branch in the submodule, then the
        // superproject's new record pulled with the submodule left be.
        for (&twins) |*c| {
            c.git.environ = &env;
            var lib = c.git;
            lib.dir = try c.git.dir.openDir(io, "vendor/lib", .{});
            defer lib.dir.close(io);
            try lib.exec(io, &.{ "checkout", "-q", "-b", "work" });
            try lib.writeFile(io, "l.txt", "local\n");
            try lib.exec(io, &.{ "commit", "-q", "-am", "local" });
            try lib.exec(io, &.{ "fetch", "-q", "origin" });
            try c.git.exec(io, &.{ "pull", "-q", "--no-rebase", "--no-recurse-submodules", "origin" });
        }

        twins[1].git.report_failures = false;
        const by_git = twins[1].git.run(io, &.{ "submodule", "update", "-q", case.flag });
        var repo = try twins[0].open(gpa, io);
        defer repo.deinit(io);
        var refusal: submodule.Refusal = .{};
        const updated = submodule.update(gpa, io, &repo, .{
            .hooks = null,
            .strategy = case.strategy,
            .who = who,
            .merge = .{ .who = who, .grants = .none },
            .rebasing = .{ .who = who, .grants = .none },
            .refusal = &refusal,
            .programs = null,
        });
        if (case.refused) |err| {
            try expect.failure(error.GitFailed, by_git);
            try expect.failure(err, updated);
            try testing.expectEqualStrings("vendor/lib", refusal.path());
        } else {
            gpa.free(try by_git);
            try expect.equal(@as(u32, 1), (try updated).updated);
        }
        // The same commits, the same branch, the same state left behind.
        var outs: [2][3][]u8 = undefined;
        for (&twins, &outs) |*c, *out| {
            var lib = c.git;
            lib.dir = try c.git.dir.openDir(io, "vendor/lib", .{});
            defer lib.dir.close(io);
            lib.report_failures = false;
            out[0] = try lib.run(io, &.{ "log", "--format=%H %P %s", "-3", "HEAD" });
            out[1] = lib.run(io, &.{ "symbolic-ref", "-q", "HEAD" }) catch try gpa.dupe(u8, "(detached)");
            out[2] = try lib.run(io, &.{ "status", "--porcelain=v2" });
        }
        defer for (outs) |out| for (out) |o| gpa.free(o);
        for (outs[0], outs[1]) |ours, theirs| try testing.expectEqualStrings(theirs, ours);
    }
}

/// `path` with `bytes`, committed in `lib` upstream, and recorded by the
/// superproject.
fn recordUpstream(f: *Fixture, io: Io, path: []const u8, bytes: []const u8) !void {
    try f.lib.writeFile(io, path, bytes);
    try f.lib.exec(io, &.{ "add", "-A" });
    try f.lib.exec(io, &.{ "commit", "-q", "-m", "upstream" });
    var super_lib = f.super;
    super_lib.dir = try f.super.dir.openDir(io, "vendor/lib", .{});
    defer super_lib.dir.close(io);
    try super_lib.exec(io, &.{ "pull", "-q", "--no-rebase", "origin" });
    try f.super.exec(io, &.{ "commit", "-q", "-am", "record lib" });
}

/// The hooks `names` in the repository of the clone's submodule `lib`, each
/// logging to `log`.
fn logHooks(c: *Clone, gpa: Allocator, io: Io, log: []const u8, names: []const []const u8) !void {
    const data = try gpa.print("{s}\n", .{log});
    defer gpa.free(data);
    for (names) |name| try libHook(c, gpa, io, name, "log_run", data);
}

/// The hook `name` in the repository of the clone's submodule `lib`.
fn libHook(c: *Clone, gpa: Allocator, io: Io, name: []const u8, action: []const u8, data: []const u8) !void {
    var lib = c.git;
    lib.dir = try c.git.dir.openDir(io, "vendor/lib", .{});
    defer lib.dir.close(io);
    const git_dir = try lib.line(io, &.{ "rev-parse", "--absolute-git-dir" });
    defer gpa.free(git_dir);
    var dir = try Io.Dir.cwd().openDir(io, git_dir, .{});
    defer dir.close(io);
    const path = try gpa.print("hooks/{s}", .{name});
    defer gpa.free(path);
    try testgit.fixtureHook(gpa, io, dir, path, action, data);
}

/// Whether a hook that logs to `name` in `dir` ran.
fn hookRan(io: Io, dir: Io.Dir, name: []const u8) !bool {
    dir.access(io, name, .{}) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => |e| return e,
    };
    return true;
}

test "a merge and a rebase inside a submodule run the update's hooks when their grants are left out, their own when given, and none when granted none" {
    const gpa = testing.allocator;
    const io = testing.io;
    const Granted = enum { left_out, none, own };
    for ([_]gitmodules_mod.Update{ .merge, .rebase }) |strategy| for (std.enums.values(Granted)) |granted| {
        errdefer std.debug.print("{t}, {t}\n", .{ strategy, granted });
        var f = try Fixture.init(gpa, io);
        defer f.deinit();
        var env = try testgit.datedEnv(gpa, who.when_secs);
        defer env.deinit();
        var c = try Clone.of(gpa, io, &f, true);
        defer c.deinit(io);
        try recordUpstream(&f, io, "u.txt", "upstream\n");
        {
            var lib = c.git;
            lib.dir = try c.git.dir.openDir(io, "vendor/lib", .{});
            defer lib.dir.close(io);
            try lib.exec(io, &.{ "checkout", "-q", "-b", "work" });
            try lib.writeFile(io, "l.txt", "local\n");
            try lib.exec(io, &.{ "commit", "-q", "-am", "local" });
            try lib.exec(io, &.{ "fetch", "-q", "origin" });
        }
        try c.git.exec(io, &.{ "pull", "-q", "--no-rebase", "--no-recurse-submodules", "origin" });
        const top = try absolute(gpa, io, c.owner.dir);
        defer gpa.free(top);
        const log = try gpa.print("{s}/hook.log", .{top});
        defer gpa.free(log);
        // A merge runs the first, a rebase the second.
        try logHooks(&c, gpa, io, log, &.{ "post-merge", "post-checkout" });

        var repo = try c.open(gpa, io);
        defer repo.deinit(io);
        const programs: program.Programs = .{ .environ = &env };
        // The superproject's: the submodule's hooks are to run.
        var runner = try repo.hookRunner(io, programs, .{ .output = .ignore });
        defer runner.deinit();
        const grants: ?Grants = switch (granted) {
            .left_out => null,
            .none => .none,
            .own => .{ .programs = null, .hooks = &runner, .filters = .none },
        };
        const outcome = try submodule.update(gpa, io, &repo, .{
            .strategy = strategy,
            .who = who,
            .merge = .{ .who = who, .grants = grants },
            .rebasing = .{ .who = who, .grants = grants },
            // The update's own are there but where the grants stand alone.
            .programs = if (granted == .own) null else programs,
            .hooks = if (granted == .own) null else .{ .output = .ignore },
        });
        try expect.equal(@as(u32, 1), outcome.updated);
        try expect.equal(granted != .none, try hookRan(io, c.owner.dir, "hook.log"));
    };
}

test "a hook that refuses a merge or a rebase inside a submodule is named with the submodule, by whichever runner it ran" {
    const gpa = testing.allocator;
    const io = testing.io;
    const Case = struct { strategy: gitmodules_mod.Update, hook: []const u8 };
    for ([_]Case{ .{ .strategy = .merge, .hook = "pre-merge-commit" }, .{ .strategy = .rebase, .hook = "pre-rebase" } }) |case| for ([_]bool{ false, true }) |own| {
        errdefer std.debug.print("{s}, own {}\n", .{ case.hook, own });
        var f = try Fixture.init(gpa, io);
        defer f.deinit();
        var env = try testgit.datedEnv(gpa, who.when_secs);
        defer env.deinit();
        var c = try Clone.of(gpa, io, &f, true);
        defer c.deinit(io);
        try recordUpstream(&f, io, "u.txt", "upstream\n");
        {
            var lib = c.git;
            lib.dir = try c.git.dir.openDir(io, "vendor/lib", .{});
            defer lib.dir.close(io);
            try lib.exec(io, &.{ "checkout", "-q", "-b", "work" });
            try lib.writeFile(io, "l.txt", "local\n");
            try lib.exec(io, &.{ "commit", "-q", "-am", "local" });
            try lib.exec(io, &.{ "fetch", "-q", "origin" });
        }
        try c.git.exec(io, &.{ "pull", "-q", "--no-rebase", "--no-recurse-submodules", "origin" });
        try libHook(&c, gpa, io, case.hook, "status", "3\n");

        var repo = try c.open(gpa, io);
        defer repo.deinit(io);
        const programs: program.Programs = .{ .environ = &env };
        var runner = try repo.hookRunner(io, programs, .{ .output = .ignore });
        defer runner.deinit();
        const grants: ?Grants = if (own) .{ .programs = null, .hooks = &runner, .filters = .none } else null;
        var refusal: submodule.Refusal = .{};
        var failure: hooks_mod.Failure = .{};
        try expect.failure(error.HookRejected, submodule.update(gpa, io, &repo, .{
            .strategy = case.strategy,
            .who = who,
            .merge = .{ .who = who, .grants = grants },
            .rebasing = .{ .who = who, .grants = grants },
            .programs = programs,
            .hooks = .{ .output = .ignore },
            .hook_failure = &failure,
            .refusal = &refusal,
        }));
        try testing.expectEqualStrings("vendor/lib", refusal.path());
        try testing.expectEqualStrings(case.hook, refusal.setting());
        try testing.expectEqualStrings(case.hook, failure.event());
        try expect.equal(@as(?u32, 3), failure.status());
        if (own) try testing.expectEqualStrings(case.hook, runner.failure.event());
    };
}

test "an update stops at a submodule whose reference-transaction hook refuses its HEAD, as git does" {
    const gpa = testing.allocator;
    const io = testing.io;
    var built = try testgit.Repo.init(gpa, io, &.{});
    defer built.deinit();
    for ([_][]const u8{ "a", "b" }) |name| {
        const file = try gpa.print("{s}/f", .{name});
        defer gpa.free(file);
        const url = try gpa.print("./{s}", .{name});
        defer gpa.free(url);
        try built.exec(io, &.{ "init", "-q", "-b", "main", name });
        try built.writeFile(io, file, "1\n");
        try built.exec(io, &.{ "-C", name, "add", "-A" });
        try built.exec(io, &.{ "-C", name, "commit", "-q", "-m", "one" });
        try built.exec(io, &.{ "submodule", "add", "-q", url, name });
        try built.writeFile(io, file, "2\n");
        try built.exec(io, &.{ "-C", name, "commit", "-q", "-am", "two" });
        try built.exec(io, &.{ "add", name });
    }
    try built.exec(io, &.{ "submodule", "absorbgitdirs" });
    try built.exec(io, &.{ "commit", "-q", "-m", "both at two" });
    for ([_][]const u8{ "a", "b" }) |name| try built.exec(io, &.{ "-C", name, "checkout", "-q", "--detach", "HEAD~1" });

    var theirs = try testgit.Repo.copyOf(gpa, io, &built);
    defer theirs.deinit();
    var ours = try testgit.Repo.copyOf(gpa, io, &built);
    defer ours.deinit();
    for ([_]*testgit.Repo{ &theirs, &ours }) |g| {
        try testgit.fixtureHook(gpa, io, g.dir, ".git/modules/a/hooks/reference-transaction", "status", "1\n");
        g.defaults = &testgit.settings_with_hooks;
    }
    theirs.report_failures = false;
    try expect.failure(error.GitFailed, theirs.exec(io, &.{ "submodule", "update", "-q" }));

    var repo = try Repository.open(gpa, io, ours.dir, .{ .discover = false });
    defer repo.deinit(io);
    var refusal: submodule.Refusal = .{};
    var failure: hooks_mod.Failure = .{};
    var failed: submodule.Failed = .init(gpa);
    defer failed.deinit();
    try expect.failure(error.HookRejected, submodule.update(gpa, io, &repo, .{
        .who = who,
        .programs = .{ .environ = ours.environMap() },
        .hooks = .{ .output = .ignore },
        .hook_failure = &failure,
        .refusal = &refusal,
        .failed = &failed,
    }));
    try testing.expectEqualStrings("a", refusal.path());
    try testing.expectEqualStrings("reference-transaction", failure.event());
    try expect.equal(@as(?u32, 1), failure.status());
    // Not one the update went on past: `b` is where it was.
    try expect.equal(@as(usize, 0), failed.items.items.len);
    for ([_][]const u8{ "a", "b" }) |name| for ([_][]const []const u8{ &.{ "log", "-1", "--format=%s" }, &.{ "status", "--porcelain" } }) |args| {
        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(gpa);
        try argv.appendSlice(gpa, &.{ "-C", name });
        try argv.appendSlice(gpa, args);
        const wanted = try theirs.run(io, argv.items);
        defer gpa.free(wanted);
        const found = try ours.run(io, argv.items);
        defer gpa.free(found);
        try testing.expectEqualStrings(wanted, found);
    };
}

test "a merge inside a submodule that fails before its index is written names the ignored file it cannot put back, and the submodule" {
    const gpa = testing.allocator;
    const io = testing.io;
    var f = try Fixture.init(gpa, io);
    defer f.deinit();
    var c = try Clone.of(gpa, io, &f, true);
    defer c.deinit(io);
    try recordUpstream(&f, io, "kept", "upstream\n");
    {
        var lib = c.git;
        lib.dir = try c.git.dir.openDir(io, "vendor/lib", .{});
        defer lib.dir.close(io);
        try lib.exec(io, &.{ "checkout", "-q", "-b", "work" });
        try lib.writeFile(io, "l.txt", "local\n");
        try lib.exec(io, &.{ "commit", "-q", "-am", "local" });
        try lib.exec(io, &.{ "fetch", "-q", "origin" });
        try lib.writeFile(io, "kept", "mine\n");
    }
    try c.git.exec(io, &.{ "pull", "-q", "--no-rebase", "--no-recurse-submodules", "origin" });
    try c.git.writeFile(io, ".git/modules/vendor/lib/info/exclude", "kept\n");
    // The one write between the files and the index has a directory in its way.
    try c.git.writeFile(io, ".git/modules/vendor/lib/AUTO_MERGE/in-the-way", "");

    var repo = try c.open(gpa, io);
    defer repo.deinit(io);
    var left: three_way.NotPutBack = .init(gpa);
    defer left.deinit();
    var refusal: submodule.Refusal = .{};
    if (submodule.update(gpa, io, &repo, .{
        .hooks = null,
        .strategy = .merge,
        .who = who,
        .merge = .{ .who = who, .grants = .none, .not_put_back = &left },
        .refusal = &refusal,
        .programs = null,
    })) |_| return error.NothingStoppedIt else |err| {
        errdefer std.debug.print("stopped by {t}\n", .{err});
        try testing.expectEqual(1, left.paths.items.len);
    }
    try testing.expectEqualStrings("kept", left.paths.items[0]);
    try testing.expectEqualStrings("vendor/lib", refusal.path());
}

test "a merge's and a rebase's options inside a submodule have every field of the operation's own but what the update decides" {
    const decided = [_][]const u8{ "onto", "onto_name", "branch", "upstream_name" };
    inline for (.{ .{ merging.Options, submodule.MergeOptions }, .{ rebase_mod.Options, submodule.RebaseOptions } }) |pair| {
        inline for (@typeInfo(pair[0]).@"struct".field_names) |name| {
            const left_out = comptime for (decided) |one| {
                if (std.mem.eql(u8, one, name)) break true;
            } else false;
            try expect.equal(!left_out, @hasField(pair[1], name));
        }
    }
}

test "a pull checks its submodules out with the hooks and the filters its merge was granted, whatever its fetch may run" {
    const gpa = testing.allocator;
    const io = testing.io;
    for ([_]bool{ true, false }) |granted| {
        errdefer std.debug.print("granted: {}\n", .{granted});
        var f = try Fixture.init(gpa, io);
        defer f.deinit();
        var env = try testgit.datedEnv(gpa, who.when_secs);
        defer env.deinit();
        var c = try Clone.of(gpa, io, &f, true);
        defer c.deinit(io);
        try f.lib.writeFile(io, ".gitattributes", "u.txt filter=up\n");
        try recordUpstream(&f, io, "u.txt", "upstream\n");
        {
            var lib = c.git;
            lib.dir = try c.git.dir.openDir(io, "vendor/lib", .{});
            defer lib.dir.close(io);
            try lib.setConfig(io, "filter.up.smudge", "tr a-z A-Z");
            try lib.exec(io, &.{ "fetch", "-q", "origin" });
        }
        try c.git.setConfig(io, "submodule.recurse", "true");
        const top = try absolute(gpa, io, c.owner.dir);
        defer gpa.free(top);
        const log = try gpa.print("{s}/hook.log", .{top});
        defer gpa.free(log);
        try logHooks(&c, gpa, io, log, &.{"post-checkout"});

        var repo = try c.open(gpa, io);
        defer repo.deinit(io);
        const programs: program.Programs = .{ .environ = &env };
        var runner = try repo.hookRunner(io, programs, .{ .output = .ignore });
        defer runner.deinit();
        const grants: Grants = if (granted) .{ .programs = programs, .hooks = &runner, .filters = .configured } else .none;
        var outcome = try pull.pull(gpa, io, &repo, "origin", .{
            .fetch = .{ .means = .{ .programs = programs, .network = null }, .hooks = null, .who = who },
            .merge = .{ .who = who, .grants = grants },
            .rebasing = .{ .who = who, .grants = grants },
        });
        defer outcome.deinit();
        try expect.equal(@as(u32, 1), outcome.submodules.?.updated);
        try expect.equal(granted, try hookRan(io, c.owner.dir, "hook.log"));
        const file = try c.git.readFile(io, "vendor/lib/u.txt");
        defer gpa.free(file);
        try testing.expectEqualStrings(if (granted) "UPSTREAM\n" else "upstream\n", file);
    }
}

test "git 2.56, an update runs each submodule's own post-checkout after its checkout and post-merge after its merge, and a failed post-checkout fails it" {
    // The hooks are shell scripts, run as files.
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    const Case = struct {
        strategy: gitmodules_mod.Update,
        flag: []const u8,
        /// The status the hooks exit with.
        status: u8 = 0,
    };
    const cases = [_]Case{
        .{ .strategy = .checkout, .flag = "--checkout" },
        .{ .strategy = .checkout, .flag = "--checkout", .status = 3 },
        .{ .strategy = .merge, .flag = "--merge" },
    };
    for (cases) |case| {
        var f = try Fixture.init(gpa, io);
        defer f.deinit();
        var env = try testgit.datedEnv(gpa, who.when_secs);
        defer env.deinit();
        var twins: [2]Clone = undefined;
        twins[0] = try Clone.of(gpa, io, &f, true);
        defer twins[0].deinit(io);
        twins[1] = try Clone.of(gpa, io, &f, true);
        defer twins[1].deinit(io);

        // Upstream, lib moves on and the superproject records it.
        try f.lib.writeFile(io, "u.txt", "upstream\n");
        try f.lib.exec(io, &.{ "add", "-A" });
        try f.lib.exec(io, &.{ "commit", "-q", "-m", "upstream" });
        var super_lib = f.super;
        super_lib.dir = try f.super.dir.openDir(io, "vendor/lib", .{});
        defer super_lib.dir.close(io);
        try super_lib.exec(io, &.{ "pull", "-q", "--no-rebase", "origin" });
        try f.super.exec(io, &.{ "commit", "-q", "-am", "record lib" });

        // Each twin: the hooks in the submodule's own repository, each
        // writing its arguments into the submodule's working tree; a
        // branch to merge into for a merge; then the superproject's new
        // record pulled with the submodule left be.
        const script = try gpa.print("#!/bin/sh\necho \"$@\" >> \"$(basename \"$0\").log\"\nexit {d}\n", .{case.status});
        defer gpa.free(script);
        for (&twins) |*c| {
            c.git.environ = &env;
            c.git.defaults = &testgit.settings_with_hooks;
            var lib = c.git;
            lib.dir = try c.git.dir.openDir(io, "vendor/lib", .{});
            defer lib.dir.close(io);
            const common = try lib.run(io, &.{ "rev-parse", "--path-format=absolute", "--git-common-dir" });
            defer gpa.free(common);
            var hooks_dir = try Io.Dir.cwd().openDir(io, std.mem.trimEnd(u8, common, "\n"), .{});
            defer hooks_dir.close(io);
            try hooks_dir.createDirPath(io, "hooks");
            for ([_][]const u8{ "hooks/post-checkout", "hooks/post-merge" }) |name| {
                try hooks_dir.writeFile(io, .{ .sub_path = name, .data = script });
                try hooks_dir.setFilePermissions(io, name, .fromMode(0o755), .{});
            }
            if (case.strategy == .merge) try lib.exec(io, &.{ "checkout", "-q", "-b", "work" });
            try lib.exec(io, &.{ "fetch", "-q", "origin" });
            try c.git.exec(io, &.{ "pull", "-q", "--no-rebase", "--no-recurse-submodules", "origin" });
        }

        twins[1].git.report_failures = false;
        const by_git = twins[1].git.run(io, &.{ "submodule", "update", "-q", case.flag });
        var repo = try twins[0].open(gpa, io);
        defer repo.deinit(io);
        var refusal: submodule.Refusal = .{};
        var failure: hooks_mod.Failure = .{};
        const updated = submodule.update(gpa, io, &repo, .{
            .strategy = case.strategy,
            .who = who,
            // The update's own hooks run in its merge.
            .merge = .{ .who = who },
            .programs = .{ .environ = &env },
            .hooks = .{ .output = .ignore },
            .hook_failure = &failure,
            .refusal = &refusal,
        });
        if (case.status != 0) {
            try expect.failure(error.GitFailed, by_git);
            try expect.failure(error.HookRejected, updated);
            try testing.expectEqualStrings("vendor/lib", refusal.path());
            try testing.expectEqualStrings("post-checkout", failure.event());
            try expect.equal(@as(?u32, case.status), failure.status());
        } else {
            gpa.free(try by_git);
            try expect.equal(@as(u32, 1), (try updated).updated);
        }
        // The same hooks run with the same arguments, and the same state
        // left behind.
        var outs: [2][4][]u8 = undefined;
        for (&twins, &outs) |*c, *out| {
            var lib = c.git;
            lib.dir = try c.git.dir.openDir(io, "vendor/lib", .{});
            defer lib.dir.close(io);
            lib.report_failures = false;
            out[0] = try lib.run(io, &.{ "log", "--format=%H %P %s", "-3", "HEAD" });
            out[1] = try lib.run(io, &.{ "status", "--porcelain=v2" });
            out[2] = lib.dir.readFileAlloc(io, "post-checkout.log", gpa, .limited(1 << 10)) catch |err| switch (err) {
                error.FileNotFound => try gpa.dupe(u8, "(none)"),
                else => return err,
            };
            out[3] = lib.dir.readFileAlloc(io, "post-merge.log", gpa, .limited(1 << 10)) catch |err| switch (err) {
                error.FileNotFound => try gpa.dupe(u8, "(none)"),
                else => return err,
            };
        }
        defer for (outs) |out| for (out) |o| gpa.free(o);
        for (outs[0], outs[1]) |ours, theirs| try testing.expectEqualStrings(theirs, ours);
        // Each case runs the hook it is about.
        try testing.expect(!std.mem.eql(u8, outs[0][if (case.strategy == .merge) 3 else 2], "(none)"));
    }
}

/// A transport for the test: `git clone --bare` into the directory, turned
/// into the non-bare repository a separate git directory is.
const GitTransport = struct {
    git: *testgit.Repo,
    clones: u32 = 0,
    interface: submodule.Transport = .{ .vtable = &.{ .clone = clone, .fetch = fetch } },

    fn transport(t: *GitTransport) *submodule.Transport {
        return &t.interface;
    }

    fn clone(seam: *submodule.Transport, gpa: Allocator, io: Io, request: submodule.CloneRequest) submodule.TransportError!void {
        const t: *GitTransport = @fieldParentPtr("interface", seam);
        const target = absolute(gpa, io, request.git_dir.get()) catch return error.TransportFailed;
        defer gpa.free(target);
        t.git.exec(io, &.{ "clone", "-q", "--bare", request.url, target }) catch return error.TransportFailed;
        t.git.exec(io, &.{ "--git-dir", target, "config", "core.bare", "false" }) catch return error.TransportFailed;
        t.clones += 1;
    }

    fn fetch(seam: *submodule.Transport, gpa: Allocator, io: Io, request: submodule.FetchRequest) submodule.TransportError!void {
        _ = seam;
        _ = gpa;
        _ = io;
        _ = request;
        return error.TransportFailed;
    }
};

test "a submodule with no repository needs a clone, and a transport is where one comes from" {
    const gpa = testing.allocator;
    const io = testing.io;
    var f = try Fixture.init(gpa, io);
    defer f.deinit();
    var c = try Clone.of(gpa, io, &f, false);
    defer c.deinit(io);
    var repo = try c.open(gpa, io);
    defer repo.deinit(io);

    var refusal: submodule.Refusal = .{};
    try expect.failure(error.NotCloned, submodule.update(gpa, io, &repo, .{ .hooks = null, .init = true, .refusal = &refusal, .programs = null }));
    try testing.expectEqualStrings("vendor/lib", refusal.path());

    var t: GitTransport = .{ .git = &c.git };
    const outcome = try submodule.update(gpa, io, &repo, .{ .hooks = null, .init = true, .recursive = true, .transport = t.transport(), .programs = null });
    try expect.equal(@as(u32, 2), t.clones);
    try expect.equal(@as(u32, 2), outcome.cloned);
    try expectSubmoduleStatusAgrees(gpa, io, &c.git, &repo);
    try expectPorcelainV2Agrees(gpa, io, &c.git, .{ .programs = null });
    const dot_git = try readAt(gpa, io, c.git.dir, "vendor/lib/deep/inner/.git");
    defer gpa.free(dot_git);
    try testing.expectEqualStrings("gitdir: ../../../../.git/modules/vendor/lib/modules/deep/inner\n", dot_git);
}

test "update --init does not clone into a submodule path that already holds something, as git does not" {
    const gpa = testing.allocator;
    const io = testing.io;
    var f = try Fixture.init(gpa, io);
    defer f.deinit();
    var ours = try Clone.of(gpa, io, &f, false);
    defer ours.deinit(io);
    var theirs = try Clone.of(gpa, io, &f, false);
    defer theirs.deinit(io);
    for ([_]*testgit.Repo{ &ours.git, &theirs.git }) |g| try g.writeFile(io, "vendor/lib/planted", "not the submodule's\n");

    theirs.git.report_failures = false;
    try expect.failure(error.GitFailed, theirs.git.run(io, &.{ "submodule", "update", "--init" }));
    var repo = try ours.open(gpa, io);
    defer repo.deinit(io);
    var t: GitTransport = .{ .git = &ours.git };
    var refusal: submodule.Refusal = .{};
    try expect.failure(error.DirectoryNotEmpty, submodule.update(gpa, io, &repo, .{ .hooks = null, .init = true, .transport = t.transport(), .refusal = &refusal, .programs = null }));
    try testing.expectEqualStrings("vendor/lib", refusal.path());
    try expect.equal(@as(u32, 0), t.clones);
    try expect.failure(error.FileNotFound, ours.git.dir.access(io, "vendor/lib/.git", .{}));
}

test "a linked worktree of the superproject clones its submodules into its own git directory, as git does" {
    const gpa = testing.allocator;
    const io = testing.io;
    var f = try Fixture.init(gpa, io);
    defer f.deinit();
    var ours = try Clone.of(gpa, io, &f, true);
    defer ours.deinit(io);
    var theirs = try Clone.of(gpa, io, &f, true);
    defer theirs.deinit(io);
    for ([_]*testgit.Repo{ &ours.git, &theirs.git }) |g| {
        try g.exec(io, &.{ "worktree", "add", "-q", "--detach", "../linked" });
    }
    var ours_linked = ours.owner;
    ours_linked.dir = try ours.owner.dir.openDir(io, "linked", .{ .iterate = true });
    defer ours_linked.dir.close(io);
    var theirs_linked = theirs.owner;
    theirs_linked.dir = try theirs.owner.dir.openDir(io, "linked", .{ .iterate = true });
    defer theirs_linked.dir.close(io);

    var repo = try Repository.open(gpa, io, ours_linked.dir, .{ .discover = false });
    defer repo.deinit(io);
    try expectSubmoduleStatusAgrees(gpa, io, &ours_linked, &repo);

    // The main worktree's repository for the submodule is not this
    // worktree's: a clone is needed, and the transport makes it.
    try expect.failure(error.NotCloned, submodule.update(gpa, io, &repo, .{ .hooks = null, .programs = null }));
    var t: GitTransport = .{ .git = &ours.git };
    _ = try submodule.update(gpa, io, &repo, .{ .hooks = null, .init = true, .recursive = true, .who = who, .transport = t.transport(), .programs = null });
    try expect.equal(@as(u32, 2), t.clones);
    try theirs_linked.exec(io, &.{ "submodule", "update", "-q", "--init", "--recursive" });
    try expectSubmoduleStatusAgrees(gpa, io, &ours_linked, &repo);
    try expectSameFile(gpa, io, ours_linked.dir, theirs_linked.dir, "vendor/lib/.git");
    try expectSameFile(gpa, io, ours_linked.dir, theirs_linked.dir, "vendor/lib/deep/inner/.git");
    for ([_][]const u8{ "worktrees/linked/modules/vendor/lib", "worktrees/linked/modules/vendor/lib/modules/deep/inner" }) |module| {
        const path = try gpa.print(".git/{s}/config", .{module});
        defer gpa.free(path);
        const ours_value = try ours.git.line(io, &.{ "config", "-f", path, "core.worktree" });
        defer gpa.free(ours_value);
        const theirs_value = try theirs.git.line(io, &.{ "config", "-f", path, "core.worktree" });
        defer gpa.free(theirs_value);
        try testing.expectEqualStrings(theirs_value, ours_value);
    }
    // And the main worktree's own is as it was.
    try expectSameFile(gpa, io, ours.git.dir, theirs.git.dir, ".git/modules/vendor/lib/config");
    try expectPorcelainV2Agrees(gpa, io, &ours_linked, .{ .programs = null });
    try expectPorcelainV2Agrees(gpa, io, &ours.git, .{ .programs = null });
}

//=========================================================================
// foreach
//=========================================================================

test "the walk visits what git submodule foreach --recursive visits, in its order" {
    const gpa = testing.allocator;
    const io = testing.io;
    var f = try Fixture.init(gpa, io);
    defer f.deinit();
    var repo = try Repository.open(gpa, io, f.super.dir, .{ .discover = false });
    defer repo.deinit(io);

    const theirs = try f.super.run(io, &.{ "submodule", "foreach", "--quiet", "--recursive", "echo $displaypath $sm_path $name $sha1" });
    defer gpa.free(theirs);

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    var w = try submodule.walk(gpa, io, &repo, .{ .recursive = true });
    defer w.deinit();
    var visits: usize = 0;
    while (try w.next()) |visit| {
        visits += 1;
        var hex: [hash.max_hex_len]u8 = undefined;
        const line = try gpa.print("{s} {s} {s} {s}\n", .{ visit.path, visit.local_path, visit.name, visit.recorded.?.hex(&hex) });
        defer gpa.free(line);
        try out.appendSlice(gpa, line);
        // The repository handed over is the submodule's.
        const head = (try visit.repo.head(io)).?;
        defer gpa.free(head.name);
        try testing.expect(head.oid.eql(visit.recorded.?));
    }
    try expect.equal(@as(usize, 2), visits);
    try testing.expectEqualStrings(theirs, out.items);
}

/// A superproject with two submodules checked out in place, `vendor/lib`
/// (a name with a slash) and `Plain`, their `.git` directories where they
/// are; with `absorbed`, moved into `modules/` as git lays them out
/// without `extensions.submodulePathConfig`.
fn pathConfigFixture(gpa: Allocator, io: Io, absorbed: bool) !testgit.Repo {
    var repo = try testgit.Repo.init(gpa, io, &.{});
    errdefer repo.deinit();
    try repo.writeFile(io, "top", "top\n");
    try repo.exec(io, &.{ "add", "top" });
    try repo.exec(io, &.{ "commit", "-qm", "top" });
    for ([_][]const u8{ "vendor/lib", "Plain" }) |path| {
        try repo.exec(io, &.{ "init", "-q", "-b", "main", path });
        const file = try std.mem.concat(gpa, u8, &.{ path, "/f" });
        defer gpa.free(file);
        try repo.writeFile(io, file, "f\n");
        try repo.exec(io, &.{ "-C", path, "add", "f" });
        try repo.exec(io, &.{ "-C", path, "commit", "-qm", "f" });
        const url = try std.mem.concat(gpa, u8, &.{ "./", path });
        defer gpa.free(url);
        try repo.exec(io, &.{ "submodule", "add", "-q", url, path });
    }
    try repo.exec(io, &.{ "commit", "-qm", "subs" });
    if (absorbed) try repo.exec(io, &.{ "submodule", "absorbgitdirs" });
    return repo;
}

fn enablePathConfig(io: Io, repo: *testgit.Repo) !void {
    try repo.setConfig(io, "core.repositoryformatversion", "1");
    try repo.exec(io, &.{ "config", "extensions.submodulePathConfig", "true" });
}

/// What the layout leaves: each `gitdir` setting, the format, what is in
/// `modules/`, and each submodule's `.git` file and `core.worktree`.
fn pathConfigState(gpa: Allocator, io: Io, repo: *testgit.Repo) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    const listed = try repo.run(io, &.{ "config", "--local", "--list" });
    defer gpa.free(listed);
    var lines = std.mem.splitScalar(u8, listed, '\n');
    while (lines.next()) |line| {
        if (std.mem.endsWith(u8, std.mem.sliceTo(line, '='), ".gitdir") or std.mem.startsWith(u8, line, "extensions.") or
            std.mem.startsWith(u8, line, "core.repositoryformatversion")) try out.print(gpa, "{s}\n", .{line});
    }
    if (repo.dir.openDir(io, ".git/modules", .{ .iterate = true })) |modules_const| {
        var modules = modules_const;
        defer modules.close(io);
        var names: std.ArrayList([]u8) = .empty;
        defer {
            for (names.items) |n| gpa.free(n);
            names.deinit(gpa);
        }
        var it = modules.iterate();
        while (try it.next(io)) |entry| try names.append(gpa, try gpa.dupe(u8, entry.name));
        order.bytes([]u8, names.items);
        for (names.items) |n| try out.print(gpa, "module {s}\n", .{n});
    } else |_| {}
    for ([_][]const u8{ "vendor/lib", "Plain" }) |path| {
        const dot_git = try std.mem.concat(gpa, u8, &.{ path, "/.git" });
        defer gpa.free(dot_git);
        if (repo.dir.readFileAlloc(io, dot_git, gpa, .unlimited)) |text| {
            defer gpa.free(text);
            try out.print(gpa, "{s}: {s}", .{ dot_git, text });
        } else |_| try out.print(gpa, "{s}: a directory\n", .{dot_git});
        const worktree_setting = repo.run(io, &.{ "-C", path, "config", "core.worktree" }) catch try gpa.dupe(u8, "none\n");
        defer gpa.free(worktree_setting);
        try out.print(gpa, "{s} core.worktree {s}", .{ path, worktree_setting });
    }
    return out.toOwnedSlice(gpa);
}

test "extensions.submodulePathConfig: init writes git's gitdir settings, absorb and migration follow them" {
    const gpa = testing.allocator;
    const io = testing.io;
    const Step = enum { init, init_then_absorb, migrate };
    for ([_]Step{ .init, .init_then_absorb, .migrate }) |step| {
        var described: [2][]u8 = undefined;
        for (0..2, [_]bool{ true, false }) |side, by_git| {
            var repo = try pathConfigFixture(gpa, io, step == .migrate);
            defer repo.deinit();
            if (step != .migrate) try enablePathConfig(io, &repo);
            if (by_git) switch (step) {
                .init => try repo.exec(io, &.{ "submodule", "init", "-q" }),
                .init_then_absorb => {
                    try repo.exec(io, &.{ "submodule", "init", "-q" });
                    try repo.exec(io, &.{ "submodule", "absorbgitdirs" });
                },
                .migrate => try repo.exec(io, &.{ "submodule--helper", "migrate-gitdir-configs" }),
            } else {
                var native = try Repository.open(gpa, io, repo.dir, .{});
                defer native.deinit(io);
                switch (step) {
                    .init => _ = try submodule.init(gpa, io, &native, .{}),
                    .init_then_absorb => {
                        _ = try submodule.init(gpa, io, &native, .{});
                        _ = try native.refreshConfig(io, .{});
                        _ = try submodule.absorbGitDirs(gpa, io, &native, .{});
                    },
                    .migrate => _ = try submodule.migrateGitDirConfigs(gpa, io, &native),
                }
            }
            described[side] = try pathConfigState(gpa, io, &repo);
        }
        defer for (described) |d| gpa.free(d);
        testing.expectEqualStrings(described[0], described[1]) catch |err| {
            std.debug.print("path config step {t}\n", .{step});
            return err;
        };
    }
}

test "a cancel that one submodule's clone meets is returned, and the next submodule is not cloned" {
    const gpa = testing.allocator;
    const io = testing.io;
    var f = try Fixture.init(gpa, io);
    defer f.deinit();
    // A second submodule beside `vendor/lib`, so that two need a clone.
    try f.super.exec(io, &.{ "submodule", "add", "-q", "../inner", "vendor/other" });
    try f.super.exec(io, &.{ "commit", "-q", "-m", "add other" });
    var c = try Clone.of(gpa, io, &f, false);
    defer c.deinit(io);
    var repo = try c.open(gpa, io);
    defer repo.deinit(io);

    // Each clone is stopped as a cancel stops it, on the caller's task:
    // `submodule.fetchjobs` is one, so the clones run one after another.
    const Canceling = struct {
        clones: u32 = 0,
        interface: submodule.Transport = .{ .vtable = &.{ .clone = clone, .fetch = fetch } },

        fn clone(seam: *submodule.Transport, _: Allocator, _: Io, _: submodule.CloneRequest) submodule.TransportError!void {
            const t: *@This() = @fieldParentPtr("interface", seam);
            t.clones += 1;
            return error.Canceled;
        }

        fn fetch(_: *submodule.Transport, _: Allocator, _: Io, _: submodule.FetchRequest) submodule.TransportError!void {
            return error.TransportFailed;
        }
    };
    var t: Canceling = .{};
    try expect.failure(error.Canceled, submodule.update(gpa, io, &repo, .{ .hooks = null, .init = true, .transport = &t.interface, .programs = null }));
    try expect.equal(@as(u32, 1), t.clones);
}

/// A transport whose clones stop with a repository made and no objects in
/// it, as a connection lost while the pack arrives leaves one.
const LostTransport = struct {
    err: submodule.TransportError,
    clones: u32 = 0,
    interface: submodule.Transport = .{ .vtable = &.{ .clone = clone, .fetch = fetch } },

    fn clone(seam: *submodule.Transport, _: Allocator, io: Io, request: submodule.CloneRequest) submodule.TransportError!void {
        const t: *LostTransport = @fieldParentPtr("interface", seam);
        t.clones += 1;
        const dir = request.git_dir.get();
        for ([_][]const u8{ "objects/pack", "refs/heads" }) |path| dir.createDirPath(io, path) catch return error.TransportFailed;
        dir.writeFile(io, .{ .sub_path = "HEAD", .data = "ref: refs/heads/main\n" }) catch return error.TransportFailed;
        return t.err;
    }

    fn fetch(_: *submodule.Transport, _: Allocator, _: Io, _: submodule.FetchRequest) submodule.TransportError!void {
        return error.TransportFailed;
    }
};

test "a clone that stops partway leaves nothing behind: it is tried again as a clone, and so is the next update's" {
    const gpa = testing.allocator;
    const io = testing.io;
    var f = try Fixture.init(gpa, io);
    defer f.deinit();
    for ([_]submodule.TransportError{ error.TransportFailed, error.Canceled }) |err| {
        var c = try Clone.of(gpa, io, &f, false);
        defer c.deinit(io);
        var repo = try c.open(gpa, io);
        defer repo.deinit(io);
        var lost: LostTransport = .{ .err = err };
        var refusal: submodule.Refusal = .{};
        try expect.failure(err, submodule.update(gpa, io, &repo, .{ .hooks = null, .init = true, .transport = &lost.interface, .refusal = &refusal, .programs = null }));
        // A failed clone is tried once more; a cancel is not.
        try expect.equal(@as(u32, if (err == error.Canceled) 1 else 2), lost.clones);
        try expect.failure(error.FileNotFound, c.git.dir.access(io, ".git/modules/vendor/lib", .{}));

        var t: GitTransport = .{ .git = &c.git };
        const outcome = try submodule.update(gpa, io, &repo, .{ .hooks = null, .transport = t.transport(), .fetch = false, .programs = null });
        try expect.equal(@as(u32, 1), outcome.cloned);
        try expect.equal(@as(u32, 1), outcome.updated);
        try expectSubmoduleStatusAgrees(gpa, io, &c.git, &repo);
    }
}

test "a failed clone leaves what was in the submodule's git directory before it" {
    const gpa = testing.allocator;
    const io = testing.io;
    var f = try Fixture.init(gpa, io);
    defer f.deinit();
    var c = try Clone.of(gpa, io, &f, false);
    defer c.deinit(io);
    try c.git.writeFile(io, ".git/modules/vendor/lib/kept", "mine\n");
    var repo = try c.open(gpa, io);
    defer repo.deinit(io);
    var lost: LostTransport = .{ .err = error.Canceled };
    try expect.failure(error.Canceled, submodule.update(gpa, io, &repo, .{ .hooks = null, .init = true, .transport = &lost.interface, .programs = null }));
    try expectContent(gpa, io, c.git.dir, ".git/modules/vendor/lib/kept", "mine\n");
}

test "an update goes on past a submodule with an untracked file in the way and names both, and replaces an ignored one, as git does" {
    const gpa = testing.allocator;
    const io = testing.io;
    var f = try Fixture.init(gpa, io);
    defer f.deinit();
    try f.inner.writeFile(io, "gen.txt", "generated\n");
    try f.inner.exec(io, &.{ "add", "-A" });
    try f.inner.exec(io, &.{ "commit", "-q", "-m", "gen" });
    for ([_][]const u8{ "one", "two" }) |path| try f.super.exec(io, &.{ "submodule", "add", "-q", "../inner", path });
    try f.super.exec(io, &.{ "commit", "-q", "-m", "one and two" });
    var ours = try Clone.of(gpa, io, &f, true);
    defer ours.deinit(io);
    var theirs = try Clone.of(gpa, io, &f, true);
    defer theirs.deinit(io);
    for ([_]*testgit.Repo{ &ours.git, &theirs.git }) |g| {
        for ([_][]const u8{ "one", "two" }) |path| try g.exec(io, &.{ "-C", path, "checkout", "-q", "HEAD~1" });
        try g.writeFile(io, "one/gen.txt", "mine\n");
    }

    var repo = try ours.open(gpa, io);
    defer repo.deinit(io);
    var refusal: submodule.Refusal = .{};
    var failed: submodule.Failed = .init(gpa);
    defer failed.deinit();
    try expect.failure(error.LocalModifications, submodule.update(gpa, io, &repo, .{ .hooks = null, .who = who, .refusal = &refusal, .failed = &failed, .programs = null }));
    try expect.equal(@as(usize, 1), failed.items.items.len);
    try testing.expectEqualStrings("one", refusal.path());
    try testing.expectEqualStrings("gen.txt", refusal.setting());
    theirs.git.report_failures = false;
    try expect.failure(error.GitFailed, theirs.git.exec(io, &.{ "submodule", "update", "-q" }));
    theirs.git.report_failures = true;
    for ([_][]const u8{ "one/gen.txt", "two/gen.txt" }) |path| try expectSameFile(gpa, io, ours.git.dir, theirs.git.dir, path);
    try expectContent(gpa, io, ours.git.dir, "one/gen.txt", "mine\n");
    try expectSubmoduleStatusAgrees(gpa, io, &ours.git, &repo);

    for ([_]*testgit.Repo{ &ours.git, &theirs.git }) |g| try g.writeFile(io, ".git/modules/one/info/exclude", "gen.txt\n");
    const outcome = try submodule.update(gpa, io, &repo, .{ .hooks = null, .who = who, .programs = null });
    try expect.equal(@as(u32, 1), outcome.updated);
    try theirs.git.exec(io, &.{ "submodule", "update", "-q" });
    try expectSameFile(gpa, io, ours.git.dir, theirs.git.dir, "one/gen.txt");
    try expectContent(gpa, io, ours.git.dir, "one/gen.txt", "generated\n");
}

test "extensions.submodulePathConfig: a submodule named inside another's name is updated again and again, as git does" {
    const gpa = testing.allocator;
    const io = testing.io;
    var f = try Fixture.init(gpa, io);
    defer f.deinit();
    var super = try testgit.Repo.init(gpa, io, &.{});
    defer super.deinit();
    try enablePathConfig(io, &super);
    const url = try absolute(gpa, io, f.inner.dir);
    defer gpa.free(url);
    for ([_][2][]const u8{ .{ "a", "one" }, .{ "a/b", "two" } }) |sub| {
        try super.exec(io, &.{ "submodule", "add", "-q", "--name", sub[0], url, sub[1] });
    }
    try super.exec(io, &.{ "commit", "-q", "-m", "subs" });

    var ours = try Clone.init(gpa, io, &super, false);
    defer ours.deinit(io);
    var theirs = try Clone.init(gpa, io, &super, false);
    defer theirs.deinit(io);
    try enablePathConfig(io, &ours.git);
    try enablePathConfig(io, &theirs.git);
    var repo = try ours.open(gpa, io);
    defer repo.deinit(io);
    var t: GitTransport = .{ .git = &ours.git };
    const first = try submodule.update(gpa, io, &repo, .{ .hooks = null, .init = true, .transport = t.transport(), .programs = null });
    try expect.equal(@as(u32, 2), first.cloned);
    const second = try submodule.update(gpa, io, &repo, .{ .hooks = null, .init = true, .transport = t.transport(), .programs = null });
    try expect.equal(@as(u32, 2), second.unchanged);
    for (0..2) |_| try theirs.git.exec(io, &.{ "submodule", "update", "-q", "--init" });
    for ([_][]const u8{ "one/.git", "two/.git", "one/i.txt", "two/i.txt" }) |path| try expectSameFile(gpa, io, ours.git.dir, theirs.git.dir, path);
    try expectSubmoduleStatusAgrees(gpa, io, &ours.git, &repo);
}

test "a fetch goes into a repository .gitmodules does not name, called by its path, as git's does" {
    const gpa = testing.allocator;
    const io = testing.io;
    var fixture = try testgit.Repo.init(gpa, io, &.{});
    defer fixture.deinit();
    const path = "nested/embedded";
    try fixture.dir.createDirPath(io, path);
    try fixture.exec(io, &.{ "init", "-q", path });
    try fixture.exec(io, &.{ "-C", path, "commit", "-q", "--allow-empty", "-m", "inner" });
    try fixture.exec(io, &.{ "-c", "advice.addEmbeddedRepo=false", "add", path });
    try fixture.exec(io, &.{ "commit", "-q", "-m", "embedded" });

    var repo = try Repository.open(gpa, io, fixture.dir, .{});
    defer repo.deinit(io);
    var arena_instance: std.heap.ArenaAllocator = .init(gpa);
    defer arena_instance.deinit();
    const plan = try changes.planFetch(arena_instance.allocator(), gpa, io, &repo, .{
        .range = .{ .tips = &.{}, .hidden = &.{} },
        .explicit = .on,
    });
    try expect.equal(@as(usize, 1), plan.tasks.len);
    try testing.expectEqualStrings(path, plan.tasks[0].name);
    try testing.expectEqualStrings(path, plan.tasks[0].path);
}

/// The tree of `entries`, written to `repo`.
fn writeTree(gpa: Allocator, io: Io, repo: *Repository, entries: []const object.Tree.Entry) !Oid {
    var builder: object.Tree.Builder = .init(gpa, .sha1);
    defer builder.deinit();
    for (entries) |entry| try builder.add(entry.mode, entry.name, entry.oid);
    const bytes = try builder.build();
    defer gpa.free(bytes);
    return repo.objectDatabase().write(io, .tree, bytes);
}

test "a gitlink is found moved where git's combined diff finds it, among names that sort apart as a directory and as a file" {
    const gpa = testing.allocator;
    const io = testing.io;
    var fixture = try testgit.Repo.init(gpa, io, &.{});
    defer fixture.deinit();
    var repo = try Repository.open(gpa, io, fixture.dir, .{});
    defer repo.deinit(io);
    const blob = try repo.objectDatabase().write(io, .blob, "x\n");
    const one = try Oid.parse(.sha1, &@as([40]u8, @splat('1')));
    const two = try Oid.parse(.sha1, &@as([40]u8, @splat('2')));
    const old = try writeTree(gpa, io, &repo, &.{.{ .mode = .gitlink, .name = "x", .oid = one }});
    const new = try writeTree(gpa, io, &repo, &.{.{ .mode = .gitlink, .name = "x", .oid = two }});

    // Each name is absent, a file, a link or a directory holding one, in the
    // old or the new shape, on each side: every pair of them for `a` beside
    // the names that sort between a file `a` and a directory `a`.
    const states = [_]?object.Tree.Entry{
        null,
        .{ .mode = .file, .name = "", .oid = blob },
        .{ .mode = .gitlink, .name = "", .oid = one },
        .{ .mode = .gitlink, .name = "", .oid = two },
        .{ .mode = .tree, .name = "", .oid = old },
        .{ .mode = .tree, .name = "", .oid = new },
    };
    const names = [_][]const u8{ "a", "a-b", "a.c", "a0" };
    for (0..states.len * states.len) |n| {
        var trees: [2]Oid = undefined;
        for (&trees, [_]usize{ n % states.len, n / states.len }, 0..) |*tree, first, side| {
            var entries: std.ArrayList(object.Tree.Entry) = .empty;
            defer entries.deinit(gpa);
            for (names, 0..) |name, i| {
                var entry = states[(first + i * (side + 1)) % states.len] orelse continue;
                entry.name = name;
                try entries.append(gpa, entry);
            }
            tree.* = try writeTree(gpa, io, &repo, entries.items);
        }
        var hex: [2][hash.max_hex_len]u8 = undefined;
        const raw = try fixture.run(io, &.{ "diff-tree", "-r", "--raw", "--no-abbrev", "--no-renames", trees[0].hex(&hex[0]), trees[1].hex(&hex[1]) });
        defer gpa.free(raw);
        var expected: std.ArrayList(u8) = .empty;
        defer expected.deinit(gpa);
        var lines = std.mem.tokenizeScalar(u8, raw, '\n');
        while (lines.next()) |line| {
            // `:<mode> <mode> <oid> <oid> <status>\t<path>`, the new side's.
            if (!std.mem.eql(u8, "160000", line[8..14])) continue;
            const tab = std.mem.findScalar(u8, line, '\t').?;
            try expected.print(gpa, "{s} {s}\n", .{ line[56..96], line[tab + 1 ..] });
        }
        var arena_instance: std.heap.ArenaAllocator = .init(gpa);
        defer arena_instance.deinit();
        var scan: changes.Scan = .{ .arena = arena_instance.allocator(), .repo = &repo };
        try scan.add(io, trees[1], &.{trees[0]}, "");
        var got: std.ArrayList(u8) = .empty;
        defer got.deinit(gpa);
        for (scan.links.items) |link| try got.print(gpa, "{s} {s}\n", .{ link.oid.hex(&hex[0]), link.path });
        try testing.expectEqualStrings(expected.items, got.items);
    }
}

test "the submodules a history moves are found reading each tree once, in memory that does not grow with it" {
    const gpa = testing.allocator;
    const io = testing.io;
    var fixture = try testgit.Repo.init(gpa, io, &.{});
    defer fixture.deinit();
    var repo = try Repository.open(gpa, io, fixture.dir, .{});
    defer repo.deinit(io);
    const db = repo.objectDatabase();
    var blobs: [2]Oid = undefined;
    for (&blobs, [_][]const u8{ "0\n", "1\n" }) |*blob, text| blob.* = try db.write(io, .blob, text);
    const same = try writeTree(gpa, io, &repo, &.{.{ .mode = .file, .name = "f", .oid = blobs[0] }});
    const other = try writeTree(gpa, io, &repo, &.{.{ .mode = .file, .name = "f", .oid = blobs[1] }});

    var trees: [2]Oid = undefined;
    for ([_]usize{ 100, 1000 }) |width| {
        // One directory of `width`, the last of which changes.
        for (&trees, [_]Oid{ same, other }) |*tree, last| {
            var names: std.heap.ArenaAllocator = .init(gpa);
            defer names.deinit();
            const entries = try names.allocator().alloc(object.Tree.Entry, width);
            for (entries, 0..) |*entry, i| entry.* = .{ .mode = .tree, .name = try names.allocator().print("d{d:0>5}", .{i}), .oid = if (i + 1 == width) last else same };
            tree.* = try writeTree(gpa, io, &repo, entries);
        }
        var arena_instance: std.heap.ArenaAllocator = .init(gpa);
        defer arena_instance.deinit();
        var scan: changes.Scan = .{ .arena = arena_instance.allocator(), .repo = &repo };
        try scan.add(io, trees[1], &.{trees[0]}, "");
        try expect.equal(@as(usize, 0), scan.links.items.len);
        // Both trees, and both of the one directory that differs.
        try expect.equal(2 * width + 1, scan.entries);
    }

    // The same directories, changed and changed back down a history.
    var kept: [2]usize = undefined;
    for (&kept, [_]usize{ 5, 200 }) |*bytes, length| {
        var tip: ?Oid = null;
        for (0..length) |i| {
            var text: std.ArrayList(u8) = .empty;
            defer text.deinit(gpa);
            var hex: [hash.max_hex_len]u8 = undefined;
            try text.print(gpa, "tree {s}\n", .{trees[i % 2].hex(&hex)});
            if (tip) |oid| try text.print(gpa, "parent {s}\n", .{oid.hex(&hex)});
            try text.appendSlice(gpa, "author F <f@example.com> 1700000000 +0000\ncommitter F <f@example.com> 1700000000 +0000\n\nc\n");
            tip = try db.write(io, .commit, text.items);
        }
        var result: std.heap.ArenaAllocator = .init(gpa);
        defer result.deinit();
        const moved = try changes.changedSubmodules(result.allocator(), gpa, io, &repo, .{ .tips = &.{tip.?}, .hidden = &.{} });
        try expect.equal(@as(usize, 0), moved.len);
        bytes.* = result.queryCapacity();
    }
    try expect.equal(kept[0], kept[1]);
}

/// `worktree.addAll` of everything, read as the tree it makes, against
/// `git add -A` after it, and `worktree.list` against `git ls-files`.
fn expectAddAgrees(gpa: Allocator, io: Io, git: *testgit.Repo) !void {
    var repo = try Repository.open(gpa, io, git.dir, .{ .discover = false });
    defer repo.deinit(io);
    var index = try repo.openIndex(io);
    defer index.deinit();
    var state = try repo.loadWorktree(io, .{ .filters = .none });
    defer state.deinit(io);
    {
        var listing = try worktree.list(gpa, io, repo.workDirectory().?, .{ .index = &index, .db = repo.objectDatabase() }, state.rules());
        defer listing.deinit();
        const ours = try std.mem.join(gpa, "\n", listing.untracked());
        defer gpa.free(ours);
        const theirs = try git.run(io, &.{ "ls-files", "--others", "--exclude-standard" });
        defer gpa.free(theirs);
        try testing.expectEqualStrings(std.mem.trimEnd(u8, theirs, "\n"), ours);
    }
    _ = try worktree.addAll(gpa, io, repo.workDirectory().?, .{ .index = &index, .db = repo.objectDatabase() }, .{ .rules = state.rules(), .programs = null });
    const tree = try worktree.writeTree(gpa, io, &index, repo.objectDatabase());
    try git.exec(io, &.{ "add", "-A" });
    const theirs = try git.line(io, &.{"write-tree"});
    defer gpa.free(theirs);
    var hex: [hash.max_hex_len]u8 = undefined;
    if (std.mem.eql(u8, theirs, tree.hex(&hex))) return;
    const ours = try git.run(io, &.{ "ls-tree", "-r", tree.hex(&hex) });
    defer gpa.free(ours);
    const listed = try git.run(io, &.{ "ls-tree", "-r", theirs });
    defer gpa.free(listed);
    try testing.expectEqualStrings(listed, ours);
}

test "status, add and list take what the disk spells in another case for the index's under core.ignoreCase, as git does" {
    const gpa = testing.allocator;
    const io = testing.io;
    // Where the filesystem tells the cases apart, the index's names are gone
    // and the disk's are the index's still, for git as here.
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    try git.setConfig(io, "core.ignorecase", "true");
    try git.writeFile(io, "README.md", "readme\n");
    try git.writeFile(io, "Kept", "kept\n");
    try git.writeFile(io, "Src/a.c", "int a;\n");
    try git.writeFile(io, "Src/Deep/b.c", "int b;\n");
    try git.writeFile(io, "Src/.gitattributes", "*.c text\n");
    try git.writeFile(io, "Sub/s", "in a repository of its own\n");
    try git.exec(io, &.{ "init", "-q", "Sub" });
    try git.exec(io, &.{ "-C", "Sub", "add", "s" });
    try git.exec(io, &.{ "-C", "Sub", "commit", "-q", "-m", "s" });
    try git.exec(io, &.{ "-c", "advice.addEmbeddedRepo=false", "add", "-A" });
    try git.exec(io, &.{ "commit", "-q", "-m", "one" });
    for ([_][2][]const u8{ .{ "README.md", "readme.md" }, .{ "Kept", "kept" }, .{ "Src/Deep", "Src/deep" }, .{ "Src", "src" }, .{ "Sub", "sub" } }) |names| {
        try git.dir.rename(names[0], git.dir, names[1], io);
    }
    try expectPorcelainV2Agrees(gpa, io, &git, .{ .programs = null });

    try git.writeFile(io, "readme.md", "edited\n");
    try git.writeFile(io, "src/new.c", "untracked\n");
    try git.writeFile(io, "src/deep/more/new.c", "untracked\n");
    try git.writeFile(io, "other/new.c", "untracked\n");
    try git.exec(io, &.{ "-C", "sub", "commit", "-q", "--allow-empty", "-m", "moved" });
    try expectPorcelainV2Agrees(gpa, io, &git, .{ .programs = null });
    // The same content as stored, through the attributes beside it.
    try git.writeFile(io, "src/a.c", "int a;\r\n");
    try expectAddAgrees(gpa, io, &git);
    try expectPorcelainV2Agrees(gpa, io, &git, .{ .programs = null });
}

test "update keeps out of a submodule's working tree what its sparse checkout leaves out, forced or not, as git does" {
    const gpa = testing.allocator;
    const io = testing.io;
    var f = try Fixture.init(gpa, io);
    defer f.deinit();
    try f.lib.writeFile(io, "l.txt", "changed\n");
    try f.lib.writeFile(io, "more.txt", "new\n");
    try f.lib.writeFile(io, "in/kept", "new\n");
    try f.lib.exec(io, &.{ "add", "-A" });
    try f.lib.exec(io, &.{ "commit", "-q", "-m", "more" });
    try f.super.exec(io, &.{ "submodule", "update", "-q", "--remote", "vendor/lib" });
    try f.super.exec(io, &.{ "commit", "-q", "-am", "lib moved" });
    for ([_]bool{ false, true }) |force| {
        var ours = try Clone.of(gpa, io, &f, true);
        defer ours.deinit(io);
        var theirs = try Clone.of(gpa, io, &f, true);
        defer theirs.deinit(io);
        for ([_]*testgit.Repo{ &ours.git, &theirs.git }) |g| {
            try g.exec(io, &.{ "checkout", "-q", "HEAD~1" });
            try g.exec(io, &.{ "submodule", "update", "-q" });
            try g.exec(io, &.{ "-C", "vendor/lib", "sparse-checkout", "set", "--no-cone", "/.gitmodules", "/deep/", "/in/" });
            try g.exec(io, &.{ "checkout", "-q", "-" });
        }
        var repo = try ours.open(gpa, io);
        defer repo.deinit(io);
        _ = try submodule.update(gpa, io, &repo, .{ .hooks = null, .who = who, .force = force, .programs = null });
        try theirs.git.exec(io, if (force) &.{ "submodule", "update", "-q", "--force" } else &.{ "submodule", "update", "-q" });
        const listed = try ours.git.run(io, &.{ "-C", "vendor/lib", "ls-files", "-s", "-t" });
        defer gpa.free(listed);
        const wanted = try theirs.git.run(io, &.{ "-C", "vendor/lib", "ls-files", "-s", "-t" });
        defer gpa.free(wanted);
        try testing.expectEqualStrings(wanted, listed);
        try testing.expect(std.mem.find(u8, listed, "S 100644") != null);
        for ([_][]const u8{ "vendor/lib/l.txt", "vendor/lib/more.txt" }) |path| {
            try expect.failure(error.FileNotFound, ours.git.dir.access(io, path, .{}));
        }
        try expectContent(gpa, io, ours.git.dir, "vendor/lib/in/kept", "new\n");
    }
}

test "a submodule's .git directory that no repository opens in is kept by deinit and rm, forced too, as git keeps it" {
    const gpa = testing.allocator;
    const io = testing.io;
    var f = try Fixture.init(gpa, io);
    defer f.deinit();
    const lib_url = try absolute(gpa, io, f.lib.dir);
    defer gpa.free(lib_url);
    for ([_][]const u8{ "HEAD", "refs" }) |damaged| {
        var ours = try Clone.of(gpa, io, &f, false);
        defer ours.deinit(io);
        var theirs = try Clone.of(gpa, io, &f, false);
        defer theirs.deinit(io);
        for ([_]*testgit.Repo{ &ours.git, &theirs.git }) |g| {
            try g.dir.deleteDir(io, "vendor/lib");
            try g.exec(io, &.{ "clone", "-q", lib_url, "vendor/lib" });
            try g.exec(io, &.{ "submodule", "init", "-q" });
            const path = try std.mem.concat(gpa, u8, &.{ "vendor/lib/.git/", damaged });
            defer gpa.free(path);
            try g.dir.deleteTree(io, path);
            if (std.mem.eql(u8, damaged, "HEAD")) try g.writeFile(io, path, "");
        }
        var repo = try ours.open(gpa, io);
        defer repo.deinit(io);
        var refusal: submodule.Refusal = .{};
        try expect.failure(error.NotARepository, submodule.deinit(gpa, io, &repo, .{ .force = true, .refusal = &refusal, .programs = null }));
        try testing.expectEqualStrings("vendor/lib", refusal.path());
        try expect.failure(error.NotARepository, remove.remove(gpa, io, &repo, .{ .pathspecs = &.{"vendor/lib"}, .force = true, .grants = .none }));
        theirs.git.report_failures = false;
        try expect.failure(error.GitFailed, theirs.git.exec(io, &.{ "submodule", "deinit", "-q", "-f", "--all" }));
        try expect.failure(error.GitFailed, theirs.git.exec(io, &.{ "rm", "-q", "-f", "vendor/lib" }));
        for ([_]*testgit.Repo{ &ours.git, &theirs.git }) |g| {
            try g.dir.access(io, "vendor/lib/.git/objects", .{});
            // git makes the directory it would move it to, and leaves it empty.
            try expect.failure(error.FileNotFound, g.dir.access(io, ".git/modules/vendor/lib/objects", .{}));
            const staged = try g.line(io, &.{ "ls-files", "-s", "vendor/lib" });
            defer gpa.free(staged);
            try testing.expect(std.mem.startsWith(u8, staged, "160000 "));
        }
        try expect.failure(error.FileNotFound, ours.git.dir.access(io, ".git/modules/vendor/lib", .{}));
        try expectSameFile(gpa, io, ours.git.dir, theirs.git.dir, ".git/config");
    }
}
