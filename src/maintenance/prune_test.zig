//! `prune` held to git 2.55's: the same repository pruned by each, the
//! object directory and `.git/shallow` compared.

const std = @import("std");
const expect = @import("shakedown").expect;
const date = @import("../text.zig").date;
const Io = std.Io;
const testgit = @import("../testing/git.zig");
const testing_io = @import("../testing/io.zig");
const fs = @import("../fs/fs.zig");
const prune_mod = @import("prune.zig");
const repack_mod = @import("repack.zig");
const gc = @import("gc.zig");
const repo_mod = @import("../repo/repo.zig");
const order = @import("../text.zig").order;
const io = std.testing.io;
const gpa = std.testing.allocator;

const day = std.time.s_per_day;

fn at(repo: *testgit.Repo, secs: i64) !void {
    var buffer: [32]u8 = undefined;
    const value = try std.mem.print(&buffer, "@{d} +0000", .{secs});
    try repo.isolated.?.put("GIT_AUTHOR_DATE", value);
    try repo.isolated.?.put("GIT_COMMITTER_DATE", value);
}

fn commitAt(repo: *testgit.Repo, secs: i64, message: []const u8) !void {
    try at(repo, secs);
    try repo.writeFile(io, "file.txt", message);
    try repo.exec(io, &.{ "add", "file.txt" });
    try repo.exec(io, &.{ "commit", "-q", "-m", message });
}

/// A commit nothing names, on `tree` with `parent`, as `commit-tree`
/// makes it.
fn dangling(repo: *testgit.Repo, tree: []const u8, parent: ?[]const u8, message: []const u8) ![]u8 {
    if (parent) |p| return repo.line(io, &.{ "commit-tree", tree, "-p", p, "-m", message });
    return repo.line(io, &.{ "commit-tree", tree, "-m", message });
}

/// Every loose file's time set to `secs`.
fn ageLoose(repo: *testgit.Repo, secs: i64) !void {
    var objects = try repo.dir.openDir(io, ".git/objects", .{ .iterate = true });
    defer objects.close(io);
    var it = objects.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .directory or entry.name.len != 2) continue;
        var sub = try objects.openDir(io, entry.name, .{ .iterate = true });
        defer sub.close(io);
        var files = sub.iterate();
        while (try files.next(io)) |file| try setTime(sub, file.name, secs);
    }
}

fn setTime(dir: Io.Dir, name: []const u8, secs: i64) !void {
    try fs.setTimestamps(io, dir, name, .{ .modify_timestamp = .{ .new = .fromNanoseconds(@as(i96, secs) * std.time.ns_per_s) } });
}

fn touchObject(repo: *testgit.Repo, hex: []const u8, secs: i64) !void {
    var buffer: [128]u8 = undefined;
    const path = try std.mem.print(&buffer, ".git/objects/{s}/{s}", .{ hex[0..2], hex[2..] });
    try setTime(repo.dir, path, secs);
}

/// A repository with every kind of thing `prune` keeps and removes: refs,
/// a reflog-only commit, an index-only blob, a linked worktree whose
/// `HEAD` and own reflog name commits nothing else does, unreachable
/// objects old and recent (one recent commit reaching old ones), loose
/// copies of packed objects, stale temporary files and a shallow
/// boundary with a commit nothing reaches.
fn fixture(format: testgit.RefFormat, now: i64) !testgit.Repo {
    var repo = try testgit.Repo.init(gpa, io, format.initArgs());
    errdefer repo.deinit();
    try commitAt(&repo, now - 100 * day, "one");
    try commitAt(&repo, now - 90 * day, "two");
    // Loose copies stay beside the pack.
    try repo.exec(io, &.{ "repack", "-q" });
    try commitAt(&repo, now - 80 * day, "three");
    try repo.exec(io, &.{ "reset", "-q", "--hard", "HEAD~1" });
    try repo.writeFile(io, "staged.txt", "only in the index\n");
    try repo.exec(io, &.{ "add", "staged.txt" });

    const tree = try repo.line(io, &.{ "rev-parse", "HEAD^{tree}" });
    defer gpa.free(tree);
    const head = try repo.line(io, &.{ "rev-parse", "HEAD" });
    defer gpa.free(head);
    try at(&repo, now - 70 * day);
    const old = try dangling(&repo, tree, head, "old and unreachable");
    defer gpa.free(old);
    // Below a recent commit: an old one on a tree and blob of its own.
    const own_blob = try repo.runInput(io, &.{ "hash-object", "-w", "--stdin" }, "under the recent one\n");
    defer gpa.free(own_blob);
    var listing: [256]u8 = undefined;
    const own_tree = try repo.runInput(io, &.{"mktree"}, try std.mem.print(&listing, "100644 blob {s}\tbelow.txt\n", .{std.mem.trim(u8, own_blob, "\n")}));
    defer gpa.free(own_tree);
    const base = try dangling(&repo, std.mem.trim(u8, own_tree, "\n"), null, "old, below a recent one");
    defer gpa.free(base);
    const recent = try dangling(&repo, tree, base, "recent and unreachable");
    defer gpa.free(recent);
    const shallow_gone = try dangling(&repo, tree, null, "a shallow boundary nothing reaches");
    defer gpa.free(shallow_gone);
    const worktree_head = try dangling(&repo, tree, head, "the linked worktree's");
    defer gpa.free(worktree_head);
    const worktree_logged = try dangling(&repo, tree, head, "the linked worktree's reflog's");
    defer gpa.free(worktree_logged);
    gpa.free(try repo.runInput(io, &.{ "hash-object", "-w", "--stdin" }, "an old blob\n"));
    const fresh_blob = try repo.runInput(io, &.{ "hash-object", "-w", "--stdin" }, "a recent blob\n");
    defer gpa.free(fresh_blob);

    try repo.exec(io, &.{ "worktree", "add", "-q", "--detach", "linked", worktree_logged });
    try repo.exec(io, &.{ "-C", "linked", "checkout", "-q", "--detach", worktree_head });

    const root = try repo.line(io, &.{ "rev-parse", "HEAD~1" });
    defer gpa.free(root);
    var shallow: [256]u8 = undefined;
    try repo.writeFile(io, ".git/shallow", try std.mem.print(&shallow, "{s}\n{s}\n", .{ root, shallow_gone }));

    try ageLoose(&repo, now - 30 * day);
    try touchObject(&repo, recent, now);
    try touchObject(&repo, std.mem.trim(u8, fresh_blob, "\n"), now);
    // Stale and fresh temporary files.
    try repo.writeFile(io, ".git/objects/ab/tmp_obj_stale", "x");
    try setTime(repo.dir, ".git/objects/ab/tmp_obj_stale", now - 30 * day);
    try repo.writeFile(io, ".git/objects/pack/tmp_pack_stale", "x");
    try setTime(repo.dir, ".git/objects/pack/tmp_pack_stale", now - 30 * day);
    try repo.writeFile(io, ".git/objects/tmp_fresh", "x");
    return repo;
}

/// The object directory's files and `.git/shallow`, as text.
fn state(repo: *testgit.Repo) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var objects = try repo.dir.openDir(io, ".git/objects", .{ .iterate = true });
    defer objects.close(io);
    var walker = try objects.walk(gpa);
    defer walker.deinit();
    var paths: std.ArrayList([]u8) = .empty;
    defer {
        for (paths.items) |p| gpa.free(p);
        paths.deinit(gpa);
    }
    while (try walker.next(io)) |entry| try paths.append(gpa, try std.mem.concat(gpa, u8, &.{ entry.path, if (entry.kind == .directory) "/" else "" }));
    order.bytes([]u8, paths.items);
    for (paths.items) |p| try out.print(gpa, "{s}\n", .{p});
    const shallow = repo.readFile(io, ".git/shallow") catch |err| switch (err) {
        error.FileNotFound => try gpa.dupe(u8, "(no shallow file)\n"),
        else => |e| return e,
    };
    defer gpa.free(shallow);
    try out.appendSlice(gpa, shallow);
    return out.toOwnedSlice(gpa);
}

const Case = struct { args: []const []const u8, options: prune_mod.PruneOptions };

fn pruneInFormat(format: testgit.RefFormat) !void {
    const now = std.Io.Clock.real.now(io).toSeconds();
    const cases = [_]Case{
        .{ .args = &.{}, .options = .{ .programs = null } },
        .{ .args = &.{"--expire=2.weeks.ago"}, .options = .{ .expire = .fromRaw(now - 14 * day), .programs = null } },
        .{ .args = &.{"--expire=never"}, .options = .{ .expire = .fromRaw(0), .programs = null } },
        .{ .args = &.{"--expire=200.days.ago"}, .options = .{ .expire = .fromRaw(now - 200 * day), .programs = null } },
    };
    // Built once, and each side of each case a copy.
    var built = try fixture(format, now);
    defer built.deinit();
    for (cases, 0..) |case, n| {
        var theirs = try testgit.Repo.copyOfDated(gpa, io, &built);
        defer theirs.deinit();
        var ours = try testgit.Repo.copyOfDated(gpa, io, &built);
        defer ours.deinit();
        var args: std.ArrayList([]const u8) = .empty;
        defer args.deinit(gpa);
        try args.append(gpa, "prune");
        try args.appendSlice(gpa, case.args);
        try theirs.exec(io, args.items);
        var native = try repo_mod.Repository.open(gpa, io, ours.dir, .{});
        defer native.deinit(io);
        _ = try prune_mod.prune(gpa, io, &native, case.options);
        const expected = try state(&theirs);
        defer gpa.free(expected);
        const actual = try state(&ours);
        defer gpa.free(actual);
        std.testing.expectEqualStrings(expected, actual) catch |err| {
            std.debug.print("prune case {d}\n", .{n});
            return err;
        };
    }
}

test "prune removes what git's does: refs, reflogs, every worktree's HEAD, index and reflogs, recent objects and what they reach, prune-packed, temporary files, the shallow boundary, in both ref formats" {
    try testgit.eachRefFormat(pruneInFormat);
}

test "a dry run removes nothing" {
    const now = std.Io.Clock.real.now(io).toSeconds();
    var repo = try fixture(.files, now);
    defer repo.deinit();
    const before = try state(&repo);
    defer gpa.free(before);
    var native = try repo_mod.Repository.open(gpa, io, repo.dir, .{});
    defer native.deinit(io);
    const report = try prune_mod.prune(gpa, io, &native, .{ .dry_run = true, .programs = null });
    try std.testing.expect(report.objects.pruned != 0 and report.objects.packed_removed != 0 and report.shallow_removed == 1);
    const after = try state(&repo);
    defer gpa.free(after);
    try std.testing.expectEqualStrings(before, after);
}

test "precious objects are never pruned" {
    var repo = try testgit.Repo.init(gpa, io, &.{});
    defer repo.deinit();
    try commitAt(&repo, testgit.fixture_date, "one");
    try repo.exec(io, &.{ "config", "extensions.preciousObjects", "true" });
    repo.report_failures = false;
    try expect.failure(error.GitFailed, repo.exec(io, &.{"prune"}));
    var native = try repo_mod.Repository.open(gpa, io, repo.dir, .{});
    defer native.deinit(io);
    try expect.failure(error.PreciousObjects, prune_mod.prune(gpa, io, &native, .{ .programs = null }));
}

test "gc.pruneExpire as git's gc reads it" {
    var repo = try testgit.Repo.init(gpa, io, &.{});
    defer repo.deinit();
    const clock: @import("../text.zig").date.Context = .{ .now = .fromNanoseconds(1_700_000_000 * std.time.ns_per_s) };
    var native = try repo_mod.Repository.open(gpa, io, repo.dir, .{});
    defer native.deinit(io);
    try expect.equal(@as(?date.Expiry, .fromRaw(1_700_000_000 - 14 * day)), try prune_mod.pruneExpiry(&native, clock));
    try native.editConfig(io, &.{.{ .name = "gc.pruneExpire", .value = "never" }}, .{});
    try expect.equal(@as(?date.Expiry, null), try prune_mod.pruneExpiry(&native, clock));
    try native.editConfig(io, &.{.{ .name = "gc.pruneExpire", .value = "now" }}, .{});
    try expect.equal(@as(?date.Expiry, date.expire_all), try prune_mod.pruneExpiry(&native, clock));
}

/// A blob's name as `hash-object` gives it, the blob not written.
fn nameOf(repo: *testgit.Repo, bytes: []const u8) ![]u8 {
    const out = try repo.runInput(io, &.{ "hash-object", "--stdin" }, bytes);
    defer gpa.free(out);
    return gpa.dupe(u8, std.mem.trim(u8, out, "\n"));
}

/// A commit nothing names on a tree of one blob `bytes`, the blob left
/// unwritten: `mktree --missing`, as a commit whose blob comes later.
fn danglingOver(repo: *testgit.Repo, bytes: []const u8, message: []const u8) !struct { commit: []u8, blob: []u8 } {
    const blob = try nameOf(repo, bytes);
    errdefer gpa.free(blob);
    var listing: [256]u8 = undefined;
    const tree = try repo.runInput(io, &.{ "mktree", "--missing" }, try std.mem.print(&listing, "100644 blob {s}\tf.txt\n", .{blob}));
    defer gpa.free(tree);
    return .{ .commit = try dangling(repo, std.mem.trim(u8, tree, "\n"), null, message), .blob = blob };
}

/// A repository where `gc.recentObjectsHook` matters: a commit nothing
/// names on a tree and blob of its own, and two blobs, all old.
fn hookFixture(now: i64) !struct { repo: testgit.Repo, commit: []u8, blob: []u8 } {
    var repo = try testgit.Repo.init(gpa, io, &.{});
    errdefer repo.deinit();
    try commitAt(&repo, now - 100 * day, "one");
    const tree = try repo.line(io, &.{ "rev-parse", "HEAD^{tree}" });
    defer gpa.free(tree);
    const own_blob = try repo.runInput(io, &.{ "hash-object", "-w", "--stdin" }, "below the hooked commit\n");
    defer gpa.free(own_blob);
    var listing: [256]u8 = undefined;
    const own_tree = try repo.runInput(io, &.{"mktree"}, try std.mem.print(&listing, "100644 blob {s}\tbelow.txt\n", .{std.mem.trim(u8, own_blob, "\n")}));
    defer gpa.free(own_tree);
    const commit = try dangling(&repo, std.mem.trim(u8, own_tree, "\n"), null, "named by a hook");
    errdefer gpa.free(commit);
    const blob = try repo.runInput(io, &.{ "hash-object", "-w", "--stdin" }, "named by a hook too\n");
    defer gpa.free(blob);
    gpa.free(try repo.runInput(io, &.{ "hash-object", "-w", "--stdin" }, "named by nothing\n"));
    try ageLoose(&repo, now - 30 * day);
    return .{ .repo = repo, .commit = commit, .blob = try gpa.dupe(u8, std.mem.trim(u8, blob, "\n")) };
}

test "gc.recentObjectsHook: each command's object names are recent with what they reach, as git's prune keeps them" {
    const now = std.Io.Clock.real.now(io).toSeconds();
    const cases = [_]Case{
        .{ .args = &.{}, .options = .{ .programs = null } },
        .{ .args = &.{"--expire=2.weeks.ago"}, .options = .{ .expire = .fromRaw(now - 14 * day), .programs = null } },
    };
    for (cases) |case| {
        var sides: [2]@TypeOf(try hookFixture(now)) = undefined;
        sides[0] = try hookFixture(now);
        defer for (&sides) |*s| {
            s.repo.deinit();
            gpa.free(s.commit);
            gpa.free(s.blob);
        };
        sides[1] = try hookFixture(now);
        for (&sides) |*side| {
            var command: [512]u8 = undefined;
            // One name per command, the second's line ended as Windows
            // ends it, and a name the repository does not hold.
            try side.repo.exec(io, &.{ "config", "--add", "gc.recentObjectsHook", try std.mem.print(&command, "echo {s}", .{side.commit}) });
            try side.repo.exec(io, &.{ "config", "--add", "gc.recentObjectsHook", try std.mem.print(&command, "printf '%s\\r\\n%s\\n' {s} {s}", .{ side.blob, "0123456789abcdef0123456789abcdef01234567" }) });
        }
        var args: std.ArrayList([]const u8) = .empty;
        defer args.deinit(gpa);
        try args.append(gpa, "prune");
        try args.appendSlice(gpa, case.args);
        try sides[0].repo.exec(io, args.items);
        var native = try repo_mod.Repository.open(gpa, io, sides[1].repo.dir, .{});
        defer native.deinit(io);
        var options = case.options;
        options.programs = .{ .environ = &sides[1].repo.isolated.? };
        const report = try prune_mod.prune(gpa, io, &native, options);
        try expect.equal(@as(u32, 1), report.objects.pruned);
        const expected = try state(&sides[0].repo);
        defer gpa.free(expected);
        const actual = try state(&sides[1].repo);
        defer gpa.free(actual);
        try std.testing.expectEqualStrings(expected, actual);
    }
}

test "gc.recentObjectsHook failures stop prune where git's dies, and run only when an object is too old" {
    const now = std.Io.Clock.real.now(io).toSeconds();
    const Failure = struct { command: []const u8, err: anyerror };
    const failures = [_]Failure{
        .{ .command = "exit 3", .err = error.RecentObjectsHookFailed },
        .{ .command = "echo not-a-name", .err = error.InvalidRecentObject },
        .{ .command = "echo; true", .err = error.InvalidRecentObject },
    };
    for (failures) |failure| {
        var fixture_repo = try hookFixture(now);
        defer {
            fixture_repo.repo.deinit();
            gpa.free(fixture_repo.commit);
            gpa.free(fixture_repo.blob);
        }
        const repo = &fixture_repo.repo;
        try repo.exec(io, &.{ "config", "gc.recentObjectsHook", failure.command });
        const before = try state(repo);
        defer gpa.free(before);
        repo.report_failures = false;
        try expect.failure(error.GitFailed, repo.exec(io, &.{"prune"}));
        // `--expire=never` asks for no recent objects, and runs no hook.
        try repo.exec(io, &.{ "prune", "--expire=never" });
        var native = try repo_mod.Repository.open(gpa, io, repo.dir, .{});
        defer native.deinit(io);
        try expect.failure(failure.err, prune_mod.prune(gpa, io, &native, .{ .programs = .{ .environ = &repo.isolated.? } }));
        try expect.failure(error.ProgramsNotGranted, prune_mod.prune(gpa, io, &native, .{ .programs = null }));
        _ = try prune_mod.prune(gpa, io, &native, .{ .expire = .fromRaw(0), .programs = null });
        const after = try state(repo);
        defer gpa.free(after);
        try std.testing.expectEqualStrings(before, after);
    }
    var repo = try testgit.Repo.init(gpa, io, &.{});
    defer repo.deinit();
    try commitAt(&repo, testgit.fixture_date, "one");
    try repo.writeFile(io, ".git/config.extra", "[gc]\n\trecentObjectsHook\n");
    try repo.exec(io, &.{ "config", "include.path", "config.extra" });
    var native = try repo_mod.Repository.open(gpa, io, repo.dir, .{});
    defer native.deinit(io);
    try expect.failure(error.MissingValue, prune_mod.prune(gpa, io, &native, .{ .programs = .{ .environ = &repo.isolated.? } }));
}

/// A cruft pack git wrote, of two commits nothing names, one old and one
/// recent by the times its `.mtimes` holds while the pack file itself is
/// new; each commit's blob loose and old, written after the pack.
fn cruftFixture(now: i64) !testgit.Repo {
    var repo = try testgit.Repo.init(gpa, io, &.{});
    errdefer repo.deinit();
    try commitAt(&repo, now - 100 * day, "one");
    const old = try danglingOver(&repo, "below the old commit\n", "old, in the cruft pack");
    defer gpa.free(old.commit);
    defer gpa.free(old.blob);
    const recent = try danglingOver(&repo, "below the recent commit\n", "recent, in the cruft pack");
    defer gpa.free(recent.commit);
    defer gpa.free(recent.blob);
    try ageLoose(&repo, now - 30 * day);
    try touchObject(&repo, recent.commit, now - day);
    try repo.exec(io, &.{ "repack", "-q", "-d", "--cruft" });
    gpa.free(try repo.runInput(io, &.{ "hash-object", "-w", "--stdin" }, "below the old commit\n"));
    gpa.free(try repo.runInput(io, &.{ "hash-object", "-w", "--stdin" }, "below the recent commit\n"));
    try touchObject(&repo, old.blob, now - 30 * day);
    try touchObject(&repo, recent.blob, now - 30 * day);
    return repo;
}

test "a cruft pack's objects are recent each by its own time in .mtimes, as git's prune dates them" {
    const now = std.Io.Clock.real.now(io).toSeconds();
    var theirs = try cruftFixture(now);
    defer theirs.deinit();
    var ours = try cruftFixture(now);
    defer ours.deinit();
    try theirs.exec(io, &.{ "prune", "--expire=2.weeks.ago" });
    var native = try repo_mod.Repository.open(gpa, io, ours.dir, .{});
    defer native.deinit(io);
    const report = try prune_mod.prune(gpa, io, &native, .{ .expire = .fromRaw(now - 14 * day), .programs = null });
    try expect.equal(@as(u32, 1), report.objects.pruned);
    const expected = try state(&theirs);
    defer gpa.free(expected);
    const actual = try state(&ours);
    defer gpa.free(actual);
    try std.testing.expectEqualStrings(expected, actual);
}

test "an .mtimes that is not git's stops prune, as git dies on it" {
    const now = std.Io.Clock.real.now(io).toSeconds();
    var repo = try cruftFixture(now);
    defer repo.deinit();
    var pack_dir = try repo.dir.openDir(io, ".git/objects/pack", .{ .iterate = true });
    defer pack_dir.close(io);
    var it = pack_dir.iterate();
    while (try it.next(io)) |entry| if (std.mem.endsWith(u8, entry.name, ".mtimes")) {
        // git writes it read-only.
        try pack_dir.deleteFile(io, entry.name);
        try pack_dir.writeFile(io, .{ .sub_path = entry.name, .data = "MTME" });
    };
    repo.report_failures = false;
    try expect.failure(error.GitFailed, repo.exec(io, &.{"prune"}));
    var native = try repo_mod.Repository.open(gpa, io, repo.dir, .{});
    defer native.deinit(io);
    try expect.failure(error.InvalidMtimes, prune_mod.prune(gpa, io, &native, .{ .programs = null }));
}

test "prune keeps what a loose branch and a reflog hold where the filesystem gives no entry its kind" {
    var repo = try testgit.Repo.init(gpa, io, &.{});
    defer repo.deinit();
    try commitAt(&repo, testgit.fixture_date, "one");
    try repo.exec(io, &.{ "checkout", "-q", "-b", "topic/deep" });
    try commitAt(&repo, testgit.fixture_date + 1, "left behind");
    try commitAt(&repo, testgit.fixture_date + 2, "two");
    const tip = try repo.line(io, &.{ "rev-parse", "HEAD" });
    defer gpa.free(tip);
    try repo.exec(io, &.{ "reset", "-q", "--soft", "HEAD~1" });
    try commitAt(&repo, testgit.fixture_date + 3, "three");
    try repo.exec(io, &.{ "checkout", "-q", "main" });
    // Only the branch's own reflog names the commit reset away.
    try repo.dir.deleteFile(io, ".git/logs/HEAD");
    var unknown: testing_io.UnknownKinds = .init(io, .{});
    var native = try repo_mod.Repository.open(gpa, unknown.io(), repo.dir, .{});
    defer native.deinit(unknown.io());
    const report = try prune_mod.prune(gpa, unknown.io(), &native, .{ .programs = null });
    try expect.equal(@as(u32, 0), report.objects.pruned);
    try std.testing.expect(unknown.state.hidden != 0);
    try repo.exec(io, &.{ "rev-list", "--objects", "topic/deep" });
    try repo.exec(io, &.{ "rev-list", "--objects", tip });
}

test "prune and repack stop at a ref that does not read, as git's do, and keep every object" {
    var repo = try testgit.Repo.init(gpa, io, &.{});
    defer repo.deinit();
    try commitAt(&repo, testgit.fixture_date, "one");
    const tree = try repo.line(io, &.{ "rev-parse", "HEAD^{tree}" });
    defer gpa.free(tree);
    const tagged = try dangling(&repo, tree, null, "only the tag reaches this");
    defer gpa.free(tagged);
    try repo.exec(io, &.{ "tag", "v1", tagged });
    try repo.exec(io, &.{ "pack-refs", "--all" });
    const named = try gpa.print("{s}\n", .{tagged});
    defer gpa.free(named);
    const zeros = "0000000000000000000000000000000000000000\n";
    // Over the packed tag, a file with nothing in it, one that is no ref and
    // one of zeros; and a name no ref may have.
    const cases = [_]struct { path: []const u8, data: []const u8, err: anyerror }{
        .{ .path = ".git/refs/tags/v1", .data = "", .err = error.MalformedRef },
        .{ .path = ".git/refs/tags/v1", .data = "not a ref\n", .err = error.MalformedRef },
        .{ .path = ".git/refs/tags/v1", .data = zeros, .err = error.MalformedRef },
        .{ .path = ".git/refs/tags/a..b", .data = named, .err = error.InvalidRefName },
    };
    repo.report_failures = false;
    for (cases) |case| {
        try repo.writeFile(io, case.path, case.data);
        const before = try state(&repo);
        defer gpa.free(before);
        try expect.failure(error.GitFailed, repo.exec(io, &.{"prune"}));
        try expect.failure(error.GitFailed, repo.exec(io, &.{ "repack", "-q", "-a", "-d" }));
        var native = try repo_mod.Repository.open(gpa, io, repo.dir, .{});
        defer native.deinit(io);
        try expect.failure(case.err, prune_mod.prune(gpa, io, &native, .{ .programs = null }));
        try expect.failure(case.err, repack_mod.repack(gpa, io, &native, .{ .mode = .all, .delete = true, .programs = null }));
        const after = try state(&repo);
        defer gpa.free(after);
        try std.testing.expectEqualStrings(before, after);
        try repo.dir.deleteFile(io, case.path);
    }
    try repo.exec(io, &.{ "rev-list", "--objects", "v1" });
    // A name that begins with a dot is no ref to git, and stops neither.
    repo.report_failures = true;
    try repo.writeFile(io, ".git/refs/heads/.DS_Store", "not a ref\n");
    try repo.exec(io, &.{"prune"});
    var native = try repo_mod.Repository.open(gpa, io, repo.dir, .{});
    defer native.deinit(io);
    _ = try prune_mod.prune(gpa, io, &native, .{ .programs = null });
    _ = try repack_mod.repack(gpa, io, &native, .{ .mode = .all, .delete = true, .programs = null });
    try repo.exec(io, &.{ "rev-list", "--objects", "v1" });
}

test "prune keeps what a loose ref names however deep its name goes" {
    var repo = try testgit.Repo.init(gpa, io, &.{});
    defer repo.deinit();
    try commitAt(&repo, testgit.fixture_date, "one");
    const tree = try repo.line(io, &.{ "rev-parse", "HEAD^{tree}" });
    defer gpa.free(tree);
    const deep = try dangling(&repo, tree, null, "only the deep ref reaches this");
    defer gpa.free(deep);
    // A tag, which has no log to keep the commit.
    const folders: [40][]const u8 = @splat("d/");
    const below = try std.mem.concat(gpa, u8, &folders);
    defer gpa.free(below);
    const name = try gpa.print("refs/tags/{s}deep", .{below});
    defer gpa.free(name);
    try repo.exec(io, &.{ "update-ref", name, deep });
    var native = try repo_mod.Repository.open(gpa, io, repo.dir, .{});
    defer native.deinit(io);
    _ = try prune_mod.prune(gpa, io, &native, .{ .programs = null });
    try repo.exec(io, &.{ "rev-list", "--objects", name });
}

test "repack, prune and a reflog's expiry end at the boundary a fetch has moved, not the one the repository was opened on" {
    const Op = enum { repack, repack_cruft, prune, reflog };
    for (std.enums.values(Op)) |op| {
        var remote = try testgit.Repo.init(gpa, io, &.{});
        defer remote.deinit();
        for ([_][]const u8{ "one", "two", "three" }, 0..) |message, i| try commitAt(&remote, testgit.fixture_date + @as(i64, @intCast(i)) * 60, message);
        const url = try remote.dir.realPathFileAlloc(io, ".", gpa);
        defer gpa.free(url);
        var repo = try testgit.Repo.init(gpa, io, &.{});
        defer repo.deinit();
        // Fetched, since a clone from a path makes no boundary; loose or
        // packed, as the operation takes them.
        const unpack = if (op == .prune) "fetch.unpackLimit=1000" else "fetch.unpackLimit=1";
        const from = [_][]const u8{ "-c", unpack, "fetch", "-q", "--update-head-ok" };
        try repo.exec(io, &(from ++ [_][]const u8{ "--depth=1", url, "+refs/heads/main:refs/heads/main" }));
        try repo.exec(io, &.{ "reset", "-q", "--hard" });

        var native = try repo_mod.Repository.open(gpa, io, repo.dir, .{});
        defer native.deinit(io);
        try expect.equal(@as(usize, 1), native.objectDatabase().shallow.count());
        try repo.exec(io, &(from ++ [_][]const u8{ "--unshallow", url }));
        if (op == .reflog) try repo.exec(io, &.{ "update-ref", "-m", "back", "refs/heads/main", "HEAD~2" });
        if (op == .reflog) try repo.exec(io, &.{ "update-ref", "-m", "on", "refs/heads/main", "HEAD@{1}" });
        const logged = try repo.run(io, &.{ "reflog", "show", "main" });
        defer gpa.free(logged);

        switch (op) {
            .repack => _ = try repack_mod.repack(gpa, io, &native, .{ .mode = .all, .delete = true, .programs = null }),
            .repack_cruft => _ = try repack_mod.repack(gpa, io, &native, .{ .mode = .cruft, .delete = true, .cruft_expiration = date.expire_all, .programs = null }),
            .prune => _ = try prune_mod.prune(gpa, io, &native, .{ .programs = null }),
            .reflog => try gc.expireReflogs(gpa, io, &native, .{ .clock = .{ .now = std.Io.Clock.real.now(io) }, .expire = .fromRaw(0), .expire_unreachable = date.expire_all }),
        }
        const count = try repo.line(io, &.{ "rev-list", "--count", "--objects", "main" });
        defer gpa.free(count);
        try std.testing.expectEqualStrings("9", count);
        try repo.exec(io, &.{ "fsck", "--strict", "--no-dangling", "--no-progress" });
        const kept = try repo.run(io, &.{ "reflog", "show", "main" });
        defer gpa.free(kept);
        try std.testing.expectEqualStrings(logged, kept);
    }
}
