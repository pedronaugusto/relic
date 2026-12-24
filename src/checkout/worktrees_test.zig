//! checkout/worktrees.zig under faults, a cancel while `prune` judges a
//! worktree or `add` makes one, and beside git: what a submodule or an
//! unreachable worktree stops.
const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const shakedown = @import("shakedown");
const expect = @import("shakedown").expect;
const testgit = @import("../testing/git.zig");
const testing_io = @import("../testing/io.zig");
const remove_test = @import("../stage/remove_test.zig");
const branch = @import("../commit/branch.zig");
const repo_mod = @import("../repo/repo.zig");
const worktrees = @import("worktrees.zig");
const prune = worktrees.prune;

test "a cancel that lands in judging a worktree to prune is returned, not taken for one to prune" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "main");
    var main_dir = try tmp.dir.openDir(io, "main", .{ .iterate = true });
    defer main_dir.close(io);
    var repo = try repo_mod.Repository.create(gpa, io, main_dir, .{ .default_branch = "main" });
    defer repo.deinit(io);
    const base = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(base);
    // A worktree whose working tree is gone: one prune takes away.
    const gitdir_text = try std.mem.concat(gpa, u8, &.{ base, "/gone/.git\n" });
    defer gpa.free(gitdir_text);
    const Prune = struct {
        repo: *repo_mod.Repository,
        gitdir_text: []const u8,
        pub fn setUp(p: *@This(), _: *shakedown.FaultIo) !void {
            const real = std.testing.io;
            const common = p.repo.refStore().commonDir();
            try common.createDirPath(real, "worktrees/x");
            try common.writeFile(real, .{ .sub_path = "worktrees/x/gitdir", .data = p.gitdir_text });
        }
        pub fn run(p: *@This(), run_io: Io) !void {
            var outcome = try prune(std.testing.allocator, run_io, p.repo.refStore(), .{});
            outcome.deinit();
        }
        pub fn check(_: *@This(), check_io: Io, result: anyerror!void, injected: ?shakedown.Injected) !void {
            try testing_io.cancelKept(check_io, result, injected);
        }
        pub fn tearDown(_: *@This()) void {}
    };
    var p: Prune = .{ .repo = &repo, .gitdir_text = gitdir_text };
    try testing_io.everyCancel(gpa, io, &p);
}

/// `remove_test`'s repository of two submodules, and `linked`, a worktree of
/// it that git added.
fn withLinked() !testgit.Repo {
    var git = try remove_test.submodules(.none);
    errdefer git.deinit();
    try git.exec(std.testing.io, &.{ "worktree", "add", "-q", "--detach", "linked" });
    return git;
}

test "a worktree with submodules is moved never and removed only by force, as git's is" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const Case = enum { not_cloned, cloned, emptied, by_hand };
    for ([_]Case{ .not_cloned, .cloned, .emptied, .by_hand }) |case| {
        var git = try withLinked();
        defer git.deinit();
        const refused = case != .not_cloned;
        switch (case) {
            .not_cloned => {},
            .cloned => try git.exec(io, &.{ "-C", "linked", "submodule", "--quiet", "update", "--init", "sub" }),
            .emptied => {
                try git.exec(io, &.{ "-C", "linked", "submodule", "--quiet", "update", "--init", "sub" });
                try git.exec(io, &.{ "-C", "linked", "submodule", "--quiet", "deinit", "-f", "sub" });
            },
            .by_hand => {
                try git.dir.deleteDir(io, "linked/sub");
                try git.exec(io, &.{ "clone", "-q", "sub", "linked/sub" });
            },
        }
        var repo = try repo_mod.Repository.open(gpa, io, git.dir, .{});
        defer repo.deinit(io);
        const inputs: worktrees.MoveInputs = .{ .name = "linked", .new_parent = .of(git.dir), .new_name = "moved" };
        if (refused) {
            git.report_failures = false;
            for ([_][]const []const u8{ &.{ "worktree", "move", "linked", "moved" }, &.{ "worktree", "remove", "linked" } }) |args| {
                var ran = try git.capture(io, args);
                defer ran.deinit(gpa);
                try std.testing.expect(ran.code != 0);
            }
            try expect.failure(error.WorktreeHasSubmodules, worktrees.move(gpa, io, repo.commonDirectory(), inputs));
            for ([_]bool{ true, false }) |delete_files|
                try expect.failure(error.WorktreeHasSubmodules, worktrees.remove(gpa, io, repo.commonDirectory(), "linked", .{ .delete_files = delete_files }));
            // Every repository is as it was.
            try git.dir.access(io, if (case == .by_hand) "linked/sub/.git/HEAD" else ".git/worktrees/linked/modules/sub/HEAD", .{});
            try worktrees.remove(gpa, io, repo.commonDirectory(), "linked", .{ .force = true });
        } else {
            try worktrees.move(gpa, io, repo.commonDirectory(), inputs);
            try git.dir.access(io, "moved/.git", .{});
            try worktrees.remove(gpa, io, repo.commonDirectory(), "linked", .{});
        }
        try expect.failure(error.FileNotFound, git.dir.access(io, ".git/worktrees/linked", .{}));
    }
}

test "a worktree whose working tree is gone is removed, with a file where a directory above it was too, and a link that leads nowhere is not, as git's is" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const Case = enum { gone, file_above, file_there, dangling };
    for ([_]Case{ .gone, .file_above, .file_there, .dangling }) |case| {
        if (case == .dangling and builtin.target.os.tag == .windows) continue;
        var theirs = try testgit.Repo.init(gpa, io, &.{});
        defer theirs.deinit();
        var ours = try testgit.Repo.init(gpa, io, &.{});
        defer ours.deinit();
        for ([_]*testgit.Repo{ &theirs, &ours }) |git| {
            try git.writeFile(io, "a", "a\n");
            try git.exec(io, &.{ "add", "a" });
            try git.exec(io, &.{ "commit", "-qm", "one" });
            try git.exec(io, &.{ "worktree", "add", "-q", "--detach", "above/linked" });
            switch (case) {
                .gone => try git.dir.deleteTree(io, "above/linked"),
                .file_above => {
                    try git.dir.deleteTree(io, "above");
                    try git.writeFile(io, "above", "a file\n");
                },
                .file_there => {
                    try git.dir.deleteTree(io, "above/linked");
                    try git.writeFile(io, "above/linked", "a file\n");
                },
                .dangling => {
                    try git.dir.deleteTree(io, "above/linked");
                    try git.dir.symLink(io, "nowhere", "above/linked", .{});
                },
            }
        }
        const goes = case == .gone or case == .file_above;
        theirs.report_failures = false;
        var ran = try theirs.capture(io, &.{ "worktree", "remove", "above/linked" });
        defer ran.deinit(gpa);
        try expect.equal(goes, ran.code == 0);
        var repo = try repo_mod.Repository.open(gpa, io, ours.dir, .{});
        defer repo.deinit(io);
        const removed = worktrees.remove(gpa, io, repo.commonDirectory(), "linked", .{});
        if (goes) try removed else try expect.failure(error.CorruptWorktree, removed);
        for ([_]*testgit.Repo{ &theirs, &ours }) |git| {
            const admin = git.dir.access(io, ".git/worktrees/linked", .{});
            if (goes) try expect.failure(error.FileNotFound, admin) else try admin;
        }
        // The file that took a directory's place is no part of the worktree.
        if (case == .file_above) try expectFile(io, ours.dir, "above");
        if (case == .file_there) try expectFile(io, ours.dir, "above/linked");
    }
}

fn expectFile(io: Io, dir: Io.Dir, path: []const u8) !void {
    var buf: [16]u8 = undefined;
    try std.testing.expectEqualStrings("a file\n", try dir.readFile(io, path, &buf));
}

test "a worktree that cannot be reached and a long lock reason leave the listing whole, as git's does" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    try git.writeFile(io, "a", "a\n");
    try git.exec(io, &.{ "add", "-A" });
    try git.exec(io, &.{ "commit", "-q", "-m", "one" });
    for ([_][]const u8{ "far", "long", "near" }) |name| try git.exec(io, &.{ "worktree", "add", "-q", "-b", name, name });
    try git.exec(io, &.{ "branch", "unrelated" });
    // Asking for what is under a link to itself is an error of its own, not
    // that nothing is there.
    try git.dir.symLink(io, "loop", "loop", .{});
    const base = try git.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(base);
    const beyond = try std.mem.concat(gpa, u8, &.{ base, "/loop/far/.git\n" });
    defer gpa.free(beyond);
    try git.dir.writeFile(io, .{ .sub_path = ".git/worktrees/far/gitdir", .data = beyond });
    const reason: [6000]u8 = @splat('x');
    try git.dir.writeFile(io, .{ .sub_path = ".git/worktrees/long/locked", .data = &reason });

    var repo = try repo_mod.Repository.open(gpa, io, git.dir, .{});
    defer repo.deinit(io);
    var listing = try repo.listWorktrees(io);
    defer listing.deinit();
    try expect.equal(@as(usize, 3), listing.entries.len);
    try std.testing.expect(listing.find("far").?.prunable);
    try std.testing.expectEqualStrings("far", listing.find("far").?.branch.?);
    try std.testing.expect(!listing.find("near").?.prunable);
    try std.testing.expectEqualStrings(&reason, listing.find("long").?.lock_reason.?);
}

test "an add that is refused or canceled leaves nothing, and a second one succeeds" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "main");
    var main_dir = try tmp.dir.openDir(io, "main", .{ .iterate = true });
    defer main_dir.close(io);
    var repo = try repo_mod.Repository.create(gpa, io, main_dir, .{ .default_branch = "main" });
    defer repo.deinit(io);
    const Add = struct {
        repo: *repo_mod.Repository,
        parent: Io.Dir,
        dest: ?Io.Dir = null,

        pub fn setUp(a: *@This(), _: *shakedown.FaultIo) !void {
            try a.makeDest();
        }
        fn makeDest(a: *@This()) !void {
            const real = std.testing.io;
            try a.parent.createDirPath(real, "linked");
            a.dest = try a.parent.openDir(real, "linked", .{ .iterate = true });
        }
        pub fn run(a: *@This(), run_io: Io) !void {
            try a.add(run_io, .{ .branch = "side" });
        }
        fn add(a: *@This(), add_io: Io, options: worktrees.AddOptions) !void {
            var added = try worktrees.add(std.testing.allocator, add_io, a.repo.refStore(), .{ .name = "x", .dest_dir = .of(a.dest.?) }, options);
            added.admin_dir.deinit(add_io);
            added.work_dir.deinit(add_io);
            std.testing.allocator.free(added.name);
        }
        /// Whether the worktree is all there, unlocked, or not at all.
        fn expectThere(a: *@This(), there: bool) !void {
            const real = std.testing.io;
            const common = a.repo.commonDirectory();
            if (there) {
                try a.dest.?.access(real, ".git", .{});
                try common.access(real, "worktrees/x/HEAD", .{});
                try expect.failure(error.FileNotFound, common.access(real, "worktrees/x/locked", .{}));
                return;
            }
            try expect.failure(error.FileNotFound, a.dest.?.access(real, ".git", .{}));
            try expect.failure(error.FileNotFound, common.access(real, "worktrees/x", .{}));
        }
        pub fn check(a: *@This(), check_io: Io, result: anyerror!void, injected: ?shakedown.Injected) !void {
            const made = if (result) |_| true else |_| false;
            try a.expectThere(made);
            if (!made) {
                try a.add(std.testing.io, .{ .branch = "side" });
                try a.expectThere(true);
            }
            try testing_io.cancelKept(check_io, result, injected);
        }
        pub fn tearDown(a: *@This()) void {
            const real = std.testing.io;
            if (a.dest) |dest| dest.close(real);
            a.dest = null;
            a.parent.deleteTree(real, "linked") catch {};
            a.repo.commonDirectory().deleteTree(real, "worktrees") catch {};
        }
    };
    var a: Add = .{ .repo = &repo, .parent = tmp.dir };
    try testing_io.everyCancel(gpa, io, &a);

    // Neither a branch nor an object to detach at.
    try a.makeDest();
    defer a.tearDown();
    try expect.failure(error.CorruptWorktree, a.add(io, .{}));
    try a.expectThere(false);
    try a.add(io, .{ .branch = "side" });
    try a.expectThere(true);
}

/// A worktree `x`, detached, that `Move` moves to and fro and `Remove`
/// removes, its files made anew for each run.
const Linked = struct {
    repo: *repo_mod.Repository,
    parent: Io.Dir,

    const files = [_][]const u8{ "a", "b/c", "b/d", "z" };

    fn add(l: *const Linked) !void {
        const gpa = std.testing.allocator;
        const io = std.testing.io;
        try l.parent.createDirPath(io, "linked");
        var dest = try l.parent.openDir(io, "linked", .{ .iterate = true });
        defer dest.close(io);
        var added = try worktrees.add(gpa, io, l.repo.refStore(), .{ .name = "x", .dest_dir = .of(dest) }, .{ .branch = "side" });
        added.admin_dir.deinit(io);
        added.work_dir.deinit(io);
        gpa.free(added.name);
        try dest.createDirPath(io, "b");
        for (files) |path| try dest.writeFile(io, .{ .sub_path = path, .data = path });
    }

    fn there(l: *const Linked, path: []const u8) !bool {
        l.parent.access(std.testing.io, path, .{}) catch |err| switch (err) {
            error.FileNotFound => return false,
            else => |e| return e,
        };
        return true;
    }

    fn clear(l: *const Linked) void {
        const io = std.testing.io;
        for ([_][]const u8{ "linked", "moved" }) |name| l.parent.deleteTree(io, name) catch {};
        l.repo.commonDirectory().deleteTree(io, "worktrees") catch {};
    }
};

test "a move that is canceled leaves the worktree whole, at the old place or the new one, and prune keeps it" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "main");
    var main_dir = try tmp.dir.openDir(io, "main", .{ .iterate = true });
    defer main_dir.close(io);
    var repo = try repo_mod.Repository.create(gpa, io, main_dir, .{ .default_branch = "main" });
    defer repo.deinit(io);
    const Move = struct {
        linked: Linked,

        pub fn setUp(m: *@This(), _: *shakedown.FaultIo) !void {
            try m.linked.add();
        }
        pub fn run(m: *@This(), run_io: Io) !void {
            try worktrees.move(std.testing.allocator, run_io, m.linked.repo.commonDirectory(), .{ .name = "x", .new_parent = .of(m.linked.parent), .new_name = "moved" });
        }
        pub fn check(m: *@This(), check_io: Io, result: anyerror!void, injected: ?shakedown.Injected) !void {
            const real = std.testing.io;
            const moved = if (result) |_| true else |_| false;
            try expect.equal(moved, try m.linked.there("moved/z"));
            try expect.equal(!moved, try m.linked.there("linked"));
            var listing = try m.linked.repo.listWorktrees(real);
            defer listing.deinit();
            const entry = listing.find("x").?;
            try std.testing.expect(std.mem.endsWith(u8, entry.path, if (moved) "/moved" else "/linked"));
            try std.testing.expect(!entry.prunable and !entry.locked);
            var pruned = try m.linked.repo.pruneWorktrees(real, .{});
            defer pruned.deinit();
            try expect.equal(0, pruned.pruned.len);
            // Its `.git` file leads back: nothing takes it for another's.
            if (moved) try worktrees.remove(std.testing.allocator, real, m.linked.repo.commonDirectory(), "x", .{});
            try testing_io.cancelKept(check_io, result, injected);
        }
        pub fn tearDown(m: *@This()) void {
            m.linked.clear();
        }
    };
    var m: Move = .{ .linked = .{ .repo = &repo, .parent = tmp.dir } };
    try testing_io.everyCancel(gpa, io, &m);
}

test "a move whose paths cannot be written puts the files back" {
    // No name holds a line's end there.
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "main");
    var main_dir = try tmp.dir.openDir(io, "main", .{ .iterate = true });
    defer main_dir.close(io);
    var repo = try repo_mod.Repository.create(gpa, io, main_dir, .{ .default_branch = "main" });
    defer repo.deinit(io);
    const linked: Linked = .{ .repo = &repo, .parent = tmp.dir };
    try linked.add();
    // A path with a line's end in it fits no `gitdir` file.
    try tmp.dir.createDirPath(io, "two\nlines");
    var parent = try tmp.dir.openDir(io, "two\nlines", .{});
    defer parent.close(io);
    const inputs: worktrees.MoveInputs = .{ .name = "x", .new_parent = .of(parent), .new_name = "moved" };
    try expect.failure(error.InvalidWorktreeName, worktrees.move(gpa, io, repo.commonDirectory(), inputs));
    for (Linked.files) |path| {
        const at = try std.mem.concat(gpa, u8, &.{ "linked/", path });
        defer gpa.free(at);
        try std.testing.expect(try linked.there(at));
    }
    var listing = try repo.listWorktrees(io);
    defer listing.deinit();
    try std.testing.expect(!listing.find("x").?.prunable and !listing.find("x").?.locked);
    try worktrees.remove(gpa, io, repo.commonDirectory(), "x", .{});
}

test "a worktree whose gitdir file cannot be read is left out of the list, and the others are in it" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    try git.writeFile(io, "a", "a\n");
    try git.exec(io, &.{ "add", "-A" });
    try git.exec(io, &.{ "commit", "-q", "-m", "one" });
    for ([_][]const u8{ "one", "two", "three" }) |name| try git.exec(io, &.{ "worktree", "add", "-q", name });
    try git.exec(io, &.{ "branch", "other" });
    // Longer than any path, and than what is read of the file.
    const long = try gpa.alloc(u8, (1 << 20) + 1);
    defer gpa.free(long);
    @memset(long, 'x');
    try git.writeFile(io, ".git/worktrees/two/gitdir", long);
    var repo = try repo_mod.Repository.open(gpa, io, git.dir, .{});
    defer repo.deinit(io);
    var listing = try repo.listWorktrees(io);
    defer listing.deinit();
    try expect.equal(2, listing.entries.len);
    try std.testing.expect(listing.find("one") != null and listing.find("three") != null);
    // What asks which branches are checked out goes on for the others.
    var gone = try branch.delete(gpa, io, &repo, .{ .names = &.{"other"} }, .{ .force = true, .hooks = null });
    defer gone.deinit();
    try expect.equal(1, gone.deleted.len);
}

test "a removal that is canceled can be asked again and finishes" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "main");
    var main_dir = try tmp.dir.openDir(io, "main", .{ .iterate = true });
    defer main_dir.close(io);
    var repo = try repo_mod.Repository.create(gpa, io, main_dir, .{ .default_branch = "main" });
    defer repo.deinit(io);
    const Remove = struct {
        linked: Linked,

        pub fn setUp(r: *@This(), _: *shakedown.FaultIo) !void {
            try r.linked.add();
        }
        pub fn run(r: *@This(), run_io: Io) !void {
            try worktrees.remove(std.testing.allocator, run_io, r.linked.repo.commonDirectory(), "x", .{});
        }
        pub fn check(r: *@This(), check_io: Io, result: anyerror!void, injected: ?shakedown.Injected) !void {
            if (result) |_| {} else |_| r.run(std.testing.io) catch |err| switch (err) {
                // The cancel landed once all of it had gone.
                error.WorktreeNotFound => {},
                else => |e| return e,
            };
            try std.testing.expect(!try r.linked.there("linked"));
            try std.testing.expect(!try r.linked.there("main/.git/worktrees/x"));
            try testing_io.cancelKept(check_io, result, injected);
        }
        pub fn tearDown(r: *@This()) void {
            r.linked.clear();
        }
    };
    var r: Remove = .{ .linked = .{ .repo = &repo, .parent = tmp.dir } };
    try testing_io.everyCancel(gpa, io, &r);
}

test "worktree.useRelativePaths makes a worktree's paths relative when it is added, moved and repaired, as git's does" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var ours = try testgit.Repo.init(gpa, io, &.{});
    defer ours.deinit();
    var theirs = try testgit.Repo.init(gpa, io, &.{});
    defer theirs.deinit();
    for ([_]*testgit.Repo{ &ours, &theirs }) |r| {
        try r.writeFile(io, "a", "a\n");
        try r.writeFile(io, "sub/b", "b\n");
        try r.exec(io, &.{ "add", "-A" });
        try r.exec(io, &.{ "commit", "-q", "-m", "one" });
        try r.exec(io, &.{ "branch", "side" });
        try r.setConfig(io, "worktree.useRelativePaths", "true");
    }
    const Same = struct {
        fn files(a: *testgit.Repo, b: *testgit.Repo, work: []const u8) !void {
            const g = std.testing.allocator;
            const real = std.testing.io;
            const dot_git = try std.mem.concat(g, u8, &.{ work, "/.git" });
            defer g.free(dot_git);
            for ([_][]const u8{ dot_git, ".git/worktrees/linked/gitdir" }) |path| {
                const mine = try a.readFile(real, path);
                defer g.free(mine);
                const gits = try b.readFile(real, path);
                defer g.free(gits);
                try std.testing.expectEqualStrings(gits, mine);
            }
            for ([_][]const u8{ "core.repositoryformatversion", "extensions.relativeWorktrees" }) |key| {
                const mine = try a.line(real, &.{ "config", key });
                defer g.free(mine);
                const gits = try b.line(real, &.{ "config", key });
                defer g.free(gits);
                try std.testing.expectEqualStrings(gits, mine);
            }
            // git finds the repository from it.
            const top = try a.line(real, &.{ "-C", work, "rev-parse", "--abbrev-ref", "HEAD" });
            defer g.free(top);
            try std.testing.expectEqualStrings("side", top);
        }
    };
    var repo = try repo_mod.Repository.open(gpa, io, ours.dir, .{});
    defer repo.deinit(io);
    try std.testing.expect(try repo.useRelativeWorktreePaths(io));

    try theirs.exec(io, &.{ "worktree", "add", "-q", "linked", "side" });
    {
        try ours.dir.createDirPath(io, "linked");
        var dest = try ours.dir.openDir(io, "linked", .{ .iterate = true });
        defer dest.close(io);
        var added = try worktrees.add(gpa, io, repo.refStore(), .{ .name = "linked", .dest_dir = .of(dest) }, .{ .branch = "side", .relative_paths = true });
        added.admin_dir.deinit(io);
        added.work_dir.deinit(io);
        gpa.free(added.name);
    }
    try Same.files(&ours, &theirs, "linked");

    var parent = try ours.dir.openDir(io, "sub", .{});
    defer parent.close(io);
    try theirs.exec(io, &.{ "worktree", "move", "linked", "sub/moved" });
    try worktrees.move(gpa, io, repo.commonDirectory(), .{ .name = "linked", .new_parent = .of(parent), .new_name = "moved", .relative_paths = true });
    try Same.files(&ours, &theirs, "sub/moved");

    // Moved by hand, and repaired.
    for ([_]*testgit.Repo{ &ours, &theirs }) |r| try r.dir.rename("sub/moved", r.dir, "back", io);
    try theirs.exec(io, &.{ "worktree", "repair", "back" });
    var back = try ours.dir.openDir(io, "back", .{});
    defer back.close(io);
    try worktrees.repair(gpa, io, repo.commonDirectory(), .{ .name = "linked", .dest_dir = .of(back), .relative_paths = true });
    try Same.files(&ours, &theirs, "back");
}
