//! `plan` and `delete`: what each thing that needs an object keeps, alone;
//! what moves between the two steps; and what cannot be read.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const core = @import("relic_core");
const repo_mod = core.repo;
const lfsapi = @import("api.zig");
const lfsprune = @import("prune.zig");
const shakedown = @import("shakedown");
const testlfs = @import("../testing/lfs.zig");
const Fixture = @import("transfer_test.zig").Fixture;

const testing = std.testing;

/// A repository of two commits, each a version of `f`: `old`, which only the
/// first commit has, and `new`. Both objects are in the store and on the
/// server, and no log is kept unless a test asks for one.
const Room = struct {
    fx: *Fixture,
    d: Io.Dir,
    /// What the last plan or deletion could not read.
    unread: lfsprune.Unread = .{},

    fn init(gpa: Allocator, io: Io) !Room {
        const fx = try Fixture.init(gpa, io, .{});
        errdefer fx.deinit();
        var d = try fx.dir("work");
        errdefer d.close(io);
        try fx.gitIn(d, &.{ "init", "-q", "-b", "main" });
        const u = try fx.url();
        defer gpa.free(u);
        try fx.config(d, "remote.origin.url", u);
        try fx.config(d, "core.logAllRefUpdates", "false");
        var room: Room = .{ .fx = fx, .d = d };
        for ([_][]const u8{ "old", "new" }) |content| {
            try room.store(content);
            const oid = testlfs.sha256Hex(content);
            try fx.server.putObject(&oid, content);
            try room.write("f", content);
            try room.git(&.{ "add", "f" });
            try room.git(&.{ "commit", "-q", "-m", content });
        }
        return room;
    }

    fn deinit(r: *Room) void {
        r.d.close(r.fx.io);
        r.fx.deinit();
    }

    fn git(r: *Room, args: []const []const u8) !void {
        try r.fx.gitIn(r.d, args);
    }

    /// `path` as the pointer to `content`.
    fn write(r: *Room, path: []const u8, content: []const u8) !void {
        const gpa = r.fx.gpa;
        const text = try gpa.print("version https://git-lfs.github.com/spec/v1\noid sha256:{s}\nsize {d}\n", .{ &testlfs.sha256Hex(content), content.len });
        defer gpa.free(text);
        try r.d.writeFile(r.fx.io, .{ .sub_path = path, .data = text });
    }

    fn storePath(r: *Room, content: []const u8) ![]u8 {
        const oid = testlfs.sha256Hex(content);
        return r.fx.gpa.print(".git/lfs/objects/{s}/{s}/{s}", .{ oid[0..2], oid[2..4], &oid });
    }

    fn store(r: *Room, content: []const u8) !void {
        const path = try r.storePath(content);
        defer r.fx.gpa.free(path);
        try r.d.createDirPath(r.fx.io, std.Io.Dir.path.dirnamePosix(path).?);
        try r.d.writeFile(r.fx.io, .{ .sub_path = path, .data = content });
    }

    fn has(r: *Room, content: []const u8) !bool {
        const path = try r.storePath(content);
        defer r.fx.gpa.free(path);
        r.d.access(r.fx.io, path, .{}) catch |err| return if (err == error.FileNotFound) false else err;
        return true;
    }

    fn plan(r: *Room, options: lfsprune.Options) !lfsprune.Plan {
        return r.planIn(r.fx.io, r.d, options);
    }

    fn planIn(r: *Room, io: Io, d: Io.Dir, options: lfsprune.Options) !lfsprune.Plan {
        var repo = try repo_mod.Repository.open(r.fx.gpa, io, d, .{});
        defer repo.deinit(io);
        const server = try r.open(io, &repo);
        defer server.deinit(io);
        var given = options;
        given.unread = &r.unread;
        return lfsprune.plan(r.fx.gpa, io, server, &repo, given);
    }

    fn delete(r: *Room, io: Io, chosen: *const lfsprune.Plan) !lfsprune.Outcome {
        var repo = try repo_mod.Repository.open(r.fx.gpa, io, r.d, .{});
        defer repo.deinit(io);
        const server = try r.open(io, &repo);
        defer server.deinit(io);
        return lfsprune.delete(r.fx.gpa, io, server, &repo, chosen);
    }

    fn open(r: *Room, io: Io, repo: *repo_mod.Repository) !*lfsapi.Server {
        return lfsapi.Server.open(r.fx.gpa, io, repo, "origin", .{ .means = .{ .programs = r.fx.programs(), .network = &testlfs.network } });
    }

    /// `old` is kept by `keeper` and by nothing else, and `new` by `other`.
    fn expectKept(r: *Room, options: lfsprune.Options, keeper: lfsprune.Keeper, other: lfsprune.Keeper) !void {
        var made = try r.plan(options);
        defer made.deinit();
        errdefer std.debug.print("kept: {any}, may go: {d}, expected {t}\n", .{ made.kept.values, made.objects.len, keeper });
        try testing.expectEqual(0, made.objects.len);
        var expected: std.EnumArray(lfsprune.Keeper, lfsprune.Tally) = .initFill(.{});
        for ([_]lfsprune.Keeper{ keeper, other }) |one| {
            expected.getPtr(one).objects += 1;
            expected.getPtr(one).bytes += 3;
        }
        try testing.expectEqualSlices(lfsprune.Tally, &expected.values, &made.kept.values);
    }

    /// `old` may go, and `new` stays.
    fn expectFree(r: *Room, options: lfsprune.Options) !void {
        var made = try r.plan(options);
        defer made.deinit();
        errdefer std.debug.print("kept: {any}, may go: {d}\n", .{ made.kept.values, made.objects.len });
        try testing.expectEqual(1, made.objects.len);
        try testing.expectEqualStrings(&testlfs.sha256Hex("old"), &made.objects[0].oid);
        try testing.expectEqual(3, made.bytes);
        try testing.expectEqualStrings("f", made.objects[0].path.?);
        try testing.expectEqual(1, made.kept.get(.head).objects);
    }
};

test "an object is kept by each thing that needs it, alone, and goes with none" {
    const gpa = testing.allocator;
    const io = testing.io;
    var r: Room = try .init(gpa, io);
    defer r.deinit();
    // No stash, no log: what is absent needs nothing.
    try r.expectFree(.{});

    try r.git(&.{ "checkout", "-q", "--detach", "HEAD~1" });
    try r.expectKept(.{}, .head, .ref);
    try r.git(&.{ "checkout", "-q", "main" });
    try r.expectFree(.{});

    try r.write("f", "old");
    try r.git(&.{ "add", "f" });
    try r.write("f", "new");
    try r.expectKept(.{}, .index, .head);
    // What the stash has of the index is a commit of its own.
    try r.git(&.{ "stash", "push", "-q" });
    try r.expectKept(.{}, .stash, .head);
    // Under a second stash it is in the log alone.
    try r.write("f", "new");
    try r.d.writeFile(io, .{ .sub_path = "g", .data = "g\n" });
    try r.git(&.{ "add", "g" });
    try r.git(&.{ "stash", "push", "-q" });
    try r.expectKept(.{}, .stash, .head);
    try r.git(&.{ "stash", "clear" });
    try r.expectFree(.{});

    try r.git(&.{ "update-ref", "ORIG_HEAD", "HEAD~1" });
    try r.expectKept(.{}, .in_progress, .head);
    try r.git(&.{ "update-ref", "-d", "ORIG_HEAD" });
    {
        // The second of an octopus merge's heads.
        const said = try r.fx.gitOut(r.d, &.{ "rev-parse", "HEAD", "HEAD~1" });
        defer gpa.free(said);
        try r.d.writeFile(io, .{ .sub_path = ".git/MERGE_HEAD", .data = said });
        try r.expectKept(.{}, .in_progress, .head);
        try r.d.deleteFile(io, ".git/MERGE_HEAD");
        try r.d.createDirPath(io, ".git/rebase-merge");
        try r.d.writeFile(io, .{ .sub_path = ".git/rebase-merge/orig-head", .data = said[said.len / 2 ..] });
        try r.expectKept(.{}, .in_progress, .head);
        try r.d.deleteTree(io, ".git/rebase-merge");
    }
    try r.expectFree(.{});

    try r.git(&.{ "tag", "-a", "-m", "old", "old", "HEAD~1" });
    try r.expectKept(.{}, .ref, .head);
    try r.git(&.{ "tag", "-d", "old" });
    try r.expectFree(.{});

    try r.git(&.{ "update-ref", "--create-reflog", "refs/heads/moved", "HEAD~1" });
    try r.git(&.{ "update-ref", "refs/heads/moved", "HEAD" });
    try r.expectKept(.{}, .reflog, .head);
    try r.git(&.{ "branch", "-q", "-D", "moved" });
    try r.expectFree(.{});

    // Replaced within a day of the last commit.
    try r.fx.config(r.d, "lfs.fetchrecentcommitsdays", "1");
    try r.expectKept(.{}, .recent, .head);
    try r.git(&.{ "config", "--unset", "lfs.fetchrecentcommitsdays" });

    r.fx.server.removeObject(&testlfs.sha256Hex("old"));
    try r.expectKept(.{}, .not_on_remote, .head);
}

test "an object nothing here names goes only where the remote has it" {
    const gpa = testing.allocator;
    const io = testing.io;
    var r: Room = try .init(gpa, io);
    defer r.deinit();
    try r.store("alone");
    try r.store("elsewhere");
    const oid = testlfs.sha256Hex("elsewhere");
    try r.fx.server.putObject(&oid, "elsewhere");
    var made = try r.plan(.{});
    defer made.deinit();
    try testing.expectEqual(2, made.objects.len);
    try testing.expectEqual(1, made.kept.get(.not_on_remote).objects);
    var named: usize = 0;
    for (made.objects) |object| {
        if (object.path != null) named += 1;
        if (std.mem.eql(u8, &object.oid, &oid)) try testing.expectEqual(null, object.path);
    }
    try testing.expectEqual(1, named);
}

test "what moves between the plan and the deletion is spared" {
    const gpa = testing.allocator;
    const io = testing.io;
    var r: Room = try .init(gpa, io);
    defer r.deinit();
    var made = try r.plan(.{});
    defer made.deinit();
    const old = testlfs.sha256Hex("old");

    const Spared = std.meta.Child(@FieldType(lfsprune.Outcome, "spared"));
    const expectSpared = struct {
        fn expect(room: *Room, chosen: *const lfsprune.Plan, why: @FieldType(Spared, "why")) !void {
            var out = try room.delete(room.fx.io, chosen);
            defer out.deinit();
            try testing.expectEqual(0, out.deleted.len);
            try testing.expectEqual(1, out.spared.len);
            try testing.expectEqual(why, out.spared[0].why);
            try testing.expect(try room.has("old"));
        }
    }.expect;

    try r.git(&.{ "tag", "old", "HEAD~1" });
    try expectSpared(&r, &made, .{ .needed = .ref });
    try r.git(&.{ "tag", "-d", "old" });
    try r.write("f", "old");
    try r.git(&.{ "add", "f" });
    try expectSpared(&r, &made, .{ .needed = .index });
    try r.write("f", "new");
    try r.git(&.{ "add", "f" });
    try r.git(&.{ "update-ref", "--create-reflog", "refs/heads/moved", "HEAD~1" });
    try r.git(&.{ "update-ref", "refs/heads/moved", "HEAD" });
    try expectSpared(&r, &made, .{ .needed = .reflog });
    try r.git(&.{ "branch", "-q", "-D", "moved" });
    r.fx.server.removeObject(&old);
    try expectSpared(&r, &made, .{ .needed = .not_on_remote });
    try r.fx.server.putObject(&old, "old");
    {
        const path = try r.storePath("old");
        defer gpa.free(path);
        try r.d.writeFile(io, .{ .sub_path = path, .data = "of another size" });
        var out = try r.delete(io, &made);
        defer out.deinit();
        try testing.expectEqual(0, out.deleted.len);
        try testing.expectEqual(1, out.spared.len);
        try testing.expect(out.spared[0].why == .changed);
        try r.d.writeFile(io, .{ .sub_path = path, .data = "old" });
    }

    var out = try r.delete(io, &made);
    defer out.deinit();
    try testing.expectEqual(1, out.deleted.len);
    try testing.expectEqual(3, out.bytes);
    try testing.expectEqual(null, out.stopped);
    try testing.expect(!try r.has("old"));
    try testing.expect(try r.has("new"));
    // The plan again: what is gone is said to be.
    var again = try r.delete(io, &made);
    defer again.deinit();
    try testing.expectEqual(0, again.deleted.len);
    try testing.expectEqual(1, again.gone.len);
}

test "a deletion stopped halfway says what went and what is left" {
    const gpa = testing.allocator;
    const io = testing.io;
    var r: Room = try .init(gpa, io);
    defer r.deinit();
    for ([_][]const u8{ "one", "two" }) |content| {
        try r.store(content);
        try r.fx.server.putObject(&testlfs.sha256Hex(content), content);
    }
    var made = try r.plan(.{});
    defer made.deinit();
    try testing.expectEqual(3, made.objects.len);
    {
        const cut = [_]shakedown.IoPlan.Entry{.{ .at = .{ .nth = .{ .call = .dirDeleteFile, .n = 2, .path = .{ .contains = "lfs/objects/" } } }, .fault = .cancel, .times = 1 }};
        var fio = try shakedown.FaultIo.init(gpa, io, .{ .plan = &cut, .random_seed = 0 });
        defer fio.deinit();
        var out = try r.delete(fio.io(), &made);
        defer out.deinit();
        try testing.expectEqual(1, out.deleted.len);
        try testing.expectEqual(2, out.left.len);
        try testing.expectEqual(error.Canceled, out.stopped.?);
    }
    var out = try r.delete(io, &made);
    defer out.deinit();
    try testing.expectEqual(2, out.deleted.len);
    try testing.expectEqual(1, out.gone.len);
    try testing.expectEqual(0, out.left.len);
    try testing.expect(try r.has("new"));
}

test "a linked worktree keeps its objects, also once its folder is gone" {
    const gpa = testing.allocator;
    const io = testing.io;
    var r: Room = try .init(gpa, io);
    defer r.deinit();
    try r.git(&.{ "worktree", "add", "-q", "--detach", "../side", "HEAD~1" });
    const admin = ".git/worktrees/side/";
    r.d.deleteFile(io, admin ++ "ORIG_HEAD") catch |err| if (err != error.FileNotFound) return err;
    try r.d.deleteTree(io, admin ++ "logs");
    try r.expectKept(.{}, .head, .head);
    {
        // From the linked worktree, the main one's.
        var side = try r.fx.tmp.dir.openDir(io, "side", .{ .iterate = true });
        defer side.close(io);
        var made = try r.planIn(io, side, .{});
        defer made.deinit();
        try testing.expectEqual(0, made.objects.len);
        // What this one's `HEAD` names, and what `main` does, which is read
        // before the main worktree's `HEAD`.
        try testing.expectEqual(1, made.kept.get(.head).objects);
        try testing.expectEqual(1, made.kept.get(.ref).objects);
    }
    const first = try r.d.readFileAlloc(io, admin ++ "HEAD", gpa, .unlimited);
    defer gpa.free(first);
    try r.fx.tmp.dir.deleteTree(io, "side");
    try r.expectKept(.{}, .head, .head);
    try r.git(&.{ "update-ref", "--no-deref", "refs/keep", "HEAD" });
    const head = try r.d.readFileAlloc(io, ".git/refs/keep", gpa, .unlimited);
    defer gpa.free(head);
    try r.d.writeFile(io, .{ .sub_path = admin ++ "HEAD", .data = head });
    try r.expectKept(.{}, .index, .head);
    try r.d.deleteFile(io, admin ++ "index");
    // Its own refs are seen by no other worktree.
    try r.d.createDirPath(io, admin ++ "refs/bisect");
    try r.d.writeFile(io, .{ .sub_path = admin ++ "refs/bisect/bad", .data = first });
    try r.expectKept(.{}, .ref, .head);
    try r.d.deleteTree(io, admin ++ "refs");
    try r.expectFree(.{});
}

test "what is there and cannot be read is an error that names it, never a longer list" {
    const gpa = testing.allocator;
    const io = testing.io;
    var r: Room = try .init(gpa, io);
    defer r.deinit();
    var made = try r.plan(.{});
    defer made.deinit();

    try r.d.writeFile(io, .{ .sub_path = ".git/refs/heads/cut", .data = "0123" });
    try testing.expectError(error.MalformedRef, r.plan(.{}));
    try testing.expectEqualStrings("refs/heads/cut", r.unread.name());
    try testing.expectError(error.MalformedRef, r.delete(io, &made));
    // A ref whose commit is gone.
    try r.d.writeFile(io, .{ .sub_path = ".git/refs/heads/cut", .data = "0123456789012345678901234567890123456789\n" });
    try testing.expectError(error.ObjectNotFound, r.plan(.{}));
    try testing.expectEqualStrings("refs/heads/cut", r.unread.name());
    try r.d.deleteFile(io, ".git/refs/heads/cut");

    {
        // With a file of its own, git-lfs's settings are not looked for in
        // the index.
        try r.d.writeFile(io, .{ .sub_path = ".lfsconfig", .data = "" });
        const index = try r.d.readFileAlloc(io, ".git/index", gpa, .unlimited);
        defer gpa.free(index);
        try r.d.writeFile(io, .{ .sub_path = ".git/index", .data = index[0 .. index.len / 2] });
        if (r.plan(.{})) |plan| {
            var wrong = plan;
            wrong.deinit();
            return error.TestUnexpectedResult;
        } else |_| try testing.expectEqualStrings("index", r.unread.name());
        try r.d.writeFile(io, .{ .sub_path = ".git/index", .data = index });
    }

    // A remote that does not answer is not one that lacks the object.
    try r.fx.server.fail(.{ .route = .batch, .status = 400 });
    try testing.expectError(error.LfsBatchFailed, r.plan(.{}));
    try r.fx.server.fail(.{ .route = .batch, .status = 400 });
    try testing.expectError(error.LfsBatchFailed, r.delete(io, &made));
    try testing.expect(try r.has("old"));
    try r.expectFree(.{});
}

test "a store outside the repository is pruned only when the caller says so" {
    const gpa = testing.allocator;
    const io = testing.io;
    var r: Room = try .init(gpa, io);
    defer r.deinit();
    const outside = try r.fx.path("outside");
    defer gpa.free(outside);
    try r.fx.config(r.d, "lfs.storage", outside);
    // Not there yet: nothing to refuse, and nothing to delete.
    {
        var made = try r.plan(.{});
        defer made.deinit();
        try testing.expectEqual(0, made.objects.len);
    }
    try r.d.rename(".git/lfs", r.fx.tmp.dir, "outside", io);
    try testing.expectError(error.LfsStorageOutside, r.plan(.{}));
    try r.expectFree(.{ .outside_storage = .prune });
}

test "without asking the remote, what its branches here reach is on it" {
    const gpa = testing.allocator;
    const io = testing.io;
    var r: Room = try .init(gpa, io);
    defer r.deinit();
    r.fx.server.removeObject(&testlfs.sha256Hex("old"));
    try r.expectKept(.{ .pushed = .trust_remote_tracking_refs }, .not_on_remote, .head);
    try r.git(&.{ "update-ref", "refs/remotes/other/main", "HEAD" });
    try r.expectKept(.{ .pushed = .trust_remote_tracking_refs }, .not_on_remote, .head);
    try r.git(&.{ "update-ref", "refs/remotes/origin/main", "HEAD" });
    try r.expectFree(.{ .pushed = .trust_remote_tracking_refs });
}

test "a remote on this machine is looked into, and one with this very store has none of its own" {
    const gpa = testing.allocator;
    const io = testing.io;
    var r: Room = try .init(gpa, io);
    defer r.deinit();
    var remote = try r.fx.dir("near.git");
    defer remote.close(io);
    try r.fx.gitIn(remote, &.{ "init", "-q", "--bare" });
    const path = try r.fx.path("near.git");
    defer gpa.free(path);
    try r.fx.config(r.d, "remote.origin.url", path);
    try r.expectKept(.{}, .not_on_remote, .head);
    const own = try r.fx.path("work/.git/lfs");
    defer gpa.free(own);
    try r.fx.config(remote, "lfs.storage", own);
    try r.expectKept(.{}, .not_on_remote, .head);
    try r.git(&.{ "--git-dir", path, "config", "--unset", "lfs.storage" });
    const oid = testlfs.sha256Hex("old");
    const dir = try gpa.print("lfs/objects/{s}/{s}", .{ oid[0..2], oid[2..4] });
    defer gpa.free(dir);
    try remote.createDirPath(io, dir);
    const file = try gpa.print("{s}/{s}", .{ dir, &oid });
    defer gpa.free(file);
    try remote.writeFile(io, .{ .sub_path = file, .data = "old" });
    try r.expectFree(.{});
}
