const std = @import("std");
const refs_mod = @import("../refs/refs.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const testgit = @import("git.zig");
const hash = @import("../hash/hash.zig");
const repo_mod = @import("../repo/repo.zig");
const commit_mod = @import("../commit/commit.zig");
const state_file = @import("../repo/state.zig");
const head = @import("../repo/head.zig");
const object = @import("../object/object.zig");
test "one transaction logs each ref in its own words when its edits say so, as git's atomic fetch does, in files and reftable" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    for ([_][]const []const u8{ &.{}, &.{"--ref-format=reftable"} }) |args| {
        var r = try testgit.Repo.init(gpa, io, args);
        defer r.deinit();
        try r.writeFile(io, "f", "f\n");
        try r.exec(io, &.{ "add", "f" });
        try r.exec(io, &.{ "commit", "-q", "-m", "one" });
        const head_text = try r.line(io, &.{ "rev-parse", "HEAD" });
        defer gpa.free(head_text);
        var repo = try repo_mod.Repository.open(gpa, io, r.dir, .{});
        defer repo.deinit(io);
        const oid = try hash.Oid.parse(repo.objectFormat(), head_text);
        {
            var tx = repo.beginRefs(null);
            defer tx.deinit(io);
            try tx.change("refs/remotes/origin/a", .{ .direct = oid }, .must_not_exist, .{ .message = "fetch: storing head" });
            try tx.change("refs/remotes/origin/b", .{ .direct = oid }, .must_not_exist, .{ .message = "  fetch:\tsecond  one " });
            try tx.change("refs/remotes/origin/c", .{ .direct = oid }, .must_not_exist, .{});
            try tx.commit(io, .{
                .who = .{ .name = "Fixture", .email = "fixture@example.com", .when_secs = 1_700_000_000, .offset_minutes = 0 },
                .message = "the transaction's",
                .policy = .always,
            });
        }
        for ([_][2][]const u8{
            .{ "refs/remotes/origin/a", "fetch: storing head\n" },
            .{ "refs/remotes/origin/b", "fetch: second one\n" },
            .{ "refs/remotes/origin/c", "the transaction's\n" },
        }) |case| {
            const said = try r.run(io, &.{ "reflog", "show", "--format=%gs", case[0] });
            defer gpa.free(said);
            try std.testing.expectEqualStrings(case[1], said);
        }
    }
}

const fixture_who: object.Signature = .{ .name = "Fixture", .email = "fixture@example.com", .when_secs = 1_700_000_000, .offset_minutes = 0 };

/// The ref formats a test runs in, files and reftable, where there is a git:
/// `error.SkipZigTest` where there is none.
fn formats(gpa: Allocator, io: Io) ![]const []const []const u8 {
    try testgit.requireGit(gpa, io);
    return &.{ &.{}, &.{"--ref-format=reftable"} };
}

/// A repository with one commit, `HEAD` on `main`, made by git.
fn committed(gpa: Allocator, io: Io, args: []const []const u8) !testgit.Repo {
    var r = try testgit.Repo.init(gpa, io, args);
    errdefer r.deinit();
    try r.writeFile(io, "f", "f\n");
    try r.exec(io, &.{ "add", "f" });
    try r.exec(io, &.{ "commit", "-q", "-m", "one" });
    return r;
}

/// Whether git finds a log for `name`.
fn gitHasLog(io: Io, r: *testgit.Repo, name: []const u8) !bool {
    var captured = try r.capture(io, &.{ "reflog", "exists", name });
    defer captured.deinit(r.gpa);
    return captured.code == 0;
}

test "a deleted ref's log goes with it when the transaction logs nothing, in files and reftable" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    for (try formats(gpa, io)) |args| {
        var r = try committed(gpa, io, args);
        defer r.deinit();
        try r.exec(io, &.{ "branch", "topic" });
        try std.testing.expect(try gitHasLog(io, &r, "refs/heads/topic"));
        var repo = try repo_mod.Repository.open(gpa, io, r.dir, .{});
        defer repo.deinit(io);
        {
            var tx = repo.beginRefs(null);
            defer tx.deinit(io);
            try tx.delete("refs/heads/topic", .any);
            try tx.commit(io, null);
        }
        try std.testing.expect(!try gitHasLog(io, &r, "refs/heads/topic"));
        // A branch of the same name starts a log of its own, with nothing of the old one's.
        try r.exec(io, &.{ "branch", "topic" });
        const said = try r.run(io, &.{ "reflog", "show", "--format=%gs", "refs/heads/topic" });
        defer gpa.free(said);
        try std.testing.expectEqualStrings("branch: Created from main\n", said);
    }
}

test "HEAD's log gains a detach where it exists already and core.logAllRefUpdates says only there, in files and reftable" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    for (try formats(gpa, io)) |args| {
        var r = try committed(gpa, io, args);
        defer r.deinit();
        try r.setConfig(io, "core.logAllRefUpdates", "false");
        const tip_text = try r.line(io, &.{ "rev-parse", "HEAD" });
        defer gpa.free(tip_text);
        var repo = try repo_mod.Repository.open(gpa, io, r.dir, .{});
        defer repo.deinit(io);
        const tip = try hash.Oid.parse(repo.objectFormat(), tip_text);
        try head.detach(io, &repo, tip, tip, .{ .who = fixture_who, .message = "checkout: moving from main to HEAD", .hooks = null });
        const said = try r.run(io, &.{ "reflog", "show", "--format=%gs", "HEAD" });
        defer gpa.free(said);
        try std.testing.expectEqualStrings("checkout: moving from main to HEAD\ncommit (initial): one\n", said);
    }
}

/// Keeps every entry but the one `nth` back.
pub const DropOne = struct {
    nth: usize,

    pub fn keep(d: *const DropOne, entry: refs_mod.LogEntry, nth: usize) Io.Cancelable!bool {
        _ = entry;
        return nth != d.nth;
    }
};

test "two commits after a reflog cut in the middle of a line are both in relic's reflog and in git's" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var r = try committed(gpa, io, &.{});
    defer r.deinit();
    try r.exec(io, &.{ "commit", "-q", "--allow-empty", "-m", "two" });
    const logs = [_][]const u8{ "HEAD", "refs/heads/main" };
    for (logs) |name| {
        const path = try gpa.print(".git/logs/{s}", .{name});
        defer gpa.free(path);
        const whole = try r.readFile(io, path);
        defer gpa.free(whole);
        // Inside the last line's time, as a full disk or a power cut leaves it.
        try r.writeFile(io, path, whole[0 .. whole.len - 20]);
    }
    var repo = try repo_mod.Repository.open(gpa, io, r.dir, .{});
    defer repo.deinit(io);
    const who: object.Signature = .{ .name = "Fixture", .email = "fixture@example.com", .when_secs = 1_700_000_000, .offset_minutes = 0 };
    for ([_][]const u8{ "three", "four" }) |message| {
        _ = try commit_mod.commit(io, &repo, .{ .author = who, .committer = who, .message = message }, .{ .allow_empty = true, .grants = .none });
    }
    for (logs) |name| {
        const by_git = try r.run(io, &.{ "reflog", "show", "--format=%gs", name });
        defer gpa.free(by_git);
        try std.testing.expectEqualStrings("commit: four\ncommit: three\ncommit (initial): one\n", by_git);
        var log = try repo.refStore().readLog(gpa, io, name);
        defer log.deinit();
        try std.testing.expectEqual(@as(usize, 3), log.entries.len);
        for (log.entries, [_][]const u8{ "commit (initial): one", "commit: three", "commit: four" }) |entry, message| {
            try std.testing.expectEqualStrings(message, entry.message);
        }
    }
}

test "lines added to a log cut in the middle of a line stand on lines of their own, in every log a command adds to" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var r = try committed(gpa, io, &.{});
    defer r.deinit();
    var repo = try repo_mod.Repository.open(gpa, io, r.dir, .{});
    defer repo.deinit(io);
    const Log = struct { name: []const u8, whole: []const u8, cut: []const u8, added: [2][]const u8 };
    const a: [40]u8 = @splat('a');
    const b: [40]u8 = @splat('b');
    for ([_]Log{
        .{ .name = "BISECT_LOG", .whole = "git bisect start\n", .cut = "# good: [aaa", .added = .{ "git bisect good " ++ a ++ "\n", "git bisect bad " ++ b ++ "\n" } },
        .{ .name = "rebase-merge/done", .whole = "pick " ++ a ++ " one\n", .cut = "pick aaaa", .added = .{ "pick " ++ b ++ " two\n", "exec true\n" } },
        .{ .name = "rebase-merge/rewritten-pending", .whole = a ++ "\n", .cut = "aaaa", .added = .{ b ++ "\n", a ++ "\n" } },
        .{ .name = "rebase-merge/rewritten-list", .whole = a ++ " " ++ b ++ "\n", .cut = a ++ " bb", .added = .{ b ++ " " ++ a ++ "\n", a ++ " " ++ a ++ "\n" } },
        .{ .name = "rebase-merge/refs-to-delete", .whole = "refs/rewritten/onto\n", .cut = "refs/rewri", .added = .{ "refs/rewritten/one\n", "refs/rewritten/two\n" } },
        .{ .name = "rebase-apply/rewritten", .whole = a ++ " " ++ b ++ "\n", .cut = a[0..7], .added = .{ b ++ " " ++ a ++ "\n", a ++ " " ++ a ++ "\n" } },
        .{ .name = "FETCH_HEAD", .whole = a ++ "\t\tbranch 'main' of ../one\n", .cut = a ++ "\tnot-for", .added = .{ b ++ "\t\tbranch 'two' of ../two\n", a ++ "\t\tbranch 'three' of ../two\n" } },
    }) |log| {
        errdefer std.debug.print("{s}\n", .{log.name});
        const before = try std.mem.concat(gpa, u8, &.{ log.whole, log.cut });
        defer gpa.free(before);
        try state_file.write(io, repo.gitDirectory(), log.name, before);
        for (log.added) |line| {
            if (std.mem.eql(u8, log.name, "FETCH_HEAD")) {
                try repo.refStore().special().append(gpa, io, .fetch_head, line);
            } else try state_file.append(io, repo.gitDirectory(), log.name, line);
        }
        const wanted = try std.mem.concat(gpa, u8, &.{ before, "\n", log.added[0], log.added[1] });
        defer gpa.free(wanted);
        const after = (try state_file.read(gpa, io, repo.gitDirectory(), log.name)).?;
        defer gpa.free(after);
        try std.testing.expectEqualStrings(wanted, after);
    }
}

test "a log is started, expired and deleted through the store as git's reflog reads it, the ref left alone, in files and reftable" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    for (try formats(gpa, io)) |args| {
        var r = try committed(gpa, io, args);
        defer r.deinit();
        // A ref with no log: `core.logAllRefUpdates` does not log tags.
        try r.exec(io, &.{ "tag", "v1" });
        try std.testing.expect(!try gitHasLog(io, &r, "refs/tags/v1"));
        for ([_][]const u8{ "two", "three" }) |message| {
            try r.exec(io, &.{ "commit", "-q", "--allow-empty", "-m", message });
        }
        var repo = try repo_mod.Repository.open(gpa, io, r.dir, .{});
        defer repo.deinit(io);
        const store = repo.refStore();

        try store.createLog(gpa, io, "refs/tags/v1");
        try std.testing.expect(try gitHasLog(io, &r, "refs/tags/v1"));
        const empty = try r.run(io, &.{ "reflog", "show", "refs/tags/v1" });
        defer gpa.free(empty);
        try std.testing.expectEqualStrings("", empty);
        // Started again, a log with entries keeps them.
        try store.createLog(gpa, io, "refs/heads/main");
        const before = try r.run(io, &.{ "reflog", "show", "--format=%gs", "refs/heads/main" });
        defer gpa.free(before);
        try std.testing.expectEqualStrings("commit: three\ncommit: two\ncommit (initial): one\n", before);

        // The middle entry goes; the ref stays where it is.
        const tip = try r.line(io, &.{ "rev-parse", "main" });
        defer gpa.free(tip);
        var drop: DropOne = .{ .nth = 1 };
        try store.expireLog(gpa, io, &drop, .{ .name = "refs/heads/main" });
        const after = try r.run(io, &.{ "reflog", "show", "--format=%gs", "refs/heads/main" });
        defer gpa.free(after);
        try std.testing.expectEqualStrings("commit: three\ncommit (initial): one\n", after);
        const still = try r.line(io, &.{ "rev-parse", "main" });
        defer gpa.free(still);
        try std.testing.expectEqualStrings(tip, still);

        try store.deleteLog(gpa, io, "refs/heads/main");
        try std.testing.expect(!try gitHasLog(io, &r, "refs/heads/main"));
        const kept = try r.line(io, &.{ "rev-parse", "main" });
        defer gpa.free(kept);
        try std.testing.expectEqualStrings(tip, kept);
        // A log that is not there is no error.
        try store.deleteLog(gpa, io, "refs/heads/main");
    }
}
