//! `rm` held to git 2.55's: the same repository, the same pathspecs, and
//! what each leaves compared -- the index, the working tree's files, and
//! whether it refused.

const std = @import("std");
const expect = @import("shakedown").expect;
const suite = @import("../testing/helpers.zig");
const testgit = @import("../testing/git.zig");
const repo_mod = @import("../repo/repo.zig");
const remove_mod = @import("remove.zig");
const fs = @import("../fs/fs.zig");
const filter = @import("../checkout/filter.zig");
const program = @import("../process.zig").program;
const builtin = @import("builtin");
const order = @import("../text.zig").order;
const io = std.testing.io;
const gpa = std.testing.allocator;

/// A history with what `rm` sorts: clean files, one changed in the
/// working tree, one staged, one both, a directory of files.
fn fixture() !testgit.Repo {
    return testgit.Repo.copyOfKept(gpa, io, buildFixture, .{});
}

fn buildFixture(kept: std.mem.Allocator) !testgit.Repo {
    var repo = try testgit.Repo.init(kept, io, &.{});
    errdefer repo.deinit();
    for ([_][]const u8{ "clean.txt", "local.txt", "staged.txt", "both.txt", "dir/a.txt", "dir/sub/b.txt" }) |path| try repo.writeFile(io, path, "first\n");
    try repo.exec(io, &.{ "add", "." });
    try repo.exec(io, &.{ "commit", "-qm", "one" });
    try repo.writeFile(io, "local.txt", "changed in the working tree\n");
    try repo.writeFile(io, "staged.txt", "staged\n");
    try repo.exec(io, &.{ "add", "staged.txt" });
    try repo.writeFile(io, "both.txt", "staged\n");
    try repo.exec(io, &.{ "add", "both.txt" });
    try repo.writeFile(io, "both.txt", "and changed again\n");
    try repo.writeFile(io, "new.txt", "added, never committed\n");
    try repo.exec(io, &.{ "add", "new.txt" });
    return repo;
}

/// The index, the tree it writes, the working tree's files, and each
/// submodule's `.git` file and `core.worktree`.
pub fn state(repo: *testgit.Repo) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    const listed = try repo.run(io, &.{ "ls-files", "-s" });
    defer gpa.free(listed);
    try out.appendSlice(gpa, listed);
    const tree = try repo.run(io, &.{"write-tree"});
    defer gpa.free(tree);
    try out.print(gpa, "tree {s}", .{tree});
    var walker = try repo.dir.walk(gpa);
    defer walker.deinit();
    var files: std.ArrayList([]u8) = .empty;
    defer {
        for (files.items) |f| gpa.free(f);
        files.deinit(gpa);
    }
    while (try walker.next(io)) |entry| {
        if (entry.kind == .file and std.mem.eql(u8, entry.basename, ".git")) {
            const text = try entry.dir.readFileAlloc(io, ".git", gpa, .unlimited);
            defer gpa.free(text);
            try files.append(gpa, try gpa.print("{s}: {s}", .{ entry.path, text }));
            continue;
        }
        if (isGitDir(entry.path)) continue;
        try files.append(gpa, try gpa.print("{s}{s}", .{ entry.path, if (entry.kind == .directory) "/" else "" }));
    }
    order.bytes([]u8, files.items);
    for (files.items) |f| try out.print(gpa, "{s}\n", .{f});
    if (repo.dir.readFileAlloc(io, ".gitmodules", gpa, .unlimited)) |modules| {
        defer gpa.free(modules);
        try out.print(gpa, ".gitmodules:\n{s}", .{modules});
    } else |_| {}
    var gits = repo.dir.openDir(io, ".git/modules", .{ .iterate = true }) catch return out.toOwnedSlice(gpa);
    defer gits.close(io);
    var it = gits.iterate();
    while (try it.next(io)) |entry| {
        try out.print(gpa, "module {s}\n", .{entry.name});
        const config_path = try gpa.print("{s}/config", .{entry.name});
        defer gpa.free(config_path);
        const config = try gits.readFileAlloc(io, config_path, gpa, .unlimited);
        defer gpa.free(config);
        var lines = std.mem.splitScalar(u8, config, '\n');
        while (lines.next()) |line| if (std.mem.find(u8, line, "worktree") != null) try out.print(gpa, "{s}\n", .{line});
    }
    return out.toOwnedSlice(gpa);
}

/// A repository's own `.git`, or a submodule's, in a walker's path, whose
/// separator is the platform's: a backslash on Windows.
pub fn isGitDir(path: []const u8) bool {
    var parts = std.mem.splitScalar(u8, path, std.Io.Dir.path.sep);
    while (parts.next()) |part| if (std.mem.eql(u8, part, ".git")) return true;
    return false;
}

/// Run `git rm` in `theirs` and `remove` in `ours`, and compare what each
/// refused and left. A case that may run programs goes through the filters
/// the configuration names.
fn compare(theirs: *testgit.Repo, ours: *testgit.Repo, n: usize, case: Case) !void {
    var args: std.ArrayList([]const u8) = .empty;
    defer args.deinit(gpa);
    try args.appendSlice(gpa, &.{ "rm", "-q" });
    try args.appendSlice(gpa, case.args);
    theirs.report_failures = false;
    var ran = try theirs.capture(io, args.items);
    defer ran.deinit(gpa);
    var native = try repo_mod.Repository.open(gpa, io, ours.dir, .{});
    defer native.deinit(io);
    var drivers: ?filter.Drivers = if (case.options.grants.programs != null) try native.loadFilters(io, .{}) else null;
    defer if (drivers) |*d| d.deinit(io);
    var options = case.options;
    if (drivers) |*d| options.grants.filters = .{ .drivers = d };
    const refused = blk: {
        var outcome = remove_mod.remove(gpa, io, &native, options) catch |err| switch (err) {
            error.PathspecUnmatched, error.NotRecursive, error.GitmodulesNotStaged, error.SymlinkInPath => break :blk true,
            else => |e| return e,
        };
        defer outcome.deinit();
        break :blk outcome.refused() or outcome.sparse_only.len != 0;
    };
    expect.equal(ran.code != 0, refused) catch |err| {
        std.debug.print("rm case {d}: git exited {d}: {s}\n", .{ n, ran.code, ran.stderr });
        return err;
    };
    const expected = try state(theirs);
    defer gpa.free(expected);
    const actual = try state(ours);
    defer gpa.free(actual);
    std.testing.expectEqualStrings(expected, actual) catch |err| {
        std.debug.print("rm case {d}\n", .{n});
        return err;
    };
}

const Case = struct { args: []const []const u8, options: remove_mod.Options };

test "rm removes, keeps and refuses what git's does" {
    const cases = [_]Case{
        .{ .args = &.{"clean.txt"}, .options = .{ .pathspecs = &.{"clean.txt"}, .grants = .none } },
        .{ .args = &.{ "--cached", "clean.txt" }, .options = .{ .pathspecs = &.{"clean.txt"}, .cached = true, .grants = .none } },
        .{ .args = &.{"local.txt"}, .options = .{ .pathspecs = &.{"local.txt"}, .grants = .none } },
        .{ .args = &.{ "--cached", "local.txt" }, .options = .{ .pathspecs = &.{"local.txt"}, .cached = true, .grants = .none } },
        .{ .args = &.{"staged.txt"}, .options = .{ .pathspecs = &.{"staged.txt"}, .grants = .none } },
        .{ .args = &.{ "--cached", "staged.txt" }, .options = .{ .pathspecs = &.{"staged.txt"}, .cached = true, .grants = .none } },
        .{ .args = &.{"both.txt"}, .options = .{ .pathspecs = &.{"both.txt"}, .grants = .none } },
        .{ .args = &.{ "--cached", "both.txt" }, .options = .{ .pathspecs = &.{"both.txt"}, .cached = true, .grants = .none } },
        .{ .args = &.{ "-f", "both.txt" }, .options = .{ .pathspecs = &.{"both.txt"}, .force = true, .grants = .none } },
        .{ .args = &.{ "--cached", "new.txt" }, .options = .{ .pathspecs = &.{"new.txt"}, .cached = true, .grants = .none } },
        .{ .args = &.{"dir"}, .options = .{ .pathspecs = &.{"dir"}, .grants = .none } },
        .{ .args = &.{ "-r", "dir" }, .options = .{ .pathspecs = &.{"dir"}, .recursive = true, .grants = .none } },
        .{ .args = &.{"dir/sub/b.txt"}, .options = .{ .pathspecs = &.{"dir/sub/b.txt"}, .grants = .none } },
        .{ .args = &.{"*.txt"}, .options = .{ .pathspecs = &.{"*.txt"}, .grants = .none } },
        .{ .args = &.{ "-f", "*.txt" }, .options = .{ .pathspecs = &.{"*.txt"}, .force = true, .grants = .none } },
        .{ .args = &.{"missing.txt"}, .options = .{ .pathspecs = &.{"missing.txt"}, .grants = .none } },
        .{ .args = &.{ "--ignore-unmatch", "missing.txt", "clean.txt" }, .options = .{ .pathspecs = &.{ "missing.txt", "clean.txt" }, .ignore_unmatch = true, .grants = .none } },
        .{ .args = &.{ "-n", "clean.txt" }, .options = .{ .pathspecs = &.{"clean.txt"}, .dry_run = true, .grants = .none } },
        .{ .args = &.{ "-r", "dir", ":!dir/a.txt" }, .options = .{ .pathspecs = &.{ "dir", ":!dir/a.txt" }, .recursive = true, .grants = .none } },
        .{ .args = &.{ "-r", "dir", ":!none" }, .options = .{ .pathspecs = &.{ "dir", ":!none" }, .recursive = true, .grants = .none } },
        .{ .args = &.{ "-r", "dir", ":!dir" }, .options = .{ .pathspecs = &.{ "dir", ":!dir" }, .recursive = true, .grants = .none } },
        .{ .args = &.{ "-r", "missing.txt", ":!dir" }, .options = .{ .pathspecs = &.{ "missing.txt", ":!dir" }, .recursive = true, .grants = .none } },
        .{ .args = &.{ "-r", "-f", ":!dir" }, .options = .{ .pathspecs = &.{":!dir"}, .recursive = true, .force = true, .grants = .none } },
        .{ .args = &.{ "-f", ":!dir" }, .options = .{ .pathspecs = &.{":!dir"}, .force = true, .grants = .none } },
        .{ .args = &.{ "-r", ":!*" }, .options = .{ .pathspecs = &.{":!*"}, .recursive = true, .grants = .none } },
    };
    for (cases, 0..) |case, n| {
        var theirs = try fixture();
        defer theirs.deinit();
        var ours = try fixture();
        defer ours.deinit();
        try compare(&theirs, &ours, n, case);
    }
}

/// `fixture`, with `dir` moved to `elsewhere` and a symbolic link to it in
/// its place, and `dir/a.txt` holding `text` behind the link.
fn behindLink(text: []const u8) !testgit.Repo {
    var repo = try fixture();
    errdefer repo.deinit();
    try repo.dir.rename("dir", repo.dir, "elsewhere", io);
    try repo.dir.symLink(io, "elsewhere", "dir", .{ .is_directory = true });
    try repo.writeFile(io, "elsewhere/a.txt", text);
    return repo;
}

test "rm refuses a changed file behind a symbolic link as git's does, and leaves what is behind one where it is" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    const cases = [_]Case{
        .{ .args = &.{"dir/a.txt"}, .options = .{ .pathspecs = &.{"dir/a.txt"}, .grants = .none } },
        .{ .args = &.{ "-r", "dir" }, .options = .{ .pathspecs = &.{"dir"}, .recursive = true, .grants = .none } },
        .{ .args = &.{ "clean.txt", "dir/a.txt" }, .options = .{ .pathspecs = &.{ "clean.txt", "dir/a.txt" }, .grants = .none } },
        .{ .args = &.{ "--cached", "dir/a.txt" }, .options = .{ .pathspecs = &.{"dir/a.txt"}, .cached = true, .grants = .none } },
    };
    for (cases, 0..) |case, n| {
        var theirs = try behindLink("changed\n");
        defer theirs.deinit();
        var ours = try behindLink("changed\n");
        defer ours.deinit();
        try compare(&theirs, &ours, n, case);
    }

    // What goes without a refusal goes from the index alone.
    for ([_]struct { text: []const u8, force: bool }{ .{ .text = "first\n", .force = false }, .{ .text = "changed\n", .force = true } }) |c| {
        var ours = try behindLink(c.text);
        defer ours.deinit();
        var native = try repo_mod.Repository.open(gpa, io, ours.dir, .{});
        defer native.deinit(io);
        var outcome = try remove_mod.remove(gpa, io, &native, .{ .pathspecs = &.{"dir"}, .recursive = true, .force = c.force, .grants = .none });
        defer outcome.deinit();
        try std.testing.expect(!outcome.refused());
        try expect.equal(@as(usize, 2), outcome.removed.len);
        const left = try ours.dir.readFileAlloc(io, "elsewhere/a.txt", gpa, .unlimited);
        defer gpa.free(left);
        try std.testing.expectEqualStrings(c.text, left);
        try ours.dir.access(io, "elsewhere/sub/b.txt", .{});
        const listed = try ours.run(io, &.{ "ls-files", "dir" });
        defer gpa.free(listed);
        try std.testing.expectEqualStrings("", listed);
    }
}

test "rm asks the file the disk gives for a path, whatever its case there, as git's does" {
    for ([_]Case{
        .{ .args = &.{"local.txt"}, .options = .{ .pathspecs = &.{"local.txt"}, .grants = .none } },
        .{ .args = &.{"clean.txt"}, .options = .{ .pathspecs = &.{"clean.txt"}, .grants = .none } },
    }, 0..) |case, n| {
        var theirs = try fixture();
        defer theirs.deinit();
        var ours = try fixture();
        defer ours.deinit();
        for ([_]*testgit.Repo{ &theirs, &ours }) |repo| {
            try repo.dir.rename("local.txt", repo.dir, "LOCAL.txt", io);
            try repo.dir.rename("clean.txt", repo.dir, "CLEAN.txt", io);
        }
        try compare(&theirs, &ours, n, case);
    }
}

/// A file with CRLF endings under `eol=crlf`, clean but for its time.
fn touchedCrlf() !testgit.Repo {
    var repo = try testgit.Repo.init(gpa, io, &.{});
    errdefer repo.deinit();
    try repo.writeFile(io, ".gitattributes", "*.txt text eol=crlf\n");
    try repo.writeFile(io, "a.txt", "one\r\ntwo\r\n");
    try repo.exec(io, &.{ "add", "." });
    try repo.exec(io, &.{ "commit", "-qm", "one" });
    try fs.setTimestamps(io, repo.dir, "a.txt", .{ .modify_timestamp = .{ .new = .{ .nanoseconds = 1_000_000_000 * std.time.ns_per_s } } });
    return repo;
}

test "rm compares a file through the attributes its path has, as git's does" {
    var theirs = try touchedCrlf();
    defer theirs.deinit();
    var ours = try touchedCrlf();
    defer ours.deinit();
    try compare(&theirs, &ours, 0, .{ .args = &.{"a.txt"}, .options = .{ .pathspecs = &.{"a.txt"}, .grants = .none } });
}

/// Two submodules checked out in place, their `.git` still directories,
/// and one file in the superproject.
pub const Change = enum { none, untracked, modified, gitmodules, ignored_untracked, unpopulated, unpopulated_file };

pub fn submodules(change: Change) !testgit.Repo {
    return submodulesFor(gpa, change);
}

/// `submodules`, the copy's memory from `owner`.
pub fn submodulesFor(owner: std.mem.Allocator, change: Change) !testgit.Repo {
    var repo = try twinOf(owner, try builtSubmodules());
    errdefer repo.deinit();
    try make(change, &repo);
    return repo;
}

var built_submodules: ?testgit.Repo = null;

/// The repository of `submodules(.none)`, built by git the first time a test
/// asks for one and kept to the run's end, past every test's leak check.
fn builtSubmodules() !*const testgit.Repo {
    if (built_submodules) |*built| return built;
    var repo = try testgit.Repo.init(std.heap.page_allocator, io, &.{});
    errdefer repo.deinit();
    try repo.writeFile(io, "top", "top\n");
    try repo.exec(io, &.{ "add", "-A" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "base" });
    for ([_][]const u8{ "sub", "other" }) |name| {
        try repo.exec(io, &.{ "init", "-q", "-b", "main", name });
        const file = try gpa.print("{s}/s", .{name});
        defer gpa.free(file);
        try repo.writeFile(io, file, "s1\n");
        try repo.exec(io, &.{ "-C", name, "add", "-A" });
        try repo.exec(io, &.{ "-C", name, "commit", "-q", "-m", "s1" });
        const url = try gpa.print("./{s}", .{name});
        defer gpa.free(url);
        try repo.exec(io, &.{ "submodule", "add", "-q", url, name });
    }
    try repo.exec(io, &.{ "commit", "-q", "-m", "add subs" });
    built_submodules = repo;
    return &built_submodules.?;
}

/// `change` made in `repo`, which is as `submodules(.none)` leaves it.
fn make(change: Change, repo: *testgit.Repo) !void {
    switch (change) {
        .none => {},
        .untracked => try repo.writeFile(io, "sub/new", "untracked\n"),
        .modified => try repo.writeFile(io, "sub/s", "changed\n"),
        // Left out of a status by the setting, not of what `rm` asks.
        .ignored_untracked => {
            try repo.setConfig(io, "submodule.sub.ignore", "all");
            try repo.writeFile(io, "sub/new", "untracked\n");
        },
        // An empty directory with no repository, and one with a file in it.
        .unpopulated, .unpopulated_file => {
            try repo.exec(io, &.{ "submodule", "deinit", "-q", "-f", "sub" });
            if (change == .unpopulated_file) try repo.writeFile(io, "sub/notes", "mine\n");
        },
        .gitmodules => try repo.writeFile(io, ".gitmodules", "[submodule \"sub\"]\n\tpath = sub\n\turl = ./sub\n"),
    }
}

/// A copy of `built`, which is as `submodules(.none)` leaves it, for a
/// quarter of the git commands building it again takes. git writes a submodule's
/// URL into `.git/config` by its absolute path: the copy's is its own.
fn twinOf(owner: std.mem.Allocator, built: *const testgit.Repo) !testgit.Repo {
    var repo = try testgit.Repo.copyOfUnrefreshed(owner, io, built);
    errdefer repo.deinit();
    try repo.moveNames(io, built, &repo);
    try repo.refresh(io, true);
    return repo;
}

test "rm takes a submodule's working tree and .gitmodules section as git's does" {
    const cases = [_]struct { change: Change, case: Case }{
        .{ .change = .none, .case = .{ .args = &.{"sub"}, .options = .{ .pathspecs = &.{"sub"}, .grants = .none } } },
        .{ .change = .none, .case = .{ .args = &.{ "--cached", "sub" }, .options = .{ .pathspecs = &.{"sub"}, .cached = true, .grants = .none } } },
        .{ .change = .none, .case = .{ .args = &.{ "sub", "other" }, .options = .{ .pathspecs = &.{ "sub", "other" }, .grants = .none } } },
        .{ .change = .untracked, .case = .{ .args = &.{"sub"}, .options = .{ .pathspecs = &.{"sub"}, .grants = .none } } },
        .{ .change = .untracked, .case = .{ .args = &.{ "-f", "sub" }, .options = .{ .pathspecs = &.{"sub"}, .force = true, .grants = .none } } },
        .{ .change = .modified, .case = .{ .args = &.{"sub"}, .options = .{ .pathspecs = &.{"sub"}, .grants = .none } } },
        .{ .change = .modified, .case = .{ .args = &.{ "--cached", "sub" }, .options = .{ .pathspecs = &.{"sub"}, .cached = true, .grants = .none } } },
        .{ .change = .ignored_untracked, .case = .{ .args = &.{"sub"}, .options = .{ .pathspecs = &.{"sub"}, .grants = .none } } },
        .{ .change = .unpopulated, .case = .{ .args = &.{"sub"}, .options = .{ .pathspecs = &.{"sub"}, .grants = .none } } },
        .{ .change = .unpopulated_file, .case = .{ .args = &.{"sub"}, .options = .{ .pathspecs = &.{"sub"}, .grants = .none } } },
        .{ .change = .unpopulated_file, .case = .{ .args = &.{ "--cached", "sub" }, .options = .{ .pathspecs = &.{"sub"}, .cached = true, .grants = .none } } },
        .{ .change = .gitmodules, .case = .{ .args = &.{"other"}, .options = .{ .pathspecs = &.{"other"}, .grants = .none } } },
    };
    for (cases, 0..) |c, n| {
        var theirs = try submodules(.none);
        defer theirs.deinit();
        var ours = try submodules(.none);
        defer ours.deinit();
        for ([_]*testgit.Repo{ &theirs, &ours }) |repo| try make(c.change, repo);
        try compare(&theirs, &ours, n, c.case);
    }
}

/// Where a setting that leaves a submodule's changes out of a status is.
const IgnoredBy = enum { modules, config, diff };

test "rm looks for a submodule's changes whatever an ignore setting says, as git's does" {
    for ([_][]const u8{ "all", "dirty", "untracked" }) |ignore| for ([_]Change{ .untracked, .modified }) |change| for ([_]IgnoredBy{ .modules, .config, .diff }, 0..) |where, n| {
        var theirs = try submodules(.none);
        defer theirs.deinit();
        var ours = try submodules(.none);
        defer ours.deinit();
        for ([_]*testgit.Repo{ &theirs, &ours }) |repo| {
            switch (where) {
                .modules => {
                    try repo.exec(io, &.{ "config", "-f", ".gitmodules", "submodule.sub.ignore", ignore });
                    try repo.exec(io, &.{ "commit", "-qm", "ignore", ".gitmodules" });
                },
                .config => try repo.setConfig(io, "submodule.sub.ignore", ignore),
                .diff => try repo.setConfig(io, "diff.ignoreSubmodules", ignore),
            }
            try repo.writeFile(io, if (change == .untracked) "sub/new" else "sub/s", "mine\n");
        }
        try compare(&theirs, &ours, n, .{ .args = &.{"sub"}, .options = .{ .pathspecs = &.{"sub"}, .grants = .none } });
        try ours.dir.access(io, if (change == .untracked) "sub/new" else "sub/s", .{});
    };
}

/// `submodules(.none)` with a submodule `deep` in `sub`, which `sub`'s
/// `.gitmodules` says to ignore, both `.git` directories in place.
fn nestedSubmodule() !testgit.Repo {
    return testgit.Repo.copyOfKept(gpa, io, buildNestedSubmodule, .{});
}

fn buildNestedSubmodule(kept: std.mem.Allocator) !testgit.Repo {
    var repo = try submodulesFor(kept, .none);
    errdefer repo.deinit();
    try repo.exec(io, &.{ "init", "-q", "-b", "main", "sub/deep" });
    try repo.writeFile(io, "sub/deep/d", "d\n");
    try repo.exec(io, &.{ "-C", "sub/deep", "add", "-A" });
    try repo.exec(io, &.{ "-C", "sub/deep", "commit", "-q", "-m", "d" });
    try repo.exec(io, &.{ "-C", "sub", "submodule", "add", "-q", "./deep", "deep" });
    try repo.exec(io, &.{ "-C", "sub", "config", "-f", ".gitmodules", "submodule.deep.ignore", "all" });
    try repo.exec(io, &.{ "-C", "sub", "commit", "-q", "-a", "-m", "deep" });
    try repo.exec(io, &.{ "commit", "-q", "-a", "-m", "deep" });
    return repo;
}

test "rm compares a submodule's files through their filters when it may run them, and runs none for a probe or grants that allow none" {
    var repo = try submodules(.none);
    defer repo.deinit();
    try repo.exec(io, &.{ "-C", "sub", "config", "filter.low.clean", "tr A-Z a-z" });
    try repo.writeFile(io, "sub/.git/info/attributes", "s filter=low\n");
    // What the index has, once through the filter.
    try repo.writeFile(io, "sub/s", "S1\n");
    var environ = try testgit.programEnviron(gpa);
    defer environ.deinit();
    var native = try repo_mod.Repository.open(gpa, io, repo.dir, .{});
    defer native.deinit(io);
    const programs: program.Programs = .{ .environ = &environ };
    const Asked = struct { options: remove_mod.Options, refused: bool };
    for ([_]Asked{
        .{ .options = .{ .pathspecs = &.{"sub"}, .dry_run = true, .grants = .{ .programs = programs, .hooks = null, .filters = .configured } }, .refused = false },
        .{ .options = .{ .pathspecs = &.{"sub"}, .dry_run = true, .grants = .{ .programs = programs, .hooks = null, .filters = .none } }, .refused = true },
        .{ .options = .{ .pathspecs = &.{"sub"}, .dry_run = true, .submodules = .{ .programs = null }, .grants = .{ .programs = programs, .hooks = null, .filters = .configured } }, .refused = true },
        .{ .options = .{ .pathspecs = &.{"sub"}, .dry_run = true, .submodules = .{ .programs = programs }, .grants = .none }, .refused = false },
    }, 0..) |asked, i| {
        errdefer std.debug.print("case {d}\n", .{i});
        var outcome = try remove_mod.remove(gpa, io, &native, asked.options);
        defer outcome.deinit();
        try expect.equal(asked.refused, outcome.refused());
    }
}

test "rm refuses a change in a submodule's own submodule, and keeps that one's repository, as git's does" {
    const case: Case = .{ .args = &.{"sub"}, .options = .{ .pathspecs = &.{"sub"}, .grants = .none } };
    for ([_]bool{ true, false }, 0..) |changed, n| {
        var theirs = try nestedSubmodule();
        defer theirs.deinit();
        var ours = try nestedSubmodule();
        defer ours.deinit();
        if (changed) for ([_]*testgit.Repo{ &theirs, &ours }) |repo| try repo.writeFile(io, "sub/deep/d", "mine\n");
        try compare(&theirs, &ours, n, case);
        for ([_]*testgit.Repo{ &theirs, &ours }) |repo| try repo.dir.access(io, ".git/modules/sub/modules/deep/HEAD", .{});
    }
}

test "rm leaves a submodule's directory that holds files and no repository, as git's does" {
    for ([_]?[]const u8{ "sub/mine", "sub/dir/mine", null }, 0..) |mine, n| {
        var theirs = try submodules(.none);
        defer theirs.deinit();
        var ours = try submodules(.none);
        defer ours.deinit();
        for ([_]*testgit.Repo{ &theirs, &ours }) |repo| {
            try repo.exec(io, &.{ "submodule", "--quiet", "deinit", "-f", "sub" });
            if (mine) |path| try repo.writeFile(io, path, "mine\n");
        }
        try compare(&theirs, &ours, n, .{ .args = &.{"sub"}, .options = .{ .pathspecs = &.{"sub"}, .grants = .none } });
    }
}

/// `submodules(.none)` stopped in a merge that conflicts on `sub`.
fn conflictedSubmodule() !testgit.Repo {
    return testgit.Repo.copyOfKept(gpa, io, buildConflictedSubmodule, .{});
}

fn buildConflictedSubmodule(kept: std.mem.Allocator) !testgit.Repo {
    var repo = try submodulesFor(kept, .none);
    errdefer repo.deinit();
    try repo.exec(io, &.{ "checkout", "-q", "-b", "other-side" });
    try repo.writeFile(io, "sub/theirs", "theirs\n");
    try repo.exec(io, &.{ "-C", "sub", "checkout", "-q", "-b", "theirs" });
    try repo.exec(io, &.{ "-C", "sub", "add", "-A" });
    try repo.exec(io, &.{ "-C", "sub", "commit", "-q", "-m", "theirs" });
    try repo.exec(io, &.{ "commit", "-q", "-a", "-m", "theirs" });
    try repo.exec(io, &.{ "checkout", "-q", "main" });
    try repo.exec(io, &.{ "-C", "sub", "checkout", "-q", "main" });
    try repo.writeFile(io, "sub/ours", "ours\n");
    try repo.exec(io, &.{ "-C", "sub", "add", "-A" });
    try repo.exec(io, &.{ "-C", "sub", "commit", "-q", "-m", "ours" });
    try repo.exec(io, &.{ "commit", "-q", "-a", "-m", "ours" });
    var merged = try repo.capture(io, &.{ "merge", "-q", "other-side" });
    defer merged.deinit(kept);
    try std.testing.expect(merged.code != 0);
    return repo;
}

test "rm refuses a conflicted submodule with changes, and takes one without, as git's does" {
    for ([_]bool{ true, false }) |changed| {
        var theirs = try conflictedSubmodule();
        defer theirs.deinit();
        var ours = try conflictedSubmodule();
        defer ours.deinit();
        if (changed) for ([_]*testgit.Repo{ &theirs, &ours }) |repo| try repo.writeFile(io, "sub/s", "mine\n");
        theirs.report_failures = false;
        var ran = try theirs.capture(io, &.{ "rm", "-q", "sub" });
        defer ran.deinit(gpa);
        var native = try repo_mod.Repository.open(gpa, io, ours.dir, .{});
        defer native.deinit(io);
        var outcome = try remove_mod.remove(gpa, io, &native, .{ .pathspecs = &.{"sub"}, .grants = .none });
        defer outcome.deinit();
        try expect.equal(changed, ran.code != 0);
        try expect.equal(changed, outcome.refused());
        for ([_]*testgit.Repo{ &theirs, &ours }) |repo| {
            const there = if (repo.dir.access(io, "sub/s", .{})) |_| true else |_| false;
            try expect.equal(changed, there);
        }
        const expected = try theirs.run(io, &.{ "ls-files", "-s" });
        defer gpa.free(expected);
        const actual = try ours.run(io, &.{ "ls-files", "-s" });
        defer gpa.free(actual);
        try std.testing.expectEqualStrings(expected, actual);
    }
}

/// The index entry `path` in conflict in `repo`: three sides, the last two
/// in no commit, and a file that holds none of them.
pub fn putInConflict(repo: *testgit.Repo, path: []const u8) !void {
    var names: [3][]u8 = undefined;
    var made: usize = 0;
    defer for (names[0..made]) |name| gpa.free(name);
    for (&names, [_][]const u8{ "base\n", "ours\n", "theirs\n" }) |*name, bytes| {
        name.* = try repo.runInput(io, &.{ "hash-object", "-w", "--stdin" }, bytes);
        made += 1;
    }
    var entries: std.ArrayList(u8) = .empty;
    defer entries.deinit(gpa);
    for (names, 1..) |name, stage| try entries.print(gpa, "100644 {s} {d}\t{s}\n", .{ std.mem.trimEnd(u8, name, "\r\n"), stage, path });
    gpa.free(try repo.runInput(io, &.{ "update-index", "--index-info" }, entries.items));
}

test "rm takes a path in conflict without force, and the index remembers its sides, as git's does" {
    const cases = [_]Case{
        .{ .args = &.{"e"}, .options = .{ .pathspecs = &.{"e"}, .grants = .none } },
        .{ .args = &.{ "--cached", "e" }, .options = .{ .pathspecs = &.{"e"}, .cached = true, .grants = .none } },
        .{ .args = &.{ "-f", "e" }, .options = .{ .pathspecs = &.{"e"}, .force = true, .grants = .none } },
        .{ .args = &.{ "-r", "--", "clean.txt", "e", "dir" }, .options = .{ .pathspecs = &.{ "clean.txt", "e", "dir" }, .recursive = true, .grants = .none } },
    };
    for (cases, 0..) |case, n| {
        var theirs = try fixture();
        defer theirs.deinit();
        var ours = try fixture();
        defer ours.deinit();
        for ([_]*testgit.Repo{ &theirs, &ours }) |repo| {
            try putInConflict(repo, "e");
            try repo.writeFile(io, "e", "what a person made of them\n");
        }
        try compare(&theirs, &ours, n, case);
        const expected = try theirs.run(io, &.{ "ls-files", "--resolve-undo" });
        defer gpa.free(expected);
        const actual = try ours.run(io, &.{ "ls-files", "--resolve-undo" });
        defer gpa.free(actual);
        try std.testing.expect(expected.len != 0);
        try std.testing.expectEqualStrings(expected, actual);
    }
}

test "rm refuses a submodule behind a symbolic link, as git's does" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    var theirs = try submodules(.none);
    defer theirs.deinit();
    var ours = try submodules(.none);
    defer ours.deinit();
    for ([_]*testgit.Repo{ &theirs, &ours }) |repo| {
        try repo.dir.rename("sub", repo.dir, "elsewhere", io);
        try repo.dir.symLink(io, "elsewhere", "sub", .{ .is_directory = true });
    }
    try compare(&theirs, &ours, 0, .{ .args = &.{ "-f", "sub" }, .options = .{ .pathspecs = &.{"sub"}, .force = true, .grants = .none } });
    try ours.dir.access(io, "elsewhere/s", .{});
}

/// `submodules(.none)` with an optional filter on `.gitmodules` that stores
/// it in capitals.
pub fn filteredGitmodules() !testgit.Repo {
    return testgit.Repo.copyOfKept(gpa, io, buildFilteredGitmodules, .{});
}

fn buildFilteredGitmodules(kept: std.mem.Allocator) !testgit.Repo {
    var repo = try submodulesFor(kept, .none);
    errdefer repo.deinit();
    const clean = try testgit.fixtureCommand(gpa, suite.path(.process_fixture), "upper");
    defer gpa.free(clean);
    const smudge = try testgit.fixtureCommand(gpa, suite.path(.process_fixture), "lower");
    defer gpa.free(smudge);
    try repo.setConfig(io, "filter.up.clean", clean);
    try repo.setConfig(io, "filter.up.smudge", smudge);
    try repo.writeFile(io, ".gitattributes", ".gitmodules filter=up\n");
    try repo.exec(io, &.{ "add", ".gitattributes" });
    try repo.exec(io, &.{ "add", "--renormalize", ".gitmodules" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "filtered" });
    const stored = try repo.run(io, &.{ "show", ":.gitmodules" });
    defer kept.free(stored);
    try std.testing.expect(std.mem.startsWith(u8, stored, "[SUBMODULE"));
    return repo;
}

test "rm stages .gitmodules through its filter, as git's does" {
    var environ = try testgit.programEnviron(gpa);
    defer environ.deinit();
    var theirs = try filteredGitmodules();
    defer theirs.deinit();
    var ours = try filteredGitmodules();
    defer ours.deinit();
    try compare(&theirs, &ours, 0, .{ .args = &.{"other"}, .options = .{ .pathspecs = &.{"other"}, .grants = .{ .programs = .{ .environ = &environ }, .hooks = null, .filters = .none } } });
}

test "rm stages .gitmodules under the attributes it has, and refuses one with a change not staged, as git's does" {
    for ([_]bool{ false, true }, 0..) |changed, n| {
        var theirs = try submodules(.none);
        defer theirs.deinit();
        var ours = try submodules(.none);
        defer ours.deinit();
        for ([_]*testgit.Repo{ &theirs, &ours }) |repo| {
            try repo.writeFile(io, ".gitattributes", ".gitmodules text eol=crlf\n");
            try repo.exec(io, &.{ "add", ".gitattributes" });
            try repo.exec(io, &.{ "commit", "-q", "-m", "attributes" });
            const text = try repo.dir.readFileAlloc(io, ".gitmodules", gpa, .unlimited);
            defer gpa.free(text);
            const crlf = try std.mem.replaceOwned(u8, gpa, text, "\n", "\r\n");
            defer gpa.free(crlf);
            try repo.writeFile(io, ".gitmodules", crlf);
            // git takes a file of another size than the index's for changed.
            try repo.exec(io, &.{ "add", ".gitmodules" });
            if (!changed) continue;
            const edited = try std.mem.concat(gpa, u8, &.{ crlf, "\tupdate = none\r\n" });
            defer gpa.free(edited);
            try repo.writeFile(io, ".gitmodules", edited);
        }
        try compare(&theirs, &ours, n, .{ .args = &.{"sub"}, .options = .{ .pathspecs = &.{"sub"}, .grants = .none } });
        const kept = if (ours.dir.access(io, "sub/s", .{})) |_| true else |_| false;
        try expect.equal(changed, kept);
    }
}

/// A cone-mode sparse checkout of `keep`: `out` is outside it.
pub fn sparse() !testgit.Repo {
    return testgit.Repo.copyOfKept(gpa, io, buildSparse, .{});
}

fn buildSparse(kept: std.mem.Allocator) !testgit.Repo {
    var repo = try testgit.Repo.init(kept, io, &.{});
    errdefer repo.deinit();
    for ([_][]const u8{ "top.txt", "keep/k.txt", "out/o.txt" }) |path| try repo.writeFile(io, path, "first\n");
    try repo.exec(io, &.{ "add", "." });
    try repo.exec(io, &.{ "commit", "-qm", "one" });
    try repo.exec(io, &.{ "sparse-checkout", "set", "keep" });
    return repo;
}

test "rm leaves what lies outside the sparse cone, unless asked, as git's does" {
    const cases = [_]Case{
        .{ .args = &.{"out/o.txt"}, .options = .{ .pathspecs = &.{"out/o.txt"}, .grants = .none } },
        .{ .args = &.{ "--sparse", "out/o.txt" }, .options = .{ .pathspecs = &.{"out/o.txt"}, .sparse = true, .grants = .none } },
        .{ .args = &.{ "-r", "--sparse", "out" }, .options = .{ .pathspecs = &.{"out"}, .sparse = true, .recursive = true, .grants = .none } },
        .{ .args = &.{"*.txt"}, .options = .{ .pathspecs = &.{"*.txt"}, .grants = .none } },
        .{ .args = &.{ "top.txt", "out/o.txt" }, .options = .{ .pathspecs = &.{ "top.txt", "out/o.txt" }, .grants = .none } },
    };
    for (cases, 0..) |case, n| {
        var theirs = try sparse();
        defer theirs.deinit();
        var ours = try sparse();
        defer ours.deinit();
        try compare(&theirs, &ours, n, case);
    }
}

test "rm leaves a file outside the sparse cone that is on the disk after all, unless asked, as git's does" {
    const cases = [_]Case{
        .{ .args = &.{"out/o.txt"}, .options = .{ .pathspecs = &.{"out/o.txt"}, .grants = .none } },
        .{ .args = &.{"*.txt"}, .options = .{ .pathspecs = &.{"*.txt"}, .grants = .none } },
        .{ .args = &.{ "out/o.txt", ":!keep" }, .options = .{ .pathspecs = &.{ "out/o.txt", ":!keep" }, .grants = .none } },
        .{ .args = &.{ "--sparse", "out/o.txt" }, .options = .{ .pathspecs = &.{"out/o.txt"}, .sparse = true, .grants = .none } },
    };
    for (cases, 0..) |case, n| {
        var theirs = try sparse();
        defer theirs.deinit();
        var ours = try sparse();
        defer ours.deinit();
        for ([_]*testgit.Repo{ &theirs, &ours }) |repo| {
            try repo.writeFile(io, "out/o.txt", "first\n");
            try repo.exec(io, &.{ "update-index", "--no-skip-worktree", "out/o.txt" });
        }
        try compare(&theirs, &ours, n, case);
    }
}
