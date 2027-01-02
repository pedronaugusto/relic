//! History editing against the real git.
//!
//! Each test builds one fixture twice from the same script and the same
//! fixed dates, so the two repositories are the same object for object. git
//! runs in one copy and this package in the other, and then everything git
//! reads back is compared: commit names, `git ls-files --stage`, `git status
//! --porcelain=v2`, the files in the working tree, the state files and the
//! reflogs. Where an operation stops, each side is also made to finish what
//! the other started.

const std = @import("std");
const shakedown = @import("shakedown");
const expect = shakedown.expect;
const suite = @import("helpers.zig");
const Counting = shakedown.alloc.Counting;
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const testgit = @import("git.zig");
const hash = @import("../hash/hash.zig");
const object = @import("../object/object.zig");
const repo_mod = @import("../repo/repo.zig");
const safe = @import("../repo/safe.zig");
const merging = @import("../commit/merging.zig");
const rerere = @import("../merge/rerere.zig");
const worktree = @import("../checkout/checkout.zig");
const three_way = @import("../merge/three_way.zig");
const ort = @import("../merge/ort.zig");
const signing = @import("../object/signing.zig");
const program = @import("../process.zig").program;
const fs = @import("../fs/fs.zig");
const ref_names = @import("../names.zig").ref;
const order = @import("../text.zig").order;

const Oid = hash.Oid;

/// The date every commit in a fixture is made at, and the one this package
/// is told, so a commit made on either side has the same name.
pub const when: i64 = 1_700_000_000;

/// The identity `testgit` gives git, at `when`.
pub const who: object.Signature = .{
    .name = "Fixture",
    .email = "fixture@example.com",
    .when_secs = when,
    .offset_minutes = 0,
};

/// A fixture built once for git and once for this package.
pub const Pair = struct {
    gpa: Allocator,
    env: std.process.Environ.Map,
    git: testgit.Repo,
    ours: testgit.Repo,
    /// Both copies' ref format.
    format: testgit.RefFormat,

    /// Build both copies with `script`, with git's dates fixed at `when`,
    /// their refs kept in `format`. The pair must not move once built: each
    /// copy points at `env`.
    pub fn init(gpa: Allocator, io: Io, pair: *Pair, format: testgit.RefFormat, script: *const fn (Io, *testgit.Repo) anyerror!void) !void {
        pair.gpa = gpa;
        pair.format = format;
        pair.env = try testgit.datedEnv(gpa, when);
        errdefer pair.env.deinit();
        // An editor that accepts what it is given, for a `git commit` or a
        // `git rebase --continue` that would open one.
        const editor = try testgit.fixtureCommand(gpa, suite.path(.process_fixture), "silent");
        defer gpa.free(editor);
        try pair.env.put("GIT_EDITOR", editor);
        if (try built(io, format, script, &pair.env)) |source| {
            // Both copies the one the script built: the same objects, refs
            // and files, for an index refresh each where the script ran
            // twice, every git command in it a process start.
            pair.git = try testgit.Repo.copyOf(gpa, io, source);
            errdefer pair.git.deinit();
            pair.git.environ = &pair.env;
            pair.ours = try testgit.Repo.copyOf(gpa, io, source);
            pair.ours.environ = &pair.env;
            return;
        }
        pair.git = try testgit.Repo.init(gpa, io, format.initArgs());
        errdefer pair.git.deinit();
        pair.git.environ = &pair.env;
        pair.ours = try testgit.Repo.init(gpa, io, format.initArgs());
        errdefer pair.ours.deinit();
        pair.ours.environ = &pair.env;
        try script(io, &pair.git);
        try script(io, &pair.ours);
    }

    pub fn deinit(pair: *Pair) void {
        pair.ours.deinit();
        pair.git.deinit();
        pair.env.deinit();
        pair.* = undefined;
    }

    /// Open this package's copy.
    pub fn open(pair: *Pair, io: Io) !repo_mod.Repository {
        return repo_mod.Repository.open(pair.gpa, io, pair.ours.dir, .{});
    }
};

/// The base, where another process runs git in `other` just as this one goes
/// to take the lock of `config`: before the lock, relic asks whether the file
/// is a link, and it asks that of it nowhere else.
pub const WrittenMeanwhile = shakedown.Layer(struct {
    other: *testgit.Repo,
    args: []const []const u8,
    /// How many more times it does.
    times: usize,
    failure: ?anyerror = null,
}, .{ .dirReadLink = writeBeforeLock });

fn writeBeforeLock(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, buffer: []u8) Io.Dir.ReadLinkError!usize {
    const l = WrittenMeanwhile.of(userdata);
    if (l.state.times != 0 and std.mem.eql(u8, path, "config")) {
        l.state.times -= 1;
        l.state.other.exec(l.base, l.state.args) catch |err| {
            l.state.failure = err;
        };
    }
    return l.base.vtable.dirReadLink(l.base.userdata, dir, path, buffer);
}

/// A fixture a script built in a ref format, kept for the test process, so
/// each `Pair` of that script and format copies it rather than running the
/// script again. Built on the page allocator: it outlives the test that
/// first asked for it, whose allocator checks for leaks.
const Built = struct {
    script: *const fn (Io, *testgit.Repo) anyerror!void,
    format: testgit.RefFormat,
    /// Null where a copy would not be the script's repository: a linked
    /// worktree's files name the fixture's directory by its absolute path
    /// (`copiesWhole`). Such a script runs for each copy.
    repo: ?testgit.Repo,
};

/// The fixtures built so far in this test process. Tests run one at a time
/// in it.
var built_fixtures: std.ArrayList(Built) = .empty;

/// The fixture `script` builds in `format`, built on first use with `env`'s
/// fixed dates; null where it cannot be copied (`Built.repo`).
fn built(io: Io, format: testgit.RefFormat, script: *const fn (Io, *testgit.Repo) anyerror!void, env: *std.process.Environ.Map) !?*const testgit.Repo {
    for (built_fixtures.items) |*fixture| if (fixture.script == script and fixture.format == format) {
        return if (fixture.repo) |*r| r else null;
    };
    const gpa = std.heap.page_allocator;
    var repo = try testgit.Repo.init(gpa, io, format.initArgs());
    repo.environ = env;
    script(io, &repo) catch |err| {
        repo.deinit();
        return err;
    };
    repo.environ = null;
    const copyable = try testgit.copiesWhole(gpa, io, repo.dir);
    if (!copyable) repo.deinit();
    try built_fixtures.append(gpa, .{ .script = script, .format = format, .repo = if (copyable) repo else null });
    const fixture = &built_fixtures.items[built_fixtures.items.len - 1];
    return if (fixture.repo) |*r| r else null;
}

/// Run `git` and keep going whatever it exits with; what it left is what is
/// compared.
pub fn gitMayFail(io: Io, repo: *testgit.Repo, args: []const []const u8) !void {
    const was = repo.report_failures;
    repo.report_failures = false;
    defer repo.report_failures = was;
    repo.exec(io, args) catch |err| switch (err) {
        error.GitFailed => {},
        else => |e| return e,
    };
}

fn expectSameOutput(gpa: Allocator, io: Io, a: *testgit.Repo, b: *testgit.Repo, args: []const []const u8) !void {
    const was_a = a.report_failures;
    const was_b = b.report_failures;
    a.report_failures = false;
    b.report_failures = false;
    defer a.report_failures = was_a;
    defer b.report_failures = was_b;
    const left = a.run(io, args) catch |err| switch (err) {
        error.GitFailed => try gpa.dupe(u8, "<failed>"),
        else => |e| return e,
    };
    defer gpa.free(left);
    const right = b.run(io, args) catch |err| switch (err) {
        error.GitFailed => try gpa.dupe(u8, "<failed>"),
        else => |e| return e,
    };
    defer gpa.free(right);
    std.testing.expectEqualStrings(left, right) catch |err| {
        std.debug.print("git {s} differs\n", .{args[0]});
        return err;
    };
}

/// `expectSameOutput`, keeping what both said: the caller's. `<failed>`
/// where git exited non-zero on both sides.
fn sameOutput(gpa: Allocator, io: Io, a: *testgit.Repo, b: *testgit.Repo, args: []const []const u8) ![]u8 {
    const was_a = a.report_failures;
    const was_b = b.report_failures;
    a.report_failures = false;
    b.report_failures = false;
    defer a.report_failures = was_a;
    defer b.report_failures = was_b;
    const left = a.run(io, args) catch |err| switch (err) {
        error.GitFailed => try gpa.dupe(u8, "<failed>"),
        else => |e| return e,
    };
    errdefer gpa.free(left);
    const right = b.run(io, args) catch |err| switch (err) {
        error.GitFailed => try gpa.dupe(u8, "<failed>"),
        else => |e| return e,
    };
    defer gpa.free(right);
    std.testing.expectEqualStrings(left, right) catch |err| {
        std.debug.print("git {s} differs\n", .{args[0]});
        return err;
    };
    return left;
}

fn readOrMissing(gpa: Allocator, io: Io, repo: *testgit.Repo, path: []const u8) ![]u8 {
    return repo.dir.readFileAlloc(io, path, gpa, .limited(1 << 24)) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => gpa.dupe(u8, "<missing>"),
        // A submodule's checkout, which `git status` has already compared.
        error.IsDir => gpa.dupe(u8, "<directory>"),
        else => |e| return e,
    };
}

/// Everything git reads back, compared between the two copies: `HEAD` and
/// what it names, the index, the status, every tracked file, the files
/// under `.git` in `state`, and the logs in `logs`.
pub fn expectSameState(
    pair: *Pair,
    io: Io,
    state: []const []const u8,
    logs: []const []const u8,
) !void {
    const gpa = pair.gpa;
    // Whatever this package wrote, git finds nothing wrong with it.
    try pair.ours.exec(io, &.{ "fsck", "--strict", "--no-progress", "--no-dangling" });
    // `--branch` says HEAD's commit (`branch.oid`) and what HEAD names
    // (`branch.head`), git's `rev-parse HEAD` and `symbolic-ref -q HEAD`, in
    // the same process as the status. Commits of one name are the same to
    // the byte, their parents too, and `fsck` has read this package's: the
    // log is asked for where the names differ, to say in what.
    expectSameOutput(gpa, io, &pair.git, &pair.ours, &.{ "status", "--porcelain=v2", "--branch", "--untracked-files=all" }) catch |err| {
        if (err == error.TestExpectedEqual) expectSameOutput(gpa, io, &pair.git, &pair.ours, &.{ "log", "--format=%H %P%n%an <%ae> %ad%n%cn <%ce> %cd%n%B", "--date=raw", "-5" }) catch {};
        return err;
    };
    // The stages and the resolve-undo records in one process, each record
    // tagged with what it is (`H`, `M` or `S` a stage's, `U` a resolve-undo
    // record's), so that neither list can stand for the other.
    const index = try sameOutput(gpa, io, &pair.git, &pair.ours, &.{ "ls-files", "-t", "--stage", "--resolve-undo", "-z" });
    defer gpa.free(index);

    // Each path the index names, from the stages both sides agree on: a
    // conflicted path once, though the index has a stage of it for each side.
    var entries = std.mem.splitScalar(u8, index, 0);
    var previous: []const u8 = "";
    while (entries.next()) |entry| {
        if (std.mem.startsWith(u8, entry, "U ")) continue;
        const tab = std.mem.findScalar(u8, entry, '\t') orelse continue;
        const path = entry[tab + 1 ..];
        if (std.mem.eql(u8, path, previous)) continue;
        previous = path;
        const left = try readOrMissing(gpa, io, &pair.git, path);
        defer gpa.free(left);
        const right = try readOrMissing(gpa, io, &pair.ours, path);
        defer gpa.free(right);
        std.testing.expectEqualStrings(left, right) catch |err| {
            std.debug.print("working tree file {s} differs\n", .{path});
            return err;
        };
    }
    // A root ref is a file in the files format and a record in a reftable,
    // where what git reads of each, its name and value, is what both must
    // agree on: one `for-each-ref` a side.
    var root_refs: std.ArrayList([]const u8) = .empty;
    defer root_refs.deinit(gpa);
    for (state) |name| {
        if (pair.format == .reftable and ref_names.isRootRef(name)) {
            try root_refs.append(gpa, name);
            continue;
        }
        const path = try gpa.print(".git/{s}", .{name});
        defer gpa.free(path);
        const left = try readOrMissing(gpa, io, &pair.git, path);
        defer gpa.free(left);
        const right = try readOrMissing(gpa, io, &pair.ours, path);
        defer gpa.free(right);
        std.testing.expectEqualStrings(left, right) catch |err| {
            std.debug.print("state file {s} differs\n", .{name});
            return err;
        };
    }
    if (root_refs.items.len != 0) {
        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(gpa);
        try argv.appendSlice(gpa, &.{ "for-each-ref", "--include-root-refs", "--format=%(refname) %(objectname)" });
        try argv.appendSlice(gpa, root_refs.items);
        try expectSameOutput(gpa, io, &pair.git, &pair.ours, argv.items);
    }
    if (pair.format == .reftable) {
        // No file holds a reftable's log; what git reads back of each
        // entry does: the new name, who, when and why, each entry named by
        // its ref.
        try expectSameReflogs(pair, io, logs);
        return;
    }
    for (logs) |name| {
        const path = try gpa.print(".git/logs/{s}", .{name});
        defer gpa.free(path);
        const left = try readOrMissing(gpa, io, &pair.git, path);
        defer gpa.free(left);
        const right = try readOrMissing(gpa, io, &pair.ours, path);
        defer gpa.free(right);
        std.testing.expectEqualStrings(left, right) catch |err| {
            std.debug.print("log {s} differs\n", .{name});
            return err;
        };
    }
}

/// The reflogs of `logs` as git reads them back from each copy: every log
/// in one `reflog show` a side, each entry named by its ref (`%gD`). Where
/// that fails on either side, a log neither has among them, each log alone,
/// so the others are still compared.
fn expectSameReflogs(pair: *Pair, io: Io, logs: []const []const u8) !void {
    if (logs.len == 0) return;
    const gpa = pair.gpa;
    const format = "--format=%H %gn <%ge> %gD %gs";
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(gpa);
    try argv.appendSlice(gpa, &.{ "reflog", "show", format, "--date=raw" });
    try argv.appendSlice(gpa, logs);
    try argv.append(gpa, "--");
    const all = try sameOutput(gpa, io, &pair.git, &pair.ours, argv.items);
    defer gpa.free(all);
    if (!std.mem.eql(u8, all, "<failed>") or logs.len == 1) return;
    for (logs) |name| try expectSameOutput(gpa, io, &pair.git, &pair.ours, &.{ "reflog", "show", format, "--date=raw", name, "--" });
}

//=========================================================================
// Merge
//=========================================================================

/// `main` and `topic` diverged from one base: `f` changed on both sides
/// in the same line, `t1` and `t3` added on `topic`, `m` added on `main`.
fn divergedScript(io: Io, repo: *testgit.Repo) anyerror!void {
    try repo.writeFile(io, "f", "a\nb\nc\n");
    try repo.writeFile(io, "shared", "1\n2\n3\n4\n5\n6\n7\n");
    try repo.exec(io, &.{ "add", "-A" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "base" });
    try repo.exec(io, &.{ "checkout", "-q", "-b", "topic" });
    try repo.writeFile(io, "t1", "1\n");
    try repo.exec(io, &.{ "add", "-A" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "one" });
    try repo.writeFile(io, "f", "a\nT\nc\n");
    try repo.writeFile(io, "shared", "1\n2\n3\n4\n5\n6\nseven\n");
    try repo.exec(io, &.{ "commit", "-q", "-am", "two conflicting" });
    try repo.writeFile(io, "t3", "3\n");
    try repo.exec(io, &.{ "add", "-A" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "three" });
    try repo.exec(io, &.{ "checkout", "-q", "main" });
    try repo.writeFile(io, "f", "a\nM\nc\n");
    try repo.writeFile(io, "shared", "one\n2\n3\n4\n5\n6\n7\n");
    try repo.writeFile(io, "m", "main\n");
    try repo.exec(io, &.{ "add", "-A" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "mainc" });
}

/// The same, with the conflicting change on `topic` left out, so that the
/// two branches merge cleanly.
fn cleanScript(io: Io, repo: *testgit.Repo) anyerror!void {
    try divergedScript(io, repo);
    try repo.exec(io, &.{ "checkout", "-q", "-b", "clean", "topic~2" });
    try repo.writeFile(io, "t3", "3\n");
    try repo.writeFile(io, "shared", "1\n2\n3\n4\n5\n6\nseven\n");
    try repo.exec(io, &.{ "add", "-A" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "three again" });
    try repo.exec(io, &.{ "checkout", "-q", "main" });
}

const merge_state = [_][]const u8{ "MERGE_HEAD", "MERGE_MSG", "MERGE_MODE", "ORIG_HEAD", "AUTO_MERGE" };
const main_logs = [_][]const u8{ "HEAD", "refs/heads/main" };

test "a conflicted merge stops exactly where git's does" {
    try testgit.eachRefFormat(struct {
        fn inFormat(format: testgit.RefFormat) !void {
            const gpa = std.testing.allocator;
            const io = std.testing.io;
            var pair: Pair = undefined;
            try Pair.init(gpa, io, &pair, format, divergedScript);
            defer pair.deinit();

            for ([_][]const u8{ "merge", "diff3", "zdiff3" }) |style| {
                try pair.git.configure(io, &.{.{ .set = .{ .name = "merge.conflictStyle", .value = style } }});
                try pair.ours.configure(io, &.{.{ .set = .{ .name = "merge.conflictStyle", .value = style } }});
                try gitMayFail(io, &pair.git, &.{ "merge", "topic" });
                {
                    var repo = try pair.open(io);
                    defer repo.deinit(io);
                    const target = try merging.resolve(gpa, io, &repo, "topic");
                    var outcome = try merging.start(gpa, io, &repo, target, .{ .who = who, .grants = .none });
                    defer outcome.deinit();
                    try expect.equal(merging.Outcome.Result.conflicted, outcome.result);
                    try expect.equal(@as(usize, 1), outcome.conflicts.len);
                    try std.testing.expectEqualStrings("f", outcome.conflicts[0].path);
                }
                try expectSameState(&pair, io, &merge_state, &main_logs);

                // Each side undoes its own merge, and they agree on what is left.
                try pair.git.exec(io, &.{ "merge", "--abort" });
                {
                    var repo = try pair.open(io);
                    defer repo.deinit(io);
                    _ = try merging.abort(gpa, io, &repo, .{ .who = who, .grants = .none });
                }
                try expectSameState(&pair, io, &merge_state, &main_logs);
            }
        }
    }.inFormat);
}

test "a clean merge commits what git commits, and a fast-forward moves as git's does" {
    try testgit.eachRefFormat(struct {
        fn inFormat(format: testgit.RefFormat) !void {
            const gpa = std.testing.allocator;
            const io = std.testing.io;
            var pair: Pair = undefined;
            try Pair.init(gpa, io, &pair, format, cleanScript);
            defer pair.deinit();

            try pair.git.exec(io, &.{ "merge", "--no-edit", "clean" });
            {
                var repo = try pair.open(io);
                defer repo.deinit(io);
                const target = try merging.resolve(gpa, io, &repo, "clean");
                var outcome = try merging.start(gpa, io, &repo, target, .{ .who = who, .grants = .none });
                defer outcome.deinit();
                try expect.equal(merging.Outcome.Result.merged, outcome.result);
            }
            try expectSameState(&pair, io, &merge_state, &main_logs);

            // A branch behind the merge fast-forwards to it.
            for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| try r.exec(io, &.{ "checkout", "-q", "-b", "behind", "main~1" });
            try pair.git.exec(io, &.{ "merge", "main" });
            {
                var repo = try pair.open(io);
                defer repo.deinit(io);
                const target = try merging.resolve(gpa, io, &repo, "main");
                var outcome = try merging.start(gpa, io, &repo, target, .{ .who = who, .grants = .none });
                defer outcome.deinit();
                try expect.equal(merging.Outcome.Result.fast_forward, outcome.result);
            }
            try expectSameState(&pair, io, &merge_state, &.{ "HEAD", "refs/heads/behind" });

            // Merging it again is nothing to do, on both sides.
            try pair.git.exec(io, &.{ "merge", "main" });
            {
                var repo = try pair.open(io);
                defer repo.deinit(io);
                const target = try merging.resolve(gpa, io, &repo, "main");
                var outcome = try merging.start(gpa, io, &repo, target, .{ .who = who, .grants = .none });
                defer outcome.deinit();
                try expect.equal(merging.Outcome.Result.up_to_date, outcome.result);
            }
            try expectSameState(&pair, io, &merge_state, &.{ "HEAD", "refs/heads/behind" });

            // `--no-ff` makes a commit where a fast-forward would do, and into a
            // branch other than main the message names the branch.
            for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| {
                try r.exec(io, &.{ "branch", "early", "topic~2" });
                try r.exec(io, &.{ "checkout", "-q", "-b", "feature", "main~1" });
            }
            try pair.git.exec(io, &.{ "merge", "--no-ff", "--no-edit", "early" });
            {
                var repo = try pair.open(io);
                defer repo.deinit(io);
                const target = try merging.resolve(gpa, io, &repo, "early");
                var outcome = try merging.start(gpa, io, &repo, target, .{ .who = who, .fast_forward = .never, .grants = .none });
                defer outcome.deinit();
                try expect.equal(merging.Outcome.Result.merged, outcome.result);
            }
            try expectSameState(&pair, io, &merge_state, &.{ "HEAD", "refs/heads/feature" });
        }
    }.inFormat);
}

test "a merge setting git dies on refuses the merge where git's does, and leaves what git leaves" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const Case = struct { key: []const u8, value: []const u8, script: *const fn (Io, *testgit.Repo) anyerror!void, err: anyerror };
    const cases = [_]Case{
        // read by the content merge, so a conflicting merge dies there
        .{ .key = "merge.conflictStyle", .value = "diff4", .script = divergedScript, .err = error.InvalidConflictStyle },
        // read before anything is merged, clean or not
        .{ .key = "commit.cleanup", .value = "tidy", .script = cleanScript, .err = error.InvalidCleanupMode },
        .{ .key = "merge.log", .value = "-1", .script = cleanScript, .err = error.InvalidMergeLog },
        .{ .key = "merge.summary", .value = "some", .script = cleanScript, .err = error.InvalidMergeLog },
    };
    // A bad value refuses the merge even with a good one after it, as git's
    // config callback dies on the entry itself.
    const later_good = [_][2][]const u8{ .{ "merge.conflictStyle", "diff3" }, .{ "commit.cleanup", "strip" }, .{ "merge.log", "0" }, .{ "merge.log", "0" } };
    for (cases, later_good) |case, good| for ([_]bool{ false, true }) |then_good| {
        var pair: Pair = undefined;
        try Pair.init(gpa, io, &pair, .files, case.script);
        defer pair.deinit();
        for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| {
            try r.setConfig(io, case.key, case.value);
            if (then_good and !std.mem.eql(u8, case.key, "commit.cleanup")) try r.exec(io, &.{ "config", "--add", good[0], good[1] });
        }
        const branch = if (case.script == cleanScript) "clean" else "topic";
        pair.git.report_failures = false;
        var theirs = try pair.git.capture(io, &.{ "merge", branch });
        defer theirs.deinit(gpa);
        errdefer std.debug.print("{s}={s}: git {d}: {s}\n", .{ case.key, case.value, theirs.code, theirs.stderr });
        try std.testing.expect(theirs.code != 0);
        {
            var repo = try pair.open(io);
            defer repo.deinit(io);
            const target = try merging.resolve(gpa, io, &repo, branch);
            try expect.failure(case.err, merging.start(gpa, io, &repo, target, .{ .who = who, .grants = .none }));
        }
        try expectSameState(&pair, io, &merge_state, &main_logs);
    };
    // `merge.summary` is `merge.log`'s old name: whichever is set last
    // decides, and off is off. (A bad value is refused wherever it is,
    // which the cases above put last.)
    var pair: Pair = undefined;
    try Pair.init(gpa, io, &pair, .files, cleanScript);
    defer pair.deinit();
    for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| {
        try r.configure(io, &.{.{ .set = .{ .name = "merge.log", .value = "true" } }});
        try r.configure(io, &.{.{ .set = .{ .name = "merge.summary", .value = "false" } }});
    }
    try pair.git.exec(io, &.{ "merge", "clean" });
    {
        var repo = try pair.open(io);
        defer repo.deinit(io);
        const target = try merging.resolve(gpa, io, &repo, "clean");
        var outcome = try merging.start(gpa, io, &repo, target, .{ .who = who, .grants = .none });
        defer outcome.deinit();
    }
    try expectSameState(&pair, io, &merge_state, &main_logs);
}

test "a merge one side stopped is concluded by the other" {
    try testgit.eachRefFormat(struct {
        fn inFormat(format: testgit.RefFormat) !void {
            const gpa = std.testing.allocator;
            const io = std.testing.io;
            var pair: Pair = undefined;
            try Pair.init(gpa, io, &pair, format, divergedScript);
            defer pair.deinit();

            // git stops, this concludes; this stops, git concludes.
            try gitMayFail(io, &pair.git, &.{ "merge", "topic" });
            {
                var repo = try pair.open(io);
                defer repo.deinit(io);
                const target = try merging.resolve(gpa, io, &repo, "topic");
                var outcome = try merging.start(gpa, io, &repo, target, .{ .who = who, .grants = .none });
                defer outcome.deinit();
            }
            for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| {
                try r.writeFile(io, "f", "a\nresolved\nc\n");
                try r.exec(io, &.{ "add", "f" });
            }
            // The copies swap roles: the one git stopped is concluded here.
            const git_stopped = &pair.git;
            const ours_stopped = &pair.ours;
            try ours_stopped.exec(io, &.{ "merge", "--continue" });
            {
                var repo = try repo_mod.Repository.open(gpa, io, git_stopped.dir, .{});
                defer repo.deinit(io);
                _ = try merging.conclude(gpa, io, &repo, .{ .who = who, .grants = .none });
            }
            try expectSameState(&pair, io, &merge_state, &main_logs);
        }
    }.inFormat);
}

test "MERGE_HEAD names its parents as git's get_merge_parent reads them: any revision, peeled to its commit" {
    try testgit.eachRefFormat(struct {
        fn inFormat(format: testgit.RefFormat) !void {
            const gpa = std.testing.allocator;
            const io = std.testing.io;
            var pair: Pair = undefined;
            try Pair.init(gpa, io, &pair, format, divergedScript);
            defer pair.deinit();
            for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| {
                try gitMayFail(io, r, &.{ "merge", "topic" });
                try r.writeFile(io, "f", "a\nresolved\nc\n");
                try r.exec(io, &.{ "add", "f" });
                // an annotated tag, which the parent is peeled from
                try r.exec(io, &.{ "tag", "-a", "-m", "tagged", "v-topic", "topic" });
                try r.writeFile(io, ".git/MERGE_HEAD", "v-topic\n");
            }
            try pair.git.exec(io, &.{ "merge", "--continue" });
            {
                var repo = try pair.open(io);
                defer repo.deinit(io);
                _ = try merging.conclude(gpa, io, &repo, .{ .who = who, .grants = .none });
            }
            try expectSameState(&pair, io, &merge_state, &main_logs);
        }
    }.inFormat);
}

test "a merge that would overwrite a local change is refused, and one it does not touch survives" {
    try testgit.eachRefFormat(struct {
        fn inFormat(format: testgit.RefFormat) !void {
            const gpa = std.testing.allocator;
            const io = std.testing.io;
            var pair: Pair = undefined;
            try Pair.init(gpa, io, &pair, format, cleanScript);
            defer pair.deinit();

            // A change to a file the merge rewrites.
            try pair.ours.writeFile(io, "shared", "local\n");
            {
                var repo = try pair.open(io);
                defer repo.deinit(io);
                const target = try merging.resolve(gpa, io, &repo, "clean");
                var blocked: three_way.Blocked = .{};
                try expect.failure(error.LocalChangesWouldBeOverwritten, merging.start(gpa, io, &repo, target, .{ .who = who, .blocked = &blocked, .grants = .none }));
                try std.testing.expectEqualStrings("shared", blocked.path());
            }
            const kept = try pair.ours.readFile(io, "shared");
            defer gpa.free(kept);
            try std.testing.expectEqualStrings("local\n", kept);

            // A change to a file it does not touch goes through the merge.
            try pair.ours.exec(io, &.{ "checkout", "--", "shared" });
            try pair.ours.writeFile(io, "m", "local main\n");
            try pair.git.writeFile(io, "m", "local main\n");
            try pair.git.exec(io, &.{ "merge", "--no-edit", "clean" });
            {
                var repo = try pair.open(io);
                defer repo.deinit(io);
                const target = try merging.resolve(gpa, io, &repo, "clean");
                var outcome = try merging.start(gpa, io, &repo, target, .{ .who = who, .grants = .none });
                defer outcome.deinit();
            }
            try expectSameState(&pair, io, &merge_state, &main_logs);
        }
    }.inFormat);
}

/// Two branches that merged each other, so a merge between their tips has
/// two merge bases, which merge cleanly into one; then both change the same
/// line of `f`.
fn crissCrossScript(io: Io, repo: *testgit.Repo) anyerror!void {
    try repo.writeFile(io, "f", "a\nb\nc\n");
    try repo.writeFile(io, "g", "1\n2\n3\n4\n5\n6\n7\n");
    try repo.exec(io, &.{ "add", "-A" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "base" });
    try repo.exec(io, &.{ "checkout", "-q", "-b", "side" });
    try repo.writeFile(io, "g", "1\n2\n3\n4\n5\n6\nseven\n");
    try repo.exec(io, &.{ "commit", "-q", "-am", "side g" });
    try repo.exec(io, &.{ "checkout", "-q", "main" });
    try repo.writeFile(io, "g", "one\n2\n3\n4\n5\n6\n7\n");
    try repo.exec(io, &.{ "commit", "-q", "-am", "main g" });
    try repo.exec(io, &.{ "branch", "main-g" });
    try repo.exec(io, &.{ "merge", "-q", "--no-edit", "side" });
    try repo.exec(io, &.{ "checkout", "-q", "side" });
    try repo.exec(io, &.{ "merge", "-q", "--no-edit", "main-g" });
    try repo.writeFile(io, "f", "a\nSIDE\nc\n");
    try repo.exec(io, &.{ "commit", "-q", "-am", "side f" });
    try repo.exec(io, &.{ "checkout", "-q", "main" });
    try repo.writeFile(io, "f", "a\nMAIN\nc\n");
    try repo.exec(io, &.{ "commit", "-q", "-am", "main f" });
}

test "a criss-cross merge folds its two bases into one, as git does" {
    try testgit.eachRefFormat(struct {
        fn inFormat(format: testgit.RefFormat) !void {
            const gpa = std.testing.allocator;
            const io = std.testing.io;
            var pair: Pair = undefined;
            try Pair.init(gpa, io, &pair, format, crissCrossScript);
            defer pair.deinit();

            for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| try r.configure(io, &.{.{ .set = .{ .name = "merge.conflictStyle", .value = "diff3" } }});
            try gitMayFail(io, &pair.git, &.{ "merge", "side" });
            {
                var repo = try pair.open(io);
                defer repo.deinit(io);
                const target = try merging.resolve(gpa, io, &repo, "side");
                var outcome = try merging.start(gpa, io, &repo, target, .{ .who = who, .grants = .none });
                defer outcome.deinit();
                try expect.equal(merging.Outcome.Result.conflicted, outcome.result);
            }
            try expectSameState(&pair, io, &merge_state, &main_logs);
            const marked = try pair.ours.readFile(io, "f");
            defer gpa.free(marked);
            try std.testing.expect(std.mem.find(u8, marked, "||||||| merged common ancestors\n") != null);
        }
    }.inFormat);
}

test "a signed-off merge with its own message, and one stopped before committing" {
    try testgit.eachRefFormat(struct {
        fn inFormat(format: testgit.RefFormat) !void {
            const gpa = std.testing.allocator;
            const io = std.testing.io;
            var pair: Pair = undefined;
            try Pair.init(gpa, io, &pair, format, cleanScript);
            defer pair.deinit();

            try pair.git.exec(io, &.{ "merge", "--no-commit", "clean" });
            {
                var repo = try pair.open(io);
                defer repo.deinit(io);
                const target = try merging.resolve(gpa, io, &repo, "clean");
                var outcome = try merging.start(gpa, io, &repo, target, .{ .who = who, .commit = false, .grants = .none });
                defer outcome.deinit();
                try expect.equal(merging.Outcome.Result.staged, outcome.result);
            }
            try expectSameState(&pair, io, &merge_state, &main_logs);
            try pair.git.exec(io, &.{ "merge", "--abort" });
            {
                var repo = try pair.open(io);
                defer repo.deinit(io);
                _ = try merging.abort(gpa, io, &repo, .{ .who = who, .grants = .none });
            }

            try pair.git.exec(io, &.{ "merge", "--signoff", "-m", "Bring in the clean work\n\nBecause it is ready.", "clean" });
            {
                var repo = try pair.open(io);
                defer repo.deinit(io);
                const target = try merging.resolve(gpa, io, &repo, "clean");
                var outcome = try merging.start(gpa, io, &repo, target, .{
                    .who = who,
                    .signoff = true,
                    .message = "Bring in the clean work\n\nBecause it is ready.",
                    .grants = .none,
                });
                defer outcome.deinit();
            }
            try expectSameState(&pair, io, &merge_state, &main_logs);
        }
    }.inFormat);
}

//=========================================================================
// Cherry-pick and revert
//=========================================================================

const sequencer = @import("../commit/sequencer.zig");
const message_mod = @import("../object/message.zig");

const pick_state = [_][]const u8{
    "sequencer/todo",   "sequencer/head", "sequencer/abort-safety", "sequencer/opts",
    "CHERRY_PICK_HEAD", "REVERT_HEAD",    "MERGE_MSG",              "AUTO_MERGE",
    "ORIG_HEAD",
};

/// The commits `git rev-list --reverse <range>` lists, in that order. The
/// slice is the caller's.
fn revList(gpa: Allocator, io: Io, repo: *testgit.Repo, range: []const u8) ![]Oid {
    const text = try repo.run(io, &.{ "rev-list", "--reverse", range });
    defer gpa.free(text);
    var out: std.ArrayList(Oid) = .empty;
    errdefer out.deinit(gpa);
    var lines = std.mem.tokenizeScalar(u8, text, '\n');
    while (lines.next()) |line| try out.append(gpa, try Oid.parse(.sha1, line));
    return out.toOwnedSlice(gpa);
}

pub fn oidOf(gpa: Allocator, io: Io, repo: *testgit.Repo, rev: []const u8) !Oid {
    const text = try repo.line(io, &.{ "rev-parse", rev });
    defer gpa.free(text);
    return Oid.parse(.sha1, text);
}

test "a cherry-pick sequence stops where git's does, and each side continues the other's" {
    try testgit.eachRefFormat(struct {
        fn inFormat(format: testgit.RefFormat) !void {
            const gpa = std.testing.allocator;
            const io = std.testing.io;
            var pair: Pair = undefined;
            try Pair.init(gpa, io, &pair, format, divergedScript);
            defer pair.deinit();

            try gitMayFail(io, &pair.git, &.{ "cherry-pick", "main..topic" });
            {
                var repo = try pair.open(io);
                defer repo.deinit(io);
                const commits = try revList(gpa, io, &pair.ours, "main..topic");
                defer gpa.free(commits);
                var outcome = try sequencer.pick(gpa, io, &repo, commits, .{ .who = who, .grants = .none });
                defer outcome.deinit();
                try expect.equal(sequencer.Stop.conflict, outcome.stopped.?);
                try expect.equal(@as(usize, 1), outcome.made.len);
            }
            try expectSameState(&pair, io, &pick_state, &main_logs);

            // Resolved the same way on both sides, and continued by the other.
            for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| {
                try r.writeFile(io, "f", "a\nresolved\nc\n");
                try r.exec(io, &.{ "add", "f" });
            }
            try pair.ours.exec(io, &.{ "cherry-pick", "--continue" });
            {
                var repo = try repo_mod.Repository.open(gpa, io, pair.git.dir, .{});
                defer repo.deinit(io);
                var outcome = try sequencer.proceed(gpa, io, &repo, .{ .who = who, .grants = .none });
                defer outcome.deinit();
                try std.testing.expect(outcome.stopped == null);
            }
            try expectSameState(&pair, io, &pick_state, &main_logs);
        }
    }.inFormat);
}

test "a pick, a rebase, a replay and a rewording copy the author's line as it stands, and an amend makes one of it, as git's do" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const replay = @import("../commit/replay.zig");
    const rewrite = @import("../commit/history.zig");
    var pair: Pair = undefined;
    try Pair.init(gpa, io, &pair, .files, cleanScript);
    defer pair.deinit();
    const main = try oidOf(gpa, io, &pair.ours, "main");
    const base = try oidOf(gpa, io, &pair.ours, "clean~1");

    // A name git gives no new commit, crud it would cut off a new one, and
    // lines that are no ident at all.
    for ([_][]const u8{
        " <joe@host> 1000000000 +0000",
        "\"Ada L.\" <ada@x> 1 +0000",
        "Ada, <ada@x> 0001 -0000",
        "Ada <ada@x>",
        "Ada",
    }) |line| {
        var odd: [2]Oid = undefined;
        for ([_]*testgit.Repo{ &pair.git, &pair.ours }, &odd) |r, *oid| {
            const tree = try r.line(io, &.{ "rev-parse", "clean^{tree}" });
            defer gpa.free(tree);
            const parent = try r.line(io, &.{ "rev-parse", "clean~1" });
            defer gpa.free(parent);
            const text = try gpa.print("tree {s}\nparent {s}\nauthor {s}\ncommitter C <c@d> 5 +0000\n\nodd\n", .{ tree, parent, line });
            defer gpa.free(text);
            const made = try r.runInput(io, &.{ "hash-object", "-t", "commit", "-w", "--literally", "--stdin" }, text);
            defer gpa.free(made);
            oid.* = try Oid.parse(.sha1, std.mem.trimEnd(u8, made, "\r\n"));
        }
        try std.testing.expect(odd[0].eql(odd[1]));
        var hex: [hash.max_hex_len]u8 = undefined;
        const name = odd[0].hex(&hex);

        for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| try r.exec(io, &.{ "checkout", "-q", "-B", "work", "main" });
        try pair.git.exec(io, &.{ "cherry-pick", name });
        {
            var repo = try pair.open(io);
            defer repo.deinit(io);
            var outcome = try sequencer.pick(gpa, io, &repo, &.{odd[1]}, .{ .who = who, .grants = .none });
            defer outcome.deinit();
            try std.testing.expect(outcome.stopped == null);
        }
        try expectSameOutput(gpa, io, &pair.git, &pair.ours, &.{ "cat-file", "commit", "HEAD" });

        for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| try r.exec(io, &.{ "checkout", "-q", "-B", "work", name });
        try pair.git.exec(io, &.{ "rebase", "main" });
        {
            var repo = try pair.open(io);
            defer repo.deinit(io);
            var outcome = try rebase.start(gpa, io, &repo, main, .{ .who = who, .onto_name = "main", .grants = .none });
            defer outcome.deinit();
            try expect.equal(rebase.Outcome.Result.done, outcome.result);
        }
        try expectSameOutput(gpa, io, &pair.git, &pair.ours, &.{ "cat-file", "commit", "HEAD" });

        for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| {
            try r.exec(io, &.{ "checkout", "-q", "main" });
            try r.exec(io, &.{ "branch", "-f", "work", name });
        }
        try pair.git.exec(io, &.{ "replay", "--onto", "main", "clean~1..work" });
        {
            var repo = try pair.open(io);
            defer repo.deinit(io);
            var base_hex: [hash.max_hex_len]u8 = undefined;
            var outcome = try replay.replay(gpa, io, &repo, .{ .include = &.{"work"}, .exclude = &.{base.hex(&base_hex)}, .target = .{ .onto = .{ .revision = "main" } } }, .{ .who = who, .grants = .none });
            defer outcome.deinit();
        }
        try expectSameOutput(gpa, io, &pair.git, &pair.ours, &.{ "cat-file", "commit", "work" });

        for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| try r.exec(io, &.{ "checkout", "-q", "-B", "work", name });
        try pair.git.exec(io, &.{ "history", "reword", "--update-refs=head", "HEAD" });
        {
            var repo = try pair.open(io);
            defer repo.deinit(io);
            var outcome = try rewrite.reword(gpa, io, &repo, .{ .commit = "HEAD", .message = "odd\n" }, .{ .who = who, .update_refs = .head, .grants = .none });
            defer outcome.deinit();
        }
        try expectSameOutput(gpa, io, &pair.git, &pair.ours, &.{ "cat-file", "commit", "HEAD" });
    }

    // `git commit --amend`, which rewords a rebase's commit, makes the line
    // anew: crud goes.
    const script = "tree {s}\nparent {s}\nauthor \"Ada\" <ada@x> 1 +0000\ncommitter C <c@d> 5 +0000\n\nodd\n";
    for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| {
        const tree = try r.line(io, &.{ "rev-parse", "clean^{tree}" });
        defer gpa.free(tree);
        const parent = try r.line(io, &.{ "rev-parse", "clean~1" });
        defer gpa.free(parent);
        const text = try gpa.print(script, .{ tree, parent });
        defer gpa.free(text);
        const made = try r.runInput(io, &.{ "hash-object", "-t", "commit", "-w", "--literally", "--stdin" }, text);
        defer gpa.free(made);
        try r.exec(io, &.{ "checkout", "-q", "-B", "work", std.mem.trimEnd(u8, made, "\r\n") });
    }
    const work = try oidOf(gpa, io, &pair.ours, "work");
    var work_hex: [hash.max_hex_len]u8 = undefined;
    const sheet = try gpa.print("reword {s} odd\n", .{work.hex(&work_hex)});
    defer gpa.free(sheet);
    try gitRebaseInteractive(io, &pair.git, sheet, &.{"main"});
    {
        var repo = try pair.open(io);
        defer repo.deinit(io);
        var outcome = try rebase.start(gpa, io, &repo, main, .{ .who = who, .onto_name = "main", .todo = sheet, .grants = .none });
        defer outcome.deinit();
        try expect.equal(rebase.Outcome.Result.done, outcome.result);
    }
    try expectSameOutput(gpa, io, &pair.git, &pair.ours, &.{ "cat-file", "commit", "HEAD" });
}

test "a stopped sequence's opts, head and abort-safety are read as git reads them, and refused where git refuses them" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const Case = struct { file: []const u8, text: []const u8, ok: bool, abort: bool = false };
    const cases = [_]Case{
        .{ .file = ".git/sequencer/opts", .text = "[options]\n\tsignoff = yes\n\tallow-ff = off\n\tdefault-msg-cleanup = default\n\tmainline = 0\n", .ok = true },
        .{ .file = ".git/sequencer/opts", .text = "[options]\n\tsignoff = 1\n", .ok = false },
        .{ .file = ".git/sequencer/opts", .text = "[options]\n\tsignoff\n", .ok = false },
        .{ .file = ".git/sequencer/opts", .text = "[options \"x\"]\n\tsignoff = true\n", .ok = false },
        .{ .file = ".git/sequencer/opts", .text = "[other]\n\tsignoff = true\n", .ok = false },
        .{ .file = ".git/sequencer/opts", .text = "[options]\n\tdefault-msg-cleanup = tidy\n", .ok = false },
        // abort reads the first line of `head`, all of it a name
        .{ .file = ".git/sequencer/head", .text = "", .ok = false, .abort = true },
        .{ .file = ".git/sequencer/abort-safety", .text = "  \n", .ok = false, .abort = true },
    };
    for (cases) |case| {
        var pair: Pair = undefined;
        try Pair.init(gpa, io, &pair, .files, divergedScript);
        defer pair.deinit();
        for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| {
            try gitMayFail(io, r, &.{ "cherry-pick", "main..topic" });
            try r.writeFile(io, case.file, case.text);
            try r.writeFile(io, "f", "a\nresolved\nc\n");
            try r.exec(io, &.{ "add", "f" });
        }
        errdefer std.debug.print("{s}: {s}\n", .{ case.file, case.text });
        pair.git.report_failures = false;
        var theirs = try pair.git.capture(io, if (case.abort) &.{ "cherry-pick", "--abort" } else &.{ "cherry-pick", "--continue" });
        defer theirs.deinit(gpa);
        try expect.equal(case.ok, theirs.code == 0);
        var repo = try pair.open(io);
        defer repo.deinit(io);
        if (case.abort) {
            try expect.failure(error.MalformedState, sequencer.abort(gpa, io, &repo, .{ .who = who, .grants = .none }));
        } else if (case.ok) {
            var outcome = try sequencer.proceed(gpa, io, &repo, .{ .who = who, .grants = .none });
            defer outcome.deinit();
            try std.testing.expect(outcome.stopped == null);
            try expectSameState(&pair, io, &pick_state, &main_logs);
        } else {
            try expect.failure(error.MalformedState, sequencer.proceed(gpa, io, &repo, .{ .who = who, .grants = .none }));
        }
    }
}

test "a pick with -x, a sign-off and the other recorded options leaves git's opts and message" {
    try testgit.eachRefFormat(struct {
        fn inFormat(format: testgit.RefFormat) !void {
            const gpa = std.testing.allocator;
            const io = std.testing.io;
            var pair: Pair = undefined;
            try Pair.init(gpa, io, &pair, format, divergedScript);
            defer pair.deinit();

            try gitMayFail(io, &pair.git, &.{ "cherry-pick", "-x", "-s", "--allow-empty", "--keep-redundant-commits", "-m", "1", "main..topic" });
            {
                var repo = try pair.open(io);
                defer repo.deinit(io);
                const commits = try revList(gpa, io, &pair.ours, "main..topic");
                defer gpa.free(commits);
                var outcome = try sequencer.pick(gpa, io, &repo, commits, .{
                    .who = who,
                    .record_origin = true,
                    .signoff = true,
                    .allow_empty = true,
                    .empty = .keep,
                    .mainline = 1,
                    .grants = .none,
                });
                defer outcome.deinit();
            }
            try expectSameState(&pair, io, &pick_state, &main_logs);

            // git skips what this stopped at, and this aborts what git stopped at
            // once the copies swap.
            try pair.ours.exec(io, &.{ "cherry-pick", "--skip" });
            {
                var repo = try repo_mod.Repository.open(gpa, io, pair.git.dir, .{});
                defer repo.deinit(io);
                var outcome = try sequencer.skip(gpa, io, &repo, .{ .who = who, .grants = .none });
                defer outcome.deinit();
            }
            try expectSameState(&pair, io, &pick_state, &main_logs);
        }
    }.inFormat);
}

test "a single pick and a revert sequence stop, abort and skip as git's do" {
    try testgit.eachRefFormat(struct {
        fn inFormat(format: testgit.RefFormat) !void {
            const gpa = std.testing.allocator;
            const io = std.testing.io;
            // A revert of a revert is "Reapply" in git's message from 2.43 on.
            var pair: Pair = undefined;
            try Pair.init(gpa, io, &pair, format, divergedScript);
            defer pair.deinit();

            // A single pick keeps no sequence.
            try gitMayFail(io, &pair.git, &.{ "cherry-pick", "topic~1" });
            {
                var repo = try pair.open(io);
                defer repo.deinit(io);
                var outcome = try sequencer.pick(gpa, io, &repo, &.{try oidOf(gpa, io, &pair.ours, "topic~1")}, .{ .who = who, .grants = .none });
                defer outcome.deinit();
                try expect.equal(sequencer.Stop.conflict, outcome.stopped.?);
            }
            try expectSameState(&pair, io, &pick_state, &main_logs);
            try pair.git.exec(io, &.{ "cherry-pick", "--abort" });
            {
                var repo = try pair.open(io);
                defer repo.deinit(io);
                try sequencer.abort(gpa, io, &repo, .{ .who = who, .grants = .none });
            }
            try expectSameState(&pair, io, &pick_state, &main_logs);

            // A revert sequence; the revert of a revert is a reapply.
            for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| {
                try r.exec(io, &.{ "checkout", "-q", "topic" });
                try r.exec(io, &.{ "revert", "--no-edit", "HEAD~2" });
                try r.writeFile(io, "f", "a\nX\nc\n");
                try r.exec(io, &.{ "commit", "-q", "-am", "x change" });
            }
            try gitMayFail(io, &pair.git, &.{ "revert", "--no-edit", "HEAD~1", "topic~3" });
            {
                var repo = try pair.open(io);
                defer repo.deinit(io);
                const commits = [_]Oid{ try oidOf(gpa, io, &pair.ours, "HEAD~1"), try oidOf(gpa, io, &pair.ours, "topic~3") };
                var outcome = try sequencer.revert(gpa, io, &repo, &commits, .{ .who = who, .grants = .none });
                defer outcome.deinit();
            }
            try expectSameState(&pair, io, &pick_state, &.{ "HEAD", "refs/heads/topic" });

            // Aborting goes back to where the sequence began, on both sides.
            try pair.git.exec(io, &.{ "revert", "--abort" });
            {
                var repo = try pair.open(io);
                defer repo.deinit(io);
                try sequencer.abort(gpa, io, &repo, .{ .who = who, .grants = .none });
            }
            try expectSameState(&pair, io, &pick_state, &.{ "HEAD", "refs/heads/topic" });
        }
    }.inFormat);
}

/// Commits whose messages exercise the trailer rules, and one that is
/// empty to begin with, on `side`; `main` has one change of its own.
fn trailersScript(io: Io, repo: *testgit.Repo) anyerror!void {
    try repo.writeFile(io, "a", "a\n");
    try repo.exec(io, &.{ "add", "-A" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "base" });
    try repo.exec(io, &.{ "checkout", "-q", "-b", "side" });
    const messages = [_][]const u8{
        "plain subject",
        "subject\n\nA body paragraph.",
        "subject\n\nAcked-by: Someone <s@example.com>",
        "subject\n\nSigned-off-by: Fixture <fixture@example.com>",
        "subject\n\nSigned-off-by: Fixture <fixture@example.com>\nReviewed-by: R <r@example.com>",
        "subject\n\nsome text\n(cherry picked from commit 1111111111111111111111111111111111111111)\nmore\nand more",
        "  \n\nleading blank lines\n\nbody  \n\n\n",
    };
    for (messages, 0..) |msg, i| {
        var name_buf: [16]u8 = undefined;
        const name = try std.mem.print(&name_buf, "f{d}", .{i});
        try repo.writeFile(io, name, name);
        try repo.exec(io, &.{ "add", "-A" });
        try repo.exec(io, &.{ "commit", "-q", "--cleanup=verbatim", "-m", msg });
    }
    try repo.exec(io, &.{ "commit", "-q", "--allow-empty", "-m", "empty from the start" });
    try repo.exec(io, &.{ "checkout", "-q", "main" });
    try repo.writeFile(io, "m", "m\n");
    try repo.exec(io, &.{ "add", "-A" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "main change" });
}

test "picked messages take -x and sign-off lines by git's trailer rules" {
    try testgit.eachRefFormat(struct {
        fn inFormat(format: testgit.RefFormat) !void {
            const gpa = std.testing.allocator;
            const io = std.testing.io;
            var pair: Pair = undefined;
            try Pair.init(gpa, io, &pair, format, trailersScript);
            defer pair.deinit();

            try pair.git.exec(io, &.{ "cherry-pick", "-x", "-s", "--allow-empty", "main..side" });
            {
                var repo = try pair.open(io);
                defer repo.deinit(io);
                const commits = try revList(gpa, io, &pair.ours, "main..side");
                defer gpa.free(commits);
                var outcome = try sequencer.pick(gpa, io, &repo, commits, .{
                    .who = who,
                    .record_origin = true,
                    .signoff = true,
                    .allow_empty = true,
                    .grants = .none,
                });
                defer outcome.deinit();
                try std.testing.expect(outcome.stopped == null);
                try expect.equal(commits.len, outcome.made.len);
            }
            try expectSameState(&pair, io, &pick_state, &main_logs);
            try expectSameOutput(gpa, io, &pair.git, &pair.ours, &.{ "log", "--format=%H%n%B", "main~8..main" });
        }
    }.inFormat);
}

/// Picks whose messages a cleanup changes: comment lines, trailing
/// whitespace and blank lines, then one that conflicts with `main`.
fn cleanupScript(io: Io, repo: *testgit.Repo) anyerror!void {
    try repo.writeFile(io, "f", "a\n");
    try repo.exec(io, &.{ "add", "-A" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "base" });
    try repo.exec(io, &.{ "checkout", "-q", "-b", "side" });
    const messages = [_][]const u8{ "subject  \n\n# a comment\nbody  \n\n\n", "\n\nsecond\n#also\n; semicolon\n", "conflicting\n# kept?\n" };
    for (messages, 0..) |msg, i| {
        if (i == messages.len - 1) {
            try repo.writeFile(io, "f", "side\n");
        } else {
            var name_buf: [16]u8 = undefined;
            try repo.writeFile(io, try std.mem.print(&name_buf, "s{d}", .{i}), "s\n");
        }
        try repo.exec(io, &.{ "add", "-A" });
        try repo.exec(io, &.{ "commit", "-q", "--cleanup=verbatim", "-m", msg });
    }
    try repo.exec(io, &.{ "checkout", "-q", "main" });
    try repo.writeFile(io, "f", "main\n");
    try repo.exec(io, &.{ "commit", "-q", "-am", "main change" });
    try repo.exec(io, &.{ "tag", "start" });
}

test "-x and --signoff clean a picked message as commit.cleanup or --cleanup says, as git's explicit cleanup" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var pair: Pair = undefined;
    try Pair.init(gpa, io, &pair, .files, cleanupScript);
    defer pair.deinit();
    const settings = [_][]const []const u8{ &.{}, &.{"strip"}, &.{"verbatim"}, &.{"whitespace"}, &.{"scissors"}, &.{"tidy"}, &.{ "strip", "tidy" } };
    const flag_sets = [_]struct { x: bool, s: bool }{ .{ .x = true, .s = false }, .{ .x = false, .s = true }, .{ .x = true, .s = true }, .{ .x = false, .s = false } };
    const given = [_]?[]const u8{ null, "strip", "scissors" };
    for (settings) |setting| for (flag_sets) |flags| for (given) |cleanup| {
        if (cleanup != null and setting.len != 0) continue;
        for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| {
            try gitMayFail(io, r, &.{ "cherry-pick", "--abort" });
            try r.exec(io, &.{ "reset", "-q", "--hard", "start" });
            try r.configure(io, &.{.{ .unset = .{ .name = "commit.cleanup" } }});
            for (setting) |value| try r.configure(io, &.{.{ .add = .{ .name = "commit.cleanup", .value = value } }});
        }
        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(gpa);
        try argv.append(gpa, "cherry-pick");
        if (flags.x) try argv.append(gpa, "-x");
        if (flags.s) try argv.append(gpa, "-s");
        var cleanup_arg: [32]u8 = undefined;
        if (cleanup) |c| try argv.append(gpa, try std.mem.print(&cleanup_arg, "--cleanup={s}", .{c}));
        try argv.append(gpa, "main..side");
        try gitMayFail(io, &pair.git, argv.items);
        {
            var repo = try pair.open(io);
            defer repo.deinit(io);
            const commits = try revList(gpa, io, &pair.ours, "main..side");
            defer gpa.free(commits);
            var outcome = try sequencer.pick(gpa, io, &repo, commits, .{
                .who = who,
                .record_origin = flags.x,
                .signoff = flags.s,
                .cleanup = if (cleanup) |c| message_mod.Cleanup.parse(c).? else null,
                .grants = .none,
            });
            defer outcome.deinit();
            try expect.equal(sequencer.Stop.conflict, outcome.stopped.?);
        }
        errdefer std.debug.print("commit.cleanup {any}, -x {any}, -s {any}, --cleanup {any}\n", .{ setting, flags.x, flags.s, cleanup });
        try expectSameState(&pair, io, &pick_state, &main_logs);
    };
}

test "a pick that becomes empty stops, and is dropped or kept when asked, as git's is" {
    try testgit.eachRefFormat(struct {
        fn inFormat(format: testgit.RefFormat) !void {
            const gpa = std.testing.allocator;
            const io = std.testing.io;
            // The empty picks compared here are git 2.45's.
            var pair: Pair = undefined;
            try Pair.init(gpa, io, &pair, format, trailersScript);
            defer pair.deinit();

            // `f0` is picked once, and then again, when it changes nothing.
            for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| try r.exec(io, &.{ "cherry-pick", "side~7" });
            const empty_modes = [_]struct { args: []const []const u8, empty: sequencer.Empty }{
                .{ .args = &.{ "cherry-pick", "side~7" }, .empty = .stop },
                .{ .args = &.{ "cherry-pick", "--empty=drop", "side~7" }, .empty = .drop },
                .{ .args = &.{ "cherry-pick", "--empty=keep", "side~7" }, .empty = .keep },
            };
            for (empty_modes) |mode| {
                try gitMayFail(io, &pair.git, mode.args);
                {
                    var repo = try pair.open(io);
                    defer repo.deinit(io);
                    var outcome = try sequencer.pick(gpa, io, &repo, &.{try oidOf(gpa, io, &pair.ours, "side~7")}, .{ .who = who, .empty = mode.empty, .grants = .none });
                    defer outcome.deinit();
                    if (mode.empty == .stop) try expect.equal(sequencer.Stop.empty, outcome.stopped.?);
                }
                try expectSameState(&pair, io, &pick_state, &main_logs);
                if (mode.empty == .stop) {
                    try pair.git.exec(io, &.{ "cherry-pick", "--skip" });
                    var repo = try pair.open(io);
                    defer repo.deinit(io);
                    var skipped = try sequencer.skip(gpa, io, &repo, .{ .who = who, .grants = .none });
                    skipped.deinit();
                }
            }
            try expectSameState(&pair, io, &pick_state, &main_logs);
        }
    }.inFormat);
}

/// A merge commit on `side`, to be picked against its first parent.
fn mergeCommitScript(io: Io, repo: *testgit.Repo) anyerror!void {
    try repo.writeFile(io, "a", "a\n");
    try repo.exec(io, &.{ "add", "-A" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "base" });
    try repo.exec(io, &.{ "checkout", "-q", "-b", "feature" });
    try repo.writeFile(io, "feature", "f\n");
    try repo.exec(io, &.{ "add", "-A" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "feature work" });
    try repo.exec(io, &.{ "checkout", "-q", "-b", "side", "main" });
    try repo.writeFile(io, "side", "s\n");
    try repo.exec(io, &.{ "add", "-A" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "side work" });
    try repo.exec(io, &.{ "merge", "-q", "--no-ff", "--no-edit", "feature" });
    try repo.exec(io, &.{ "checkout", "-q", "main" });
    try repo.writeFile(io, "m", "m\n");
    try repo.exec(io, &.{ "add", "-A" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "main change" });
}

test "a merge commit is picked and reverted against the mainline parent it is given" {
    try testgit.eachRefFormat(struct {
        fn inFormat(format: testgit.RefFormat) !void {
            const gpa = std.testing.allocator;
            const io = std.testing.io;
            var pair: Pair = undefined;
            try Pair.init(gpa, io, &pair, format, mergeCommitScript);
            defer pair.deinit();

            {
                var repo = try pair.open(io);
                defer repo.deinit(io);
                try expect.failure(error.MergeWithoutMainline, sequencer.pick(gpa, io, &repo, &.{try oidOf(gpa, io, &pair.ours, "side")}, .{ .who = who, .grants = .none }));
            }
            try pair.git.exec(io, &.{ "cherry-pick", "-m", "1", "side" });
            try pair.git.exec(io, &.{ "revert", "--no-edit", "-m", "1", "HEAD" });
            {
                var repo = try pair.open(io);
                defer repo.deinit(io);
                var picked = try sequencer.pick(gpa, io, &repo, &.{try oidOf(gpa, io, &pair.ours, "side")}, .{ .who = who, .mainline = 1, .grants = .none });
                defer picked.deinit();
                var reverted = try sequencer.revert(gpa, io, &repo, &.{picked.made[0]}, .{ .who = who, .mainline = 1, .grants = .none });
                defer reverted.deinit();
            }
            try expectSameState(&pair, io, &pick_state, &main_logs);
        }
    }.inFormat);
}

/// Three commits, each adding a file, cut below the second as a clone of
/// depth two is.
fn cutScript(io: Io, repo: *testgit.Repo) anyerror!void {
    for ([_][]const u8{ "f1", "f2", "f3" }) |name| {
        try repo.writeFile(io, name, name);
        try repo.exec(io, &.{ "add", "-A" });
        try repo.exec(io, &.{ "commit", "-q", "-m", name });
    }
    const boundary = try repo.run(io, &.{ "rev-parse", "HEAD~1" });
    defer repo.gpa.free(boundary);
    try repo.writeFile(io, ".git/shallow", boundary);
    try repo.exec(io, &.{ "reflog", "expire", "--expire=now", "--all" });
    try repo.exec(io, &.{ "gc", "-q", "--prune=now" });
}

test "the commit a shallow repository ends at is reverted and picked as a root commit, as git's is" {
    try testgit.eachRefFormat(struct {
        fn inFormat(format: testgit.RefFormat) !void {
            const gpa = std.testing.allocator;
            const io = std.testing.io;
            var pair: Pair = undefined;
            try Pair.init(gpa, io, &pair, format, cutScript);
            defer pair.deinit();
            const boundary = try oidOf(gpa, io, &pair.ours, "HEAD~1");
            try pair.git.exec(io, &.{ "revert", "--no-edit", "HEAD~1" });
            try pair.git.exec(io, &.{ "cherry-pick", "HEAD~2" });
            {
                var repo = try pair.open(io);
                defer repo.deinit(io);
                var reverted = try sequencer.revert(gpa, io, &repo, &.{boundary}, .{ .who = who, .grants = .none });
                defer reverted.deinit();
                try std.testing.expect(reverted.stopped == null);
                var picked = try sequencer.pick(gpa, io, &repo, &.{boundary}, .{ .who = who, .grants = .none });
                defer picked.deinit();
                try std.testing.expect(picked.stopped == null);
            }
            try expectSameState(&pair, io, &pick_state, &main_logs);
        }
    }.inFormat);
}

/// Branches off one base for an octopus: `b1` and `b2` change the same
/// line of `f`, `b3` adds `h`, `b4` changes `k`, `ahead` is `main` and
/// one more commit, and `main` changes `g`. `start` marks `main`.
fn octopusScript(io: Io, repo: *testgit.Repo) anyerror!void {
    try repo.writeFile(io, "f", "a\nb\nc\n");
    try repo.writeFile(io, "g", "x\n");
    try repo.writeFile(io, "k", "1\n2\n3\n");
    try repo.exec(io, &.{ "add", "-A" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "base" });
    const branches = [_]struct { name: []const u8, path: []const u8, text: []const u8 }{
        .{ .name = "b1", .path = "f", .text = "a\nB1\nc\n" },
        .{ .name = "b2", .path = "f", .text = "a\nB2\nc\n" },
        .{ .name = "b3", .path = "h", .text = "h\n" },
        .{ .name = "b4", .path = "k", .text = "1\n2\nthree\n" },
    };
    for (branches) |b| {
        try repo.exec(io, &.{ "checkout", "-q", "-b", b.name, "main" });
        try repo.writeFile(io, b.path, b.text);
        try repo.exec(io, &.{ "add", "-A" });
        try repo.exec(io, &.{ "commit", "-q", "-m", b.name });
    }
    try repo.exec(io, &.{ "checkout", "-q", "main" });
    try repo.writeFile(io, "g", "z\n");
    try repo.exec(io, &.{ "commit", "-q", "-am", "main" });
    try repo.exec(io, &.{ "tag", "start" });
    try repo.exec(io, &.{ "checkout", "-q", "-b", "ahead" });
    try repo.writeFile(io, "i", "i\n");
    try repo.exec(io, &.{ "add", "-A" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "ahead" });
    try repo.exec(io, &.{ "checkout", "-q", "main" });
}

/// Merge `names` here the way `git merge` with them does.
fn octopusHere(pair: *Pair, io: Io, names: []const []const u8, options: merging.Options) !merging.Outcome {
    var repo = try pair.open(io);
    defer repo.deinit(io);
    var targets: [8]merging.Target = undefined;
    for (names, targets[0..names.len]) |name, *t| t.* = try merging.resolve(pair.gpa, io, &repo, name);
    return merging.startHeads(pair.gpa, io, &repo, targets[0..names.len], options);
}

/// Branches for `merge.log` to list: `a` with an empty and a spaced
/// subject, `b` with a merge inside, `d` tagged `t1` and `r` a
/// remote-tracking branch, each on its own file.
fn shortlogScript(io: Io, repo: *testgit.Repo) anyerror!void {
    try repo.writeFile(io, "base", "base\n");
    try repo.exec(io, &.{ "add", "-A" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "base" });
    try repo.exec(io, &.{ "checkout", "-q", "-b", "a" });
    for ([_][]const u8{ "a1", "  spaced\n\nbody", "a3 first line\nsecond line" }, 0..) |text, i| {
        try repo.writeFile(io, "a", text[0 .. 1 + i]);
        try repo.exec(io, &.{ "add", "-A" });
        try repo.exec(io, &.{ "commit", "-q", "-m", text });
    }
    try repo.writeFile(io, "a", "empty\n");
    try repo.exec(io, &.{ "add", "-A" });
    try repo.exec(io, &.{ "commit", "-q", "--allow-empty-message", "-m", "" });
    try repo.exec(io, &.{ "checkout", "-q", "-b", "c", "main" });
    try repo.writeFile(io, "c", "c\n");
    try repo.exec(io, &.{ "add", "-A" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "c1" });
    try repo.exec(io, &.{ "checkout", "-q", "-b", "b", "main" });
    try repo.writeFile(io, "b", "b\n");
    try repo.exec(io, &.{ "add", "-A" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "b1" });
    try repo.exec(io, &.{ "merge", "-q", "--no-ff", "--no-edit", "c" });
    try repo.writeFile(io, "b", "b2\n");
    try repo.exec(io, &.{ "commit", "-q", "-am", "b2" });
    for ([_][]const u8{ "d", "r" }) |name| {
        try repo.exec(io, &.{ "checkout", "-q", "-b", name, "main" });
        try repo.writeFile(io, name, name);
        try repo.exec(io, &.{ "add", "-A" });
        try repo.exec(io, &.{ "commit", "-q", "-m", name });
    }
    try repo.exec(io, &.{ "tag", "t1", "d" });
    try repo.exec(io, &.{ "update-ref", "refs/remotes/origin/r", "r" });
    try repo.exec(io, &.{ "checkout", "-q", "main" });
    try repo.exec(io, &.{ "branch", "-D", "r" });
    try repo.writeFile(io, "m", "m\n");
    try repo.exec(io, &.{ "add", "-A" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "main" });
    try repo.exec(io, &.{ "tag", "start" });
}

test "merge.log lists the merged commits as git's fmt-merge-msg does" {
    try testgit.eachRefFormat(struct {
        fn inFormat(format: testgit.RefFormat) !void {
            const gpa = std.testing.allocator;
            const io = std.testing.io;
            var pair: Pair = undefined;
            try Pair.init(gpa, io, &pair, format, shortlogScript);
            defer pair.deinit();
            const d_hex = try pair.git.line(io, &.{ "rev-parse", "--short=12", "d" });
            defer gpa.free(d_hex);

            const Case = struct { settings: []const [2][]const u8, names: []const []const u8, message: ?[]const u8 = null, no_commit: bool = false };
            const cases = [_]Case{
                .{ .settings = &.{.{ "merge.log", "true" }}, .names = &.{"a"} },
                // A count below the commits: the count shown and `...`.
                .{ .settings = &.{.{ "merge.log", "2" }}, .names = &.{"a"} },
                .{ .settings = &.{.{ "merge.summary", "1" }}, .names = &.{"b"} },
                // `-m`'s message, the list after it.
                .{ .settings = &.{.{ "merge.log", "5" }}, .names = &.{"b"}, .message = "given\n\nbody" },
                .{ .settings = &.{.{ "merge.log", "5" }}, .names = &.{"b"}, .message = "" },
                .{ .settings = &.{.{ "merge.log", "0" }}, .names = &.{"b"}, .message = "given only" },
                // Descriptions of local branches only, under the list.
                .{ .settings = &.{ .{ "merge.branchdesc", "true" }, .{ "merge.log", "true" }, .{ "branch.a.description", "first\nsecond" }, .{ "branch.b.description", "one line\n" } }, .names = &.{ "a", "b" } },
                .{ .settings = &.{ .{ "merge.branchdesc", "" }, .{ "merge.branchdesc", "yes" }, .{ "merge.log", "1" }, .{ "branch.a.description", "" } }, .names = &.{"a"} },
                // Without the list a description is not read.
                .{ .settings = &.{ .{ "merge.branchdesc", "true" }, .{ "branch.a.description", "unread" } }, .names = &.{"a"} },
                // An octopus of every kind, each listed under its name.
                .{ .settings = &.{.{ "merge.log", "3" }}, .names = &.{ "a", "t1", "origin/r", "b" } },
                .{ .settings = &.{ .{ "merge.log", "true" }, .{ "merge.suppressDest", "" } }, .names = &.{ "t1", d_hex, "origin/r" } },
                // Stopped before committing: the list in MERGE_MSG.
                .{ .settings = &.{.{ "merge.log", "true" }}, .names = &.{"a"}, .no_commit = true },
            };
            for (cases) |case| {
                for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| {
                    try r.exec(io, &.{ "reset", "-q", "--hard", "start" });
                    for ([_][]const u8{ "merge.log", "merge.summary", "merge.branchdesc", "merge.suppressDest", "branch.a.description", "branch.b.description" }) |key| {
                        try r.configure(io, &.{.{ .unset = .{ .name = key } }});
                    }
                    for (case.settings) |setting| try r.configure(io, &.{.{ .add = .{ .name = setting[0], .value = setting[1] } }});
                }
                var argv: std.ArrayList([]const u8) = .empty;
                defer argv.deinit(gpa);
                try argv.appendSlice(gpa, &.{ "merge", "-q", "--no-edit", "--no-ff" });
                if (case.message) |m| try argv.appendSlice(gpa, &.{ "-m", m });
                if (case.no_commit) try argv.append(gpa, "--no-commit");
                try argv.appendSlice(gpa, case.names);
                try pair.git.exec(io, argv.items);
                var outcome = try octopusHere(&pair, io, case.names, .{
                    .who = who,
                    .fast_forward = .never,
                    .message = case.message,
                    .commit = !case.no_commit,
                    .grants = .none,
                });
                defer outcome.deinit();
                try expectSameState(&pair, io, &merge_state, &main_logs);
            }
        }
    }.inFormat);
}

/// Settings git's merge dies on, given as values or as bare names in the config file. `asserted` is one
/// git reads and then stops at by an assertion: SIGABRT where there are signals, a code of its own on Windows.
const DyingSetting = struct { settings: []const [2][]const u8, bare: ?[]const u8 = null, asserted: bool = false, err: anyerror };

/// Each of `cases` against git's, each in a pair of its own. A pair is several
/// processes of git's, slow to start on macOS and Windows, so a test holds a few.
fn expectMergesRefused(cases: []const DyingSetting) !void {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    for (cases) |case| {
        var pair: Pair = undefined;
        try Pair.init(gpa, io, &pair, .files, shortlogScript);
        defer pair.deinit();
        for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| {
            for (case.settings) |setting| try r.configure(io, &.{.{ .add = .{ .name = setting[0], .value = setting[1] } }});
            if (case.bare) |name| {
                const section: []const u8 = if (std.mem.eql(u8, name, "description")) "[branch \"a\"]" else "[merge]";
                const config_text = try r.readFile(io, ".git/config");
                defer gpa.free(config_text);
                const more = try std.mem.concat(gpa, u8, &.{ config_text, section, "\n\t", name, "\n" });
                defer gpa.free(more);
                try r.writeFile(io, ".git/config", more);
            }
        }
        pair.git.report_failures = false;
        const theirs = try pair.git.runToEnd(io, &.{ "merge", "--no-edit", "a" });
        defer gpa.free(theirs.stdout);
        defer gpa.free(theirs.stderr);
        errdefer std.debug.print("git {any}: {s}\n", .{ theirs.term, theirs.stderr });
        try if (case.asserted) testgit.expectStopped(theirs.term, theirs.stderr) else testgit.expectRefusal(theirs.term, theirs.stderr);
        {
            var repo = try pair.open(io);
            defer repo.deinit(io);
            const target = try merging.resolve(gpa, io, &repo, "a");
            try expect.failure(case.err, merging.start(gpa, io, &repo, target, .{ .who = who, .grants = .none }));
        }
        try expectSameState(&pair, io, &merge_state, &main_logs);
    }
}

test "a merge setting git dies on refuses every merge: the message's, merge.branchdesc, merge.suppressDest and a bare branch description" {
    try expectMergesRefused(&.{
        .{ .settings = &.{.{ "merge.branchdesc", "maybe" }}, .err = error.InvalidMergeSetting },
        .{ .settings = &.{ .{ "merge.branchdesc", "maybe" }, .{ "merge.branchdesc", "true" } }, .err = error.InvalidMergeSetting },
        .{ .settings = &.{}, .bare = "suppressDest", .err = error.InvalidMergeSetting },
        // A bare description dies only where it is read: listed, local, last.
        .{ .settings = &.{ .{ "merge.branchdesc", "true" }, .{ "merge.log", "true" } }, .bare = "description", .err = error.InvalidBranchDescription },
    });
}

test "a merge setting git dies on refuses every merge: merge.verbosity and the rename limits" {
    try expectMergesRefused(&.{
        // merge-ort's own reading, the last value of each.
        .{ .settings = &.{.{ "merge.verbosity", "x" }}, .err = error.InvalidMergeSetting },
        .{ .settings = &.{}, .bare = "verbosity", .err = error.InvalidMergeSetting },
        .{ .settings = &.{.{ "merge.renamelimit", "x" }}, .err = error.InvalidMergeSetting },
        .{ .settings = &.{}, .bare = "renamelimit", .err = error.InvalidMergeSetting },
        .{ .settings = &.{.{ "merge.renamelimit", "-2" }}, .asserted = true, .err = error.InvalidMergeSetting },
        .{ .settings = &.{.{ "diff.renamelimit", "3000000000" }}, .err = error.InvalidMergeSetting },
    });
}

test "a merge setting git dies on refuses every merge: merge.renormalize, the renames, and git merge's diff settings" {
    try expectMergesRefused(&.{
        .{ .settings = &.{.{ "merge.renormalize", "x" }}, .err = error.InvalidMergeSetting },
        .{ .settings = &.{.{ "merge.renames", "x" }}, .err = error.InvalidMergeSetting },
        .{ .settings = &.{}, .bare = "renames", .err = error.InvalidMergeSetting },
        .{ .settings = &.{}, .bare = "directoryrenames", .err = error.InvalidMergeSetting },
        // `git merge`'s diff settings, every value.
        .{ .settings = &.{ .{ "diff.renames", "maybe" }, .{ "diff.renames", "true" } }, .err = error.InvalidMergeSetting },
        .{ .settings = &.{ .{ "diff.renamelimit", "x" }, .{ "diff.renamelimit", "5" } }, .err = error.InvalidMergeSetting },
    });
}

test "a cherry-pick and a rebase refuse what git's sequencer dies on as it begins, and read diff.renames only as the merge does" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    // `want` is relic's refusal, `null` none; `says` is a word of git's.
    const Case = struct { settings: []const [2][]const u8, want: ?anyerror, says: []const u8 = "" };
    const cases = [_]Case{
        // `git_diff_basic_config`: a bad value dies wherever it stands.
        .{ .settings = &.{ .{ "diff.renamelimit", "x" }, .{ "diff.renamelimit", "5" } }, .want = error.InvalidMergeSetting, .says = "renamelimit" },
        .{ .settings = &.{ .{ "diff.renamelimit", "3000000000" }, .{ "diff.renamelimit", "5" } }, .want = error.InvalidMergeSetting, .says = "renamelimit" },
        .{ .settings = &.{ .{ "diff.wsErrorHighlight", "bogus" }, .{ "diff.wsErrorHighlight", "all" } }, .want = error.InvalidDiffSetting, .says = "wserrorhighlight" },
        .{ .settings = &.{ .{ "diff.suppressBlankEmpty", "maybe" }, .{ "diff.suppressBlankEmpty", "true" } }, .want = error.InvalidDiffSetting, .says = "suppressblankempty" },
        .{ .settings = &.{.{ "diff.suppress-blank-empty", "maybe" }}, .want = error.InvalidDiffSetting, .says = "suppress-blank-empty" },
        .{ .settings = &.{.{ "diff.indentHeuristic", "maybe" }}, .want = error.InvalidDiffSetting, .says = "indentheuristic" },
        .{ .settings = &.{ .{ "color.diff.old", "nocolor" }, .{ "color.diff.old", "red" } }, .want = error.InvalidColor, .says = "color.diff.old" },
        .{ .settings = &.{.{ "diff.color.frag", "red green blue" }}, .want = error.InvalidColor, .says = "diff.color.frag" },
        .{ .settings = &.{.{ "diff.x.binary", "sometimes" }}, .want = error.InvalidDiffSetting, .says = "diff.x.binary" },
        .{ .settings = &.{.{ "diff.x.cachetextconv", "sometimes" }}, .want = error.InvalidDiffSetting, .says = "cachetextconv" },
        .{ .settings = &.{.{ "diff.x.trustExitCode", "sometimes" }}, .want = error.InvalidDiffSetting, .says = "trustexitcode" },
        // Read, and fine: an unknown slot, a dirstat that only warns, a
        // driver's `auto`, settings git's sequencer does not read at all.
        .{ .settings = &.{ .{ "color.diff.nosuchslot", "nocolor" }, .{ "diff.dirstat", "nonsense" }, .{ "diff.x.binary", "auto" }, .{ "diff.context", "-3" } }, .want = null },
        // merge-ort reads the last `diff.renames` alone.
        .{ .settings = &.{ .{ "diff.renames", "maybe" }, .{ "diff.renames", "true" } }, .want = null },
        .{ .settings = &.{ .{ "diff.renamelimit", "5" }, .{ "diff.renamelimit", "7" } }, .want = null },
    };
    // A setting with no value: `git config` cannot write one.
    const bare = [_]struct { []const u8, []const u8, anyerror }{
        .{ "[diff]\n\twsErrorHighlight\n", "wserrorhighlight", error.InvalidDiffSetting },
        .{ "[diff]\n\tdirstat\n", "dirstat", error.InvalidDiffSetting },
        .{ "[color \"diff\"]\n\tmeta\n", "color.diff.meta", error.MissingColorValue },
        .{ "[diff \"x\"]\n\txfuncname\n", "xfuncname", error.InvalidDiffSetting },
        .{ "[diff \"x\"]\n\ttextconv\n", "textconv", error.InvalidDiffSetting },
        .{ "[diff \"x\"]\n\talgorithm\n", "algorithm", error.InvalidDiffSetting },
    };
    for (0..cases.len + bare.len) |at| {
        const case: Case = if (at < cases.len) cases[at] else .{ .settings = &.{}, .want = bare[at - cases.len][2], .says = bare[at - cases.len][1] };
        errdefer std.debug.print("case {d}\n", .{at});
        var pair: Pair = undefined;
        try Pair.init(gpa, io, &pair, .files, divergedScript);
        defer pair.deinit();
        for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| {
            for (case.settings) |setting| try r.configure(io, &.{.{ .add = .{ .name = setting[0], .value = setting[1] } }});
            if (at >= cases.len) {
                const config_path = try r.dir.realPathFileAlloc(io, ".git/config", gpa);
                defer gpa.free(config_path);
                const old = try r.readFile(io, ".git/config");
                defer gpa.free(old);
                const new = try std.mem.concat(gpa, u8, &.{ old, bare[at - cases.len][0] });
                defer gpa.free(new);
                try r.writeFile(io, ".git/config", new);
            }
        }
        pair.git.report_failures = false;
        var theirs = try pair.git.capture(io, &.{ "cherry-pick", "topic~2" });
        defer theirs.deinit(gpa);
        try expect.equal(case.want != null, theirs.code != 0);
        {
            var repo = try pair.open(io);
            defer repo.deinit(io);
            const one = try oidOf(gpa, io, &pair.ours, "topic~2");
            if (case.want) |want| {
                try std.testing.expect(std.mem.find(u8, theirs.stderr, case.says) != null);
                try expect.failure(want, sequencer.pick(gpa, io, &repo, &.{one}, .{ .who = who, .grants = .none }));
                // `--abort` reads them first too, before it finds nothing to abort.
                var aborted = try pair.git.capture(io, &.{ "cherry-pick", "--abort" });
                defer aborted.deinit(gpa);
                try std.testing.expect(std.mem.find(u8, aborted.stderr, case.says) != null);
                try expect.failure(want, sequencer.abort(gpa, io, &repo, .{ .who = who, .grants = .none }));
            } else {
                var outcome = try sequencer.pick(gpa, io, &repo, &.{one}, .{ .who = who, .grants = .none });
                outcome.deinit();
            }
        }
        try expectSameState(&pair, io, &pick_state, &main_logs);
        const want = case.want orelse continue;
        // A rebase of topic onto main, which the merge backend begins by
        // reading the sequencer's settings.
        for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| try r.exec(io, &.{ "checkout", "-q", "topic" });
        var rebased = try pair.git.capture(io, &.{ "rebase", "main" });
        defer rebased.deinit(gpa);
        try std.testing.expect(rebased.code != 0);
        var repo = try pair.open(io);
        defer repo.deinit(io);
        try expect.failure(want, rebase.start(gpa, io, &repo, try oidOf(gpa, io, &pair.ours, "main"), .{ .who = who, .onto_name = "main", .grants = .none }));
    }
}

/// The names `merge-one-file`'s temporary files give the markers are
/// random; the same name in both copies makes the rest comparable.
fn sameTemporaryNames(pair: *Pair, io: Io, path: []const u8) !void {
    for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| {
        const text = try r.readFile(io, path);
        defer pair.gpa.free(text);
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(pair.gpa);
        var at: usize = 0;
        while (std.mem.findPos(u8, text, at, ".merge_file_")) |found| {
            try out.appendSlice(pair.gpa, text[at..found]);
            try out.appendSlice(pair.gpa, ".merge_file_XXXXXX");
            at = @min(text.len, found + ".merge_file_".len + 6);
        }
        try out.appendSlice(pair.gpa, text[at..]);
        try r.writeFile(io, path, out.items);
    }
}

test "an octopus merges and commits as git's does" {
    try testgit.eachRefFormat(struct {
        fn inFormat(format: testgit.RefFormat) !void {
            const gpa = std.testing.allocator;
            const io = std.testing.io;
            var pair: Pair = undefined;
            try Pair.init(gpa, io, &pair, format, octopusScript);
            defer pair.deinit();

            const cases = [_]struct { names: []const []const u8, no_ff: bool = false, no_commit: bool = false, result: merging.Outcome.Result }{
                .{ .names = &.{ "b3", "b1", "b4" }, .result = .merged },
                // HEAD is behind `ahead`: the first head fast-forwards and HEAD is
                // no parent, unless asked not to fast-forward.
                .{ .names = &.{ "ahead", "b3", "b1" }, .result = .merged },
                .{ .names = &.{ "ahead", "b3" }, .no_ff = true, .result = .merged },
                // A head HEAD or another head already reaches is dropped, down to
                // one, which ort merges.
                .{ .names = &.{ "b3", "main", "start" }, .result = .merged },
                .{ .names = &.{ "b1", "b4", "b4" }, .no_commit = true, .result = .staged },
                .{ .names = &.{ "main", "start" }, .result = .up_to_date },
            };
            for (cases) |case| {
                for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| try r.exec(io, &.{ "reset", "-q", "--hard", "start" });
                var argv: std.ArrayList([]const u8) = .empty;
                defer argv.deinit(gpa);
                try argv.appendSlice(gpa, &.{ "merge", "-q", "--no-edit" });
                if (case.no_ff) try argv.append(gpa, "--no-ff");
                if (case.no_commit) try argv.append(gpa, "--no-commit");
                try argv.appendSlice(gpa, case.names);
                try pair.git.exec(io, argv.items);
                var outcome = try octopusHere(&pair, io, case.names, .{
                    .who = who,
                    .fast_forward = if (case.no_ff) .never else null,
                    .commit = !case.no_commit,
                    .grants = .none,
                });
                defer outcome.deinit();
                try expect.equal(case.result, outcome.result);
                try expectSameState(&pair, io, &merge_state, &main_logs);
            }
        }
    }.inFormat);
}

test "an octopus stops at its last head's conflict as git's does, and each side commits the other's" {
    try testgit.eachRefFormat(struct {
        fn inFormat(format: testgit.RefFormat) !void {
            const gpa = std.testing.allocator;
            const io = std.testing.io;
            var pair: Pair = undefined;
            try Pair.init(gpa, io, &pair, format, octopusScript);
            defer pair.deinit();

            for ([_][]const u8{ "merge", "diff3" }, [_]bool{ false, true }) |style, swap| {
                for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| {
                    try r.exec(io, &.{ "reset", "-q", "--hard", "start" });
                    try r.configure(io, &.{.{ .set = .{ .name = "merge.conflictStyle", .value = style } }});
                }
                const names: []const []const u8 = &.{ "b3", "b1", "b4", "b2" };
                try gitMayFail(io, &pair.git, &(.{"merge"} ++ .{ "b3", "b1", "b4", "b2" }));
                {
                    var outcome = try octopusHere(&pair, io, names, .{ .who = who, .grants = .none });
                    defer outcome.deinit();
                    try expect.equal(merging.Outcome.Result.conflicted, outcome.result);
                    try expect.equal(@as(usize, 1), outcome.conflicts.len);
                }
                try sameTemporaryNames(&pair, io, "f");
                try expectSameState(&pair, io, &merge_state, &main_logs);

                // Resolved, and committed by the other side.
                for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| {
                    try r.writeFile(io, "f", "a\nB\nc\n");
                    try r.exec(io, &.{ "add", "f" });
                }
                const by_git = if (swap) &pair.ours else &pair.git;
                const by_us = if (swap) &pair.git else &pair.ours;
                try by_git.exec(io, &.{ "merge", "--continue" });
                {
                    var repo = try repo_mod.Repository.open(gpa, io, by_us.dir, .{});
                    defer repo.deinit(io);
                    _ = try merging.conclude(gpa, io, &repo, .{ .who = who, .grants = .none });
                }
                try expectSameState(&pair, io, &merge_state, &main_logs);
            }
        }
    }.inFormat);
}

test "an octopus whose head before the last conflicts fails as git's does" {
    try testgit.eachRefFormat(struct {
        fn inFormat(format: testgit.RefFormat) !void {
            const gpa = std.testing.allocator;
            const io = std.testing.io;
            var pair: Pair = undefined;
            try Pair.init(gpa, io, &pair, format, octopusScript);
            defer pair.deinit();

            try gitMayFail(io, &pair.git, &.{ "merge", "b1", "b2", "b3" });
            try expect.failure(error.OctopusFailed, octopusHere(&pair, io, &.{ "b1", "b2", "b3" }, .{ .who = who, .grants = .none }));
            try expectSameState(&pair, io, &merge_state, &main_logs);
            // Something staged is refused before anything is merged. git stashes
            // it, resets and applies the stash again, which leaves an `AUTO_MERGE`
            // and a `HEAD` reflog line behind; nothing here does.
            for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| {
                try r.writeFile(io, "g", "staged\n");
                try r.exec(io, &.{ "add", "g" });
            }
            try gitMayFail(io, &pair.git, &.{ "merge", "b3", "b4" });
            try expect.failure(error.DirtyIndex, octopusHere(&pair, io, &.{ "b3", "b4" }, .{ .who = who, .grants = .none }));
            try expectSameState(&pair, io, merge_state[0..4], &.{});
        }
    }.inFormat);
}

//=========================================================================
// Rebase
//=========================================================================

test "a pick's pseudo-refs are found and removed in a reftable repository, as git keeps them there" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    // `--ref-format=reftable` is git 2.45's.
    var r = try testgit.Repo.init(gpa, io, &.{"--ref-format=reftable"});
    defer r.deinit();
    try r.writeFile(io, "f", "a\n");
    try r.exec(io, &.{ "add", "-A" });
    try r.exec(io, &.{ "commit", "-q", "-m", "base" });
    try r.exec(io, &.{ "checkout", "-q", "-b", "topic" });
    try r.writeFile(io, "f", "b\n");
    try r.exec(io, &.{ "commit", "-q", "-am", "topic" });
    try r.exec(io, &.{ "checkout", "-q", "main" });
    try r.writeFile(io, "f", "c\n");
    try r.exec(io, &.{ "commit", "-q", "-am", "main" });
    try gitMayFail(io, &r, &.{ "cherry-pick", "topic" });
    gpa.free(try r.run(io, &.{ "rev-parse", "--verify", "-q", "CHERRY_PICK_HEAD" }));

    var repo = try repo_mod.Repository.open(gpa, io, r.dir, .{});
    defer repo.deinit(io);
    try expect.equal(sequencer.Action.pick, (try sequencer.inProgress(io, &repo)).?);
    try sequencer.abort(gpa, io, &repo, .{ .who = who, .grants = .none });
    r.report_failures = false;
    try expect.failure(error.GitFailed, r.exec(io, &.{ "rev-parse", "--verify", "-q", "CHERRY_PICK_HEAD" }));

    const head = try r.run(io, &.{ "rev-parse", "HEAD" });
    defer gpa.free(head);
    try repo.refStore().root().write(repo.allocator(), io, .rebase_head, .{ .oid = try Oid.parse(.sha1, head[0..40]), .hooks = null });
    gpa.free(try r.run(io, &.{ "rev-parse", "--verify", "-q", "REBASE_HEAD" }));
    try repo.refStore().root().delete(repo.allocator(), io, .rebase_head, null);
    try repo.refStore().root().delete(repo.allocator(), io, .rebase_head, null);
    try expect.failure(error.GitFailed, r.exec(io, &.{ "rev-parse", "--verify", "-q", "REBASE_HEAD" }));
}

const rebase = @import("../rebase/rebase.zig");
const commit_mod = @import("../commit/commit.zig");

pub const rebase_state = [_][]const u8{
    "rebase-merge/author-script",             "rebase-merge/done",
    "rebase-merge/drop_redundant_commits",    "rebase-merge/keep_redundant_commits",
    "rebase-merge/end",                       "rebase-merge/git-rebase-todo",
    "rebase-merge/head-name",                 "rebase-merge/interactive",
    "rebase-merge/message",                   "rebase-merge/msgnum",
    "rebase-merge/no-reschedule-failed-exec", "rebase-merge/onto",
    "rebase-merge/orig-head",                 "rebase-merge/patch",
    "rebase-merge/rewritten-list",            "rebase-merge/stopped-sha",
    "rebase-merge/amend",                     "rebase-merge/current-fixups",
    "rebase-merge/message-squash",            "rebase-merge/message-fixup",
    "REBASE_HEAD",                            "ORIG_HEAD",
    "MERGE_MSG",                              "AUTO_MERGE",
    "CHERRY_PICK_HEAD",                       "MERGE_HEAD",
    "rebase-merge/strategy",                  "rebase-merge/strategy_opts",
};

/// The instructions of a sheet, without git's help below them, which says
/// what the installed git's version says.
fn expectSameSheet(pair: *Pair, io: Io, name: []const u8) !void {
    const gpa = pair.gpa;
    const left = try readOrMissing(gpa, io, &pair.git, name);
    defer gpa.free(left);
    const right = try readOrMissing(gpa, io, &pair.ours, name);
    defer gpa.free(right);
    const cut_left = left[0 .. std.mem.find(u8, left, "\n#") orelse left.len];
    const cut_right = right[0 .. std.mem.find(u8, right, "\n#") orelse right.len];
    try std.testing.expectEqualStrings(cut_left, cut_right);
}

test "a rebase that stops on a conflict leaves git's state, and either side finishes the other's" {
    try testgit.eachRefFormat(struct {
        fn inFormat(format: testgit.RefFormat) !void {
            const gpa = std.testing.allocator;
            const io = std.testing.io;
            var pair: Pair = undefined;
            try Pair.init(gpa, io, &pair, format, divergedScript);
            defer pair.deinit();

            for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| try r.exec(io, &.{ "checkout", "-q", "topic" });
            try gitMayFail(io, &pair.git, &.{ "rebase", "main" });
            {
                var repo = try pair.open(io);
                defer repo.deinit(io);
                var outcome = try rebase.start(gpa, io, &repo, try oidOf(gpa, io, &pair.ours, "main"), .{ .who = who, .onto_name = "main", .grants = .none });
                defer outcome.deinit();
                try expect.equal(rebase.Stop.conflict, outcome.stopped.?);
            }
            try expectSameSheet(&pair, io, ".git/rebase-merge/git-rebase-todo.backup");
            try expectSameState(&pair, io, &rebase_state, &.{ "HEAD", "refs/heads/topic" });
            try expectSameOutput(gpa, io, &pair.git, &pair.ours, &.{"status"});

            for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| {
                try r.writeFile(io, "f", "a\nresolved\nc\n");
                try r.exec(io, &.{ "add", "f" });
            }
            try pair.ours.exec(io, &.{ "rebase", "--continue" });
            {
                var repo = try repo_mod.Repository.open(gpa, io, pair.git.dir, .{});
                defer repo.deinit(io);
                var outcome = try rebase.proceed(gpa, io, &repo, .{ .who = who, .grants = .none });
                defer outcome.deinit();
                try expect.equal(rebase.Outcome.Result.done, outcome.result);
                try expect.equal(@as(usize, 3), outcome.rewritten.len);
            }
            try expectSameState(&pair, io, &rebase_state, &.{ "HEAD", "refs/heads/topic" });
        }
    }.inFormat);
}

/// A commit that conflicts, and that changes a file its attributes call
/// binary and one whose driver names the lines above a hunk.
fn driversScript(io: Io, repo: *testgit.Repo) anyerror!void {
    const lines = "part one\nother\n2\n3\n4\n5\n6\n7\n";
    try repo.setConfig(io, "diff.parts.xfuncname", "^part .*$");
    try repo.writeFile(io, ".gitattributes", "data -diff\nbook diff=parts\n");
    try repo.writeFile(io, "f", "base\n");
    try repo.writeFile(io, "data", "one\n");
    try repo.writeFile(io, "book", lines ++ "8\n");
    try repo.exec(io, &.{ "add", "-A" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "base" });
    try repo.exec(io, &.{ "checkout", "-q", "-b", "topic" });
    try repo.writeFile(io, "f", "topic\n");
    try repo.writeFile(io, "data", "two\n");
    try repo.writeFile(io, "book", lines ++ "eight\n");
    try repo.exec(io, &.{ "commit", "-q", "-am", "topic" });
    try repo.exec(io, &.{ "checkout", "-q", "main" });
    try repo.writeFile(io, "f", "main\n");
    try repo.exec(io, &.{ "commit", "-q", "-am", "main" });
    try repo.exec(io, &.{ "checkout", "-q", "topic" });
}

test "the patch a stopped rebase leaves is written by the drivers its files take, as git's is" {
    try testgit.eachRefFormat(struct {
        fn inFormat(format: testgit.RefFormat) !void {
            const gpa = std.testing.allocator;
            const io = std.testing.io;
            var pair: Pair = undefined;
            try Pair.init(gpa, io, &pair, format, driversScript);
            defer pair.deinit();
            try gitMayFail(io, &pair.git, &.{ "rebase", "main" });
            {
                var repo = try pair.open(io);
                defer repo.deinit(io);
                var outcome = try rebase.start(gpa, io, &repo, try oidOf(gpa, io, &pair.ours, "main"), .{ .who = who, .onto_name = "main", .grants = .none });
                defer outcome.deinit();
                try expect.equal(rebase.Outcome.Result.stopped, outcome.result);
            }
            const patch = try pair.ours.readFile(io, ".git/rebase-merge/patch");
            defer gpa.free(patch);
            try std.testing.expect(std.mem.find(u8, patch, "Binary files a/data and b/data differ") != null);
            try std.testing.expect(std.mem.find(u8, patch, "@@ part one") != null);
            try expectSameState(&pair, io, &.{"rebase-merge/patch"}, &.{});
        }
    }.inFormat);
}

test "a stopped rebase's author-script is read as git reads it: its date in any form parse_date takes, and a malformed one refused" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const Case = struct { script: []const u8, ok: bool };
    const cases = [_]Case{
        .{ .script = "GIT_AUTHOR_NAME='Some O'\\''Ne'\nGIT_AUTHOR_EMAIL='some@example.com'\nGIT_AUTHOR_DATE='Tue, 14 Nov 2023 22:13:20 +0100'\n", .ok = true },
        .{ .script = "GIT_AUTHOR_DATE='@1600000000 -0230'\nGIT_AUTHOR_EMAIL='e@example.com'\nGIT_AUTHOR_NAME='E'", .ok = true },
        .{ .script = "GIT_AUTHOR_NAME='A'\n\nGIT_AUTHOR_EMAIL='a@example.com'\nGIT_AUTHOR_DATE='@1 +0000'\n", .ok = false },
        .{ .script = "GIT_AUTHOR_NAME='A'\nGIT_AUTHOR_NAME='B'\nGIT_AUTHOR_EMAIL='a@example.com'\nGIT_AUTHOR_DATE='@1 +0000'\n", .ok = false },
    };
    for (cases) |case| {
        var pair: Pair = undefined;
        try Pair.init(gpa, io, &pair, .files, divergedScript);
        defer pair.deinit();
        for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| {
            try r.exec(io, &.{ "checkout", "-q", "topic" });
            try gitMayFail(io, r, &.{ "rebase", "main" });
            try r.writeFile(io, ".git/rebase-merge/author-script", case.script);
            try r.writeFile(io, "f", "a\nresolved\nc\n");
            try r.exec(io, &.{ "add", "f" });
        }
        errdefer std.debug.print("{s}\n", .{case.script});
        if (case.ok) {
            try pair.git.exec(io, &.{ "rebase", "--continue" });
            var repo = try pair.open(io);
            defer repo.deinit(io);
            var outcome = try rebase.proceed(gpa, io, &repo, .{ .who = who, .grants = .none });
            defer outcome.deinit();
            try expect.equal(rebase.Outcome.Result.done, outcome.result);
        } else {
            pair.git.report_failures = false;
            var theirs = try pair.git.capture(io, &.{ "rebase", "--continue" });
            defer theirs.deinit(gpa);
            try std.testing.expect(theirs.code != 0);
            var repo = try pair.open(io);
            defer repo.deinit(io);
            try expect.failure(error.MalformedState, rebase.proceed(gpa, io, &repo, .{ .who = who, .grants = .none }));
        }
        try expectSameState(&pair, io, &rebase_state, &.{ "HEAD", "refs/heads/topic" });
    }
}

test "a clean rebase, an up-to-date one, and one onto another base land where git's do" {
    try testgit.eachRefFormat(struct {
        fn inFormat(format: testgit.RefFormat) !void {
            const gpa = std.testing.allocator;
            const io = std.testing.io;
            var pair: Pair = undefined;
            try Pair.init(gpa, io, &pair, format, cleanScript);
            defer pair.deinit();

            for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| try r.exec(io, &.{ "checkout", "-q", "clean" });
            try pair.git.exec(io, &.{ "rebase", "main" });
            {
                var repo = try pair.open(io);
                defer repo.deinit(io);
                var outcome = try rebase.start(gpa, io, &repo, try oidOf(gpa, io, &pair.ours, "main"), .{ .who = who, .onto_name = "main", .grants = .none });
                defer outcome.deinit();
                try expect.equal(rebase.Outcome.Result.done, outcome.result);
            }
            try expectSameState(&pair, io, &rebase_state, &.{ "HEAD", "refs/heads/clean" });

            // Again: already there.
            try pair.git.exec(io, &.{ "rebase", "main" });
            {
                var repo = try pair.open(io);
                defer repo.deinit(io);
                var outcome = try rebase.start(gpa, io, &repo, try oidOf(gpa, io, &pair.ours, "main"), .{ .who = who, .onto_name = "main", .grants = .none });
                defer outcome.deinit();
                try expect.equal(rebase.Outcome.Result.up_to_date, outcome.result);
            }
            try expectSameState(&pair, io, &rebase_state, &.{ "HEAD", "refs/heads/clean" });

            // `--onto`: the last commit alone, onto the base.
            try pair.git.exec(io, &.{ "rebase", "--onto", "main~1", "clean~1" });
            {
                var repo = try pair.open(io);
                defer repo.deinit(io);
                var outcome = try rebase.start(gpa, io, &repo, try oidOf(gpa, io, &pair.ours, "clean~1"), .{
                    .who = who,
                    .onto = try oidOf(gpa, io, &pair.ours, "main~1"),
                    .onto_name = "main~1",
                    .grants = .none,
                });
                defer outcome.deinit();
            }
            try expectSameState(&pair, io, &rebase_state, &.{ "HEAD", "refs/heads/clean" });
        }
    }.inFormat);
}

/// Run `git rebase -i` with `sheet` as the edited todo list.
pub fn gitRebaseInteractive(io: Io, repo: *testgit.Repo, sheet: []const u8, args: []const []const u8) !void {
    try repo.writeFile(io, ".git/relic-todo", sheet);
    const env = repo.environ.?;
    const editor = try testgit.fixtureCommand(repo.gpa, suite.path(.process_fixture), "copy-file .git/relic-todo");
    defer repo.gpa.free(editor);
    try env.put("GIT_SEQUENCE_EDITOR", editor);
    defer _ = env.swapRemove("GIT_SEQUENCE_EDITOR");
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(repo.gpa);
    try argv.appendSlice(repo.gpa, &.{ "rebase", "-i" });
    try argv.appendSlice(repo.gpa, args);
    try gitMayFail(io, repo, argv.items);
}

fn useFixtureEditor(pair: *Pair, name: []const u8, arguments: []const u8) !void {
    const command = try testgit.fixtureCommand(pair.gpa, suite.path(.process_fixture), arguments);
    defer pair.gpa.free(command);
    try pair.env.put(name, command);
}

/// Five commits on `side` over `main`, each adding its own file, the last
/// two meant to be folded into the first.
fn sheetScript(io: Io, repo: *testgit.Repo) anyerror!void {
    try repo.writeFile(io, "base", "base\n");
    try repo.exec(io, &.{ "add", "-A" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "base" });
    try repo.exec(io, &.{ "checkout", "-q", "-b", "side" });
    const subjects = [_][]const u8{ "first", "second", "third", "fixup! first", "squash! first" };
    for (subjects, 0..) |subject, i| {
        var name_buf: [16]u8 = undefined;
        const name = try std.mem.print(&name_buf, "file{d}", .{i});
        try repo.writeFile(io, name, subject);
        try repo.exec(io, &.{ "add", "-A" });
        try repo.exec(io, &.{ "commit", "-q", "-m", subject });
    }
    try repo.exec(io, &.{ "checkout", "-q", "main" });
    try repo.writeFile(io, "main", "main\n");
    try repo.exec(io, &.{ "add", "-A" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "main moves on" });
    try repo.exec(io, &.{ "checkout", "-q", "side" });
}

fn sheetFor(gpa: Allocator, io: Io, repo: *testgit.Repo, lines: []const []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    for (lines) |line| {
        // `<command> <rev>` with the rev made a full name.
        var parts = std.mem.splitScalar(u8, line, ' ');
        const command = parts.next().?;
        try out.appendSlice(gpa, command);
        if (parts.next()) |rev| {
            try out.append(gpa, ' ');
            if (std.mem.eql(u8, command, "exec") or std.mem.eql(u8, command, "label") or std.mem.eql(u8, command, "reset")) {
                try out.appendSlice(gpa, rev);
            } else {
                const oid_text = try repo.line(io, &.{ "rev-parse", rev });
                defer gpa.free(oid_text);
                try out.appendSlice(gpa, oid_text);
            }
            while (parts.next()) |rest| {
                try out.append(gpa, ' ');
                try out.appendSlice(gpa, rest);
            }
        }
        try out.append(gpa, '\n');
    }
    return out.toOwnedSlice(gpa);
}

test "an interactive rebase driven by a sheet does what git's does, line for line" {
    try testgit.eachRefFormat(struct {
        fn inFormat(format: testgit.RefFormat) !void {
            const gpa = std.testing.allocator;
            const io = std.testing.io;
            try testgit.requireGit(gpa, io);
            var pair: Pair = undefined;
            try Pair.init(gpa, io, &pair, format, sheetScript);
            defer pair.deinit();

            const sheet = try sheetFor(gpa, io, &pair.git, &.{
                "pick side~4 # first",
                "fixup side~1",
                "squash side",
                "reword side~3",
                "drop side~2",
            });
            defer gpa.free(sheet);
            try gitRebaseInteractive(io, &pair.git, sheet, &.{"main"});
            {
                var repo = try pair.open(io);
                defer repo.deinit(io);
                var outcome = try rebase.start(gpa, io, &repo, try oidOf(gpa, io, &pair.ours, "main"), .{ .who = who, .onto_name = "main", .todo = sheet, .grants = .none });
                defer outcome.deinit();
                try expect.equal(rebase.Outcome.Result.done, outcome.result);
            }
            try expectSameState(&pair, io, &rebase_state, &.{ "HEAD", "refs/heads/side" });
        }
    }.inFormat);
}

test "an edit and a break stop where git's do, and each side continues the other's" {
    try testgit.eachRefFormat(struct {
        fn inFormat(format: testgit.RefFormat) !void {
            const gpa = std.testing.allocator;
            const io = std.testing.io;
            // The message a stopped rebase keeps in rebase-merge/message ends in a newline from git 2.45 on.
            try testgit.requireGit(gpa, io);
            var pair: Pair = undefined;
            try Pair.init(gpa, io, &pair, format, sheetScript);
            defer pair.deinit();

            const sheet = try sheetFor(gpa, io, &pair.git, &.{
                "edit side~4",
                "break",
                "pick side~3",
            });
            defer gpa.free(sheet);
            try gitRebaseInteractive(io, &pair.git, sheet, &.{"main"});
            {
                var repo = try pair.open(io);
                defer repo.deinit(io);
                var outcome = try rebase.start(gpa, io, &repo, try oidOf(gpa, io, &pair.ours, "main"), .{ .who = who, .onto_name = "main", .todo = sheet, .grants = .none });
                defer outcome.deinit();
                try expect.equal(rebase.Stop.edit, outcome.stopped.?);
            }
            try expectSameState(&pair, io, &rebase_state, &.{ "HEAD", "refs/heads/side" });
            try expectSameOutput(gpa, io, &pair.git, &pair.ours, &.{"status"});

            // Amend at the edit stop the same way on both sides, and swap.
            for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| {
                try r.writeFile(io, "file0", "amended\n");
                try r.exec(io, &.{ "add", "file0" });
            }
            try pair.ours.exec(io, &.{ "rebase", "--continue" });
            {
                var repo = try repo_mod.Repository.open(gpa, io, pair.git.dir, .{});
                defer repo.deinit(io);
                var outcome = try rebase.proceed(gpa, io, &repo, .{ .who = who, .grants = .none });
                defer outcome.deinit();
                try expect.equal(rebase.Stop.@"break", outcome.stopped.?);
            }
            try expectSameState(&pair, io, &rebase_state, &.{ "HEAD", "refs/heads/side" });
            try pair.git.exec(io, &.{ "rebase", "--continue" });
            {
                var repo = try pair.open(io);
                defer repo.deinit(io);
                var outcome = try rebase.proceed(gpa, io, &repo, .{ .who = who, .grants = .none });
                defer outcome.deinit();
                try expect.equal(rebase.Outcome.Result.done, outcome.result);
            }
            try expectSameState(&pair, io, &rebase_state, &.{ "HEAD", "refs/heads/side" });
        }
    }.inFormat);
}

/// `topic`'s commits, and on `main` the same changes made again -- one in
/// text, one in a binary file, one a change of mode -- so a rebase finds
/// them already upstream by patch id.
fn upstreamScript(io: Io, repo: *testgit.Repo) anyerror!void {
    try repo.writeFile(io, "text", "1\n2\n3\n");
    try repo.writeFile(io, "bin", "a\x00b");
    try repo.writeFile(io, "script", "echo\n");
    try repo.exec(io, &.{ "add", "-A" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "base" });
    try repo.exec(io, &.{ "checkout", "-q", "-b", "topic" });
    try repo.writeFile(io, "text", "1\n2\n3 changed\n");
    try repo.exec(io, &.{ "commit", "-q", "-am", "text change" });
    try repo.writeFile(io, "bin", "a\x00c");
    try repo.exec(io, &.{ "commit", "-q", "-am", "binary change" });
    try repo.exec(io, &.{ "update-index", "--chmod=+x", "script" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "mode change" });
    try repo.writeFile(io, "own", "own\n");
    try repo.exec(io, &.{ "add", "own" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "topic's own" });
    try repo.exec(io, &.{ "checkout", "-q", "-f", "main" });
    try repo.writeFile(io, "other", "other\n");
    try repo.exec(io, &.{ "add", "other" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "main first" });
    for ([_][]const u8{ "topic~3", "topic~2", "topic~1" }) |rev| {
        try repo.exec(io, &.{ "cherry-pick", rev });
    }
    try repo.exec(io, &.{ "checkout", "-q", "-f", "topic" });
}

test "commits already upstream are left out by patch id, text, binary and mode alike" {
    try testgit.eachRefFormat(struct {
        fn inFormat(format: testgit.RefFormat) !void {
            const gpa = std.testing.allocator;
            const io = std.testing.io;
            var pair: Pair = undefined;
            try Pair.init(gpa, io, &pair, format, upstreamScript);
            defer pair.deinit();

            try pair.git.exec(io, &.{ "rebase", "main" });
            {
                var repo = try pair.open(io);
                defer repo.deinit(io);
                var outcome = try rebase.start(gpa, io, &repo, try oidOf(gpa, io, &pair.ours, "main"), .{ .who = who, .onto_name = "main", .grants = .none });
                defer outcome.deinit();
                try expect.equal(rebase.Outcome.Result.done, outcome.result);
                try expect.equal(@as(usize, 1), outcome.rewritten.len);
            }
            try expectSameState(&pair, io, &rebase_state, &.{ "HEAD", "refs/heads/topic" });
        }
    }.inFormat);
}

test "a rebase cleans picked messages as commit.cleanup says, --signoff following it, and lists conflicts as git's does" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var pair: Pair = undefined;
    try Pair.init(gpa, io, &pair, .files, cleanupScript);
    defer pair.deinit();
    for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| try r.exec(io, &.{ "tag", "side0", "side" });
    // Not `verbatim` or `whitespace`: the message `git rebase --continue`
    // commits went through an editor, and git's proposal to it carries
    // status comments those keep, which relic's proposal has none of.
    const settings = [_][]const []const u8{ &.{}, &.{"strip"}, &.{"scissors"}, &.{ "tidy", "strip" } };
    for (settings) |setting| for ([_]bool{ false, true }) |signoff| {
        errdefer std.debug.print("commit.cleanup {any}, --signoff {any}\n", .{ setting, signoff });
        for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| {
            try gitMayFail(io, r, &.{ "rebase", "--abort" });
            try r.exec(io, &.{ "checkout", "-q", "-B", "side", "side0" });
            try r.configure(io, &.{.{ .unset = .{ .name = "commit.cleanup" } }});
            for (setting) |value| try r.configure(io, &.{.{ .add = .{ .name = "commit.cleanup", .value = value } }});
        }
        try gitMayFail(io, &pair.git, if (signoff) &.{ "rebase", "--signoff", "main" } else &.{ "rebase", "main" });
        {
            var repo = try pair.open(io);
            defer repo.deinit(io);
            var outcome = try rebase.start(gpa, io, &repo, try oidOf(gpa, io, &pair.ours, "main"), .{ .who = who, .onto_name = "main", .signoff = signoff, .grants = .none });
            defer outcome.deinit();
            try expect.equal(rebase.Stop.conflict, outcome.stopped.?);
        }
        try expectSameState(&pair, io, &rebase_state, &.{ "HEAD", "refs/heads/side" });
        for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| {
            try r.writeFile(io, "f", "resolved\n");
            try r.exec(io, &.{ "add", "f" });
        }
        try pair.git.exec(io, &.{ "rebase", "--continue" });
        {
            var repo = try pair.open(io);
            defer repo.deinit(io);
            var outcome = try rebase.proceed(gpa, io, &repo, .{ .who = who, .grants = .none });
            defer outcome.deinit();
            try expect.equal(rebase.Outcome.Result.done, outcome.result);
        }
        try expectSameState(&pair, io, &rebase_state, &.{ "HEAD", "refs/heads/side" });
    };
}

test "a rebase stopped on one side is skipped and aborted by the other" {
    try testgit.eachRefFormat(struct {
        fn inFormat(format: testgit.RefFormat) !void {
            const gpa = std.testing.allocator;
            const io = std.testing.io;
            var pair: Pair = undefined;
            try Pair.init(gpa, io, &pair, format, divergedScript);
            defer pair.deinit();

            for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| try r.exec(io, &.{ "checkout", "-q", "topic" });
            try gitMayFail(io, &pair.git, &.{ "rebase", "main" });
            {
                var repo = try pair.open(io);
                defer repo.deinit(io);
                var outcome = try rebase.start(gpa, io, &repo, try oidOf(gpa, io, &pair.ours, "main"), .{ .who = who, .onto_name = "main", .grants = .none });
                defer outcome.deinit();
            }
            // Each skips the other's stop.
            try pair.ours.exec(io, &.{ "rebase", "--skip" });
            {
                var repo = try repo_mod.Repository.open(gpa, io, pair.git.dir, .{});
                defer repo.deinit(io);
                var outcome = try rebase.skip(gpa, io, &repo, .{ .who = who, .grants = .none });
                defer outcome.deinit();
            }
            try expectSameState(&pair, io, &rebase_state, &.{ "HEAD", "refs/heads/topic" });

            // A second run, aborted crosswise.
            for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| try r.exec(io, &.{ "reset", "-q", "--hard", "ORIG_HEAD" });
            try gitMayFail(io, &pair.git, &.{ "rebase", "main" });
            {
                var repo = try pair.open(io);
                defer repo.deinit(io);
                var outcome = try rebase.start(gpa, io, &repo, try oidOf(gpa, io, &pair.ours, "main"), .{ .who = who, .onto_name = "main", .grants = .none });
                defer outcome.deinit();
            }
            try pair.ours.exec(io, &.{ "rebase", "--abort" });
            {
                var repo = try repo_mod.Repository.open(gpa, io, pair.git.dir, .{});
                defer repo.deinit(io);
                _ = try rebase.abort(gpa, io, &repo, .{ .who = who, .grants = .none });
            }
            try expectSameState(&pair, io, &rebase_state, &.{ "HEAD", "refs/heads/topic" });
        }
    }.inFormat);
}

test "a rebase with a sheet it cannot read is still aborted or quit, and its labels go as refs and nothing else does" {
    try testgit.eachRefFormat(struct {
        fn inFormat(format: testgit.RefFormat) !void {
            const gpa = std.testing.allocator;
            const io = std.testing.io;
            var pair: Pair = undefined;
            try Pair.init(gpa, io, &pair, format, divergedScript);
            defer pair.deinit();
            for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| try r.exec(io, &.{ "checkout", "-q", "topic" });
            for ([_]bool{ false, true }) |quitting| {
                for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| {
                    try r.exec(io, &.{ "reset", "-q", "--hard", "topic" });
                    try gitMayFail(io, r, &.{ "rebase", "main" });
                    const sheet = try r.readFile(io, ".git/rebase-merge/git-rebase-todo");
                    defer gpa.free(sheet);
                    const spoiled = try std.mem.concat(gpa, u8, &.{ sheet, "frobnicate xyz\n" });
                    defer gpa.free(spoiled);
                    try r.writeFile(io, ".git/rebase-merge/git-rebase-todo", spoiled);
                    try r.exec(io, &.{ "update-ref", "refs/rewritten/l", "HEAD" });
                    try r.writeFile(io, "victim.txt", "kept\n");
                    try r.writeFile(io, ".git/rebase-merge/refs-to-delete", "refs/rewritten/l\n../victim.txt\n/etc/hosts\n");
                }
                try pair.git.exec(io, &.{ "rebase", if (quitting) "--quit" else "--abort" });
                {
                    var repo = try pair.open(io);
                    defer repo.deinit(io);
                    if (quitting) _ = try rebase.quit(gpa, io, &repo, .{ .who = who, .grants = .none }) else _ = try rebase.abort(gpa, io, &repo, .{ .who = who, .grants = .none });
                }
                try expectSameState(&pair, io, &rebase_state, &.{"HEAD"});
                try expectSameOutput(gpa, io, &pair.git, &pair.ours, &.{ "for-each-ref", "refs/rewritten/" });
                const kept = try pair.ours.readFile(io, "victim.txt");
                defer gpa.free(kept);
                try std.testing.expectEqualStrings("kept\n", kept);
            }
        }
    }.inFormat);
}

test "an aborted rebase puts back a branch that was moved or deleted while it was stopped, as git's does" {
    try testgit.eachRefFormat(struct {
        fn inFormat(format: testgit.RefFormat) !void {
            const gpa = std.testing.allocator;
            const io = std.testing.io;
            for ([_][]const []const u8{
                &.{ "update-ref", "refs/heads/topic", "main" },
                &.{ "update-ref", "-d", "refs/heads/topic" },
            }) |change| {
                var pair: Pair = undefined;
                try Pair.init(gpa, io, &pair, format, divergedScript);
                defer pair.deinit();
                for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| {
                    try r.exec(io, &.{ "checkout", "-q", "topic" });
                    try gitMayFail(io, r, &.{ "rebase", "main" });
                    try r.exec(io, change);
                }
                try pair.git.exec(io, &.{ "rebase", "--abort" });
                {
                    var repo = try pair.open(io);
                    defer repo.deinit(io);
                    _ = try rebase.abort(gpa, io, &repo, .{ .who = who, .grants = .none });
                }
                try expectSameState(&pair, io, &rebase_state, &.{ "HEAD", "refs/heads/topic" });
                try expectSameOutput(gpa, io, &pair.git, &pair.ours, &.{ "rev-parse", "topic" });
            }
        }
    }.inFormat);
}

test "a rebase that signs off makes the commits again on a branch already in place, as git's does" {
    try testgit.eachRefFormat(struct {
        fn inFormat(format: testgit.RefFormat) !void {
            const gpa = std.testing.allocator;
            const io = std.testing.io;
            for ([_]rebase.Backend{ .merge, .apply }) |backend| {
                var pair: Pair = undefined;
                try Pair.init(gpa, io, &pair, format, divergedScript);
                defer pair.deinit();
                for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| try r.exec(io, &.{ "checkout", "-q", "topic" });
                try pair.git.exec(io, &.{ "rebase", if (backend == .apply) "--apply" else "--merge", "--signoff", "main~1" });
                {
                    var repo = try pair.open(io);
                    defer repo.deinit(io);
                    var outcome = try rebase.start(gpa, io, &repo, try oidOf(gpa, io, &pair.ours, "main~1"), .{ .who = who, .onto_name = "main~1", .backend = backend, .signoff = true, .grants = .none });
                    defer outcome.deinit();
                    try expect.equal(rebase.Outcome.Result.done, outcome.result);
                }
                try expectSameState(&pair, io, &rebase_state, &.{ "HEAD", "refs/heads/topic" });
            }
        }
    }.inFormat);
}

test "a merge line refused for a file in its way is made once the file is gone, as git's is" {
    try testgit.eachRefFormat(struct {
        fn inFormat(format: testgit.RefFormat) !void {
            const gpa = std.testing.allocator;
            const io = std.testing.io;
            try testgit.requireGit(gpa, io);
            var pair: Pair = undefined;
            try Pair.init(gpa, io, &pair, format, mergeCommitScript);
            defer pair.deinit();
            for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| try r.exec(io, &.{ "checkout", "-q", "side" });
            const sheet = try sheetFor(gpa, io, &pair.git, &.{
                "pick side~1",
                "exec echo mine > feature",
                "merge -C side feature # Merge branch 'feature' into side",
            });
            defer gpa.free(sheet);
            try gitRebaseInteractive(io, &pair.git, sheet, &.{"main"});
            var repo = try pair.open(io);
            defer repo.deinit(io);
            const options: rebase.Options = .{ .who = who, .onto_name = "main", .todo = sheet, .grants = .{ .programs = .{ .environ = &pair.env }, .hooks = null, .filters = .none } };
            try expect.failure(error.UntrackedWouldBeOverwritten, rebase.start(gpa, io, &repo, try oidOf(gpa, io, &pair.ours, "main"), options));
            try expectSameState(&pair, io, &rebase_state, &.{ "HEAD", "refs/heads/side" });

            for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| try r.dir.deleteFile(io, "feature");
            try pair.git.exec(io, &.{ "rebase", "--continue" });
            {
                var outcome = try rebase.proceed(gpa, io, &repo, .{ .who = who, .grants = .none });
                defer outcome.deinit();
                try expect.equal(rebase.Outcome.Result.done, outcome.result);
            }
            try expectSameState(&pair, io, &rebase_state, &.{ "HEAD", "refs/heads/side" });
        }
    }.inFormat);
}

/// `topic` with a file of its own, and `main` with three commits to `log`.
fn unrelatedScript(io: Io, repo: *testgit.Repo) anyerror!void {
    try repo.writeFile(io, "log", "base\n");
    try repo.exec(io, &.{ "add", "log" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "base" });
    try repo.exec(io, &.{ "checkout", "-q", "-b", "topic" });
    try repo.writeFile(io, "mine", "mine\n");
    try repo.exec(io, &.{ "add", "mine" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "mine" });
    try repo.exec(io, &.{ "checkout", "-q", "main" });
    for ([_][]const u8{ "one\n", "two\n", "three\n" }) |text| {
        try repo.writeFile(io, "log", text);
        try repo.exec(io, &.{ "commit", "-q", "-am", "log" });
    }
    try repo.exec(io, &.{ "checkout", "-q", "topic" });
}

test "a rebase reads no file of an upstream commit that changes other paths, as git's reads none" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    for ([_]rebase.Backend{ .merge, .apply }) |backend| {
        var pair: Pair = undefined;
        try Pair.init(gpa, io, &pair, .files, unrelatedScript);
        defer pair.deinit();
        // What only the commits between hold is out of reach.
        const between = [_][]const u8{ "main~1:log", "main~2:log" };
        var paths: [between.len][]const u8 = undefined;
        for (between, &paths) |rev, *path| {
            const oid = try oidOf(gpa, io, &pair.git, rev);
            var hex: [hash.max_hex_len]u8 = undefined;
            const name = oid.hex(&hex);
            path.* = try gpa.print(".git/objects/{s}/{s}", .{ name[0..2], name[2..] });
        }
        defer for (paths) |path| gpa.free(path);
        for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| {
            // git's objects are read-only, and std opens what it renames for
            // writing, which Windows refuses.
            for (paths, 0..) |path, i| try fs.rename(io, r.dir, path, if (i == 0) ".git/kept-0" else ".git/kept-1");
        }
        try pair.git.exec(io, &.{ "rebase", if (backend == .apply) "--apply" else "--merge", "main" });
        {
            var repo = try pair.open(io);
            defer repo.deinit(io);
            var outcome = try rebase.start(gpa, io, &repo, try oidOf(gpa, io, &pair.ours, "main"), .{ .who = who, .onto_name = "main", .backend = backend, .grants = .none });
            defer outcome.deinit();
            try expect.equal(rebase.Outcome.Result.done, outcome.result);
        }
        for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| {
            for (paths, 0..) |path, i| try fs.rename(io, r.dir, if (i == 0) ".git/kept-0" else ".git/kept-1", path);
        }
        try expectSameState(&pair, io, &rebase_state, &.{ "HEAD", "refs/heads/topic" });
    }
}

/// `side` and `main` each with a commit of its own over `submoduleScript`'s,
/// the submodule checked out at a commit neither records.
fn movedSubmoduleScript(io: Io, repo: *testgit.Repo) anyerror!void {
    try submoduleScript(io, repo);
    try repo.exec(io, &.{ "checkout", "-q", "-b", "side" });
    try repo.writeFile(io, "s", "s\n");
    try repo.exec(io, &.{ "add", "s" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "side" });
    try repo.exec(io, &.{ "checkout", "-q", "main" });
    try repo.writeFile(io, "m", "m\n");
    try repo.exec(io, &.{ "add", "m" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "main moves on" });
    try repo.exec(io, &.{ "checkout", "-q", "side" });
    try repo.exec(io, &.{ "-C", "sub", "checkout", "-q", "main" });
}

test "a submodule checked out at another commit is no change to a rebase, as it is none to git's" {
    try testgit.eachRefFormat(struct {
        fn inFormat(format: testgit.RefFormat) !void {
            const gpa = std.testing.allocator;
            const io = std.testing.io;
            var pair: Pair = undefined;
            try Pair.init(gpa, io, &pair, format, movedSubmoduleScript);
            defer pair.deinit();
            const sheet = try sheetFor(gpa, io, &pair.git, &.{ "pick side", "exec true", "break" });
            defer gpa.free(sheet);
            try gitRebaseInteractive(io, &pair.git, sheet, &.{"main"});
            var repo = try pair.open(io);
            defer repo.deinit(io);
            {
                var outcome = try rebase.start(gpa, io, &repo, try oidOf(gpa, io, &pair.ours, "main"), .{ .who = who, .onto_name = "main", .todo = sheet, .grants = .{ .programs = .{ .environ = &pair.env }, .hooks = null, .filters = .none } });
                defer outcome.deinit();
                try expect.equal(rebase.Stop.@"break", outcome.stopped.?);
            }
            try expectSameState(&pair, io, &rebase_state, &.{ "HEAD", "refs/heads/side" });
            try pair.git.exec(io, &.{ "rebase", "--continue" });
            {
                var outcome = try rebase.proceed(gpa, io, &repo, .{ .who = who, .grants = .none });
                defer outcome.deinit();
                try expect.equal(rebase.Outcome.Result.done, outcome.result);
            }
            try expectSameState(&pair, io, &rebase_state, &.{ "HEAD", "refs/heads/side" });
        }
    }.inFormat);
}

/// `side` and `main` over files a filter keeps in capitals in the object
/// database and in small letters on the disk.
fn filteredScript(io: Io, repo: *testgit.Repo) anyerror!void {
    const up = try testgit.fixtureCommand(repo.gpa, suite.path(.process_fixture), "upper");
    defer repo.gpa.free(up);
    const down = try testgit.fixtureCommand(repo.gpa, suite.path(.process_fixture), "lower");
    defer repo.gpa.free(down);
    try repo.configure(io, &.{
        .{ .set = .{ .name = "filter.up.clean", .value = up } },
        .{ .set = .{ .name = "filter.up.smudge", .value = down } },
    });
    try repo.writeFile(io, ".gitattributes", "*.up filter=up\n");
    try repo.writeFile(io, "kept.up", "kept\n");
    try repo.writeFile(io, "main.up", "before\n");
    try repo.exec(io, &.{ "add", "-A" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "base" });
    try repo.exec(io, &.{ "checkout", "-q", "-b", "side" });
    try repo.writeFile(io, "side.up", "side\n");
    try repo.exec(io, &.{ "add", "-A" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "side" });
    try repo.exec(io, &.{ "checkout", "-q", "main" });
    try repo.writeFile(io, "main.up", "after\n");
    try repo.exec(io, &.{ "commit", "-q", "-am", "main moves on" });
    try repo.exec(io, &.{ "checkout", "-q", "side" });
}

test "a rebase reads and writes a filtered file through its filter, so a changed stat alone is no change, as in git" {
    try testgit.eachRefFormat(struct {
        fn inFormat(format: testgit.RefFormat) !void {
            const gpa = std.testing.allocator;
            const io = std.testing.io;
            var pair: Pair = undefined;
            try Pair.init(gpa, io, &pair, format, filteredScript);
            defer pair.deinit();
            for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| {
                try fs.setTimestamps(io, r.dir, "kept.up", .{ .modify_timestamp = .{ .new = .{ .nanoseconds = 1_000_000_000 * std.time.ns_per_s } } });
            }
            try pair.git.exec(io, &.{ "rebase", "--exec", "true", "main" });
            {
                var repo = try pair.open(io);
                defer repo.deinit(io);
                var drivers = try repo.loadFilters(io, .{});
                defer drivers.deinit(io);
                var outcome = try rebase.start(gpa, io, &repo, try oidOf(gpa, io, &pair.ours, "main"), .{
                    .who = who,
                    .onto_name = "main",
                    .exec = &.{"true"},
                    .grants = .{ .programs = .{ .environ = &pair.env }, .hooks = null, .filters = .{ .drivers = &drivers } },
                });
                defer outcome.deinit();
                try expect.equal(rebase.Outcome.Result.done, outcome.result);
            }
            try expectSameState(&pair, io, &rebase_state, &.{ "HEAD", "refs/heads/side" });
            const text = try pair.ours.readFile(io, "main.up");
            defer gpa.free(text);
            try std.testing.expectEqualStrings("after\n", text);
        }
    }.inFormat);
}

/// `main` and `topic` from the third of three commits to one line, `main`'s
/// own commit dated before that one, as a machine with a slow clock dates
/// it.
fn skewedScript(io: Io, repo: *testgit.Repo) anyerror!void {
    const env = repo.environ.?;
    defer testgit.setDate(env, when) catch {};
    for ([_][]const u8{ "1\n", "2\n", "3\n" }, 1..) |text, i| {
        try testgit.setDate(env, when + 100 * @as(i64, @intCast(i)));
        try repo.writeFile(io, "line", text);
        try repo.exec(io, &.{ "add", "line" });
        try repo.exec(io, &.{ "commit", "-q", "-m", text[0..1] });
    }
    try repo.exec(io, &.{ "checkout", "-q", "-b", "topic" });
    try testgit.setDate(env, when + 400);
    try repo.writeFile(io, "t", "t\n");
    try repo.exec(io, &.{ "add", "t" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "topic" });
    try repo.exec(io, &.{ "checkout", "-q", "main" });
    try testgit.setDate(env, when + 250);
    try repo.writeFile(io, "u", "u\n");
    try repo.exec(io, &.{ "add", "u" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "upstream" });
    try repo.exec(io, &.{ "checkout", "-q", "topic" });
}

/// `skewedScript`'s, with the history before the branches' common commit
/// cut away, as a shallow clone has it.
fn shallowScript(io: Io, repo: *testgit.Repo) anyerror!void {
    try skewedScript(io, repo);
    const boundary = try repo.run(io, &.{ "rev-parse", "topic~1" });
    defer repo.gpa.free(boundary);
    try repo.writeFile(io, ".git/shallow", boundary);
    try repo.exec(io, &.{ "reflog", "expire", "--expire=now", "--all" });
    try repo.exec(io, &.{ "gc", "-q", "--prune=now" });
}

test "a rebase replays the branch's own commits whatever the dates say, and in a shallow repository too, as git's does" {
    try testgit.eachRefFormat(struct {
        fn inFormat(format: testgit.RefFormat) !void {
            const gpa = std.testing.allocator;
            const io = std.testing.io;
            for ([_]*const fn (Io, *testgit.Repo) anyerror!void{ skewedScript, shallowScript }) |script| {
                var pair: Pair = undefined;
                try Pair.init(gpa, io, &pair, format, script);
                defer pair.deinit();
                try pair.git.exec(io, &.{ "rebase", "main" });
                {
                    var repo = try pair.open(io);
                    defer repo.deinit(io);
                    const upstream = try oidOf(gpa, io, &pair.ours, "main");
                    const sheet = try rebase.plan(gpa, io, &repo, upstream, .{ .who = who, .grants = .none });
                    defer gpa.free(sheet);
                    try expect.equal(@as(usize, 1), std.mem.count(u8, sheet, "\npick ") + @intFromBool(std.mem.startsWith(u8, sheet, "pick ")));
                    var outcome = try rebase.start(gpa, io, &repo, upstream, .{ .who = who, .onto_name = "main", .grants = .none });
                    defer outcome.deinit();
                    try expect.equal(rebase.Outcome.Result.done, outcome.result);
                }
                try expectSameState(&pair, io, &rebase_state, &.{ "HEAD", "refs/heads/topic" });
            }
        }
    }.inFormat);
}

test "autosquash moves fixup and squash commits where git's does" {
    try testgit.eachRefFormat(struct {
        fn inFormat(format: testgit.RefFormat) !void {
            const gpa = std.testing.allocator;
            const io = std.testing.io;
            try testgit.requireGit(gpa, io);
            var pair: Pair = undefined;
            try Pair.init(gpa, io, &pair, format, sheetScript);
            defer pair.deinit();

            try useFixtureEditor(&pair, "GIT_SEQUENCE_EDITOR", "silent");
            try pair.git.exec(io, &.{ "rebase", "-i", "--autosquash", "main" });
            _ = pair.env.swapRemove("GIT_SEQUENCE_EDITOR");
            {
                var repo = try pair.open(io);
                defer repo.deinit(io);
                var outcome = try rebase.start(gpa, io, &repo, try oidOf(gpa, io, &pair.ours, "main"), .{
                    .who = who,
                    .onto_name = "main",
                    .interactive = true,
                    .autosquash = true,
                    .grants = .none,
                });
                defer outcome.deinit();
                try expect.equal(rebase.Outcome.Result.done, outcome.result);
            }
            try expectSameState(&pair, io, &rebase_state, &.{ "HEAD", "refs/heads/side" });
        }
    }.inFormat);
}

test "an exec line runs only through the programs the caller hands in" {
    try testgit.eachRefFormat(struct {
        fn inFormat(format: testgit.RefFormat) !void {
            const gpa = std.testing.allocator;
            const io = std.testing.io;
            try testgit.requireGit(gpa, io);
            var pair: Pair = undefined;
            try Pair.init(gpa, io, &pair, format, sheetScript);
            defer pair.deinit();

            const sheet = try sheetFor(gpa, io, &pair.git, &.{
                "pick side~4",
                "exec echo ran >> exec-log",
                "pick side~3",
                "exec false",
                "pick side~2",
            });
            defer gpa.free(sheet);
            {
                var repo = try pair.open(io);
                defer repo.deinit(io);
                try expect.failure(error.ExecNotPermitted, rebase.start(gpa, io, &repo, try oidOf(gpa, io, &pair.ours, "main"), .{ .who = who, .onto_name = "main", .todo = sheet, .grants = .none }));
                try std.testing.expect(!(try rebase.inProgress(io, &repo)));
            }
            for ([_]*testgit.Repo{&pair.git}) |r| try r.writeFile(io, ".git/info/exclude", "exec-log\n");
            try pair.ours.writeFile(io, ".git/info/exclude", "exec-log\n");
            try gitRebaseInteractive(io, &pair.git, sheet, &.{"main"});
            {
                var repo = try pair.open(io);
                defer repo.deinit(io);
                var outcome = try rebase.start(gpa, io, &repo, try oidOf(gpa, io, &pair.ours, "main"), .{
                    .who = who,
                    .onto_name = "main",
                    .todo = sheet,
                    .grants = .{ .programs = .{ .environ = &pair.env }, .hooks = null, .filters = .none },
                });
                defer outcome.deinit();
                try expect.equal(rebase.Stop.exec_failed, outcome.stopped.?);
                try std.testing.expectEqualStrings("false", outcome.exec.?);
            }
            try expectSameState(&pair, io, &rebase_state, &.{ "HEAD", "refs/heads/side" });
            const ran = try pair.ours.readFile(io, "exec-log");
            defer gpa.free(ran);
            try std.testing.expectEqualStrings("ran\n", ran);
        }
    }.inFormat);
}

test "going on without programs is refused with the exec line still to run" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var pair: Pair = undefined;
    try Pair.init(gpa, io, &pair, .files, sheetScript);
    defer pair.deinit();
    const sheet = try sheetFor(gpa, io, &pair.git, &.{ "pick side~4", "break", "exec echo ran >> exec-log", "pick side~3" });
    defer gpa.free(sheet);
    try pair.ours.writeFile(io, ".git/info/exclude", "exec-log\n");
    var repo = try pair.open(io);
    defer repo.deinit(io);
    const granted: rebase.Options = .{ .who = who, .onto_name = "main", .todo = sheet, .grants = .{ .programs = .{ .environ = &pair.env }, .hooks = null, .filters = .none } };
    const ungranted: rebase.Options = .{ .who = who, .grants = .none };
    {
        var outcome = try rebase.start(gpa, io, &repo, try oidOf(gpa, io, &pair.ours, "main"), granted);
        defer outcome.deinit();
        try expect.equal(rebase.Stop.@"break", outcome.stopped.?);
    }
    const left = try pair.ours.readFile(io, ".git/rebase-merge/git-rebase-todo");
    defer gpa.free(left);
    // A skip is refused before it takes away what is there.
    try pair.ours.writeFile(io, "base", "changed\n");
    try expect.failure(error.ExecNotPermitted, rebase.skip(gpa, io, &repo, ungranted));
    const base = try pair.ours.readFile(io, "base");
    defer gpa.free(base);
    try std.testing.expectEqualStrings("changed\n", base);
    try pair.ours.exec(io, &.{ "checkout", "-q", "--", "base" });
    try expect.failure(error.ExecNotPermitted, rebase.proceed(gpa, io, &repo, ungranted));
    const after = try pair.ours.readFile(io, ".git/rebase-merge/git-rebase-todo");
    defer gpa.free(after);
    try std.testing.expectEqualStrings(left, after);
    var outcome = try rebase.proceed(gpa, io, &repo, granted);
    defer outcome.deinit();
    try expect.equal(rebase.Outcome.Result.done, outcome.result);
    const ran = try pair.ours.readFile(io, "exec-log");
    defer gpa.free(ran);
    try std.testing.expectEqualStrings("ran\n", ran);
}

test "a sheet an exec line edits is worked through as it was left, as git's is" {
    try testgit.eachRefFormat(struct {
        fn inFormat(format: testgit.RefFormat) !void {
            const gpa = std.testing.allocator;
            const io = std.testing.io;
            try testgit.requireGit(gpa, io);
            var pair: Pair = undefined;
            try Pair.init(gpa, io, &pair, format, sheetScript);
            defer pair.deinit();
            const sheet = try sheetFor(gpa, io, &pair.git, &.{
                "pick side~4",
                "exec echo 'exec echo added >> exec-log' >> .git/rebase-merge/git-rebase-todo",
                "pick side~3",
                "exec echo ran >> exec-log",
                "break",
            });
            defer gpa.free(sheet);
            for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| try r.writeFile(io, ".git/info/exclude", "exec-log\n");
            try gitRebaseInteractive(io, &pair.git, sheet, &.{"main"});
            const options: rebase.Options = .{ .who = who, .onto_name = "main", .todo = sheet, .grants = .{ .programs = .{ .environ = &pair.env }, .hooks = null, .filters = .none } };
            {
                var repo = try pair.open(io);
                defer repo.deinit(io);
                var outcome = try rebase.start(gpa, io, &repo, try oidOf(gpa, io, &pair.ours, "main"), options);
                defer outcome.deinit();
                try expect.equal(rebase.Stop.@"break", outcome.stopped.?);
            }
            try expectSameState(&pair, io, &rebase_state, &.{ "HEAD", "refs/heads/side" });
            try pair.git.exec(io, &.{ "rebase", "--continue" });
            {
                var repo = try pair.open(io);
                defer repo.deinit(io);
                var outcome = try rebase.proceed(gpa, io, &repo, .{ .who = who, .grants = .{ .programs = .{ .environ = &pair.env }, .hooks = null, .filters = .none } });
                defer outcome.deinit();
                try expect.equal(rebase.Outcome.Result.done, outcome.result);
            }
            try expectSameState(&pair, io, &rebase_state, &.{ "HEAD", "refs/heads/side" });
            const ran = try pair.ours.readFile(io, "exec-log");
            defer gpa.free(ran);
            try std.testing.expectEqualStrings("ran\nadded\n", ran);
        }
    }.inFormat);
}

test "what an exec line prints is not held in memory" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var pair: Pair = undefined;
    try Pair.init(gpa, io, &pair, .files, sheetScript);
    defer pair.deinit();
    // 4 MB in all, 100 KB at a time.
    const command = try testgit.fixtureCommand(gpa, suite.path(.process_fixture), "bytes");
    defer gpa.free(command);
    var sheet: std.ArrayList(u8) = .empty;
    defer sheet.deinit(gpa);
    try sheet.appendSlice(gpa, "exec true");
    for (0..40) |_| {
        try sheet.appendSlice(gpa, " && ");
        try sheet.appendSlice(gpa, command);
    }
    try sheet.append(gpa, '\n');
    var repo = try pair.open(io);
    defer repo.deinit(io);
    var counting: Counting = .init(gpa);
    var outcome = try rebase.start(counting.allocator(), io, &repo, try oidOf(gpa, io, &pair.ours, "main"), .{
        .who = who,
        .onto_name = "main",
        .todo = sheet.items,
        .grants = .{ .programs = .{ .environ = &pair.env }, .hooks = null, .filters = .none },
        .exec_output = .ignore,
    });
    defer outcome.deinit();
    try expect.equal(rebase.Outcome.Result.done, outcome.result);
    try std.testing.expect(counting.peak_bytes < 2 << 20);
}

/// The most memory a rebase holds that works through `count` long lines.
fn sheetPeak(gpa: Allocator, io: Io, count: usize) !usize {
    var pair: Pair = undefined;
    try Pair.init(gpa, io, &pair, .files, sheetScript);
    defer pair.deinit();
    const oid = try pair.ours.line(io, &.{ "rev-parse", "side" });
    defer gpa.free(oid);
    var sheet: std.ArrayList(u8) = .empty;
    defer sheet.deinit(gpa);
    for (0..count) |_| {
        try sheet.print(gpa, "drop {s} ", .{oid});
        try sheet.appendNTimes(gpa, 'x', 2048);
        try sheet.append(gpa, '\n');
    }
    var repo = try pair.open(io);
    defer repo.deinit(io);
    var counting: Counting = .init(gpa);
    var outcome = try rebase.start(counting.allocator(), io, &repo, try oidOf(gpa, io, &pair.ours, "main"), .{ .who = who, .onto_name = "main", .todo = sheet.items, .grants = .none });
    defer outcome.deinit();
    try expect.equal(rebase.Outcome.Result.done, outcome.result);
    return counting.peak_bytes;
}

test "the memory a rebase holds grows with its sheet, not with the sheet at each of its lines" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const some = try sheetPeak(gpa, io, 40);
    const more = try sheetPeak(gpa, io, 160);
    try std.testing.expect(more < 8 * some);
}

test "a reworded commit keeps the headers git does not know, as git's does" {
    try testgit.eachRefFormat(struct {
        fn inFormat(format: testgit.RefFormat) !void {
            const gpa = std.testing.allocator;
            const io = std.testing.io;
            var pair: Pair = undefined;
            try Pair.init(gpa, io, &pair, format, sheetScript);
            defer pair.deinit();
            // `side` is one commit on top of `main`, which a rebase onto
            // `main` takes as it is.
            for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| {
                try r.exec(io, &.{ "checkout", "-q", "-B", "side", "main" });
                try r.exec(io, &.{ "commit", "-q", "--allow-empty", "-m", "carries a header" });
                const raw = try r.run(io, &.{ "cat-file", "commit", "HEAD" });
                defer gpa.free(raw);
                const carrying = try std.mem.replaceOwned(u8, gpa, raw, "\n\ncarries", "\nchange-id kkmpptxz\n\ncarries");
                defer gpa.free(carrying);
                const oid = try r.runInput(io, &.{ "hash-object", "-t", "commit", "-w", "--stdin" }, carrying);
                defer gpa.free(oid);
                try r.exec(io, &.{ "reset", "-q", "--hard", std.mem.trimEnd(u8, oid, "\n") });
            }
            const sheet = try sheetFor(gpa, io, &pair.git, &.{"reword side"});
            defer gpa.free(sheet);
            try gitRebaseInteractive(io, &pair.git, sheet, &.{"main"});
            {
                var repo = try pair.open(io);
                defer repo.deinit(io);
                var outcome = try rebase.start(gpa, io, &repo, try oidOf(gpa, io, &pair.ours, "main"), .{ .who = who, .onto_name = "main", .todo = sheet, .grants = .none });
                defer outcome.deinit();
                try expect.equal(rebase.Outcome.Result.done, outcome.result);
            }
            try expectSameState(&pair, io, &rebase_state, &.{ "HEAD", "refs/heads/side" });
            try expectSameOutput(gpa, io, &pair.git, &pair.ours, &.{ "cat-file", "commit", "side" });
        }
    }.inFormat);
}

test "labels, resets and merges rebuild a merge as git's does" {
    try testgit.eachRefFormat(struct {
        fn inFormat(format: testgit.RefFormat) !void {
            const gpa = std.testing.allocator;
            const io = std.testing.io;
            try testgit.requireGit(gpa, io);
            var pair: Pair = undefined;
            try Pair.init(gpa, io, &pair, format, mergeCommitScript);
            defer pair.deinit();

            for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| try r.exec(io, &.{ "checkout", "-q", "side" });
            const sheet = try sheetFor(gpa, io, &pair.git, &.{
                "label onto",
                "reset onto",
                "pick feature",
                "label feature",
                "reset onto",
                "pick side~1",
                "merge -C side feature # Merge branch 'feature' into side",
            });
            defer gpa.free(sheet);
            try gitRebaseInteractive(io, &pair.git, sheet, &.{"main"});
            {
                var repo = try pair.open(io);
                defer repo.deinit(io);
                var outcome = try rebase.start(gpa, io, &repo, try oidOf(gpa, io, &pair.ours, "main"), .{ .who = who, .onto_name = "main", .todo = sheet, .grants = .none });
                defer outcome.deinit();
                try expect.equal(rebase.Outcome.Result.done, outcome.result);
            }
            try expectSameState(&pair, io, &rebase_state, &.{ "HEAD", "refs/heads/side" });
            try expectSameOutput(gpa, io, &pair.git, &pair.ours, &.{ "for-each-ref", "refs/rewritten" });
        }
    }.inFormat);
}

test "an octopus merge line merges as git's sequencer does, and an unchanged one is reused" {
    try testgit.eachRefFormat(struct {
        fn inFormat(format: testgit.RefFormat) !void {
            const gpa = std.testing.allocator;
            const io = std.testing.io;
            try testgit.requireGit(gpa, io);
            var pair: Pair = undefined;
            try Pair.init(gpa, io, &pair, format, octopusScript);
            defer pair.deinit();
            for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| {
                try r.exec(io, &.{ "checkout", "-q", "-b", "side", "b3" });
                try r.exec(io, &.{ "merge", "-q", "--no-edit", "b1", "b4" });
                try r.exec(io, &.{ "tag", "octo" });
            }
            const octo = try pair.git.line(io, &.{ "rev-parse", "octo" });
            defer gpa.free(octo);
            const ahead = try pair.git.line(io, &.{ "rev-parse", "ahead" });
            defer gpa.free(ahead);
            var arena: std.heap.ArenaAllocator = .init(gpa);
            defer arena.deinit();
            const with_message = try arena.allocator().print("merge -C {s} lb1 lb4 # Merge branches 'b1' and 'b4' into side\n", .{octo});

            // Rebuilt on `main`, without and then with the original's message, and
            // then replayed where it stands, which reuses it, with a commit after.
            const plans = [_]struct { onto: []const u8, line: []const u8 }{
                .{ .onto = "main", .line = "merge lb1 lb4\n" },
                .{ .onto = "main", .line = with_message },
                .{ .onto = "b3~1", .line = try std.mem.concat(arena.allocator(), u8, &.{ with_message, "pick ", ahead, "\n" }) },
            };
            for (plans) |plan| {
                for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| try r.exec(io, &.{ "reset", "-q", "--hard", "octo" });
                const start_lines = try sheetFor(gpa, io, &pair.git, &.{
                    "label onto",
                    "reset b1",
                    "label lb1",
                    "reset b4",
                    "label lb4",
                    "reset onto",
                    "pick b3",
                });
                defer gpa.free(start_lines);
                const sheet = try std.mem.concat(gpa, u8, &.{ start_lines, plan.line });
                defer gpa.free(sheet);
                try gitRebaseInteractive(io, &pair.git, sheet, &.{plan.onto});
                {
                    var repo = try pair.open(io);
                    defer repo.deinit(io);
                    var outcome = try rebase.start(gpa, io, &repo, try oidOf(gpa, io, &pair.ours, plan.onto), .{ .who = who, .onto_name = plan.onto, .todo = sheet, .grants = .none });
                    defer outcome.deinit();
                    try expect.equal(rebase.Outcome.Result.done, outcome.result);
                }
                try expectSameState(&pair, io, &rebase_state, &.{ "HEAD", "refs/heads/side" });
            }
        }
    }.inFormat);
}

/// `topic` with two more branches at its first commit and a third checked
/// out there in a linked worktree.
fn branchesScript(io: Io, repo: *testgit.Repo) anyerror!void {
    try cleanScript(io, repo);
    try repo.writeFile(io, ".git/info/exclude", "held-wt\n");
    try repo.exec(io, &.{ "branch", "part", "clean~1" });
    try repo.exec(io, &.{ "branch", "zpart", "clean~1" });
    try repo.exec(io, &.{ "worktree", "add", "-q", "-b", "held", "held-wt", "clean~1" });
    try repo.exec(io, &.{ "checkout", "-q", "clean" });
}

test "update-refs moves the other branches with the commits they point at, and not one checked out elsewhere" {
    try testgit.eachRefFormat(struct {
        fn inFormat(format: testgit.RefFormat) !void {
            const gpa = std.testing.allocator;
            const io = std.testing.io;
            var pair: Pair = undefined;
            try Pair.init(gpa, io, &pair, format, branchesScript);
            defer pair.deinit();

            try pair.git.exec(io, &.{ "rebase", "--update-refs", "main" });
            {
                var repo = try pair.open(io);
                defer repo.deinit(io);
                const sheet = try rebase.plan(gpa, io, &repo, try oidOf(gpa, io, &pair.ours, "main"), .{ .who = who, .update_refs = true, .grants = .none });
                defer gpa.free(sheet);
                try std.testing.expect(std.mem.find(u8, sheet, "update-ref refs/heads/zpart\n\nupdate-ref refs/heads/part\n\n") != null);
                try std.testing.expect(std.mem.find(u8, sheet, "# Ref refs/heads/held checked out at '") != null);
                var outcome = try rebase.start(gpa, io, &repo, try oidOf(gpa, io, &pair.ours, "main"), .{ .who = who, .onto_name = "main", .update_refs = true, .grants = .none });
                defer outcome.deinit();
                try expect.equal(rebase.Outcome.Result.done, outcome.result);
            }
            try expectSameState(&pair, io, &rebase_state, &.{ "HEAD", "refs/heads/clean", "refs/heads/part", "refs/heads/zpart", "refs/heads/held" });
            try expectSameOutput(gpa, io, &pair.git, &pair.ours, &.{ "for-each-ref", "refs/heads" });
        }
    }.inFormat);
}

test "a planned sheet for a branch other than HEAD's leaves that branch to the rebase, as git's does" {
    try testgit.eachRefFormat(struct {
        fn inFormat(format: testgit.RefFormat) !void {
            const gpa = std.testing.allocator;
            const io = std.testing.io;
            var pair: Pair = undefined;
            try Pair.init(gpa, io, &pair, format, branchesScript);
            defer pair.deinit();
            for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| try r.exec(io, &.{ "checkout", "-q", "main" });

            {
                var repo = try pair.open(io);
                defer repo.deinit(io);
                const upstream = try oidOf(gpa, io, &pair.ours, "main");
                var options: rebase.Options = .{ .who = who, .onto_name = "main", .branch = "clean", .update_refs = true, .grants = .none };
                const sheet = try rebase.plan(gpa, io, &repo, upstream, options);
                defer gpa.free(sheet);
                try std.testing.expect(std.mem.find(u8, sheet, "update-ref refs/heads/clean\n") == null);
                try std.testing.expect(std.mem.find(u8, sheet, "# Ref refs/heads/clean checked out at '") != null);
                // A line for it all the same changes nothing.
                const with_line = try std.mem.concat(gpa, u8, &.{ sheet, "update-ref refs/heads/clean\n" });
                defer gpa.free(with_line);
                options.todo = with_line;
                // git stops at such a line, the branch moved already: what
                // it comes to with a line that does nothing is what counts.
                const with_noop = try std.mem.concat(gpa, u8, &.{ sheet, "noop\n" });
                defer gpa.free(with_noop);
                try gitRebaseInteractive(io, &pair.git, with_noop, &.{ "--update-refs", "main", "clean" });
                var outcome = try rebase.start(gpa, io, &repo, upstream, options);
                defer outcome.deinit();
                try expect.equal(rebase.Outcome.Result.done, outcome.result);
            }
            try expectSameState(&pair, io, &rebase_state, &.{ "HEAD", "refs/heads/clean", "refs/heads/part", "refs/heads/zpart" });
            try expectSameOutput(gpa, io, &pair.git, &pair.ours, &.{ "for-each-ref", "refs/heads" });
        }
    }.inFormat);
}

test "a branch update-refs records that was moved meanwhile stays, the others move, and the rebase finishes once it is back" {
    try testgit.eachRefFormat(struct {
        fn inFormat(format: testgit.RefFormat) !void {
            const gpa = std.testing.allocator;
            const io = std.testing.io;
            var pair: Pair = undefined;
            try Pair.init(gpa, io, &pair, format, divergedScript);
            defer pair.deinit();
            for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| {
                try r.exec(io, &.{ "checkout", "-q", "topic" });
                try r.exec(io, &.{ "branch", "part", "topic~2" });
                try r.exec(io, &.{ "branch", "zpart", "topic~2" });
                try r.writeFile(io, "t3", "not committed\n");
            }
            const was = try pair.ours.line(io, &.{ "rev-parse", "part" });
            defer gpa.free(was);
            try gitMayFail(io, &pair.git, &.{ "rebase", "--update-refs", "--autostash", "main" });
            var repo = try pair.open(io);
            defer repo.deinit(io);
            {
                var outcome = try rebase.start(gpa, io, &repo, try oidOf(gpa, io, &pair.ours, "main"), .{ .who = who, .onto_name = "main", .update_refs = true, .autostash = true, .grants = .none });
                defer outcome.deinit();
                try expect.equal(rebase.Stop.conflict, outcome.stopped.?);
            }
            for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| {
                try r.exec(io, &.{ "update-ref", "refs/heads/part", "main" });
                try r.writeFile(io, "f", "a\nboth\nc\n");
                try r.exec(io, &.{ "add", "f" });
            }
            try gitMayFail(io, &pair.git, &.{ "rebase", "--continue" });
            var blocked: three_way.Blocked = .{};
            try expect.failure(error.ExpectedValueMismatch, rebase.proceed(gpa, io, &repo, .{ .who = who, .blocked = &blocked, .grants = .none }));
            try std.testing.expectEqualStrings("refs/heads/part", blocked.path());
            try std.testing.expect(try rebase.inProgress(io, &repo));
            try expectSameOutput(gpa, io, &pair.git, &pair.ours, &.{ "for-each-ref", "refs/heads" });

            try pair.ours.exec(io, &.{ "update-ref", "refs/heads/part", was });
            {
                var outcome = try rebase.proceed(gpa, io, &repo, .{ .who = who, .grants = .none });
                defer outcome.deinit();
                try expect.equal(rebase.Outcome.Result.done, outcome.result);
                try expect.equal(@as(usize, 3), outcome.rewritten.len);
                try std.testing.expect(outcome.restored != null);
            }
            try std.testing.expect(!try rebase.inProgress(io, &repo));
            const part = try oidOf(gpa, io, &pair.ours, "part");
            try std.testing.expect(part.eql(try oidOf(gpa, io, &pair.ours, "topic~2")));
            try std.testing.expect(part.eql(try oidOf(gpa, io, &pair.ours, "zpart")));
            const kept = try pair.ours.readFile(io, "t3");
            defer gpa.free(kept);
            try std.testing.expectEqualStrings("not committed\n", kept);
        }
    }.inFormat);
}

test "a branch named to rebase is switched to first, and a detached HEAD rebases where it stands" {
    try testgit.eachRefFormat(struct {
        fn inFormat(format: testgit.RefFormat) !void {
            const gpa = std.testing.allocator;
            const io = std.testing.io;
            var pair: Pair = undefined;
            try Pair.init(gpa, io, &pair, format, cleanScript);
            defer pair.deinit();

            try pair.git.exec(io, &.{ "rebase", "main", "clean" });
            {
                var repo = try pair.open(io);
                defer repo.deinit(io);
                var outcome = try rebase.start(gpa, io, &repo, try oidOf(gpa, io, &pair.ours, "main"), .{ .who = who, .onto_name = "main", .branch = "clean", .grants = .none });
                defer outcome.deinit();
                try expect.equal(rebase.Outcome.Result.done, outcome.result);
            }
            try expectSameState(&pair, io, &rebase_state, &.{ "HEAD", "refs/heads/clean", "refs/heads/main" });

            for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| try r.exec(io, &.{ "checkout", "-q", "--detach", "topic" });
            try gitMayFail(io, &pair.git, &.{ "rebase", "main~0" });
            {
                var repo = try pair.open(io);
                defer repo.deinit(io);
                var outcome = try rebase.start(gpa, io, &repo, try oidOf(gpa, io, &pair.ours, "main"), .{ .who = who, .onto_name = "main~0", .grants = .none });
                defer outcome.deinit();
            }
            try expectSameState(&pair, io, &rebase_state, &.{ "HEAD", "refs/heads/topic" });
        }
    }.inFormat);
}

test "the messages a person would edit come from the caller, and land as an editor's would" {
    try testgit.eachRefFormat(struct {
        fn inFormat(format: testgit.RefFormat) !void {
            const gpa = std.testing.allocator;
            const io = std.testing.io;
            try testgit.requireGit(gpa, io);
            var pair: Pair = undefined;
            try Pair.init(gpa, io, &pair, format, sheetScript);
            defer pair.deinit();

            const sheet = try sheetFor(gpa, io, &pair.git, &.{
                "reword side~4",
                "pick side~3",
                "squash side~2",
            });
            defer gpa.free(sheet);
            // git's editor writes the same text over whatever it is shown.
            try pair.git.writeFile(io, ".git/relic-message", "Edited by hand\n\n# a comment the cleanup takes away\nwith a body\n");
            try useFixtureEditor(&pair, "GIT_EDITOR", "copy-file .git/relic-message");
            try gitRebaseInteractive(io, &pair.git, sheet, &.{"main"});
            try useFixtureEditor(&pair, "GIT_EDITOR", "silent");

            const Editor = struct {
                const Self = @This();

                seen: [4]rebase.MessageKind = undefined,
                count: usize = 0,
                interface: rebase.Messages = .{ .vtable = &.{ .edit = edit } },
                fn edit(messages: *rebase.Messages, kind: rebase.MessageKind, proposed: []const u8) ?[]const u8 {
                    const self: *Self = @fieldParentPtr("interface", messages);
                    std.debug.assert(proposed.len != 0);
                    self.seen[self.count] = kind;
                    self.count += 1;
                    return "Edited by hand\n\n# a comment the cleanup takes away\nwith a body\n";
                }
            };
            var editor: Editor = .{};
            {
                var repo = try pair.open(io);
                defer repo.deinit(io);
                var outcome = try rebase.start(gpa, io, &repo, try oidOf(gpa, io, &pair.ours, "main"), .{
                    .who = who,
                    .onto_name = "main",
                    .todo = sheet,
                    .messages = &editor.interface,
                    .grants = .none,
                });
                defer outcome.deinit();
                try expect.equal(rebase.Outcome.Result.done, outcome.result);
            }
            try expect.equal(@as(usize, 2), editor.count);
            try expect.equal(rebase.MessageKind.reword, editor.seen[0]);
            try expect.equal(rebase.MessageKind.squash, editor.seen[1]);
            try expectSameState(&pair, io, &rebase_state, &.{ "HEAD", "refs/heads/side" });
        }
    }.inFormat);
}

/// `topic` renames a file and `main` edits it; before that, `topic`
/// renamed a file `main` leaves alone.
fn renameScript(io: Io, repo: *testgit.Repo) anyerror!void {
    try repo.writeFile(io, "moved", "1\n2\n3\n4\n5\n6\n7\n8\n");
    try repo.writeFile(io, "quiet", "q1\nq2\nq3\n");
    try repo.exec(io, &.{ "add", "-A" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "base" });
    try repo.exec(io, &.{ "checkout", "-q", "-b", "quiet" });
    try repo.exec(io, &.{ "mv", "quiet", "quiet-renamed" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "rename the quiet one" });
    try repo.exec(io, &.{ "checkout", "-q", "-b", "topic" });
    try repo.exec(io, &.{ "mv", "moved", "elsewhere" });
    try repo.writeFile(io, "elsewhere", "1\n2\n3\n4\n5\n6\n7\n8\n9\n");
    try repo.exec(io, &.{ "add", "-A" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "rename and extend" });
    try repo.exec(io, &.{ "checkout", "-q", "main" });
    try repo.writeFile(io, "moved", "one\n2\n3\n4\n5\n6\n7\n8\n");
    try repo.exec(io, &.{ "commit", "-q", "-am", "edit in place" });
}

test "a merge carries one side's edit across the other side's rename, as git's does" {
    try testgit.eachRefFormat(struct {
        fn inFormat(format: testgit.RefFormat) !void {
            const gpa = std.testing.allocator;
            const io = std.testing.io;
            var pair: Pair = undefined;
            try Pair.init(gpa, io, &pair, format, renameScript);
            defer pair.deinit();

            // git follows `moved` to `elsewhere` and merges the edit into it.
            try pair.git.exec(io, &.{ "merge", "--no-edit", "topic" });
            {
                var repo = try pair.open(io);
                defer repo.deinit(io);
                const target = try merging.resolve(gpa, io, &repo, "topic");
                var outcome = try merging.start(gpa, io, &repo, target, .{ .who = who, .grants = .none });
                defer outcome.deinit();
                try expect.equal(merging.Outcome.Result.merged, outcome.result);
            }
            try expectSameState(&pair, io, &merge_state, &main_logs);
        }
    }.inFormat);
}

test "with renames off the same merge conflicts as git's does" {
    try testgit.eachRefFormat(struct {
        fn inFormat(format: testgit.RefFormat) !void {
            const gpa = std.testing.allocator;
            const io = std.testing.io;
            // git before 2.50 merges this history to another tree.
            var pair: Pair = undefined;
            try Pair.init(gpa, io, &pair, format, renameScript);
            defer pair.deinit();

            for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| try r.configure(io, &.{.{ .set = .{ .name = "merge.renames", .value = "false" } }});
            try gitMayFail(io, &pair.git, &.{ "merge", "topic" });
            {
                var repo = try pair.open(io);
                defer repo.deinit(io);
                const target = try merging.resolve(gpa, io, &repo, "topic");
                var outcome = try merging.start(gpa, io, &repo, target, .{ .who = who, .grants = .none });
                defer outcome.deinit();
                try expect.equal(merging.Outcome.Result.conflicted, outcome.result);
            }
            try expectSameState(&pair, io, &merge_state, &main_logs);
        }
    }.inFormat);
}

/// `gone` adds a file and takes it away again.
fn goneScript(io: Io, repo: *testgit.Repo) anyerror!void {
    try cleanScript(io, repo);
    try repo.exec(io, &.{ "checkout", "-q", "-b", "gone", "topic~3" });
    try repo.writeFile(io, "tmp", "for a while\n");
    try repo.exec(io, &.{ "add", "tmp" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "add tmp" });
    try repo.exec(io, &.{ "rm", "-q", "tmp" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "remove tmp" });
    try repo.writeFile(io, "tmp", "in the way\n");
}

test "a pick refused for an untracked file goes back on the sheet, and continues once the file is gone" {
    try testgit.eachRefFormat(struct {
        fn inFormat(format: testgit.RefFormat) !void {
            const gpa = std.testing.allocator;
            const io = std.testing.io;
            var pair: Pair = undefined;
            try Pair.init(gpa, io, &pair, format, goneScript);
            defer pair.deinit();

            try gitMayFail(io, &pair.git, &.{ "rebase", "main" });
            {
                var repo = try pair.open(io);
                defer repo.deinit(io);
                var blocked: three_way.Blocked = .{};
                try expect.failure(error.UntrackedWouldBeOverwritten, rebase.start(gpa, io, &repo, try oidOf(gpa, io, &pair.ours, "main"), .{ .who = who, .onto_name = "main", .blocked = &blocked, .grants = .none }));
                try std.testing.expectEqualStrings("tmp", blocked.path());
            }
            try expectSameState(&pair, io, &rebase_state, &.{ "HEAD", "refs/heads/gone" });

            // Each continues the other's once the file is out of the way.
            for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| try r.dir.deleteFile(io, "tmp");
            try pair.ours.exec(io, &.{ "rebase", "--continue" });
            {
                var repo = try repo_mod.Repository.open(gpa, io, pair.git.dir, .{});
                defer repo.deinit(io);
                var outcome = try rebase.proceed(gpa, io, &repo, .{ .who = who, .grants = .none });
                defer outcome.deinit();
                try expect.equal(rebase.Outcome.Result.done, outcome.result);
            }
            try expectSameState(&pair, io, &rebase_state, &.{ "HEAD", "refs/heads/gone" });
        }
    }.inFormat);
}

test "a cherry-pick sequence refused for an untracked file leaves what git's leaves" {
    try testgit.eachRefFormat(struct {
        fn inFormat(format: testgit.RefFormat) !void {
            const gpa = std.testing.allocator;
            const io = std.testing.io;
            try testgit.requireGit(gpa, io);
            var pair: Pair = undefined;
            try Pair.init(gpa, io, &pair, format, goneScript);
            defer pair.deinit();

            for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| try r.exec(io, &.{ "checkout", "-q", "main" });
            try gitMayFail(io, &pair.git, &.{ "cherry-pick", "gone~1", "gone" });
            {
                var repo = try pair.open(io);
                defer repo.deinit(io);
                const commits = [_]Oid{ try oidOf(gpa, io, &pair.ours, "gone~1"), try oidOf(gpa, io, &pair.ours, "gone") };
                try expect.failure(error.UntrackedWouldBeOverwritten, sequencer.pick(gpa, io, &repo, &commits, .{ .who = who, .grants = .none }));
            }
            try expectSameState(&pair, io, &pick_state, &main_logs);

            // With the file gone, each aborts the other's.
            for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| try r.dir.deleteFile(io, "tmp");
            try pair.ours.exec(io, &.{ "cherry-pick", "--abort" });
            {
                var repo = try repo_mod.Repository.open(gpa, io, pair.git.dir, .{});
                defer repo.deinit(io);
                try sequencer.abort(gpa, io, &repo, .{ .who = who, .grants = .none });
            }
            try expectSameState(&pair, io, &pick_state, &main_logs);
        }
    }.inFormat);
}

/// Paths each side turns into something the other cannot take as it is: a
/// file where the other made a directory, and a file both sides renamed
/// differently.
fn shapesScript(io: Io, repo: *testgit.Repo) anyerror!void {
    try repo.writeFile(io, "df", "a file\n");
    try repo.writeFile(io, "twice", "one\ntwo\nthree\nfour\nfive\nsix\n");
    try repo.exec(io, &.{ "add", "-A" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "base" });
    try repo.exec(io, &.{ "checkout", "-q", "-b", "topic" });
    try repo.exec(io, &.{ "rm", "-q", "df" });
    try repo.writeFile(io, "df/inside", "now a directory\n");
    try repo.exec(io, &.{ "mv", "twice", "twice-topic" });
    try repo.exec(io, &.{ "add", "-A" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "topic" });
    try repo.exec(io, &.{ "checkout", "-q", "main" });
    try repo.writeFile(io, "df", "a file, changed\n");
    try repo.exec(io, &.{ "mv", "twice", "twice-main" });
    try repo.exec(io, &.{ "commit", "-q", "-am", "main" });
}

/// A symlink on one side where the other kept, and changed, a file.
fn linkMeetsFileScript(io: Io, repo: *testgit.Repo) anyerror!void {
    try repo.writeFile(io, "kind", "a regular file\n");
    try repo.exec(io, &.{ "add", "-A" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "base" });
    try repo.exec(io, &.{ "checkout", "-q", "-b", "topic" });
    try repo.writeFile(io, "kind", "a regular file, changed\n");
    try repo.exec(io, &.{ "commit", "-q", "-am", "topic" });
    try repo.exec(io, &.{ "checkout", "-q", "main" });
    try repo.exec(io, &.{ "rm", "-q", "kind" });
    const link = try repo.runInput(io, &.{ "hash-object", "-w", "--stdin" }, "somewhere");
    defer repo.gpa.free(link);
    const cacheinfo = try repo.gpa.print("120000,{s},kind", .{std.mem.trimEnd(u8, link, "\n")});
    defer repo.gpa.free(cacheinfo);
    try repo.exec(io, &.{ "update-index", "--add", "--cacheinfo", cacheinfo });
    try repo.exec(io, &.{ "commit", "-q", "-m", "main" });
    try repo.exec(io, &.{ "checkout", "-q", "-f", "main" });
}

/// Merges `topic` into `main` on both sides, then aborts on both, and
/// requires each step to leave the two alike.
fn expectMergeStopsAlike(format: testgit.RefFormat, script: *const fn (Io, *testgit.Repo) anyerror!void) !void {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    try testgit.requireGit(gpa, io);
    var pair: Pair = undefined;
    try Pair.init(gpa, io, &pair, format, script);
    defer pair.deinit();

    try gitMayFail(io, &pair.git, &.{ "merge", "topic" });
    {
        var repo = try pair.open(io);
        defer repo.deinit(io);
        const target = try merging.resolve(gpa, io, &repo, "topic");
        var outcome = try merging.start(gpa, io, &repo, target, .{ .who = who, .grants = .none });
        defer outcome.deinit();
        try expect.equal(merging.Outcome.Result.conflicted, outcome.result);
    }
    try expectSameState(&pair, io, &merge_state, &main_logs);

    // Each side aborts its own, and they agree on what is left.
    try pair.git.exec(io, &.{ "merge", "--abort" });
    {
        var repo = try pair.open(io);
        defer repo.deinit(io);
        _ = try merging.abort(gpa, io, &repo, .{ .who = who, .grants = .none });
    }
    try expectSameState(&pair, io, &merge_state, &main_logs);
}

test "a file meeting a directory and a double rename stop as git's merge does" {
    try testgit.eachRefFormat(struct {
        fn inFormat(format: testgit.RefFormat) !void {
            try expectMergeStopsAlike(format, shapesScript);
        }
    }.inFormat);
}

test "a symlink meeting a file stops as git's merge does" {
    try testgit.eachRefFormat(struct {
        fn inFormat(format: testgit.RefFormat) !void {
            // Git for Windows may check out the symbolic link as a plain file.
            if (builtin.target.os.tag == .windows) return error.SkipZigTest;
            try expectMergeStopsAlike(format, linkMeetsFileScript);
        }
    }.inFormat);
}

/// Two branches that each merged the other, with conflicting changes to
/// one file before, so their two merge bases conflict with each other.
fn conflictingBasesScript(io: Io, repo: *testgit.Repo) anyerror!void {
    try repo.writeFile(io, "f", "1\n2\n3\n4\n5\n");
    try repo.exec(io, &.{ "add", "-A" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "base" });
    try repo.exec(io, &.{ "checkout", "-q", "-b", "topic" });
    try repo.writeFile(io, "f", "1\ntopic\n3\n4\n5\n");
    try repo.exec(io, &.{ "commit", "-q", "-am", "topic one" });
    try repo.exec(io, &.{ "checkout", "-q", "main" });
    try repo.writeFile(io, "f", "1\nmain\n3\n4\n5\n");
    try repo.exec(io, &.{ "commit", "-q", "-am", "main one" });
    try repo.exec(io, &.{ "merge", "-q", "-s", "ours", "--no-edit", "topic" });
    try repo.writeFile(io, "f", "1\nmain\n3\n4\nmain five\n");
    try repo.exec(io, &.{ "commit", "-q", "-am", "main two" });
    try repo.exec(io, &.{ "checkout", "-q", "topic" });
    try repo.exec(io, &.{ "merge", "-q", "-s", "ours", "--no-edit", "main~2" });
    try repo.writeFile(io, "f", "one\ntopic\n3\n4\n5\n");
    try repo.exec(io, &.{ "commit", "-q", "-am", "topic two" });
    try repo.exec(io, &.{ "checkout", "-q", "main" });
}

test "a criss-cross merge whose bases conflict leaves git's nested markers" {
    try testgit.eachRefFormat(struct {
        fn inFormat(format: testgit.RefFormat) !void {
            const gpa = std.testing.allocator;
            const io = std.testing.io;
            var pair: Pair = undefined;
            try Pair.init(gpa, io, &pair, format, conflictingBasesScript);
            defer pair.deinit();

            for ([_][]const u8{ "merge", "diff3" }) |style| {
                for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| try r.configure(io, &.{.{ .set = .{ .name = "merge.conflictStyle", .value = style } }});
                try gitMayFail(io, &pair.git, &.{ "merge", "topic" });
                {
                    var repo = try pair.open(io);
                    defer repo.deinit(io);
                    const target = try merging.resolve(gpa, io, &repo, "topic");
                    var outcome = try merging.start(gpa, io, &repo, target, .{ .who = who, .grants = .none });
                    defer outcome.deinit();
                }
                try expectSameState(&pair, io, &merge_state, &main_logs);
                for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| try r.exec(io, &.{ "merge", "--abort" });
            }
        }
    }.inFormat);
}

/// `main` moves a directory; `topic` edits a file in it and adds one.
fn movedDirectoryScript(io: Io, repo: *testgit.Repo) anyerror!void {
    try repo.writeFile(io, "lib/a", "a1\na2\na3\na4\na5\na6\n");
    try repo.writeFile(io, "lib/b", "b1\nb2\nb3\nb4\nb5\nb6\n");
    try repo.exec(io, &.{ "add", "-A" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "base" });
    try repo.exec(io, &.{ "checkout", "-q", "-b", "topic" });
    try repo.writeFile(io, "lib/a", "a1\na2\nA3\na4\na5\na6\n");
    try repo.exec(io, &.{ "commit", "-q", "-am", "edit a" });
    try repo.writeFile(io, "lib/c", "new\n");
    try repo.exec(io, &.{ "add", "-A" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "add c" });
    try repo.exec(io, &.{ "checkout", "-q", "main" });
    try repo.exec(io, &.{ "mv", "lib", "src" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "move lib" });
}

test "cherry-picks and a rebase follow a moved directory as git's do" {
    try testgit.eachRefFormat(struct {
        fn inFormat(format: testgit.RefFormat) !void {
            const gpa = std.testing.allocator;
            const io = std.testing.io;
            var pair: Pair = undefined;
            try Pair.init(gpa, io, &pair, format, movedDirectoryScript);
            defer pair.deinit();

            // The edit follows `lib/a` to `src/a`; the new file is a location
            // conflict, as git's default `merge.directoryRenames` makes it.
            try gitMayFail(io, &pair.git, &.{ "cherry-pick", "topic~1", "topic" });
            {
                var repo = try pair.open(io);
                defer repo.deinit(io);
                const commits = try revList(gpa, io, &pair.ours, "main..topic");
                defer gpa.free(commits);
                var outcome = try sequencer.pick(gpa, io, &repo, commits, .{ .who = who, .grants = .none });
                defer outcome.deinit();
            }
            try expectSameState(&pair, io, &pick_state, &main_logs);
            for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| try r.exec(io, &.{ "cherry-pick", "--abort" });

            // Rebased the other way, the moved directory takes topic's commits.
            for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| {
                try r.configure(io, &.{.{ .set = .{ .name = "merge.directoryRenames", .value = "true" } }});
                try r.exec(io, &.{ "checkout", "-q", "topic" });
            }
            try gitMayFail(io, &pair.git, &.{ "rebase", "main" });
            {
                var repo = try pair.open(io);
                defer repo.deinit(io);
                var outcome = try rebase.start(gpa, io, &repo, try oidOf(gpa, io, &pair.ours, "main"), .{ .who = who, .onto_name = "main", .grants = .none });
                defer outcome.deinit();
                try expect.equal(rebase.Outcome.Result.done, outcome.result);
            }
            try expectSameState(&pair, io, &rebase_state, &.{ "HEAD", "refs/heads/topic" });
        }
    }.inFormat);
}

/// A submodule checked out in place, which `main` moves one commit on and
/// `topic` two.
fn submoduleScript(io: Io, repo: *testgit.Repo) anyerror!void {
    try repo.writeFile(io, "top", "top\n");
    try repo.exec(io, &.{ "add", "-A" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "base" });
    try repo.exec(io, &.{ "init", "-q", "-b", "main", "sub" });
    try repo.writeFile(io, "sub/s", "s1\n");
    try repo.exec(io, &.{ "-C", "sub", "add", "-A" });
    try repo.exec(io, &.{ "-C", "sub", "commit", "-q", "-m", "s1" });
    try repo.exec(io, &.{ "submodule", "add", "-q", "./sub", "sub" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "add sub" });
    try repo.writeFile(io, "sub/s", "s2\n");
    try repo.exec(io, &.{ "-C", "sub", "commit", "-q", "-am", "s2" });
    try repo.writeFile(io, "sub/s", "s3\n");
    try repo.exec(io, &.{ "-C", "sub", "commit", "-q", "-am", "s3" });
    try repo.exec(io, &.{ "checkout", "-q", "-b", "topic" });
    try repo.exec(io, &.{ "add", "sub" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "sub to s3" });
    try repo.exec(io, &.{ "checkout", "-q", "main" });
    try repo.exec(io, &.{ "-C", "sub", "checkout", "-q", "HEAD~1" });
    try repo.exec(io, &.{ "add", "sub" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "sub to s2" });
}

test "a submodule both sides moved forward is fast-forwarded as git's merge does" {
    try testgit.eachRefFormat(struct {
        fn inFormat(format: testgit.RefFormat) !void {
            const gpa = std.testing.allocator;
            const io = std.testing.io;
            var pair: Pair = undefined;
            try Pair.init(gpa, io, &pair, format, submoduleScript);
            defer pair.deinit();

            try pair.git.exec(io, &.{ "merge", "--no-edit", "topic" });
            {
                var repo = try pair.open(io);
                defer repo.deinit(io);
                const target = try merging.resolve(gpa, io, &repo, "topic");
                var outcome = try merging.start(gpa, io, &repo, target, .{ .who = who, .grants = .none });
                defer outcome.deinit();
                try expect.equal(merging.Outcome.Result.merged, outcome.result);
            }
            try expectSameState(&pair, io, &merge_state, &main_logs);
        }
    }.inFormat);
}

test "a merge moves a submodule forward in a repository only safe.directory lets open, the submodule not named there" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    try submoduleScript(io, &git);
    const top = try git.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(top);
    const normal = try safe.normalize(gpa, top);
    defer gpa.free(normal);
    const named = try gpa.print("safe.directory={s}", .{normal});
    defer gpa.free(named);
    const options: repo_mod.Repository.OpenOptions = .{ .discover = false, .ownership = .assume_different, .user_config = .{ .command = &.{named} } };
    {
        var sub = try git.dir.openDir(io, "sub", .{});
        defer sub.close(io);
        try std.testing.expectError(error.DubiousOwnership, repo_mod.Repository.open(gpa, io, sub, options));
    }
    var repo = try repo_mod.Repository.open(gpa, io, git.dir, options);
    defer repo.deinit(io);
    const target = try merging.resolve(gpa, io, &repo, "topic");
    var outcome = try merging.start(gpa, io, &repo, target, .{ .who = who, .grants = .none });
    defer outcome.deinit();
    try expect.equal(merging.Outcome.Result.merged, outcome.result);
    const merged = try git.line(io, &.{ "rev-parse", "HEAD:sub" });
    defer gpa.free(merged);
    const forward = try git.line(io, &.{ "rev-parse", "topic:sub" });
    defer gpa.free(forward);
    try std.testing.expectEqualStrings(forward, merged);
}

/// The submodule's two sides diverge, and a merge of them exists in it.
pub fn divergedSubmoduleScript(io: Io, repo: *testgit.Repo) anyerror!void {
    try repo.writeFile(io, "top", "top\n");
    try repo.exec(io, &.{ "add", "-A" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "base" });
    try repo.exec(io, &.{ "init", "-q", "-b", "main", "sub" });
    try repo.writeFile(io, "sub/s", "s1\n");
    try repo.exec(io, &.{ "-C", "sub", "add", "-A" });
    try repo.exec(io, &.{ "-C", "sub", "commit", "-q", "-m", "s1" });
    try repo.exec(io, &.{ "submodule", "add", "-q", "./sub", "sub" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "add sub" });
    try repo.exec(io, &.{ "-C", "sub", "checkout", "-q", "-b", "left" });
    try repo.writeFile(io, "sub/left", "l\n");
    try repo.exec(io, &.{ "-C", "sub", "add", "-A" });
    try repo.exec(io, &.{ "-C", "sub", "commit", "-q", "-m", "left" });
    try repo.exec(io, &.{ "-C", "sub", "checkout", "-q", "-b", "right", "main" });
    try repo.writeFile(io, "sub/right", "r\n");
    try repo.exec(io, &.{ "-C", "sub", "add", "-A" });
    try repo.exec(io, &.{ "-C", "sub", "commit", "-q", "-m", "right" });
    try repo.exec(io, &.{ "-C", "sub", "checkout", "-q", "-b", "joined" });
    try repo.exec(io, &.{ "-C", "sub", "merge", "-q", "--no-edit", "left" });
    try repo.exec(io, &.{ "-C", "sub", "checkout", "-q", "right" });
    try repo.exec(io, &.{ "checkout", "-q", "-b", "topic" });
    try repo.exec(io, &.{ "add", "sub" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "sub to right" });
    try repo.exec(io, &.{ "checkout", "-q", "main" });
    try repo.exec(io, &.{ "-C", "sub", "checkout", "-q", "left" });
    try repo.exec(io, &.{ "add", "sub" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "sub to left" });
}

test "a submodule the two sides took different ways is a conflict as git's merge leaves it" {
    try testgit.eachRefFormat(struct {
        fn inFormat(format: testgit.RefFormat) !void {
            const gpa = std.testing.allocator;
            const io = std.testing.io;
            var pair: Pair = undefined;
            try Pair.init(gpa, io, &pair, format, divergedSubmoduleScript);
            defer pair.deinit();

            try gitMayFail(io, &pair.git, &.{ "merge", "topic" });
            {
                var repo = try pair.open(io);
                defer repo.deinit(io);
                const target = try merging.resolve(gpa, io, &repo, "topic");
                var outcome = try merging.start(gpa, io, &repo, target, .{ .who = who, .grants = .none });
                defer outcome.deinit();
                try expect.equal(merging.Outcome.Result.conflicted, outcome.result);
                try expect.equal(ort.MessageKind.submodule_possible_resolution, outcome.messages[0].kind);
            }
            try expectSameState(&pair, io, &merge_state, &main_logs);
        }
    }.inFormat);
}

/// Every file under `.git/rr-cache` and `.git/MERGE_RR`, compared between
/// the two copies.
fn expectSameRerere(pair: *Pair, io: Io) !void {
    const gpa = pair.gpa;
    var listings: [2]std.ArrayList(u8) = .{ .empty, .empty };
    defer for (&listings) |*l| l.deinit(gpa);
    for ([_]*testgit.Repo{ &pair.git, &pair.ours }, 0..) |r, i| {
        const mr = try readOrMissing(gpa, io, r, ".git/MERGE_RR");
        defer gpa.free(mr);
        try listings[i].print(gpa, "MERGE_RR: {s}\n", .{mr});
        var cache = r.dir.openDir(io, ".git/rr-cache", .{ .iterate = true }) catch {
            try listings[i].appendSlice(gpa, "no rr-cache\n");
            continue;
        };
        defer cache.close(io);
        var names: std.ArrayList([]u8) = .empty;
        defer {
            for (names.items) |n| gpa.free(n);
            names.deinit(gpa);
        }
        var walker = try cache.walk(gpa);
        defer walker.deinit();
        while (try walker.next(io)) |entry| {
            if (entry.kind == .directory) {
                try listings[i].print(gpa, "directory {s}\n", .{entry.path});
                continue;
            }
            if (entry.kind != .file) continue;
            try names.append(gpa, try gpa.dupe(u8, entry.path));
        }
        order.bytes([]u8, names.items);
        for (names.items) |name| {
            const sub = try gpa.print(".git/rr-cache/{s}", .{name});
            defer gpa.free(sub);
            const bytes = try readOrMissing(gpa, io, r, sub);
            defer gpa.free(bytes);
            try listings[i].print(gpa, "{s}:\n{s}\n", .{ name, bytes });
        }
    }
    try std.testing.expectEqualStrings(listings[0].items, listings[1].items);
}

test "rerere takes down a conflict, records its resolution and replays it, as git's does" {
    try testgit.eachRefFormat(struct {
        fn inFormat(format: testgit.RefFormat) !void {
            const gpa = std.testing.allocator;
            const io = std.testing.io;
            var pair: Pair = undefined;
            try Pair.init(gpa, io, &pair, format, divergedScript);
            defer pair.deinit();
            for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| {
                try r.configure(io, &.{.{ .set = .{ .name = "rerere.enabled", .value = "true" } }});
                try r.exec(io, &.{ "tag", "before" });
            }

            // The conflict is taken down.
            try gitMayFail(io, &pair.git, &.{ "merge", "topic" });
            {
                var repo = try pair.open(io);
                defer repo.deinit(io);
                const target = try merging.resolve(gpa, io, &repo, "topic");
                var outcome = try merging.start(gpa, io, &repo, target, .{ .who = who, .grants = .none });
                defer outcome.deinit();
                try expect.equal(merging.Outcome.Result.conflicted, outcome.result);
            }
            try expectSameState(&pair, io, &merge_state, &main_logs);
            try expectSameRerere(&pair, io);

            // Resolved and committed: the resolution is recorded.
            for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| {
                try r.writeFile(io, "f", "a\nresolved by hand\nc\n");
                try r.exec(io, &.{ "add", "f" });
            }
            try pair.git.exec(io, &.{ "merge", "--continue" });
            {
                var repo = try pair.open(io);
                defer repo.deinit(io);
                _ = try merging.conclude(gpa, io, &repo, .{ .who = who, .grants = .none });
            }
            try expectSameState(&pair, io, &merge_state, &main_logs);
            try expectSameRerere(&pair, io);

            // The same merge again: the resolution is replayed into the file and,
            // with autoupdate, staged.
            for ([_]bool{ false, true }) |autoupdate| {
                for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| {
                    try r.exec(io, &.{ "reset", "-q", "--hard", "before" });
                    try r.configure(io, &.{.{ .set = .{ .name = "rerere.autoUpdate", .value = if (autoupdate) "true" else "false" } }});
                }
                try gitMayFail(io, &pair.git, &.{ "merge", "topic" });
                {
                    var repo = try pair.open(io);
                    defer repo.deinit(io);
                    const target = try merging.resolve(gpa, io, &repo, "topic");
                    var outcome = try merging.start(gpa, io, &repo, target, .{ .who = who, .grants = .none });
                    defer outcome.deinit();
                    try expect.equal(@as(usize, 1), outcome.reused.len);
                }
                try expectSameState(&pair, io, &merge_state, &main_logs);
                try expectSameRerere(&pair, io);
                for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| try r.exec(io, &.{ "merge", "--abort" });
            }
        }
    }.inFormat);
}

test "rerere drops the preimage of a file whose markers it cannot read, as git's does" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var pair: Pair = undefined;
    try Pair.init(gpa, io, &pair, .files, divergedScript);
    defer pair.deinit();
    for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| {
        try r.configure(io, &.{.{ .set = .{ .name = "rerere.enabled", .value = "true" } }});
        try gitMayFail(io, r, &.{ "merge", "topic" });
    }
    // A marker left over, then the file put right.
    for ([_][]const u8{ "top\n<<<<<<< HEAD\nmine\n", "top\nmine\n" }) |text| {
        for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| {
            try r.writeFile(io, "f", text);
            try r.exec(io, &.{ "add", "f" });
        }
        try pair.git.exec(io, &.{"rerere"});
        var repo = try pair.open(io);
        defer repo.deinit(io);
        var locked = try repo.lockIndex(io);
        defer locked.deinit(io);
        var outcome = try rerere.run(gpa, io, &repo, &locked.index, .{ .grants = .none });
        outcome.deinit();
        try expectSameRerere(&pair, io);
    }
}

test "a commit takes away what a squashed merge left and records how its conflicts were resolved, as git commit does" {
    try testgit.eachRefFormat(struct {
        fn inFormat(format: testgit.RefFormat) !void {
            const gpa = std.testing.allocator;
            const io = std.testing.io;
            var pair: Pair = undefined;
            try Pair.init(gpa, io, &pair, format, divergedScript);
            defer pair.deinit();
            for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| {
                try r.configure(io, &.{.{ .set = .{ .name = "rerere.enabled", .value = "true" } }});
                try gitMayFail(io, r, &.{ "merge", "--squash", "topic" });
                try r.writeFile(io, "f", "a\nresolved by hand\nc\n");
                try r.exec(io, &.{ "add", "f" });
            }
            try pair.git.exec(io, &.{ "commit", "-q", "-m", "squashed" });
            {
                var repo = try pair.open(io);
                defer repo.deinit(io);
                _ = try commit_mod.commit(io, &repo, .{ .author = who, .committer = who, .message = "squashed" }, .{ .grants = .none });
            }
            try expectSameState(&pair, io, &(merge_state ++ .{"SQUASH_MSG"}), &main_logs);
            try expectSameRerere(&pair, io);
        }
    }.inFormat);
}

/// Files `attributedScript` changes on both sides in the same line: one the
/// attributes give CRLF line ends, one through a filter, two with markers of
/// their own size, one executable and one only `topic` makes executable.
const attributed = [_]struct { path: []const u8, eol: []const u8 = "\n" }{
    .{ .path = "d/size.c" },
    .{ .path = "eol.txt", .eol = "\r\n" },
    .{ .path = "exec" },
    .{ .path = "made-exec" },
    .{ .path = "size.md" },
    .{ .path = "upper.up" },
};

/// Every file of `attributed` with `word` in the line both sides change.
/// Written over the file there, whose mode it keeps.
fn writeAttributed(io: Io, repo: *testgit.Repo, word: []const u8) !void {
    for (attributed) |file| {
        const text = try repo.gpa.print("a{s}{s} {s}{s}c{s}", .{ file.eol, word, file.path, file.eol, file.eol });
        defer repo.gpa.free(text);
        try repo.writeFile(io, file.path, text);
    }
}

fn attributedScript(io: Io, repo: *testgit.Repo) anyerror!void {
    const up = try testgit.fixtureCommand(repo.gpa, suite.path(.process_fixture), "upper");
    defer repo.gpa.free(up);
    const down = try testgit.fixtureCommand(repo.gpa, suite.path(.process_fixture), "lower");
    defer repo.gpa.free(down);
    try repo.configure(io, &.{
        .{ .set = .{ .name = "filter.up.clean", .value = up } },
        .{ .set = .{ .name = "filter.up.smudge", .value = down } },
    });
    try repo.writeFile(io, ".gitattributes", "*.txt text eol=crlf\n*.md conflict-marker-size=32\n*.up filter=up\n");
    try repo.writeFile(io, "d/.gitattributes", "*.c conflict-marker-size=12\n");
    try writeAttributed(io, repo, "base");
    try repo.exec(io, &.{ "add", "-A" });
    try repo.exec(io, &.{ "update-index", "--chmod=+x", "exec" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "base" });
    // The mode goes to the disk with the next checkout of the file.
    try repo.dir.deleteFile(io, "exec");
    try repo.exec(io, &.{ "checkout", "-q", "--", "exec" });
    try repo.exec(io, &.{ "checkout", "-q", "-b", "topic" });
    try writeAttributed(io, repo, "theirs");
    try repo.exec(io, &.{ "add", "-A" });
    try repo.exec(io, &.{ "update-index", "--chmod=+x", "made-exec" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "theirs" });
    try repo.exec(io, &.{ "checkout", "-q", "-f", "main" });
    try writeAttributed(io, repo, "ours");
    try repo.exec(io, &.{ "commit", "-q", "-am", "ours" });
}

test "rerere reads a path's attributes, stages a resolution as git add does and keeps the file's mode, as git's does" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var pair: Pair = undefined;
    try Pair.init(gpa, io, &pair, .files, attributedScript);
    defer pair.deinit();
    for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| {
        try r.setConfig(io, "rerere.enabled", "true");
        try r.exec(io, &.{ "tag", "before" });
    }
    const merge_topic = struct {
        fn run(p: *Pair, i: Io) !usize {
            try gitMayFail(i, &p.git, &.{ "merge", "topic" });
            var repo = try p.open(i);
            defer repo.deinit(i);
            var drivers = try repo.loadFilters(i, .{});
            defer drivers.deinit(i);
            const target = try merging.resolve(p.gpa, i, &repo, "topic");
            var outcome = try merging.start(p.gpa, i, &repo, target, .{ .who = who, .grants = .{ .programs = .{ .environ = &p.env }, .hooks = null, .filters = .{ .drivers = &drivers } } });
            defer outcome.deinit();
            try expect.equal(merging.Outcome.Result.conflicted, outcome.result);
            return outcome.reused.len;
        }
    }.run;

    // Each conflict is taken down, whatever its markers' size.
    try expect.equal(@as(usize, 0), try merge_topic(&pair, io));
    try expectSameState(&pair, io, &merge_state, &main_logs);
    try expectSameRerere(&pair, io);

    for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| {
        try writeAttributed(io, r, "resolved");
        try r.exec(io, &.{ "add", "-A" });
    }
    try pair.git.exec(io, &.{ "merge", "--continue" });
    {
        var repo = try pair.open(io);
        defer repo.deinit(io);
        _ = try merging.conclude(gpa, io, &repo, .{ .who = who, .grants = .none });
    }
    try expectSameState(&pair, io, &merge_state, &main_logs);
    try expectSameRerere(&pair, io);

    for ([_][]const u8{ "false", "true" }) |autoupdate| {
        for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| {
            try r.exec(io, &.{ "reset", "-q", "--hard", "before" });
            try r.setConfig(io, "rerere.autoUpdate", autoupdate);
        }
        try expect.equal(attributed.len, try merge_topic(&pair, io));
        // The status has each file's mode on the disk, and the index's.
        try expectSameState(&pair, io, &merge_state, &main_logs);
        try expectSameRerere(&pair, io);
        for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| try r.exec(io, &.{ "merge", "--abort" });
    }
}

test "rerere records a cherry-pick's and a rebase's resolutions and replays them, as git's does" {
    try testgit.eachRefFormat(struct {
        fn inFormat(format: testgit.RefFormat) !void {
            const gpa = std.testing.allocator;
            const io = std.testing.io;
            var pair: Pair = undefined;
            try Pair.init(gpa, io, &pair, format, divergedScript);
            defer pair.deinit();
            for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| {
                try r.configure(io, &.{.{ .set = .{ .name = "rerere.enabled", .value = "true" } }});
                try r.exec(io, &.{ "tag", "before" });
            }
            const conflicting = try oidOf(gpa, io, &pair.ours, "topic~1");

            // A cherry-pick stops; its conflict is taken down, resolved, and the
            // resolution recorded when the pick is continued.
            try gitMayFail(io, &pair.git, &.{ "cherry-pick", "topic~1" });
            {
                var repo = try pair.open(io);
                defer repo.deinit(io);
                var outcome = try sequencer.pick(gpa, io, &repo, &.{conflicting}, .{ .who = who, .grants = .none });
                defer outcome.deinit();
            }
            try expectSameState(&pair, io, &pick_state, &main_logs);
            try expectSameRerere(&pair, io);
            for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| {
                try r.writeFile(io, "f", "a\nboth, by hand\nc\n");
                try r.writeFile(io, "shared", "one\n2\n3\n4\n5\n6\nseven\n");
                try r.exec(io, &.{ "add", "-A" });
            }
            try pair.git.exec(io, &.{ "cherry-pick", "--continue" });
            {
                var repo = try pair.open(io);
                defer repo.deinit(io);
                var outcome = try sequencer.proceed(gpa, io, &repo, .{ .who = who, .grants = .none });
                defer outcome.deinit();
            }
            try expectSameState(&pair, io, &pick_state, &main_logs);
            try expectSameRerere(&pair, io);

            // Picked again, the resolution is replayed.
            for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| try r.exec(io, &.{ "reset", "-q", "--hard", "before" });
            try gitMayFail(io, &pair.git, &.{ "cherry-pick", "topic~1" });
            {
                var repo = try pair.open(io);
                defer repo.deinit(io);
                var outcome = try sequencer.pick(gpa, io, &repo, &.{conflicting}, .{ .who = who, .grants = .none });
                defer outcome.deinit();
            }
            try expectSameState(&pair, io, &pick_state, &main_logs);
            try expectSameRerere(&pair, io);
            for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| try r.exec(io, &.{ "cherry-pick", "--abort" });

            // A rebase of topic meets the same conflict, and the resolution is
            // replayed and, with autoupdate, staged.
            for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| {
                try r.configure(io, &.{.{ .set = .{ .name = "rerere.autoUpdate", .value = "true" } }});
                try r.exec(io, &.{ "checkout", "-q", "topic" });
            }
            try gitMayFail(io, &pair.git, &.{ "rebase", "main" });
            {
                var repo = try pair.open(io);
                defer repo.deinit(io);
                var outcome = try rebase.start(gpa, io, &repo, try oidOf(gpa, io, &pair.ours, "main"), .{ .who = who, .onto_name = "main", .grants = .none });
                defer outcome.deinit();
            }
            try expectSameState(&pair, io, &rebase_state, &.{ "HEAD", "refs/heads/topic" });
            try expectSameRerere(&pair, io);
            try pair.git.exec(io, &.{ "rebase", "--abort" });
            {
                var repo = try pair.open(io);
                defer repo.deinit(io);
                _ = try rebase.abort(gpa, io, &repo, .{ .who = who, .grants = .none });
            }
            try expectSameState(&pair, io, &rebase_state, &.{ "HEAD", "refs/heads/topic" });
            try expectSameRerere(&pair, io);
        }
    }.inFormat);
}

//=========================================================================
// Strategy options
//=========================================================================

/// `f` and `g` changed on both sides in a way whose conflict falls
/// differently under histogram, patience and minimal: `main` changes both
/// in one commit, `topic` each in a commit of its own.
fn algorithmScript(io: Io, repo: *testgit.Repo) anyerror!void {
    const base = "c\nc\ne\nf\nf\ne\nf\ne\nb\nf\n";
    const ours = "g\nb\nc\ne\ne\nf\nf\nf\nf\nc\n";
    const theirs = "c\ne\ne\ne\na\ne\nf\n";
    try repo.writeFile(io, "f", base);
    try repo.writeFile(io, "g", base);
    try repo.exec(io, &.{ "add", "-A" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "base" });
    try repo.exec(io, &.{ "checkout", "-q", "-b", "topic" });
    try repo.writeFile(io, "f", theirs);
    try repo.exec(io, &.{ "commit", "-q", "-am", "f" });
    try repo.writeFile(io, "g", theirs);
    try repo.exec(io, &.{ "commit", "-q", "-am", "g" });
    try repo.exec(io, &.{ "checkout", "-q", "main" });
    try repo.writeFile(io, "f", ours);
    try repo.writeFile(io, "g", ours);
    try repo.exec(io, &.{ "commit", "-q", "-am", "main" });
}

test "diff.algorithm and the strategy options choose the line diff of a merge, a cherry-pick and a rebase as git's do" {
    try testgit.eachRefFormat(struct {
        fn inFormat(format: testgit.RefFormat) !void {
            const gpa = std.testing.allocator;
            const io = std.testing.io;
            // git before 2.50 draws some of these conflicts' hunks otherwise.
            var pair: Pair = undefined;
            try Pair.init(gpa, io, &pair, format, algorithmScript);
            defer pair.deinit();

            const Variant = struct { config: ?[]const u8, words: []const []const u8 };
            const variants = [_]Variant{
                .{ .config = "patience", .words = &.{} },
                .{ .config = null, .words = &.{"diff-algorithm=minimal"} },
                // `patience` keeps the minimal that `diff.algorithm` asked for.
                .{ .config = "minimal", .words = &.{"patience"} },
                .{ .config = "patience", .words = &.{ "histogram", "find-renames=40%" } },
            };
            for (variants) |variant| {
                var args: std.ArrayList([]const u8) = .empty;
                defer args.deinit(gpa);
                for (variant.words) |word| try args.appendSlice(gpa, &.{ "-X", word });
                for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| {
                    if (variant.config) |value| {
                        try r.configure(io, &.{.{ .set = .{ .name = "diff.algorithm", .value = value } }});
                    } else try gitMayFail(io, r, &.{ "config", "--unset", "diff.algorithm" });
                }

                // A merge of topic.
                const merge_args = try std.mem.concat(gpa, []const u8, &.{ &.{"merge"}, args.items, &.{"topic"} });
                defer gpa.free(merge_args);
                try gitMayFail(io, &pair.git, merge_args);
                {
                    var repo = try pair.open(io);
                    defer repo.deinit(io);
                    const target = try merging.resolve(gpa, io, &repo, "topic");
                    var outcome = try merging.start(gpa, io, &repo, target, .{ .who = who, .strategy_options = variant.words, .grants = .none });
                    defer outcome.deinit();
                    try expect.equal(merging.Outcome.Result.conflicted, outcome.result);
                }
                try expectSameState(&pair, io, &merge_state, &main_logs);
                try pair.git.exec(io, &.{ "merge", "--abort" });
                {
                    var repo = try pair.open(io);
                    defer repo.deinit(io);
                    _ = try merging.abort(gpa, io, &repo, .{ .who = who, .grants = .none });
                }

                // A cherry-pick of both of topic's commits stops on the first.
                const pick_args = try std.mem.concat(gpa, []const u8, &.{ &.{"cherry-pick"}, args.items, &.{"main..topic"} });
                defer gpa.free(pick_args);
                try gitMayFail(io, &pair.git, pick_args);
                {
                    var repo = try pair.open(io);
                    defer repo.deinit(io);
                    const commits = [_]Oid{ try oidOf(gpa, io, &pair.ours, "topic~1"), try oidOf(gpa, io, &pair.ours, "topic") };
                    var outcome = try sequencer.pick(gpa, io, &repo, &commits, .{ .who = who, .strategy_options = variant.words, .grants = .none });
                    defer outcome.deinit();
                }
                try expectSameState(&pair, io, &pick_state, &main_logs);
                try pair.git.exec(io, &.{ "cherry-pick", "--abort" });
                {
                    var repo = try pair.open(io);
                    defer repo.deinit(io);
                    try sequencer.abort(gpa, io, &repo, .{ .who = who, .grants = .none });
                }

                // A rebase of topic stops on its first commit; each side finishes
                // the other's, whose second commit then conflicts under the
                // options read back from the other's state.
                for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| try r.exec(io, &.{ "checkout", "-q", "topic" });
                const rebase_args = try std.mem.concat(gpa, []const u8, &.{ &.{"rebase"}, args.items, &.{"main"} });
                defer gpa.free(rebase_args);
                try gitMayFail(io, &pair.git, rebase_args);
                {
                    var repo = try pair.open(io);
                    defer repo.deinit(io);
                    var outcome = try rebase.start(gpa, io, &repo, try oidOf(gpa, io, &pair.ours, "main"), .{ .who = who, .onto_name = "main", .strategy_options = variant.words, .grants = .none });
                    defer outcome.deinit();
                    try expect.equal(rebase.Stop.conflict, outcome.stopped.?);
                }
                try expectSameState(&pair, io, &rebase_state, &.{ "HEAD", "refs/heads/topic" });
                for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| {
                    try r.writeFile(io, "f", "resolved\n");
                    try r.exec(io, &.{ "add", "f" });
                }
                try gitMayFail(io, &pair.ours, &.{ "rebase", "--continue" });
                {
                    var repo = try repo_mod.Repository.open(gpa, io, pair.git.dir, .{});
                    defer repo.deinit(io);
                    var outcome = try rebase.proceed(gpa, io, &repo, .{ .who = who, .grants = .none });
                    defer outcome.deinit();
                    try expect.equal(rebase.Stop.conflict, outcome.stopped.?);
                }
                try expectSameState(&pair, io, &rebase_state, &.{ "HEAD", "refs/heads/topic" });
                for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| {
                    try r.exec(io, &.{ "rebase", "--abort" });
                    try r.exec(io, &.{ "checkout", "-q", "main" });
                }
            }
        }
    }.inFormat);
}

/// What `forget` did, in the words `git rerere forget` writes to its
/// standard error.
fn forgetWords(gpa: Allocator, forgotten: *const rerere.Forgotten) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    for (forgotten.unparsable) |p| try out.print(gpa, "error: could not parse conflict hunks in '{s}'\n", .{p});
    for (forgotten.unremembered) |p| try out.print(gpa, "error: no remembered resolution for '{s}'\n", .{p});
    for (forgotten.forgotten) |p| try out.print(gpa, "Updated preimage for '{s}'\nForgot resolution for '{s}'\n", .{ p, p });
    return out.toOwnedSlice(gpa);
}

fn joinLines(gpa: Allocator, paths: []const []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    for (paths) |p| try out.print(gpa, "{s}\n", .{p});
    return out.toOwnedSlice(gpa);
}

/// `git rerere status`, `remaining` and `diff` on git's copy, and the same
/// questions asked of this package on the other.
fn expectSameRerereReport(pair: *Pair, io: Io) !void {
    const gpa = pair.gpa;
    var repo = try pair.open(io);
    defer repo.deinit(io);
    {
        const want = try pair.git.run(io, &.{ "rerere", "status" });
        defer gpa.free(want);
        var got = try rerere.status(gpa, io, &repo);
        defer got.deinit();
        const text = try joinLines(gpa, got.paths);
        defer gpa.free(text);
        try std.testing.expectEqualStrings(want, text);
    }
    {
        const want = try pair.git.run(io, &.{ "rerere", "remaining" });
        defer gpa.free(want);
        var got = try rerere.remaining(gpa, io, &repo);
        defer got.deinit();
        const text = try joinLines(gpa, got.paths);
        defer gpa.free(text);
        try std.testing.expectEqualStrings(want, text);
    }
    {
        const want = try pair.git.run(io, &.{ "rerere", "diff" });
        defer gpa.free(want);
        const got = try rerere.diff(gpa, io, &repo);
        defer gpa.free(got);
        try std.testing.expectEqualStrings(want, got);
    }
}

test "rerere's status, remaining, diff, forget and gc answer as git's do" {
    try testgit.eachRefFormat(struct {
        fn inFormat(format: testgit.RefFormat) !void {
            const gpa = std.testing.allocator;
            const io = std.testing.io;
            try testgit.requireGit(gpa, io);
            var pair: Pair = undefined;
            try Pair.init(gpa, io, &pair, format, divergedScript);
            defer pair.deinit();
            for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| {
                try r.configure(io, &.{.{ .set = .{ .name = "rerere.enabled", .value = "true" } }});
                try r.exec(io, &.{ "tag", "before" });
                try gitMayFail(io, r, &.{ "merge", "topic" });
            }
            try expectSameRerereReport(&pair, io);
            // Half resolved in the working tree: the diff from the preimage.
            for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| {
                const text = try readOrMissing(gpa, io, r, "f");
                defer gpa.free(text);
                const edited = try std.mem.replaceOwned(u8, gpa, text, "=======\n", "=======\nand one more line\n");
                defer gpa.free(edited);
                try r.writeFile(io, "f", edited);
            }
            try expectSameRerereReport(&pair, io);

            // Resolved and staged by git on both copies, which remembers the
            // stages; committed, which records the resolution.
            for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| {
                try r.writeFile(io, "f", "a\nresolved by hand\nc\n");
                try r.exec(io, &.{ "add", "-A" });
            }
            try expectSameRerereReport(&pair, io);
            for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| try r.exec(io, &.{ "commit", "-q", "--no-edit" });
            try expectSameRerere(&pair, io);

            const now_s: i64 = @intCast(@divFloor(std.Io.Clock.real.now(io).nanoseconds, std.time.ns_per_s));
            // Nothing is old enough for the default ages.
            try pair.git.exec(io, &.{ "rerere", "gc" });
            {
                var repo = try pair.open(io);
                defer repo.deinit(io);
                try rerere.gc(gpa, io, &repo, @import("../text.zig").date.timestamp(now_s));
            }
            try expectSameRerere(&pair, io);

            // Forgotten: the conflict comes back from what the index remembers,
            // the resolution goes, and the preimage is written again. Forgotten a
            // second time, there is nothing left to forget.
            for (0..2) |_| {
                var git = try pair.git.capture(io, &.{ "rerere", "forget", "f" });
                defer git.deinit(gpa);
                try git.expectEnd(&.{0});
                var repo = try pair.open(io);
                defer repo.deinit(io);
                var forgotten = try rerere.forget(gpa, io, &repo, &.{"f"});
                defer forgotten.deinit();
                const words = try forgetWords(gpa, &forgotten);
                defer gpa.free(words);
                try std.testing.expectEqualStrings(git.stderr, words);
                try expectSameRerere(&pair, io);
                try expectSameRerereReport(&pair, io);
            }

            // Run again, rerere records the resolution the working tree holds.
            try pair.git.exec(io, &.{"rerere"});
            {
                var repo = try pair.open(io);
                defer repo.deinit(io);
                var index = try repo.openIndex(io);
                defer index.deinit();
                var outcome = try rerere.run(gpa, io, &repo, &index, .{ .grants = .none });
                defer outcome.deinit();
                try expect.equal(@as(usize, 1), outcome.recorded_resolution.len);
            }
            try expectSameRerere(&pair, io);

            // A resolution a day in the future is already too old; a conflict
            // never resolved is kept for ever.
            for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| {
                try r.configure(io, &.{.{ .set = .{ .name = "gc.rerereResolved", .value = "-1" } }});
                try r.configure(io, &.{.{ .set = .{ .name = "gc.rerereUnresolved", .value = "never" } }});
            }
            try pair.git.exec(io, &.{ "rerere", "gc" });
            {
                var repo = try pair.open(io);
                defer repo.deinit(io);
                try rerere.gc(gpa, io, &repo, @import("../text.zig").date.timestamp(now_s));
            }
            try expectSameRerere(&pair, io);

            // The conflict met again is taken down again; kept while unresolved
            // conflicts are kept, pruned once they are not.
            for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| {
                try r.exec(io, &.{ "reset", "-q", "--hard", "before" });
                try gitMayFail(io, r, &.{ "merge", "topic" });
            }
            for ([_][]const u8{ "never", "-1" }) |age| {
                for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| try r.configure(io, &.{.{ .set = .{ .name = "gc.rerereUnresolved", .value = age } }});
                try pair.git.exec(io, &.{ "rerere", "gc" });
                {
                    var repo = try pair.open(io);
                    defer repo.deinit(io);
                    try rerere.gc(gpa, io, &repo, @import("../text.zig").date.timestamp(now_s));
                }
                try expectSameRerere(&pair, io);
            }
        }
    }.inFormat);
}

test "rerere refuses a forged MERGE_RR and variant, and a replay keeps its resolution from gc, as git's does" {
    try testgit.eachRefFormat(struct {
        fn inFormat(format: testgit.RefFormat) !void {
            const gpa = std.testing.allocator;
            const io = std.testing.io;
            var pair: Pair = undefined;
            try Pair.init(gpa, io, &pair, format, divergedScript);
            defer pair.deinit();
            for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| {
                try r.configure(io, &.{.{ .set = .{ .name = "rerere.enabled", .value = "true" } }});
                try r.exec(io, &.{ "tag", "before" });
                try gitMayFail(io, r, &.{ "merge", "topic" });
            }
            const merge_rr = try pair.ours.readFile(io, ".git/MERGE_RR");
            defer gpa.free(merge_rr);
            const id = merge_rr[0..40];

            // A variant with a sign, or past what rerere keeps, is not one of its
            // files: the reports are the ones git gives without it. git's own scan
            // takes the first for an index and the second, cut to an int, for a
            // list it then walks a billion entries of, so only relic is given them.
            for ([_][]const u8{ "preimage.-1", "postimage.-1", "postimage.99999999999", "preimage.70000" }) |name| {
                const forged_variant = try gpa.print(".git/rr-cache/{s}/{s}", .{ id, name });
                defer gpa.free(forged_variant);
                try pair.ours.writeFile(io, forged_variant, "x\n");
                try expectSameRerereReport(&pair, io);
                try pair.ours.dir.deleteFile(io, forged_variant);
            }

            // A conflict name that climbs out of rr-cache is a corrupt MERGE_RR,
            // and nothing it names is removed.
            const victim = "victim/" ++ @as([27]u8, @splat('a')) ++ "/preimage";
            const forged = "../../victim/" ++ @as([27]u8, @splat('a')) ++ "\tf\x00";
            for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| {
                try r.writeFile(io, victim, "kept\n");
                try r.writeFile(io, ".git/MERGE_RR", forged);
            }
            pair.git.report_failures = false;
            try expect.failure(error.GitFailed, pair.git.exec(io, &.{ "rerere", "clear" }));
            pair.git.report_failures = true;
            {
                var repo = try pair.open(io);
                defer repo.deinit(io);
                try expect.failure(error.MalformedMergeRr, rerere.clear(gpa, io, &repo));
            }
            for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| {
                const kept = try r.readFile(io, victim);
                defer gpa.free(kept);
                try std.testing.expectEqualStrings("kept\n", kept);
                try r.dir.deleteTree(io, "victim");
                try r.writeFile(io, ".git/MERGE_RR", merge_rr);
            }

            // Resolved and committed, the resolution is recorded; recorded long
            // ago, a replay marks it used and gc keeps it.
            const postimage = try gpa.print(".git/rr-cache/{s}/postimage", .{id});
            defer gpa.free(postimage);
            const long_ago: Io.File.SetTimestampsOptions = .{
                .access_timestamp = .{ .new = .{ .nanoseconds = 1_000_000_000 * std.time.ns_per_s } },
                .modify_timestamp = .{ .new = .{ .nanoseconds = 1_000_000_000 * std.time.ns_per_s } },
            };
            for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| {
                try r.writeFile(io, "f", "a\nresolved by hand\nc\n");
                try r.exec(io, &.{ "add", "-A" });
                try r.exec(io, &.{ "commit", "-q", "--no-edit" });
                try fs.setTimestamps(io, r.dir, postimage, long_ago);
                try r.exec(io, &.{ "reset", "-q", "--hard", "before" });
            }
            try gitMayFail(io, &pair.git, &.{ "merge", "topic" });
            {
                var repo = try pair.open(io);
                defer repo.deinit(io);
                const target = try merging.resolve(gpa, io, &repo, "topic");
                var outcome = try merging.start(gpa, io, &repo, target, .{ .who = who, .grants = .none });
                defer outcome.deinit();
                try expect.equal(@as(usize, 1), outcome.reused.len);
            }
            // Put back by force: what is compared is rr-cache, not the merge.
            for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| try r.exec(io, &.{ "reset", "-q", "--hard", "before" });
            try pair.git.exec(io, &.{ "rerere", "gc" });
            {
                var repo = try pair.open(io);
                defer repo.deinit(io);
                const now_s: i64 = @intCast(@divFloor(std.Io.Clock.real.now(io).nanoseconds, std.time.ns_per_s));
                try rerere.gc(gpa, io, &repo, @import("../text.zig").date.timestamp(now_s));
            }
            try expectSameRerere(&pair, io);
            const kept = try pair.ours.readFile(io, postimage);
            defer gpa.free(kept);
        }
    }.inFormat);
}

test "an aborted, skipped or quit pick, merge or rebase leaves rerere's records as git's does" {
    try testgit.eachRefFormat(struct {
        fn inFormat(format: testgit.RefFormat) !void {
            const gpa = std.testing.allocator;
            const io = std.testing.io;
            try testgit.requireGit(gpa, io);
            var pair: Pair = undefined;
            try Pair.init(gpa, io, &pair, format, divergedScript);
            defer pair.deinit();
            for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| {
                try r.configure(io, &.{.{ .set = .{ .name = "rerere.enabled", .value = "true" } }});
                try r.exec(io, &.{ "tag", "before" });
            }
            const commits = [_]Oid{ try oidOf(gpa, io, &pair.ours, "topic~1"), try oidOf(gpa, io, &pair.ours, "topic") };

            for ([_][]const u8{ "--abort", "--skip", "--quit" }) |op| {
                try gitMayFail(io, &pair.git, &.{ "cherry-pick", "topic~1", "topic" });
                {
                    var repo = try pair.open(io);
                    defer repo.deinit(io);
                    var outcome = try sequencer.pick(gpa, io, &repo, &commits, .{ .who = who, .grants = .none });
                    defer outcome.deinit();
                }
                try expectSameRerere(&pair, io);
                try gitMayFail(io, &pair.git, &.{ "cherry-pick", op });
                {
                    var repo = try pair.open(io);
                    defer repo.deinit(io);
                    if (std.mem.eql(u8, op, "--abort")) {
                        try sequencer.abort(gpa, io, &repo, .{ .who = who, .grants = .none });
                    } else if (std.mem.eql(u8, op, "--skip")) {
                        var outcome = try sequencer.skip(gpa, io, &repo, .{ .who = who, .grants = .none });
                        outcome.deinit();
                    } else try sequencer.quit(io, &repo, who, null);
                }
                try expectSameRerere(&pair, io);
                for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| {
                    try r.exec(io, &.{ "reset", "-q", "--hard", "before" });
                    try gitMayFail(io, r, &.{ "cherry-pick", "--quit" });
                }
            }

            try gitMayFail(io, &pair.git, &.{ "merge", "topic" });
            {
                var repo = try pair.open(io);
                defer repo.deinit(io);
                const target = try merging.resolve(gpa, io, &repo, "topic");
                var outcome = try merging.start(gpa, io, &repo, target, .{ .who = who, .grants = .none });
                defer outcome.deinit();
            }
            try pair.git.exec(io, &.{ "merge", "--abort" });
            {
                var repo = try pair.open(io);
                defer repo.deinit(io);
                _ = try merging.abort(gpa, io, &repo, .{ .who = who, .grants = .none });
            }
            try expectSameRerere(&pair, io);

            for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| try r.exec(io, &.{ "checkout", "-q", "topic" });
            try gitMayFail(io, &pair.git, &.{ "rebase", "main" });
            {
                var repo = try pair.open(io);
                defer repo.deinit(io);
                var outcome = try rebase.start(gpa, io, &repo, try oidOf(gpa, io, &pair.ours, "main"), .{ .who = who, .onto_name = "main", .grants = .none });
                defer outcome.deinit();
            }
            try expectSameRerere(&pair, io);
            try pair.git.exec(io, &.{ "rebase", "--quit" });
            {
                var repo = try pair.open(io);
                defer repo.deinit(io);
                _ = try rebase.quit(gpa, io, &repo, .{ .who = who, .grants = .none });
            }
            try expectSameRerere(&pair, io);
        }
    }.inFormat);
}

test "adding a resolved file replaces its conflict and remembers the stages, as git add does" {
    try testgit.eachRefFormat(struct {
        fn inFormat(format: testgit.RefFormat) !void {
            const gpa = std.testing.allocator;
            const io = std.testing.io;
            try testgit.requireGit(gpa, io);
            var pair: Pair = undefined;
            try Pair.init(gpa, io, &pair, format, divergedScript);
            defer pair.deinit();
            for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| try r.exec(io, &.{ "tag", "before" });
            // Resolved by editing the file, and by deleting it.
            for ([_]bool{ false, true }) |delete| {
                for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| {
                    try r.exec(io, &.{ "reset", "-q", "--hard", "before" });
                    try gitMayFail(io, r, &.{ "merge", "topic" });
                    if (delete) {
                        try r.dir.deleteFile(io, "f");
                    } else try r.writeFile(io, "f", "a\nresolved by hand\nc\n");
                }
                try pair.git.exec(io, &.{ "add", "-A" });
                {
                    var repo = try pair.open(io);
                    defer repo.deinit(io);
                    var index = try repo.openIndex(io);
                    defer index.deinit();
                    var state = try repo.loadWorktree(io, .{ .filters = .none });
                    defer state.deinit(io);
                    const rules = state.rules();
                    _ = try worktree.addAll(gpa, io, repo.workDirectory().?, .{ .index = &index, .db = repo.objectDatabase() }, .{ .rules = rules, .programs = null });
                    try index.write(io, repo.gitDirectory(), "index", .{ .lock = repo.indexLock() });
                }
                try expectSameState(&pair, io, &merge_state, &main_logs);
            }
        }
    }.inFormat);
}

//=========================================================================
// Renormalizing, and files written through their attributes
//=========================================================================

/// `file.txt` and `gone.txt` committed with CRLF endings and no attributes;
/// `topic` edits the one, deletes the other and edits `id.txt`; `main`
/// sets `text=auto` and stores both again normalized, and asks for `ident`
/// on `id.txt`.
fn renormalizeScript(io: Io, repo: *testgit.Repo) anyerror!void {
    try repo.writeFile(io, "file.txt", "a\r\nb\r\nc\r\n");
    try repo.writeFile(io, "gone.txt", "x\r\ny\r\n");
    try repo.writeFile(io, "id.txt", "$Id$\nold\n");
    try repo.exec(io, &.{ "add", "-A" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "base" });
    try repo.exec(io, &.{ "checkout", "-q", "-b", "topic" });
    try repo.writeFile(io, "file.txt", "a\r\nB\r\nc\r\n");
    try repo.exec(io, &.{ "rm", "-q", "gone.txt" });
    try repo.writeFile(io, "id.txt", "$Id$\nnew\n");
    try repo.exec(io, &.{ "commit", "-q", "-am", "topic" });
    try repo.exec(io, &.{ "checkout", "-q", "main" });
    try repo.writeFile(io, ".gitattributes", "* text=auto\nid.txt ident\n");
    try repo.exec(io, &.{ "add", "--renormalize", "." });
    try repo.exec(io, &.{ "add", ".gitattributes" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "normalize" });
}

test "a merge renormalizes when asked and writes its files through their attributes, as git's does" {
    try testgit.eachRefFormat(struct {
        fn inFormat(format: testgit.RefFormat) !void {
            const gpa = std.testing.allocator;
            const io = std.testing.io;
            var pair: Pair = undefined;
            try Pair.init(gpa, io, &pair, format, renormalizeScript);
            defer pair.deinit();

            for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| try r.exec(io, &.{ "tag", "before" });
            const Variant = struct { config: ?[]const u8, words: []const []const u8, clean: bool };
            for ([_]Variant{
                .{ .config = null, .words = &.{}, .clean = false },
                .{ .config = null, .words = &.{"renormalize"}, .clean = true },
                .{ .config = "true", .words = &.{}, .clean = true },
                .{ .config = "true", .words = &.{"no-renormalize"}, .clean = false },
            }) |variant| {
                for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| {
                    if (variant.config) |value| {
                        try r.configure(io, &.{.{ .set = .{ .name = "merge.renormalize", .value = value } }});
                    } else try gitMayFail(io, r, &.{ "config", "--unset", "merge.renormalize" });
                }
                var args: std.ArrayList([]const u8) = .empty;
                defer args.deinit(gpa);
                try args.append(gpa, "merge");
                for (variant.words) |word| try args.appendSlice(gpa, &.{ "-X", word });
                try args.append(gpa, "topic");
                try gitMayFail(io, &pair.git, args.items);
                {
                    var repo = try pair.open(io);
                    defer repo.deinit(io);
                    const target = try merging.resolve(gpa, io, &repo, "topic");
                    var outcome = try merging.start(gpa, io, &repo, target, .{ .who = who, .strategy_options = variant.words, .grants = .none });
                    defer outcome.deinit();
                    try expect.equal(variant.clean, outcome.result != .conflicted);
                }
                try expectSameState(&pair, io, &merge_state, &main_logs);
                // The id file went out with its $Id$ expanded, on both sides.
                const id = try readOrMissing(gpa, io, &pair.ours, "id.txt");
                defer gpa.free(id);
                try std.testing.expect(std.mem.startsWith(u8, id, "$Id: "));
                for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| {
                    try gitMayFail(io, r, &.{ "merge", "--abort" });
                    try r.exec(io, &.{ "reset", "-q", "--hard", "before" });
                }
            }
        }
    }.inFormat);
}

/// `f.txt` with spaces at the end of a line, `topic` changing the line after
/// it; `main` stores it through a filter that has only a `clean`, which
/// takes them off, and gives it CRLF endings on the disk.
fn cleanOnlyScript(io: Io, repo: *testgit.Repo) anyerror!void {
    try repo.writeFile(io, "f.txt", "a  \nb\nc\n");
    try repo.exec(io, &.{ "add", "-A" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "base" });
    try repo.exec(io, &.{ "checkout", "-q", "-b", "topic" });
    try repo.writeFile(io, "f.txt", "a  \nB\nc\n");
    try repo.exec(io, &.{ "commit", "-q", "-am", "topic" });
    try repo.exec(io, &.{ "checkout", "-q", "main" });
    const trim = try testgit.fixtureCommand(repo.gpa, suite.path(.process_fixture), "trim");
    defer repo.gpa.free(trim);
    try repo.setConfig(io, "filter.trim.clean", trim);
    try repo.setConfig(io, "merge.renormalize", "true");
    try repo.writeFile(io, ".gitattributes", "*.txt text eol=crlf filter=trim\n");
    try repo.exec(io, &.{ "add", "--renormalize", "." });
    try repo.exec(io, &.{ "add", ".gitattributes" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "filtered" });
}

test "a renormalizing merge gives a filter with no smudge the blob's own line endings, as git's does" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var pair: Pair = undefined;
    try Pair.init(gpa, io, &pair, .files, cleanOnlyScript);
    defer pair.deinit();
    try pair.git.exec(io, &.{ "merge", "-q", "--no-edit", "topic" });
    {
        var repo = try pair.open(io);
        defer repo.deinit(io);
        var drivers = try repo.loadFilters(io, .{});
        defer drivers.deinit(io);
        const target = try merging.resolve(gpa, io, &repo, "topic");
        var outcome = try merging.start(gpa, io, &repo, target, .{ .who = who, .grants = .{ .programs = .{ .environ = &pair.env }, .hooks = null, .filters = .{ .drivers = &drivers } } });
        defer outcome.deinit();
        try std.testing.expect(outcome.result != .conflicted);
    }
    try expectSameState(&pair, io, &merge_state, &main_logs);
}

/// `main` and `topic` each adding a line at the end of `x.lock`, `topic`
/// with a `.gitattributes` that would keep both, and `plain` with none.
fn unionScript(io: Io, repo: *testgit.Repo) anyerror!void {
    try repo.writeFile(io, "x.lock", "1\n2\n3\n");
    try repo.exec(io, &.{ "add", "-A" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "base" });
    try repo.exec(io, &.{ "branch", "plain" });
    try repo.exec(io, &.{ "checkout", "-q", "-b", "topic" });
    try repo.writeFile(io, "x.lock", "1\n2\n3\ntopic\n");
    try repo.writeFile(io, ".gitattributes", "*.lock merge=union\n");
    try repo.exec(io, &.{ "add", "-A" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "topic" });
    try repo.exec(io, &.{ "checkout", "-q", "main" });
    try repo.writeFile(io, "x.lock", "1\n2\n3\nmain\n");
    try repo.exec(io, &.{ "commit", "-q", "-am", "main" });
}

test "a merge takes attr.tree's attributes in place of the working tree's and its own, as git's does" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const Case = struct { working: bool, tree: bool };
    for ([_]Case{
        .{ .working = true, .tree = false },
        .{ .working = true, .tree = true },
        .{ .working = false, .tree = false },
        .{ .working = false, .tree = true },
    }) |case| {
        var pair: Pair = undefined;
        try Pair.init(gpa, io, &pair, .files, unionScript);
        defer pair.deinit();
        for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| {
            if (case.tree) try r.setConfig(io, "attr.tree", "plain");
            // A file of the working tree's own, or, in a merge that
            // renormalizes, the one the merge brings.
            if (case.working) {
                try r.dir.createDirPath(io, ".git/info");
                try r.writeFile(io, ".git/info/exclude", ".gitattributes\n");
                try r.exec(io, &.{ "checkout", "-q", "-b", "without", "topic" });
                try r.exec(io, &.{ "rm", "-q", ".gitattributes" });
                try r.exec(io, &.{ "commit", "-q", "-m", "without" });
                try r.exec(io, &.{ "checkout", "-q", "main" });
                try r.writeFile(io, ".gitattributes", "*.lock merge=union\n");
            } else try r.setConfig(io, "merge.renormalize", "true");
        }
        const other = if (case.working) "without" else "topic";
        try gitMayFail(io, &pair.git, &.{ "merge", other });
        {
            var repo = try pair.open(io);
            defer repo.deinit(io);
            const target = try merging.resolve(gpa, io, &repo, other);
            var outcome = try merging.start(gpa, io, &repo, target, .{ .who = who, .grants = .none });
            defer outcome.deinit();
            try expect.equal(case.tree, outcome.result == .conflicted);
        }
        try expectSameState(&pair, io, &merge_state, &main_logs);
    }
}

//=========================================================================
// Hooks
//=========================================================================

const recorded_hooks = [_][]const u8{
    "pre-merge-commit", "prepare-commit-msg", "commit-msg",   "pre-commit",
    "post-commit",      "post-merge",         "post-rewrite", "post-checkout",
    "pre-rebase",
};

/// Put the recorder in place for every hook a history command may run, in
/// both copies, and start both logs empty.
pub fn installRecorders(pair: *Pair, io: Io) !void {
    for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| {
        for (recorded_hooks) |name| {
            const path = try pair.gpa.print(".git/hooks/{s}", .{name});
            defer pair.gpa.free(path);
            try testgit.fixtureHook(pair.gpa, io, r.dir, path, "history_record", "");
        }
        // Every ref a command moves, in its place among the other hooks.
        try testgit.fixtureHook(pair.gpa, io, r.dir, ".git/hooks/reference-transaction", "log_run", ".git/hook.log\n");
        try r.writeFile(io, ".git/hook.log", "");
    }
}

/// The two hook logs are the same; both are emptied for what comes next.
pub fn expectSameHooks(pair: *Pair, io: Io) !void {
    const a = try readOrMissing(pair.gpa, io, &pair.git, ".git/hook.log");
    defer pair.gpa.free(a);
    const b = try readOrMissing(pair.gpa, io, &pair.ours, ".git/hook.log");
    defer pair.gpa.free(b);
    std.testing.expectEqualStrings(a, b) catch |err| {
        std.debug.print("hook logs differ\n", .{});
        return err;
    };
    for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| try r.writeFile(io, ".git/hook.log", "");
}

/// git's side of a command, with the hooks on: the harness turns them off.
pub fn gitWithHooks(pair: *Pair, io: Io, args: []const []const u8) !void {
    const full = try std.mem.concat(pair.gpa, []const u8, &.{ &.{ "-c", "core.hooksPath=.git/hooks" }, args });
    defer pair.gpa.free(full);
    try gitMayFail(io, &pair.git, full);
}

test "a merge runs git merge's hooks, and a stopped one git commit's, as git's do" {
    try testgit.eachRefFormat(struct {
        fn inFormat(format: testgit.RefFormat) !void {
            const gpa = std.testing.allocator;
            const io = std.testing.io;
            var pair: Pair = undefined;
            try Pair.init(gpa, io, &pair, format, cleanScript);
            defer pair.deinit();
            try installRecorders(&pair, io);
            for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| try r.exec(io, &.{ "tag", "before" });

            // A merge that commits, with and without --no-verify.
            for ([_]bool{ true, false }) |verify| {
                try gitWithHooks(&pair, io, if (verify) &.{ "merge", "--no-edit", "clean" } else &.{ "merge", "--no-edit", "--no-verify", "clean" });
                {
                    var repo = try pair.open(io);
                    defer repo.deinit(io);
                    var runner = try repo.hookRunner(io, .{ .environ = &pair.env }, .{ .output = .ignore });
                    defer runner.deinit();
                    const target = try merging.resolve(gpa, io, &repo, "clean");
                    var outcome = try merging.start(gpa, io, &repo, target, .{ .who = who, .grants = .{ .programs = null, .hooks = &runner, .filters = .none }, .verify = verify });
                    defer outcome.deinit();
                    try expect.equal(merging.Outcome.Result.merged, outcome.result);
                }
                try expectSameHooks(&pair, io);
                try expectSameState(&pair, io, &merge_state, &main_logs);
                for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| try r.exec(io, &.{ "reset", "-q", "--hard", "before" });
            }

            // A fast-forward runs post-merge alone.
            for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| {
                try r.exec(io, &.{ "checkout", "-q", "-b", "behind", "main~1" });
                try r.writeFile(io, ".git/hook.log", "");
            }
            try gitWithHooks(&pair, io, &.{ "merge", "main" });
            {
                var repo = try pair.open(io);
                defer repo.deinit(io);
                var runner = try repo.hookRunner(io, .{ .environ = &pair.env }, .{ .output = .ignore });
                defer runner.deinit();
                const target = try merging.resolve(gpa, io, &repo, "main");
                var outcome = try merging.start(gpa, io, &repo, target, .{ .who = who, .grants = .{ .programs = null, .hooks = &runner, .filters = .none } });
                defer outcome.deinit();
                try expect.equal(merging.Outcome.Result.fast_forward, outcome.result);
            }
            try expectSameHooks(&pair, io);
            try expectSameState(&pair, io, &merge_state, &.{ "HEAD", "refs/heads/behind" });
            for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| {
                try r.exec(io, &.{ "checkout", "-q", "main" });
                try r.writeFile(io, ".git/hook.log", "");
            }

            // A merge that stops runs nothing; the git commit that concludes it
            // runs its own four.
            try gitWithHooks(&pair, io, &.{ "merge", "topic" });
            {
                var repo = try pair.open(io);
                defer repo.deinit(io);
                var runner = try repo.hookRunner(io, .{ .environ = &pair.env }, .{ .output = .ignore });
                defer runner.deinit();
                const target = try merging.resolve(gpa, io, &repo, "topic");
                var outcome = try merging.start(gpa, io, &repo, target, .{ .who = who, .grants = .{ .programs = null, .hooks = &runner, .filters = .none } });
                defer outcome.deinit();
                try expect.equal(merging.Outcome.Result.conflicted, outcome.result);
            }
            try expectSameHooks(&pair, io);
            for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| {
                try r.writeFile(io, "f", "a\nresolved\nc\n");
                try r.exec(io, &.{ "add", "f" });
            }
            try gitWithHooks(&pair, io, &.{ "commit", "-q", "--no-edit" });
            {
                var repo = try pair.open(io);
                defer repo.deinit(io);
                var runner = try repo.hookRunner(io, .{ .environ = &pair.env }, .{ .output = .ignore });
                defer runner.deinit();
                _ = try merging.conclude(gpa, io, &repo, .{ .who = who, .grants = .{ .programs = null, .hooks = &runner, .filters = .none }, .cleanup = .whitespace });
            }
            try expectSameHooks(&pair, io);
            try expectSameState(&pair, io, &(merge_state ++ .{"COMMIT_EDITMSG"}), &main_logs);
        }
    }.inFormat);
}

test "a cherry-pick and a revert run the sequencer's hooks, and a continued stop git commit's, as git's do" {
    try testgit.eachRefFormat(struct {
        fn inFormat(format: testgit.RefFormat) !void {
            const gpa = std.testing.allocator;
            const io = std.testing.io;
            var pair: Pair = undefined;
            try Pair.init(gpa, io, &pair, format, divergedScript);
            defer pair.deinit();
            try installRecorders(&pair, io);

            const Step = struct { git: []const []const u8, action: sequencer.Action, rev: []const u8 };
            for ([_]Step{
                .{ .git = &.{ "cherry-pick", "topic~2" }, .action = .pick, .rev = "topic~2" },
                .{ .git = &.{ "revert", "--no-edit", "HEAD" }, .action = .revert, .rev = "HEAD" },
                .{ .git = &.{ "cherry-pick", "topic~1" }, .action = .pick, .rev = "topic~1" },
            }) |step| {
                const oid = try oidOf(gpa, io, &pair.ours, step.rev);
                try gitWithHooks(&pair, io, step.git);
                {
                    var repo = try pair.open(io);
                    defer repo.deinit(io);
                    var runner = try repo.hookRunner(io, .{ .environ = &pair.env }, .{ .output = .ignore });
                    defer runner.deinit();
                    const options: sequencer.Options = .{ .who = who, .grants = .{ .programs = null, .hooks = &runner, .filters = .none } };
                    var outcome = switch (step.action) {
                        .pick => try sequencer.pick(gpa, io, &repo, &.{oid}, options),
                        .revert => try sequencer.revert(gpa, io, &repo, &.{oid}, options),
                    };
                    defer outcome.deinit();
                }
                try expectSameHooks(&pair, io);
                try expectSameState(&pair, io, &(pick_state ++ .{"COMMIT_EDITMSG"}), &main_logs);
            }

            // The last one stopped: resolved, and continued.
            for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| {
                try r.writeFile(io, "f", "a\nboth\nc\n");
                try r.writeFile(io, "shared", "one\n2\n3\n4\n5\n6\nseven\n");
                try r.exec(io, &.{ "add", "-A" });
            }
            try gitWithHooks(&pair, io, &.{ "cherry-pick", "--continue" });
            {
                var repo = try pair.open(io);
                defer repo.deinit(io);
                var runner = try repo.hookRunner(io, .{ .environ = &pair.env }, .{ .output = .ignore });
                defer runner.deinit();
                var outcome = try sequencer.proceed(gpa, io, &repo, .{ .who = who, .grants = .{ .programs = null, .hooks = &runner, .filters = .none } });
                defer outcome.deinit();
            }
            try expectSameHooks(&pair, io);
            try expectSameState(&pair, io, &(pick_state ++ .{"COMMIT_EDITMSG"}), &main_logs);
        }
    }.inFormat);
}

test "a rebase runs git rebase's hooks, stopped, continued and finished, as git's does" {
    try testgit.eachRefFormat(struct {
        fn inFormat(format: testgit.RefFormat) !void {
            const gpa = std.testing.allocator;
            const io = std.testing.io;
            var pair: Pair = undefined;
            try Pair.init(gpa, io, &pair, format, divergedScript);
            defer pair.deinit();
            for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| {
                try r.exec(io, &.{ "checkout", "-q", "topic" });
                try r.exec(io, &.{ "tag", "before" });
            }
            try installRecorders(&pair, io);

            try gitWithHooks(&pair, io, &.{ "rebase", "main" });
            {
                var repo = try pair.open(io);
                defer repo.deinit(io);
                var runner = try repo.hookRunner(io, .{ .environ = &pair.env }, .{ .output = .ignore });
                defer runner.deinit();
                var outcome = try rebase.start(gpa, io, &repo, try oidOf(gpa, io, &pair.ours, "main"), .{ .who = who, .onto_name = "main", .upstream_name = "main", .grants = .{ .programs = null, .hooks = &runner, .filters = .none } });
                defer outcome.deinit();
                try expect.equal(rebase.Stop.conflict, outcome.stopped.?);
            }
            try expectSameHooks(&pair, io);
            try expectSameState(&pair, io, &rebase_state, &.{ "HEAD", "refs/heads/topic" });

            for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| {
                try r.writeFile(io, "f", "a\nresolved\nc\n");
                try r.exec(io, &.{ "add", "f" });
            }
            try gitWithHooks(&pair, io, &.{ "rebase", "--continue" });
            {
                var repo = try pair.open(io);
                defer repo.deinit(io);
                var runner = try repo.hookRunner(io, .{ .environ = &pair.env }, .{ .output = .ignore });
                defer runner.deinit();
                var outcome = try rebase.proceed(gpa, io, &repo, .{ .who = who, .grants = .{ .programs = null, .hooks = &runner, .filters = .none } });
                defer outcome.deinit();
                try expect.equal(rebase.Outcome.Result.done, outcome.result);
            }
            try expectSameHooks(&pair, io);
            try expectSameState(&pair, io, &rebase_state, &.{ "HEAD", "refs/heads/topic" });

            // With --no-verify pre-rebase is passed over; up to date, nothing runs.
            for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| try r.exec(io, &.{ "reset", "-q", "--hard", "before" });
            for ([_][]const u8{ "main~1", "main" }) |upstream| {
                for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| try r.writeFile(io, ".git/hook.log", "");
                try gitWithHooks(&pair, io, &.{ "rebase", "--no-verify", upstream });
                {
                    var repo = try pair.open(io);
                    defer repo.deinit(io);
                    var runner = try repo.hookRunner(io, .{ .environ = &pair.env }, .{ .output = .ignore });
                    defer runner.deinit();
                    var outcome = try rebase.start(gpa, io, &repo, try oidOf(gpa, io, &pair.ours, upstream), .{ .who = who, .onto_name = upstream, .upstream_name = upstream, .grants = .{ .programs = null, .hooks = &runner, .filters = .none }, .verify = false });
                    defer outcome.deinit();
                }
                try expectSameHooks(&pair, io);
                try expectSameState(&pair, io, &rebase_state, &.{ "HEAD", "refs/heads/topic" });
                for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| try gitMayFail(io, r, &.{ "rebase", "--abort" });
            }
        }
    }.inFormat);
}

/// `topic` carries a commit, a `fixup!` of it and one more, off `main`.
fn fixupScript(io: Io, repo: *testgit.Repo) anyerror!void {
    try repo.writeFile(io, "f", "a\n");
    try repo.exec(io, &.{ "add", "-A" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "base" });
    try repo.exec(io, &.{ "checkout", "-q", "-b", "topic" });
    try repo.writeFile(io, "f", "b\n");
    try repo.exec(io, &.{ "commit", "-q", "-am", "one" });
    try repo.writeFile(io, "f", "c\n");
    try repo.exec(io, &.{ "commit", "-q", "-am", "fixup! one" });
    try repo.writeFile(io, "g", "d\n");
    try repo.exec(io, &.{ "add", "g" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "two" });
    try repo.exec(io, &.{ "checkout", "-q", "main" });
    try repo.writeFile(io, "h", "e\n");
    try repo.exec(io, &.{ "add", "h" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "main moves" });
    try repo.exec(io, &.{ "checkout", "-q", "topic" });
}

test "a rebase's fixup runs the hooks of the amend it makes, as git's does" {
    try testgit.eachRefFormat(struct {
        fn inFormat(format: testgit.RefFormat) !void {
            const gpa = std.testing.allocator;
            const io = std.testing.io;
            var pair: Pair = undefined;
            try Pair.init(gpa, io, &pair, format, fixupScript);
            defer pair.deinit();
            try installRecorders(&pair, io);

            try useFixtureEditor(&pair, "GIT_SEQUENCE_EDITOR", "silent");
            try gitWithHooks(&pair, io, &.{ "rebase", "-i", "--autosquash", "main" });
            _ = pair.env.swapRemove("GIT_SEQUENCE_EDITOR");
            {
                var repo = try pair.open(io);
                defer repo.deinit(io);
                var runner = try repo.hookRunner(io, .{ .environ = &pair.env }, .{ .output = .ignore });
                defer runner.deinit();
                var outcome = try rebase.start(gpa, io, &repo, try oidOf(gpa, io, &pair.ours, "main"), .{
                    .who = who,
                    .onto_name = "main",
                    .upstream_name = "main",
                    .interactive = true,
                    .autosquash = true,
                    .grants = .{ .programs = null, .hooks = &runner, .filters = .none },
                });
                defer outcome.deinit();
                try expect.equal(rebase.Outcome.Result.done, outcome.result);
            }
            try expectSameHooks(&pair, io);
            try expectSameState(&pair, io, &rebase_state, &.{ "HEAD", "refs/heads/topic" });
        }
    }.inFormat);
}

test "what pre-commit stages is in the commit a rebase's reword makes, as it is in git's" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    // Picked onto a new base, and where it was already.
    for ([_][]const u8{ "main", "topic~1" }) |onto| {
        errdefer std.debug.print("onto {s}\n", .{onto});
        var pair: Pair = undefined;
        try Pair.init(gpa, io, &pair, .files, fixupScript);
        defer pair.deinit();
        for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| try testgit.fixtureHook(gpa, io, r.dir, ".git/hooks/pre-commit", "commit_record", "stage");
        const upstream = try oidOf(gpa, io, &pair.ours, "topic~1");
        const two = try oidOf(gpa, io, &pair.ours, "topic");
        var hex: [hash.max_hex_len]u8 = undefined;
        const sheet = try gpa.print("reword {s} two\n", .{two.hex(&hex)});
        defer gpa.free(sheet);
        try pair.git.writeFile(io, ".git/relic-sheet", sheet);
        try useFixtureEditor(&pair, "GIT_SEQUENCE_EDITOR", "copy-file .git/relic-sheet");
        try gitWithHooks(&pair, io, &.{ "rebase", "-i", "--onto", onto, "topic~1" });
        _ = pair.env.swapRemove("GIT_SEQUENCE_EDITOR");
        try pair.git.dir.deleteFile(io, ".git/relic-sheet");
        {
            var repo = try pair.open(io);
            defer repo.deinit(io);
            var runner = try repo.hookRunner(io, .{ .environ = &pair.env }, .{ .output = .ignore });
            defer runner.deinit();
            var outcome = try rebase.start(gpa, io, &repo, upstream, .{
                .who = who,
                .onto = try oidOf(gpa, io, &pair.ours, onto),
                .onto_name = onto,
                .upstream_name = "topic~1",
                .todo = sheet,
                .grants = .{ .programs = null, .hooks = &runner, .filters = .none },
            });
            defer outcome.deinit();
            try expect.equal(rebase.Outcome.Result.done, outcome.result);
        }
        const generated = try pair.ours.line(io, &.{ "show", "HEAD:gen.txt" });
        defer gpa.free(generated);
        try std.testing.expectEqualStrings("generated", generated);
        try expectSameState(&pair, io, &rebase_state, &.{ "HEAD", "refs/heads/topic" });
    }
}

test "a rebase's squash and reword run the hooks of the commits git makes for them" {
    try testgit.eachRefFormat(struct {
        fn inFormat(format: testgit.RefFormat) !void {
            const gpa = std.testing.allocator;
            const io = std.testing.io;
            var pair: Pair = undefined;
            try Pair.init(gpa, io, &pair, format, fixupScript);
            defer pair.deinit();
            for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| {
                try r.exec(io, &.{ "commit", "-q", "--amend", "-m", "squash! one" });
                try r.exec(io, &.{ "tag", "before" });
            }
            try installRecorders(&pair, io);

            // The squash, through the editor the person has.
            try useFixtureEditor(&pair, "GIT_SEQUENCE_EDITOR", "silent");
            try gitWithHooks(&pair, io, &.{ "rebase", "-i", "--autosquash", "main" });
            _ = pair.env.swapRemove("GIT_SEQUENCE_EDITOR");
            {
                var repo = try pair.open(io);
                defer repo.deinit(io);
                var runner = try repo.hookRunner(io, .{ .environ = &pair.env }, .{ .output = .ignore });
                defer runner.deinit();
                var outcome = try rebase.start(gpa, io, &repo, try oidOf(gpa, io, &pair.ours, "main"), .{
                    .who = who,
                    .onto_name = "main",
                    .upstream_name = "main",
                    .interactive = true,
                    .autosquash = true,
                    .grants = .{ .programs = null, .hooks = &runner, .filters = .none },
                });
                defer outcome.deinit();
                try expect.equal(rebase.Outcome.Result.done, outcome.result);
            }
            try expectSameHooks(&pair, io);
            try expectSameState(&pair, io, &rebase_state, &.{ "HEAD", "refs/heads/topic" });

            // A reword of the last commit.
            for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| {
                try r.exec(io, &.{ "reset", "-q", "--hard", "before" });
                try r.writeFile(io, ".git/hook.log", "");
            }
            const one = try oidOf(gpa, io, &pair.ours, "topic~2");
            const squash = try oidOf(gpa, io, &pair.ours, "topic~1");
            const two = try oidOf(gpa, io, &pair.ours, "topic");
            var hex: [3][hash.max_hex_len]u8 = undefined;
            const sheet = try gpa.print("pick {s} one\npick {s} squash! one\nreword {s} two\n", .{ one.hex(&hex[0]), squash.hex(&hex[1]), two.hex(&hex[2]) });
            defer gpa.free(sheet);
            try pair.git.writeFile(io, ".git/relic-sheet", sheet);
            try useFixtureEditor(&pair, "GIT_SEQUENCE_EDITOR", "copy-file .git/relic-sheet");
            try gitWithHooks(&pair, io, &.{ "rebase", "-i", "main" });
            _ = pair.env.swapRemove("GIT_SEQUENCE_EDITOR");
            try pair.git.dir.deleteFile(io, ".git/relic-sheet");
            {
                var repo = try pair.open(io);
                defer repo.deinit(io);
                var runner = try repo.hookRunner(io, .{ .environ = &pair.env }, .{ .output = .ignore });
                defer runner.deinit();
                var outcome = try rebase.start(gpa, io, &repo, try oidOf(gpa, io, &pair.ours, "main"), .{
                    .who = who,
                    .onto_name = "main",
                    .upstream_name = "main",
                    .todo = sheet,
                    .grants = .{ .programs = null, .hooks = &runner, .filters = .none },
                });
                defer outcome.deinit();
                try expect.equal(rebase.Outcome.Result.done, outcome.result);
            }
            try expectSameHooks(&pair, io);
            try expectSameState(&pair, io, &rebase_state, &.{ "HEAD", "refs/heads/topic" });
        }
    }.inFormat);
}

//=========================================================================
// Signing
//=========================================================================

/// A key of `format` made in `dir`, which holds nothing of the person's,
/// with gpg's home at `gnupg_home` (a `testgit.GnupgHome`) and both copies
/// of `pair` set to sign with it. The program that makes it is run by
/// `testgit.runSigner`, which says when there is none.
fn makeSigningKey(pair: *Pair, io: Io, dir: []const u8, gnupg_home: []const u8, format: signing.Format) !void {
    const gpa = pair.gpa;
    try pair.env.put("GNUPGHOME", gnupg_home);
    try pair.env.put("HOME", dir);
    switch (format) {
        .ssh => {
            const key = try std.Io.Dir.path.join(gpa, &.{ dir, "id" });
            defer gpa.free(key);
            gpa.free(try testgit.runSigner(gpa, io, .{ .argv = &.{ "ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-C", "fixture", "-f", key }, .environ_map = &pair.env }));
            const public_path = try gpa.print("{s}.pub", .{key});
            defer gpa.free(public_path);
            const public = try Io.Dir.cwd().readFileAlloc(io, public_path, gpa, .limited(4096));
            defer gpa.free(public);
            const allowed = try gpa.print("fixture@example.com namespaces=\"git\" {s}", .{public});
            defer gpa.free(allowed);
            const allowed_path = try std.Io.Dir.path.join(gpa, &.{ dir, "allowed" });
            defer gpa.free(allowed_path);
            try Io.Dir.cwd().writeFile(io, .{ .sub_path = allowed_path, .data = allowed });
            for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| {
                try r.configure(io, &.{.{ .set = .{ .name = "gpg.format", .value = "ssh" } }});
                try r.configure(io, &.{.{ .set = .{ .name = "user.signingKey", .value = key } }});
                try r.configure(io, &.{.{ .set = .{ .name = "gpg.ssh.allowedSignersFile", .value = allowed_path } }});
            }
        },
        .openpgp => {
            gpa.free(try testgit.runSigner(gpa, io, .{ .argv = &.{
                "gpg",                  "--batch",                       "--quiet", "--passphrase", "",
                "--quick-generate-key", "Fixture <fixture@example.com>", "ed25519", "sign",         "never",
            }, .environ_map = &pair.env }));
        },
        .x509 => unreachable,
    }
    for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| try r.configure(io, &.{.{ .set = .{ .name = "commit.gpgSign", .value = "true" } }});
}

/// git's verdict on a commit of the copy this package wrote to: `G` for a
/// good signature, `N` for none, and git's other letters.
fn signatureLetter(pair: *Pair, io: Io, rev: []const u8) !u8 {
    const out = try pair.ours.line(io, &.{ "log", "-1", "--format=%G?", rev });
    defer pair.gpa.free(out);
    return out[0];
}

/// A commit with its signature and its parents' names taken out: what two
/// signatures of the same commit differ by, and the parents they sign.
fn unsigned(pair: *Pair, io: Io, repo: *testgit.Repo, rev: []const u8) ![]u8 {
    const raw = try repo.run(io, &.{ "cat-file", "commit", rev });
    defer pair.gpa.free(raw);
    // A revert names the commit it reverts, its parent here, whose own
    // signature -- an OpenPGP one carries the second it was made -- is
    // not the other repository's: the name is compared as that parent's.
    const parent_rev = try pair.gpa.print("{s}^", .{rev});
    defer pair.gpa.free(parent_rev);
    const parent = try repo.line(io, &.{ "rev-parse", parent_rev });
    defer pair.gpa.free(parent);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(pair.gpa);
    var lines = std.mem.splitScalar(u8, raw, '\n');
    var in_signature = false;
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "gpgsig ")) {
            in_signature = true;
            continue;
        }
        if (in_signature and std.mem.startsWith(u8, line, " ")) continue;
        in_signature = false;
        if (std.mem.startsWith(u8, line, "parent ")) {
            try out.appendSlice(pair.gpa, "parent\n");
            continue;
        }
        if (std.mem.find(u8, line, parent)) |at| {
            try out.appendSlice(pair.gpa, line[0..at]);
            try out.appendSlice(pair.gpa, "<parent>");
            try out.appendSlice(pair.gpa, line[at + parent.len ..]);
            try out.append(pair.gpa, '\n');
            continue;
        }
        try out.appendSlice(pair.gpa, line);
        try out.append(pair.gpa, '\n');
    }
    return out.toOwnedSlice(pair.gpa);
}

fn expectSignedAlike(pair: *Pair, io: Io, rev: []const u8) !void {
    try pair.ours.exec(io, &.{ "verify-commit", rev });
    try expect.equal(@as(u8, 'G'), try signatureLetter(pair, io, rev));
    const a = try unsigned(pair, io, &pair.git, rev);
    defer pair.gpa.free(a);
    const b = try unsigned(pair, io, &pair.ours, rev);
    defer pair.gpa.free(b);
    try std.testing.expectEqualStrings(a, b);
}

fn signedHistory(format: signing.Format) !void {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    try testgit.requireGit(gpa, io);
    var pair: Pair = undefined;
    try Pair.init(gpa, io, &pair, .files, divergedScript);
    defer pair.deinit();
    var keys = std.testing.tmpDir(.{});
    defer keys.cleanup();
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const dir = try gpa.dupe(u8, buf[0..try keys.dir.realPath(io, &buf)]);
    defer gpa.free(dir);
    // gpg's own short home, where Unix sockets' paths fit; see
    // `testgit.GnupgHome`. Removed after the daemons below are stopped.
    var gnupg: testgit.GnupgHome = try .init(gpa, io);
    defer gnupg.deinit(io);
    try makeSigningKey(&pair, io, dir, gnupg.environValue(), format);
    defer if (format == .openpgp) {
        const stopped = testgit.run(gpa, io, .{ .argv = &.{ "gpgconf", "--kill", "all" }, .environ_map = &pair.env }) catch null;
        if (stopped) |s| {
            gpa.free(s.stdout);
            gpa.free(s.stderr);
        }
    };
    const programs: program.Programs = .{ .environ = &pair.env };
    for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| try r.exec(io, &.{ "tag", "before" });

    try signedMerge(&pair, io, programs);
    try signedPickAndRevert(&pair, io, programs);
    try signedStoppedPick(&pair, io, programs);
    try unsignedPick(&pair, io, programs);
    try signedRebase(&pair, io, programs);
}

/// A merge commit, by commit.gpgSign.
fn signedMerge(pair: *Pair, io: Io, programs: program.Programs) !void {
    try pair.git.exec(io, &.{ "-c", "commit.gpgSign=true", "merge", "--no-edit", "-X", "theirs", "topic" });
    {
        var repo = try pair.open(io);
        defer repo.deinit(io);
        const target = try merging.resolve(pair.gpa, io, &repo, "topic");
        var outcome = try merging.start(pair.gpa, io, &repo, target, .{ .who = who, .strategy_options = &.{"theirs"}, .signing = .{ .programs = programs }, .grants = .none });
        defer outcome.deinit();
    }
    try expectSignedAlike(pair, io, "HEAD");
}

/// A pick and a revert.
fn signedPickAndRevert(pair: *Pair, io: Io, programs: program.Programs) !void {
    const gpa = pair.gpa;
    for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| try r.exec(io, &.{ "reset", "-q", "--hard", "before" });
    try pair.git.exec(io, &.{ "-c", "commit.gpgSign=true", "cherry-pick", "topic~2" });
    try pair.git.exec(io, &.{ "-c", "commit.gpgSign=true", "revert", "--no-edit", "HEAD" });
    {
        var repo = try pair.open(io);
        defer repo.deinit(io);
        const options: sequencer.Options = .{ .who = who, .signing = .{ .programs = programs }, .grants = .none };
        var picked = try sequencer.pick(gpa, io, &repo, &.{try oidOf(gpa, io, &pair.ours, "topic~2")}, options);
        picked.deinit();
        var reverted = try sequencer.revert(gpa, io, &repo, &.{try oidOf(gpa, io, &pair.ours, "HEAD")}, options);
        reverted.deinit();
    }
    try expectSignedAlike(pair, io, "HEAD");
    try expectSignedAlike(pair, io, "HEAD~1");
}

/// A pick that stops keeps the decision in its opts, and the commit that
/// continues it is signed; -S with a key names the key.
fn signedStoppedPick(pair: *Pair, io: Io, programs: program.Programs) !void {
    const gpa = pair.gpa;
    for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| try r.exec(io, &.{ "reset", "-q", "--hard", "before" });
    try gitMayFail(io, &pair.git, &.{ "-c", "commit.gpgSign=false", "cherry-pick", "-S", "topic~1", "topic" });
    {
        var repo = try pair.open(io);
        defer repo.deinit(io);
        const commits = [_]Oid{ try oidOf(gpa, io, &pair.ours, "topic~1"), try oidOf(gpa, io, &pair.ours, "topic") };
        try pair.ours.configure(io, &.{.{ .set = .{ .name = "commit.gpgSign", .value = "false" } }});
        var outcome = try sequencer.pick(gpa, io, &repo, &commits, .{ .who = who, .signing = .{ .sign = .always, .programs = programs }, .grants = .none });
        defer outcome.deinit();
    }
    // Earlier commits carry signatures of their own moment, so what is
    // compared is the recorded decision.
    try expectSameFile(pair, io, ".git/sequencer/opts");
    for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| {
        try r.writeFile(io, "f", "a\nboth\nc\n");
        try r.writeFile(io, "shared", "one\n2\n3\n4\n5\n6\nseven\n");
        try r.exec(io, &.{ "add", "-A" });
    }
    try pair.git.exec(io, &.{ "-c", "commit.gpgSign=false", "cherry-pick", "--continue" });
    {
        var repo = try pair.open(io);
        defer repo.deinit(io);
        var outcome = try sequencer.proceed(gpa, io, &repo, .{ .who = who, .signing = .{ .programs = programs }, .grants = .none });
        defer outcome.deinit();
    }
    try expectSignedAlike(pair, io, "HEAD");
    try expectSignedAlike(pair, io, "HEAD~1");
}

/// --no-gpg-sign wins over commit.gpgSign.
fn unsignedPick(pair: *Pair, io: Io, programs: program.Programs) !void {
    const gpa = pair.gpa;
    for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| {
        try r.configure(io, &.{.{ .set = .{ .name = "commit.gpgSign", .value = "true" } }});
        try r.exec(io, &.{ "reset", "-q", "--hard", "before" });
    }
    {
        var repo = try pair.open(io);
        defer repo.deinit(io);
        var picked = try sequencer.pick(gpa, io, &repo, &.{try oidOf(gpa, io, &pair.ours, "topic~2")}, .{ .who = who, .signing = .{ .sign = .never, .programs = programs }, .grants = .none });
        picked.deinit();
    }
    try expect.equal(@as(u8, 'N'), try signatureLetter(pair, io, "HEAD"));
}

/// A rebase signs every commit it makes, and keeps -S in its state.
fn signedRebase(pair: *Pair, io: Io, programs: program.Programs) !void {
    const gpa = pair.gpa;
    for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| {
        try r.exec(io, &.{ "reset", "-q", "--hard", "before" });
        try r.exec(io, &.{ "checkout", "-q", "topic" });
    }
    try gitMayFail(io, &pair.git, &.{ "-c", "commit.gpgSign=true", "rebase", "main" });
    {
        var repo = try pair.open(io);
        defer repo.deinit(io);
        var outcome = try rebase.start(gpa, io, &repo, try oidOf(gpa, io, &pair.ours, "main"), .{ .who = who, .onto_name = "main", .signing = .{ .programs = programs }, .grants = .none });
        defer outcome.deinit();
        try expect.equal(rebase.Stop.conflict, outcome.stopped.?);
    }
    // The commits already made carry signatures of their own moment, so
    // what is compared is the recorded decision.
    try expectSameFile(pair, io, ".git/rebase-merge/gpg_sign_opt");
    try expectSignedAlike(pair, io, "HEAD");
    for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| {
        try r.writeFile(io, "f", "a\nresolved\nc\n");
        try r.exec(io, &.{ "add", "f" });
    }
    try pair.git.exec(io, &.{ "-c", "commit.gpgSign=true", "rebase", "--continue" });
    {
        var repo = try pair.open(io);
        defer repo.deinit(io);
        var outcome = try rebase.proceed(gpa, io, &repo, .{ .who = who, .signing = .{ .programs = programs }, .grants = .none });
        defer outcome.deinit();
        try expect.equal(rebase.Outcome.Result.done, outcome.result);
    }
    for ([_][]const u8{ "HEAD", "HEAD~1", "HEAD~2" }) |rev| try expectSignedAlike(pair, io, rev);
}

/// git and relic left the same bytes at `path`, or neither left the file.
fn expectSameFile(pair: *Pair, io: Io, path: []const u8) !void {
    const a = try readOrMissing(pair.gpa, io, &pair.git, path);
    defer pair.gpa.free(a);
    const b = try readOrMissing(pair.gpa, io, &pair.ours, path);
    defer pair.gpa.free(b);
    try std.testing.expectEqualStrings(a, b);
}

test "merges, picks, reverts and rebases are signed with an ssh key as git signs them" {
    try signedHistory(.ssh);
}

test "merges, picks, reverts and rebases are signed with an OpenPGP key as git signs them" {
    try signedHistory(.openpgp);
}

test "a merge verifying signatures takes a good one and refuses a missing, unknown, bad or untrusted one, as git's does" {
    try testgit.eachRefFormat(struct {
        fn inFormat(format: testgit.RefFormat) !void {
            const gpa = std.testing.allocator;
            const io = std.testing.io;
            var pair: Pair = undefined;
            try Pair.init(gpa, io, &pair, format, cleanScript);
            defer pair.deinit();
            var keys = std.testing.tmpDir(.{});
            defer keys.cleanup();
            var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const dir = try gpa.dupe(u8, buf[0..try keys.dir.realPath(io, &buf)]);
            defer gpa.free(dir);
            var gnupg: testgit.GnupgHome = try .init(gpa, io);
            defer gnupg.deinit(io);
            try makeSigningKey(&pair, io, dir, gnupg.environValue(), .ssh);
            // A key the allowed signers do not name.
            const stranger = try std.Io.Dir.path.join(gpa, &.{ dir, "stranger" });
            defer gpa.free(stranger);
            gpa.free(try testgit.runSigner(gpa, io, .{ .argv = &.{ "ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-C", "stranger", "-f", stranger }, .environ_map = &pair.env }));
            const stranger_key = try gpa.print("user.signingKey={s}", .{stranger});
            defer gpa.free(stranger_key);

            // The same commits in both: an ed25519 signature is the same
            // bytes every time.
            for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| {
                try r.exec(io, &.{ "config", "--unset", "commit.gpgSign" });
                try r.exec(io, &.{ "tag", "before" });
                try r.exec(io, &.{ "checkout", "-q", "-b", "signed", "clean" });
                try r.exec(io, &.{ "commit", "-q", "-S", "--allow-empty", "-m", "signed" });
                try r.exec(io, &.{ "checkout", "-q", "-b", "unsigned", "clean" });
                try r.exec(io, &.{ "commit", "-q", "--allow-empty", "-m", "unsigned" });
                try r.exec(io, &.{ "checkout", "-q", "-b", "stranger", "clean" });
                try r.exec(io, &.{ "-c", stranger_key, "commit", "-q", "-S", "--allow-empty", "-m", "stranger" });
                // The signed commit with its message changed under the
                // signature.
                const raw = try r.run(io, &.{ "cat-file", "commit", "signed" });
                defer gpa.free(raw);
                const forged = try std.mem.replaceOwned(u8, gpa, raw, "\nsigned\n", "\nforged\n");
                defer gpa.free(forged);
                const oid = try r.runInput(io, &.{ "hash-object", "-t", "commit", "-w", "--stdin" }, forged);
                defer gpa.free(oid);
                try r.exec(io, &.{ "branch", "forged", std.mem.trimEnd(u8, oid, "\n") });
                try r.exec(io, &.{ "checkout", "-q", "main" });
            }
            const programs: program.Programs = .{ .environ = &pair.env };

            const Case = struct { name: []const u8, refused: ?merging.Error, config: []const []const u8 = &.{} };
            const cases = [_]Case{
                .{ .name = "unsigned", .refused = error.MissingSignature },
                .{ .name = "stranger", .refused = error.UntrustedSignature },
                // `ssh-keygen` itself accepted it for nobody.
                .{ .name = "stranger", .refused = error.UntrustedSignature, .config = &.{ "gpg.minTrustLevel", "never" } },
                .{ .name = "forged", .refused = error.BadSignature },
                .{ .name = "signed", .refused = error.UntrustedSignature, .config = &.{ "gpg.minTrustLevel", "ultimate" } },
                .{ .name = "signed", .refused = null },
            };
            for (cases) |case| {
                for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| {
                    try r.exec(io, &.{ "reset", "-q", "--hard", "before" });
                    if (case.config.len != 0) try r.setConfig(io, case.config[0], case.config[1]) else try gitMayFail(io, r, &.{ "config", "--unset", "gpg.minTrustLevel" });
                }
                try gitMayFail(io, &pair.git, &.{ "merge", "--verify-signatures", "--no-edit", case.name });
                {
                    var repo = try pair.open(io);
                    defer repo.deinit(io);
                    const target = try merging.resolve(gpa, io, &repo, case.name);
                    var unverified: merging.Unverified = .{};
                    const options: merging.Options = .{ .who = who, .verify_signatures = true, .signing = .{ .programs = programs }, .unverified = &unverified, .grants = .none };
                    if (case.refused) |err| {
                        try expect.failure(err, merging.start(gpa, io, &repo, target, options));
                        try std.testing.expect(unverified.commit.?.eql(target.oid));
                    } else {
                        var outcome = try merging.start(gpa, io, &repo, target, options);
                        defer outcome.deinit();
                        try expect.equal(@as(usize, 1), outcome.signatures.len);
                        try std.testing.expectEqualStrings("fixture@example.com", outcome.signatures[0].signer);
                    }
                }
                try expectSameState(&pair, io, &merge_state, &main_logs);
            }

            // By `merge.verifySignatures`, and not asked of a commit already
            // merged.
            for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| try r.configure(io, &.{.{ .set = .{ .name = "merge.verifySignatures", .value = "true" } }});
            try pair.git.exec(io, &.{ "merge", "clean" });
            {
                var repo = try pair.open(io);
                defer repo.deinit(io);
                const target = try merging.resolve(gpa, io, &repo, "clean");
                var outcome = try merging.start(gpa, io, &repo, target, .{ .who = who, .grants = .none });
                defer outcome.deinit();
                try expect.equal(merging.Outcome.Result.up_to_date, outcome.result);
            }
            try gitMayFail(io, &pair.git, &.{ "merge", "--no-edit", "unsigned" });
            {
                var repo = try pair.open(io);
                defer repo.deinit(io);
                const target = try merging.resolve(gpa, io, &repo, "unsigned");
                try expect.failure(error.SigningRequiresPrograms, merging.start(gpa, io, &repo, target, .{ .who = who, .grants = .none }));
                try expect.failure(error.MissingSignature, merging.start(gpa, io, &repo, target, .{ .who = who, .signing = .{ .programs = programs }, .grants = .none }));
            }
            try expectSameState(&pair, io, &merge_state, &main_logs);
        }
    }.inFormat);
}

test "a merge verifying signatures takes a key nobody certified only where gpg.minTrustLevel does, as git's does" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var pair: Pair = undefined;
    try Pair.init(gpa, io, &pair, .files, cleanScript);
    defer pair.deinit();
    var home = std.testing.tmpDir(.{});
    defer home.cleanup();
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const dir = try gpa.dupe(u8, buf[0..try home.dir.realPath(io, &buf)]);
    defer gpa.free(dir);
    var gnupg: testgit.GnupgHome = try .init(gpa, io);
    defer gnupg.deinit(io);
    try makeSigningKey(&pair, io, dir, gnupg.environValue(), .openpgp);
    for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| {
        try r.exec(io, &.{ "tag", "before" });
        try r.exec(io, &.{ "checkout", "-q", "-b", "signed", "clean" });
        try r.exec(io, &.{ "commit", "-q", "-S", "--allow-empty", "-m", "signed" });
        try r.exec(io, &.{ "checkout", "-q", "main" });
        try r.setConfig(io, "commit.gpgSign", "false");
    }
    // The key stays, and that it is the person's own is forgotten: gpg says
    // `TRUST_UNDEFINED`, which git ranks below `never`.
    {
        var keys = try Io.Dir.openDirAbsolute(io, gnupg.path(), .{});
        defer keys.close(io);
        try keys.deleteFile(io, "trustdb.gpg");
    }
    const programs: program.Programs = .{ .environ = &pair.env };
    for ([_]?[]const u8{ null, "undefined", "never", "marginal" }, [_]bool{ false, true, false, false }) |level, taken| {
        errdefer std.debug.print("gpg.minTrustLevel {s}\n", .{level orelse "unset"});
        for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| {
            try r.exec(io, &.{ "reset", "-q", "--hard", "before" });
            if (level) |l| try r.setConfig(io, "gpg.minTrustLevel", l);
        }
        const merge_args = [_][]const u8{ "merge", "--verify-signatures", "--no-edit", "signed" };
        if (taken) try pair.git.exec(io, &merge_args) else {
            pair.git.report_failures = false;
            try expect.failure(error.GitFailed, pair.git.exec(io, &merge_args));
            pair.git.report_failures = true;
        }
        var repo = try pair.open(io);
        defer repo.deinit(io);
        const target = try merging.resolve(gpa, io, &repo, "signed");
        const options: merging.Options = .{ .who = who, .verify_signatures = true, .signing = .{ .programs = programs }, .grants = .none };
        if (taken) {
            var outcome = try merging.start(gpa, io, &repo, target, options);
            defer outcome.deinit();
            try expect.equal(@as(usize, 1), outcome.signatures.len);
        } else try expect.failure(error.UntrustedSignature, merging.start(gpa, io, &repo, target, options));
    }
}

//=========================================================================
// merge.default, the upstream, and the merge's own attributes
//=========================================================================

test "merge.default decides a path the attributes say nothing about, as git's does" {
    try testgit.eachRefFormat(struct {
        fn inFormat(format: testgit.RefFormat) !void {
            const gpa = std.testing.allocator;
            const io = std.testing.io;
            var pair: Pair = undefined;
            try Pair.init(gpa, io, &pair, format, divergedScript);
            defer pair.deinit();
            for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| try r.exec(io, &.{ "tag", "before" });

            for ([_][]const u8{ "union", "binary", "text" }) |driver| {
                for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| {
                    try r.exec(io, &.{ "reset", "-q", "--hard", "before" });
                    try r.configure(io, &.{.{ .set = .{ .name = "merge.default", .value = driver } }});
                }
                try gitMayFail(io, &pair.git, &.{ "merge", "--no-edit", "topic" });
                {
                    var repo = try pair.open(io);
                    defer repo.deinit(io);
                    const target = try merging.resolve(gpa, io, &repo, "topic");
                    var outcome = try merging.start(gpa, io, &repo, target, .{ .who = who, .grants = .none });
                    defer outcome.deinit();
                }
                expectSameState(&pair, io, &merge_state, &main_logs) catch |err| {
                    std.debug.print("with merge.default={s}\n", .{driver});
                    return err;
                };
                for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| try gitMayFail(io, r, &.{ "merge", "--abort" });
            }
        }
    }.inFormat);
}

test "a merge with no commit named merges the branch's upstream, as git merge does" {
    try testgit.eachRefFormat(struct {
        fn inFormat(format: testgit.RefFormat) !void {
            const gpa = std.testing.allocator;
            const io = std.testing.io;
            var pair: Pair = undefined;
            try Pair.init(gpa, io, &pair, format, cleanScript);
            defer pair.deinit();
            for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| {
                try r.exec(io, &.{ "tag", "before" });
                try r.exec(io, &.{ "update-ref", "refs/remotes/origin/clean", "clean" });
                try r.configure(io, &.{.{ .set = .{ .name = "remote.origin.url", .value = "/nonexistent" } }});
                try r.configure(io, &.{.{ .set = .{ .name = "remote.origin.fetch", .value = "+refs/heads/*:refs/remotes/origin/*" } }});
                try r.configure(io, &.{.{ .set = .{ .name = "branch.main.merge", .value = "refs/heads/clean" } }});
            }
            // Through a remote's tracking ref, and from the repository itself.
            for ([_][]const u8{ "origin", "." }) |remote| {
                for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| {
                    try r.exec(io, &.{ "reset", "-q", "--hard", "before" });
                    try r.configure(io, &.{.{ .set = .{ .name = "branch.main.remote", .value = remote } }});
                }
                try pair.git.exec(io, &.{ "merge", "--no-edit" });
                {
                    var repo = try pair.open(io);
                    defer repo.deinit(io);
                    var arena: std.heap.ArenaAllocator = .init(gpa);
                    defer arena.deinit();
                    const targets = try merging.upstreams(gpa, io, &repo, .{ .arena = arena.allocator() });
                    var outcome = try merging.startHeads(gpa, io, &repo, targets, .{ .who = who, .grants = .none });
                    defer outcome.deinit();
                }
                try expectSameState(&pair, io, &merge_state, &main_logs);
            }
            // No upstream, or asked not to use it: the two refusals git makes.
            {
                try pair.ours.configure(io, &.{.{ .set = .{ .name = "merge.defaultToUpstream", .value = "false" } }});
                var repo = try pair.open(io);
                defer repo.deinit(io);
                var arena: std.heap.ArenaAllocator = .init(gpa);
                defer arena.deinit();
                try expect.failure(error.NoMergeTarget, merging.upstreams(gpa, io, &repo, .{ .arena = arena.allocator() }));
            }
            {
                try pair.ours.exec(io, &.{ "config", "--unset", "merge.defaultToUpstream" });
                try pair.ours.exec(io, &.{ "config", "--unset", "branch.main.merge" });
                var repo = try pair.open(io);
                defer repo.deinit(io);
                var arena: std.heap.ArenaAllocator = .init(gpa);
                defer arena.deinit();
                try expect.failure(error.NoDefaultUpstream, merging.upstreams(gpa, io, &repo, .{ .arena = arena.allocator() }));
            }
        }
    }.inFormat);
}

/// `file.txt` committed with CRLF endings and no attributes; `topic`
/// brings `text=auto` in and stores it again normalized, while `main`
/// edits a line and keeps its endings.
fn attributesArriveScript(io: Io, repo: *testgit.Repo) anyerror!void {
    try repo.writeFile(io, "file.txt", "a\r\nb\r\nc\r\n");
    try repo.exec(io, &.{ "add", "-A" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "base" });
    try repo.exec(io, &.{ "checkout", "-q", "-b", "topic" });
    try repo.writeFile(io, ".gitattributes", "* text=auto\n");
    try repo.exec(io, &.{ "add", "--renormalize", "." });
    try repo.exec(io, &.{ "add", ".gitattributes" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "normalize" });
    try repo.exec(io, &.{ "checkout", "-q", "main" });
    try repo.writeFile(io, "file.txt", "a\r\nB\r\nc\r\n");
    try repo.exec(io, &.{ "commit", "-q", "-am", "edit" });
}

/// As `attributesArriveScript`, but the base has a `.gitattributes` that
/// `topic` rewrites and `main` deletes, so the merge's copy is in conflict.
fn attributesContestedScript(io: Io, repo: *testgit.Repo) anyerror!void {
    try repo.writeFile(io, ".gitattributes", "*.md text\n");
    try repo.writeFile(io, "file.txt", "a\r\nb\r\nc\r\n");
    try repo.exec(io, &.{ "add", "-A" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "base" });
    try repo.exec(io, &.{ "checkout", "-q", "-b", "topic" });
    try repo.writeFile(io, ".gitattributes", "* text=auto\n");
    try repo.exec(io, &.{ "add", "--renormalize", "." });
    try repo.exec(io, &.{ "add", ".gitattributes" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "normalize" });
    try repo.exec(io, &.{ "checkout", "-q", "main" });
    try repo.exec(io, &.{ "rm", "-q", ".gitattributes" });
    try repo.writeFile(io, "file.txt", "a\r\nB\r\nc\r\n");
    try repo.exec(io, &.{ "commit", "-q", "-am", "edit" });
}

test "a renormalizing merge reads the attributes the merge brings when the working tree has none" {
    // With the platform's line endings and with CRLF, which Windows has
    // natively: a `.gitattributes` the merge writes is itself text, and
    // under CRLF the attributes it is written under show in its bytes.
    for ([_]?[]const u8{ null, "crlf" }) |eol| {
        for ([_]*const fn (Io, *testgit.Repo) anyerror!void{ attributesArriveScript, attributesContestedScript }) |script| {
            try renormalizeWithMergedAttributes(script, eol);
        }
    }
}

fn renormalizeWithMergedAttributes(script: *const fn (Io, *testgit.Repo) anyerror!void, eol: ?[]const u8) !void {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    try testgit.requireGit(gpa, io);
    var pair: Pair = undefined;
    try Pair.init(gpa, io, &pair, .files, script);
    defer pair.deinit();
    for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| {
        if (eol) |value| try r.configure(io, &.{.{ .set = .{ .name = "core.eol", .value = value } }});
        try r.exec(io, &.{ "tag", "before" });
    }
    for ([_][]const []const u8{ &.{}, &.{"renormalize"} }) |words| {
        for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| {
            try gitMayFail(io, r, &.{ "merge", "--abort" });
            try r.exec(io, &.{ "reset", "-q", "--hard", "before" });
            // An index older than every file it names: each entry is racily
            // clean, as one written in the files' own second is, and its
            // content is what is compared.
            try fs.setTimestamps(io, r.dir, ".git/index", .{ .modify_timestamp = .{ .new = .{ .nanoseconds = 1_000_000_000 * std.time.ns_per_s } } });
        }
        var args: std.ArrayList([]const u8) = .empty;
        defer args.deinit(gpa);
        try args.appendSlice(gpa, &.{ "merge", "--no-edit" });
        for (words) |w| try args.appendSlice(gpa, &.{ "-X", w });
        try args.append(gpa, "topic");
        try gitMayFail(io, &pair.git, args.items);
        {
            var repo = try pair.open(io);
            defer repo.deinit(io);
            const target = try merging.resolve(gpa, io, &repo, "topic");
            var outcome = try merging.start(gpa, io, &repo, target, .{ .who = who, .strategy_options = words, .grants = .none });
            defer outcome.deinit();
        }
        try expectSameState(&pair, io, &merge_state, &main_logs);
    }
}

/// `side` merged `feature` with a conflict in `a` it resolved by hand;
/// `main` moved on.
fn conflictedMergeScript(io: Io, repo: *testgit.Repo) anyerror!void {
    try repo.writeFile(io, "a", "a\n");
    try repo.exec(io, &.{ "add", "-A" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "base" });
    try repo.exec(io, &.{ "checkout", "-q", "-b", "feature" });
    try repo.writeFile(io, "a", "feature\n");
    try repo.exec(io, &.{ "commit", "-q", "-am", "feature work" });
    try repo.exec(io, &.{ "checkout", "-q", "-b", "side", "main" });
    try repo.writeFile(io, "a", "side\n");
    try repo.exec(io, &.{ "commit", "-q", "-am", "side work" });
    try gitMayFail(io, repo, &.{ "merge", "-q", "--no-ff", "--no-edit", "feature" });
    try repo.writeFile(io, "a", "resolved\n");
    try repo.exec(io, &.{ "commit", "-q", "-am", "Merge branch 'feature' into side" });
    try repo.exec(io, &.{ "checkout", "-q", "main" });
    try repo.writeFile(io, "m", "m\n");
    try repo.exec(io, &.{ "add", "-A" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "main change" });
}

test "a merge line under strategy options merges as the git merge git's rebase runs for it" {
    try testgit.eachRefFormat(struct {
        fn inFormat(format: testgit.RefFormat) !void {
            const gpa = std.testing.allocator;
            const io = std.testing.io;
            // The message a stopped rebase keeps in rebase-merge/message ends in a newline from git 2.45 on.
            try testgit.requireGit(gpa, io);
            for ([_]*const fn (Io, *testgit.Repo) anyerror!void{ mergeCommitScript, conflictedMergeScript }) |script| {
                var pair: Pair = undefined;
                try Pair.init(gpa, io, &pair, format, script);
                defer pair.deinit();

                for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| try r.exec(io, &.{ "checkout", "-q", "side" });
                const sheet = try sheetFor(gpa, io, &pair.git, &.{
                    "label onto",
                    "reset onto",
                    "pick feature",
                    "label feature",
                    "reset onto",
                    "pick side~1",
                    "merge -C side feature # Merge branch 'feature' into side",
                });
                defer gpa.free(sheet);
                try gitRebaseInteractive(io, &pair.git, sheet, &.{ "-X", "diff-algorithm=patience", "main" });
                {
                    var repo = try pair.open(io);
                    defer repo.deinit(io);
                    var outcome = try rebase.start(gpa, io, &repo, try oidOf(gpa, io, &pair.ours, "main"), .{
                        .who = who,
                        .onto_name = "main",
                        .todo = sheet,
                        .strategy_options = &.{"diff-algorithm=patience"},
                        .grants = .none,
                    });
                    defer outcome.deinit();
                }
                try expectSameState(&pair, io, &rebase_state, &.{ "HEAD", "refs/heads/side" });
                try expectSameOutput(gpa, io, &pair.git, &pair.ours, &.{ "for-each-ref", "refs/rewritten" });
                const stopped = stopped: {
                    var repo = try pair.open(io);
                    defer repo.deinit(io);
                    break :stopped (try rebase.inProgress(io, &repo));
                };
                if (!stopped) continue;
                // Stopped on the merge: resolved and continued, each side the
                // other's.
                for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| {
                    try r.writeFile(io, "a", "resolved\n");
                    try r.exec(io, &.{ "add", "a" });
                }
                try pair.ours.exec(io, &.{ "rebase", "--continue" });
                {
                    var repo = try repo_mod.Repository.open(gpa, io, pair.git.dir, .{});
                    defer repo.deinit(io);
                    var outcome = try rebase.proceed(gpa, io, &repo, .{ .who = who, .grants = .none });
                    defer outcome.deinit();
                    try expect.equal(rebase.Outcome.Result.done, outcome.result);
                }
                try expectSameState(&pair, io, &rebase_state, &.{ "HEAD", "refs/heads/side" });
            }
        }
    }.inFormat);
}

//=========================================================================
// The whitespace and subtree strategy options
//=========================================================================

/// A project that took a library in under `lib/`, the library's history
/// going on at the top level, and each side's edits, some of them only to
/// whitespace.
fn subtreeScript(io: Io, repo: *testgit.Repo) anyerror!void {
    try repo.exec(io, &.{ "checkout", "-q", "--orphan", "library" });
    try repo.writeFile(io, "a", "one\ntwo\nthree\n");
    try repo.writeFile(io, "b", "b\n");
    try repo.exec(io, &.{ "add", "-A" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "library" });
    try repo.exec(io, &.{ "checkout", "-q", "--orphan", "main" });
    try repo.exec(io, &.{ "rm", "-rfq", "." });
    try repo.writeFile(io, "README", "project\n");
    try repo.exec(io, &.{ "add", "-A" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "project" });
    try repo.exec(io, &.{ "merge", "-q", "-s", "ours", "--no-commit", "--allow-unrelated-histories", "library" });
    try repo.exec(io, &.{ "read-tree", "--prefix=lib/", "-u", "library" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "take the library in" });
    try repo.writeFile(io, "lib/a", "one  \ntwo\nthree\n");
    try repo.writeFile(io, "README", "project, edited\n");
    try repo.exec(io, &.{ "commit", "-q", "-am", "project edits" });
    try repo.exec(io, &.{ "checkout", "-q", "library" });
    try repo.writeFile(io, "a", "one\ntwo\n\tthree\n");
    try repo.writeFile(io, "b", "b, edited\n");
    try repo.exec(io, &.{ "commit", "-q", "-am", "library edits" });
    try repo.exec(io, &.{ "checkout", "-q", "main" });
}

test "merge and cherry-pick with subtree and whitespace options end as git's do" {
    try testgit.eachRefFormat(struct {
        fn inFormat(format: testgit.RefFormat) !void {
            const gpa = std.testing.allocator;
            const io = std.testing.io;
            var pair: Pair = undefined;
            try Pair.init(gpa, io, &pair, format, subtreeScript);
            defer pair.deinit();
            for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| try r.exec(io, &.{ "tag", "before" });

            const word_sets = [_][]const []const u8{
                &.{"subtree=lib"},
                &.{"subtree"},
                &.{ "subtree", "ignore-space-change" },
                &.{ "subtree", "ignore-all-space" },
            };
            for (word_sets) |words| {
                for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| try r.exec(io, &.{ "reset", "-q", "--hard", "before" });
                var args: std.ArrayList([]const u8) = .empty;
                defer args.deinit(gpa);
                try args.appendSlice(gpa, &.{ "merge", "--no-edit" });
                for (words) |word| try args.appendSlice(gpa, &.{ "-X", word });
                try args.append(gpa, "library");
                try gitMayFail(io, &pair.git, args.items);
                {
                    var repo = try pair.open(io);
                    defer repo.deinit(io);
                    const target = try merging.resolve(gpa, io, &repo, "library");
                    var outcome = try merging.start(gpa, io, &repo, target, .{ .who = who, .strategy_options = words, .grants = .none });
                    defer outcome.deinit();
                }
                expectSameState(&pair, io, &merge_state, &main_logs) catch |err| {
                    std.debug.print("merging with {s}\n", .{words[words.len - 1]});
                    return err;
                };
                for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| try gitMayFail(io, r, &.{ "merge", "--abort" });

                // The library's last commit picked onto the project.
                for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| try r.exec(io, &.{ "reset", "-q", "--hard", "before" });
                args.clearRetainingCapacity();
                try args.append(gpa, "cherry-pick");
                for (words) |word| try args.appendSlice(gpa, &.{ "-X", word });
                try args.append(gpa, "library");
                try gitMayFail(io, &pair.git, args.items);
                {
                    var repo = try pair.open(io);
                    defer repo.deinit(io);
                    var outcome = try sequencer.pick(gpa, io, &repo, &.{try oidOf(gpa, io, &pair.ours, "library")}, .{ .who = who, .strategy_options = words, .grants = .none });
                    defer outcome.deinit();
                }
                expectSameState(&pair, io, &pick_state, &main_logs) catch |err| {
                    std.debug.print("picking with {s}\n", .{words[words.len - 1]});
                    return err;
                };
                for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| try gitMayFail(io, r, &.{ "cherry-pick", "--abort" });
            }
        }
    }.inFormat);
}

test "notes follow rewritten commits as notes.rewriteRef says: a rebase with its fixup and squash, and an amend" {
    try testgit.eachRefFormat(struct {
        fn inFormat(format: testgit.RefFormat) !void {
            const gpa = std.testing.allocator;
            const io = std.testing.io;
            try testgit.requireGit(gpa, io);
            var pair: Pair = undefined;
            try Pair.init(gpa, io, &pair, format, sheetScript);
            defer pair.deinit();
            for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| {
                try r.exec(io, &.{ "notes", "add", "-m", "on first", "side~4" });
                try r.exec(io, &.{ "notes", "add", "-m", "on the fixup", "side~1" });
                try r.exec(io, &.{ "notes", "add", "-m", "on the squash", "side" });
                try r.exec(io, &.{ "notes", "--ref=other", "add", "-m", "other on third", "side~2" });
                try r.exec(io, &.{ "notes", "--ref=left", "add", "-m", "never copied", "side~2" });
                try r.configure(io, &.{.{ .set = .{ .name = "notes.rewriteRef", .value = "refs/notes/c*" } }});
                try r.configure(io, &.{.{ .add = .{ .name = "notes.rewriteRef", .value = "refs/notes/other" } }});
                try r.configure(io, &.{.{ .add = .{ .name = "notes.rewriteRef", .value = "refs/heads/side" } }});
            }
            const notes_refs = [_][]const u8{ "refs/notes/commits", "refs/notes/other", "refs/notes/left", "HEAD" };

            try useFixtureEditor(&pair, "GIT_SEQUENCE_EDITOR", "silent");
            try pair.git.exec(io, &.{ "rebase", "-q", "-i", "--autosquash", "main" });
            _ = pair.env.swapRemove("GIT_SEQUENCE_EDITOR");
            {
                var repo = try pair.open(io);
                defer repo.deinit(io);
                var outcome = try rebase.start(gpa, io, &repo, try oidOf(gpa, io, &pair.ours, "main"), .{ .who = who, .onto_name = "main", .interactive = true, .autosquash = true, .grants = .none });
                defer outcome.deinit();
                try expect.equal(rebase.Outcome.Result.done, outcome.result);
            }
            try expectSameState(&pair, io, &rebase_state, &notes_refs);
            const shown = try pair.ours.run(io, &.{ "notes", "show", "HEAD~2" });
            defer gpa.free(shown);
            try std.testing.expectEqualStrings("on first\n\non the fixup\n\non the squash\n", shown);

            // An amend, then one `notes.rewrite.amend` keeps the notes from.
            for ([_]bool{ true, false }) |follow| {
                if (!follow) for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| try r.configure(io, &.{.{ .set = .{ .name = "notes.rewrite.amend", .value = "false" } }});
                const text = if (follow) "third, amended" else "third, again";
                try pair.git.exec(io, &.{ "commit", "-q", "--amend", "-m", text });
                var repo = try pair.open(io);
                defer repo.deinit(io);
                _ = try commit_mod.commit(io, &repo, .{ .author = who, .committer = who, .message = if (follow) "third, amended\n" else "third, again\n" }, .{ .amend = true, .grants = .none });
                try expectSameState(&pair, io, &.{}, &notes_refs);
            }
        }
    }.inFormat);
}
