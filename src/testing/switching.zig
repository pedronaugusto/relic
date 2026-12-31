//! `commit.switching` against `git switch` and `git checkout --merge`: the
//! same changes left in two copies, git in one and this package in the other.

const std = @import("std");
const expect = @import("shakedown").expect;
const Io = std.Io;

const testgit = @import("git.zig");
const history = @import("history.zig");
const merge = @import("../merge/merge.zig");
const stash = @import("../commit/stash.zig");
const switching = @import("../commit/switching.zig");
const three_way = @import("../merge/three_way.zig");

const Pair = history.Pair;
const who = history.who;

/// `f`, `g` and `keep` on `main`; `side` changes the end of `f`, all of `g`,
/// and brings `new`.
fn script(io: Io, repo: *testgit.Repo) anyerror!void {
    try repo.writeFile(io, "f", "a\nb\nc\nd\ne\nf\n");
    try repo.writeFile(io, "g", "x\n");
    try repo.writeFile(io, "keep", "k\n");
    try repo.exec(io, &.{ "add", "-A" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "base" });
    try repo.exec(io, &.{ "checkout", "-q", "-b", "side" });
    try repo.writeFile(io, "f", "a\nb\nc\nd\ne\nF side\n");
    try repo.writeFile(io, "g", "side\n");
    try repo.writeFile(io, "new", "n\n");
    try repo.exec(io, &.{ "add", "-A" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "side" });
    try repo.exec(io, &.{ "branch", "fresh" });
    try repo.exec(io, &.{ "checkout", "-q", "main" });
}

fn both(pair: *Pair, io: Io, args: []const []const u8) !void {
    for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| try r.exec(io, args);
}

const Edit = struct { path: []const u8, bytes: ?[]const u8, staged: bool = false };

fn make(io: Io, r: *testgit.Repo, edits: []const Edit) !void {
    for (edits) |edit| {
        if (edit.bytes) |bytes| try r.writeFile(io, edit.path, bytes) else try r.dir.deleteFile(io, edit.path);
        if (edit.staged) try r.exec(io, &.{ "add", "-A", edit.path });
    }
}

/// Switch here to `name`, a branch or a commit.
fn here(pair: *Pair, io: Io, target: struct { name: []const u8, branch: ?[]const u8 }, options: switching.Options) !switching.Outcome {
    var repo = try pair.open(io);
    defer repo.deinit(io);
    const commit = try history.oidOf(pair.gpa, io, &pair.ours, target.name);
    return switching.to(pair.gpa, io, &repo, .{ .commit = commit, .branch = target.branch, .name = target.name }, options);
}

const state = [_][]const u8{ "AUTO_MERGE", "CHECKOUT_AUTOSTASH_HEAD", "MERGE_AUTOSTASH", "MERGE_MSG" };
const logs = [_][]const u8{ "HEAD", "refs/stash" };

test "a switch takes local changes along, merged into what it brings where asked, as git's does" {
    try testgit.eachRefFormat(struct {
        fn inFormat(format: testgit.RefFormat) !void {
            const gpa = std.testing.allocator;
            const io = std.testing.io;
            var pair: Pair = undefined;
            try Pair.init(gpa, io, &pair, format, script);
            defer pair.deinit();
            const side = "refs/heads/side";
            const Case = struct {
                edits: []const Edit,
                args: []const []const u8,
                name: []const u8 = "side",
                branch: ?[]const u8 = side,
                style: ?merge.ConflictStyle = null,
                detached: bool = false,
                restored: ?stash.Restored,
            };
            for ([_]Case{
                // Nothing in the way: what is staged stays staged.
                .{ .edits = &.{ .{ .path = "keep", .bytes = "K\n", .staged = true }, .{ .path = "other", .bytes = "o\n" } }, .args = &.{ "switch", "-m", "side" }, .restored = null },
                // Merged cleanly, and unstaged as an applied stash is.
                .{ .edits = &.{ .{ .path = "f", .bytes = "A\nb\nc\nd\ne\nf\n", .staged = true }, .{ .path = "keep", .bytes = "K\n" } }, .args = &.{ "switch", "-m", "side" }, .restored = .applied },
                .{ .edits = &.{.{ .path = "f", .bytes = "a\nb\nc\nd\ne\nmine\n" }}, .args = &.{ "checkout", "-m", "side~0" }, .name = "side~0", .branch = null, .restored = .conflicted },
                .{ .edits = &.{.{ .path = "f", .bytes = "a\nb\nc\nd\ne\nmine\n" }}, .args = &.{ "checkout", "--conflict=diff3", "side" }, .style = .diff3, .detached = true, .restored = .conflicted },
                .{ .edits = &.{.{ .path = "f", .bytes = "a\nb\nc\nd\ne\nmine\n" }}, .args = &.{ "checkout", "--conflict=zdiff3", "fresh" }, .name = "fresh", .branch = "refs/heads/fresh", .style = .zdiff3, .restored = .conflicted },
                // A file that is gone is in nobody's way: it is written as `side` has it.
                .{ .edits = &.{.{ .path = "f", .bytes = null }}, .args = &.{ "switch", "-m", "side" }, .restored = null },
                // Staged gone here and changed there, and new on both sides.
                .{ .edits = &.{.{ .path = "f", .bytes = null, .staged = true }}, .args = &.{ "switch", "-m", "side" }, .restored = .conflicted },
                .{ .edits = &.{.{ .path = "new", .bytes = "mine\n", .staged = true }}, .args = &.{ "switch", "-m", "side" }, .restored = .conflicted },
            }) |case| {
                errdefer for (case.args) |arg| std.debug.print("{s} ", .{arg});
                if (case.detached) try both(&pair, io, &.{ "checkout", "-q", "--detach" });
                try make(io, &pair.git, case.edits);
                try make(io, &pair.ours, case.edits);
                try pair.git.exec(io, case.args);
                var outcome = try here(&pair, io, .{ .name = case.name, .branch = case.branch }, .{ .who = who, .merge = true, .conflict_style = case.style, .grants = .none });
                defer outcome.deinit();
                try expect.equal(case.restored, outcome.restored);
                try history.expectSameState(&pair, io, &state, &logs);
                try both(&pair, io, &.{ "reset", "-q", "--hard" });
                try both(&pair, io, &.{ "checkout", "-q", "main" });
                try both(&pair, io, &.{ "clean", "-q", "-f" });
                try both(&pair, io, &.{ "stash", "clear" });
            }
        }
    }.inFormat);
}

test "a switch tells its hooks what git's tells them" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var pair: Pair = undefined;
    try Pair.init(gpa, io, &pair, .files, script);
    defer pair.deinit();
    try history.installRecorders(&pair, io);
    for ([_][]const Edit{
        &.{.{ .path = "keep", .bytes = "K\n" }},
        &.{.{ .path = "f", .bytes = "A\nb\nc\nd\ne\nf\n" }},
        &.{.{ .path = "f", .bytes = "a\nb\nc\nd\ne\nmine\n" }},
    }) |edits| {
        try make(io, &pair.git, edits);
        try make(io, &pair.ours, edits);
        try history.gitWithHooks(&pair, io, &.{ "switch", "-m", "side" });
        {
            var repo = try pair.open(io);
            defer repo.deinit(io);
            var runner = try repo.hookRunner(io, .{ .environ = &pair.env }, .{ .output = .ignore });
            defer runner.deinit();
            const commit = try history.oidOf(gpa, io, &pair.ours, "side");
            var outcome = try switching.to(gpa, io, &repo, .{ .commit = commit, .branch = "refs/heads/side", .name = "side" }, .{
                .who = who,
                .merge = true,
                .grants = .{ .programs = null, .hooks = &runner, .filters = .none },
            });
            defer outcome.deinit();
            try std.testing.expect(outcome.hook.?.succeeded());
            try expect.equal(1, outcome.hook.?.count);
        }
        try history.expectSameHooks(&pair, io);
        try both(&pair, io, &.{ "reset", "-q", "--hard" });
        try both(&pair, io, &.{ "checkout", "-q", "main" });
    }
}

/// What a refused switch leaves as it was.
fn shown(io: Io, r: *testgit.Repo) ![]u8 {
    const gpa = r.gpa;
    const status = try r.run(io, &.{ "status", "--porcelain=v2", "--branch", "--untracked-files=all" });
    defer gpa.free(status);
    const staged = try r.run(io, &.{ "ls-files", "--stage" });
    defer gpa.free(staged);
    const changed = try r.run(io, &.{"diff"});
    defer gpa.free(changed);
    const list = try r.run(io, &.{ "stash", "list" });
    defer gpa.free(list);
    return std.mem.concat(gpa, u8, &.{ status, staged, changed, list });
}

test "a refused switch leaves the index and the files as they were, merge or not" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const Case = struct { edits: []const Edit, merge: bool, refusal: anyerror, path: ?[]const u8 };
    for ([_]Case{
        .{ .edits = &.{.{ .path = "f", .bytes = "mine\n" }}, .merge = false, .refusal = error.LocalChangesWouldBeOverwritten, .path = "f" },
        .{ .edits = &.{.{ .path = "g", .bytes = "mine\n", .staged = true }}, .merge = false, .refusal = error.DirtyIndex, .path = "g" },
        .{ .edits = &.{.{ .path = "new", .bytes = "mine\n" }}, .merge = true, .refusal = error.UntrackedWouldBeOverwritten, .path = "new" },
        // The staged change is staged again, which git's own leaves unstaged.
        .{ .edits = &.{ .{ .path = "f", .bytes = "S\nb\n", .staged = true }, .{ .path = "f", .bytes = "W\nb\n" }, .{ .path = "new", .bytes = "mine\n" } }, .merge = true, .refusal = error.UntrackedWouldBeOverwritten, .path = "new" },
    }) |case| {
        var pair: Pair = undefined;
        try Pair.init(gpa, io, &pair, .files, script);
        defer pair.deinit();
        try make(io, &pair.ours, case.edits);
        const before = try shown(io, &pair.ours);
        defer gpa.free(before);
        var blocked: three_way.Blocked = .{};
        try expect.failure(case.refusal, here(&pair, io, .{ .name = "side", .branch = "refs/heads/side" }, .{ .who = who, .merge = case.merge, .blocked = &blocked, .grants = .none }));
        if (case.path) |path| try std.testing.expectEqualStrings(path, blocked.path());
        const after = try shown(io, &pair.ours);
        defer gpa.free(after);
        try std.testing.expectEqualStrings(before, after);
        try expect.failure(error.GitFailed, pair.ours.run(io, &.{ "rev-parse", "-q", "--verify", "CHECKOUT_AUTOSTASH_HEAD" }));
    }

    // A conflict is resolved first, whatever is asked.
    var pair: Pair = undefined;
    try Pair.init(gpa, io, &pair, .files, script);
    defer pair.deinit();
    try pair.ours.writeFile(io, "g", "main\n");
    try pair.ours.exec(io, &.{ "commit", "-q", "-am", "main g" });
    try expect.failure(error.GitFailed, pair.ours.run(io, &.{ "merge", "-q", "side" }));
    const before = try shown(io, &pair.ours);
    defer gpa.free(before);
    try expect.failure(error.UnmergedIndex, here(&pair, io, .{ .name = "side", .branch = "refs/heads/side" }, .{ .who = who, .merge = true, .grants = .none }));
    const after = try shown(io, &pair.ours);
    defer gpa.free(after);
    try std.testing.expectEqualStrings(before, after);
}

test "no change is in a stash alone without the list naming it" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var pair: Pair = undefined;
    try Pair.init(gpa, io, &pair, .files, script);
    defer pair.deinit();
    // Work a switch that was killed had put aside.
    try pair.ours.writeFile(io, "keep", "from before\n");
    {
        var repo = try pair.open(io);
        defer repo.deinit(io);
        try std.testing.expect(try stash.createAutostash(io, &repo, .{ .ref = .checkout_autostash_head }, .{ .who = who, .grants = .none }) != null);
    }
    // Staged one way, and changed again in the file.
    try make(io, &pair.ours, &.{ .{ .path = "f", .bytes = "S\nb\nc\nd\ne\nf\n", .staged = true }, .{ .path = "f", .bytes = "W\nb\nc\nd\ne\nf\n" } });
    var outcome = try here(&pair, io, .{ .name = "side", .branch = "refs/heads/side" }, .{ .who = who, .merge = true, .grants = .none });
    defer outcome.deinit();
    try expect.equal(@as(?stash.Restored, .applied_and_stored), outcome.restored);
    const file = try pair.ours.readFile(io, "f");
    defer gpa.free(file);
    try std.testing.expectEqualStrings("W\nb\nc\nd\ne\nF side\n", file);
    const list = try pair.ours.run(io, &.{ "stash", "list", "--format=%gs" });
    defer gpa.free(list);
    try std.testing.expectEqualStrings("autostash while switching to 'side'\nautostash\n", list);
    const staged = try pair.ours.run(io, &.{ "show", "stash@{0}^2:f" });
    defer gpa.free(staged);
    try std.testing.expectEqualStrings("S\nb\nc\nd\ne\nf\n", staged);
}
