//! The fixture harness: a real `git` on the machine, run in a temporary
//! directory, generating the bytes the suite compares against.
//!
//! The library starts a process only through `program.zig`, and only with the
//! permission its caller hands it. This file is test-only, and it exists so
//! that a format change in git arrives as a red build rather than as a silent
//! divergence. A machine with no `git` skips the tests that need one.
//!
//! Every invocation carries a fixed set of `-c` settings, so a fixture's
//! bytes do not depend on git's defaults drifting. A test that wants one of
//! those settings — the line-ending fixture wants `core.autocrlf` — takes it
//! out of `defaults` and puts it in the repository's own config, which is
//! where the library reads it from.
//!
//! And every git the harness starts runs in an environment of its own: a
//! scratch home, no system or global config, no repository variables
//! inherited from whoever ran the suite, no ssh or gpg agent, no prompt, and
//! fixed author and committer dates.
//! A test is a guest on the person's machine. It must not read their
//! `~/.gitconfig`, reach their credential helper and store a test password
//! in their keychain, sign with their keys, or push through their ssh agent
//! — and an environment that merely leaves those out by convention, test by
//! test, is one forgotten line from doing all of it.

const std = @import("std");
const expect = @import("shakedown").expect;
const suite = @import("helpers.zig");
const git_release = @import("git_release.zig");
const builtin = @import("builtin");
const build_options = @import("build_options");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Environ = std.process.Environ;
const fs = @import("../fs/fs.zig");
const hash = @import("../hash/hash.zig");
const conduit = @import("conduit");
const repo_mod = @import("../repo/repo.zig");
const shakedown = @import("shakedown");

/// The child `spawn` starts.
pub const Child = conduit.Child;
/// This file, for `Repo`'s methods to name its `run` past their own.
const harness = @This();

/// The settings every invocation carries unless a test changes them.
pub const default_settings = [_][]const u8{
    "-c", "user.name=Fixture",
    "-c", "user.email=fixture@example.com",
    "-c", "commit.gpgsign=false",
    "-c", "tag.gpgsign=false",
    "-c", "gc.auto=0",
    "-c", "core.autocrlf=false",
    "-c", "core.safecrlf=false",
    "-c", "core.excludesFile=",
    "-c", "core.fsmonitor=false",
    "-c", "core.hooksPath=relic-no-hooks",
    "-c", "advice.detachedHead=false",
    "-c", "protocol.file.allow=always",
    "-c", "feature.manyFiles=false",
} ++ (if (builtin.target.os.tag == .windows) [_][]const u8{
    // Git for Windows defaults to Schannel, which uses the machine trust
    // store even when these fixtures provide a PEM through sslCAInfo.
    "-c", "http.sslBackend=openssl",
} else [_][]const u8{});

/// A scratch repository built by the real `git`.
pub const Repo = struct {
    gpa: Allocator,
    tmp: std.testing.TmpDir,
    /// The working tree's directory.
    dir: Io.Dir,
    /// The `-c` settings every invocation carries. A test may replace this
    /// with a shorter list to let a repository's own config decide.
    defaults: []const []const u8 = &default_settings,
    /// Whether to print what git said when it exits non-zero. A test that
    /// expects the failure — the one that holds `index.lock` while git tries
    /// to take it — turns this off, so a passing run says nothing.
    report_failures: bool = true,
    /// The environment git runs in, when a test needs one of its own — a
    /// fixed commit date, or a `GNUPGHOME` that is not the person's. `null`
    /// is the harness's isolated one; a test building its own starts from
    /// `isolatedEnviron` or passes its map through `isolate`. The test owns
    /// the map and lends it whole, so a helper may set a variable for one
    /// command and take it out again.
    environ: ?*Environ.Map = null,
    /// The scratch home the isolated environment points at: empty, and
    /// removed with the repository. A harness made around a directory the
    /// test owns, rather than by `init`, has none, and its git runs with
    /// `no_home`.
    home: ?std.testing.TmpDir = null,
    /// The isolated environment itself, made by `init`.
    isolated: ?Environ.Map = null,

    /// Make a temporary directory and run `git init` in it.
    ///
    /// Returns `error.SkipZigTest` when there is no usable `git`, so a
    /// machine without one runs the rest of the suite rather than failing.
    pub fn init(gpa: Allocator, io: Io, extra_args: []const []const u8) !Repo {
        try requireGit(gpa, io);
        var tmp = std.testing.tmpDir(.{ .iterate = true });
        errdefer tmp.cleanup();
        var home = std.testing.tmpDir(.{ .iterate = true });
        errdefer home.cleanup();
        const home_path = try home.dir.realPathFileAlloc(io, ".", gpa);
        defer gpa.free(home_path);
        var isolated = try isolatedEnviron(gpa, home_path);
        errdefer isolated.deinit();

        var repo: Repo = .{ .gpa = gpa, .tmp = tmp, .dir = tmp.dir, .home = home, .isolated = isolated };
        if (try freshRepository(io, extra_args)) |fresh| {
            try copyTree(gpa, io, fresh.dir, repo.dir);
            return repo;
        }
        try repo.gitInit(io, extra_args);
        return repo;
    }

    /// `git init -q -b main` with `extra_args`, here.
    fn gitInit(r: *Repo, io: Io, extra_args: []const []const u8) !void {
        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(r.gpa);
        try argv.appendSlice(r.gpa, &.{ "init", "-q", "-b", "main" });
        try argv.appendSlice(r.gpa, extra_args);
        try argv.append(r.gpa, ".");
        try r.exec(io, argv.items);
        // As `isolate` has it for git: a flush of the disk for every loose
        // object is dear, and no test but those of `fsync.zig` asks for it.
        if (builtin.target.os.tag == .windows) try r.setConfig(io, "core.fsyncObjectFiles", "false");
    }

    /// What is synced as nothing sets it, where `init` turned that off.
    pub fn syncByDefault(r: *Repo, io: Io) !void {
        if (builtin.target.os.tag == .windows) try r.exec(io, &.{ "config", "--unset", "core.fsyncObjectFiles" });
    }

    /// A twin of `source`: its working tree and `.git` copied to the byte
    /// into a new temporary directory, with an isolated environment of its
    /// own, for less than building it again takes where every git costs a
    /// process start. What names `source`'s directory by an absolute path —
    /// a submodule's URL — still names it, so `source` outlives the twin.
    /// The copied files are new to the file system, so every index, the
    /// submodules' too, is refreshed, as clean as git left `source`'s, its
    /// conflict stages kept: a refresh that meets one goes on past it.
    ///
    /// The submodules' only where the copy has one checked out, a `.git`
    /// below its top, and by a git of its own each: `git submodule` is still
    /// a shell script, which costs fifteen times another git command on macOS
    /// and starts MSYS's bash on Windows.
    pub fn copyOf(gpa: Allocator, io: Io, source: *const Repo) !Repo {
        var nested: usize = 0;
        var repo = try copied(gpa, io, source, &nested);
        errdefer repo.deinit();
        try repo.refresh(io, nested != 0);
        return repo;
    }

    /// The index refreshed, and under `submodules` that of each submodule
    /// checked out below, for a copy whose files are new to the file system.
    pub fn refresh(r: *Repo, io: Io, submodules: bool) !void {
        try r.exec(io, &.{ "update-index", "-q", "--unmerged", "--refresh" });
        if (submodules) try r.refreshSubmodules(io, ".");
    }

    /// The index of every submodule checked out below `above` refreshed, as
    /// `git submodule foreach --recursive` would have it done, for one git
    /// each and no shell.
    fn refreshSubmodules(r: *Repo, io: Io, above: []const u8) anyerror!void {
        const dir = try r.dir.openDir(io, above, .{});
        defer dir.close(io);
        var opened = try repo_mod.Repository.open(r.gpa, io, dir, .{ .discover = false });
        defer opened.deinit(io);
        var index = try opened.openIndex(io);
        defer index.deinit();
        for (index.items()) |entry| {
            if (entry.mode != .gitlink or entry.stage != 0) continue;
            const path = try r.gpa.print("{s}/{s}", .{ above, entry.path });
            defer r.gpa.free(path);
            const git_dir = try r.gpa.print("{s}/.git", .{path});
            defer r.gpa.free(git_dir);
            r.dir.access(io, git_dir, .{}) catch |err| switch (err) {
                error.FileNotFound => continue,
                else => |e| return e,
            };
            try r.exec(io, &.{ "-C", path, "update-index", "-q", "--unmerged", "--refresh" });
            try r.refreshSubmodules(io, path);
        }
    }

    /// `copyOf` without the refresh: every index's stat data still
    /// `source`'s files', none of which the copy's match, so git and this
    /// package alike read each tracked file again. For a caller that sets
    /// the files' times itself, after which no refresh would hold either.
    pub fn copyOfUnrefreshed(gpa: Allocator, io: Io, source: *const Repo) !Repo {
        var nested: usize = 0;
        return copied(gpa, io, source, &nested);
    }

    /// Make this repository small to copy, for a test that copies it for each
    /// run: its objects in one pack, and git's sample hooks gone.
    pub fn slim(repo: *Repo, io: Io) !void {
        try repo.exec(io, &.{ "repack", "-adq" });
        try repo.dir.deleteTree(io, ".git/hooks");
        try repo.dir.createDir(io, ".git/hooks", .default_dir);
    }

    /// `source` copied to the byte with an isolated environment of its
    /// own, and how many `.git`s below the top it copied.
    fn copied(gpa: Allocator, io: Io, source: *const Repo, nested: *usize) !Repo {
        var tmp = std.testing.tmpDir(.{ .iterate = true });
        errdefer tmp.cleanup();
        var home = std.testing.tmpDir(.{ .iterate = true });
        errdefer home.cleanup();
        const home_path = try home.dir.realPathFileAlloc(io, ".", gpa);
        defer gpa.free(home_path);
        var isolated = try isolatedEnviron(gpa, home_path);
        errdefer isolated.deinit();
        nested.* = try copyTreeCounting(gpa, io, source.dir, tmp.dir);
        return .{ .gpa = gpa, .tmp = tmp, .dir = tmp.dir, .home = home, .isolated = isolated };
    }

    /// `copyOf`, with what reads a file's age reading the copy's as
    /// `source`'s: each file's time under `.git` but the index, which the
    /// refresh writes, as an object's or a pack's that a repack, a prune or
    /// a gc goes by; and the commit dates `source`'s environment fixes. A
    /// fixture built once and copied this way for each side of a comparison
    /// is the fixture built twice, for one process of git's a copy.
    pub fn copyOfDated(gpa: Allocator, io: Io, source: *const Repo) !Repo {
        var repo = try copyOf(gpa, io, source);
        errdefer repo.deinit();
        var from = try source.dir.openDir(io, ".git", .{ .iterate = true });
        defer from.close(io);
        var to = try repo.dir.openDir(io, ".git", .{});
        defer to.close(io);
        var walker = try from.walk(gpa);
        defer walker.deinit();
        while (try walker.next(io)) |entry| {
            if (entry.kind != .file or std.mem.eql(u8, entry.path, "index")) continue;
            const stat = try from.statFile(io, entry.path, .{});
            try fs.setTimestamps(io, to, entry.path, .{ .modify_timestamp = .{ .new = stat.mtime } });
        }
        try repo.takeDates(source);
        return repo;
    }

    /// `copyOf` the repository `build` makes for `args`, which it makes the
    /// first time a test process asks for that one and which is kept to the
    /// process's end: a fixture several tests start from, or several cases of
    /// one, is some dozen processes of git's, and a copy is one for each index.
    /// `build` takes the allocator the kept repository is made with, past
    /// every test's leak check, and then `args`. The dates its environment
    /// fixes are the copy's as well, and what names the kept repository's
    /// directory names the copy's (`moveNames`), so no test meets another's.
    pub fn copyOfKept(gpa: Allocator, io: Io, comptime build: anytype, comptime args: anytype) !Repo {
        const Kept = struct {
            var repo: ?Repo = null;

            fn get() !*const Repo {
                if (repo == null) repo = try @call(.auto, build, .{std.heap.page_allocator} ++ args);
                return &repo.?;
            }
        };
        const source = try Kept.get();
        var nested: usize = 0;
        var repo = try copied(gpa, io, source, &nested);
        errdefer repo.deinit();
        try repo.moveNames(io, source, &repo);
        try repo.refresh(io, nested != 0);
        try repo.takeDates(source);
        return repo;
    }

    /// Every file of this copy outside an object database that names `from`'s
    /// directory by its path (a submodule's or a remote's url, a linked
    /// worktree's `gitdir`, an alternate, a reflog's words) made to name
    /// `to`'s; the two names are as long. An index that names it is refused:
    /// its checksum would be another's.
    pub fn moveNames(r: *Repo, io: Io, from: *const Repo, to: *const Repo) !void {
        var walker = try r.dir.walk(r.gpa);
        defer walker.deinit();
        while (try walker.next(io)) |entry| {
            if (entry.kind != .file or inObjectFile(entry.path)) continue;
            const text = try r.readFile(io, entry.path);
            defer r.gpa.free(text);
            if (std.mem.find(u8, text, &from.tmp.sub_path) == null) continue;
            if (std.mem.eql(u8, entry.basename, "index")) return error.IndexNamesDirectory;
            const own = try std.mem.replaceOwned(u8, r.gpa, text, &from.tmp.sub_path, &to.tmp.sub_path);
            defer r.gpa.free(own);
            try r.dir.writeFile(io, .{ .sub_path = entry.path, .data = own });
        }
    }

    /// Whether `path` is a loose object's or a pack's, which hold no names of
    /// places, unlike `objects/info/alternates`.
    fn inObjectFile(path: []const u8) bool {
        var parts = std.mem.tokenizeAny(u8, path, "/\\");
        while (parts.next()) |part| if (std.mem.eql(u8, part, "objects")) {
            const below = parts.next() orelse return false;
            return !std.mem.eql(u8, below, "info");
        };
        return false;
    }

    /// The commit dates `source`'s environment fixes, fixed in this one's.
    fn takeDates(r: *Repo, source: *const Repo) !void {
        const map = source.isolated orelse return;
        for ([_][]const u8{ "GIT_AUTHOR_DATE", "GIT_COMMITTER_DATE" }) |name| {
            if (map.get(name)) |value| try r.isolated.?.put(name, value);
        }
    }

    /// Remove the directory and release everything.
    pub fn deinit(r: *Repo) void {
        if (r.isolated) |*map| map.deinit();
        if (r.home) |*home| home.cleanup();
        r.tmp.cleanup();
        r.* = undefined;
    }

    /// Run `git` in the repository and return its standard output, which is
    /// the caller's. `args` begins with the subcommand; `git` and the default
    /// settings are prepended. A non-zero exit is `error.GitFailed`.
    pub fn run(r: *Repo, io: Io, args: []const []const u8) ![]u8 {
        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(r.gpa);
        try argv.append(r.gpa, program());
        try argv.appendSlice(r.gpa, r.defaults);
        try argv.appendSlice(r.gpa, args);

        var own: ?Environ.Map = null;
        defer if (own) |*map| map.deinit();
        const environ_map = r.environ orelse if (r.isolated) |*map| map else blk: {
            own = try isolatedEnviron(r.gpa, no_home);
            break :blk &own.?;
        };
        const result = try harness.run(r.gpa, io, .{
            .argv = argv.items,
            .cwd = .{ .dir = r.dir },
            .environ_map = environ_map,
        });
        defer r.gpa.free(result.stderr);
        switch (result.term) {
            .exited => |code| if (code != 0) {
                if (r.report_failures) {
                    std.debug.print("git {s} failed ({d}):\n{s}\n", .{ args[0], code, result.stderr });
                }
                r.gpa.free(result.stdout);
                return error.GitFailed;
            },
            else => {
                // No test means git to end so, whatever it reports.
                std.debug.print("git {s} failed ({any}):\n{s}\n", .{ args[0], result.term, result.stderr });
                r.gpa.free(result.stdout);
                return error.GitFailed;
            },
        }
        return result.stdout;
    }

    /// The environment `run` starts git in: the test's own when it set one,
    /// the isolated one otherwise. For a test that starts git itself, in a
    /// repository `init` made.
    pub fn environMap(r: *const Repo) *const Environ.Map {
        return r.environ orelse &r.isolated.?;
    }

    /// Run `git` with `input` on its standard input and return its standard
    /// output, which is the caller's. A non-zero exit is `error.GitFailed`,
    /// with git's words printed. Like `run`, on the runner's Io
    /// (`fixture_io`), not the test's.
    pub fn runInput(r: *Repo, io: Io, args: []const []const u8, input: []const u8) ![]u8 {
        return r.answer(io, args, input, &.{0});
    }

    /// `runInput` for a command whose exit says something too, as a merge's
    /// 1 says it conflicts: an exit with none of `codes` is
    /// `error.GitFailed`, with git's words printed.
    pub fn answer(r: *Repo, _: Io, args: []const []const u8, input: []const u8, codes: []const u8) ![]u8 {
        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(r.gpa);
        try argv.append(r.gpa, program());
        try argv.appendSlice(r.gpa, r.defaults);
        try argv.appendSlice(r.gpa, args);
        var own: ?Environ.Map = null;
        defer if (own) |*map| map.deinit();
        const environ_map = r.environ orelse if (r.isolated) |*map| map else blk: {
            own = try isolatedEnviron(r.gpa, no_home);
            break :blk &own.?;
        };
        var child = try spawn(r.gpa, fixture_io, .{
            .argv = argv.items,
            .cwd = .{ .dir = r.dir },
            .environ_map = environ_map,
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .pipe,
        });
        defer child.deinit(fixture_io);
        var said = try child.exchange(r.gpa, fixture_io, input, .{ .max_bytes = .literal("256MiB") });
        defer said.deinit();
        const stderr = said.takeStderr();
        defer r.gpa.free(stderr);
        const stdout = said.takeStdout();
        errdefer r.gpa.free(stdout);
        try expectEnd(said.term(), stderr, codes);
        return stdout;
    }

    /// Run `git` and keep what it said, whatever it exits with. A test that
    /// compares what git printed says first how git is to have ended
    /// (`Captured.expectEnd`). A git that a signal ended has answered
    /// nothing, and is `error.GitFailed`.
    pub fn capture(r: *Repo, io: Io, args: []const []const u8) !Captured {
        const result = try r.runToEnd(io, args);
        const code: u8 = switch (result.term) {
            .exited => |c| @truncate(c),
            else => {
                defer r.gpa.free(result.stdout);
                defer r.gpa.free(result.stderr);
                return gitFailed(result.term, result.stderr);
            },
        };
        return .{ .code = code, .stdout = result.stdout, .stderr = result.stderr };
    }

    /// `capture` for a git that a signal may end, as a write to a program
    /// that stopped reading ends it where there are signals: how it ended,
    /// and both streams, the caller's to free with the repository's
    /// allocator.
    pub fn runToEnd(r: *Repo, io: Io, args: []const []const u8) !RunResult {
        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(r.gpa);
        try argv.append(r.gpa, program());
        try argv.appendSlice(r.gpa, r.defaults);
        try argv.appendSlice(r.gpa, args);
        var own: ?Environ.Map = null;
        defer if (own) |*map| map.deinit();
        const environ_map = r.environ orelse if (r.isolated) |*map| map else blk: {
            own = try isolatedEnviron(r.gpa, no_home);
            break :blk &own.?;
        };
        return harness.run(r.gpa, io, .{
            .argv = argv.items,
            .cwd = .{ .dir = r.dir },
            .environ_map = environ_map,
        });
    }

    /// Writes `edits` into the repository's own configuration with relic's
    /// writer, as `git config` writes them: a setting what is under test
    /// reads, for no process start. git reads the file it acts on as it
    /// reads one it wrote itself. Not for a test whose subject is how a
    /// setting is written.
    pub fn configure(r: *Repo, io: Io, edits: []const repo_mod.Repository.ConfigEdit) !void {
        var opened = try repo_mod.Repository.open(r.gpa, io, r.dir, .{ .discover = false });
        defer opened.deinit(io);
        _ = try opened.writeConfig(io, .local, edits, .{});
    }

    /// `git config <name> <value>`, by `configure`.
    pub fn setConfig(r: *Repo, io: Io, name: []const u8, value: []const u8) !void {
        try r.configure(io, &.{.{ .set = .{ .name = name, .value = value } }});
    }

    /// `git remote add <name> <url>`, by `configure`: the remote's URL and
    /// the refspec git gives it, written as git writes them.
    pub fn addRemote(r: *Repo, io: Io, name: []const u8, url: []const u8) !void {
        var key_buf: [256]u8 = undefined;
        var refspec_buf: [512]u8 = undefined;
        const fetch_key = try std.mem.print((&key_buf), "remote.{s}.fetch", .{name});
        const url_key = try std.mem.print(key_buf[fetch_key.len..], "remote.{s}.url", .{name});
        const refspec = try std.mem.print((&refspec_buf), "+refs/heads/*:refs/remotes/{s}/*", .{name});
        try r.configure(io, &.{
            .{ .set = .{ .name = url_key, .value = url } },
            .{ .set = .{ .name = fetch_key, .value = refspec } },
        });
    }

    /// Run `git` and discard its output.
    pub fn exec(r: *Repo, io: Io, args: []const []const u8) !void {
        const out = try r.run(io, args);
        r.gpa.free(out);
    }

    /// Run `git` and return its output with the trailing newline removed.
    pub fn line(r: *Repo, io: Io, args: []const []const u8) ![]u8 {
        const out = try r.run(io, args);
        defer r.gpa.free(out);
        var end = out.len;
        while (end > 0 and (out[end - 1] == '\n' or out[end - 1] == '\r')) end -= 1;
        return r.gpa.dupe(u8, out[0..end]);
    }

    /// Write a file in the working tree, making the directories it needs.
    pub fn writeFile(r: *Repo, io: Io, path: []const u8, bytes: []const u8) !void {
        if (std.Io.Dir.path.dirname(path)) |parent| try r.dir.createDirPath(io, parent);
        try r.dir.writeFile(io, .{ .sub_path = path, .data = bytes });
    }

    /// The `.git` directory, opened. The caller closes it.
    pub fn gitDir(r: *Repo, io: Io) !Io.Dir {
        return r.dir.openDir(io, ".git", .{ .iterate = true });
    }

    /// The whole of a file in the repository, as the caller's bytes.
    pub fn readFile(r: *Repo, io: Io, path: []const u8) ![]u8 {
        return r.dir.readFileAlloc(io, path, r.gpa, .limited(64 << 20));
    }

    /// `readFile`, or `null` for a file that is not there.
    pub fn readOptional(r: *Repo, io: Io, path: []const u8) !?[]u8 {
        return r.readFile(io, path) catch |err| switch (err) {
            error.FileNotFound => null,
            else => |e| return e,
        };
    }
};

/// A repository `git init` made with some arguments, kept for the test
/// process: each `Repo.init` with the same arguments copies it rather than
/// starting git. What init writes depends on its arguments and the file
/// system it probes, the same for every scratch directory, and on nothing
/// in the environment: `init` runs in the isolated one. Built on the page
/// allocator, past every test's leak check. Tests run one at a time in the
/// process.
const Fresh = struct {
    args: []const []const u8,
    repo: Repo,
};

var fresh_repositories: std.ArrayList(Fresh) = .empty;

/// The repository `git init` makes with `extra_args`, made on first use;
/// null where an argument may name a path, which a copy would name too.
fn freshRepository(io: Io, extra_args: []const []const u8) !?*const Repo {
    for (extra_args) |arg| {
        if (!std.mem.startsWith(u8, arg, "--")) return null;
        if (std.mem.findAny(u8, arg, "/\\") != null) return null;
    }
    found: for (fresh_repositories.items) |*fresh| {
        if (fresh.args.len != extra_args.len) continue;
        for (fresh.args, extra_args) |a, b| if (!std.mem.eql(u8, a, b)) continue :found;
        return &fresh.repo;
    }
    const gpa = std.heap.page_allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    errdefer tmp.cleanup();
    var repo: Repo = .{ .gpa = gpa, .tmp = tmp, .dir = tmp.dir };
    try repo.gitInit(io, extra_args);
    const args = try gpa.alloc([]const u8, extra_args.len);
    for (args, extra_args) |*to, from| to.* = try gpa.dupe(u8, from);
    try fresh_repositories.append(gpa, .{ .args = args, .repo = repo });
    return &fresh_repositories.items[fresh_repositories.items.len - 1].repo;
}

/// `default_settings` without `core.autocrlf=false`, for a test that sets
/// it in the repository's own config, where the library reads it.
pub const settings_without_autocrlf = settingsWithout("core.autocrlf=false");

/// `default_settings` without `core.hooksPath=relic-no-hooks`, for a test
/// whose git runs the repository's own hooks, its submodules' included.
pub const settings_with_hooks = settingsWithout("core.hooksPath=relic-no-hooks");

/// `default_settings` less the one `-c` pair whose value is `setting`.
fn settingsWithout(comptime setting: []const u8) [default_settings.len - 2][]const u8 {
    const all = default_settings;
    var out: [all.len - 2][]const u8 = undefined;
    var n: usize = 0;
    var i: usize = 0;
    while (i < all.len) : (i += 2) {
        if (std.mem.eql(u8, all[i + 1], setting)) continue;
        out[n] = all[i];
        out[n + 1] = all[i + 1];
        n += 2;
    }
    return out;
}

/// What a `git` that may fail said: its exit code and both streams,
/// the caller's.
pub const Captured = struct {
    code: u8,
    stdout: []u8,
    stderr: []u8,

    /// `expectEnd`, of this run.
    pub fn expectEnd(c: Captured, codes: []const u8) error{GitFailed}!void {
        return harness.expectEnd(.{ .exited = c.code }, c.stderr, codes);
    }

    /// Release both streams.
    pub fn deinit(c: *Captured, gpa: Allocator) void {
        gpa.free(c.stdout);
        gpa.free(c.stderr);
        c.* = undefined;
    }
};

/// A home that does not exist, for an environment built where there is no
/// directory to spare. git reads nothing from it and can write nothing to
/// it, which is what isolation asks.
pub const no_home = if (builtin.target.os.tag == .windows) "C:\\relic-test-no-home" else "/nonexistent/relic-test-home";

/// The variables `isolate` removes besides every `GIT_*` one: the agents
/// that hold a person's keys, the programs that would ask them for a
/// password, the settings that move git's own config elsewhere, and the
/// proxies a person's network goes through. Each is compared without case,
/// as curl reads `http_proxy` and `HTTPS_PROXY` alike: left in, a fixture's
/// fetch from its own server on 127.0.0.1 went to the person's proxy, and
/// failed where that proxy is not there. `unreachableProxies` puts the
/// tests' own in their place.
const personal_variables = [_][]const u8{
    "SSH_AUTH_SOCK",
    "SSH_AGENT_PID",
    "SSH_ASKPASS",
    "SSH_ASKPASS_REQUIRE",
    "GPG_AGENT_INFO",
    "GPG_TTY",
    "GNUPGHOME",
    "XDG_CONFIG_HOME",
    "EMAIL",
    "HTTP_PROXY",
    "HTTPS_PROXY",
    "ALL_PROXY",
    "NO_PROXY",
};

/// The date every git a test starts commits, tags and logs with, unless the
/// test sets its own: `fixture_date` seconds past the epoch, UTC.
pub const fixture_date: i64 = 1_700_000_000;

/// Make `map` an environment no setting of the person's reaches: every
/// `GIT_*` variable and every entry of `personal_variables` removed, the
/// proxies `unreachableProxies` names in their place, `HOME` set to
/// `home`, the global config read from `home` alone, the system config not
/// read at all, no terminal prompt, nothing synced (as git's own tests have
/// it, `t/test-lib.sh`), no repository looked for
/// above `testsRoot` (`noRepositoryAboveTests`), and git's author and
/// committer dates fixed at `fixture_date`, and the tests' locale in place
/// of the person's (`fixLocale`). What else the map holds — `PATH`, a test's
/// own additions made afterwards — stays.
///
/// The dates are part of every commit's name. Left to the clock, a fixture
/// gets new names on every run, and with them a new order in every hash
/// table keyed by name: a test whose counts depend on that order passes or
/// fails by the second it ran in.
pub fn isolate(map: *Environ.Map, home: []const u8) !void {
    var i = map.count();
    while (i > 0) {
        i -= 1;
        const key = map.keys()[i];
        const personal = for (personal_variables) |name| {
            if (std.ascii.eqlIgnoreCase(key, name)) break true;
        } else false;
        if (personal or (key.len >= 4 and std.ascii.eqlIgnoreCase(key[0..4], "GIT_"))) {
            _ = map.swapRemove(key);
        }
    }
    try unreachableProxies(map);
    try map.put("HOME", home);
    var global_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const sep = if (builtin.target.os.tag == .windows) "\\" else "/";
    try map.put("GIT_CONFIG_GLOBAL", try std.mem.print(&global_buf, "{s}" ++ sep ++ ".gitconfig", .{home}));
    try map.put("GIT_CONFIG_NOSYSTEM", "1");
    try map.put("GIT_TERMINAL_PROMPT", "0");
    try map.put("GIT_TEST_FSYNC", "0");
    try noRepositoryAboveTests(map);
    try fixLocale(map);
    try setDate(map, fixture_date);
}

/// Every program a test starts speaks English and sorts by bytes, whoever
/// runs the suite: git translates what it says, and what it writes into a
/// rebase's message files. The characters stay UTF-8, which git's grep and
/// `gpg` go by. `LANGUAGE` goes too, which GNU gettext puts before the rest.
pub fn fixLocale(map: *Environ.Map) !void {
    _ = map.swapRemove("LANGUAGE");
    try map.put("LC_ALL", "C.UTF-8");
}

/// The proxy every program a test starts is given: one that is not there.
pub const dead_proxy = "http://127.0.0.1:9";

/// Where the tests' own servers are, which the programs reach directly.
pub const loopback = "127.0.0.1,localhost,::1";

/// Nothing a test starts reaches past the machine: its proxies, for http,
/// https and everything else, are `dead_proxy`, gone around only for
/// `loopback`. A request no test meant to send elsewhere is refused at
/// once, naming 127.0.0.1:9, instead of reaching the world, or waiting on
/// it. Set in lower case, which curl reads for each, and git-lfs, as Go,
/// where the upper case is unset, as here. A test of proxies starts from
/// `withoutProxies` and sets its own.
pub fn unreachableProxies(map: *Environ.Map) !void {
    withoutProxies(map);
    for ([_][]const u8{ "http_proxy", "https_proxy", "all_proxy" }) |name| try map.put(name, dead_proxy);
    try map.put("no_proxy", loopback);
}

/// `map` with no proxy setting at all, in either case.
pub fn withoutProxies(map: *Environ.Map) void {
    var i = map.count();
    while (i > 0) {
        i -= 1;
        const key = map.keys()[i];
        for ([_][]const u8{ "http_proxy", "https_proxy", "all_proxy", "no_proxy" }) |name| {
            if (std.ascii.eqlIgnoreCase(key, name)) {
                _ = map.swapRemove(key);
                break;
            }
        }
    }
}

/// Keep git from looking for a repository above `testsRoot`, for an
/// environment `isolate` does not make: every test's directories live
/// under it, inside the checkout the suite runs from, and git looking
/// upwards from one would find that checkout: its configuration, or, where
/// a `.git` file above names nothing or the checkout is another user's, a
/// refusal.
pub fn noRepositoryAboveTests(map: *Environ.Map) !void {
    var root_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    try map.put("GIT_CEILING_DIRECTORIES", try testsRoot(&root_buf));
}

/// Where `std.testing.tmpDir` makes every test's directories,
/// `.zig-cache/tmp`, absolute, in `buffer`: a place git can start in
/// that holds no repository, for a run with no directory of its own.
pub fn testsRoot(buffer: []u8) ![]const u8 {
    const io = std.testing.io;
    var root = try Io.Dir.cwd().createDirPathOpen(io, ".zig-cache/tmp", .{});
    defer root.close(io);
    return buffer[0..try root.realPath(io, buffer)];
}

/// A home for gpg of a test's own, under the build's `gnupg-fixture-root`.
/// The default is `/tmp` (`.zig-cache/gpg` on Windows), short from any
/// checkout: gpg-agent's sockets are made in the home, and a socket path
/// past 104 bytes (macOS) or 108 (Linux) cannot be bound. Each home is
/// named `relic-gpg-` and a random suffix, with private permissions where
/// available, and `deinit` removes it after its daemons have stopped. The
/// environment `isolate` supplies carries nothing of the person's.
pub const GnupgHome = struct {
    gpa: Allocator,
    name: []u8,
    /// `name` as `GNUPGHOME` gives it to the `gpg` on the path: see
    /// `environValue`. `name` itself where the forms agree.
    value: []u8,

    /// Make one private scratch home for GnuPG.
    pub fn init(gpa: Allocator, io: Io) !GnupgHome {
        var random_bytes: [12]u8 = undefined;
        io.random(&random_bytes);
        const prefix = "relic-gpg-";
        var name: [prefix.len + 16]u8 = undefined;
        @memcpy(name[0..prefix.len], prefix);
        _ = std.base64.url_safe_no_pad.Encoder.encode(name[prefix.len..], &random_bytes);
        const fixture_root = try gnupgFixtureRoot(gpa);
        defer gpa.free(fixture_root);
        // The root is made when missing; one that is there may be a link
        // (macOS's `/tmp`), which making a path through would refuse.
        const root = Io.Dir.cwd().realPathFileAlloc(io, fixture_root, gpa) catch |err| switch (err) {
            error.FileNotFound => made: {
                try Io.Dir.cwd().createDirPath(io, fixture_root);
                break :made try Io.Dir.cwd().realPathFileAlloc(io, fixture_root, gpa);
            },
            else => |e| return e,
        };
        defer gpa.free(root);
        const home_path = try std.Io.Dir.path.join(gpa, &.{ root, &name });
        std.debug.assert(std.Io.Dir.path.isAbsolute(home_path));
        errdefer gpa.free(home_path);
        try Io.Dir.createDirAbsolute(io, home_path, if (builtin.target.os.tag == .windows) .default_dir else .fromMode(0o700));
        const value = if (builtin.target.os.tag == .windows and try gpgNamesHomesAsMsys(gpa, io)) try msysPath(gpa, home_path) else try gpa.dupe(u8, home_path);
        return .{ .gpa = gpa, .name = home_path, .value = value };
    }

    /// Absolute path to the scratch home.
    pub fn path(home: *const GnupgHome) []const u8 {
        return home.name;
    }

    /// The home as `GNUPGHOME` is to name it to the `gpg` on the path.
    /// Git for Windows' gpg is an MSYS program, which takes a home that
    /// does not start with `/` as relative to where it runs, so it is
    /// given `D:\a\b` as `/d/a/b`, the form git's test suite gives it from
    /// its shell's `$(pwd)`; elsewhere, and to a gpg of Windows' own, the
    /// path as it is.
    pub fn environValue(home: *const GnupgHome) []const u8 {
        return home.value;
    }

    /// Remove the scratch home after its GnuPG daemons have stopped.
    pub fn deinit(home: *GnupgHome, io: Io) void {
        Io.Dir.cwd().deleteTree(io, home.path()) catch {};
        home.gpa.free(home.name);
        home.gpa.free(home.value);
        home.* = undefined;
    }
};

/// Whether the `gpg` on the path names its homes as MSYS paths, as
/// Git for Windows' does: the home `gpg --version` reports starts with
/// `/`. `false` when there is no gpg to ask.
fn gpgNamesHomesAsMsys(gpa: Allocator, io: Io) !bool {
    var environ = try programEnviron(gpa);
    defer environ.deinit();
    const result = run(gpa, io, .{ .argv = &.{ "gpg", "--version" }, .environ_map = &environ }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return false,
    };
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);
    var lines = std.mem.tokenizeAny(u8, result.stdout, "\r\n");
    while (lines.next()) |line| {
        const home = std.mem.cutPrefix(u8, line, "Home: ") orelse continue;
        return home.len != 0 and home[0] == '/';
    }
    return false;
}

/// `D:\a\b` as MSYS names it: `/d/a/b`. Anything without a drive is
/// only turned to `/`.
fn msysPath(gpa: Allocator, windows_path: []const u8) Allocator.Error![]u8 {
    const drive = windows_path.len >= 2 and windows_path[1] == ':' and std.ascii.isAlphabetic(windows_path[0]);
    const out = if (drive)
        try std.mem.concat(gpa, u8, &.{ "/", &.{std.ascii.toLower(windows_path[0])}, windows_path[2..] })
    else
        try gpa.dupe(u8, windows_path);
    std.mem.replaceScalar(u8, out, '\\', '/');
    return out;
}

test "a Windows path is named as MSYS names it" {
    const gpa = std.testing.allocator;
    for ([_][2][]const u8{ .{ "D:\\a\\relic\\gpg", "/d/a/relic/gpg" }, .{ "c:/x/y", "/c/x/y" }, .{ "\\\\server\\share", "//server/share" } }) |case| {
        const got = try msysPath(gpa, case[0]);
        defer gpa.free(got);
        try std.testing.expectEqualStrings(case[1], got);
    }
}

/// What Windows itself needs in the environment of a program it starts, and
/// a person does not set: `SystemRoot`, without which Winsock cannot load,
/// so that git's curl, started with nothing but `PATH`, cannot open a socket
/// and reports every server as one it could not connect to; `ProgramData`,
/// without which Windows' OpenSSH exits 255 before a word; and `TEMP`, where
/// git for Windows makes its temporary files (its `TMPDIR`), without which
/// git cannot sign a push certificate with an SSH key.
const windows_system_variables = [_][]const u8{ "SystemRoot", "ProgramData", "TEMP" };

/// Carry `windows_system_variables` over from the test's own environment
/// into `map`, on Windows. Elsewhere there are none.
pub fn keepSystemVariables(gpa: Allocator, map: *Environ.Map) !void {
    if (builtin.target.os.tag != .windows) return;
    for (windows_system_variables) |name| {
        const value = std.testing.environ.getAlloc(gpa, name) catch continue;
        defer gpa.free(value);
        try map.put(name, value);
    }
}

/// Keep git from looking for a repository above `dir`, an absolute path:
/// `dir` alone, for a test whose repository must be there or nowhere.
/// Above `testsRoot`, `noRepositoryAboveTests` already keeps git from
/// looking.
pub fn noRepositoryAbove(map: *Environ.Map, dir: []const u8) !void {
    try map.put("GIT_CEILING_DIRECTORIES", std.Io.Dir.path.dirname(dir) orelse dir);
}

/// What the tests' run hands them as `name` (`--preflight-env=NAME=PATH`,
/// absolute as preflight's runner makes it), copied into `buffer`; null
/// where the run hands no such name. The suite's helper programs come so
/// (`testing/helpers.zig`): this file is the one that reads the tests'
/// environment.
pub fn runGiven(name: []const u8, buffer: []u8) ?[]const u8 {
    var env = std.testing.environ.createMap(std.heap.page_allocator) catch |err|
        std.debug.panic("the tests' environment cannot be read: {t}", .{err});
    defer env.deinit();
    const value = env.get(name) orelse return null;
    if (value.len > buffer.len) std.debug.panic("{s}: the path is longer than a path can be", .{name});
    @memcpy(buffer[0..value.len], value);
    return buffer[0..value.len];
}

/// The checkout the tests run from, absolute: build.zig hands it to the
/// run (`--preflight-env=RELIC_CHECKOUT=.`) and preflight's runner makes it
/// absolute where the run starts, on the machine that runs it. A path baked
/// into the binary is the compiling machine's, which a job that runs another
/// job's compile (macOS ReleaseSafe, compiled on Linux) does not have. Read
/// on first use and kept for the rest of the run.
pub fn checkout() []const u8 {
    if (checkout_state.load(.acquire) != 2) {
        if (checkout_state.cmpxchgStrong(0, 1, .acquire, .monotonic) == null) {
            const value = runGiven("RELIC_CHECKOUT", &checkout_buffer) orelse
                std.debug.panic("RELIC_CHECKOUT is not in the tests' environment: build.zig hands it to the tests' run (--preflight-env), which preflight's runner reads", .{});
            if (!std.Io.Dir.path.isAbsolute(value)) std.debug.panic("RELIC_CHECKOUT: {s} is not absolute, as preflight's runner makes it", .{value});
            checkout_len = value.len;
            checkout_state.store(2, .release);
        } else while (checkout_state.load(.acquire) != 2) std.atomic.spinLoopHint();
    }
    return checkout_buffer[0..checkout_len];
}
/// The root GnuPG's test homes go under, caller-owned: the build's
/// `-Dgnupg-fixture-root`, a relative one under the checkout.
pub fn gnupgFixtureRoot(gpa: Allocator) ![]u8 {
    const root = build_options.gnupg_fixture_root;
    if (std.Io.Dir.path.isAbsolute(root)) return gpa.dupe(u8, root);
    return std.Io.Dir.path.join(gpa, &.{ checkout(), root });
}

/// Unread, being read, read.
var checkout_state: std.atomic.Value(u8) = .init(0);
var checkout_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
var checkout_len: usize = 0;

/// The test process's environment, isolated: see `isolate`, with `PATH`
/// as `searchPath` makes it.
pub fn isolatedEnviron(gpa: Allocator, home: []const u8) !Environ.Map {
    var map = try std.testing.environ.createMap(gpa);
    errdefer map.deinit();
    const path = try searchPath(gpa);
    defer gpa.free(path);
    try map.put("PATH", path);
    try isolate(&map, home);
    return map;
}

//=====================================================================
// The tools on a hosted runner, as git_release.zig finds them.
//=====================================================================

pub const HostedGit = git_release.Hosted;

/// Which git this hosted job runs; `null` off a hosted runner.
pub fn hostedGit() ?HostedGit {
    return git_release.hosted(std.testing.allocator, std.testing.environ);
}

/// Whether the tests run in a hosted job, where a missing git or git-lfs
/// fails by name rather than skipping.
pub fn hostedJob() bool {
    return git_release.hostedJob(std.testing.allocator, std.testing.environ);
}

/// The `PATH` every program the suite starts sees: the test process's own,
/// which on a hosted job holds preflight's held git first and relic's
/// git-lfs (or a compatibility job's git). The caller frees it.
/// `error.SkipZigTest` where there is no `PATH`.
pub fn searchPath(gpa: Allocator) ![]u8 {
    return std.testing.environ.getAlloc(gpa, "PATH") catch return error.SkipZigTest;
}

/// Whether a missing gpg, gpgconf or ssh-keygen fails the run rather than
/// skipping the test: on a Linux hosted job, which installs them, or with `RELIC_REQUIRE_SIGNERS` set on a machine
/// that has them, so a signing test cannot pass there by never running.
pub fn signersRequired() bool {
    if (hostedGit() != null and builtin.target.os.tag == .linux) return true;
    const value = std.testing.environ.getAlloc(std.testing.allocator, "RELIC_REQUIRE_SIGNERS") catch return false;
    defer std.testing.allocator.free(value);
    return value.len > 0 and !std.mem.eql(u8, value, "0");
}

/// Run one of the programs `signersRequired` speaks of. One that is not
/// installed is `error.SkipZigTest`, or `error.SignerMissing` where it has
/// to be; one that fails is `error.ProgramFailed`, its words printed. The
/// output is the caller's.
pub fn runSigner(gpa: Allocator, io: Io, options: RunOptions) ![]u8 {
    const result = run(gpa, io, options) catch |err| switch (err) {
        error.FileNotFound => return if (signersRequired()) error.SignerMissing else error.SkipZigTest,
        else => |e| return e,
    };
    defer gpa.free(result.stderr);
    switch (result.term) {
        .exited => |code| if (code == 0) return result.stdout,
        else => {},
    }
    std.debug.print("{s} failed:\n{s}\n", .{ options.argv[0], result.stderr });
    gpa.free(result.stdout);
    return error.ProgramFailed;
}

/// The git a test starts itself, with `std.process`: Zig looks a bare name
/// up in this process's own `PATH`, never in the child's, so on a hosted
/// job preflight's held git is named by its path (`PREFLIGHT_GIT`).
/// Elsewhere it is `git`, found as `searchPath` would find it. Found once;
/// the build has asked it for its release before the tests run
/// (testing/held_git.zig).
pub fn program() []const u8 {
    if (program_state.load(.acquire) != 2) {
        if (program_state.cmpxchgStrong(0, 1, .acquire, .monotonic) == null) {
            var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
            defer arena.deinit();
            const found = git_release.program(arena.allocator(), std.testing.environ);
            if (found.len <= program_buffer.len) {
                @memcpy(program_buffer[0..found.len], found);
                program_name = program_buffer[0..found.len];
            }
            git_version = probeVersion(program_name);
            program_state.store(2, .release);
        } else while (program_state.load(.acquire) != 2) std.atomic.spinLoopHint();
    }
    return program_name;
}

var program_state: std.atomic.Value(u8) = .init(0);
var program_buffer: [Io.Dir.max_path_bytes]u8 = undefined;
var program_name: []const u8 = "git";
/// The release of the git `program` found, `null` when there is none; one
/// whose `--version` names no release reads as 0.0.0.
var git_version: ?git_release.Version = null;

fn probeVersion(name: []const u8) ?git_release.Version {
    const gpa = std.testing.allocator;
    var env = isolatedEnviron(gpa, no_home) catch return null;
    defer env.deinit();
    const result = run(gpa, std.testing.io, .{ .argv = &.{ name, "--version" }, .environ_map = &env }) catch return null;
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);
    switch (result.term) {
        .exited => |code| if (code != 0) return null,
        else => return null,
    }
    return git_release.parse(result.stdout) orelse .{ .major = 0, .minor = 0, .patch = 0 };
}

/// The environment a program the library starts runs in during a test: the
/// machine's `PATH` and what Windows needs (`keepSystemVariables`),
/// isolated as `isolate` isolates git, and nothing else, so no setting of
/// the person's reaches it. `error.SkipZigTest` where there is no `PATH`.
pub fn programEnviron(gpa: Allocator) !std.process.Environ.Map {
    var map: std.process.Environ.Map = .init(gpa);
    errdefer map.deinit();
    const path = try searchPath(gpa);
    defer gpa.free(path);
    try map.put("PATH", path);
    try keepSystemVariables(gpa, &map);
    try isolate(&map, no_home);
    return map;
}

/// Start a program from a test. Its environment is the test's to make
/// (`isolatedEnviron`, `programEnviron`, `isolate`, or a map of its own):
/// a child left to inherit the test process's would find the person's git,
/// gpg and ssh settings, so it is refused with `error.InheritedEnvironment`.
/// The suite starts its children only here (`ci/layers.zig`), through
/// conduit, as the library starts its own: one way to start a program, and a
/// child given its three standard streams and nothing else of the test
/// process's. A child std's spawn starts on Darwin is handed any descriptor
/// without close-on-exec, and every socket the process opens has none for a
/// moment after it is made: a `git credential-cache--daemon` a test's git
/// left running kept an LFS test's client socket, and the server waited on
/// it for as long as the daemon lived.
pub fn spawn(gpa: Allocator, io: Io, options: SpawnOptions) (conduit.Child.SpawnError || Io.Dir.RealPathError || error{InheritedEnvironment})!conduit.Child {
    const environ = options.environ_map orelse return error.InheritedEnvironment;
    var cwd_buffer: [Io.Dir.max_path_bytes]u8 = undefined;
    const cwd: ?[]const u8 = switch (options.cwd) {
        .inherit => null,
        .path => |path| path,
        .dir => |dir| cwd_buffer[0..try dir.realPath(io, &cwd_buffer)],
    };
    return conduit.Child.spawn(gpa, io, .{
        .argv = options.argv,
        .cwd = cwd,
        .environ = environ,
        .stdio = .{ .streams = .{
            .stdin = options.stdin.stream(),
            .stdout = options.stdout.stream(),
            .stderr = options.stderr.stream(),
        } },
    });
}

/// What `spawn` starts: the program, where, in what environment (one the
/// test made; `null` is refused), and its three streams.
pub const SpawnOptions = struct {
    argv: []const []const u8,
    cwd: Cwd = .inherit,
    environ_map: ?*const Environ.Map,
    stdin: Stream = .ignore,
    stdout: Stream = .inherit,
    stderr: Stream = .inherit,

    pub const Cwd = union(enum) { inherit, dir: Io.Dir, path: []const u8 };

    pub const Stream = union(enum) {
        inherit,
        ignore,
        pipe,
        /// The test's own file, where it stands: child and test write it on
        /// from one place.
        file: Io.File,

        fn stream(s: Stream) conduit.Child.Stream {
            return switch (s) {
                .inherit => .inherit,
                .ignore => .ignore,
                .pipe => .pipe,
                .file => |file| .{ .file = .of(file) },
            };
        }
    };
};

/// What `run` starts; its output is collected.
pub const RunOptions = struct {
    argv: []const []const u8,
    cwd: SpawnOptions.Cwd = .inherit,
    environ_map: ?*const Environ.Map,
};

/// That git ended as the test expects it to: by an exit of its own, with one
/// of `codes`. Any other end is git's failure and not a difference of relic's:
/// the test says so, with git's words, before it compares what git printed.
pub fn expectEnd(term: conduit.Child.Term, stderr: []const u8, codes: []const u8) error{GitFailed}!void {
    switch (term) {
        .exited => |ended| for (codes) |code| if (ended == code) return,
        else => {},
    }
    return gitFailed(term, stderr);
}

/// `expectEnd` for a git that is to refuse: any exit of its own but zero.
pub fn expectRefusal(term: conduit.Child.Term, stderr: []const u8) error{GitFailed}!void {
    switch (term) {
        .exited => |ended| if (ended != 0) return,
        else => {},
    }
    return gitFailed(term, stderr);
}

/// `expectRefusal` for a git that an assertion of its own may stop: SIGABRT ends it where there are
/// signals, an exit of its own where there are none. Any other signal is git's failure.
pub fn expectStopped(term: conduit.Child.Term, stderr: []const u8) error{GitFailed}!void {
    switch (term) {
        .signal => |signal| if (signal == .ABRT) return,
        else => {},
    }
    return expectRefusal(term, stderr);
}

fn gitFailed(term: conduit.Child.Term, stderr: []const u8) error{GitFailed} {
    std.debug.print("git failed ({any}), where the test expects another end of it. It said:\n{s}\n", .{ term, stderr });
    return error.GitFailed;
}

/// How a program `run` started ended, and what it wrote, both the caller's
/// to free with the allocator `run` was given.
pub const RunResult = struct {
    term: conduit.Child.Term,
    stdout: []u8,
    stderr: []u8,
};

/// The Io a fixture's program runs on, whatever Io the test hands the
/// harness: the test runner's. A test that limits its own Io (no second
/// task, faults planted in it) limits relic, the code under test, and not
/// the git that sets its repositories up; conduit reads a child's two
/// streams on tasks where it has no exit handle to watch (Windows), so a
/// fixture run on an Io without them would fail before the test began.
const fixture_io = std.testing.io;

/// `spawn`, run to its end with its output kept, on `fixture_io`: the Io a
/// test hands it is the test's, and its limits are not the fixture's.
pub fn run(gpa: Allocator, _: Io, options: RunOptions) !RunResult {
    var child = try spawn(gpa, fixture_io, .{
        .argv = options.argv,
        .cwd = options.cwd,
        .environ_map = options.environ_map,
        .stdout = .pipe,
        .stderr = .pipe,
    });
    defer child.deinit(fixture_io);
    var said = try child.output(gpa, fixture_io, .{ .max_bytes = .literal("256MiB") });
    defer said.deinit();
    return .{ .term = said.term(), .stdout = said.takeStdout(), .stderr = said.takeStderr() };
}

/// Install a native hook fixture with `action` and `data` as its sidecar
/// description. Git and relic run the same executable under the hook name.
pub fn fixtureHook(gpa: Allocator, io: Io, dir: Io.Dir, path: []const u8, action: []const u8, data: []const u8) !void {
    if (std.Io.Dir.path.dirname(path)) |parent| try dir.createDirPath(io, parent);
    const executable = if (builtin.target.os.tag == .windows) try gpa.print("{s}.exe", .{path}) else try gpa.dupe(u8, path);
    defer gpa.free(executable);
    try Io.Dir.cwd().copyFile(suite.path(.hook_fixture), dir, executable, io, .{});
    if (builtin.target.os.tag != .windows) {
        const file = try dir.openFile(io, executable, .{});
        defer file.close(io);
        try file.setPermissions(io, .fromMode(0o755));
    }
    const sidecar = try gpa.print("{s}.fixture", .{executable});
    defer gpa.free(sidecar);
    const description = try gpa.print("{s}\n{s}", .{ action, data });
    defer gpa.free(description);
    try dir.writeFile(io, .{ .sub_path = sidecar, .data = description });
}

/// The blob `<lead><n>` and a newline, in `buffer`, of the first `n` whose
/// SHA-1 name begins with `digits`: a second object for an abbreviation.
/// Four digits take 65,536 tries on average; 64 times that is an error.
pub fn textNamed(buffer: []u8, lead: []const u8, digits: []const u8) ![]const u8 {
    for (0..1 << 22) |n| {
        const text = try std.mem.print(buffer, "{s}{d}\n", .{ lead, n });
        if (hash.Hasher.object(.sha1, "blob", text).startsWithHex(digits)) return text;
    }
    return error.NoSuchName;
}

/// A shell command naming one fixture executable and its fixed arguments.
/// Git runs configured filter and helper commands through `sh` on every OS.
pub fn fixtureCommand(gpa: Allocator, executable: []const u8, arguments: []const u8) ![]u8 {
    const path = try gpa.dupe(u8, executable);
    defer gpa.free(path);
    if (builtin.target.os.tag == .windows) std.mem.replaceScalar(u8, path, '\\', '/');
    var command: std.ArrayList(u8) = .empty;
    errdefer command.deinit(gpa);
    try command.append(gpa, '\'');
    for (path) |byte| {
        if (byte == '\'') {
            try command.appendSlice(gpa, "'\\''");
        } else try command.append(gpa, byte);
    }
    try command.appendSlice(gpa, "' ");
    try command.appendSlice(gpa, arguments);
    return command.toOwnedSlice(gpa);
}

/// An isolated environment, as `isolatedEnviron` makes with no home, with
/// both of git's dates fixed at `secs` seconds past the epoch, UTC, for
/// `Repo.environ`. The caller releases it.
pub fn datedEnv(gpa: Allocator, secs: i64) !Environ.Map {
    var map = try isolatedEnviron(gpa, no_home);
    errdefer map.deinit();
    try setDate(&map, secs);
    return map;
}

/// Move both of git's dates in an environment made by `datedEnv` or
/// `isolate`.
pub fn setDate(map: *Environ.Map, secs: i64) !void {
    var buf: [64]u8 = undefined;
    const text = try std.mem.print(&buf, "{d} +0000", .{secs});
    try map.put("GIT_AUTHOR_DATE", text);
    try map.put("GIT_COMMITTER_DATE", text);
}

/// How many cases a random parity corpus runs: every one, or an eighth of
/// them under ThreadSanitizer, whose every allocation records a stack and
/// which is there to check threads, not the corpora's answers. The full
/// count runs in every other build.
pub fn corpusCases(full: usize) usize {
    return if (builtin.sanitize_thread) @max(2, full / 8) else full;
}

/// Every directory, file and symbolic link under `from` copied to the same
/// path under `to`, the same to the byte: a twin of a tree git built, for
/// less than building it again takes. A link is copied as the link, its
/// target as it is written and not followed. A tree with anything else in
/// it is refused. The sample hooks `git init` writes, fourteen files that
/// nothing runs, are left out.
pub fn copyTree(gpa: Allocator, io: Io, from: Io.Dir, to: Io.Dir) !void {
    _ = try copyTreeCounting(gpa, io, from, to);
}

/// Whether `copyTree` copies the repository at `dir` whole, as git left it:
/// nothing but directories, files and links in it, and nothing that names
/// the repository's directory by its absolute path, as a linked worktree's
/// files do and a link may.
pub fn copiesWhole(gpa: Allocator, io: Io, dir: Io.Dir) !bool {
    var walker = try dir.walk(gpa);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        switch (entry.kind) {
            .directory => if (std.mem.eql(u8, entry.path, ".git" ++ std.Io.Dir.path.sep_str ++ "worktrees")) return false,
            .file => {},
            .sym_link => {
                var target: [Io.Dir.max_path_bytes]u8 = undefined;
                if (std.Io.Dir.path.isAbsolute(target[0..try dir.readLink(io, entry.path, &target)])) return false;
            },
            else => return false,
        }
    }
    return true;
}

/// `copyTree`, and how many `.git`s, a checked-out submodule's file or
/// directory, it copied below the top.
fn copyTreeCounting(gpa: Allocator, io: Io, from: Io.Dir, to: Io.Dir) !usize {
    var nested: usize = 0;
    var walker = try from.walk(gpa);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (std.mem.endsWith(u8, entry.basename, ".sample") and std.mem.eql(u8, Io.Dir.path.basename(Io.Dir.path.dirname(entry.path) orelse ""), "hooks")) continue;
        if (std.mem.eql(u8, entry.basename, ".git") and entry.path.len != ".git".len) nested += 1;
        switch (entry.kind) {
            .directory => try to.createDirPath(io, entry.path),
            .file => try from.copyFile(entry.path, to, entry.path, io, .{}),
            .sym_link => {
                var target: [Io.Dir.max_path_bytes]u8 = undefined;
                const len = try from.readLink(io, entry.path, &target);
                try to.symLink(io, target[0..len], entry.path, .{ .is_directory = try leadsToDirectory(io, from, entry.path) });
            },
            else => return error.UnexpectedEntryKind,
        }
    }
    return nested;
}

/// Whether the link at `path` leads to a directory, which Windows makes
/// another kind of link for. One that leads nowhere does not.
fn leadsToDirectory(io: Io, dir: Io.Dir, path: []const u8) !bool {
    const stat = dir.statFile(io, path, .{}) catch |err| switch (err) {
        error.FileNotFound, error.NotDir, error.SymLinkLoop => return false,
        else => |e| return e,
    };
    return stat.kind == .directory;
}

/// `error.SkipZigTest` unless a usable `git` is on the path; on a hosted
/// job, where preflight's held git is, `error.NoGitOnHostedJob`, so a
/// comparison cannot pass there by never running.
pub fn requireGit(gpa: Allocator, io: Io) !void {
    _ = gpa;
    _ = io;
    _ = program();
    if (git_version == null) {
        if (hostedJob()) {
            std.debug.print("no git runs on this hosted job ({s}): preflight's held git puts it first on the path and in PREFLIGHT_GIT\n", .{program_name});
            return error.NoGitOnHostedJob;
        }
        return error.SkipZigTest;
    }
}

/// Refs for a fetch comparison, as `for-each-ref` prints them in `format`.
/// The caller frees the result.
pub fn fetchRefs(r: *Repo, io: Io, format: []const u8) ![]u8 {
    return r.run(io, &.{ "for-each-ref", format });
}

/// The ref format a fixture's repositories are made with.
pub const RefFormat = enum {
    files,
    reftable,

    /// What `git init` is told: nothing for the files format, git's
    /// default.
    pub fn initArgs(format: RefFormat) []const []const u8 {
        return switch (format) {
            .files => &.{},
            .reftable => &.{"--ref-format=reftable"},
        };
    }
};

/// The ref formats a comparison with git runs on: files and reftable, both
/// of which git writes, or the one the build's `-Dref-formats` names.
/// `error.SkipZigTest` when there is no git.
pub fn refFormats(gpa: Allocator, io: Io) ![]const RefFormat {
    try requireGit(gpa, io);
    return switch (build_options.ref_formats) {
        .both => &.{ .files, .reftable },
        .files => &.{.files},
        .reftable => &.{.reftable},
    };
}

/// Run a comparison once for each ref format the git found writes
/// (`refFormats`), and say which one a failure was in.
pub fn eachRefFormat(in_format: *const fn (RefFormat) anyerror!void) !void {
    for (try refFormats(std.testing.allocator, std.testing.io)) |format| {
        in_format(format) catch |err| {
            if (err != error.SkipZigTest) std.debug.print("in the {t} ref format\n", .{format});
            return err;
        };
    }
}

/// Every table of the reftable repository checked out in `work_dir` is one
/// `tables.list` names: no compaction left the ones it replaced.
pub fn expectTablesListed(io: Io, work_dir: Io.Dir) !void {
    const gpa = std.testing.allocator;
    const dir = try work_dir.openDir(io, ".git/reftable", .{ .iterate = true });
    defer dir.close(io);
    const list = try dir.readFileAlloc(io, "tables.list", gpa, .limited(1 << 16));
    defer gpa.free(list);
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (!std.mem.endsWith(u8, entry.name, ".ref")) continue;
        var lines = std.mem.tokenizeScalar(u8, list, '\n');
        while (lines.next()) |name| {
            if (std.mem.eql(u8, name, entry.name)) break;
        } else {
            std.log.err("no list names {s}", .{entry.name});
            return error.TestUnexpectedResult;
        }
    }
}

/// `eachRefFormat` for one format, for a comparison too long to run in
/// both under one test's bound. `error.SkipZigTest` when there is no git,
/// or when the build's `-Dref-formats` leaves the format out.
pub fn inRefFormat(format: RefFormat, in_format: *const fn (RefFormat) anyerror!void) !void {
    for (try refFormats(std.testing.allocator, std.testing.io)) |found| {
        if (found == format) return in_format(format);
    }
    return error.SkipZigTest;
}

/// Whether the libcurl the `git` on the path was built with is at least
/// `major.minor`, as `git version --build-options` names it. git's HTTP
/// behaviour is its curl's, so a rule curl changed is held to the curl
/// this git has, and relic to the current one. `false` where git names
/// none. `error.SkipZigTest` when there is no git at all.
pub fn curlAtLeast(gpa: Allocator, io: Io, major: u32, minor: u32) !bool {
    try requireGit(gpa, io);
    var env = try isolatedEnviron(gpa, no_home);
    defer env.deinit();
    const result = try run(gpa, io, .{ .argv = &.{ program(), "version", "--build-options" }, .environ_map = &env });
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);
    const found = libcurlRelease(result.stdout) orelse return false;
    if (found.major > major) return true;
    return found.major == major and found.minor >= minor;
}

/// The `libcurl: <release>` line of `git version --build-options`.
fn libcurlRelease(text: []const u8) ?git_release.Version {
    const label = "libcurl: ";
    const at = std.mem.find(u8, text, label) orelse return null;
    const rest = text[at + label.len ..];
    const end = std.mem.findNone(u8, rest, "0123456789.") orelse rest.len;
    var numbers = std.mem.splitScalar(u8, rest[0..end], '.');
    var parts: [2]u32 = undefined;
    for (&parts) |*part| part.* = std.fmt.parseUnsigned(u32, numbers.next() orelse return null, 10) catch return null;
    return .{ .major = parts[0], .minor = parts[1], .patch = 0 };
}

test "the libcurl a git names in its build options" {
    const found = libcurlRelease("git version 2.56.0\ncpu: arm64\nlibcurl: 8.18.0-DEV\nOpenSSL: OpenSSL 3.5.1\n").?;
    try expect.equal(@as(u32, 8), found.major);
    try expect.equal(@as(u32, 18), found.minor);
    try expect.equal(@as(?git_release.Version, null), libcurlRelease("git version 2.56.0\ncpu: arm64\n"));
}

/// Whether the git's curl offers the TLS backend `name` for `http.sslBackend`: git lists its
/// curl's backends when asked for one it has none of, before it reaches the network. A curl
/// built with one backend lists it alone (the Ubuntu runner's git, GnuTLS's), and there setting
/// another fails every https fetch at once: `fatal: Unsupported SSL backend 'openssl'`.
pub fn offersSslBackend(gpa: Allocator, io: Io, name: []const u8) !bool {
    try requireGit(gpa, io);
    var env = try isolatedEnviron(gpa, no_home);
    defer env.deinit();
    const result = try run(gpa, io, .{ .argv = &.{ program(), "-c", "http.sslBackend=relic-no-such-backend", "ls-remote", "https://127.0.0.1:9/relic" }, .environ_map = &env });
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);
    return listsSslBackend(result.stderr, name);
}

/// Whether git's refusal of an unknown `http.sslBackend`, `text`, lists `name` among its curl's
/// backends: one to a line, each indented, after `Supported SSL backends:`.
fn listsSslBackend(text: []const u8, name: []const u8) bool {
    const label = "Supported SSL backends:";
    const at = std.mem.find(u8, text, label) orelse return false;
    var lines = std.mem.splitScalar(u8, text[at + label.len ..], '\n');
    _ = lines.next();
    while (lines.next()) |line| {
        if (line.len == 0 or (line[0] != '\t' and line[0] != ' ')) return false;
        if (std.mem.eql(u8, std.mem.trim(u8, line, " \t\r"), name)) return true;
    }
    return false;
}

test "the TLS backends a git's curl offers, as git lists them refusing one it lacks" {
    const macos = "fatal: Unsupported SSL backend 'relic-no-such-backend'. Supported SSL backends:\n\tsecure-transport\n\topenssl\nfatal: remote helper 'https' aborted session\n";
    try std.testing.expect(listsSslBackend(macos, "openssl"));
    try std.testing.expect(listsSslBackend(macos, "secure-transport"));
    // The Ubuntu runner's git (relic's probe run 47726589600): GnuTLS's alone.
    const ubuntu = "fatal: Unsupported SSL backend 'relic-no-such-backend'. Supported SSL backends:\n\tgnutls\nfatal: remote helper 'https' aborted session\n";
    try std.testing.expect(!listsSslBackend(ubuntu, "openssl"));
    try std.testing.expect(listsSslBackend(ubuntu, "gnutls"));
    // A name on a line of its own after the list is none of it.
    try std.testing.expect(!listsSslBackend(ubuntu, "fatal: remote helper 'https' aborted session"));
    try std.testing.expect(!listsSslBackend("fatal: Could not set SSL backend to 'x': cURL was built without SSL backends\n", "openssl"));
}

test "a git offers the TLS backends it lists, and none it names nowhere" {
    try std.testing.expect(!try offersSslBackend(std.testing.allocator, std.testing.io, "relic-no-such-backend"));
}

test "a copy's indexes are as clean as git left the source's, a checked-out submodule's too, and a .git below the top is what says one is there" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var repo = try Repo.init(gpa, io, &.{});
    defer repo.deinit();
    try repo.writeFile(io, "top", "top\n");
    try repo.exec(io, &.{ "add", "-A" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "base" });
    {
        var plain = std.testing.tmpDir(.{});
        defer plain.cleanup();
        try expect.equal(@as(usize, 0), try copyTreeCounting(gpa, io, repo.dir, plain.dir));
    }
    try repo.exec(io, &.{ "init", "-q", "-b", "main", "sub" });
    try repo.writeFile(io, "sub/s", "s\n");
    try repo.exec(io, &.{ "-C", "sub", "add", "-A" });
    try repo.exec(io, &.{ "-C", "sub", "commit", "-q", "-m", "s" });
    try repo.exec(io, &.{ "submodule", "add", "-q", "./sub", "sub" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "add sub" });
    {
        var with_sub = std.testing.tmpDir(.{});
        defer with_sub.cleanup();
        try expect.equal(@as(usize, 1), try copyTreeCounting(gpa, io, repo.dir, with_sub.dir));
    }
    var copy = try Repo.copyOf(gpa, io, &repo);
    defer copy.deinit();
    // diff-files compares the index's stat with the files' and refreshes
    // nothing: a copy's new files are stale in an index not refreshed. The
    // submodule's first: the top's diff-files asks the submodule's status,
    // which refreshes the submodule's index.
    for ([_][]const []const u8{ &.{ "-C", "sub", "diff-files" }, &.{"diff-files"} }) |where| {
        var args: std.ArrayList([]const u8) = .empty;
        defer args.deinit(gpa);
        try args.appendSlice(gpa, where);
        try args.append(gpa, "--name-only");
        const stale = try copy.run(io, args.items);
        defer gpa.free(stale);
        try std.testing.expectEqualStrings("", stale);
    }
}

test "a copied tree has its links as they are written, to a directory outside it and to nothing among them" {
    // Windows makes a link only for a person allowed to.
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var from = try tmp.dir.createDirPathOpen(io, "from", .{ .open_options = .{ .iterate = true } });
    defer from.close(io);
    var to = try tmp.dir.createDirPathOpen(io, "to", .{ .open_options = .{ .iterate = true } });
    defer to.close(io);
    try tmp.dir.createDirPath(io, "outside");
    try tmp.dir.writeFile(io, .{ .sub_path = "outside/kept", .data = "kept\n" });
    try from.createDirPath(io, "d");
    const links = [_][2][]const u8{ .{ "outside", "../outside" }, .{ "d/up", "../nowhere" } };
    for (links) |link| try from.symLink(io, link[1], link[0], .{});
    try copyTree(gpa, io, from, to);
    for (links) |link| {
        var target: [64]u8 = undefined;
        try std.testing.expectEqualStrings(link[1], target[0..try to.readLink(io, link[0], &target)]);
    }
    try std.testing.expect(try copiesWhole(gpa, io, from));
    var here: [Io.Dir.max_path_bytes]u8 = undefined;
    try from.symLink(io, here[0..try from.realPath(io, &here)], "itself", .{});
    try std.testing.expect(!try copiesWhole(gpa, io, from));
}

test "a git the harness runs reads no configuration but the harness's own" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var repo = try Repo.init(gpa, io, &.{});
    defer repo.deinit();
    const listed = try repo.run(io, &.{ "config", "--list", "--show-scope" });
    defer gpa.free(listed);
    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, listed, "\n"), '\n');
    while (lines.next()) |entry| {
        const scope = entry[0 .. std.mem.findScalar(u8, entry, '\t') orelse entry.len];
        if (!std.mem.eql(u8, scope, "command") and !std.mem.eql(u8, scope, "local")) {
            std.debug.print("a setting from outside the fixture: {s}\n", .{entry});
            return error.TestUnexpectedResult;
        }
    }
    // The home git sees is the scratch one, and it is empty. `git var`
    // names the global file from 2.42 on; git for Windows prints the path
    // with forward slashes, whichever it was given.
    var it = repo.home.?.dir.iterate();
    try expect.equal(@as(?Io.Dir.Entry, null), try it.next(io));
    const home = try repo.line(io, &.{ "var", "GIT_CONFIG_GLOBAL" });
    defer gpa.free(home);
    const scratch = try gpa.dupe(u8, repo.isolated.?.get("HOME").?);
    defer gpa.free(scratch);
    if (builtin.target.os.tag == .windows) {
        std.mem.replaceScalar(u8, home, '\\', '/');
        std.mem.replaceScalar(u8, scratch, '\\', '/');
    }
    try std.testing.expect(std.mem.startsWith(u8, home, scratch));
}

test "isolation takes out a person's repository variables, agents, prompts, proxies and locale, puts in the tests' proxies and locale, and keeps the rest" {
    const gpa = std.testing.allocator;
    var map: Environ.Map = .init(gpa);
    defer map.deinit();
    for ([_][2][]const u8{
        .{ "PATH", "/bin" },
        .{ "LANG", "de_DE.UTF-8" },
        .{ "LANGUAGE", "de" },
        .{ "LC_ALL", "de_DE.UTF-8" },
        .{ "RELIC_KEPT", "kept" },
        .{ "GIT_DIR", "/elsewhere/.git" },
        .{ "GIT_WORK_TREE", "/elsewhere" },
        .{ "GIT_INDEX_FILE", "/elsewhere/index" },
        .{ "GIT_ASKPASS", "/usr/bin/ask" },
        .{ "GIT_SSH_COMMAND", "ssh -i key" },
        .{ "GIT_CONFIG_COUNT", "1" },
        .{ "SSH_AUTH_SOCK", "/tmp/agent" },
        .{ "SSH_ASKPASS", "/usr/bin/ask" },
        .{ "GPG_AGENT_INFO", "/tmp/gpg" },
        .{ "GNUPGHOME", "/home/person/.gnupg" },
        .{ "XDG_CONFIG_HOME", "/home/person/.config" },
        .{ "HOME", "/home/person" },
        .{ "http_proxy", "http://proxy.person.example:3128" },
        .{ "HTTPS_PROXY", "http://proxy.person.example:3128" },
        .{ "all_proxy", "socks5://proxy.person.example:1080" },
        .{ "no_proxy", "example.com" },
    }) |pair| try map.put(pair[0], pair[1]);
    try isolate(&map, "/scratch");

    for ([_][]const u8{
        "GIT_DIR",          "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_ASKPASS",    "GIT_SSH_COMMAND",
        "GIT_CONFIG_COUNT", "SSH_AUTH_SOCK", "SSH_ASKPASS",    "GPG_AGENT_INFO", "GNUPGHOME",
        "XDG_CONFIG_HOME",  "LANGUAGE",
    }) |name| try std.testing.expect(map.get(name) == null);
    // The person's proxies are gone, and in their place the tests' own,
    // each named once, in lower case.
    for ([_][2][]const u8{ .{ "http_proxy", dead_proxy }, .{ "https_proxy", dead_proxy }, .{ "all_proxy", dead_proxy }, .{ "no_proxy", loopback } }) |want| {
        var named: usize = 0;
        for (map.keys(), map.values()) |key, value| {
            if (!std.ascii.eqlIgnoreCase(key, want[0])) continue;
            named += 1;
            try std.testing.expectEqualStrings(want[0], key);
            try std.testing.expectEqualStrings(want[1], value);
        }
        try expect.equal(@as(usize, 1), named);
    }
    try std.testing.expectEqualStrings("/bin", map.get("PATH").?);
    try std.testing.expectEqualStrings("kept", map.get("RELIC_KEPT").?);
    // Before `LANG`, which `LC_ALL` overrides whatever it is.
    try std.testing.expectEqualStrings("C.UTF-8", map.get("LC_ALL").?);
    try std.testing.expectEqualStrings("/scratch", map.get("HOME").?);
    try std.testing.expectEqualStrings("1", map.get("GIT_CONFIG_NOSYSTEM").?);
    try std.testing.expectEqualStrings("0", map.get("GIT_TERMINAL_PROMPT").?);
    try std.testing.expect(std.mem.startsWith(u8, map.get("GIT_CONFIG_GLOBAL").?, "/scratch"));
}

test "a git the harness starts reaches nothing past the machine: a request elsewhere is refused at the proxy that is not there" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var repo = try Repo.init(gpa, io, &.{});
    defer repo.deinit();
    var said = try repo.capture(io, &.{ "ls-remote", "http://relic-test.invalid/repo.git" });
    defer said.deinit(gpa);
    try expect.equal(@as(u8, 128), said.code);
    // Refused by curl at 127.0.0.1:9. Without the dead proxy, git looks the
    // name up and says it could not resolve it.
    if (std.mem.find(u8, said.stderr, "127.0.0.1") == null or std.ascii.findIgnoreCase(said.stderr, "resolve") != null) {
        std.debug.print("git ls-remote said:\n{s}\n", .{said.stderr});
        return error.TestUnexpectedResult;
    }
}

test "a repository variable in the environment cannot send the harness's git to another repository" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var repo = try Repo.init(gpa, io, &.{});
    defer repo.deinit();
    var other = try Repo.init(gpa, io, &.{});
    defer other.deinit();
    const other_git = try other.dir.realPathFileAlloc(io, ".git", gpa);
    defer gpa.free(other_git);

    // What a hook or a shell would have left behind, run through `isolate`.
    var env = try repo.isolated.?.clone(gpa);
    defer env.deinit();
    try env.put("GIT_DIR", other_git);
    try isolate(&env, repo.isolated.?.get("HOME").?);
    repo.environ = &env;
    const git_dir = try repo.line(io, &.{ "rev-parse", "--absolute-git-dir" });
    defer gpa.free(git_dir);
    try std.testing.expect(!std.mem.eql(u8, git_dir, other_git));
}

test "GnuPG test homes use the selected root and clean up independently" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const root = try gnupgFixtureRoot(gpa);
    defer gpa.free(root);
    var first = try GnupgHome.init(gpa, io);
    defer first.deinit(io);
    const removed = removed: {
        var second = try GnupgHome.init(gpa, io);
        defer second.deinit(io);
        break :removed try gpa.dupe(u8, second.path());
    };
    defer gpa.free(removed);
    const resolved = try Io.Dir.cwd().realPathFileAlloc(io, root, gpa);
    defer gpa.free(resolved);
    try std.testing.expectEqualStrings(resolved, std.Io.Dir.path.dirname(first.path()).?);
    try std.testing.expectEqualStrings(resolved, std.Io.Dir.path.dirname(removed).?);
    try std.testing.expect(!std.mem.eql(u8, first.path(), removed));
    try expect.failure(error.FileNotFound, Io.Dir.cwd().access(io, removed, .{}));
    try Io.Dir.cwd().access(io, first.path(), .{});
}

test "a fixture's git runs on the test runner's Io, whatever Io the test hands the harness" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var repo = try Repo.init(gpa, io, &.{});
    defer repo.deinit();
    // An Io whose every call is canceled: a test limiting its own Io (on
    // Windows, to no second task, which conduit reads a child's two streams
    // on) limits relic, and the fixture still runs.
    const refused = try shakedown.FaultIo.init(gpa, io, .{ .plan = &.{.{ .at = .{ .nth = .{ .n = 1 } }, .fault = .cancel, .times = 0 }} });
    defer refused.deinit();
    const blob = try repo.runInput(refused.io(), &.{ "hash-object", "-w", "--stdin" }, "fixture\n");
    defer gpa.free(blob);
    const said = try repo.run(refused.io(), &.{ "cat-file", "-p", std.mem.trimEnd(u8, blob, "\n") });
    defer gpa.free(said);
    try std.testing.expectEqualStrings("fixture\n", said);
    try expect.equal(@as(usize, 0), refused.fired().len);
}
