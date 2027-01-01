//! `--recurse-submodules` held to git 2.55's: one superproject built twice
//! by git with its dates fixed, so both have the same commits, then `git
//! checkout` or `git reset --hard` with the flag in one and relic's
//! checkout or reset with a `submodule.Mover` in the other, and what each
//! refused and left compared -- the superproject's index, files, `.git`
//! files and each repository's `core.worktree`, and every submodule's
//! `HEAD`, index and files.

const std = @import("std");
const expect = @import("shakedown").expect;
const testgit = @import("../testing/git.zig");
const suite = @import("../testing/helpers.zig");
const remove_test = @import("../stage/remove_test.zig");
const repo_mod = @import("../repo/repo.zig");
const hash = @import("../hash/hash.zig");
const worktree = @import("../checkout/checkout.zig");
const reset = @import("../worktree/reset.zig");
const submodule = @import("submodule.zig");
const io = std.testing.io;
const gpa = std.testing.allocator;

/// A superproject on `one` with the submodule `sub` (which, `nested`, has
/// `inner` of its own) at its first commit; `two` with `sub` (and `inner`)
/// moved on; `none` before `sub` was added. The repositories it was cloned
/// from are in `upstream`, which the superproject ignores. Each is built once
/// by git for the test process, and every caller's is a copy of it.
pub fn fixture(nested: bool) !testgit.Repo {
    return if (nested) testgit.Repo.copyOfKept(gpa, io, buildFixture, .{true}) else testgit.Repo.copyOfKept(gpa, io, buildFixture, .{false});
}

fn buildFixture(kept: std.mem.Allocator, nested: bool) !testgit.Repo {
    var repo = try testgit.Repo.init(kept, io, &.{});
    errdefer repo.deinit();
    try testgit.setDate(&repo.isolated.?, 1_700_000_000);
    try repo.writeFile(io, ".git/info/exclude", "upstream/\n");
    try repo.writeFile(io, "top", "top\n");
    try repo.exec(io, &.{ "add", "-A" });
    try repo.exec(io, &.{ "commit", "-qm", "base" });
    try repo.exec(io, &.{ "branch", "none" });

    try repo.exec(io, &.{ "init", "-q", "-b", "main", "upstream/inner" });
    try repo.writeFile(io, "upstream/inner/i", "i1\n");
    try repo.exec(io, &.{ "-C", "upstream/inner", "add", "-A" });
    try repo.exec(io, &.{ "-C", "upstream/inner", "commit", "-qm", "i1" });
    try repo.exec(io, &.{ "init", "-q", "-b", "main", "upstream/sub" });
    try repo.writeFile(io, "upstream/sub/s", "s1\n");
    try repo.writeFile(io, "upstream/sub/t", "t1\n");
    try repo.exec(io, &.{ "-C", "upstream/sub", "add", "-A" });
    if (nested) try repo.exec(io, &.{ "-C", "upstream/sub", "submodule", "add", "-q", "../inner", "inner" });
    try repo.exec(io, &.{ "-C", "upstream/sub", "commit", "-qm", "s1" });

    try repo.exec(io, &.{ "submodule", "add", "-q", "./upstream/sub", "sub" });
    if (nested) try repo.exec(io, &.{ "submodule", "update", "-q", "--init", "--recursive" });
    try repo.exec(io, &.{ "commit", "-qm", "one" });
    try repo.exec(io, &.{ "branch", "one" });

    try repo.writeFile(io, "upstream/inner/i", "i2\n");
    try repo.exec(io, &.{ "-C", "upstream/inner", "commit", "-qam", "i2" });
    try repo.writeFile(io, "upstream/sub/s", "s2\n");
    try repo.writeFile(io, "upstream/sub/u", "u2\n");
    try repo.exec(io, &.{ "-C", "upstream/sub", "add", "-A" });
    if (nested) {
        try repo.exec(io, &.{ "-C", "upstream/sub/inner", "pull", "-q", "origin", "main" });
        try repo.exec(io, &.{ "-C", "upstream/sub", "add", "inner" });
    }
    try repo.exec(io, &.{ "-C", "upstream/sub", "commit", "-qm", "s2" });
    try repo.exec(io, &.{ "-C", "sub", "pull", "-q", "origin", "main" });
    if (nested) try repo.exec(io, &.{ "-C", "sub", "submodule", "update", "-q", "--init", "--recursive" });
    try repo.exec(io, &.{ "commit", "-qam", "two" });
    try repo.exec(io, &.{ "branch", "two" });
    try repo.exec(io, &.{ "checkout", "-q", "--recurse-submodules", "one" });
    return repo;
}

/// What a case does to the fixture before it moves.
const Change = enum { none, modified, modified_moved, staged, untracked, ignored, inactive, filtered, sparse, unborn };

fn change(repo: *testgit.Repo, what: Change) !void {
    switch (what) {
        .none => {},
        // `t`, which `two` does not change, and `s`, which it does.
        .modified => try repo.writeFile(io, "sub/t", "local\n"),
        .modified_moved => try repo.writeFile(io, "sub/s", "local\n"),
        .staged => {
            try repo.writeFile(io, "sub/t", "staged\n");
            try repo.exec(io, &.{ "-C", "sub", "add", "t" });
        },
        .untracked => try repo.writeFile(io, "sub/u", "untracked\n"),
        // A directory of ignored files where `two` has the file `u`.
        .ignored => {
            try repo.writeFile(io, ".git/modules/sub/info/exclude", "*.log\n");
            try repo.writeFile(io, "sub/u/x.log", "ignored\n");
        },
        .inactive => try repo.setConfig(io, "submodule.sub.active", "false"),
        // `s` written in capitals, through a filter that has to run.
        .filtered => {
            try repo.writeFile(io, ".git/modules/sub/info/attributes", "s filter=up\n");
            for ([_][2][]const u8{ .{ "clean", "lower" }, .{ "smudge", "upper" } }) |pair| {
                const command = try testgit.fixtureCommand(gpa, suite.path(.process_fixture), pair[1]);
                defer gpa.free(command);
                const name = try gpa.print("filter.up.{s}", .{pair[0]});
                defer gpa.free(name);
                try repo.exec(io, &.{ "-C", "sub", "config", name, command });
            }
            try repo.exec(io, &.{ "-C", "sub", "config", "filter.up.required", "true" });
        },
        // `s`, which `two` changes, and `u`, which it adds, left out of the
        // submodule's working tree.
        .sparse => try repo.exec(io, &.{ "-C", "sub", "sparse-checkout", "set", "--no-cone", "/t" }),
        // On a branch whose ref is gone.
        .unborn => {
            try repo.exec(io, &.{ "-C", "sub", "checkout", "-q", "-b", "gone" });
            try repo.exec(io, &.{ "-C", "sub", "update-ref", "--no-deref", "-d", "refs/heads/gone" });
        },
    }
}

const Command = enum { checkout, reset_hard };

const Case = struct { nested: bool = false, change: Change = .none, command: Command = .checkout, from: []const u8 = "one", to: []const u8 };

/// The superproject's state, each submodule's `HEAD` and index, and `sub/s`
/// as it was written.
fn state(repo: *testgit.Repo) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    const top = try remove_test.state(repo);
    defer gpa.free(top);
    try out.appendSlice(gpa, top);
    if (try repo.readOptional(io, "sub/s")) |written| {
        defer gpa.free(written);
        try out.print(gpa, "sub/s: {s}", .{written});
    }
    for ([_][]const u8{ "sub", "sub/inner" }) |path| {
        const dot_git = try gpa.print("{s}/.git", .{path});
        defer gpa.free(dot_git);
        repo.dir.access(io, dot_git, .{}) catch continue;
        repo.report_failures = false;
        defer repo.report_failures = true;
        // `--branch` says `HEAD`'s commit and what `HEAD` names.
        for ([_][]const []const u8{ &.{ "ls-files", "-s", "-t" }, &.{ "status", "--porcelain=v2", "--branch", "--ignore-submodules=none" } }) |args| {
            var argv: std.ArrayList([]const u8) = .empty;
            defer argv.deinit(gpa);
            try argv.appendSlice(gpa, &.{ "-C", path });
            try argv.appendSlice(gpa, args);
            var ran = try repo.capture(io, argv.items);
            defer ran.deinit(gpa);
            try out.print(gpa, "{s} {s}: {d}\n{s}{s}", .{ path, args[0], ran.code, ran.stdout, ran.stderr });
        }
    }
    return out.toOwnedSlice(gpa);
}

fn compare(n: usize, case: Case) !void {
    var theirs = try fixture(case.nested);
    defer theirs.deinit();
    var ours = try fixture(case.nested);
    defer ours.deinit();
    if (!std.mem.eql(u8, case.from, "one")) {
        try theirs.exec(io, &.{ "checkout", "-q", "--recurse-submodules", case.from });
        try ours.exec(io, &.{ "checkout", "-q", "--recurse-submodules", case.from });
    }
    try change(&theirs, case.change);
    try change(&ours, case.change);

    theirs.report_failures = false;
    var ran = switch (case.command) {
        .checkout => try theirs.capture(io, &.{ "checkout", "-q", "--recurse-submodules", case.to }),
        .reset_hard => try theirs.capture(io, &.{ "reset", "-q", "--hard", "--recurse-submodules", case.to }),
    };
    defer ran.deinit(gpa);
    const refused = try move(&ours, case);

    expect.equal(ran.code != 0, refused) catch |err| {
        std.debug.print("case {d}: git exited {d}: {s}\n", .{ n, ran.code, ran.stderr });
        return err;
    };
    const expected = try state(&theirs);
    defer gpa.free(expected);
    const actual = try state(&ours);
    defer gpa.free(actual);
    std.testing.expectEqualStrings(expected, actual) catch |err| {
        std.debug.print("case {d}: git said {s}\n", .{ n, ran.stderr });
        return err;
    };
}

/// The case's command in `repo` through relic: whether it was refused.
fn move(repo: *testgit.Repo, case: Case) !bool {
    const spec = try gpa.print("{s}^{{tree}}", .{case.to});
    defer gpa.free(spec);
    const tree_text = try repo.line(io, &.{ "rev-parse", spec });
    defer gpa.free(tree_text);
    const tree = try hash.Oid.parse(.sha1, tree_text);
    var native = try repo_mod.Repository.open(gpa, io, repo.dir, .{});
    defer native.deinit(io);
    var locked = try native.lockIndex(io);
    defer locked.deinit(io);
    var refusal: submodule.Refusal = .{};
    var mover: submodule.Mover = .{ .gpa = gpa, .repo = &native, .index = &locked.index, .options = .{
        .hooks = null,
        .refusal = &refusal,
        .programs = .{ .environ = repo.environMap() },
    } };
    var obstructions: worktree.Obstructions = .init(gpa);
    defer obstructions.deinit();
    switch (case.command) {
        .checkout => {
            var loaded = try native.loadWorktree(io, .{ .filters = .none });
            defer loaded.deinit(io);
            var rules = loaded.rules();
            rules.submodules = mover.submodules();
            _ = worktree.checkout(gpa, io, native.workDirectory().?, .{ .index = &locked.index, .db = native.objectDatabase(), .tree = tree, .mode = .replace_staged }, .{
                .rules = rules,
                .obstructions = &obstructions,
                .programs = null,
            }) catch |err| switch (err) {
                error.SubmoduleNotUpdated, error.LocalChangesWouldBeOverwritten => return true,
                else => |e| return e,
            };
        },
        .reset_hard => reset.toTree(gpa, io, &native, .{
            .index = &locked.index,
            .tree = tree,
            .mode = .hard,
            .grants = .none,
            .submodules = mover.submodules(),
            .obstructions = &obstructions,
        }) catch |err| switch (err) {
            error.SubmoduleNotUpdated => return true,
            else => |e| return e,
        },
    }
    try locked.commit(io);
    return false;
}

/// Every case, its number its place here.
const cases = [_]Case{
    .{ .to = "two" },
    .{ .to = "two", .change = .modified },
    .{ .to = "two", .change = .modified_moved },
    .{ .to = "two", .change = .staged },
    .{ .to = "two", .change = .untracked },
    .{ .to = "two", .change = .inactive },
    .{ .to = "two", .change = .filtered },
    .{ .to = "two", .change = .sparse },
    .{ .to = "none" },
    .{ .to = "none", .change = .modified },
    .{ .from = "none", .to = "one" },
    .{ .from = "two", .to = "one" },
    .{ .to = "two", .command = .reset_hard },
    .{ .to = "two", .command = .reset_hard, .change = .modified_moved },
    .{ .to = "two", .command = .reset_hard, .change = .staged },
    .{ .to = "one", .command = .reset_hard, .change = .modified },
    .{ .to = "two", .command = .reset_hard, .change = .ignored },
    .{ .to = "two", .command = .reset_hard, .change = .filtered },
    .{ .to = "two", .command = .reset_hard, .change = .sparse },
    .{ .to = "two", .command = .reset_hard, .change = .unborn },
    .{ .to = "none", .command = .reset_hard, .change = .unborn },
    .{ .to = "none", .command = .reset_hard },
    .{ .to = "two", .nested = true },
    .{ .to = "none", .nested = true },
    .{ .from = "none", .to = "two", .nested = true },
    .{ .to = "two", .nested = true, .command = .reset_hard },
};

/// The cases `command` moves by, each in two copies of its fixture.
fn compareAll(command: Command) !void {
    for (cases, 0..) |case, n| if (case.command == command) try compare(n, case);
}

test "checkout --recurse-submodules moves submodules as git's does" {
    try compareAll(.checkout);
}

test "reset --hard --recurse-submodules moves submodules as git's does" {
    try compareAll(.reset_hard);
}

/// A merge reset of the whole repository to `tree`, moving submodules.
fn mergeReset(repo: *testgit.Repo, tree: hash.Oid) !void {
    var native = try repo_mod.Repository.open(gpa, io, repo.dir, .{});
    defer native.deinit(io);
    var locked = try native.lockIndex(io);
    defer locked.deinit(io);
    var mover: submodule.Mover = .{ .gpa = gpa, .repo = &native, .index = &locked.index, .options = .{ .hooks = null, .programs = null } };
    try reset.toTree(gpa, io, &native, .{ .index = &locked.index, .tree = tree, .mode = .merge, .grants = .none, .submodules = mover.submodules() });
    try locked.commit(io);
}

test "a merge reset puts no file over a submodule's checkout" {
    var repo = try fixture(false);
    defer repo.deinit();
    // A tree that has a file at `sub` and no `.gitmodules`.
    const blob = try repo.line(io, &.{ "rev-parse", "HEAD:top" });
    defer gpa.free(blob);
    const entry = try gpa.print("100644 blob {s}\tsub\n", .{blob});
    defer gpa.free(entry);
    const made = try repo.runInput(io, &.{"mktree"}, entry);
    defer gpa.free(made);
    const tree = try hash.Oid.parse(.sha1, std.mem.trim(u8, made, "\r\n"));

    try repo.writeFile(io, "sub/s", "edited\n");
    const before = try state(&repo);
    defer gpa.free(before);
    try expect.failure(error.LocalChangesWouldBeOverwritten, mergeReset(&repo, tree));
    const after = try state(&repo);
    defer gpa.free(after);
    try std.testing.expectEqualStrings(before, after);

    // An unpopulated submodule's empty directory makes way.
    try repo.exec(io, &.{ "submodule", "deinit", "-q", "-f", "sub" });
    try mergeReset(&repo, tree);
    const written = try repo.readFile(io, "sub");
    defer gpa.free(written);
    try std.testing.expectEqualStrings("top\n", written);
}
