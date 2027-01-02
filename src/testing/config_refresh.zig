//! A repository's configuration against the real git: the `includeIf`
//! conditions a person's `~/.gitconfig` uses, and a repository held for
//! days while another process changes its configuration.
//!
//! A `Repository` holds what its configuration files held at open. These
//! tests change them with `git config`, as a person in a terminal would,
//! and check that nothing moves until the refresh and that the refresh
//! reads what git reads.

const std = @import("std");
const builtin = @import("builtin");
const expect = @import("shakedown").expect;
const Io = std.Io;

const testgit = @import("git.zig");
const repo_mod = @import("../repo/repo.zig");
const sparse_checkout = @import("../worktree/sparse_checkout.zig");

const Repository = repo_mod.Repository;
const testing = std.testing;

fn expectValue(repo: *const Repository, name: []const u8, want: ?[]const u8) !void {
    const got = repo.configuration().get(name);
    if (want) |w| {
        try testing.expect(got != null);
        try testing.expectEqualStrings(w, got.?);
    } else {
        try testing.expect(got == null);
    }
}

test "another process's git config is seen after refreshConfig, and not before" {
    const gpa = testing.allocator;
    const io = testing.io;
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    try git.exec(io, &.{ "config", "core.autocrlf", "input" });

    var repo = try Repository.open(gpa, io, git.dir, .{ .discover = false });
    defer repo.deinit(io);
    try expectValue(&repo, "core.autocrlf", "input");
    try testing.expect(!try repo.refreshConfig(io, .{}));

    // `input` and `false` are the same length, and the write lands inside
    // the second the file was read in: a stat on a file system that records
    // whole seconds would call the file unchanged.
    try git.exec(io, &.{ "config", "core.autocrlf", "false" });
    try git.exec(io, &.{ "config", "user.name", "Ada" });
    try expectValue(&repo, "core.autocrlf", "input");
    try testing.expect(try repo.configuration().isStale(io));

    try testing.expect(try repo.refreshConfig(io, .{}));
    try expectValue(&repo, "core.autocrlf", "false");
    try expectValue(&repo, "user.name", "Ada");
    try testing.expect(!try repo.refreshConfig(io, .{}));

    try git.exec(io, &.{ "config", "--unset", "user.name" });
    try testing.expect(try repo.refreshConfig(io, .{}));
    try expectValue(&repo, "user.name", null);
}

test "an include that appears later and a worktree file the extension turns on are read by a refresh" {
    const gpa = testing.allocator;
    const io = testing.io;
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    try git.exec(io, &.{ "config", "include.path", "extra.config" });

    var repo = try Repository.open(gpa, io, git.dir, .{ .discover = false });
    defer repo.deinit(io);
    try expectValue(&repo, "fixture.value", null);

    try git.writeFile(io, ".git/extra.config", "[fixture]\n\tvalue = included\n");
    try testing.expect(try repo.refreshConfig(io, .{}));
    try expectValue(&repo, "fixture.value", "included");
    const read = try git.line(io, &.{ "config", "fixture.value" });
    defer gpa.free(read);
    try testing.expectEqualStrings(read, repo.configuration().get("fixture.value").?);

    try git.exec(io, &.{ "config", "extensions.worktreeConfig", "true" });
    try git.exec(io, &.{ "config", "--worktree", "fixture.scoped", "here" });
    try testing.expect(try repo.refreshConfig(io, .{}));
    try expectValue(&repo, "fixture.scoped", "here");
    try expect.equal(.worktree, repo.configuration().origin("fixture.scoped").?.level);

    // A file the extension brought in is watched like the others.
    try git.exec(io, &.{ "config", "--worktree", "fixture.scoped", "there" });
    try testing.expect(try repo.refreshConfig(io, .{}));
    try expectValue(&repo, "fixture.scoped", "there");
}

test "a global file the caller named is read again, whether or not it was there at open" {
    const gpa = testing.allocator;
    const io = testing.io;
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    var home = testing.tmpDir(.{});
    defer home.cleanup();

    var repo = try Repository.open(gpa, io, git.dir, .{
        .discover = false,
        .user_config = .{ .global = .{ .dir = .of(home.dir), .sub_path = ".gitconfig" } },
    });
    defer repo.deinit(io);
    try expectValue(&repo, "user.email", null);

    try home.dir.writeFile(io, .{ .sub_path = ".gitconfig", .data = "[user]\n\temail = ada@example.com\n" });
    try testing.expect(try repo.refreshConfig(io, .{}));
    try expectValue(&repo, "user.email", "ada@example.com");

    try home.dir.deleteFile(io, ".gitconfig");
    try testing.expect(try repo.refreshConfig(io, .{}));
    try expectValue(&repo, "user.email", null);
}

test "a global file this process may not read is no file, and one it includes is an error" {
    // A mode that refuses reading is POSIX's, and refuses no one as root.
    if (builtin.target.os.tag == .windows or std.c.getuid() == 0) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    const closed: Io.File.Permissions = @fromBackingInt(@as(std.posix.mode_t, 0));
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    var home = testing.tmpDir(.{});
    defer home.cleanup();
    try home.dir.writeFile(io, .{ .sub_path = ".gitconfig", .data = "[user]\n\tname = Ada\n[include]\n\tpath = more\n" });
    try home.dir.writeFile(io, .{ .sub_path = "xdg", .data = "[user]\n\temail = ada@example.com\n" });
    try home.dir.setFilePermissions(io, ".gitconfig", closed, .{});
    try home.dir.setFilePermissions(io, "xdg", closed, .{});
    const user: @import("../config/config.zig").Sources = .{
        .global = .{ .dir = .of(home.dir), .sub_path = ".gitconfig" },
        .xdg = .{ .dir = .of(home.dir), .sub_path = "xdg" },
    };
    var repo = try Repository.open(gpa, io, git.dir, .{ .discover = false, .user_config = user });
    defer repo.deinit(io);
    try expectValue(&repo, "user.name", null);
    try expectValue(&repo, "user.email", null);
    try testing.expect(!try repo.refreshConfig(io, .{}));

    try home.dir.setFilePermissions(io, ".gitconfig", .default_file, .{});
    try testing.expect(try repo.refreshConfig(io, .{}));
    try expectValue(&repo, "user.name", "Ada");
    try home.dir.setFilePermissions(io, ".gitconfig", closed, .{});
    try testing.expect(try repo.refreshConfig(io, .{}));
    try expectValue(&repo, "user.name", null);
    try home.dir.setFilePermissions(io, ".gitconfig", .default_file, .{});

    // git: "fatal: unable to access '.../more': Permission denied".
    try home.dir.writeFile(io, .{ .sub_path = "more", .data = "" });
    try home.dir.setFilePermissions(io, "more", closed, .{});
    try expect.failure(error.AccessDenied, repo.refreshConfig(io, .{}));
}

test "a configuration file of any size open reads is read again by a refresh" {
    const gpa = testing.allocator;
    const io = testing.io;
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    var home = testing.tmpDir(.{});
    defer home.cleanup();
    // One comment longer than any limit below `max_file_bytes` there was.
    const comment = try gpa.alloc(u8, (16 << 20) + 4096);
    defer gpa.free(comment);
    @memset(comment, '#');
    comment[comment.len - 1] = '\n';
    try home.dir.writeFile(io, .{ .sub_path = ".gitconfig", .data = comment });
    try git.exec(io, &.{ "config", "user.name", "Ada" });
    const own = try git.dir.readFileAlloc(io, ".git/config", gpa, .unlimited);
    defer gpa.free(own);
    const long = try std.mem.concat(gpa, u8, &.{ comment, own });
    defer gpa.free(long);
    try git.writeFile(io, ".git/config", long);
    const read = try git.line(io, &.{ "config", "--local", "user.name" });
    defer gpa.free(read);
    try testing.expectEqualStrings("Ada", read);

    var repo = try Repository.open(gpa, io, git.dir, .{
        .discover = false,
        .user_config = .{ .global = .{ .dir = .of(home.dir), .sub_path = ".gitconfig" } },
    });
    defer repo.deinit(io);
    try expectValue(&repo, "user.name", "Ada");
    try testing.expect(!try repo.refreshConfig(io, .{}));
}

test "a configuration the repository can no longer be opened with is refused, and the one held is kept" {
    const gpa = testing.allocator;
    const io = testing.io;
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    try git.exec(io, &.{ "config", "user.name", "Ada" });

    var repo = try Repository.open(gpa, io, git.dir, .{ .discover = false });
    defer repo.deinit(io);
    var diagnostic = repo_mod.Diagnostic.init(gpa);
    defer diagnostic.deinit();

    // git itself will not run in a repository with an extension it does
    // not know, so the file is edited by name.
    try git.exec(io, &.{ "config", "-f", ".git/config", "core.repositoryformatversion", "1" });
    try git.exec(io, &.{ "config", "-f", ".git/config", "extensions.somethingNew", "true" });
    try git.exec(io, &.{ "config", "-f", ".git/config", "user.name", "Grace" });
    try expect.failure(error.UnsupportedExtension, repo.refreshConfig(io, .{ .diagnostics = &diagnostic }));
    try testing.expectEqualStrings("somethingnew", diagnostic.unsupported_setting);
    try expectValue(&repo, "user.name", "Ada");

    try git.exec(io, &.{ "config", "-f", ".git/config", "--unset", "extensions.somethingNew" });
    try git.exec(io, &.{ "config", "-f", ".git/config", "extensions.objectFormat", "sha256" });
    try expect.failure(error.ObjectFormatChanged, repo.refreshConfig(io, .{ .diagnostics = &diagnostic }));
    try expectValue(&repo, "user.name", "Ada");

    try git.exec(io, &.{ "config", "-f", ".git/config", "--unset", "extensions.objectFormat" });
    try testing.expect(try repo.refreshConfig(io, .{ .diagnostics = &diagnostic }));
    try expectValue(&repo, "user.name", "Grace");
}

test "includeIf hasconfig:remote.*.url: holds for the URLs of every file, as it holds for git" {
    const gpa = testing.allocator;
    const io = testing.io;
    try testgit.requireGit(gpa, io);
    var home_tmp = testing.tmpDir(.{});
    defer home_tmp.cleanup();
    var home_buf: [4096]u8 = undefined;
    const home = home_buf[0..try home_tmp.dir.realPath(io, &home_buf)];

    try home_tmp.dir.createDirPath(io, "proj");
    var proj = try home_tmp.dir.openDir(io, "proj", .{ .iterate = true });
    defer proj.close(io);
    const inited = try gitWithHome(gpa, io, proj, home, &.{ "init", "-q", "-b", "main" });
    gpa.free(inited.?);

    // The global file decides on URLs only the repository's own file and
    // a plain include of it set; `*` stops at a slash and `**` does not.
    try home_tmp.dir.writeFile(io, .{ .sub_path = ".gitconfig", .data = "[includeIf \"hasconfig:remote.*.url:https://example.com/**\"]\n\tpath = ~/.gitconfig-work\n" ++
        "[includeIf \"hasconfig:remote.*.url:https://example.com/*\"]\n\tpath = ~/.gitconfig-feature\n" ++
        "[includeIf \"hasconfig:remote.*.url:https://elsewhere.org/**\"]\n\tpath = ~/.gitconfig-never\n" ++
        "[includeIf \"hasconfig:remote.*.url:ssh://host/*\"]\n\tpath = ~/.gitconfig-main\n" });
    try home_tmp.dir.writeFile(io, .{ .sub_path = ".gitconfig-work", .data = "[test]\n\twork = yes\n" });
    try home_tmp.dir.writeFile(io, .{ .sub_path = ".gitconfig-feature", .data = "[test]\n\tfeature = yes\n" });
    try home_tmp.dir.writeFile(io, .{ .sub_path = ".gitconfig-never", .data = "[test]\n\tnever = yes\n" });
    try home_tmp.dir.writeFile(io, .{ .sub_path = ".gitconfig-main", .data = "[test]\n\tmain = yes\n" });
    try proj.writeFile(io, .{ .sub_path = ".git/remotes.config", .data = "[Remote \"mirror\"]\n\tURL = \"ssh://host/x\"\n" });
    for ([_][]const []const u8{
        &.{ "config", "remote.origin.url", "https://example.com/org/repo.git" },
        &.{ "config", "include.path", "remotes.config" },
    }) |args| {
        const out = try gitWithHome(gpa, io, proj, home, args);
        gpa.free(out.?);
    }

    var repo = try Repository.open(gpa, io, proj, .{
        .discover = false,
        .user_config = .{ .global = .{ .dir = .of(home_tmp.dir), .sub_path = ".gitconfig" }, .home = home },
    });
    defer repo.deinit(io);
    try expectValue(&repo, "test.work", "yes");
    try expectValue(&repo, "test.feature", null);
    try expectValue(&repo, "test.main", "yes");
    try expectIncludesAgree(gpa, io, proj, home, &repo);

    // Another URL, and the conditions follow it at the refresh.
    const changed = try gitWithHome(gpa, io, proj, home, &.{ "config", "remote.origin.url", "https://example.com/top" });
    gpa.free(changed.?);
    try testing.expect(try repo.refreshConfig(io, .{}));
    try expectValue(&repo, "test.feature", "yes");
    try expectIncludesAgree(gpa, io, proj, home, &repo);

    // A file an includeIf brings in may not set a URL itself: git refuses
    // the whole read, and so does this.
    try home_tmp.dir.writeFile(io, .{ .sub_path = ".gitconfig-main", .data = "[remote \"sneaky\"]\n\turl = https://elsewhere.org/x\n" });
    const refused = try runWithHome(gpa, io, proj, home, &.{ "config", "--get", "test.work" });
    defer gpa.free(refused.stderr);
    defer gpa.free(refused.stdout);
    try testgit.expectEnd(refused.term, refused.stderr, &.{128});
    try expect.failure(error.RemoteUrlInConditionalInclude, repo.refreshConfig(io, .{}));
}

test "an includeIf's ~/ is the home directory with its links resolved, as it is for git" {
    const gpa = testing.allocator;
    const io = testing.io;
    try testgit.requireGit(gpa, io);
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "real/work/proj");
    tmp.dir.symLink(io, "real", "home", .{ .is_directory = true }) catch |err| switch (err) {
        error.AccessDenied, error.PermissionDenied => return error.SkipZigTest,
        else => |e| return e,
    };
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    const home = try gpa.print("{s}/home", .{root});
    defer gpa.free(home);
    try tmp.dir.writeFile(io, .{ .sub_path = "real/.gitconfig", .data = "[includeIf \"gitdir:~/work/\"]\n\tpath = ~/.gitconfig-work\n" ++
        "[includeIf \"gitdir:~/elsewhere/\"]\n\tpath = ~/.gitconfig-never\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "real/.gitconfig-work", .data = "[test]\n\twork = yes\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "real/.gitconfig-never", .data = "[test]\n\tnever = yes\n" });
    var proj = try tmp.dir.openDir(io, "real/work/proj", .{ .iterate = true });
    defer proj.close(io);
    const inited = try gitWithHome(gpa, io, proj, home, &.{ "init", "-q", "-b", "main" });
    gpa.free(inited.?);

    var home_dir = try tmp.dir.openDir(io, "home", .{});
    defer home_dir.close(io);
    var repo = try Repository.open(gpa, io, proj, .{
        .discover = false,
        .user_config = .{ .global = .{ .dir = .of(home_dir), .sub_path = ".gitconfig" }, .home = home },
    });
    defer repo.deinit(io);
    try expectValue(&repo, "test.work", "yes");
    try expectAgree(gpa, io, proj, home, &repo, &.{ "test.work", "test.never" });
    // Values set in memory keep what the condition brought in.
    try repo.editConfig(io, &.{.{ .name = "test.memory", .value = "yes" }}, .{});
    try expectValue(&repo, "test.work", "yes");
}

test "an includeIf's gitdir: names a repository by the link it was reached through, as it does for git" {
    const gpa = testing.allocator;
    const io = testing.io;
    try testgit.requireGit(gpa, io);
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "real/proj");
    tmp.dir.symLink(io, "real", "link", .{ .is_directory = true }) catch |err| switch (err) {
        error.AccessDenied, error.PermissionDenied => return error.SkipZigTest,
        else => |e| return e,
    };
    const home = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(home);
    // The pattern is `/`-separated.
    if (builtin.target.os.tag == .windows) std.mem.replaceScalar(u8, home, '\\', '/');
    try tmp.dir.writeFile(io, .{ .sub_path = ".gitconfig", .data = "[includeIf \"gitdir:~/link/\"]\n\tpath = work\n" ++
        "[includeIf \"gitdir/i:LINK/\"]\n\tpath = icase\n" ++
        "[includeIf \"gitdir:./link/proj/.git\"]\n\tpath = beside\n" ++
        "[includeIf \"gitdir:~/real/\"]\n\tpath = resolved\n" ++
        "[includeIf \"worktree:~/link/\"]\n\tpath = never\n" });
    const names = [_][]const u8{ "work", "icase", "beside", "resolved", "never" };
    for (names) |name| {
        const text = try gpa.print("[test]\n\t{s} = yes\n", .{name});
        defer gpa.free(text);
        try tmp.dir.writeFile(io, .{ .sub_path = name, .data = text });
    }
    var proj = try tmp.dir.openDir(io, "link/proj", .{ .iterate = true });
    defer proj.close(io);
    const inited = try gitWithHome(gpa, io, proj, home, &.{ "init", "-q", "-b", "main" });
    gpa.free(inited.?);

    const path = try gpa.print("{s}/link/proj", .{home});
    defer gpa.free(path);
    const git_dir = try gpa.print("--git-dir={s}/.git", .{path});
    defer gpa.free(git_dir);
    const windows = builtin.target.os.tag == .windows;
    const native = try gpa.dupe(u8, path);
    defer gpa.free(native);
    if (windows) std.mem.replaceScalar(u8, native, '/', '\\');
    // By its resolved path alone, and by the path it was reached by, with
    // either separator on Windows.
    const givens: []const ?[]const u8 = if (windows) &.{ null, path, native } else &.{ null, path };
    for (givens) |given| {
        var repo = try Repository.open(gpa, io, proj, .{
            .path = given,
            .user_config = .{ .global = .{ .dir = .of(tmp.dir), .sub_path = ".gitconfig" }, .home = home },
        });
        defer repo.deinit(io);
        var again = try repo.openAgain(io);
        defer again.deinit(io);
        for (names) |name| {
            const key = try gpa.print("test.{s}", .{name});
            defer gpa.free(key);
            const theirs = if (given == null)
                try gitWithHome(gpa, io, proj, home, &.{ "config", "--get", key })
            else
                try gitWithHome(gpa, io, proj, home, &.{ git_dir, "config", "--get", key });
            defer if (theirs) |t| gpa.free(t);
            try expectValue(&repo, key, theirs);
            try expectValue(&again, key, theirs);
        }
        try expectValue(&repo, "test.work", if (given == null) null else "yes");
    }
}

/// `git` run in `cwd` with `home` as its `HOME` and no system file, so the
/// `~/.gitconfig` it reads is the test's own. Its output, trimmed, or
/// `null` when it exits 1, which is what `git config --get` does for a name
/// that is not set.
fn gitWithHome(gpa: std.mem.Allocator, io: Io, cwd: Io.Dir, home: []const u8, args: []const []const u8) !?[]u8 {
    const result = try runWithHome(gpa, io, cwd, home, args);
    defer gpa.free(result.stderr);
    defer gpa.free(result.stdout);
    try testgit.expectEnd(result.term, result.stderr, &.{ 0, 1 });
    if (result.term.exited != 0) return null;
    const value = try gpa.dupe(u8, std.mem.trimEnd(u8, result.stdout, "\n"));
    return value;
}

/// `gitWithHome`, however git ends; both streams are the caller's.
fn runWithHome(gpa: std.mem.Allocator, io: Io, cwd: Io.Dir, home: []const u8, args: []const []const u8) !testgit.RunResult {
    var environ: std.process.Environ.Map = .init(gpa);
    defer environ.deinit();
    const path = try testgit.searchPath(gpa);
    defer gpa.free(path);
    try environ.put("PATH", path);
    try testgit.isolate(&environ, home);
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(gpa);
    try argv.appendSlice(gpa, &.{ testgit.program(), "-c", "user.name=Fixture", "-c", "user.email=fixture@example.com", "-c", "commit.gpgsign=false" });
    try argv.appendSlice(gpa, args);
    return testgit.run(gpa, io, .{ .argv = argv.items, .cwd = .{ .dir = cwd }, .environ_map = &environ });
}

/// Every `test.*` value git reads in `proj` against what the repository
/// holds, one by one.
fn expectIncludesAgree(gpa: std.mem.Allocator, io: Io, proj: Io.Dir, home: []const u8, repo: *const Repository) !void {
    const names = [_][]const u8{ "test.work", "test.icase", "test.never", "test.main", "test.feature", "test.local" };
    return expectAgree(gpa, io, proj, home, repo, &names);
}

/// Each of `names` as git reads it in `proj` against what the repository
/// read.
fn expectAgree(gpa: std.mem.Allocator, io: Io, proj: Io.Dir, home: []const u8, repo: *const Repository, names: []const []const u8) !void {
    for (names) |name| {
        const theirs = try gitWithHome(gpa, io, proj, home, &.{ "config", "--get", name });
        defer if (theirs) |t| gpa.free(t);
        const ours = repo.configuration().get(name);
        if ((theirs == null) != (ours == null) or (theirs != null and !std.mem.eql(u8, theirs.?, ours.?))) {
            std.debug.print("{s}: git reads {?s}, this reads {?s}\n", .{ name, theirs, ours });
            return error.TestExpectedEqual;
        }
    }
}

test "includeIf gitdir:, gitdir/i: and onbranch: in ~/.gitconfig hold for a repository as they hold for git" {
    const gpa = testing.allocator;
    const io = testing.io;
    try testgit.requireGit(gpa, io);
    var home_tmp = testing.tmpDir(.{});
    defer home_tmp.cleanup();
    var home_buf: [4096]u8 = undefined;
    const home = home_buf[0..try home_tmp.dir.realPath(io, &home_buf)];

    try home_tmp.dir.createDirPath(io, "work/proj");
    var proj = try home_tmp.dir.openDir(io, "work/proj", .{ .iterate = true });
    defer proj.close(io);
    const inited = try gitWithHome(gpa, io, proj, home, &.{ "init", "-q", "-b", "main" });
    gpa.free(inited.?);

    try home_tmp.dir.writeFile(io, .{ .sub_path = ".gitconfig", .data = "[includeIf \"gitdir:~/work/\"]\n\tpath = ~/.gitconfig-work\n" ++
        "[includeIf \"gitdir/i:~/WORK/PROJ/.git\"]\n\tpath = .gitconfig-icase\n" ++
        "[includeIf \"gitdir:~/elsewhere/\"]\n\tpath = ~/.gitconfig-never\n" ++
        "[includeIf \"onbranch:main\"]\n\tpath = ~/.gitconfig-main\n" ++
        "[includeIf \"onbranch:feature/\"]\n\tpath = ~/.gitconfig-feature\n" });
    try home_tmp.dir.writeFile(io, .{ .sub_path = ".gitconfig-work", .data = "[test]\n\twork = yes\n" });
    try home_tmp.dir.writeFile(io, .{ .sub_path = ".gitconfig-icase", .data = "[test]\n\ticase = yes\n" });
    try home_tmp.dir.writeFile(io, .{ .sub_path = ".gitconfig-never", .data = "[test]\n\tnever = yes\n" });
    try home_tmp.dir.writeFile(io, .{ .sub_path = ".gitconfig-main", .data = "[test]\n\tmain = yes\n" });
    try home_tmp.dir.writeFile(io, .{ .sub_path = ".gitconfig-feature", .data = "[test]\n\tfeature = yes\n" });
    // The repository's own file may carry one too.
    try proj.writeFile(io, .{ .sub_path = ".git/local-include", .data = "[test]\n\tlocal = yes\n" });
    const set = try gitWithHome(gpa, io, proj, home, &.{ "config", "includeIf.onbranch:main.path", "local-include" });
    gpa.free(set.?);

    var repo = try Repository.open(gpa, io, proj, .{
        .discover = false,
        .user_config = .{ .global = .{ .dir = .of(home_tmp.dir), .sub_path = ".gitconfig" }, .home = home },
    });
    defer repo.deinit(io);
    try expectValue(&repo, "test.work", "yes");
    try expectValue(&repo, "test.icase", "yes");
    try expectValue(&repo, "test.main", "yes");
    try expectIncludesAgree(gpa, io, proj, home, &repo);

    // Another branch: no file changed, and the refresh still reads again.
    const committed = try gitWithHome(gpa, io, proj, home, &.{ "commit", "-q", "--allow-empty", "-m", "base" });
    gpa.free(committed.?);
    const switched = try gitWithHome(gpa, io, proj, home, &.{ "checkout", "-q", "-b", "feature/x" });
    gpa.free(switched.?);
    try testing.expect(try repo.refreshConfig(io, .{}));
    try expectValue(&repo, "test.main", null);
    try expectValue(&repo, "test.feature", "yes");
    try expectIncludesAgree(gpa, io, proj, home, &repo);
    try testing.expect(!try repo.refreshConfig(io, .{}));

    // A detached `HEAD` is on no branch.
    const detached = try gitWithHome(gpa, io, proj, home, &.{ "checkout", "-q", "--detach" });
    gpa.free(detached.?);
    try testing.expect(try repo.refreshConfig(io, .{}));
    try expectValue(&repo, "test.feature", null);
    try expectIncludesAgree(gpa, io, proj, home, &repo);
}

test "includeIf worktree: and worktree/i: hold for the work tree as they hold for git: a linked worktree's its own, a bare repository's none" {
    const gpa = testing.allocator;
    const io = testing.io;
    try testgit.requireGit(gpa, io);
    var home_tmp = testing.tmpDir(.{});
    defer home_tmp.cleanup();
    var home_buf: [4096]u8 = undefined;
    const home = home_buf[0..try home_tmp.dir.realPath(io, &home_buf)];

    try home_tmp.dir.createDirPath(io, "work/proj");
    var work = try home_tmp.dir.openDir(io, "work", .{ .iterate = true });
    defer work.close(io);
    var proj = try work.openDir(io, "proj", .{ .iterate = true });
    defer proj.close(io);
    for ([_][]const []const u8{
        &.{ "init", "-q", "-b", "main" },
        &.{ "commit", "-q", "--allow-empty", "-m", "base" },
        &.{ "worktree", "add", "-q", "-b", "side", "../linked" },
    }) |args| gpa.free((try gitWithHome(gpa, io, proj, home, args)).?);
    gpa.free((try gitWithHome(gpa, io, work, home, &.{ "init", "-q", "--bare", "bare.git" })).?);

    // A pattern ending `/` holds below it, one neither absolute nor `~/`
    // anywhere, and the work tree is not its `.git`.
    try home_tmp.dir.writeFile(io, .{ .sub_path = ".gitconfig", .data = "[includeIf \"worktree:~/work/\"]\n\tpath = ~/.gitconfig-below\n" ++
        "[includeIf \"worktree/i:~/WORK/PROJ\"]\n\tpath = ~/.gitconfig-icase\n" ++
        "[includeIf \"worktree:~/work/proj\"]\n\tpath = ~/.gitconfig-exact\n" ++
        "[includeIf \"worktree:linked\"]\n\tpath = ~/.gitconfig-linked\n" ++
        "[includeIf \"worktree:~/work/proj/.git\"]\n\tpath = ~/.gitconfig-git-dir\n" ++
        "[includeIf \"gitdir:~/work/bare.git\"]\n\tpath = ~/.gitconfig-bare\n" });
    for ([_][]const u8{ "below", "icase", "exact", "linked", "git-dir", "bare" }) |name| {
        var sub_path_buf: [64]u8 = undefined;
        var data_buf: [64]u8 = undefined;
        try home_tmp.dir.writeFile(io, .{
            .sub_path = try std.mem.print(&sub_path_buf, ".gitconfig-{s}", .{name}),
            .data = try std.mem.print(&data_buf, "[tree]\n\t{s} = yes\n", .{name}),
        });
    }
    const names = [_][]const u8{ "tree.below", "tree.icase", "tree.exact", "tree.linked", "tree.git-dir", "tree.bare" };

    var linked = try work.openDir(io, "linked", .{ .iterate = true });
    defer linked.close(io);
    var bare = try work.openDir(io, "bare.git", .{ .iterate = true });
    defer bare.close(io);
    const cases = [_]struct { dir: Io.Dir, holds: []const []const u8 }{
        .{ .dir = proj, .holds = &.{ "tree.below", "tree.icase", "tree.exact" } },
        .{ .dir = linked, .holds = &.{ "tree.below", "tree.linked" } },
        .{ .dir = bare, .holds = &.{"tree.bare"} },
    };
    for (cases) |case| {
        var repo = try Repository.open(gpa, io, case.dir, .{
            .discover = false,
            .user_config = .{ .global = .{ .dir = .of(home_tmp.dir), .sub_path = ".gitconfig" }, .home = home },
        });
        defer repo.deinit(io);
        for (names) |name| {
            const held = for (case.holds) |h| {
                if (std.mem.eql(u8, h, name)) break true;
            } else false;
            try expectValue(&repo, name, if (held) "yes" else null);
        }
        try expectAgree(gpa, io, case.dir, home, &repo, &names);
    }
}

test "a value set in memory stays through a refresh and a write, and never reaches the disk" {
    const gpa = testing.allocator;
    const io = testing.io;
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    var repo = try Repository.open(gpa, io, git.dir, .{ .discover = false });
    defer repo.deinit(io);
    try repo.editConfig(io, &.{.{ .name = "fixture.memory", .value = "only" }}, .{});
    try git.exec(io, &.{ "config", "fixture.external", "yes" });
    try testing.expect(try repo.refreshConfig(io, .{}));
    try expectValue(&repo, "fixture.memory", "only");
    try expectValue(&repo, "fixture.external", "yes");
    // memory's value beats the files', as a later `-c` would
    try git.exec(io, &.{ "config", "fixture.memory", "file" });
    try testing.expect(try repo.refreshConfig(io, .{}));
    try expectValue(&repo, "fixture.memory", "only");
    // set again, it replaces what memory held
    try repo.editConfig(io, &.{.{ .name = "Fixture.Memory", .value = "again" }}, .{});
    try expectValue(&repo, "fixture.memory", "again");
    const values = try repo.configuration().all("fixture.memory");
    defer gpa.free(values);
    try expect.equal(@as(usize, 2), values.len);
    try testing.expectEqualStrings("file", values[0]);
    try testing.expectEqualStrings("again", values[1]);
    _ = try repo.writeConfig(io, .local, &.{.{ .set = .{ .name = "fixture.written", .value = "yes" } }}, .{});
    try expectValue(&repo, "fixture.memory", "again");
    const file = try git.run(io, &.{ "config", "--file", ".git/config", "--get-regexp", "^fixture\\." });
    defer gpa.free(file);
    try testing.expectEqualStrings("fixture.external yes\nfixture.memory file\nfixture.written yes\n", file);
}

test "a write keeps what another process wrote since open, and the repository reads it" {
    const gpa = testing.allocator;
    const io = testing.io;
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    var repo = try Repository.open(gpa, io, git.dir, .{ .discover = false });
    defer repo.deinit(io);
    try git.exec(io, &.{ "config", "fixture.external", "yes" });
    try git.exec(io, &.{ "config", "--add", "fixture.many", "one" });
    _ = try repo.writeConfig(io, .local, &.{
        .{ .set = .{ .name = "fixture.written", .value = "yes" } },
        .{ .unset = .{ .name = "core.logallrefupdates" } },
    }, .{});
    const file = try git.run(io, &.{ "config", "--file", ".git/config", "--get-regexp", "^(fixture|core\\.logallrefupdates)" });
    defer gpa.free(file);
    try testing.expectEqualStrings("fixture.external yes\nfixture.many one\nfixture.written yes\n", file);
    try expectValue(&repo, "fixture.external", "yes");
    try expectValue(&repo, "fixture.written", "yes");
    try expectValue(&repo, "core.logallrefupdates", null);
    try testing.expect(!try repo.refreshConfig(io, .{}));
}

test "a worktree write falls back to the shared file while extensions.worktreeConfig is off, as git's does" {
    const gpa = testing.allocator;
    const io = testing.io;
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    var repo = try Repository.open(gpa, io, git.dir, .{ .discover = false });
    defer repo.deinit(io);
    _ = try repo.writeConfig(io, .worktree, &.{.{ .set = .{ .name = "fixture.where", .value = "shared" } }}, .{});
    try expect.failure(error.FileNotFound, git.dir.access(io, ".git/config.worktree", .{}));
    const shared = try git.run(io, &.{ "config", "--file", ".git/config", "fixture.where" });
    defer gpa.free(shared);
    try testing.expectEqualStrings("shared\n", shared);

    // With it on, the worktree's own file, which git reads over the shared one.
    _ = try repo.writeConfig(io, .local, &.{.{ .set = .{ .name = "extensions.worktreeConfig", .value = "true" } }}, .{});
    _ = try repo.writeConfig(io, .worktree, &.{.{ .set = .{ .name = "fixture.where", .value = "worktree" } }}, .{});
    const own = try git.run(io, &.{ "config", "--file", ".git/config.worktree", "fixture.where" });
    defer gpa.free(own);
    try testing.expectEqualStrings("worktree\n", own);
    const seen = try git.run(io, &.{ "config", "fixture.where" });
    defer gpa.free(seen);
    try testing.expectEqualStrings("worktree\n", seen);
    try expectValue(&repo, "fixture.where", "worktree");
}

test "sparse-checkout leaves the repository's configuration what the files say" {
    const gpa = testing.allocator;
    const io = testing.io;
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    try git.writeFile(io, "a/f", "a\n");
    try git.writeFile(io, "b/f", "b\n");
    try git.exec(io, &.{ "add", "." });
    try git.exec(io, &.{ "commit", "-q", "-m", "one" });
    var repo = try Repository.open(gpa, io, git.dir, .{ .discover = false });
    defer repo.deinit(io);
    try expectValue(&repo, "core.sparsecheckout", null);
    _ = try sparse_checkout.set(io, &repo, &.{"a"}, .{ .grants = .none });
    try expectValue(&repo, "extensions.worktreeconfig", "true");
    try expectValue(&repo, "core.sparsecheckout", "true");
    try expectValue(&repo, "core.sparsecheckoutcone", "true");
    try testing.expect(repo.configuration().sources.worktree != null);
    try testing.expect(!try repo.refreshConfig(io, .{}));
    _ = try sparse_checkout.disable(io, &repo, .{ .grants = .none });
    try expectValue(&repo, "core.sparsecheckout", "false");
    try testing.expect(!try repo.refreshConfig(io, .{}));
}
