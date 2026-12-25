//! What each operation that moves a ref tells the repository's hooks,
//! against git: one log holds every hook's name, arguments and input in the
//! order they ran, and git's log and this package's must be the same, in
//! both ref formats. `history.zig` compares the same for a merge, a
//! cherry-pick, a revert and a rebase.

const std = @import("std");
const builtin = @import("builtin");
const expect = @import("shakedown").expect;
const Io = std.Io;
const Allocator = std.mem.Allocator;

const testgit = @import("git.zig");
const testremote = @import("remote.zig");
const history = @import("history.zig");
const branch = @import("../commit/branch.zig");
const clone_mod = @import("../transport/clone.zig");
const commit_mod = @import("../commit/commit.zig");
const config_mod = @import("../config/config.zig");
const fetch_mod = @import("../transport/fetch.zig");
const gc = @import("../maintenance/gc.zig");
const head_mod = @import("../repo/head.zig");
const hooks = @import("../hooks.zig");
const notes = @import("../commit/notes.zig");
const push_mod = @import("../transport/push.zig");
const Repository = @import("../repo/repo.zig").Repository;
const stash = @import("../commit/stash.zig");

const Pair = history.Pair;
const who = history.who;

const log_path = ".git/hook.log";

/// Every hook an operation here may run.
const logged_hooks = [_][]const u8{
    "pre-commit",            "prepare-commit-msg", "commit-msg", "post-commit",
    "post-checkout",         "post-merge",         "pre-push",   "post-rewrite",
    "reference-transaction",
};

/// `main` two commits long and `topic` at its first, a commit `stashed` as
/// `git stash create` makes one, and `ORIG_HEAD`.
fn script(io: Io, repo: *testgit.Repo) anyerror!void {
    try repo.writeFile(io, "a", "a\n");
    try repo.exec(io, &.{ "add", "a" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "one" });
    try repo.exec(io, &.{ "branch", "topic" });
    try repo.writeFile(io, "a", "b\n");
    try repo.exec(io, &.{ "commit", "-q", "-am", "two" });
    try repo.writeFile(io, "a", "c\n");
    const stashed = try repo.line(io, &.{ "stash", "create" });
    defer repo.gpa.free(stashed);
    try repo.exec(io, &.{ "tag", "stashed", stashed });
    try repo.exec(io, &.{ "reset", "-q", "--hard" });
    try repo.exec(io, &.{ "update-ref", "ORIG_HEAD", "main~1" });
}

/// Put a hook that logs its run in both copies for each of `names`; the
/// `reference-transaction` one refuses at `refused_state`, or at none when
/// that is empty.
fn installHooks(pair: *Pair, io: Io, names: []const []const u8, refused_state: []const u8) !void {
    const data = try pair.gpa.print("{s}\n{s}", .{ log_path, refused_state });
    defer pair.gpa.free(data);
    for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| for (names) |name| {
        const path = try pair.gpa.print(".git/hooks/{s}", .{name});
        defer pair.gpa.free(path);
        try testgit.fixtureHook(pair.gpa, io, r.dir, path, "log_run", data);
    };
}

/// git's side of an operation, with its hooks on: the harness turns them
/// off.
fn gitWithHooks(pair: *Pair, io: Io, args: []const []const u8) !void {
    const full = try std.mem.concat(pair.gpa, []const u8, &.{ &.{ "-c", "core.hooksPath=.git/hooks" }, args });
    defer pair.gpa.free(full);
    try pair.git.exec(io, full);
}

/// This package's side of an operation. A `null` runner runs no hook.
const Operation = *const fn (gpa: Allocator, io: Io, repo: *Repository, runner: ?*hooks.Runner) anyerror!void;

fn oursWithHooks(pair: *Pair, io: Io, operation: Operation) !void {
    var repo = try pair.open(io);
    defer repo.deinit(io);
    var runner = try repo.hookRunner(io, .{ .environ = &pair.env }, .{ .output = .ignore });
    defer runner.deinit();
    try operation(pair.gpa, io, &repo, &runner);
}

fn readLog(gpa: Allocator, io: Io, dir: Io.Dir) ![]u8 {
    return dir.readFileAlloc(io, log_path, gpa, .limited(1 << 20)) catch |err| switch (err) {
        error.FileNotFound => gpa.dupe(u8, ""),
        else => |e| return e,
    };
}

/// The two logs are the same; both are emptied for what comes next. The
/// caller's: what they held.
fn sameLogs(pair: *Pair, io: Io, what: []const u8) ![]u8 {
    const theirs = try readLog(pair.gpa, io, pair.git.dir);
    errdefer pair.gpa.free(theirs);
    const ours = try readLog(pair.gpa, io, pair.ours.dir);
    defer pair.gpa.free(ours);
    std.testing.expectEqualStrings(theirs, ours) catch |err| {
        std.debug.print("the hooks of `git {s}` differ\n", .{what});
        return err;
    };
    for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| try r.writeFile(io, log_path, "");
    return theirs;
}

fn expectSameLogs(pair: *Pair, io: Io, what: []const u8) !void {
    pair.gpa.free(try sameLogs(pair, io, what));
}

const all_refs = [_][]const u8{ "for-each-ref", "--include-root-refs", "--format=%(refname) %(objectname) %(symref)" };

fn expectSameRefs(pair: *Pair, io: Io) !void {
    const theirs = try pair.git.run(io, &all_refs);
    defer pair.gpa.free(theirs);
    const ours = try pair.ours.run(io, &all_refs);
    defer pair.gpa.free(ours);
    try std.testing.expectEqualStrings(theirs, ours);
}

const operations = struct {
    fn commit(_: Allocator, io: Io, repo: *Repository, runner: ?*hooks.Runner) anyerror!void {
        _ = try commit_mod.commit(io, repo, .{ .author = who, .committer = who, .message = "three" }, .{ .grants = .{ .programs = null, .hooks = runner, .filters = .none } });
    }

    fn attachTopic(gpa: Allocator, io: Io, repo: *Repository, runner: ?*hooks.Runner) anyerror!void {
        const head = (try repo.head(io)).?;
        defer gpa.free(head.name);
        try head_mod.attach(io, repo, "refs/heads/topic", head.oid, .{ .who = who, .message = "checkout: moving from main to topic", .hooks = runner });
    }

    fn fetch(gpa: Allocator, io: Io, repo: *Repository, runner: ?*hooks.Runner) anyerror!void {
        var outcome = try fetch_mod.fetch(gpa, io, repo, "origin", .{ .means = .none, .hooks = runner, .who = who, .prune = true });
        outcome.deinit();
    }

    fn push(gpa: Allocator, io: Io, repo: *Repository, runner: ?*hooks.Runner) anyerror!void {
        var outcome = try push_mod.push(gpa, io, repo, "origin", .{ .means = .none, .hooks = runner, .who = who, .refspecs = &.{ "main:refs/heads/pushed", ":refs/heads/added" } });
        outcome.deinit();
    }

    fn createBranch(gpa: Allocator, io: Io, repo: *Repository, runner: ?*hooks.Runner) anyerror!void {
        var made = try branch.create(gpa, io, repo, .{ .name = "new", .start = "main" }, .{ .hooks = runner, .who = who });
        made.deinit();
    }

    fn forceBranch(gpa: Allocator, io: Io, repo: *Repository, runner: ?*hooks.Runner) anyerror!void {
        var made = try branch.create(gpa, io, repo, .{ .name = "new", .start = "main~1" }, .{ .hooks = runner, .who = who, .force = true });
        made.deinit();
    }

    fn copyBranch(gpa: Allocator, io: Io, repo: *Repository, runner: ?*hooks.Runner) anyerror!void {
        _ = try branch.copy(gpa, io, repo, .{ .old = "topic", .new = "copied" }, .{ .hooks = runner, .who = who });
    }

    fn renameBranch(gpa: Allocator, io: Io, repo: *Repository, runner: ?*hooks.Runner) anyerror!void {
        _ = try branch.rename(gpa, io, repo, .{ .old = "topic", .new = "renamed" }, .{ .hooks = runner, .who = who });
    }

    fn renameOver(gpa: Allocator, io: Io, repo: *Repository, runner: ?*hooks.Runner) anyerror!void {
        _ = try branch.rename(gpa, io, repo, .{ .old = "copied", .new = "renamed" }, .{ .hooks = runner, .who = who, .force = true });
    }

    fn renameCurrent(gpa: Allocator, io: Io, repo: *Repository, runner: ?*hooks.Runner) anyerror!void {
        _ = try branch.rename(gpa, io, repo, .{ .old = "main", .new = "trunk" }, .{ .hooks = runner, .who = who });
    }

    fn packRefs(_: Allocator, io: Io, repo: *Repository, runner: ?*hooks.Runner) anyerror!void {
        try gc.packRefs(io, repo, .{ .include = &.{"*"}, .hooks = runner });
    }

    fn deleteBranches(gpa: Allocator, io: Io, repo: *Repository, runner: ?*hooks.Runner) anyerror!void {
        var outcome = try branch.delete(gpa, io, repo, .{ .names = &.{ "renamed", "new" } }, .{ .hooks = runner, .force = true });
        outcome.deinit();
    }

    fn addNote(gpa: Allocator, io: Io, repo: *Repository, runner: ?*hooks.Runner) anyerror!void {
        const head = (try repo.head(io)).?;
        defer gpa.free(head.name);
        _ = try notes.add(gpa, io, repo, head.oid, .{ .who = who, .contents = &.{.{ .text = "a note" }}, .hooks = runner });
    }

    fn storeStash(gpa: Allocator, io: Io, repo: *Repository, runner: ?*hooks.Runner) anyerror!void {
        const stashed = (try repo.refStore().resolve(gpa, io, "refs/tags/stashed")).?;
        defer gpa.free(stashed.name);
        try stash.store(io, repo, stashed.oid, .{ .who = who, .hooks = runner });
    }

    fn popStash(_: Allocator, io: Io, repo: *Repository, runner: ?*hooks.Runner) anyerror!void {
        var applied = try stash.pop(io, repo, 0, .{ .who = who, .grants = .{ .programs = null, .hooks = runner, .filters = .none } });
        applied.deinit();
    }

    fn pushStash(_: Allocator, io: Io, repo: *Repository, runner: ?*hooks.Runner) anyerror!void {
        _ = (try stash.push(io, repo, .{ .who = who, .grants = .{ .programs = null, .hooks = runner, .filters = .none } })) orelse return error.TestUnexpectedResult;
    }

    fn clearStash(_: Allocator, io: Io, repo: *Repository, runner: ?*hooks.Runner) anyerror!void {
        try stash.clear(io, repo, .{ .hooks = runner });
    }

    fn update(gpa: Allocator, io: Io, repo: *Repository, runner: ?*hooks.Runner) anyerror!void {
        const main = (try repo.refStore().resolve(gpa, io, "refs/heads/main")).?;
        defer gpa.free(main.name);
        var tx = repo.beginRefs(runner);
        defer tx.deinit(io);
        try tx.update("refs/heads/topic", .{ .direct = main.oid }, .any);
        try tx.commit(io, null);
    }

    fn deleteRef(gpa: Allocator, io: Io, repo: *Repository, runner: ?*hooks.Runner) anyerror!void {
        try repo.refStore().deleteRefs(gpa, io, &.{"refs/heads/topic"}, .{ .hooks = runner });
    }

    fn renameRef(gpa: Allocator, io: Io, repo: *Repository, runner: ?*hooks.Runner) anyerror!void {
        try repo.refStore().renameRef(gpa, io, .{ .old = "refs/heads/topic", .new = "refs/heads/moved" }, .{ .log = .{ .who = who, .message = "moved" }, .hooks = runner });
    }

    fn copyRef(gpa: Allocator, io: Io, repo: *Repository, runner: ?*hooks.Runner) anyerror!void {
        try repo.refStore().copyRef(gpa, io, .{ .old = "refs/heads/topic", .new = "refs/heads/moved" }, .{ .log = .{ .who = who, .message = "moved" }, .hooks = runner });
    }

    fn writeRoot(gpa: Allocator, io: Io, repo: *Repository, runner: ?*hooks.Runner) anyerror!void {
        const head = (try repo.head(io)).?;
        defer gpa.free(head.name);
        try repo.refStore().root().write(gpa, io, .orig_head, .{ .oid = head.oid, .hooks = runner });
    }

    fn deleteRoot(gpa: Allocator, io: Io, repo: *Repository, runner: ?*hooks.Runner) anyerror!void {
        try repo.refStore().root().delete(gpa, io, .orig_head, runner);
    }
};

test "a commit, a switch, a fetch and a push run the hooks git runs, in git's order" {
    try testgit.eachRefFormat(struct {
        fn inFormat(format: testgit.RefFormat) !void {
            const gpa = std.testing.allocator;
            const io = std.testing.io;
            var pair: Pair = undefined;
            try Pair.init(gpa, io, &pair, format, script);
            defer pair.deinit();
            // One remote for both, since `pre-push` is given its URL.
            var away = std.testing.tmpDir(.{});
            defer away.cleanup();
            const top = try testremote.absolutePath(gpa, io, away.dir);
            defer gpa.free(top);
            const url = try gpa.print("{s}/origin.git", .{top});
            defer gpa.free(url);
            if (builtin.target.os.tag == .windows) std.mem.replaceScalar(u8, url, '\\', '/');
            try pair.git.exec(io, &.{ "clone", "-q", "--bare", ".", url });
            for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| try r.addRemote(io, "origin", url);
            try installHooks(&pair, io, &logged_hooks, "");

            for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| {
                try r.writeFile(io, "a", "d\n");
                try r.exec(io, &.{ "add", "a" });
            }
            try gitWithHooks(&pair, io, &.{ "commit", "-q", "-m", "three" });
            try oursWithHooks(&pair, io, operations.commit);
            try expectSameLogs(&pair, io, "commit");
            try expectSameRefs(&pair, io);

            // `HEAD`'s move alone, as `git symbolic-ref` makes it: a switch's
            // working tree is its caller's here.
            try gitWithHooks(&pair, io, &.{ "symbolic-ref", "HEAD", "refs/heads/topic" });
            try oursWithHooks(&pair, io, operations.attachTopic);
            try expectSameLogs(&pair, io, "symbolic-ref");

            // The first makes the remote's `HEAD`.
            try gitWithHooks(&pair, io, &.{ "fetch", "-q", "--prune", "origin" });
            try oursWithHooks(&pair, io, operations.fetch);
            try expectSameLogs(&pair, io, "fetch");
            // Then one branch is gone, one moved on, and a branch and a tag
            // are new.
            const made = try pair.git.line(io, &.{ "--git-dir", url, "commit-tree", "main^{tree}", "-p", "main", "-m", "theirs" });
            defer gpa.free(made);
            try pair.git.exec(io, &.{ "--git-dir", url, "update-ref", "-d", "refs/heads/topic" });
            for ([_][]const u8{ "refs/heads/main", "refs/heads/added", "refs/tags/v2" }) |name| {
                try pair.git.exec(io, &.{ "--git-dir", url, "update-ref", name, made });
            }
            try gitWithHooks(&pair, io, &.{ "fetch", "-q", "--prune", "origin" });
            try oursWithHooks(&pair, io, operations.fetch);
            try expectSameLogs(&pair, io, "fetch --prune");
            try expectSameRefs(&pair, io);

            try gitWithHooks(&pair, io, &.{ "push", "-q", "origin", "main:refs/heads/pushed", ":refs/heads/added" });
            // The remote as it was, for the other to push to.
            try pair.git.exec(io, &.{ "--git-dir", url, "update-ref", "-d", "refs/heads/pushed" });
            try pair.git.exec(io, &.{ "--git-dir", url, "update-ref", "refs/heads/added", made });
            try oursWithHooks(&pair, io, operations.push);
            const pushed = try sameLogs(&pair, io, "push");
            defer gpa.free(pushed);
            try std.testing.expect(std.mem.startsWith(u8, pushed, "pre-push origin "));
            try expectSameRefs(&pair, io);
        }
    }.inFormat);
}

/// One ref's move by a command, and by this package.
const Step = struct { git: []const []const u8, ours: Operation };

const steps = [_]Step{
    .{ .git = &.{ "branch", "new", "main" }, .ours = operations.createBranch },
    .{ .git = &.{ "branch", "-f", "new", "main~1" }, .ours = operations.forceBranch },
    .{ .git = &.{ "branch", "-c", "topic", "copied" }, .ours = operations.copyBranch },
    .{ .git = &.{ "branch", "-m", "topic", "renamed" }, .ours = operations.renameBranch },
    .{ .git = &.{ "branch", "-M", "copied", "renamed" }, .ours = operations.renameOver },
    .{ .git = &.{ "branch", "-m", "main", "trunk" }, .ours = operations.renameCurrent },
    .{ .git = &.{ "pack-refs", "--all" }, .ours = operations.packRefs },
    .{ .git = &.{ "branch", "-q", "-D", "renamed", "new" }, .ours = operations.deleteBranches },
    .{ .git = &.{ "notes", "add", "-m", "a note", "HEAD" }, .ours = operations.addNote },
    .{ .git = &.{ "stash", "store", "stashed" }, .ours = operations.storeStash },
    .{ .git = &.{ "stash", "pop", "-q" }, .ours = operations.popStash },
    .{ .git = &.{ "stash", "store", "stashed" }, .ours = operations.storeStash },
    .{ .git = &.{ "stash", "clear" }, .ours = operations.clearStash },
    // What the pop left changed.
    .{ .git = &.{ "stash", "push", "-q" }, .ours = operations.pushStash },
    .{ .git = &.{ "update-ref", "ORIG_HEAD", "HEAD" }, .ours = operations.writeRoot },
    .{ .git = &.{ "update-ref", "-d", "ORIG_HEAD" }, .ours = operations.deleteRoot },
};

test "branches, notes, stashes, packed refs and root refs tell reference-transaction what git's commands tell it" {
    try testgit.eachRefFormat(struct {
        fn inFormat(format: testgit.RefFormat) !void {
            const gpa = std.testing.allocator;
            const io = std.testing.io;
            var pair: Pair = undefined;
            try Pair.init(gpa, io, &pair, format, script);
            defer pair.deinit();
            try installHooks(&pair, io, &logged_hooks, "");
            for (steps) |step| {
                errdefer std.debug.print("at `git {s} {s}`\n", .{ step.git[0], step.git[1] });
                try gitWithHooks(&pair, io, step.git);
                try oursWithHooks(&pair, io, step.ours);
                try expectSameLogs(&pair, io, step.git[0]);
                try expectSameRefs(&pair, io);
            }
        }
    }.inFormat);
}

test "with a null runner no hook starts, and the refs move as git moves them" {
    try testgit.eachRefFormat(struct {
        fn inFormat(format: testgit.RefFormat) !void {
            const gpa = std.testing.allocator;
            const io = std.testing.io;
            var pair: Pair = undefined;
            try Pair.init(gpa, io, &pair, format, script);
            defer pair.deinit();
            // Hooks that would refuse every move, and log that they ran.
            try installHooks(&pair, io, &logged_hooks, "preparing");
            for (steps) |step| {
                errdefer std.debug.print("at `git {s} {s}`\n", .{ step.git[0], step.git[1] });
                try pair.git.exec(io, step.git);
                var repo = try pair.open(io);
                defer repo.deinit(io);
                try step.ours(gpa, io, &repo, null);
                try expectSameRefs(&pair, io);
            }
            try expect.failure(error.FileNotFound, pair.ours.dir.access(io, log_path, .{}));
        }
    }.inFormat);
}

test "a refusing reference-transaction leaves a transaction's, a delete's, a rename's and a root ref's refs as they were, and stops no copy, as git's does" {
    try testgit.eachRefFormat(struct {
        fn inFormat(format: testgit.RefFormat) !void {
            const gpa = std.testing.allocator;
            const io = std.testing.io;
            // git tells the hook nothing of a copy, nor of a rename in a
            // reftable, so neither can be refused.
            const Case = struct { step: Step, told: bool = true };
            for ([_]Case{
                .{ .step = .{ .git = &.{ "update-ref", "refs/heads/topic", "main" }, .ours = operations.update } },
                .{ .step = .{ .git = &.{ "branch", "-D", "topic" }, .ours = operations.deleteRef } },
                .{ .step = .{ .git = &.{ "branch", "-m", "topic", "moved" }, .ours = operations.renameRef }, .told = format == .files },
                .{ .step = .{ .git = &.{ "branch", "-c", "topic", "moved" }, .ours = operations.copyRef }, .told = false },
                .{ .step = .{ .git = &.{ "update-ref", "ORIG_HEAD", "HEAD" }, .ours = operations.writeRoot } },
                .{ .step = .{ .git = &.{ "update-ref", "-d", "ORIG_HEAD" }, .ours = operations.deleteRoot } },
            }) |case| for ([_][]const u8{ "preparing", "prepared" }) |state| {
                errdefer std.debug.print("`git {s} {s}` refused at {s}\n", .{ case.step.git[0], case.step.git[1], state });
                var pair: Pair = undefined;
                try Pair.init(gpa, io, &pair, format, script);
                defer pair.deinit();
                try installHooks(&pair, io, &.{"reference-transaction"}, state);
                const before = try pair.ours.run(io, &all_refs);
                defer gpa.free(before);

                pair.git.report_failures = false;
                if (case.told) {
                    try expect.failure(error.GitFailed, gitWithHooks(&pair, io, case.step.git));
                    try expect.failure(error.HookRejected, oursWithHooks(&pair, io, case.step.ours));
                } else {
                    try gitWithHooks(&pair, io, case.step.git);
                    try oursWithHooks(&pair, io, case.step.ours);
                }
                pair.git.report_failures = true;

                const told = try sameLogs(&pair, io, case.step.git[0]);
                defer gpa.free(told);
                try expect.equal(case.told, told.len != 0);
                try expectSameRefs(&pair, io);
                const after = try pair.ours.run(io, &all_refs);
                defer gpa.free(after);
                try expect.equal(case.told, std.mem.eql(u8, before, after));
            };
        }
    }.inFormat);
}

test "a hook told of refs/stash can write the index while a stash is pushed, as under git stash push" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    try testgit.requireGit(gpa, io);
    var pair: Pair = undefined;
    try Pair.init(gpa, io, &pair, .files, script);
    defer pair.deinit();
    for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| {
        // It stages a file of its own each time, which takes the index's lock.
        try testgit.fixtureHook(gpa, io, r.dir, ".git/hooks/reference-transaction", "commit_record", "stage");
        try r.writeFile(io, "a", "d\n");
    }
    try gitWithHooks(&pair, io, &.{ "stash", "push", "-q" });
    {
        var repo = try pair.open(io);
        defer repo.deinit(io);
        var runner = try repo.hookRunner(io, .{ .environ = &pair.env }, .{ .output = .ignore });
        defer runner.deinit();
        try std.testing.expect((try stash.push(io, &repo, .{ .who = who, .grants = .{ .programs = null, .hooks = &runner, .filters = .none } })) != null);
    }
    const listed = try pair.ours.run(io, &.{ "stash", "list", "--format=%gd" });
    defer gpa.free(listed);
    try std.testing.expectEqualStrings("stash@{0}\n", listed);
    // The hook runs once more after the reset, for `ORIG_HEAD` and `HEAD`,
    // and what it stages then stays.
    const theirs = try pair.git.run(io, &.{ "status", "--porcelain" });
    defer gpa.free(theirs);
    const status = try pair.ours.run(io, &.{ "status", "--porcelain" });
    defer gpa.free(status);
    try std.testing.expectEqualStrings(theirs, status);
}

test "a clone tells the hooks its settings name what git clone tells them" {
    try testgit.eachRefFormat(struct {
        fn inFormat(format: testgit.RefFormat) !void {
            const gpa = std.testing.allocator;
            const io = std.testing.io;
            var pair: Pair = undefined;
            try Pair.init(gpa, io, &pair, format, script);
            defer pair.deinit();
            // The hooks stand outside both clones, and log beside them.
            var away = std.testing.tmpDir(.{});
            defer away.cleanup();
            const top = try testremote.absolutePath(gpa, io, away.dir);
            defer gpa.free(top);
            if (builtin.target.os.tag == .windows) std.mem.replaceScalar(u8, top, '\\', '/');
            const log = try gpa.print("{s}/hook.log\n", .{top});
            defer gpa.free(log);
            for (logged_hooks) |name| {
                const path = try gpa.print("hooks/{s}", .{name});
                defer gpa.free(path);
                try testgit.fixtureHook(gpa, io, away.dir, path, "log_run", log);
            }

            const setting = try gpa.print("core.hooksPath={s}/hooks", .{top});
            defer gpa.free(setting);
            const by_git = try gpa.print("{s}/by-git", .{top});
            defer gpa.free(by_git);
            const ref_format = try gpa.print("--ref-format={t}", .{format});
            defer gpa.free(ref_format);
            pair.git.defaults = &testgit.settings_with_hooks;
            try pair.git.exec(io, &.{ "clone", "-q", "--template=", "-c", setting, ref_format, ".", by_git });
            const theirs = try away.dir.readFileAlloc(io, "hook.log", gpa, .limited(1 << 20));
            defer gpa.free(theirs);
            try away.dir.deleteFile(io, "hook.log");

            const text = try gpa.print("[core]\n\thooksPath = {s}/hooks\n", .{top});
            defer gpa.free(text);
            var config = try config_mod.Config.parseText(gpa, text, .command);
            defer config.deinit();
            const source = try testremote.absolutePath(gpa, io, pair.git.dir);
            defer gpa.free(source);
            try away.dir.createDir(io, "by-relic", .default_dir);
            var into = try away.dir.openDir(io, "by-relic", .{ .iterate = true });
            defer into.close(io);
            var repo = try clone_mod.clone(gpa, io, source, into, .{
                .means = .{ .programs = .{ .environ = &pair.env }, .network = null },
                .hooks = .{ .output = .ignore },
                .who = who,
                .config = &config,
                .ref_format = switch (format) {
                    .files => .files,
                    .reftable => .reftable,
                },
            });
            defer repo.deinit(io);
            const ours = try away.dir.readFileAlloc(io, "hook.log", gpa, .limited(1 << 20));
            defer gpa.free(ours);
            try std.testing.expectEqualStrings(theirs, ours);
        }
    }.inFormat);
}
