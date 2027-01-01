//! `safe.directory` and `safe.bareRepository` against git's: the same
//! repositories, the same settings, the same answer to whether a repository
//! may be used.

const std = @import("std");
const expect = @import("shakedown").expect;
const Allocator = std.mem.Allocator;
const Io = std.Io;

const repo_mod = @import("repo.zig");
const safe = @import("safe.zig");
const testgit = @import("../testing/git.zig");

const Repository = repo_mod.Repository;

/// A scratch home whose `.gitconfig` is the global configuration both read.
const Home = struct {
    tmp: std.testing.TmpDir,
    path: [:0]u8,

    fn init(gpa: Allocator, io: Io) !Home {
        var tmp = std.testing.tmpDir(.{ .iterate = true });
        errdefer tmp.cleanup();
        const path = try tmp.dir.realPathFileAlloc(io, ".", gpa);
        return .{ .tmp = tmp, .path = path };
    }

    fn deinit(h: *Home, gpa: Allocator) void {
        gpa.free(h.path);
        h.tmp.cleanup();
        h.* = undefined;
    }

    fn setGlobal(h: *Home, io: Io, text: []const u8) !void {
        try h.tmp.dir.writeFile(io, .{ .sub_path = ".gitconfig", .data = text });
    }
};

/// Whether git, run in `dir` with `args` before `rev-parse --git-dir`, uses
/// a repository there.
fn gitUses(gpa: Allocator, io: Io, home: *const Home, dir: Io.Dir, assume_different: bool, args: []const []const u8) !bool {
    var env = try testgit.isolatedEnviron(gpa, home.path);
    defer env.deinit();
    const dir_path = try dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(dir_path);
    try testgit.noRepositoryAbove(&env, dir_path);
    if (assume_different) try env.put("GIT_TEST_ASSUME_DIFFERENT_OWNER", "1");
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(gpa);
    try argv.append(gpa, testgit.program());
    try argv.appendSlice(gpa, args);
    try argv.appendSlice(gpa, &.{ "rev-parse", "--git-dir" });
    const result = try testgit.run(gpa, io, .{ .argv = argv.items, .cwd = .{ .dir = dir }, .environ_map = &env });
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);
    try testgit.expectEnd(result.term, result.stderr, &.{ 0, 128 });
    return result.term.exited == 0;
}

/// Whether relic opens a repository at `dir` with the same settings.
fn relicUses(gpa: Allocator, io: Io, home: *const Home, dir: Io.Dir, assume_different: bool, overrides: []const []const u8, explicit: bool) !bool {
    var repo = Repository.open(gpa, io, dir, .{
        .user_config = .{ .global = .{ .dir = .of(home.tmp.dir), .sub_path = ".gitconfig" }, .home = home.path, .command = overrides },
        .ownership = if (assume_different) .assume_different else .check,
        .explicit = explicit,
        .discover = false,
    }) catch |err| switch (err) {
        error.DubiousOwnership, error.ImplicitBareRepository => return false,
        else => return err,
    };
    repo.deinit(io);
    return true;
}

fn expectSame(gpa: Allocator, io: Io, home: *const Home, dir: Io.Dir, assume_different: bool, overrides: []const []const u8) !void {
    var args: std.ArrayList([]const u8) = .empty;
    defer args.deinit(gpa);
    for (overrides) |o| try args.appendSlice(gpa, &.{ "-c", o });
    const theirs = try gitUses(gpa, io, home, dir, assume_different, args.items);
    const ours = try relicUses(gpa, io, home, dir, assume_different, overrides, false);
    expect.equal(theirs, ours) catch |err| {
        for (overrides) |o| std.debug.print("-c {s} ", .{o});
        std.debug.print("(assume different: {})\n", .{assume_different});
        return err;
    };
}

test "the git directory of another user's repository is found where open opens it: trusted, or named by safe.directory" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    try git.exec(io, &.{ "commit", "-q", "--allow-empty", "-m", "first" });
    try git.exec(io, &.{ "worktree", "add", "-q", "linked" });
    try git.dir.createDirPath(io, "below");
    const top = try git.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(top);
    const top_slash = try safe.normalize(gpa, top);
    defer gpa.free(top_slash);
    const named = try gpa.print("safe.directory={s}", .{top_slash});
    defer gpa.free(named);
    const Options = Repository.OpenOptions;
    // `linked` is checked by its own name, which only `*` is here.
    for ([_][]const u8{ ".", "linked", "below" }, [_][]const u8{ named, "safe.directory=*", named }) |where, exception| {
        var dir = try git.dir.openDir(io, where, .{ .iterate = true });
        defer dir.close(io);
        for ([_]struct { Options, bool }{
            .{ .{ .ownership = .assume_different }, false },
            .{ .{ .ownership = .assume_different, .user_config = .{ .command = &.{"safe.directory=/elsewhere"} } }, false },
            .{ .{ .ownership = .assume_different, .user_config = .{ .command = &.{exception} } }, true },
            .{ .{ .ownership = .trust }, true },
        }) |case| {
            const options, const taken = case;
            if (!taken) {
                try std.testing.expectError(error.DubiousOwnership, Repository.open(gpa, io, dir, options));
                try std.testing.expectError(error.DubiousOwnership, Repository.gitDirOf(gpa, io, dir, options));
                continue;
            }
            var repo = try Repository.open(gpa, io, dir, options);
            defer repo.deinit(io);
            var found = try Repository.gitDirOf(gpa, io, dir, options);
            defer found.deinit(io);
            const opened_at = try repo.gitDirectory().realPathFileAlloc(io, ".", gpa);
            defer gpa.free(opened_at);
            const found_at = try found.borrow().*.realPathFileAlloc(io, ".", gpa);
            defer gpa.free(found_at);
            try std.testing.expectEqualStrings(opened_at, found_at);
        }
    }
}

test "a repository another user owns is used only where safe.directory names it, as git's is" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    try git.exec(io, &.{ "commit", "-q", "--allow-empty", "-m", "first" });
    try git.exec(io, &.{ "worktree", "add", "-q", "linked" });
    var home = try Home.init(gpa, io);
    defer home.deinit(gpa);
    const top = try git.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(top);
    const top_slash = try safe.normalize(gpa, top);
    defer gpa.free(top_slash);
    const linked = try gpa.print("{s}/linked", .{top_slash});
    defer gpa.free(linked);
    const parent_star = try gpa.print("{s}/*", .{std.Io.Dir.path.dirname(top_slash).?});
    defer gpa.free(parent_star);
    const own_star = try gpa.print("{s}/*", .{top_slash});
    defer gpa.free(own_star);
    const elsewhere = try gpa.print("{s}-elsewhere", .{top_slash});
    defer gpa.free(elsewhere);
    var linked_dir = try git.dir.openDir(io, "linked", .{ .iterate = true });
    defer linked_dir.close(io);

    for ([_]Io.Dir{ git.dir, linked_dir }) |dir| {
        // the current user's own repository needs no exception
        try expectSame(gpa, io, &home, dir, false, &.{});
        for ([_]?[]const u8{ null, "*", top_slash, linked, parent_star, own_star, elsewhere }) |value| {
            const global = if (value) |v| try gpa.print("[safe]\n\tdirectory = {s}\n", .{v}) else try gpa.dupe(u8, "");
            defer gpa.free(global);
            try home.setGlobal(io, global);
            try expectSame(gpa, io, &home, dir, true, &.{});
            // an empty value forgets what came before it
            if (value) |v| {
                const reset = try gpa.print("[safe]\n\tdirectory = {s}\n\tdirectory =\n", .{v});
                defer gpa.free(reset);
                try home.setGlobal(io, reset);
                try expectSame(gpa, io, &home, dir, true, &.{});
            }
        }
        try home.setGlobal(io, "");
        const on_command_line = try gpa.print("safe.directory={s}", .{top_slash});
        defer gpa.free(on_command_line);
        try expectSame(gpa, io, &home, dir, true, &.{on_command_line});
        try expectSame(gpa, io, &home, dir, true, &.{"safe.directory=*"});
    }
    // the repository's own configuration cannot vouch for it
    try git.exec(io, &.{ "config", "safe.directory", "*" });
    try expectSame(gpa, io, &home, git.dir, true, &.{});
}

test "safe.bareRepository=explicit refuses a bare repository found by discovery, as git does" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    try git.exec(io, &.{ "commit", "-q", "--allow-empty", "-m", "first" });
    try git.exec(io, &.{ "clone", "-q", "--bare", ".", "bare.git" });
    try git.exec(io, &.{ "worktree", "add", "-q", "linked" });
    var home = try Home.init(gpa, io);
    defer home.deinit(gpa);
    var bare = try git.dir.openDir(io, "bare.git", .{ .iterate = true });
    defer bare.close(io);
    var dot_git = try git.dir.openDir(io, ".git", .{ .iterate = true });
    defer dot_git.close(io);
    var admin = try git.dir.openDir(io, ".git/worktrees/linked", .{ .iterate = true });
    defer admin.close(io);
    for ([_][]const u8{ "", "[safe]\n\tbareRepository = all\n", "[safe]\n\tbareRepository = explicit\n" }) |global| {
        try home.setGlobal(io, global);
        for ([_]Io.Dir{ bare, dot_git, admin }) |dir| try expectSame(gpa, io, &home, dir, false, &.{});
        try expectSame(gpa, io, &home, bare, false, &.{"safe.bareRepository=all"});
    }
    // a git directory named outright is not checked
    try home.setGlobal(io, "[safe]\n\tbareRepository = explicit\n");
    try std.testing.expect(!try gitUses(gpa, io, &home, bare, false, &.{}));
    try std.testing.expect(try gitUses(gpa, io, &home, bare, false, &.{"--git-dir=."}));
    try std.testing.expect(try relicUses(gpa, io, &home, bare, false, &.{}, true));
    // nor again for a second handle on it
    {
        var named = try Repository.open(gpa, io, bare, .{
            .explicit = true,
            .user_config = .{ .global = .{ .dir = .of(home.tmp.dir), .sub_path = ".gitconfig" }, .home = home.path },
        });
        defer named.deinit(io);
        var again = try named.openAgain(io);
        defer again.deinit(io);
        try std.testing.expect(again.isBare());
    }
    var diagnostic = repo_mod.Diagnostic.init(gpa);
    defer diagnostic.deinit();
    try expect.failure(error.ImplicitBareRepository, Repository.open(gpa, io, bare, .{
        .user_config = .{ .global = .{ .dir = .of(home.tmp.dir), .sub_path = ".gitconfig" }, .home = home.path },
        .diagnostics = &diagnostic,
    }));
    try std.testing.expectEqualStrings("safe.bareRepository", diagnostic.unsupported_setting);
}
