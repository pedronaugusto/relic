//! `mv` held to git 2.56's: the same repository, the same operands, and
//! what each leaves compared -- the index and the tree it writes, the
//! working tree's files, a submodule's `.git` file and `core.worktree`,
//! and whether it refused.

const builtin = @import("builtin");
const std = @import("std");
const expect = @import("shakedown").expect;
const testgit = @import("../testing/git.zig");
const repo_mod = @import("../repo/repo.zig");
const fs = @import("../fs/fs.zig");
const filter = @import("../checkout/filter.zig");
const submodule = @import("../submodule/submodule.zig");
const move_mod = @import("move.zig");
const remove_test = @import("remove_test.zig");
const io = std.testing.io;
const gpa = std.testing.allocator;

/// Files and directories `mv` sorts: clean ones, one changed in the working
/// tree, one staged and never committed, one untracked, two directories.
fn fixture() !testgit.Repo {
    return testgit.Repo.copyOfKept(gpa, io, buildFixture, .{});
}

fn buildFixture(kept: std.mem.Allocator) !testgit.Repo {
    var repo = try testgit.Repo.init(kept, io, &.{});
    errdefer repo.deinit();
    for ([_][]const u8{ "a.txt", "m.txt", "dir/b.txt", "dir/sub/c.txt", "other/o.txt" }) |path| try repo.writeFile(io, path, "first\n");
    try repo.exec(io, &.{ "add", "." });
    try repo.exec(io, &.{ "commit", "-qm", "one" });
    try repo.writeFile(io, "m.txt", "changed in the working tree\n");
    try repo.writeFile(io, "n.txt", "added, never committed\n");
    try repo.exec(io, &.{ "add", "n.txt" });
    try repo.writeFile(io, "u.txt", "untracked\n");
    return repo;
}

const Case = struct { args: []const []const u8, options: move_mod.Options };

/// Run `git mv` in `theirs` and `move` in `ours`, and compare what each
/// refused and left. A case that may run programs goes through the filters
/// the configuration names.
fn compare(theirs: *testgit.Repo, ours: *testgit.Repo, n: usize, case: Case) !void {
    var args: std.ArrayList([]const u8) = .empty;
    defer args.deinit(gpa);
    try args.append(gpa, "mv");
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
        var outcome = move_mod.move(gpa, io, &native, options) catch |err| switch (err) {
            error.DirectoryIntoItself => break :blk true,
            else => |e| return e,
        };
        defer outcome.deinit();
        break :blk outcome.refused();
    };
    expect.equal(ran.code != 0, refused) catch |err| {
        std.debug.print("mv case {d}: git exited {d}: {s}\n", .{ n, ran.code, ran.stderr });
        return err;
    };
    const expected = try remove_test.state(theirs);
    defer gpa.free(expected);
    const actual = try remove_test.state(ours);
    defer gpa.free(actual);
    std.testing.expectEqualStrings(expected, actual) catch |err| {
        std.debug.print("mv case {d}: git said {s}\n", .{ n, ran.stderr });
        return err;
    };
}

test "mv renames, moves into directories and refuses what git's does" {
    const cases = [_]Case{
        .{ .args = &.{ "a.txt", "z.txt" }, .options = .{ .sources = &.{"a.txt"}, .destination = "z.txt", .grants = .none } },
        .{ .args = &.{ "a.txt", "dir" }, .options = .{ .sources = &.{"a.txt"}, .destination = "dir", .grants = .none } },
        .{ .args = &.{ "a.txt", "dir/" }, .options = .{ .sources = &.{"a.txt"}, .destination = "dir/", .grants = .none } },
        .{ .args = &.{ "dir", "newdir" }, .options = .{ .sources = &.{"dir"}, .destination = "newdir", .grants = .none } },
        .{ .args = &.{ "dir/", "newdir/" }, .options = .{ .sources = &.{"dir/"}, .destination = "newdir/", .grants = .none } },
        .{ .args = &.{ "dir/sub", "other" }, .options = .{ .sources = &.{"dir/sub"}, .destination = "other", .grants = .none } },
        .{ .args = &.{ "dir/sub", "." }, .options = .{ .sources = &.{"dir/sub"}, .destination = ".", .grants = .none } },
        .{ .args = &.{ "a.txt", "m.txt" }, .options = .{ .sources = &.{"a.txt"}, .destination = "m.txt", .grants = .none } },
        .{ .args = &.{ "-f", "a.txt", "m.txt" }, .options = .{ .sources = &.{"a.txt"}, .destination = "m.txt", .force = true, .grants = .none } },
        .{ .args = &.{ "-f", "a.txt", "other" }, .options = .{ .sources = &.{"a.txt"}, .destination = "other", .force = true, .grants = .none } },
        .{ .args = &.{ "u.txt", "x.txt" }, .options = .{ .sources = &.{"u.txt"}, .destination = "x.txt", .grants = .none } },
        .{ .args = &.{ "missing", "x.txt" }, .options = .{ .sources = &.{"missing"}, .destination = "x.txt", .grants = .none } },
        .{ .args = &.{ "dir", "dir/inner" }, .options = .{ .sources = &.{"dir"}, .destination = "dir/inner", .grants = .none } },
        .{ .args = &.{ "dir", "other" }, .options = .{ .sources = &.{"dir"}, .destination = "other", .grants = .none } },
        .{ .args = &.{ "dir/sub", "dir/b.txt" }, .options = .{ .sources = &.{"dir/sub"}, .destination = "dir/b.txt", .grants = .none } },
        .{ .args = &.{ "a.txt", "m.txt", "dir" }, .options = .{ .sources = &.{ "a.txt", "m.txt" }, .destination = "dir", .grants = .none } },
        .{ .args = &.{ "a.txt", "n.txt", "nodir" }, .options = .{ .sources = &.{ "a.txt", "n.txt" }, .destination = "nodir", .grants = .none } },
        .{ .args = &.{ "a.txt", "nodir/" }, .options = .{ .sources = &.{"a.txt"}, .destination = "nodir/", .grants = .none } },
        .{ .args = &.{ "-k", "u.txt", "a.txt", "dir" }, .options = .{ .sources = &.{ "u.txt", "a.txt" }, .destination = "dir", .skip_errors = true, .grants = .none } },
        .{ .args = &.{ "-k", "a.txt", "m.txt" }, .options = .{ .sources = &.{"a.txt"}, .destination = "m.txt", .skip_errors = true, .grants = .none } },
        .{ .args = &.{ "-n", "a.txt", "z.txt" }, .options = .{ .sources = &.{"a.txt"}, .destination = "z.txt", .dry_run = true, .grants = .none } },
        .{ .args = &.{ "m.txt", "z.txt" }, .options = .{ .sources = &.{"m.txt"}, .destination = "z.txt", .grants = .none } },
        .{ .args = &.{ "n.txt", "dir/sub" }, .options = .{ .sources = &.{"n.txt"}, .destination = "dir/sub", .grants = .none } },
        .{ .args = &.{ "dir/b.txt", "dir2" }, .options = .{ .sources = &.{"dir/b.txt"}, .destination = "dir2", .grants = .none } },
        .{ .args = &.{ "dir/sub/c.txt", "dir", "other" }, .options = .{ .sources = &.{ "dir/sub/c.txt", "dir" }, .destination = "other", .grants = .none } },
        .{ .args = &.{ "a.txt", "m.txt", "z.txt" }, .options = .{ .sources = &.{ "a.txt", "m.txt" }, .destination = "z.txt", .grants = .none } },
        .{ .args = &.{ "a.txt", "dir", "other" }, .options = .{ .sources = &.{ "a.txt", "dir" }, .destination = "other", .grants = .none } },
        .{ .args = &.{ "a.txt", "A.txt" }, .options = .{ .sources = &.{"a.txt"}, .destination = "A.txt", .grants = .none } },
        .{ .args = &.{ "dir", "Dir" }, .options = .{ .sources = &.{"dir"}, .destination = "Dir", .grants = .none } },
        // git 2.56 checks a destination's leading directory before it moves
        // anything, a dry run and a skipping run included.
        .{ .args = &.{ "a.txt", "nodir/z.txt" }, .options = .{ .sources = &.{"a.txt"}, .destination = "nodir/z.txt", .grants = .none } },
        .{ .args = &.{ "-n", "a.txt", "nodir/z.txt" }, .options = .{ .sources = &.{"a.txt"}, .destination = "nodir/z.txt", .dry_run = true, .grants = .none } },
        .{ .args = &.{ "-k", "a.txt", "nodir/z.txt" }, .options = .{ .sources = &.{"a.txt"}, .destination = "nodir/z.txt", .skip_errors = true, .grants = .none } },
        .{ .args = &.{ "a.txt", "m.txt/z.txt" }, .options = .{ .sources = &.{"a.txt"}, .destination = "m.txt/z.txt", .grants = .none } },
        .{ .args = &.{ "a.txt", "dir/sub/z.txt" }, .options = .{ .sources = &.{"a.txt"}, .destination = "dir/sub/z.txt", .grants = .none } },
    };
    for (cases, 0..) |case, n| {
        var theirs = try fixture();
        defer theirs.deinit();
        var ours = try fixture();
        defer ours.deinit();
        try compare(&theirs, &ours, n, case);
    }
}

test "mv onto a path in conflict remembers its sides, and mv below one leaves them, as git's does" {
    // The destination is `e`, a file that is written over or a directory.
    for ([_]bool{ false, true }) |directory| {
        var theirs = try fixture();
        defer theirs.deinit();
        var ours = try fixture();
        defer ours.deinit();
        for ([_]*testgit.Repo{ &theirs, &ours }) |repo| {
            try remove_test.putInConflict(repo, "e");
            if (directory) try repo.dir.createDirPath(io, "e") else try repo.writeFile(io, "e", "between them\n");
        }
        try theirs.exec(io, &.{ "mv", "-f", "a.txt", "e" });
        var native = try repo_mod.Repository.open(gpa, io, ours.dir, .{});
        defer native.deinit(io);
        var outcome = try move_mod.move(gpa, io, &native, .{ .sources = &.{"a.txt"}, .destination = "e", .force = true, .grants = .none });
        defer outcome.deinit();
        try std.testing.expect(!outcome.refused());
        for ([_][]const []const u8{ &.{ "ls-files", "-s" }, &.{ "ls-files", "--resolve-undo" } }) |args| {
            const expected = try theirs.run(io, args);
            defer gpa.free(expected);
            const actual = try ours.run(io, args);
            defer gpa.free(actual);
            try std.testing.expectEqualStrings(expected, actual);
        }
    }
}

test "mv takes a name too long for the disk for one that is not there, as git's does" {
    // git for Windows says what is wrong with such a name in other words.
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    const name: [300]u8 = @splat('n');
    const long: []const u8 = &name;
    const inside: []const u8 = &(name ++ "/z.txt".*);
    const cases = [_]Case{
        .{ .args = &.{ long, "z.txt" }, .options = .{ .sources = &.{long}, .destination = "z.txt", .grants = .none } },
        .{ .args = &.{ "a.txt", inside }, .options = .{ .sources = &.{"a.txt"}, .destination = inside, .grants = .none } },
        .{ .args = &.{ "-k", long, "a.txt", "dir" }, .options = .{ .sources = &.{ long, "a.txt" }, .destination = "dir", .skip_errors = true, .grants = .none } },
    };
    for (cases, 0..) |case, n| {
        var theirs = try fixture();
        defer theirs.deinit();
        var ours = try fixture();
        defer ours.deinit();
        try compare(&theirs, &ours, n, case);
    }
    // Nothing refuses the name before the rename does.
    var repo = try fixture();
    defer repo.deinit();
    const before = try remove_test.state(&repo);
    defer gpa.free(before);
    repo.report_failures = false;
    try expect.failure(error.GitFailed, repo.exec(io, &.{ "mv", "a.txt", long }));
    {
        var native = try repo_mod.Repository.open(gpa, io, repo.dir, .{});
        defer native.deinit(io);
        try expect.failure(error.NameTooLong, move_mod.move(gpa, io, &native, .{ .sources = &.{"a.txt"}, .destination = long, .grants = .none }));
    }
    const after = try remove_test.state(&repo);
    defer gpa.free(after);
    try std.testing.expectEqualStrings(before, after);
}

test "mv refuses a destination beyond a symbolic link, as git 2.56's does" {
    if (@import("builtin").target.os.tag == .windows) return error.SkipZigTest;
    const cases = [_]Case{
        .{ .args = &.{ "a.txt", "link/z.txt" }, .options = .{ .sources = &.{"a.txt"}, .destination = "link/z.txt", .grants = .none } },
        .{ .args = &.{ "-n", "a.txt", "link/sub/z.txt" }, .options = .{ .sources = &.{"a.txt"}, .destination = "link/sub/z.txt", .dry_run = true, .grants = .none } },
        .{ .args = &.{ "a.txt", "link" }, .options = .{ .sources = &.{"a.txt"}, .destination = "link", .grants = .none } },
    };
    for (cases, 0..) |case, n| {
        var theirs = try fixture();
        defer theirs.deinit();
        var ours = try fixture();
        defer ours.deinit();
        for ([_]*testgit.Repo{ &theirs, &ours }) |repo| try repo.dir.symLink(io, "dir", "link", .{ .is_directory = true });
        try compare(&theirs, &ours, n, case);
    }
}

test "mv takes a submodule's .gitmodules path and .git file along as git's does" {
    const Sub = struct { absorbed: bool, case: Case };
    const cases = [_]Sub{
        .{ .absorbed = false, .case = .{ .args = &.{ "sub", "sub2" }, .options = .{ .sources = &.{"sub"}, .destination = "sub2", .grants = .none } } },
        .{ .absorbed = true, .case = .{ .args = &.{ "sub", "sub2" }, .options = .{ .sources = &.{"sub"}, .destination = "sub2", .grants = .none } } },
        .{ .absorbed = true, .case = .{ .args = &.{ "sub", "other" }, .options = .{ .sources = &.{"sub"}, .destination = "other", .grants = .none } } },
        .{ .absorbed = true, .case = .{ .args = &.{ "sub", "other", "deps" }, .options = .{ .sources = &.{ "sub", "other" }, .destination = "deps", .grants = .none } } },
    };
    for (cases, 0..) |c, n| {
        var theirs = try withSubmodules(c.absorbed);
        defer theirs.deinit();
        var ours = try withSubmodules(c.absorbed);
        defer ours.deinit();
        try compare(&theirs, &ours, n, c.case);
    }

    // `.gitmodules` with changes not staged stops the move of a submodule.
    var theirs = try remove_test.submodules(.gitmodules);
    defer theirs.deinit();
    var ours = try remove_test.submodules(.gitmodules);
    defer ours.deinit();
    var native = try repo_mod.Repository.open(gpa, io, ours.dir, .{});
    defer native.deinit(io);
    try expect.failure(error.GitmodulesNotStaged, move_mod.move(gpa, io, &native, .{ .sources = &.{"other"}, .destination = "elsewhere", .grants = .none }));
    theirs.report_failures = false;
    var ran = try theirs.capture(io, &.{ "mv", "other", "elsewhere" });
    defer ran.deinit(gpa);
    try std.testing.expect(ran.code != 0);
}

test "mv stages .gitmodules through its filter, as git's does" {
    var environ = try testgit.programEnviron(gpa);
    defer environ.deinit();
    var theirs = try remove_test.filteredGitmodules();
    defer theirs.deinit();
    var ours = try remove_test.filteredGitmodules();
    defer ours.deinit();
    try compare(&theirs, &ours, 0, .{ .args = &.{ "other", "elsewhere" }, .options = .{ .sources = &.{"other"}, .destination = "elsewhere", .grants = .{ .programs = .{ .environ = &environ }, .hooks = null, .filters = .none } } });
}

test "a .gitmodules only touched is staged as its filter reads it, and one edited is not, as git mv finds" {
    var environ = try testgit.programEnviron(gpa);
    defer environ.deinit();
    for ([_]bool{ false, true }) |edited| {
        var repo = try remove_test.filteredGitmodules();
        defer repo.deinit();
        if (edited) {
            const text = try repo.readFile(io, ".gitmodules");
            defer gpa.free(text);
            // The same size: git takes another for a change, and asks no filter.
            const other = try std.mem.replaceOwned(u8, gpa, text, "./sub", "./suc");
            defer gpa.free(other);
            try std.testing.expect(!std.mem.eql(u8, text, other));
            try repo.writeFile(io, ".gitmodules", other);
        }
        // Newer than the index: only the content says what it holds.
        try fs.setTimestamps(io, repo.dir, ".gitmodules", .{ .modify_timestamp = .{ .new = .{ .nanoseconds = 2_000_000_000 * std.time.ns_per_s } } });
        repo.report_failures = false;
        var ran = try repo.capture(io, &.{ "mv", "-n", "other", "elsewhere" });
        defer ran.deinit(gpa);
        try expect.equal(edited, ran.code != 0);
        var native = try repo_mod.Repository.open(gpa, io, repo.dir, .{});
        defer native.deinit(io);
        var drivers = try native.loadFilters(io, .{});
        defer drivers.deinit(io);
        var index = try native.openIndex(io);
        defer index.deinit();
        const staged = try submodule.gitmodulesStaged(gpa, io, &native, &index, .{ .grants = .{ .programs = .{ .environ = &environ }, .hooks = null, .filters = .{ .drivers = &drivers } } });
        try expect.equal(ran.code == 0, staged);
    }
}

/// `remove_test`'s two submodules, a tracked directory `deps`, and with
/// `absorbed` their `.git` directories moved into the superproject's.
fn withSubmodules(absorbed: bool) !testgit.Repo {
    return if (absorbed) testgit.Repo.copyOfKept(gpa, io, buildWithSubmodules, .{true}) else testgit.Repo.copyOfKept(gpa, io, buildWithSubmodules, .{false});
}

fn buildWithSubmodules(kept: std.mem.Allocator, absorbed: bool) !testgit.Repo {
    var repo = try remove_test.submodulesFor(kept, .none);
    errdefer repo.deinit();
    try repo.writeFile(io, "deps/keep", "keep\n");
    try repo.exec(io, &.{ "add", "deps" });
    try repo.exec(io, &.{ "commit", "-qm", "deps" });
    if (absorbed) try repo.exec(io, &.{ "submodule", "absorbgitdirs" });
    return repo;
}

test "mv moves across the sparse cone only when asked, as git's does" {
    const cases = [_]Case{
        .{ .args = &.{ "out/o.txt", "keep/" }, .options = .{ .sources = &.{"out/o.txt"}, .destination = "keep/", .grants = .none } },
        .{ .args = &.{ "--sparse", "out/o.txt", "keep/" }, .options = .{ .sources = &.{"out/o.txt"}, .destination = "keep/", .sparse = true, .grants = .none } },
        .{ .args = &.{ "keep/k.txt", "out/" }, .options = .{ .sources = &.{"keep/k.txt"}, .destination = "out/", .grants = .none } },
        .{ .args = &.{ "--sparse", "keep/k.txt", "out/" }, .options = .{ .sources = &.{"keep/k.txt"}, .destination = "out/", .sparse = true, .grants = .none } },
        .{ .args = &.{ "--sparse", "keep/k.txt", "out/x.txt" }, .options = .{ .sources = &.{"keep/k.txt"}, .destination = "out/x.txt", .sparse = true, .grants = .none } },
        .{ .args = &.{ "-k", "out/o.txt", "top.txt", "keep/" }, .options = .{ .sources = &.{ "out/o.txt", "top.txt" }, .destination = "keep/", .skip_errors = true, .grants = .none } },
        .{ .args = &.{ "top.txt", "keep/" }, .options = .{ .sources = &.{"top.txt"}, .destination = "keep/", .grants = .none } },
    };
    for (cases, 0..) |case, n| {
        var theirs = try remove_test.sparse();
        defer theirs.deinit();
        var ours = try remove_test.sparse();
        defer ours.deinit();
        try compare(&theirs, &ours, n, case);
    }

    // A file with changes moved out of the cone stays on the disk.
    var theirs = try remove_test.sparse();
    defer theirs.deinit();
    var ours = try remove_test.sparse();
    defer ours.deinit();
    for ([_]*testgit.Repo{ &theirs, &ours }) |repo| try repo.writeFile(io, "keep/k.txt", "changed\n");
    try compare(&theirs, &ours, 100, .{ .args = &.{ "--sparse", "keep/k.txt", "out/" }, .options = .{ .sources = &.{"keep/k.txt"}, .destination = "out/", .sparse = true, .grants = .none } });
}

test "mv takes a file outside the sparse cone that is on the disk after all with what it holds, as git's does" {
    const Moved = struct { args: []const []const u8, sources: []const []const u8, to: []const u8 };
    for ([_]Moved{
        .{ .args = &.{ "--sparse", "out", "keep/" }, .sources = &.{"out"}, .to = "keep/out/o.txt" },
        .{ .args = &.{ "--sparse", "out/o.txt", "keep/" }, .sources = &.{"out/o.txt"}, .to = "keep/o.txt" },
    }, 0..) |moved, n| {
        var theirs = try remove_test.sparse();
        defer theirs.deinit();
        var ours = try remove_test.sparse();
        defer ours.deinit();
        for ([_]*testgit.Repo{ &theirs, &ours }) |repo| try repo.writeFile(io, "out/o.txt", "mine\n");
        try compare(&theirs, &ours, n, .{ .args = moved.args, .options = .{ .sources = moved.sources, .destination = "keep/", .sparse = true, .grants = .none } });
        var marks: [2][]u8 = undefined;
        for ([_]*testgit.Repo{ &theirs, &ours }, &marks) |repo, *mark| {
            const text = try repo.readFile(io, moved.to);
            defer gpa.free(text);
            try std.testing.expectEqualStrings("mine\n", text);
            // The marks as written: without the setting git takes the mark
            // from a file that is there as it reads the index.
            mark.* = try repo.run(io, &.{ "-c", "sparse.expectFilesOutsideOfPatterns=true", "ls-files", "-t" });
        }
        defer for (marks) |mark| gpa.free(mark);
        try std.testing.expectEqualStrings(marks[0], marks[1]);
    }

    // Where such files are expected the mark stays, and the file is still
    // what it was: git moves it and then dies on it.
    var ours = try remove_test.sparse();
    defer ours.deinit();
    try ours.setConfig(io, "sparse.expectFilesOutsideOfPatterns", "true");
    try ours.writeFile(io, "out/o.txt", "mine\n");
    var native = try repo_mod.Repository.open(gpa, io, ours.dir, .{});
    defer native.deinit(io);
    var outcome = try move_mod.move(gpa, io, &native, .{ .sources = &.{"out"}, .destination = "keep/", .sparse = true, .grants = .none });
    defer outcome.deinit();
    const text = try ours.readFile(io, "keep/out/o.txt");
    defer gpa.free(text);
    try std.testing.expectEqualStrings("mine\n", text);
}

/// `fixture` under `core.ignoreCase`, with an untracked file in `dir`, and
/// `DIR` there as `dir` itself or, where the filesystem tells them apart,
/// beside it.
fn foldedFixture() !testgit.Repo {
    var repo = try fixture();
    errdefer repo.deinit();
    try repo.setConfig(io, "core.ignoreCase", "true");
    try repo.writeFile(io, "dir/mine", "untracked\n");
    repo.dir.createDir(io, "DIR", .default_dir) catch |err| if (err != error.PathAlreadyExists) return err;
    return repo;
}

/// What `foldedFixture` has in `dir` and in the index is still there.
fn expectWhole(repo: *testgit.Repo, listed: []const u8) !void {
    for ([_][]const u8{ "dir/b.txt", "dir/sub/c.txt", "dir/mine", "a.txt" }) |path| try repo.dir.access(io, path, .{});
    const now = try repo.run(io, &.{ "ls-files", "-s" });
    defer gpa.free(now);
    try std.testing.expectEqualStrings(listed, now);
}

test "mv of a directory out of the sparse cone leaves what no entry has where it is" {
    var ours = try remove_test.sparse();
    defer ours.deinit();
    try ours.writeFile(io, "keep/mine", "untracked\n");
    try ours.dir.createDirPath(io, "keep/empty/deep");
    var native = try repo_mod.Repository.open(gpa, io, ours.dir, .{});
    defer native.deinit(io);
    var outcome = try move_mod.move(gpa, io, &native, .{ .sources = &.{"keep"}, .destination = "out", .sparse = true, .grants = .none });
    defer outcome.deinit();
    try std.testing.expect(!outcome.refused());
    const listed = try ours.run(io, &.{ "ls-files", "-t" });
    defer gpa.free(listed);
    try std.testing.expectEqualStrings("S out/keep/k.txt\nS out/o.txt\nH top.txt\n", listed);
    const kept = try ours.readFile(io, "keep/mine");
    defer gpa.free(kept);
    try std.testing.expectEqualStrings("untracked\n", kept);
    try expect.failure(error.FileNotFound, ours.dir.access(io, "keep/k.txt", .{}));
}

test "mv under -k leaves a directory it cannot rename whole, on the disk and in the index" {
    for ([_]struct { destination: []const u8, reason: move_mod.Reason }{
        .{ .destination = "nodir/new", .reason = .destination_directory_missing },
        .{ .destination = "a.txt/new", .reason = .destination_parent_not_directory },
        .{ .destination = "DIR", .reason = .into_itself },
    }) |c| {
        var ours = try foldedFixture();
        defer ours.deinit();
        const listed = try ours.run(io, &.{ "ls-files", "-s" });
        defer gpa.free(listed);
        var native = try repo_mod.Repository.open(gpa, io, ours.dir, .{});
        defer native.deinit(io);
        var outcome = try move_mod.move(gpa, io, &native, .{ .sources = &.{"dir"}, .destination = c.destination, .skip_errors = true, .grants = .none });
        defer outcome.deinit();
        try expect.equal(@as(usize, 0), outcome.renamed.len);
        try expect.equal(@as(usize, 1), outcome.skipped.len);
        try expect.equal(c.reason, outcome.skipped[0].reason);
        try expectWhole(&ours, listed);
    }
}

test "mv that fails at a later source puts the earlier ones back" {
    var ours = try foldedFixture();
    defer ours.deinit();
    const listed = try ours.run(io, &.{ "ls-files", "-s" });
    defer gpa.free(listed);
    var native = try repo_mod.Repository.open(gpa, io, ours.dir, .{});
    defer native.deinit(io);
    try expect.failure(error.DirectoryIntoItself, move_mod.move(gpa, io, &native, .{ .sources = &.{ "a.txt", "dir" }, .destination = "DIR", .grants = .none }));
    try expectWhole(&ours, listed);
}

test "mv takes a source named twice once, or refuses it" {
    const cases = [_]Case{
        .{ .args = &.{ "dir", "dir", "other" }, .options = .{ .sources = &.{ "dir", "dir" }, .destination = "other", .grants = .none } },
        .{ .args = &.{ "-k", "dir", "dir", "other" }, .options = .{ .sources = &.{ "dir", "dir" }, .destination = "other", .skip_errors = true, .grants = .none } },
        .{ .args = &.{ "a.txt", "a.txt", "other" }, .options = .{ .sources = &.{ "a.txt", "a.txt" }, .destination = "other", .grants = .none } },
    };
    for (cases, 0..) |case, n| {
        var theirs = try fixture();
        defer theirs.deinit();
        var ours = try fixture();
        defer ours.deinit();
        try compare(&theirs, &ours, n, case);
    }

    // Outside the sparse cone, where git 2.56 aborts.
    for ([_]bool{ false, true }) |skip_errors| {
        var ours = try remove_test.sparse();
        defer ours.deinit();
        var native = try repo_mod.Repository.open(gpa, io, ours.dir, .{});
        defer native.deinit(io);
        var outcome = try move_mod.move(gpa, io, &native, .{ .sources = &.{ "out/o.txt", "out/o.txt" }, .destination = "keep/", .sparse = true, .skip_errors = skip_errors, .grants = .none });
        defer outcome.deinit();
        const refusal = if (skip_errors) outcome.skipped[0] else outcome.refusal.?;
        try expect.equal(move_mod.Reason.multiple_sources, refusal.reason);
        try expect.equal(@as(usize, @intFromBool(skip_errors)), outcome.renamed.len);
        const listed = try ours.run(io, &.{ "ls-files", "keep", "out" });
        defer gpa.free(listed);
        try std.testing.expectEqualStrings(if (skip_errors) "keep/k.txt\nkeep/o.txt\n" else "keep/k.txt\nout/o.txt\n", listed);
    }
}

test "mv writes what comes into the sparse cone under its attributes, and over nothing untracked, as git's does" {
    const case: Case = .{ .args = &.{ "--sparse", "out/o.txt", "keep/" }, .options = .{ .sources = &.{"out/o.txt"}, .destination = "keep/", .sparse = true, .grants = .none } };
    for ([_]bool{ false, true }, 0..) |in_the_way, n| {
        var theirs = try remove_test.sparse();
        defer theirs.deinit();
        var ours = try remove_test.sparse();
        defer ours.deinit();
        for ([_]*testgit.Repo{ &theirs, &ours }) |repo| {
            if (in_the_way) {
                try repo.writeFile(io, "keep/o.txt", "mine\n");
                continue;
            }
            try repo.writeFile(io, ".gitattributes", "*.txt text eol=crlf\n");
            try repo.exec(io, &.{ "add", ".gitattributes" });
            try repo.exec(io, &.{ "commit", "-qm", "attributes" });
        }
        try compare(&theirs, &ours, n, case);
        const expected = try theirs.dir.readFileAlloc(io, "keep/o.txt", gpa, .unlimited);
        defer gpa.free(expected);
        const actual = try ours.dir.readFileAlloc(io, "keep/o.txt", gpa, .unlimited);
        defer gpa.free(actual);
        try std.testing.expectEqualStrings(expected, actual);
    }
}

test "mv into the sparse cone leaves a file or a link where it needs a directory, as git's does" {
    for ([_]bool{ false, true }, 0..) |link, n| {
        if (link and builtin.target.os.tag == .windows) continue;
        var theirs = try remove_test.sparse();
        defer theirs.deinit();
        var ours = try remove_test.sparse();
        defer ours.deinit();
        for ([_]*testgit.Repo{ &theirs, &ours }) |repo| {
            if (link) try repo.dir.symLink(io, "..", "keep/at", .{}) else try repo.writeFile(io, "keep/at", "mine\n");
        }
        try compare(&theirs, &ours, n, .{
            .args = &.{ "--sparse", "out/o.txt", "keep/at/o.txt" },
            .options = .{ .sources = &.{"out/o.txt"}, .destination = "keep/at/o.txt", .sparse = true, .grants = .none },
        });
        const found = try ours.dir.statFile(io, "keep/at", .{ .follow_symlinks = false });
        try expect.equal(if (link) std.Io.File.Kind.sym_link else .file, found.kind);
    }
}

test "mv that fails after a directory moved connects the submodules in it where they were" {
    var ours = try withSubmodules(true);
    defer ours.deinit();
    try ours.exec(io, &.{ "mv", "sub", "other", "deps" });
    try ours.exec(io, &.{ "commit", "-qm", "nested" });
    try ours.setConfig(io, "core.configLockTimeout", "0");
    const before = try remove_test.state(&ours);
    defer gpa.free(before);
    // `deps/other` is connected at its new path before `deps/sub` cannot be.
    try ours.writeFile(io, ".git/modules/sub/config.lock", "");
    var native = try repo_mod.Repository.open(gpa, io, ours.dir, .{});
    defer native.deinit(io);
    try expect.failure(error.LockHeld, move_mod.move(gpa, io, &native, .{ .sources = &.{"deps"}, .destination = "moved", .grants = .none }));
    const after = try remove_test.state(&ours);
    defer gpa.free(after);
    try std.testing.expectEqualStrings(before, after);
}
