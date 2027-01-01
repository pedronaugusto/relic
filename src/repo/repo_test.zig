//! The front door against the real git: a repository this creates is one git
//! uses, and a commit this writes is one git shows.

const builtin = @import("builtin");
const config_mod = @import("../config/config.zig");
const user_config = @import("../config/user_config.zig");
const std = @import("std");
const expect = @import("shakedown").expect;
const fs_mod = @import("../fs/fs.zig");
const shakedown = @import("shakedown");
const Io = std.Io;

const testgit = @import("../testing/git.zig");
const testing_io = @import("../testing/io.zig");
const hash = @import("../hash/hash.zig");
const object = @import("../object/object.zig");
const odb_mod = @import("../odb/odb.zig");
const refs_mod = @import("../refs/refs.zig");
const reftable_stack = @import("../refs/reftable/stack.zig");
const signing = @import("../object/signing.zig");
const repo_mod = @import("repo.zig");
const discover_directory = @import("../discover/directory.zig");
const worktree = @import("../checkout/checkout.zig");
const worktrees = @import("../checkout/worktrees.zig");
const order = @import("../text.zig").order;
const Oid = hash.Oid;

const fixture_who: object.Signature = .{
    .name = "Fixture",
    .email = "fixture@example.com",
    .when_secs = 1_700_000_000,
    .offset_minutes = 0,
};

test "peeling refuses an annotated tag chain beyond the limit" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var repo = try repo_mod.Repository.create(gpa, io, tmp.dir, .{ .default_branch = "main" });
    defer repo.deinit(io);

    const db = repo.objectDatabase();
    const blob = try db.write(io, .blob, "target\n");
    // 2048 tags, the most that are followed, and one more, in one pack.
    var chain: [2049]Oid = undefined;
    const filling = try db.beginPack(io, .{});
    {
        errdefer db.abortPack(io, filling);
        for (&chain, 0..) |*tag, i| {
            var name_buf: [32]u8 = undefined;
            const bytes = try object.Tag.build(gpa, .sha1, .{
                .target = if (i == 0) blob else chain[i - 1],
                .target_type = if (i == 0) .blob else .tag,
                .name = try std.mem.print(&name_buf, "tag-{d}", .{i}),
                .message = "nested\n",
            });
            defer gpa.free(bytes);
            tag.* = try db.writeInto(io, filling, .tag, bytes);
        }
    }
    _ = try db.finishPack(io, filling);

    try std.testing.expect((try db.peelTo(io, chain[2047], .any)).?.eql(blob));
    try expect.equal(null, try db.peelTo(io, chain[2047], .commit));
    try expect.failure(error.TagDepthExceeded, db.peelTo(io, chain[2048], .any));
}

test "a repository this creates is one git uses" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    try testgit.requireGit(gpa, io);
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var repo = try repo_mod.Repository.create(gpa, io, tmp.dir, .{ .default_branch = "main" });
    defer repo.deinit(io);
    try expect.equal(hash.Kind.sha1, repo.objectFormat());
    try std.testing.expect(!repo.isBare());

    var git: testgit.Repo = .{ .gpa = gpa, .tmp = tmp, .dir = tmp.dir };
    // The directory is this test's; `deinit` on the harness must not remove
    // it twice, so the harness is used only to run commands.
    const branch = try git.line(io, &.{ "symbolic-ref", "--short", "HEAD" });
    defer gpa.free(branch);
    try std.testing.expectEqualStrings("main", branch);
    try git.exec(io, &.{ "fsck", "--no-progress" });

    const status = try git.run(io, &.{ "status", "--porcelain" });
    defer gpa.free(status);
    try std.testing.expectEqualStrings("", status);
}

test "a whole commit cycle, and git agrees with every part of it" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    try testgit.requireGit(gpa, io);
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var repo = try repo_mod.Repository.create(gpa, io, tmp.dir, .{ .default_branch = "main" });
    defer repo.deinit(io);

    var git: testgit.Repo = .{ .gpa = gpa, .tmp = tmp, .dir = tmp.dir };
    try git.writeFile(io, "a.txt", "hello\n");
    try git.writeFile(io, "dir/b.txt", "nested\n");

    var index = try repo.openIndex(io);
    defer index.deinit();

    var state = try repo.loadWorktree(io, .{ .filters = .none });
    defer state.deinit(io);
    const wt_rules = state.rules();

    _ = try worktree.addAll(gpa, io, repo.workDirectory().?, .{ .index = &index, .db = repo.objectDatabase() }, .{ .rules = wt_rules, .programs = null });
    const tree = try worktree.writeTree(gpa, io, &index, repo.objectDatabase());
    try index.write(io, repo.gitDirectory(), "index", .{ .lock = repo.indexLock() });

    const commit = try repo.writeCommit(io, .{
        .tree = tree,
        .author = fixture_who,
        .committer = fixture_who,
        .message = "first commit\n",
    }, .{});

    var tx = repo.beginRefs(null);
    defer tx.deinit(io);
    try tx.update("refs/heads/main", .{ .direct = commit }, .must_not_exist);
    try tx.commit(io, .{
        .who = fixture_who,
        .message = "commit (initial): first commit",
        .policy = repo.reflogPolicy(),
    });

    var hex: [hash.max_hex_len]u8 = undefined;
    const commit_text = try gpa.dupe(u8, commit.hex(&hex));
    defer gpa.free(commit_text);

    const shown = try git.line(io, &.{ "rev-parse", "HEAD" });
    defer gpa.free(shown);
    try std.testing.expectEqualStrings(commit_text, shown);

    const status = try git.run(io, &.{ "status", "--porcelain" });
    defer gpa.free(status);
    try std.testing.expectEqualStrings("", status);

    const listed = try git.run(io, &.{ "ls-tree", "-r", "--name-only", "HEAD" });
    defer gpa.free(listed);
    try std.testing.expectEqualStrings("a.txt\ndir/b.txt\n", listed);

    // The reflog is there, for HEAD as well as for the branch.
    const head_log = try git.run(io, &.{ "reflog", "show", "HEAD" });
    defer gpa.free(head_log);
    try std.testing.expect(std.mem.find(u8, head_log, "commit (initial): first commit") != null);
    const branch_log = try git.run(io, &.{ "reflog", "show", "main" });
    defer gpa.free(branch_log);
    try std.testing.expect(std.mem.find(u8, branch_log, "commit (initial): first commit") != null);

    try git.exec(io, &.{ "fsck", "--no-progress", "--no-dangling" });

    // And reading back through the front door gives what was written.
    const resolved = (try repo.head(io)).?;
    defer gpa.free(resolved.name);
    try std.testing.expectEqualStrings("refs/heads/main", resolved.name);
    try std.testing.expect(resolved.oid.eql(commit));
    try std.testing.expect((try repo.headTree(io)).?.eql(tree));
}

test "a sha256 repository this creates is one git uses" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    try testgit.requireGit(gpa, io);
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var repo = repo_mod.Repository.create(gpa, io, tmp.dir, .{ .default_branch = "main", .object_format = .sha256 }) catch |err| switch (err) {
        else => return err,
    };
    defer repo.deinit(io);
    try expect.equal(hash.Kind.sha256, repo.objectFormat());

    var git: testgit.Repo = .{ .gpa = gpa, .tmp = tmp, .dir = tmp.dir };
    const format = git.line(io, &.{ "rev-parse", "--show-object-format" }) catch return error.SkipZigTest;
    defer gpa.free(format);
    try std.testing.expectEqualStrings("sha256", format);

    try git.writeFile(io, "a.txt", "hello\n");
    var index = try repo.openIndex(io);
    defer index.deinit();
    var state = try repo.loadWorktree(io, .{ .filters = .none });
    defer state.deinit(io);
    const wt_rules = state.rules();
    _ = try worktree.addAll(gpa, io, repo.workDirectory().?, .{ .index = &index, .db = repo.objectDatabase() }, .{ .rules = wt_rules, .programs = null });
    const tree = try worktree.writeTree(gpa, io, &index, repo.objectDatabase());
    try index.write(io, repo.gitDirectory(), "index", .{ .lock = repo.indexLock() });

    const commit = try repo.writeCommit(io, .{
        .tree = tree,
        .author = fixture_who,
        .committer = fixture_who,
        .message = "sha256\n",
    }, .{});
    var tx = repo.beginRefs(null);
    defer tx.deinit(io);
    try tx.update("refs/heads/main", .{ .direct = commit }, .any);
    try tx.commit(io, null);

    var hex: [hash.max_hex_len]u8 = undefined;
    const commit_text = try gpa.dupe(u8, commit.hex(&hex));
    defer gpa.free(commit_text);
    const shown = try git.line(io, &.{ "rev-parse", "HEAD" });
    defer gpa.free(shown);
    try std.testing.expectEqualStrings(commit_text, shown);
    try git.exec(io, &.{ "fsck", "--no-progress", "--no-dangling" });
}

test "discovery finds the repository from a subdirectory" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    try testgit.requireGit(gpa, io);
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    {
        var repo = try repo_mod.Repository.create(gpa, io, tmp.dir, .{ .default_branch = "main" });
        repo.deinit(io);
    }
    try tmp.dir.createDirPath(io, "a/b/c");
    var deep = try tmp.dir.openDir(io, "a/b/c", .{ .iterate = true });
    defer deep.close(io);

    var repo = try repo_mod.Repository.open(gpa, io, deep, .{});
    defer repo.deinit(io);
    try std.testing.expect(!repo.isBare());

    var shallow = try tmp.dir.openDir(io, "a", .{ .iterate = true });
    defer shallow.close(io);
    try expect.failure(
        error.NotARepository,
        repo_mod.Repository.open(gpa, io, shallow, .{ .discover = false }),
    );
}

test "an unknown ref storage and an unknown extension are refused by name" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    try testgit.requireGit(gpa, io);

    {
        var tmp = std.testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        {
            var repo = try repo_mod.Repository.create(gpa, io, tmp.dir, .{ .default_branch = "main" });
            repo.deinit(io);
        }
        try tmp.dir.writeFile(io, .{
            .sub_path = ".git/config",
            .data = "[core]\n\trepositoryformatversion = 1\n[extensions]\n\trefStorage = lmdb\n",
        });
        try expect.failure(
            error.UnsupportedRefStorage,
            repo_mod.Repository.open(gpa, io, tmp.dir, .{}),
        );
    }
    {
        var tmp = std.testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        {
            var repo = try repo_mod.Repository.create(gpa, io, tmp.dir, .{ .default_branch = "main" });
            repo.deinit(io);
        }
        try tmp.dir.writeFile(io, .{
            .sub_path = ".git/config",
            .data = "[core]\n\trepositoryformatversion = 1\n[extensions]\n\tsomethingNew = 1\n",
        });
        try expect.failure(
            error.UnsupportedExtension,
            repo_mod.Repository.open(gpa, io, tmp.dir, .{}),
        );
    }
    {
        var tmp = std.testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        {
            var repo = try repo_mod.Repository.create(gpa, io, tmp.dir, .{ .default_branch = "main" });
            repo.deinit(io);
        }
        try tmp.dir.writeFile(io, .{
            .sub_path = ".git/config",
            .data = "[core]\n\trepositoryformatversion = 9\n",
        });
        try expect.failure(
            error.UnsupportedRepositoryVersion,
            repo_mod.Repository.open(gpa, io, tmp.dir, .{}),
        );
    }
}

test "failed opens leave the full refused setting in caller-owned diagnostics" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    {
        var repo = try repo_mod.Repository.create(gpa, io, tmp.dir, .{ .default_branch = "main" });
        repo.deinit(io);
    }
    var diagnostic = repo_mod.Diagnostic.init(gpa);
    defer diagnostic.deinit();
    const long_name = "anextensionwhosenameislongerthantherepositorysoldsixtyfourbytebuffer";
    const cases = .{
        .{ "[core]\nrepositoryformatversion = 9\n", error.UnsupportedRepositoryVersion, "core.repositoryFormatVersion" },
        .{ "[core]\nrepositoryformatversion = 1\n[extensions]\nsomethingNew = true\n", error.UnsupportedExtension, "somethingnew" },
        .{ "[core]\nrepositoryformatversion = 1\n[extensions]\nrefStorage = lmdb\n", error.UnsupportedRefStorage, "extensions.refStorage" },
        .{ "[core]\nrepositoryformatversion = 1\n[extensions]\nobjectFormat = sha512\n", error.UnknownObjectFormat, "extensions.objectFormat" },
        .{ "[core]\nrepositoryformatversion = 1\n[extensions]\n" ++ long_name ++ " = true\n", error.UnsupportedExtension, long_name },
    };
    inline for (cases) |case| {
        try tmp.dir.writeFile(io, .{ .sub_path = ".git/config", .data = case[0] });
        try expect.failure(case[1], repo_mod.Repository.open(gpa, io, tmp.dir, .{ .diagnostics = &diagnostic }));
        try std.testing.expectEqualStrings(case[2], diagnostic.unsupported_setting);
    }
    try tmp.dir.createDir(io, "empty", .default_dir);
    var empty = try tmp.dir.openDir(io, "empty", .{});
    defer empty.close(io);
    try expect.failure(error.NotARepository, repo_mod.Repository.open(gpa, io, empty, .{ .discover = false, .diagnostics = &diagnostic }));
    try std.testing.expectEqualStrings("", diagnostic.unsupported_setting);
    try tmp.dir.writeFile(io, .{ .sub_path = ".git/config", .data = "[core]\nrepositoryformatversion = 0\n" });
    var repo = try repo_mod.Repository.open(gpa, io, tmp.dir, .{ .diagnostics = &diagnostic });
    defer repo.deinit(io);
    try std.testing.expectEqualStrings("", diagnostic.unsupported_setting);
}

test "a linked worktree is created, listed, opened, removed and pruned" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();

    try git.writeFile(io, "a.txt", "hello\n");
    try git.exec(io, &.{ "add", "-A" });
    try git.exec(io, &.{ "commit", "-q", "-m", "one" });
    const commit_text = try git.line(io, &.{ "rev-parse", "HEAD" });
    defer gpa.free(commit_text);
    const commit = try Oid.parse(.sha1, commit_text);
    const tree_text = try git.line(io, &.{ "rev-parse", "HEAD^{tree}" });
    defer gpa.free(tree_text);
    const tree = try Oid.parse(.sha1, tree_text);

    var repo = try repo_mod.Repository.open(gpa, io, git.dir, .{});
    defer repo.deinit(io);

    try git.dir.createDirPath(io, "trees/one");
    var dest = try git.dir.openDir(io, "trees/one", .{ .iterate = true });
    const input_name = try gpa.dupe(u8, "one");
    defer gpa.free(input_name);

    var added = try worktrees.add(gpa, io, repo.refStore(), .{ .name = input_name, .dest_dir = .of(dest) }, .{
        .detach_at = commit,
    });
    defer added.admin_dir.deinit(io);
    defer gpa.free(added.name);
    defer added.work_dir.deinit(io);
    dest.close(io);
    @memset(input_name, 'x');
    try std.testing.expectEqualStrings("one", added.name);
    try added.work_dir.borrow().*.access(io, ".git", .{});

    // git sees it, and says it is detached at the right commit.
    const listed = try git.run(io, &.{ "worktree", "list", "--porcelain" });
    defer gpa.free(listed);
    try std.testing.expect(std.mem.find(u8, listed, "trees/one") != null);
    try std.testing.expect(std.mem.find(u8, listed, commit_text) != null);
    try std.testing.expect(std.mem.find(u8, listed, "detached") != null);

    // And this sees it too.
    var ours = try repo.listWorktrees(io);
    defer ours.deinit();
    try expect.equal(@as(usize, 1), ours.entries.len);
    try std.testing.expectEqualStrings("one", ours.entries[0].name);
    try std.testing.expect(ours.entries[0].head.?.eql(commit));
    try std.testing.expect(!ours.entries[0].prunable);
    try std.testing.expect(!ours.entries[0].locked);

    // Opening the destination follows its `.git` file.
    {
        var linked = try repo_mod.Repository.open(gpa, io, added.work_dir.borrow().*, .{ .discover = false });
        defer linked.deinit(io);
        try std.testing.expect(linked.isLinkedWorktree());
        var linked_index = try linked.openIndex(io);
        defer linked_index.deinit();
        _ = try worktree.checkout(gpa, io, added.work_dir.borrow().*, .{ .index = &linked_index, .db = linked.objectDatabase(), .tree = tree, .mode = .replace_staged }, .{ .rules = .folder(null, null, .{ .without = &.{} }), .programs = null });
        try linked_index.write(io, linked.gitDirectory(), "index", .{ .lock = linked.indexLock() });
    }
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("hello\n", try added.work_dir.borrow().*.readFile(io, "a.txt", &buf));

    // git calls the linked worktree clean.
    const linked_status = try git.run(io, &.{ "-C", "trees/one", "status", "--porcelain" });
    defer gpa.free(linked_status);
    try std.testing.expectEqualStrings("", linked_status);

    // A lock stops a prune.
    try worktrees.lock(io, repo.commonDirectory(), "one", "busy\n");
    try git.dir.deleteTree(io, "trees/one");
    {
        var locked = try repo.listWorktrees(io);
        defer locked.deinit();
        try std.testing.expect(locked.entries[0].locked);
        try std.testing.expect(locked.entries[0].prunable);
    }
    var skipped = try repo.pruneWorktrees(io, .{});
    defer skipped.deinit();
    try expect.equal(@as(usize, 0), skipped.pruned.len);
    try expect.equal(@as(u32, 1), skipped.skipped_locked);

    try worktrees.unlock(io, repo.commonDirectory(), "one");
    var pruned = try repo.pruneWorktrees(io, .{});
    defer pruned.deinit();
    try expect.equal(@as(usize, 1), pruned.pruned.len);
    try expect.equal(worktrees.PruneReason.gone, pruned.pruned[0].reason);

    var after = try repo.listWorktrees(io);
    defer after.deinit();
    try expect.equal(@as(usize, 0), after.entries.len);
    const after_git = try git.run(io, &.{ "worktree", "list", "--porcelain" });
    defer gpa.free(after_git);
    try std.testing.expect(std.mem.find(u8, after_git, "trees/one") == null);
}

const io_test = std.testing.io;

/// Worktrees of every kind `worktree prune` judges: two whose trees are
/// gone, one with an old index and one with a recent one; a locked one
/// gone too; an entry that is a file, one with no `gitdir`, one with an
/// empty one; a second entry at the path of a live one; and the live one.
fn pruneFixture(git: *testgit.Repo, now: i64) !void {
    try git.writeFile(io_test, "a.txt", "a\n");
    try git.exec(io_test, &.{ "add", "a.txt" });
    try git.exec(io_test, &.{ "commit", "-qm", "one" });
    for ([_][]const u8{ "old", "recent", "held", "live" }) |name| {
        var path: [64]u8 = undefined;
        try git.exec(io_test, &.{ "worktree", "add", "-q", "--detach", try std.mem.print(&path, "trees/{s}", .{name}) });
    }
    try git.exec(io_test, &.{ "worktree", "lock", "trees/held" });
    for ([_][]const u8{ "old", "recent", "held" }) |name| {
        var path: [64]u8 = undefined;
        try git.dir.deleteTree(io_test, try std.mem.print(&path, "trees/{s}", .{name}));
    }
    const day = std.time.s_per_day;
    for ([_]struct { []const u8, i64 }{ .{ "old", now - 10 * day }, .{ "recent", now - day } }) |aged| {
        var path: [64]u8 = undefined;
        try fs_mod.setTimestamps(io_test, git.dir, try std.mem.print(&path, ".git/worktrees/{s}/index", .{aged[0]}), .{ .modify_timestamp = .{ .new = .fromNanoseconds(@as(i96, aged[1]) * std.time.ns_per_s) } });
    }
    try git.writeFile(io_test, ".git/worktrees/a-file", "");
    try git.dir.createDirPath(io_test, ".git/worktrees/no-gitdir");
    try git.dir.createDirPath(io_test, ".git/worktrees/empty-gitdir");
    try git.writeFile(io_test, ".git/worktrees/empty-gitdir/gitdir", "\n");
    // `zz-twin` sorts after `live`, so it is the duplicate.
    try git.dir.createDirPath(io_test, ".git/worktrees/zz-twin");
    const live_gitdir = try git.readFile(io_test, ".git/worktrees/live/gitdir");
    defer std.testing.allocator.free(live_gitdir);
    try git.writeFile(io_test, ".git/worktrees/zz-twin/gitdir", live_gitdir);
}

/// What `worktrees/` holds, one name a line, or `(none)`.
fn worktreeIds(git: *testgit.Repo) ![]u8 {
    const gpa = std.testing.allocator;
    var names: std.ArrayList([]const u8) = .empty;
    defer {
        for (names.items) |n| gpa.free(n);
        names.deinit(gpa);
    }
    var dir = git.dir.openDir(io_test, ".git/worktrees", .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return gpa.dupe(u8, "(none)\n"),
        else => |e| return e,
    };
    defer dir.close(io_test);
    var it = dir.iterate();
    while (try it.next(io_test)) |entry| try names.append(gpa, try gpa.dupe(u8, entry.name));
    order.bytes([]const u8, names.items);
    var out: std.ArrayList(u8) = .empty;
    for (names.items) |n| try out.print(gpa, "{s}\n", .{n});
    return out.toOwnedSlice(gpa);
}

test "worktree prune takes away what git's takes, --expire and -n included" {
    const gpa = std.testing.allocator;
    const now = std.Io.Clock.real.now(io_test).toSeconds();
    const week = 7 * std.time.s_per_day;
    var expire_arg: [32]u8 = undefined;
    const cases = [_]struct { args: []const []const u8, options: worktrees.PruneOptions }{
        .{ .args = &.{}, .options = .{} },
        .{ .args = &.{ "--expire", try std.mem.print(&expire_arg, "@{d}", .{now - week}) }, .options = .{ .expire = .fromRaw(now - week) } },
        .{ .args = &.{"-n"}, .options = .{ .dry_run = true } },
    };
    for (cases, 0..) |case, n| {
        var theirs = try testgit.Repo.init(gpa, io_test, &.{});
        defer theirs.deinit();
        var ours = try testgit.Repo.init(gpa, io_test, &.{});
        defer ours.deinit();
        try pruneFixture(&theirs, now);
        try pruneFixture(&ours, now);
        var args: std.ArrayList([]const u8) = .empty;
        defer args.deinit(gpa);
        try args.appendSlice(gpa, &.{ "worktree", "prune" });
        try args.appendSlice(gpa, case.args);
        try theirs.exec(io_test, args.items);
        var repo = try repo_mod.Repository.open(gpa, io_test, ours.dir, .{});
        defer repo.deinit(io_test);
        var outcome = try repo.pruneWorktrees(io_test, case.options);
        defer outcome.deinit();
        const expected = try worktreeIds(&theirs);
        defer gpa.free(expected);
        const actual = try worktreeIds(&ours);
        defer gpa.free(actual);
        std.testing.expectEqualStrings(expected, actual) catch |err| {
            std.debug.print("worktree prune case {d}\n", .{n});
            return err;
        };
        try expect.equal(@as(u32, 1), outcome.skipped_locked);
    }
}

test "worktree remove takes the tree and the admin directory with it" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();

    try git.writeFile(io, "a.txt", "hello\n");
    try git.exec(io, &.{ "add", "-A" });
    try git.exec(io, &.{ "commit", "-q", "-m", "one" });
    const commit_text = try git.line(io, &.{ "rev-parse", "HEAD" });
    defer gpa.free(commit_text);

    var repo = try repo_mod.Repository.open(gpa, io, git.dir, .{});
    defer repo.deinit(io);

    try git.dir.createDirPath(io, "trees/two");
    var dest = try git.dir.openDir(io, "trees/two", .{ .iterate = true });
    var added = try worktrees.add(gpa, io, repo.refStore(), .{ .name = "two", .dest_dir = .of(dest) }, .{
        .detach_at = try Oid.parse(.sha1, commit_text),
    });
    added.admin_dir.deinit(io);
    gpa.free(added.name);
    added.work_dir.deinit(io);
    dest.close(io);

    try worktrees.remove(gpa, io, repo.commonDirectory(), "two", .{});
    try expect.failure(error.FileNotFound, git.dir.access(io, "trees/two", .{}));
    const listed = try git.run(io, &.{ "worktree", "list", "--porcelain" });
    defer gpa.free(listed);
    try std.testing.expect(std.mem.find(u8, listed, "trees/two") == null);
}

test "a worktree git added with relative paths lists and removes, and remove touches only a tree that points back" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    // `worktree.useRelativePaths` came in 2.48.
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    try git.writeFile(io, "a.txt", "hello\n");
    try git.exec(io, &.{ "add", "-A" });
    try git.exec(io, &.{ "commit", "-q", "-m", "one" });
    try git.exec(io, &.{ "-c", "worktree.useRelativePaths=true", "worktree", "add", "-q", "linked" });
    try git.exec(io, &.{ "worktree", "add", "-q", "other" });

    var repo = try repo_mod.Repository.open(gpa, io, git.dir, .{});
    defer repo.deinit(io);
    {
        var listing = try repo.listWorktrees(io);
        defer listing.deinit();
        const linked = listing.find("linked").?;
        try std.testing.expect(!linked.prunable);
        try std.testing.expectEqualStrings("linked", linked.branch.?);
        var real_buf: [4096]u8 = undefined;
        const len = try git.dir.realPath(io, &real_buf);
        if (builtin.target.os.tag == .windows) std.mem.replaceScalar(u8, real_buf[0..len], '\\', '/');
        const want = try gpa.print("{s}/linked", .{real_buf[0..len]});
        defer gpa.free(want);
        try std.testing.expectEqualStrings(want, linked.path);
    }

    // A `gitdir` file pointed at a tree that is not this worktree's: the
    // tree stays, as git's validation keeps it.
    try git.writeFile(io, "victim/keep", "mine\n");
    var other_admin = try git.dir.openDir(io, ".git/worktrees/other", .{});
    try other_admin.writeFile(io, .{ .sub_path = "gitdir", .data = "../../../victim/.git\n" });
    other_admin.close(io);
    try expect.failure(error.CorruptWorktree, worktrees.remove(gpa, io, repo.commonDirectory(), "other", .{}));
    try git.dir.access(io, "victim/keep", .{});

    try worktrees.remove(gpa, io, repo.commonDirectory(), "linked", .{});
    try expect.failure(error.FileNotFound, git.dir.access(io, "linked", .{}));
    const listed = try git.run(io, &.{ "worktree", "list", "--porcelain" });
    defer gpa.free(listed);
    try std.testing.expect(std.mem.find(u8, listed, "/linked\n") == null);
}

test "worktree add refuses a destination with something in it and a branch git would not name" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    var repo = try repo_mod.Repository.open(gpa, io, git.dir, .{});
    defer repo.deinit(io);
    try git.writeFile(io, "full/.git", "gitdir: elsewhere\n");
    var full = try git.dir.openDir(io, "full", .{ .iterate = true });
    defer full.close(io);
    try expect.failure(error.DestinationNotEmpty, worktrees.add(gpa, io, repo.refStore(), .{ .name = "full", .dest_dir = .of(full) }, .{ .branch = "main" }));
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("gitdir: elsewhere\n", try full.readFile(io, ".git", &buf));

    try git.dir.createDirPath(io, "empty");
    var empty = try git.dir.openDir(io, "empty", .{ .iterate = true });
    defer empty.close(io);
    for ([_][]const u8{ "a\nb", "a..b", "bad.lock" }) |branch| {
        try expect.failure(error.InvalidBranchName, worktrees.add(gpa, io, repo.refStore(), .{ .name = "empty", .dest_dir = .of(empty) }, .{ .branch = branch }));
    }
}

test "the repository's format is its own config file's alone, as git reads it" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    try git.writeFile(io, "f", "x\n");
    try git.exec(io, &.{ "add", "f" });
    try git.exec(io, &.{ "commit", "-q", "-m", "one" });

    // A `-c` naming another version: git goes on, and so does this.
    try git.exec(io, &.{ "-c", "core.repositoryformatversion=7", "status", "--porcelain" });
    {
        var repo = try repo_mod.Repository.open(gpa, io, git.dir, .{ .user_config = .{ .command = &.{"core.repositoryformatversion=7"} } });
        repo.deinit(io);
    }
    // An include naming a version and an extension git does not know.
    var git_dir = try git.gitDir(io);
    defer git_dir.close(io);
    try git_dir.writeFile(io, .{ .sub_path = "inc", .data = "[core]\n\trepositoryformatversion = 1\n[extensions]\n\tbogus = true\n" });
    try git.exec(io, &.{ "config", "include.path", "inc" });
    try git.exec(io, &.{ "status", "--porcelain" });
    {
        var repo = try repo_mod.Repository.open(gpa, io, git.dir, .{});
        repo.deinit(io);
    }
    // A global file naming another hash names nothing about this one.
    try git.writeFile(io, "global.config", "[extensions]\n\tobjectFormat = sha256\n");
    {
        var repo = try repo_mod.Repository.open(gpa, io, git.dir, .{ .user_config = .{ .global = .{ .dir = .of(git.dir), .sub_path = "global.config" } } });
        defer repo.deinit(io);
        try expect.equal(hash.Kind.sha1, repo.objectFormat());
    }
    // A v1-only extension at version 0 is refused, as git refuses it.
    try git.exec(io, &.{ "config", "--unset", "include.path" });
    try git.exec(io, &.{ "config", "extensions.objectFormat", "sha1" });
    var said = try git.capture(io, &.{ "status", "--porcelain" });
    defer said.deinit(gpa);
    try std.testing.expect(said.code != 0);
    try expect.failure(error.UnsupportedExtension, repo_mod.Repository.open(gpa, io, git.dir, .{}));
}

test "discovery stops at a damaged .git file, passes over a .git that is no repository, and keeps below a ceiling, as git's does" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    git.report_failures = false;
    // A `.git` file that is no gitfile, or names no repository: git dies
    // rather than take the repository above for this one's.
    for ([_][]const u8{ "garbage\n", "gitdir:nospace\n", "gitdir: nowhere\n", "gitdir: .\n", "gitdir: \n" }) |text| {
        try git.writeFile(io, "sub/.git", text);
        try git.dir.createDirPath(io, "sub/inner");
        try expect.failure(error.GitFailed, git.run(io, &.{ "-C", "sub/inner", "rev-parse", "--git-dir" }));
        var inner = try git.dir.openDir(io, "sub/inner", .{});
        defer inner.close(io);
        try expect.failure(error.BrokenGitFile, repo_mod.Repository.open(gpa, io, inner, .{}));
    }
    try git.dir.deleteTree(io, "sub");

    // An empty `.git` directory is no repository, and the walk goes on.
    try git.dir.createDirPath(io, "other/.git");
    const theirs = try git.line(io, &.{ "-C", "other", "rev-parse", "--show-toplevel" });
    defer gpa.free(theirs);
    {
        var other = try git.dir.openDir(io, "other", .{});
        defer other.close(io);
        var repo = try repo_mod.Repository.open(gpa, io, other, .{});
        defer repo.deinit(io);
        var ours_buf: [4096]u8 = undefined;
        const len = try repo.workDirectory().?.realPath(io, &ours_buf);
        if (builtin.target.os.tag == .windows) std.mem.replaceScalar(u8, ours_buf[0..len], '\\', '/');
        try std.testing.expectEqualStrings(theirs, ours_buf[0..len]);
    }

    // A ceiling between the start and the repository: neither finds it.
    try git.dir.createDirPath(io, "a/b");
    var a_dir = try git.dir.openDir(io, "a", .{});
    defer a_dir.close(io);
    const ceiling = try a_dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(ceiling);
    if (builtin.target.os.tag == .windows) std.mem.replaceScalar(u8, ceiling, '\\', '/');
    try git.isolated.?.put("GIT_CEILING_DIRECTORIES", ceiling);
    try expect.failure(error.GitFailed, git.run(io, &.{ "-C", "a/b", "rev-parse", "--git-dir" }));
    var b_dir = try git.dir.openDir(io, "a/b", .{});
    defer b_dir.close(io);
    try expect.failure(error.NotARepository, repo_mod.Repository.open(gpa, io, b_dir, .{ .ceiling_directories = &.{ceiling} }));
    // Without the ceiling the walk finds it.
    var from_a = try repo_mod.Repository.open(gpa, io, b_dir, .{});
    from_a.deinit(io);
}

test "an includeIf gitdir:./ starts from the including file's directory, and -c include.path is followed, as git does both" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    try testgit.requireGit(gpa, io);
    var home = std.testing.tmpDir(.{ .iterate = true });
    defer home.cleanup();
    const home_path = try home.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(home_path);
    try home.dir.createDirPath(io, "work/repo");
    try home.dir.writeFile(io, .{ .sub_path = ".gitconfig", .data = "[includeIf \"gitdir:./work/\"]\n\tpath = inc\n" });
    try home.dir.writeFile(io, .{ .sub_path = "inc", .data = "[probe]\n\tv = yes\n" });
    try home.dir.writeFile(io, .{ .sub_path = "cmd.inc", .data = "[probe]\n\tw = fromcmd\n" });
    var work = try home.dir.openDir(io, "work/repo", .{});
    defer work.close(io);
    {
        var init = try repo_mod.Repository.create(gpa, io, work, .{ .default_branch = "main" });
        init.deinit(io);
    }
    var environ = try testgit.isolatedEnviron(gpa, home_path);
    defer environ.deinit();
    const cmd_inc = try gpa.print("include.path={s}/cmd.inc", .{home_path});
    defer gpa.free(cmd_inc);
    const said = try testgit.run(gpa, io, .{
        .argv = &.{ testgit.program(), "-c", cmd_inc, "config", "--get-regexp", "^probe\\." },
        .cwd = .{ .dir = work },
        .environ_map = &environ,
    });
    defer gpa.free(said.stdout);
    defer gpa.free(said.stderr);
    try testgit.expectEnd(said.term, said.stderr, &.{0});
    try std.testing.expectEqualStrings("probe.v yes\nprobe.w fromcmd\n", said.stdout);

    var repo = try repo_mod.Repository.open(gpa, io, work, .{
        .user_config = .{ .global = .{ .dir = .of(home.dir), .sub_path = ".gitconfig" }, .home = home_path, .command = &.{cmd_inc} },
        .ownership = .trust,
    });
    defer repo.deinit(io);
    try std.testing.expectEqualStrings("yes", repo.configuration().get("probe.v").?);
    try std.testing.expectEqualStrings("fromcmd", repo.configuration().get("probe.w").?);
}

test "includeIf gitdir: and onbranch: globs hold where git's wildmatch says they do" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    try testgit.requireGit(gpa, io);
    var home = std.testing.tmpDir(.{ .iterate = true });
    defer home.cleanup();
    const home_path = try home.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(home_path);
    try home.dir.createDirPath(io, "work/repo");
    const conditions = [_][]const u8{
        "gitdir:**/wo*k/repo/",
        "gitdir:**/w?rk/r[e]po/.git",
        "gitdir/i:**/WORK/REPO/",
        "gitdir:**/wo**rk/",
        "gitdir:**/w[!x]rk/repo/",
        "gitdir:**/no*match/",
        // WM_CASEFOLD compares a bracket member unfolded: git holds this
        // condition false.
        "gitdir/i:**/[W]ORK/repo/",
        "onbranch:ma*",
        "onbranch:**/x",
    };
    var config: std.ArrayList(u8) = .empty;
    defer config.deinit(gpa);
    for (conditions, 0..) |condition, i| {
        try config.print(gpa, "[includeIf \"{s}\"]\n\tpath = inc{d}\n", .{ condition, i });
        var name_buf: [16]u8 = undefined;
        var text_buf: [64]u8 = undefined;
        try home.dir.writeFile(io, .{
            .sub_path = try std.mem.print(&name_buf, "inc{d}", .{i}),
            .data = try std.mem.print(&text_buf, "[probe]\n\tc{d} = yes\n", .{i}),
        });
    }
    try home.dir.writeFile(io, .{ .sub_path = ".gitconfig", .data = config.items });
    var work = try home.dir.openDir(io, "work/repo", .{});
    defer work.close(io);
    {
        var init = try repo_mod.Repository.create(gpa, io, work, .{ .default_branch = "main" });
        init.deinit(io);
    }
    var environ = try testgit.isolatedEnviron(gpa, home_path);
    defer environ.deinit();
    const said = try testgit.run(gpa, io, .{
        .argv = &.{ testgit.program(), "config", "--get-regexp", "^probe\\." },
        .cwd = .{ .dir = work },
        .environ_map = &environ,
    });
    defer gpa.free(said.stdout);
    defer gpa.free(said.stderr);
    try testgit.expectEnd(said.term, said.stderr, &.{0});

    var repo = try repo_mod.Repository.open(gpa, io, work, .{
        .user_config = .{ .global = .{ .dir = .of(home.dir), .sub_path = ".gitconfig" }, .home = home_path },
        .ownership = .trust,
    });
    defer repo.deinit(io);
    var ours: std.ArrayList(u8) = .empty;
    defer ours.deinit(gpa);
    for (0..conditions.len) |i| {
        var key_buf: [16]u8 = undefined;
        const key = try std.mem.print(&key_buf, "probe.c{d}", .{i});
        if (repo.configuration().get(key)) |v| try ours.print(gpa, "{s} {s}\n", .{ key, v });
    }
    try std.testing.expectEqualStrings(said.stdout, ours.items);
    try std.testing.expectEqualStrings("probe.c0 yes\nprobe.c1 yes\nprobe.c2 yes\nprobe.c3 yes\nprobe.c4 yes\nprobe.c7 yes\n", ours.items);
}

test "a config refresh keeps only its own refused setting" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var repo = try repo_mod.Repository.create(gpa, io, tmp.dir, .{ .default_branch = "main" });
    defer repo.deinit(io);
    var diagnostic = repo_mod.Diagnostic.init(gpa);
    defer diagnostic.deinit();
    try repo.gitDirectory().writeFile(io, .{ .sub_path = "config", .data = "[core]\nrepositoryformatversion = 1\n[extensions]\nsomethingNew = true\n" });
    try expect.failure(error.UnsupportedExtension, repo.refreshConfig(io, .{ .diagnostics = &diagnostic }));
    try std.testing.expectEqualStrings("somethingnew", diagnostic.unsupported_setting);
    try repo.gitDirectory().writeFile(io, .{ .sub_path = "config", .data = "[core]\nrepositoryformatversion = 0\n" });
    try std.testing.expect(try repo.refreshConfig(io, .{ .diagnostics = &diagnostic }));
    try std.testing.expectEqualStrings("", diagnostic.unsupported_setting);
    try std.testing.expect(!try repo.refreshConfig(io, .{ .diagnostics = &diagnostic }));
    try std.testing.expectEqualStrings("", diagnostic.unsupported_setting);
    try repo.gitDirectory().writeFile(io, .{ .sub_path = "config", .data = "[core]\nrepositoryformatversion = 1\n[extensions]\nobjectformat = sha256\n" });
    try expect.failure(error.ObjectFormatChanged, repo.refreshConfig(io, .{ .diagnostics = &diagnostic }));
    try std.testing.expectEqualStrings("extensions.objectFormat", diagnostic.unsupported_setting);
}

test "opening uses the format validated before worktree settings are read" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    {
        var repo = try repo_mod.Repository.create(gpa, io, tmp.dir, .{ .default_branch = "main", .ref_format = .reftable });
        repo.deinit(io);
    }
    try tmp.dir.writeFile(io, .{
        .sub_path = ".git/config",
        .data = "[core]\nrepositoryformatversion = 1\n[extensions]\nrefStorage = reftable\nworktreeConfig = true\n",
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = ".git/config.worktree",
        .data = "[core]\nrepositoryformatversion = 0\n[extensions]\nrefStorage = files\n",
    });
    var opened = try repo_mod.Repository.open(gpa, io, tmp.dir, .{});
    defer opened.deinit(io);
    try expect.equal(refs_mod.Format.reftable, opened.refStore().refFormat());
    try opened.editConfig(io, &.{.{ .name = "fixture.edited", .value = "shared" }}, .{});
    try std.testing.expectEqualStrings("shared", opened.configuration().get("fixture.edited").?);
    try expect.equal(refs_mod.Format.reftable, opened.refStore().refFormat());
    try expect.failure(error.FormatEditInMemory, opened.editConfig(io, &.{.{ .name = "extensions.refstorage", .value = "files" }}, .{}));
    const before = try tmp.dir.readFileAlloc(io, ".git/config", gpa, .limited(4096));
    defer gpa.free(before);
    try expect.failure(error.RefStorageChanged, opened.writeConfig(io, .local, &.{.{ .set = .{ .name = "extensions.refstorage", .value = "files" } }}, .{}));
    const after = try tmp.dir.readFileAlloc(io, ".git/config", gpa, .limited(4096));
    defer gpa.free(after);
    try std.testing.expectEqualStrings(before, after);
    try expect.failure(error.FileNotFound, tmp.dir.access(io, ".git/config.lock", .{}));
}

test "opening refuses a repository version that is not an integer" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    {
        var repo = try repo_mod.Repository.create(gpa, io, tmp.dir, .{ .default_branch = "main" });
        repo.deinit(io);
    }
    try tmp.dir.writeFile(io, .{ .sub_path = ".git/config", .data = "[core]\nrepositoryformatversion = invalid\n" });
    if (repo_mod.Repository.open(gpa, io, tmp.dir, .{})) |repository| {
        var opened = repository;
        opened.deinit(io);
        return error.TestUnexpectedResult;
    } else |err| {
        try expect.equal(error.NotAnInteger, err);
    }
}

test "a refresh preserves a refused extension beyond sixty-four bytes" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var diagnostic = repo_mod.Diagnostic.init(gpa);
    defer diagnostic.deinit();
    const name = "anextensionwhosenameislongerthantherepositorysoldsixtyfourbytebufferandkeepsgoing";
    {
        var repo = try repo_mod.Repository.create(gpa, io, tmp.dir, .{ .default_branch = "main" });
        defer repo.deinit(io);
        try repo.gitDirectory().writeFile(io, .{ .sub_path = "config", .data = "[core]\nrepositoryformatversion = 1\n[extensions]\n" ++ name ++ " = true\n" });
        try expect.failure(error.UnsupportedExtension, repo.refreshConfig(io, .{ .diagnostics = &diagnostic }));
    }
    try std.testing.expectEqualStrings(name, diagnostic.unsupported_setting);
}

test "a signing write keeps only its own refused setting" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var repo = try repo_mod.Repository.create(gpa, io, tmp.dir, .{ .default_branch = "main" });
    defer repo.deinit(io);
    var diagnostic = repo_mod.Diagnostic.init(gpa);
    defer diagnostic.deinit();
    try repo.editConfig(io, &.{.{ .name = "tag.gpgSign", .value = "true" }}, .{});
    const fields: object.Tag.Fields = .{
        .target = hash.Hasher.object(.sha1, "tree", ""),
        .target_type = .tree,
        .name = "t",
        .message = "m",
    };
    try expect.failure(error.SigningRequiresPrograms, repo.writeTag(io, fields, .{ .diagnostics = &diagnostic }));
    try std.testing.expectEqualStrings("tag.gpgSign", diagnostic.unsupported_setting);
    _ = try repo.writeTag(io, fields, .{ .signing = .{ .sign = .never, .programs = null }, .diagnostics = &diagnostic });
    try std.testing.expectEqualStrings("", diagnostic.unsupported_setting);
    try expect.failure(error.SigningRequiresPrograms, repo.writeTag(io, fields, .{ .diagnostics = &diagnostic }));
    try expect.failure(error.SigningRequiresPrograms, repo.writeTag(io, fields, .{ .signing = .{ .sign = .always, .programs = null }, .diagnostics = &diagnostic }));
    try std.testing.expectEqualStrings("", diagnostic.unsupported_setting);
    try expect.failure(error.SigningRequiresPrograms, repo.writeTag(io, fields, .{ .diagnostics = &diagnostic }));
    var invalid = fields;
    invalid.target = hash.Hasher.object(.sha256, "tree", "");
    try expect.failure(error.MixedHashKinds, repo.writeTag(io, invalid, .{ .signing = .{ .sign = .never, .programs = null }, .diagnostics = &diagnostic }));
    try std.testing.expectEqualStrings("", diagnostic.unsupported_setting);
}

test "a refusal preserves the diagnostic allocator's resource failure" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var repo = try repo_mod.Repository.create(gpa, io, tmp.dir, .{ .default_branch = "main" });
    defer repo.deinit(io);
    var failing = std.testing.FailingAllocator.init(gpa, .{ .fail_index = 0 });
    var diagnostic = repo_mod.Diagnostic.init(failing.allocator());
    defer diagnostic.deinit();
    try repo.gitDirectory().writeFile(io, .{ .sub_path = "config", .data = "[core]\nrepositoryformatversion = 9\n" });
    try expect.failure(error.OutOfMemory, repo.refreshConfig(io, .{ .diagnostics = &diagnostic }));
    try std.testing.expectEqualStrings("", diagnostic.unsupported_setting);
    try expect.equal(@as(c_int, 0), try repo.configuration().getInt(c_int, "core.repositoryformatversion", -1));
    try expect.failure(error.UnsupportedRepositoryVersion, repo.refreshConfig(io, .{}));
    try repo.editConfig(io, &.{.{ .name = "tag.gpgSign", .value = "true" }}, .{});
    const fields: object.Tag.Fields = .{
        .target = hash.Hasher.object(.sha1, "tree", ""),
        .target_type = .tree,
        .name = "t",
        .message = "m",
    };
    try expect.failure(error.OutOfMemory, repo.writeTag(io, fields, .{ .diagnostics = &diagnostic }));
    try expect.failure(error.SigningRequiresPrograms, repo.writeTag(io, fields, .{ .diagnostics = null }));
    try std.testing.expectEqualStrings("", diagnostic.unsupported_setting);
}

test "a refresh changing the ref backend requires reopening and keeps the old state" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    for ([_]refs_mod.Format{ .files, .reftable }) |format| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var repo = try repo_mod.Repository.create(gpa, io, tmp.dir, .{ .default_branch = "main", .ref_format = format });
        defer repo.deinit(io);
        var diagnostic = repo_mod.Diagnostic.init(gpa);
        defer diagnostic.deinit();
        const cache = repo.refStore().state.cache;
        const replacement = if (format == .files)
            "[core]\nrepositoryformatversion = 1\n[extensions]\nrefStorage = reftable\n[user]\nname = changed\n"
        else
            "[core]\nrepositoryformatversion = 1\n[extensions]\nrefStorage = files\n[user]\nname = changed\n";
        try repo.gitDirectory().writeFile(io, .{ .sub_path = "config", .data = replacement });
        try expect.failure(error.RefStorageChanged, repo.refreshConfig(io, .{ .diagnostics = &diagnostic }));
        try std.testing.expectEqualStrings("extensions.refStorage", diagnostic.unsupported_setting);
        try expect.equal(format, repo.refStore().refFormat());
        try expect.equal(cache, repo.refStore().state.cache);
        try std.testing.expect(repo.configuration().get("user.name") == null);
        // A refused refresh did not acknowledge the new file.
        try expect.failure(error.RefStorageChanged, repo.refreshConfig(io, .{}));
        const restored = if (format == .files)
            "[core]\nrepositoryformatversion = 1\n[extensions]\nrefStorage = files\n[user]\nname = accepted\n"
        else
            "[core]\nrepositoryformatversion = 1\n[extensions]\nrefStorage = reftable\n[user]\nname = accepted\n";
        try repo.gitDirectory().writeFile(io, .{ .sub_path = "config", .data = restored });
        try std.testing.expect(try repo.refreshConfig(io, .{ .diagnostics = &diagnostic }));
        try std.testing.expectEqualStrings("", diagnostic.unsupported_setting);
        try std.testing.expectEqualStrings("accepted", repo.configuration().get("user.name").?);
        try expect.equal(cache, repo.refStore().state.cache);
    }
}

test "a signing refusal names the tag setting that required it" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var repo = try repo_mod.Repository.create(gpa, io, tmp.dir, .{ .default_branch = "main" });
    defer repo.deinit(io);
    var diagnostic = repo_mod.Diagnostic.init(gpa);
    defer diagnostic.deinit();
    try repo.editConfig(io, &.{.{ .name = "tag.forceSignAnnotated", .value = "true" }}, .{});
    try expect.failure(error.SigningRequiresPrograms, repo.writeTag(io, .{
        .target = hash.Hasher.object(.sha1, "tree", ""),
        .target_type = .tree,
        .name = "t",
        .message = "m",
    }, .{ .diagnostics = &diagnostic }));
    try std.testing.expectEqualStrings("tag.forceSignAnnotated", diagnostic.unsupported_setting);
}

test "a refresh updates reftable write settings together with the configuration" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var repo = try repo_mod.Repository.create(gpa, io, tmp.dir, .{ .default_branch = "main", .ref_format = .reftable });
    defer repo.deinit(io);
    const cache = repo.refStore().state.cache;
    const prefix = "[core]\nrepositoryformatversion = 1\n[extensions]\nrefStorage = reftable\n[reftable]\n";
    try repo.gitDirectory().writeFile(io, .{ .sub_path = "config", .data = prefix ++
        "blockSize = 8192\nrestartInterval = 32\nindexObjects = false\ngeometricFactor = 4\nlockTimeout = 0\n" });
    try std.testing.expect(try repo.refreshConfig(io, .{}));
    const options = repo.refStore().reftableOptions();
    try expect.equal(@as(u32, 8192), options.write.block_size);
    try expect.equal(@as(u16, 32), options.write.restart_interval);
    try std.testing.expect(!options.write.index_objects);
    try expect.equal(@as(u8, 4), options.geometric_factor);
    try expect.equal(fs_mod.OnContention.fail, options.lock);
    try expect.equal(cache, repo.refStore().state.cache);
    try repo.gitDirectory().writeFile(io, .{ .sub_path = "config", .data = prefix ++ "blockSize = invalid\n" });
    try expect.failure(error.NotAnInteger, repo.refreshConfig(io, .{}));
    try std.testing.expectEqualDeep(options, repo.refStore().reftableOptions());
    try std.testing.expectEqualStrings("8192", repo.configuration().get("reftable.blocksize").?);
    try repo.gitDirectory().writeFile(io, .{ .sub_path = "config", .data = prefix ++ "lockTimeout = 200\n" });
    try std.testing.expect(try repo.refreshConfig(io, .{}));
    try std.testing.expectEqualDeep(reftable_stack.Options{ .lock = .{ .wait = .fromMilliseconds(200) } }, repo.refStore().reftableOptions());
    try expect.equal(cache, repo.refStore().state.cache);
}

test "a reftable HEAD read failure does not become a detached branch" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    for ([_]hash.Kind{ .sha1, .sha256 }) |kind| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var repo = try repo_mod.Repository.create(gpa, io, tmp.dir, .{ .default_branch = "main", .object_format = kind, .ref_format = .reftable });
        defer repo.deinit(io);
        try std.testing.expectEqualStrings("main", repo.configuration().context.branch.?);
        const before = try repo.gitDirectory().readFileAlloc(io, "reftable/tables.list", gpa, .limited(4096));
        defer gpa.free(before);
        const cases = .{
            .{ "not a table\n", error.MalformedTablesList },
            .{ "missing.ref\n", error.ReftableMissing },
        };
        inline for (cases) |case| {
            try repo.gitDirectory().writeFile(io, .{ .sub_path = "reftable/tables.list", .data = case[0] });
            try expect.failure(case[1], repo.refreshConfig(io, .{}));
            try std.testing.expectEqualStrings("main", repo.configuration().context.branch.?);
            if (repo_mod.Repository.open(gpa, io, tmp.dir, .{})) |opened| {
                var unexpected = opened;
                unexpected.deinit(io);
                return error.TestExpectedError;
            } else |err| {
                try expect.equal(case[1], err);
            }
        }
        try repo.gitDirectory().writeFile(io, .{ .sub_path = "reftable/tables.list", .data = before });
        try std.testing.expect(!try repo.refreshConfig(io, .{}));
        try std.testing.expectEqualStrings("main", repo.configuration().context.branch.?);
    }
}

test "a malformed signing policy is refused before an unsigned object is written" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    inline for (.{ "commit.gpgSign", "tag.gpgSign", "tag.forceSignAnnotated" }) |setting| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var repo = try repo_mod.Repository.create(gpa, io, tmp.dir, .{ .default_branch = "main" });
        defer repo.deinit(io);
        var diagnostic = repo_mod.Diagnostic.init(gpa);
        defer diagnostic.deinit();
        try repo.editConfig(io, &.{.{ .name = setting, .value = "maybe" }}, .{});
        const tree = hash.Hasher.object(.sha1, "tree", "");
        if (comptime std.mem.startsWith(u8, setting, "commit.")) {
            try expect.failure(error.NotABoolean, repo.writeCommit(io, .{
                .tree = tree,
                .author = fixture_who,
                .committer = fixture_who,
                .message = "m",
            }, .{ .diagnostics = &diagnostic }));
        } else {
            try expect.failure(error.NotABoolean, repo.writeTag(io, .{
                .target = tree,
                .target_type = .tree,
                .name = "t",
                .message = "m",
            }, .{ .diagnostics = &diagnostic }));
        }
        try std.testing.expectEqualStrings(setting, diagnostic.unsupported_setting);
        var objects = try repo.gitDirectory().openDir(io, "objects", .{ .iterate = true });
        defer objects.close(io);
        var entries = objects.iterate();
        while (try entries.next(io)) |entry| {
            // init creates these two empty directories, and no object fanout.
            try std.testing.expect(std.mem.eql(u8, entry.name, "info") or std.mem.eql(u8, entry.name, "pack"));
        }
    }
}

test "discovery closes its git directory when the worktree handle cannot be opened" {
    // The second directory opened is refused; the first is the one closed.
    const Recorder = struct {
        const Layer = shakedown.Layer(State, .{ .dirOpenDir = openDir, .dirClose = close });
        const State = struct { opened: ?Io.Dir = null, closed: usize = 0 };

        fn openDir(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, options: Io.Dir.OpenOptions) Io.Dir.OpenError!Io.Dir {
            const l = Layer.of(userdata);
            if (l.state.opened != null) return error.ProcessFdQuotaExceeded;
            const opened = try dir.openDir(l.base, path, options);
            l.state.opened = opened;
            return opened;
        }

        fn close(userdata: ?*anyopaque, dirs: []const Io.Dir) void {
            const l = Layer.of(userdata);
            for (dirs) |dir| {
                std.debug.assert(dir.handle == l.state.opened.?.handle);
                dir.close(l.base);
                l.state.opened = null;
                l.state.closed += 1;
            }
        }
    };
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, ".git/objects");
    try tmp.dir.createDirPath(io, ".git/refs");
    try tmp.dir.writeFile(io, .{ .sub_path = ".git/HEAD", .data = "ref: refs/heads/main\n" });
    var recorder: Recorder.Layer = .init(io, .{});
    // Clean up even while this test is proving an unfixed leak.
    defer if (recorder.state.opened) |dir| dir.close(io);
    try expect.failure(error.ProcessFdQuotaExceeded, repo_mod.Repository.open(std.testing.allocator, recorder.io(), tmp.dir, .{ .discover = false }));
    try expect.equal(@as(usize, 1), recorder.state.closed);
}

test "a commondir that cannot be opened is not replaced by the worktree directory" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    {
        var repo = try repo_mod.Repository.create(gpa, io, tmp.dir, .{ .default_branch = "main" });
        repo.deinit(io);
    }
    var git_dir = try tmp.dir.openDir(io, ".git", .{});
    defer git_dir.close(io);
    try git_dir.writeFile(io, .{ .sub_path = "not-a-directory", .data = "file\n" });
    try tmp.dir.createDir(io, "linked", .default_dir);
    var linked = try tmp.dir.openDir(io, "linked", .{});
    defer linked.close(io);
    try linked.writeFile(io, .{ .sub_path = ".git", .data = "gitdir: ../.git\n" });
    // git's `is_git_directory` looks for `objects` and `refs` where
    // `commondir` points, so a directory whose `commondir` names nothing
    // is no git directory at all.
    const cases = .{
        .{ "missing-common-dir\n", error.NotARepository },
        .{ "not-a-directory\n", error.NotARepository },
    };
    inline for (cases) |case| {
        try git_dir.writeFile(io, .{ .sub_path = "commondir", .data = case[0] });
        for ([_]Io.Dir{ tmp.dir, git_dir, linked }) |dir| {
            if (repo_mod.Repository.open(gpa, io, dir, .{ .discover = false })) |opened| {
                var unexpected = opened;
                unexpected.deinit(io);
                return error.TestExpectedError;
            } else |err| {
                // Through the `.git` file the git directory it names is
                // what is broken.
                try expect.equal(if (dir.handle == linked.handle) error.BrokenGitFile else case[1], err);
            }
        }
    }
}

test "a signer configuration refusal names its setting in caller-owned output" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var repo = try repo_mod.Repository.create(gpa, io, tmp.dir, .{ .default_branch = "main" });
    defer repo.deinit(io);
    var environ: std.process.Environ.Map = .init(gpa);
    defer environ.deinit();
    var diagnostic = repo_mod.Diagnostic.init(gpa);
    defer diagnostic.deinit();
    const request: signing.Request = .{ .sign = .always, .programs = .{ .environ = &environ } };
    inline for (.{
        .{ "gpg.format", "new-format", error.UnknownSignatureFormat, "openpgp" },
        .{ "gpg.minTrustLevel", "new-level", error.UnknownTrustLevel, "undefined" },
    }) |case| {
        try repo.editConfig(io, &.{.{ .name = case[0], .value = case[1] }}, .{});
        try expect.failure(case[2], repo.writeTag(io, .{
            .target = hash.Hasher.object(.sha1, "tree", ""),
            .target_type = .tree,
            .name = "t",
            .message = "m",
        }, .{ .signing = request, .diagnostics = &diagnostic }));
        try std.testing.expectEqualStrings(case[0], diagnostic.unsupported_setting);
        try repo.editConfig(io, &.{.{ .name = case[0], .value = case[3] }}, .{});
    }
}

test "a malformed worktree configuration policy is refused instead of disabling the file" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var repo = try repo_mod.Repository.create(gpa, io, tmp.dir, .{ .default_branch = "main" });
    defer repo.deinit(io);
    var diagnostic = repo_mod.Diagnostic.init(gpa);
    defer diagnostic.deinit();
    try repo.gitDirectory().writeFile(io, .{ .sub_path = "config.worktree", .data = "[user]\nname = worktree\n" });
    const shared = "[core]\nrepositoryformatversion = 1\n[extensions]\nworktreeConfig = ";
    try repo.gitDirectory().writeFile(io, .{ .sub_path = "config", .data = shared ++ "maybe\n" });
    try expect.failure(error.NotABoolean, repo.refreshConfig(io, .{ .diagnostics = &diagnostic }));
    try std.testing.expectEqualStrings("extensions.worktreeConfig", diagnostic.unsupported_setting);
    try std.testing.expect(repo.configuration().get("user.name") == null);
    if (repo_mod.Repository.open(gpa, io, tmp.dir, .{ .diagnostics = &diagnostic })) |opened| {
        var unexpected = opened;
        unexpected.deinit(io);
        return error.TestExpectedError;
    } else |err| {
        try expect.equal(error.NotABoolean, err);
        try std.testing.expectEqualStrings("extensions.worktreeConfig", diagnostic.unsupported_setting);
    }
    try repo.gitDirectory().writeFile(io, .{ .sub_path = "config", .data = shared ++ "true\n" });
    try std.testing.expect(try repo.refreshConfig(io, .{ .diagnostics = &diagnostic }));
    try std.testing.expectEqualStrings("worktree", repo.configuration().get("user.name").?);
    try std.testing.expectEqualStrings("", diagnostic.unsupported_setting);
}

test "repository writes preserve signature and hash refusals" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var repo = try repo_mod.Repository.create(gpa, io, tmp.dir, .{ .default_branch = "main" });
    defer repo.deinit(io);
    const tree = hash.Hasher.object(.sha1, "tree", "");
    var invalid = fixture_who;
    // all crud: what git's strict ident refuses, where a newline inside a
    // name it only leaves out
    invalid.name = " ,;<\n> ";
    try expect.failure(error.InvalidSignature, repo.writeCommit(io, .{
        .tree = tree,
        .author = invalid,
        .committer = fixture_who,
        .message = "m",
    }, .{}));
    try expect.failure(error.MixedHashKinds, repo.writeCommit(io, .{
        .tree = hash.Hasher.object(.sha256, "tree", ""),
        .author = fixture_who,
        .committer = fixture_who,
        .message = "m",
    }, .{}));
    try expect.failure(error.InvalidSignature, repo.writeTag(io, .{
        .target = tree,
        .target_type = .tree,
        .name = "t",
        .tagger = invalid,
        .message = "m",
    }, .{ .diagnostics = null }));
    try expect.failure(error.MixedHashKinds, repo.writeTag(io, .{
        .target = hash.Hasher.object(.sha256, "tree", ""),
        .target_type = .tree,
        .name = "t",
        .message = "m",
    }, .{ .diagnostics = null }));
}

test "repository format and ref cache state have no writable public fields" {
    try std.testing.expect(!@hasField(repo_mod.Repository, "kind"));
    try std.testing.expect(!@hasField(repo_mod.Repository, "refs"));
    const Store = refs_mod.Store;
    inline for (.{ "kind", "format", "reftable_options", "reftable_cache", "git_dir", "common_dir", "gpa" }) |field| {
        try std.testing.expect(!@hasField(Store, field));
    }
}

test "required filter discovery refuses malformed required policy" {
    const Read = struct {
        fn run(r: *repo_mod.Repository) !void {
            var state = try r.loadWorktree(std.testing.io, .{ .filters = .none });
            state.deinit(std.testing.io);
        }
    };
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var r = try repo_mod.Repository.create(gpa, io, tmp.dir, .{ .default_branch = "main" });
    defer r.deinit(io);
    try r.editConfig(io, &.{.{ .name = "filter.needed.required", .value = "maybe" }}, .{});
    try expect.failure(error.NotABoolean, Read.run(&r));
}

test "object backend and repository configuration have opaque owners" {
    inline for (.{ "kind", "options", "sources", "cache", "generation", "deflate_window", "deflate_state", "gpa" }) |field| {
        try std.testing.expect(!@hasField(odb_mod.Odb, field));
    }
    try std.testing.expect(!@hasField(repo_mod.Repository, "config"));
}

test "repository configuration edits publish policy only after validating the whole change" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var r = try repo_mod.Repository.create(gpa, io, tmp.dir, .{ .default_branch = "main" });
    defer r.deinit(io);
    var diagnostic = repo_mod.Diagnostic.init(gpa);
    defer diagnostic.deinit();
    // The format is the repository's own file's to say: never memory's.
    try expect.failure(error.FormatEditInMemory, r.editConfig(io, &.{
        .{ .name = "fixture.value", .value = "discard" },
        .{ .name = "extensions.objectformat", .value = "sha256" },
    }, .{ .diagnostics = &diagnostic }));
    try std.testing.expect(r.configuration().get("fixture.value") == null);
    try std.testing.expectEqualStrings("extensions.objectformat", diagnostic.unsupported_setting);
    try expect.failure(error.FormatEditInMemory, r.editConfig(io, &.{.{ .name = "core.repositoryFormatVersion", .value = "1" }}, .{ .diagnostics = &diagnostic }));
    try expect.failure(error.FormatEditInMemory, r.editConfig(io, &.{.{ .name = "extensions.worktreeconfig", .value = "true" }}, .{ .diagnostics = &diagnostic }));
    try std.testing.expect(r.configuration().sources.worktree == null);
    // A write of the format is checked before it lands, and refused.
    try expect.failure(error.ObjectFormatChanged, r.writeConfig(io, .local, &.{
        .{ .set = .{ .name = "fixture.value", .value = "discard" } },
        .{ .set = .{ .name = "core.repositoryformatversion", .value = "1" } },
        .{ .set = .{ .name = "extensions.objectformat", .value = "sha256" } },
    }, .{ .diagnostics = &diagnostic }));
    try std.testing.expectEqualStrings("extensions.objectFormat", diagnostic.unsupported_setting);
    try expect.failure(error.RefStorageChanged, r.writeConfig(io, .local, &.{
        .{ .set = .{ .name = "core.repositoryformatversion", .value = "1" } },
        .{ .set = .{ .name = "extensions.refstorage", .value = "reftable" } },
    }, .{ .diagnostics = &diagnostic }));
    try expect.equal(hash.Kind.sha1, r.objectDatabase().objectFormat());
    try expect.equal(refs_mod.Format.files, r.refStore().refFormat());
    var reopened = try repo_mod.Repository.open(gpa, io, tmp.dir, .{});
    defer reopened.deinit(io);
    try std.testing.expect(reopened.configuration().get("fixture.value") == null);
    try r.editConfig(io, &.{.{ .name = "fixture.value", .value = "published" }}, .{ .diagnostics = &diagnostic });
    try std.testing.expectEqualStrings("published", r.configuration().get("fixture.value").?);
    try std.testing.expectEqualStrings("", diagnostic.unsupported_setting);
}

test "a configuration edit in memory leaves the repository's format as its file says it" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    for ([_]bool{ true, false }) |on| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var r = try repo_mod.Repository.create(gpa, io, tmp.dir, .{
            .default_branch = "main",
            .user_config = .{ .pairs = &.{.{ .name = "init.defaultSubmodulePathConfig", .value = if (on) "true" else "false" }} },
        });
        defer r.deinit(io);
        _ = try r.writeConfig(io, .local, &.{
            .{ .set = .{ .name = "core.repositoryformatversion", .value = "1" } },
            .{ .set = .{ .name = "extensions.worktreeconfig", .value = "true" } },
        }, .{});
        try expect.equal(on, r.submodulePathConfig());
        try r.editConfig(io, &.{.{ .name = "user.name", .value = "x" }}, .{});
        try expect.equal(on, r.submodulePathConfig());
        try std.testing.expect(r.configuration().sources.worktree != null);
        // The files are as they were read, so nothing is read again.
        try expect.equal(false, try r.refreshConfig(io, .{}));
        try expect.equal(on, r.submodulePathConfig());
    }
}

test "repository configuration edits keep their owners when allocation stops" {
    const Check = struct {
        fn run(gpa: std.mem.Allocator) !void {
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var r = try repo_mod.Repository.create(gpa, io, tmp.dir, .{ .default_branch = "main", .ref_format = .reftable });
            defer r.deinit(io);
            try r.editConfig(io, &.{.{ .name = "fixture.kept", .value = "before" }}, .{});
            r.editConfig(io, &.{
                .{ .name = "fixture.kept", .value = "yes" },
                .{ .name = "reftable.blocksize", .value = "8192" },
            }, .{}) catch |err| {
                try std.testing.expectEqualStrings("before", r.configuration().get("fixture.kept").?);
                try expect.equal(@as(u32, 4096), r.refStore().reftableOptions().write.block_size);
                return err;
            };
            try std.testing.expectEqualStrings("yes", r.configuration().get("fixture.kept").?);
            try expect.equal(@as(usize, 8192), r.refStore().reftableOptions().write.block_size);
            _ = r.writeConfig(io, .local, &.{.{ .set = .{ .name = "fixture.written", .value = "on disk" } }}, .{}) catch |err| {
                try std.testing.expectEqualStrings("yes", r.configuration().get("fixture.kept").?);
                return err;
            };
            _ = try r.refreshConfig(io, .{});
            try std.testing.expectEqualStrings("yes", r.configuration().get("fixture.kept").?);
            try std.testing.expectEqualStrings("on disk", r.configuration().get("fixture.written").?);
        }
    };
    {
        var no_resize = shakedown.alloc.NoResize.init(std.testing.allocator);
        try std.testing.checkAllAllocationFailures(no_resize.allocator(), Check.run, .{});
    }
}

/// `path`, as `git -C <where> rev-parse --git-path` prints it (relative
/// to `where` unless absolute), with its folder's symbolic links resolved:
/// two spellings of one file compare equal even when it is not there.
fn resolvedPath(gpa: std.mem.Allocator, io: Io, base: Io.Dir, where: []const u8, path: []const u8) ![]u8 {
    var at = try base.openDir(io, where, .{});
    defer at.close(io);
    const dir = try at.realPathFileAlloc(io, std.Io.Dir.path.dirname(path) orelse ".", gpa);
    defer gpa.free(dir);
    return std.Io.Dir.path.join(gpa, &.{ dir, std.Io.Dir.path.basename(path) });
}

test "the ignore sources and the index are named where git reads them, in a linked worktree too" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    try git.exec(io, &.{ "commit", "-q", "--allow-empty", "-m", "first" });
    try git.exec(io, &.{ "worktree", "add", "-q", "-b", "side", "linked" });
    const excludes = try git.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(excludes);
    const excludes_file = try std.Io.Dir.path.join(gpa, &.{ excludes, "excludes" });
    defer gpa.free(excludes_file);
    try git.exec(io, &.{ "config", "core.excludesFile", excludes_file });

    for ([_][]const u8{ ".", "linked" }) |where| {
        var dir = try git.dir.openDir(io, where, .{ .iterate = true });
        defer dir.close(io);
        var repo = try repo_mod.Repository.open(gpa, io, dir, .{ .discover = false });
        defer repo.deinit(io);

        const index = try repo.indexPath(gpa, io);
        defer gpa.free(index);
        const git_index = try git.line(io, &.{ "-C", where, "rev-parse", "--git-path", "index" });
        defer gpa.free(git_index);
        const want_index = try resolvedPath(gpa, io, git.dir, where, git_index);
        defer gpa.free(want_index);
        try std.testing.expectEqualStrings(want_index, index);

        var sources = try repo.ignoreSources(gpa, io);
        defer sources.deinit(gpa);
        const git_exclude = try git.line(io, &.{ "-C", where, "rev-parse", "--git-path", "info/exclude" });
        defer gpa.free(git_exclude);
        const want_exclude = try resolvedPath(gpa, io, git.dir, where, git_exclude);
        defer gpa.free(want_exclude);
        try std.testing.expectEqualStrings(want_exclude, sources.info_exclude);
        try std.testing.expectEqualStrings(excludes_file, sources.excludes_file.?);
    }
    try git.exec(io, &.{ "config", "--unset", "core.excludesFile" });
    var repo = try repo_mod.Repository.open(gpa, io, git.dir, .{ .discover = false });
    defer repo.deinit(io);
    var sources = try repo.ignoreSources(gpa, io);
    defer sources.deinit(gpa);
    try std.testing.expect(sources.excludes_file == null);
}

test "the person's own ignore and attributes files are read while no setting names others, as git reads them" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    try git.writeFile(io, "a.secret", "x\n");
    try git.writeFile(io, "a.other", "x\n");
    var home = std.testing.tmpDir(.{});
    defer home.cleanup();
    try home.dir.createDirPath(io, ".config/git");
    try home.dir.writeFile(io, .{ .sub_path = ".config/git/ignore", .data = "*.secret\n" });
    try home.dir.writeFile(io, .{ .sub_path = ".config/git/attributes", .data = "*.secret from=person\n" });
    try home.dir.createDirPath(io, "elsewhere/git");
    try home.dir.writeFile(io, .{ .sub_path = "elsewhere/git/ignore", .data = "*.other\n" });
    try git.writeFile(io, ".git/named", "*.other\n");
    try git.writeFile(io, ".git/named-attributes", "*.secret from=setting\n");
    const home_path = try home.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(home_path);
    var env = try testgit.isolatedEnviron(gpa, home_path);
    defer env.deinit();

    const cases = [_]struct { name: ?[]const u8 = null, value: []const u8 = "", xdg: bool = false }{
        .{},
        .{ .xdg = true },
        .{ .name = "core.excludesFile", .value = "" },
        .{ .name = "core.excludesFile", .value = ".git/named" },
        .{ .name = "core.excludesFile", .value = ":(optional).git/none" },
        .{ .name = "core.attributesFile", .value = "" },
        .{ .name = "core.attributesFile", .value = ".git/named-attributes" },
        .{ .name = "core.attributesFile", .value = ":(optional).git/none" },
    };
    for (cases) |case| {
        errdefer std.debug.print("{s}={s} xdg {}\n", .{ case.name orelse "nothing", case.value, case.xdg });
        if (case.name) |name| try git.setConfig(io, name, case.value);
        defer if (case.name) |name| git.exec(io, &.{ "config", "--unset", name }) catch {};
        _ = env.swapRemove("XDG_CONFIG_HOME");
        if (case.xdg) {
            const elsewhere = try std.Io.Dir.path.join(gpa, &.{ home_path, "elsewhere" });
            defer gpa.free(elsewhere);
            try env.put("XDG_CONFIG_HOME", elsewhere);
        }
        var locations = try user_config.locate(gpa, io, &env, null);
        defer locations.deinit();
        var repo = try repo_mod.Repository.open(gpa, io, git.dir, .{ .discover = false, .user_config = locations.sources() });
        defer repo.deinit(io);
        var rules = try repo.loadIgnore(io);
        defer rules.deinit();
        var attrs = try repo.loadAttrs(io);
        defer attrs.deinit();
        for ([_][]const u8{ "a.secret", "a.other" }) |path| {
            const ignored = try testgit.run(gpa, io, .{ .argv = &.{ testgit.program(), "check-ignore", "-q", path }, .cwd = .{ .dir = git.dir }, .environ_map = &env });
            defer gpa.free(ignored.stdout);
            defer gpa.free(ignored.stderr);
            try testgit.expectEnd(ignored.term, ignored.stderr, &.{ 0, 1 });
            try expect.equal(ignored.term.exited == 0, rules.matchPath(path, .file).excluded);
        }
        const said = try testgit.run(gpa, io, .{ .argv = &.{ testgit.program(), "check-attr", "from", "a.secret" }, .cwd = .{ .dir = git.dir }, .environ_map = &env });
        defer gpa.free(said.stdout);
        defer gpa.free(said.stderr);
        try testgit.expectEnd(said.term, said.stderr, &.{0});
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const ours = try attrs.lookup(arena.allocator(), "a.secret", .file);
        const line = try arena.allocator().print("a.secret: from: {s}\n", .{ours.value("from") orelse "unspecified"});
        try std.testing.expectEqualStrings(said.stdout, line);

        // What names the sources names the file those rules came from.
        var sources = try repo.ignoreSources(gpa, io);
        defer sources.deinit(gpa);
        const is_set = case.name != null and std.mem.eql(u8, case.name.?, "core.excludesFile") and !std.mem.startsWith(u8, case.value, ":(");
        if (is_set and case.value.len == 0) {
            try std.testing.expect(sources.excludes_file == null);
        } else try expect.equal(!is_set, std.mem.endsWith(u8, sources.excludes_file.?, "git/ignore"));
    }
}

test "the git directory of a working tree is found without opening the repository, through a .git file too" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    try git.exec(io, &.{ "commit", "-q", "--allow-empty", "-m", "first" });
    try git.exec(io, &.{ "worktree", "add", "-q", "-b", "side", "linked" });
    try git.dir.createDirPath(io, "plain");
    for ([_][]const u8{ ".", "linked" }) |where| {
        var dir = try git.dir.openDir(io, where, .{});
        defer dir.close(io);
        var found = try repo_mod.Repository.gitDirOf(gpa, io, dir, .{ .discover = false });
        defer found.deinit(io);
        const got = try found.borrow().*.realPathFileAlloc(io, ".", gpa);
        defer gpa.free(got);
        const said = try git.line(io, &.{ "-C", where, "rev-parse", "--absolute-git-dir" });
        defer gpa.free(said);
        const want = try Io.Dir.cwd().realPathFileAlloc(io, said, gpa);
        defer gpa.free(want);
        try std.testing.expectEqualStrings(want, got);
    }
    var plain = try git.dir.openDir(io, "plain", .{});
    defer plain.close(io);
    try expect.failure(error.NotARepository, repo_mod.Repository.gitDirOf(gpa, io, plain, .{ .discover = false }));
}

/// What `git init` decided about the file system, read from what it wrote,
/// for an `init` to record the same.
fn probedOptions(gpa: std.mem.Allocator, io: Io, config_text: []const u8) repo_mod.Repository.CreateOptions {
    _ = gpa;
    _ = io;
    // The harness's `git init` is `-b main`.
    var options: repo_mod.Repository.CreateOptions = .{ .default_branch = "main" };
    options.file_mode = std.mem.find(u8, config_text, "filemode = true") != null;
    options.ignore_case = std.mem.find(u8, config_text, "ignorecase = true") != null;
    options.symlinks = std.mem.find(u8, config_text, "symlinks = false") == null;
    if (std.mem.find(u8, config_text, "precomposeunicode = true") != null) options.precompose_unicode = true;
    if (std.mem.find(u8, config_text, "precomposeunicode = false") != null) options.precompose_unicode = false;
    return options;
}

/// Every path under a `.git` with its contents, a directory's empty.
fn treeOf(gpa: std.mem.Allocator, io: Io, dir: Io.Dir) !std.array_hash_map.String([]u8) {
    var out: std.array_hash_map.String([]u8) = .empty;
    var walker = try dir.walk(gpa);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        const path = try gpa.dupe(u8, entry.path);
        std.mem.replaceScalar(u8, path, '\\', '/');
        const bytes: []u8 = switch (entry.kind) {
            .file => try dir.readFileAlloc(io, entry.path, gpa, .limited(1 << 20)),
            .sym_link => blk: {
                var buf: [Io.Dir.max_path_bytes]u8 = undefined;
                const n = try dir.readLink(io, entry.path, &buf);
                break :blk try gpa.print("-> {s}", .{buf[0..n]});
            },
            else => try gpa.dupe(u8, ""),
        };
        try out.put(gpa, path, bytes);
    }
    return out;
}

fn freeTree(gpa: std.mem.Allocator, tree: *std.array_hash_map.String([]u8)) void {
    for (tree.keys(), tree.values()) |k, v| {
        gpa.free(k);
        gpa.free(v);
    }
    tree.deinit(gpa);
}

/// `git init --template=<template>` in one directory and `init` with the
/// same template in another, compared path by path and byte by byte.
fn compareInit(gpa: std.mem.Allocator, io: Io, scratch: *testgit.Repo, template: []const u8, git_args: []const []const u8, shared: ?fs_mod.Shared) !void {
    const by_git = try gpa.print("by-git-{s}", .{template});
    defer gpa.free(by_git);
    const by_relic = try gpa.print("by-relic-{s}", .{template});
    defer gpa.free(by_relic);
    const template_path = try scratch.dir.realPathFileAlloc(io, template, gpa);
    defer gpa.free(template_path);
    const template_arg = try gpa.print("--template={s}", .{template_path});
    defer gpa.free(template_arg);
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(gpa);
    try argv.appendSlice(gpa, &.{ "init", "-q", "-b", "main", template_arg });
    try argv.appendSlice(gpa, git_args);
    try argv.append(gpa, by_git);
    try scratch.exec(io, argv.items);
    var git_dir = try scratch.dir.openDir(io, by_git, .{ .iterate = true });
    defer git_dir.close(io);
    const git_config = try git_dir.readFileAlloc(io, ".git/config", gpa, .limited(1 << 20));
    defer gpa.free(git_config);
    var options = probedOptions(gpa, io, git_config);
    options.shared = shared;
    var template_dir = try scratch.dir.openDir(io, template, .{ .iterate = true });
    defer template_dir.close(io);
    options.template = .of(template_dir);
    try scratch.dir.createDir(io, by_relic, .default_dir);
    var relic_dir = try scratch.dir.openDir(io, by_relic, .{ .iterate = true });
    defer relic_dir.close(io);
    var repo = try repo_mod.Repository.create(gpa, io, relic_dir, options);
    repo.deinit(io);

    var theirs_dir = try git_dir.openDir(io, ".git", .{ .iterate = true });
    defer theirs_dir.close(io);
    var ours_dir = try relic_dir.openDir(io, ".git", .{ .iterate = true });
    defer ours_dir.close(io);
    var theirs = try treeOf(gpa, io, theirs_dir);
    defer freeTree(gpa, &theirs);
    var ours = try treeOf(gpa, io, ours_dir);
    defer freeTree(gpa, &ours);
    for (theirs.keys(), theirs.values()) |path, bytes| {
        const mine = ours.get(path) orelse {
            std.debug.print("{s}: relic did not write {s}\n", .{ template, path });
            return error.TestUnexpectedResult;
        };
        std.testing.expectEqualStrings(bytes, mine) catch |err| {
            std.debug.print("{s}: {s} differs\n", .{ template, path });
            return err;
        };
        if (!Io.File.Permissions.has_executable_bit) continue;
        const a = (try theirs_dir.statFile(io, path, .{ .follow_symlinks = false })).permissions;
        const b = (try ours_dir.statFile(io, path, .{ .follow_symlinks = false })).permissions;
        expect.equal(a, b) catch |err| {
            std.debug.print("{s}: {s} has other permissions\n", .{ template, path });
            return err;
        };
    }
    // relic makes `info/` whether a template does or not
    for (ours.keys()) |path| {
        if (theirs.get(path) == null and !std.mem.eql(u8, path, "info")) {
            std.debug.print("{s}: relic wrote {s} and git did not\n", .{ template, path });
            return error.TestUnexpectedResult;
        }
    }
}

test "init copies a template and starts from its configuration, as git init does" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var scratch = try testgit.Repo.init(gpa, io, &.{});
    defer scratch.deinit();
    // a template with a configuration of its own, hooks, a dotfile and a
    // symbolic link
    try scratch.writeFile(io, "full/description", "a repository\n");
    try scratch.writeFile(io, "full/config", "[core]\n\tlogallrefupdates = false\n[user]\n\tname = Template\n");
    try scratch.writeFile(io, "full/hooks/pre-commit", "#!/bin/sh\nexit 0\n");
    if (Io.File.Permissions.has_executable_bit) try scratch.dir.setFilePermissions(io, "full/hooks/pre-commit", .fromMode(0o755), .{});
    try scratch.writeFile(io, "full/info/exclude", "*.tmp\n");
    try scratch.writeFile(io, "full/.hidden", "not copied\n");
    try scratch.dir.createDirPath(io, "full/empty");
    if (builtin.target.os.tag != .windows) try scratch.dir.symLink(io, "description", "full/link", .{});
    try compareInit(gpa, io, &scratch, "full", &.{}, null);
    // a template without a configuration
    try scratch.writeFile(io, "plain/description", "plain\n");
    try scratch.writeFile(io, "plain/info/exclude", "x\n");
    try compareInit(gpa, io, &scratch, "plain", &.{}, null);
    // a template of a format git does not take is not copied at all
    try scratch.writeFile(io, "future/config", "[core]\n\trepositoryformatversion = 9\n");
    try scratch.writeFile(io, "future/info/exclude", "x\n");
    try compareInit(gpa, io, &scratch, "future", &.{}, null);
    // shared, by the argument and by the template's own setting
    try scratch.writeFile(io, "empty/.keep", "");
    try compareInit(gpa, io, &scratch, "empty", &.{"--shared=group"}, .group);
    try scratch.writeFile(io, "mode/info/exclude", "x\n");
    try compareInit(gpa, io, &scratch, "mode", &.{"--shared=0640"}, .{ .mode = 0o640 });
    try scratch.writeFile(io, "all/config", "[core]\n\tsharedrepository = all\n");
    try scratch.writeFile(io, "all/info/exclude", "x\n");
    try compareInit(gpa, io, &scratch, "all", &.{}, null);
}

test "a create that fails or is canceled leaves nothing in the way of the next, which git opens" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const Pairs = []const config_mod.Sources.Pair;
    const Case = struct { branch: ?[]const u8 = null, pairs: Pairs = &.{}, bare: bool = false };
    for ([_]Case{
        .{ .branch = "bad..name" },
        .{ .branch = "bad..name", .bare = true },
        .{ .pairs = &.{.{ .name = "init.defaultBranch", .value = "bad..name" }} },
        .{ .pairs = &.{.{ .name = "init.defaultBranch", .value = "bad..name" }}, .bare = true },
    }) |case| {
        var tmp = std.testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        try expect.failure(error.InvalidBranchName, repo_mod.Repository.create(gpa, io, tmp.dir, .{ .default_branch = case.branch, .user_config = .{ .pairs = case.pairs }, .bare = case.bare }));
        if (!case.bare) try expect.failure(error.FileNotFound, tmp.dir.access(io, ".git", .{}));
        var repo = try repo_mod.Repository.create(gpa, io, tmp.dir, .{ .default_branch = "main", .bare = case.bare });
        defer repo.deinit(io);
        var env = try testgit.isolatedEnviron(gpa, "/nowhere");
        defer env.deinit();
        const testremote = @import("../testing/remote.zig");
        const head = try testremote.gitInputEnv(gpa, io, tmp.dir, &env, &.{ "symbolic-ref", "HEAD" }, "", false);
        defer gpa.free(head);
        try std.testing.expectEqualStrings("refs/heads/main", std.mem.trimEnd(u8, head, "\r\n"));
    }

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const Create = struct {
        root: Io.Dir,
        pub fn setUp(_: *@This(), _: *shakedown.FaultIo) !void {}
        pub fn run(c: *@This(), run_io: Io) !void {
            var repo = try repo_mod.Repository.create(std.testing.allocator, run_io, c.root, .{ .default_branch = "main" });
            repo.deinit(run_io);
        }
        pub fn check(c: *@This(), check_io: Io, result: anyerror!void, injected: ?shakedown.Injected) !void {
            if (result) |_| {} else |_| try expect.failure(error.FileNotFound, c.root.access(std.testing.io, ".git", .{}));
            try testing_io.cancelKept(check_io, result, injected);
        }
        pub fn tearDown(c: *@This()) void {
            c.root.deleteTree(std.testing.io, ".git") catch return;
        }
    };
    var creates: Create = .{ .root = tmp.dir };
    try testing_io.everyCancel(gpa, io, &creates);
}

test "init.templateDir names the template git init copies" {
    const gpa = std.testing.allocator;
    var config = try config_mod.Config.parseText(gpa, "[init]\n\ttemplateDir = ~/templates\n", .global);
    defer config.deinit();
    config.sources.home = "/home/someone";
    const path = (try repo_mod.templateDir(gpa, std.testing.io, std.Io.Dir.cwd(), &config)).?;
    defer gpa.free(path);
    try std.testing.expectEqualStrings("/home/someone/templates", path);

    // git's `template_dir_cb`: a bare name unsets it, and an `:(optional)`
    // directory that is not there is the value as written.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(std.testing.io, "t", .default_dir);
    const cases = [_]struct { []const u8, ?[]const u8 }{
        .{ "[init]\n\ttemplateDir = t\n\ttemplateDir\n", null },
        .{ "[init]\n\ttemplateDir = :(optional)gone\n", ":(optional)gone" },
        .{ "[init]\n\ttemplateDir = :(optional)t\n", "t" },
    };
    for (cases) |case| {
        var c = try config_mod.Config.parseText(gpa, case[0], .global);
        defer c.deinit();
        const got = try repo_mod.templateDir(gpa, std.testing.io, tmp.dir, &c);
        defer if (got) |g| gpa.free(g);
        if (case[1]) |want| try std.testing.expectEqualStrings(want, got.?) else try expect.equal(@as(?[]u8, null), got);
    }
}

test "a detached HEAD opens with no branch for onbranch:, and a HEAD that names neither a ref nor an object is no repository, as in git" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    try git.exec(io, &.{ "commit", "-q", "--allow-empty", "-m", "one" });
    try git.exec(io, &.{ "config", "includeIf.onbranch:main.path", "never" });
    const tip = try git.line(io, &.{ "rev-parse", "HEAD" });
    defer gpa.free(tip);
    const detached = try gpa.print("{s}\n", .{tip});
    defer gpa.free(detached);
    try git.writeFile(io, ".git/HEAD", detached);
    {
        var repo = try repo_mod.Repository.open(gpa, io, git.dir, .{});
        defer repo.deinit(io);
        try std.testing.expect(repo.configuration().context.branch == null);
        try std.testing.expect(!try repo.refreshConfig(io, .{}));
    }
    try git.writeFile(io, ".git/HEAD", "not a ref\n");
    // git looks no higher than this directory, which sits inside the
    // package's own checkout.
    const root = try git.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    const parent = std.Io.Dir.path.dirname(root).?;
    try git.isolated.?.put("GIT_CEILING_DIRECTORIES", parent);
    var said = try git.capture(io, &.{ "rev-parse", "--git-dir" });
    defer said.deinit(gpa);
    try std.testing.expect(said.code != 0);
    try expect.failure(error.NotARepository, repo_mod.Repository.open(gpa, io, git.dir, .{ .discover = false }));
}

test "an index writer holds index.lock from its read to its write: git and relic wait their turn and no change is lost" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    try git.writeFile(io, "a.txt", "a\n");
    var repo = try repo_mod.Repository.open(gpa, io, git.dir, .{});
    defer repo.deinit(io);
    {
        var locked = try repo.lockIndex(io);
        defer locked.deinit(io);
        _ = try worktree.addAll(gpa, io, git.dir, .{ .index = &locked.index, .db = repo.objectDatabase() }, .{ .rules = .folder(null, null, .{ .without = &.{} }), .programs = null });
        // While relic holds the index, a second writer is refused, relic
        // or git, and changes nothing.
        try expect.failure(error.LockHeld, repo.lockIndex(io));
        try git.writeFile(io, "b.txt", "b\n");
        var refused = try git.capture(io, &.{ "add", "b.txt" });
        defer refused.deinit(gpa);
        try std.testing.expect(refused.code != 0);
        try std.testing.expect(std.mem.find(u8, refused.stderr, "index.lock") != null);
        try locked.commit(io);
    }
    // git's write after relic's keeps relic's entry, and relic's next
    // write reads git's.
    try git.exec(io, &.{ "add", "b.txt" });
    {
        var locked = try repo.lockIndex(io);
        defer locked.deinit(io);
        try std.testing.expect(locked.index.find("a.txt") != null);
        try std.testing.expect(locked.index.find("b.txt") != null);
    }
    // A lock git holds refuses relic in turn.
    try git.writeFile(io, ".git/index.lock", "");
    try expect.failure(error.LockHeld, repo.lockIndex(io));
}

test "git sees a file changed in the second it was staged in after a later write of the index" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var r = try testgit.Repo.init(gpa, io, &.{});
    defer r.deinit();
    // The status-change time is not for a test to put back.
    try r.exec(io, &.{ "config", "core.trustctime", "false" });
    const second = 1_000_000_000 * std.time.ns_per_s;
    const Moment = struct {
        fn at(ns: i96) Io.File.SetTimestampsOptions {
            return .{ .modify_timestamp = .{ .new = .{ .nanoseconds = ns } } };
        }
    };
    for ([_][]const u8{ "changed", "same" }) |path| {
        try r.writeFile(io, path, "a\n");
        try fs_mod.setTimestamps(io, r.dir, path, Moment.at(second + 100_000_000));
    }
    try r.exec(io, &.{ "add", "changed", "same" });
    try r.exec(io, &.{ "commit", "-q", "-m", "one" });
    // The index is of that second, after the files; then one changes.
    try fs_mod.setTimestamps(io, r.dir, ".git/index", Moment.at(second + 300_000_000));
    try r.writeFile(io, "changed", "b\n");
    try fs_mod.setTimestamps(io, r.dir, "changed", Moment.at(second + 500_000_000));

    var repo = try repo_mod.Repository.open(gpa, io, r.dir, .{});
    defer repo.deinit(io);
    {
        var locked = try repo.lockIndex(io);
        defer locked.deinit(io);
        try std.testing.expect(!locked.index.isRacy(locked.index.find("changed").?.*));
        try locked.commit(io);
    }
    var index = try repo.openIndex(io);
    defer index.deinit();
    try expect.equal(0, index.find("changed").?.stat.size);
    try expect.equal(2, index.find("same").?.stat.size);
    const status = try r.run(io, &.{ "status", "--porcelain" });
    defer gpa.free(status);
    try std.testing.expectEqualStrings(" M changed\n", status);
}

test "with attr.tree, an index write reads the trees above its racily clean entries alone, and a load keeps the paths of attributes files alone" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const Cost = struct { settled: u64, racy: u64, kept: usize };
    var costs: [2]Cost = undefined;
    for ([_]usize{ 4, 300 }, &costs) |directories, *cost| {
        var r = try testgit.Repo.init(gpa, io, &.{});
        defer r.deinit();
        // Files older than any index, so that none is racily clean.
        const old: Io.File.SetTimestampsOptions = .{ .modify_timestamp = .{ .new = .{ .nanoseconds = 1_000_000_000 * std.time.ns_per_s } } };
        for (0..directories) |i| {
            var buf: [64]u8 = undefined;
            const path = try std.mem.print(&buf, "a-directory-with-a-long-name-{d:0>3}/file", .{i});
            try r.writeFile(io, path, "a\r\n");
            try fs_mod.setTimestamps(io, r.dir, path, old);
        }
        const racy = "a-directory-with-a-long-name-003/file";
        const rules = "a-directory-with-a-long-name-003/.gitattributes";
        try r.writeFile(io, rules, "file text eol=crlf\n");
        try fs_mod.setTimestamps(io, r.dir, rules, old);
        try r.exec(io, &.{ "add", "-A" });
        try r.exec(io, &.{ "commit", "-q", "-m", "one" });
        try r.exec(io, &.{ "repack", "-adq" });
        const options: repo_mod.Repository.OpenOptions = .{ .user_config = .{ .command = &.{"attr.tree=HEAD"} } };
        {
            // No node of the arena measured below grows in place, so what it
            // keeps does not follow from what lies beside a node.
            var no_resize = shakedown.alloc.NoResize.init(gpa);
            var repo = try repo_mod.Repository.open(no_resize.allocator(), io, r.dir, options);
            defer repo.deinit(io);
            // Every object is in the one pack, and every read of one asks it.
            const before = repo.objectDatabase().stats.pack_scans;
            var locked = try repo.lockIndex(io);
            defer locked.deinit(io);
            try locked.commit(io);
            cost.settled = repo.objectDatabase().stats.pack_scans - before;
            var attrs = try repo.loadAttrs(io);
            defer attrs.deinit();
            cost.kept = attrs.arena.queryCapacity();
        }

        // A file dated after the index is racily clean in it, and only the
        // tree says how it is converted.
        try fs_mod.setTimestamps(io, r.dir, racy, .{ .modify_timestamp = .{ .new = .{ .nanoseconds = 4_000_000_000 * std.time.ns_per_s } } });
        try r.exec(io, &.{ "add", racy });
        try r.dir.deleteFile(io, rules);
        var repo = try repo_mod.Repository.open(gpa, io, r.dir, options);
        defer repo.deinit(io);
        const before = repo.objectDatabase().stats.pack_scans;
        {
            var locked = try repo.lockIndex(io);
            defer locked.deinit(io);
            try std.testing.expect(locked.index.isRacy(locked.index.find(racy).?.*));
            try locked.commit(io);
        }
        cost.racy = repo.objectDatabase().stats.pack_scans - before;
        var index = try repo.openIndex(io);
        defer index.deinit();
        try std.testing.expect(index.find(racy).?.stat.size != 0);
    }
    try expect.equal(@as(u64, 0), costs[0].settled);
    try expect.equal(@as(u64, 0), costs[1].settled);
    try expect.equal(costs[0].racy, costs[1].racy);
    try std.testing.expect(costs[1].kept <= 2 * costs[0].kept);
}

test "a linked worktree's split index is read with the shared index beside it, in its own git directory" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    try git.writeFile(io, "a.txt", "a\n");
    try git.exec(io, &.{ "add", "a.txt" });
    try git.exec(io, &.{ "commit", "-q", "-m", "one" });
    try git.exec(io, &.{ "worktree", "add", "-q", "linked" });
    var linked = try git.dir.openDir(io, "linked", .{});
    defer linked.close(io);
    try linked.writeFile(io, .{ .sub_path = "b.txt", .data = "b\n" });
    try git.exec(io, &.{ "-C", "linked", "update-index", "--split-index", "--add", "b.txt" });
    var repo = try repo_mod.Repository.open(gpa, io, linked, .{});
    defer repo.deinit(io);
    var index = try repo.openIndex(io);
    defer index.deinit();
    try std.testing.expect(index.find("a.txt") != null);
    try std.testing.expect(index.find("b.txt") != null);
}

test "a directory is taken for a git directory exactly where git's rev-parse takes it: HEAD, objects and refs, through commondir" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const Layout = struct { name: []const u8, head: ?[]const u8, objects: bool = true, refs: bool = true, commondir: ?[]const u8 = null };
    const zero40 = "0123456789abcdef0123456789abcdef01234567";
    const layouts = [_]Layout{
        .{ .name = "symref", .head = "ref: refs/heads/main\n" },
        .{ .name = "spaced", .head = "ref: \t refs/heads/main\n" },
        .{ .name = "detached", .head = zero40 ++ "\n" },
        .{ .name = "detached-bare-line", .head = zero40 },
        .{ .name = "outside-refs", .head = "ref: heads/main\n" },
        .{ .name = "garbage", .head = "nonsense\n" },
        .{ .name = "short-hex", .head = "0123456789abcdef\n" },
        .{ .name = "no-head", .head = null },
        .{ .name = "no-objects", .head = "ref: refs/heads/main\n", .objects = false },
        .{ .name = "no-refs", .head = "ref: refs/heads/main\n", .refs = false },
        .{ .name = "common", .head = "ref: refs/heads/main\n", .objects = false, .refs = false, .commondir = "../shared" },
        .{ .name = "common-missing", .head = "ref: refs/heads/main\n", .objects = false, .refs = false, .commondir = "../nowhere" },
    };
    var r = try testgit.Repo.init(gpa, io, &.{});
    defer r.deinit();
    const root = try r.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    try r.isolated.?.put("GIT_CEILING_DIRECTORIES", root);
    for (layouts) |layout| {
        try r.dir.createDirPath(io, layout.name);
        var top = try r.dir.openDir(io, layout.name, .{});
        defer top.close(io);
        try top.createDirPath(io, "shared/objects");
        try top.createDirPath(io, "shared/refs");
        try top.createDirPath(io, ".git");
        var git_dir = try top.openDir(io, ".git", .{});
        defer git_dir.close(io);
        if (layout.head) |text| try git_dir.writeFile(io, .{ .sub_path = "HEAD", .data = text });
        if (layout.objects) try git_dir.createDirPath(io, "objects");
        if (layout.refs) try git_dir.createDirPath(io, "refs");
        if (layout.commondir) |text| try git_dir.writeFile(io, .{ .sub_path = "commondir", .data = text });
        var said = try r.capture(io, &.{ "-C", layout.name, "rev-parse", "--git-dir" });
        defer said.deinit(gpa);
        const git_takes_it = said.code == 0;
        try expect.equal(git_takes_it, try discover_directory.isGitDirectory(io, git_dir));
    }
}

test "config --unset-all, --add and --fixed-value leave each file as git's do, an emptied section removed as git removes it" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    const config_write = @import("../config/write.zig");
    const texts = [_][]const u8{
        "[user]\n\tname = x\n[maintenance]\n\trepo = /a\n",
        "[maintenance]\n\trepo = /a\n\trepo = /b\n[user]\n\tname = x\n",
        "[user]\n\tname = x\n\n[maintenance]\n\trepo = /a\n\n[core]\n\tbare = false\n",
        "[user]\n\tname = x\n# about maintenance\n[maintenance]\n\trepo = /a\n",
        "[maintenance]\n\t# kept\n\trepo = /a\n",
        "[maintenance]\n\trepo = /a\n[maintenance]\n\trepo = /a\n[user]\n\tname = x\n",
        "[maintenance]\n\tauto = false\n\trepo = /a\n",
        "[maintenance \"x\"]\n\trepo = /a\n[maintenance]\n\trepo = /a\n",
    };
    const Op = struct { args: []const []const u8, edit: config_write.Edit };
    const ops = [_]Op{
        .{ .args = &.{ "--unset-all", "maintenance.repo" }, .edit = .{ .unset = .{ .name = "maintenance.repo" } } },
        .{ .args = &.{ "--fixed-value", "--unset-all", "maintenance.repo", "/a" }, .edit = .{ .unset = .{ .name = "maintenance.repo", .value = "/a" } } },
        .{ .args = &.{ "--add", "maintenance.repo", "/c" }, .edit = .{ .add = .{ .name = "maintenance.repo", .value = "/c" } } },
    };
    for (texts, 0..) |text, t| for (ops, 0..) |op, o| {
        var git = try testgit.Repo.init(gpa, io, &.{});
        defer git.deinit();
        try git.writeFile(io, "theirs", text);
        try git.writeFile(io, "ours", text);
        var args: std.ArrayList([]const u8) = .empty;
        defer args.deinit(gpa);
        try args.appendSlice(gpa, &.{ "config", "--file", "theirs" });
        try args.appendSlice(gpa, op.args);
        var ran = try git.capture(io, args.items);
        defer ran.deinit(gpa);
        // 5: nothing there to unset.
        try ran.expectEnd(&.{ 0, 5 });
        _ = try config_write.editFile(gpa, io, git.dir, "ours", .global, .{}, &.{op.edit});
        const expected = try git.readFile(io, "theirs");
        defer gpa.free(expected);
        const actual = try git.readFile(io, "ours");
        defer gpa.free(actual);
        std.testing.expectEqualStrings(expected, actual) catch |err| {
            std.debug.print("config text {d}, edit {d}\n", .{ t, o });
            return err;
        };
    };
}

/// A history with what a migration carries: branches, an annotated and a
/// lightweight tag, a symbolic ref, a root ref, a stash and their logs.
fn migrationFixture(git: *testgit.Repo) !void {
    const io = std.testing.io;
    for (0..3) |i| {
        var text: [32]u8 = undefined;
        try git.writeFile(io, "a.txt", try std.mem.print(&text, "version {d}\n", .{i}));
        try git.exec(io, &.{ "add", "a.txt" });
        try git.exec(io, &.{ "commit", "-qm", try std.mem.print(&text, "commit {d}", .{i}) });
    }
    try git.exec(io, &.{ "branch", "side", "HEAD~1" });
    try git.exec(io, &.{ "tag", "-a", "-m", "annotated", "v1" });
    try git.exec(io, &.{ "tag", "light", "HEAD~2" });
    try git.exec(io, &.{ "update-ref", "refs/remotes/origin/main", "HEAD" });
    try git.exec(io, &.{ "symbolic-ref", "refs/remotes/origin/HEAD", "refs/remotes/origin/main" });
    try git.exec(io, &.{ "update-ref", "ORIG_HEAD", "HEAD~1" });
    try git.writeFile(io, "a.txt", "stashed\n");
    try git.exec(io, &.{ "stash", "-q" });
}

/// What a migration leaves, as git reads it: every ref with its target,
/// every log, the format settings, and for the files format the files.
fn migrationState(git: *testgit.Repo) ![]u8 {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    const refs_text = try git.run(io, &.{ "for-each-ref", "--include-root-refs", "--format=%(refname) %(objectname) %(symref)" });
    defer gpa.free(refs_text);
    try out.appendSlice(gpa, refs_text);
    const head = try git.run(io, &.{ "symbolic-ref", "HEAD" });
    defer gpa.free(head);
    try out.appendSlice(gpa, head);
    for ([_][]const u8{ "HEAD", "refs/heads/main", "refs/heads/side", "refs/stash", "refs/remotes/origin/main" }) |name| {
        const log = try git.run(io, &.{ "reflog", "show", "--format=%H %gn <%ge> %gd %gs", name });
        defer gpa.free(log);
        try out.print(gpa, "log {s}:\n{s}", .{ name, log });
    }
    for ([_][]const u8{ "extensions.refstorage", "core.repositoryformatversion" }) |key| {
        var got = try git.capture(io, &.{ "config", "--get", key });
        defer got.deinit(gpa);
        try got.expectEnd(&.{ 0, 1 });
        try out.print(gpa, "{s} = {s}", .{ key, got.stdout });
    }
    const packed_refs = git.readFile(io, ".git/packed-refs") catch |err| switch (err) {
        error.FileNotFound => try gpa.dupe(u8, "(none)\n"),
        else => |e| return e,
    };
    defer gpa.free(packed_refs);
    try out.print(gpa, "packed-refs:\n{s}", .{packed_refs});
    for ([_][]const u8{ ".git/refs", ".git/logs" }) |top| {
        var dir = git.dir.openDir(io, top, .{ .iterate = true }) catch continue;
        defer dir.close(io);
        var walker = try dir.walk(gpa);
        defer walker.deinit();
        var files: std.ArrayList([]u8) = .empty;
        defer {
            for (files.items) |f| gpa.free(f);
            files.deinit(gpa);
        }
        while (try walker.next(io)) |entry| if (entry.kind == .file) try files.append(gpa, try gpa.dupe(u8, entry.path));
        order.bytes([]u8, files.items);
        for (files.items) |f| try out.print(gpa, "{s}/{s}\n", .{ top, f });
    }
    return out.toOwnedSlice(gpa);
}

const migrate = @import("../maintenance/migrate.zig");
const migrate_refs = migrate.migrate;

test "refs migrate moves the refs and their logs into the other format as git's does, both ways" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    for ([_]testgit.RefFormat{ .files, .reftable }) |from| {
        const to: refs_mod.Format = if (from == .files) .reftable else .files;
        var theirs = try testgit.Repo.init(gpa, io, from.initArgs());
        defer theirs.deinit();
        var ours = try testgit.Repo.init(gpa, io, from.initArgs());
        defer ours.deinit();
        try migrationFixture(&theirs);
        try migrationFixture(&ours);
        try theirs.exec(io, &.{ "refs", "migrate", if (to == .reftable) "--ref-format=reftable" else "--ref-format=files" });
        {
            var repo = try repo_mod.Repository.open(gpa, io, ours.dir, .{});
            defer repo.deinit(io);
            try expect.failure(error.SameRefFormat, migrate_refs(gpa, io, &repo, .{ .format = if (from == .files) .files else .reftable }));
            _ = try migrate_refs(gpa, io, &repo, .{ .format = to });
        }
        const expected = try migrationState(&theirs);
        defer gpa.free(expected);
        const actual = try migrationState(&ours);
        defer gpa.free(actual);
        std.testing.expectEqualStrings(expected, actual) catch |err| {
            std.debug.print("migrating from {t}\n", .{from});
            return err;
        };
        try ours.exec(io, &.{ "fsck", "--no-progress", "--no-dangling" });
        // relic reads what it wrote.
        var reopened = try repo_mod.Repository.open(gpa, io, ours.dir, .{});
        defer reopened.deinit(io);
        try expect.equal(to, reopened.refStore().refFormat());
    }
}

test "a HEAD kept as a symbolic link is listed with the root refs and migrated, its branch born or not" {
    // Windows has no link for core.preferSymlinkRefs to write.
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    for ([_][]const u8{ "refs/heads/main", "refs/heads/unborn" }) |branch| {
        var git = try testgit.Repo.init(gpa, io, &.{});
        defer git.deinit();
        try git.exec(io, &.{ "commit", "-q", "--allow-empty", "-m", "one" });
        try git.dir.deleteFile(io, ".git/HEAD");
        try git.dir.symLink(io, branch, ".git/HEAD", .{});
        {
            var repo = try repo_mod.Repository.open(gpa, io, git.dir, .{});
            defer repo.deinit(io);
            var roots = try repo.refStore().root().list(gpa, io);
            defer roots.deinit();
            try expect.equal(@as(usize, 1), roots.entries.len);
            try std.testing.expectEqualStrings("HEAD", roots.entries[0].name);
            try std.testing.expectEqualStrings(branch, roots.entries[0].target.symbolic);
            _ = try migrate_refs(gpa, io, &repo, .{ .format = .reftable });
        }
        const head = try git.line(io, &.{ "symbolic-ref", "HEAD" });
        defer gpa.free(head);
        try std.testing.expectEqualStrings(branch, head);
    }
}

test "a config, packed-refs and index that are symbolic links are written where they lead, as git writes them" {
    // git makes no links on Windows unless asked to.
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    try git.exec(io, &.{ "commit", "-q", "--allow-empty", "-m", "one" });
    try git.exec(io, &.{ "branch", "gone" });
    try git.exec(io, &.{ "pack-refs", "--all" });
    try git.writeFile(io, "staged", "staged\n");
    try git.exec(io, &.{ "add", "staged" });
    // As contrib's git-new-workdir links one repository's files to another's.
    const linked = [_][]const u8{ "config", "packed-refs", "index" };
    try git.dir.createDirPath(io, "lives");
    var git_dir = fs_mod.OwnedDir.init(try git.gitDir(io));
    defer git_dir.deinit(io);
    const dir = git_dir.borrow().*;
    for (linked) |name| {
        var target_buf: [32]u8 = undefined;
        const target = try std.mem.print(&target_buf, "../lives/{s}", .{name});
        try dir.rename(name, dir, target, io);
        try dir.symLink(io, target, name, .{});
    }
    {
        var repo = try repo_mod.Repository.open(gpa, io, git.dir, .{});
        defer repo.deinit(io);
        _ = try repo.writeConfig(io, .local, &.{.{ .set = .{ .name = "linked.here", .value = "yes" } }}, .{});
        var tx = repo.beginRefs(null);
        defer tx.deinit(io);
        try tx.delete("refs/heads/gone", .must_exist);
        try tx.commit(io, null);
        var locked = try repo.lockIndex(io);
        defer locked.deinit(io);
        try dir.access(io, "../lives/index.lock", .{});
        try locked.commit(io);
    }
    for (linked) |name| try expect.equal(Io.File.Kind.sym_link, (try fs_mod.statAt(io, dir, name)).?.kind);
    const value = try git.line(io, &.{ "config", "-f", "lives/config", "linked.here" });
    defer gpa.free(value);
    try std.testing.expectEqualStrings("yes", value);
    const pack = try git.readFile(io, "lives/packed-refs");
    defer gpa.free(pack);
    try std.testing.expect(std.mem.find(u8, pack, "refs/heads/gone") == null);
    try std.testing.expect(std.mem.find(u8, pack, "refs/heads/main") != null);
    const staged = try git.line(io, &.{ "ls-files", "staged" });
    defer gpa.free(staged);
    try std.testing.expectEqualStrings("staged", staged);
}

test "refs migrate moves every root ref, however long its name" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var git = try testgit.Repo.init(gpa, io, testgit.RefFormat.reftable.initArgs());
    defer git.deinit();
    try git.exec(io, &.{ "commit", "-q", "--allow-empty", "-m", "one" });
    const name = "THE_NAME_OF_A_ROOT_REF_LONGER_THAN_MOST_OF_THEM_HEAD";
    try git.exec(io, &.{ "update-ref", name, "HEAD" });
    const format = "--format=%(refname) %(objectname) %(symref)";
    const expected = try git.run(io, &.{ "for-each-ref", "--include-root-refs", format });
    defer gpa.free(expected);
    try std.testing.expect(std.mem.find(u8, expected, name) != null);
    {
        var repo = try repo_mod.Repository.open(gpa, io, git.dir, .{});
        defer repo.deinit(io);
        _ = try migrate_refs(gpa, io, &repo, .{ .format = .files });
    }
    const actual = try git.run(io, &.{ "for-each-ref", "--include-root-refs", format });
    defer gpa.free(actual);
    try std.testing.expectEqualStrings(expected, actual);
    var git_dir = fs_mod.OwnedDir.init(try git.dir.openDir(io, ".git", .{ .iterate = true }));
    defer git_dir.deinit(io);
    var it = git_dir.borrow().iterate();
    while (try it.next(io)) |entry| try std.testing.expect(!std.mem.startsWith(u8, entry.name, "ref_migration."));
}

test "refs migrate names each ref it cannot read and changes nothing, unless it is asked to pass over them" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    try git.exec(io, &.{ "commit", "-q", "--allow-empty", "-m", "one" });
    for ([_][]const u8{ "kept", "packed", "z" }) |tag| try git.exec(io, &.{ "tag", tag });
    try git.exec(io, &.{ "pack-refs", "--all" });
    // Over a packed value, alone, and a root ref.
    try git.writeFile(io, ".git/refs/tags/packed", "garbage\n");
    try git.writeFile(io, ".git/refs/heads/empty", "");
    try git.writeFile(io, ".git/BAD_HEAD", "garbage\n");
    const named = [_][]const u8{ "refs/heads/empty", "refs/tags/packed", "BAD_HEAD" };

    var git_dir = try git.dir.openDir(io, ".git", .{ .iterate = true });
    defer git_dir.close(io);
    const before = try filesUnder(gpa, io, git_dir);
    defer gpa.free(before);
    for ([_]bool{ false, true }) |dry_run| {
        var repo = try repo_mod.Repository.open(gpa, io, git.dir, .{});
        defer repo.deinit(io);
        var unreadable: migrate.Unreadable = .init(gpa);
        defer unreadable.deinit();
        try expect.failure(error.UnreadableRefs, migrate_refs(gpa, io, &repo, .{ .format = .reftable, .dry_run = dry_run, .unreadable = &unreadable }));
        try expect.equal(named.len, unreadable.refs.items.len);
        for (named, unreadable.refs.items) |name, ref| {
            try std.testing.expectEqualStrings(name, ref.name);
            try expect.equal(refs_mod.Broken.Why.bad_content, ref.why);
        }
        const after = try filesUnder(gpa, io, git_dir);
        defer gpa.free(after);
        try std.testing.expectEqualStrings(before, after);
    }

    var unreadable: migrate.Unreadable = .init(gpa);
    defer unreadable.deinit();
    {
        var repo = try repo_mod.Repository.open(gpa, io, git.dir, .{});
        defer repo.deinit(io);
        _ = try migrate_refs(gpa, io, &repo, .{ .format = .reftable, .pass_over_unreadable = true, .unreadable = &unreadable });
    }
    try expect.equal(named.len, unreadable.refs.items.len);
    const refs = try git.run(io, &.{ "for-each-ref", "--format=%(refname)" });
    defer gpa.free(refs);
    try std.testing.expectEqualStrings("refs/heads/main\nrefs/tags/kept\nrefs/tags/z\n", refs);
}

/// Every file under `dir` with what it holds, sorted.
fn filesUnder(gpa: std.mem.Allocator, io: Io, dir: Io.Dir) ![]u8 {
    var arena_instance: std.heap.ArenaAllocator = .init(gpa);
    defer arena_instance.deinit();
    const arena = arena_instance.allocator();
    var lines: std.ArrayList([]u8) = .empty;
    var walker = try dir.walk(gpa);
    defer walker.deinit();
    while (try walker.next(io)) |entry| if (entry.kind == .file) {
        const bytes = try entry.dir.readFileAlloc(io, entry.basename, arena, .limited(1 << 20));
        try lines.append(arena, try arena.print("{s} {x}\n", .{ entry.path, bytes }));
    };
    order.bytes([]u8, lines.items);
    return std.mem.concat(gpa, u8, lines.items);
}

test "refs migrate --dry-run leaves the repository as it was and the new store in its directory" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    try migrationFixture(&git);
    const before = try migrationState(&git);
    defer gpa.free(before);
    var repo = try repo_mod.Repository.open(gpa, io, git.dir, .{});
    defer repo.deinit(io);
    const outcome = try migrate_refs(gpa, io, &repo, .{ .format = .reftable, .dry_run = true });
    defer gpa.free(outcome.dry_run_dir.?);
    const after = try migrationState(&git);
    defer gpa.free(after);
    try std.testing.expectEqualStrings(before, after);
    var path_buf: [64]u8 = undefined;
    try git.dir.access(io, try std.mem.print(&path_buf, ".git/{s}/reftable/tables.list", .{outcome.dry_run_dir.?}), .{});
}

test "the index is written in the version, trailer and offset extensions git's settings ask for" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    const index_mod = @import("../index/index.zig");
    const Case = struct {
        settings: []const []const u8,
        /// An index written before the settings, which keeps its version.
        existing: bool = false,
        files: usize = 6,
    };
    const cases = [_]Case{
        .{ .settings = &.{} },
        .{ .settings = &.{ "index.version", "4" } },
        .{ .settings = &.{ "index.version", "4" }, .existing = true },
        .{ .settings = &.{ "index.version", "3" } },
        .{ .settings = &.{ "index.version", "1" } },
        .{ .settings = &.{ "feature.manyFiles", "true" } },
        .{ .settings = &.{ "feature.manyFiles", "true", "index.skipHash", "false", "index.version", "2" } },
        .{ .settings = &.{ "feature.manyFiles", "true" }, .existing = true },
        .{ .settings = &.{ "index.skipHash", "true" }, .existing = true },
        .{ .settings = &.{ "index.threads", "true" } },
        .{ .settings = &.{ "index.threads", "4" } },
        .{ .settings = &.{ "index.threads", "3" }, .files = 2 },
        .{ .settings = &.{ "index.threads", "1" } },
        .{ .settings = &.{ "index.threads", "false" } },
        .{ .settings = &.{ "index.threads", "4", "index.recordOffsetTable", "false" } },
        .{ .settings = &.{ "index.threads", "4", "index.recordEndOfIndexEntries", "false" } },
        .{ .settings = &.{ "index.recordEndOfIndexEntries", "true" } },
        .{ .settings = &.{ "index.recordOffsetTable", "true" } },
    };
    // The harness turns `feature.manyFiles` off for every call; here the
    // repository's own configuration is what decides.
    var defaults: std.ArrayList([]const u8) = .empty;
    defer defaults.deinit(gpa);
    var at_default: usize = 0;
    while (at_default < testgit.default_settings.len) : (at_default += 2) {
        if (std.mem.startsWith(u8, testgit.default_settings[at_default + 1], "feature.manyFiles")) continue;
        try defaults.appendSlice(gpa, testgit.default_settings[at_default..][0..2]);
    }
    for (cases, 0..) |case, n| {
        var read: [2]index_mod.Index = undefined;
        for (0..2, [_]bool{ true, false }) |side, by_git| {
            var repo = try testgit.Repo.init(gpa, io, &.{});
            defer repo.deinit();
            repo.defaults = defaults.items;
            for (0..case.files) |i| {
                var name: [32]u8 = undefined;
                try repo.writeFile(io, try std.mem.print(&name, "f{d}", .{i}), "x\n");
            }
            if (case.existing) try repo.exec(io, &.{ "add", "-A" });
            var at: usize = 0;
            while (at < case.settings.len) : (at += 2) try repo.exec(io, &.{ "config", case.settings[at], case.settings[at + 1] });
            try repo.writeFile(io, "new", "y\n");
            if (by_git) {
                try repo.exec(io, &.{ "add", "-A" });
            } else {
                var native = try repo_mod.Repository.open(gpa, io, repo.dir, .{});
                defer native.deinit(io);
                var locked = try native.lockIndex(io);
                defer locked.deinit(io);
                var state = try native.loadWorktree(io, .{ .filters = .none });
                defer state.deinit(io);
                _ = try worktree.addAll(gpa, io, repo.dir, .{ .index = &locked.index, .db = native.objectDatabase() }, .{ .rules = state.rules(), .programs = null });
                try locked.commit(io);
            }
            const git_dir = try repo.gitDir(io);
            defer git_dir.close(io);
            read[side] = try index_mod.Index.read(gpa, io, git_dir, "index", .{ .git_dir = .of(git_dir), .kind = .sha1, .timestamp_resolution = .nanosecond });
        }
        defer for (&read) |*i| i.deinit();
        const theirs = &read[0];
        const ours = &read[1];
        errdefer std.debug.print("index case {d}\n", .{n});
        try expect.equal(theirs.version, ours.version);
        try expect.equal(theirs.hash_was_skipped, ours.hash_was_skipped);
        try expect.equal(theirs.had_end_of_index_entries, ours.had_end_of_index_entries);
        try expect.equal(theirs.entry_offset_blocks, ours.entry_offset_blocks);
        try expect.equal(theirs.entries.items.len, ours.entries.items.len);
    }
}

test "core.ignoreStat marks what an add and a write take the stat of, as git's does" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    const Step = enum { add_all, add_changed, checkout_index };
    for ([_]Step{ .add_all, .add_changed, .checkout_index }) |step| {
        var listed: [2][]u8 = undefined;
        for (0..2, [_]bool{ true, false }) |side, by_git| {
            var repo = try testgit.Repo.init(gpa, io, &.{});
            defer repo.deinit();
            for ([_][]const u8{ "a", "b", "dir/c" }) |path| try repo.writeFile(io, path, path);
            // Dated back, so that racy timing -- which a git built without
            // nanosecond times reckons by the second -- decides nothing.
            const past: i96 = (std.Io.Clock.real.now(io).toSeconds() - 3600) * std.time.ns_per_s;
            for ([_][]const u8{ "a", "b", "dir/c" }) |path| try fs_mod.setTimestamps(io, repo.dir, path, .{ .modify_timestamp = .{ .new = .{ .nanoseconds = past } } });
            if (step != .add_all) {
                try repo.exec(io, &.{ "add", "-A" });
                try repo.writeFile(io, "b", "changed\n");
                if (step == .checkout_index) try repo.dir.deleteFile(io, "a");
            }
            try repo.exec(io, &.{ "config", "core.ignoreStat", "true" });
            if (by_git) switch (step) {
                .add_all, .add_changed => try repo.exec(io, &.{ "add", "-A" }),
                .checkout_index => try repo.exec(io, &.{ "checkout-index", "-f", "-u", "--", "a" }),
            } else {
                var native = try repo_mod.Repository.open(gpa, io, repo.dir, .{});
                defer native.deinit(io);
                var locked = try native.lockIndex(io);
                defer locked.deinit(io);
                var state = try native.loadWorktree(io, .{ .filters = .none });
                defer state.deinit(io);
                const rules = state.rules();
                switch (step) {
                    .add_all, .add_changed => _ = try worktree.addAll(gpa, io, repo.dir, .{ .index = &locked.index, .db = native.objectDatabase() }, .{ .rules = rules, .programs = null }),
                    .checkout_index => {
                        const entry = locked.index.find("a").?.*;
                        _ = try worktree.writePaths(gpa, io, repo.dir, .{ .index = &locked.index, .db = native.objectDatabase(), .writes = &.{.{
                            .path = "a",
                            .blob = .{ .mode = entry.mode, .oid = entry.oid },
                        }}, .force = true }, .{ .rules = rules, .programs = null });
                    },
                }
                try locked.commit(io);
            }
            listed[side] = try repo.run(io, &.{ "ls-files", "-v" });
        }
        defer for (listed) |l| gpa.free(l);
        std.testing.expectEqualStrings(listed[0], listed[1]) catch |err| {
            std.debug.print("ignoreStat step {t}\n", .{step});
            return err;
        };
    }
}

test "init takes its branch, object format and ref format from the user's configuration, as git init does" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    const testremote = @import("../testing/remote.zig");
    const Case = struct { global: []const u8, overrides: []const []const u8 = &.{} };
    const cases = [_]Case{
        .{ .global = "" },
        .{ .global = "[init]\n\tdefaultBranch = trunk\n" },
        .{ .global = "[init]\n\tdefaultObjectFormat = sha256\n" },
        .{ .global = "[init]\n\tdefaultRefFormat = reftable\n" },
        .{ .global = "[feature]\n\texperimental = true\n" },
        .{ .global = "[feature]\n\texperimental = true\n[init]\n\tdefaultRefFormat = files\n" },
        .{ .global = "[init]\n\tdefaultRefFormat = bogus\n[feature]\n\texperimental = true\n" },
        .{ .global = "[init]\n\tdefaultObjectFormat = bogus\n" },
        .{ .global = "[init]\n\tdefaultBranch = trunk\n", .overrides = &.{"init.defaultBranch=fromcli"} },
        .{ .global = "[init]\n\tdefaultBranch = a..b\n" },
        .{ .global = "[init]\n\tdefaultSubmodulePathConfig = true\n" },
        .{ .global = "[init]\n\tdefaultSubmodulePathConfig = true\n\tdefaultObjectFormat = sha256\n" },
    };
    for (cases, 0..) |case, n| {
        var root = std.testing.tmpDir(.{ .iterate = true });
        defer root.cleanup();
        const home = try testremote.absolutePath(gpa, io, root.dir);
        defer gpa.free(home);
        var env = try testgit.isolatedEnviron(gpa, home);
        defer env.deinit();
        try root.dir.writeFile(io, .{ .sub_path = ".gitconfig", .data = case.global });

        var args: std.ArrayList([]const u8) = .empty;
        defer args.deinit(gpa);
        for (case.overrides) |o| try args.appendSlice(gpa, &.{ "-c", o });
        try args.appendSlice(gpa, &.{ "init", "-q", "by-git" });
        const git_init = testremote.gitInputEnv(gpa, io, root.dir, &env, args.items, "", false);
        if (git_init) |out| gpa.free(out) else |_| {}

        try root.dir.createDirPath(io, "by-relic");
        var dir = try root.dir.openDir(io, "by-relic", .{ .iterate = true });
        defer dir.close(io);
        const made = repo_mod.Repository.create(gpa, io, dir, .{
            .user_config = .{ .global = .{ .dir = .of(root.dir), .sub_path = ".gitconfig" }, .home = home, .command = case.overrides },
        });
        if (made) |repo_const| {
            var repo = repo_const;
            repo.deinit(io);
        } else |err| {
            errdefer std.debug.print("init case {d}: relic {t}\n", .{ n, err });
            try expect.failure(error.GitFailed, git_init);
            try expect.equal(error.InvalidBranchName, err);
            continue;
        }
        _ = git_init catch |err| {
            std.debug.print("init case {d}: git failed, relic made one\n", .{n});
            return err;
        };
        for ([_][]const []const u8{
            &.{ "symbolic-ref", "HEAD" },
            &.{ "rev-parse", "--show-object-format" },
            &.{ "rev-parse", "--show-ref-format" },
            &.{ "config", "--get-regexp", "^extensions\\.|^core\\.repositoryformatversion" },
        }) |query| {
            var theirs_dir = try root.dir.openDir(io, "by-git", .{});
            defer theirs_dir.close(io);
            const theirs = testremote.gitInputEnv(gpa, io, theirs_dir, &env, query, "", false) catch try gpa.dupe(u8, "(none)");
            defer gpa.free(theirs);
            const ours = testremote.gitInputEnv(gpa, io, dir, &env, query, "", false) catch try gpa.dupe(u8, "(none)");
            defer gpa.free(ours);
            std.testing.expectEqualStrings(theirs, ours) catch |err| {
                std.debug.print("init case {d}: {s}\n", .{ n, query[0] });
                return err;
            };
        }
    }
}

test "core.lockfilePid: a lock relic holds names relic to git, as git's own do" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var repo = try testgit.Repo.init(gpa, io, &.{});
    defer repo.deinit();
    try repo.writeFile(io, "a", "a\n");
    for ([_]bool{ false, true }) |on| {
        try repo.exec(io, &.{ "config", "core.lockfilePid", if (on) "true" else "false" });
        var native = try repo_mod.Repository.open(gpa, io, repo.dir, .{});
        defer native.deinit(io);
        var locked = try native.lockIndex(io);
        defer locked.deinit(io);
        repo.report_failures = false;
        var ran = try repo.capture(io, &.{ "add", "a" });
        defer ran.deinit(gpa);
        repo.report_failures = true;
        try std.testing.expect(ran.code != 0);
        var want: [64]u8 = undefined;
        const named = try std.mem.print(&want, "held by process {d}", .{fs_mod.currentPid()});
        try expect.equal(on, std.mem.find(u8, ran.stderr, named) != null);
    }
}

test "core.filesRefLockTimeout: how long a loose ref's lock is waited for, as git waits" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var repo = try testgit.Repo.init(gpa, io, &.{});
    defer repo.deinit();
    try repo.writeFile(io, "a", "a\n");
    try repo.exec(io, &.{ "add", "a" });
    try repo.exec(io, &.{ "commit", "-qm", "a" });
    const head = try repo.line(io, &.{ "rev-parse", "HEAD" });
    defer gpa.free(head);
    // Held by another writer, which never lets go.
    try repo.writeFile(io, ".git/refs/heads/held.lock", "");
    const Case = struct { setting: ?[]const u8, at_least_ms: i64, at_most_ms: i64 };
    for ([_]Case{
        .{ .setting = "0", .at_least_ms = 0, .at_most_ms = 50 },
        .{ .setting = null, .at_least_ms = 70, .at_most_ms = 2000 },
        .{ .setting = "400", .at_least_ms = 290, .at_most_ms = 4000 },
    }) |case| {
        if (case.setting) |s| try repo.exec(io, &.{ "config", "core.filesRefLockTimeout", s }) else {
            // Unset or never set, git exits 5 either way: the default is what is asked for.
            repo.report_failures = false;
            repo.exec(io, &.{ "config", "--unset", "core.filesRefLockTimeout" }) catch |err| std.debug.assert(err == error.GitFailed);
            repo.report_failures = true;
        }
        var native = try repo_mod.Repository.open(gpa, io, repo.dir, .{});
        defer native.deinit(io);
        const oid = try Oid.parse(.sha1, head);
        var tx = native.beginRefs(null);
        defer tx.deinit(io);
        try tx.update("refs/heads/held", .{ .direct = oid }, .any);
        const started = std.Io.Clock.awake.now(io);
        try expect.failure(error.LockHeld, tx.commit(io, null));
        const waited = started.durationTo(std.Io.Clock.awake.now(io)).toMilliseconds();
        std.testing.expect(waited >= case.at_least_ms and waited <= case.at_most_ms) catch |err| {
            std.debug.print("filesRefLockTimeout {?s}: waited {d} ms\n", .{ case.setting, waited });
            return err;
        };
    }
}

test "core.configLockTimeout: how long a configuration file's lock is waited for, as git 2.56 waits" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var repo = try testgit.Repo.init(gpa, io, &.{});
    defer repo.deinit();
    const Case = struct { setting: ?[]const u8, at_least_ms: i64, at_most_ms: i64 };
    for ([_]Case{
        .{ .setting = "0", .at_least_ms = 0, .at_most_ms = 50 },
        .{ .setting = null, .at_least_ms = 700, .at_most_ms = 6000 },
        .{ .setting = "300", .at_least_ms = 200, .at_most_ms = 3000 },
    }) |case| {
        repo.dir.deleteFile(io, ".git/config.lock") catch |err| std.debug.assert(err == error.FileNotFound);
        if (case.setting) |s| try repo.exec(io, &.{ "config", "core.configLockTimeout", s }) else {
            // Unset or never set, git exits 5 either way: the default is what is asked for.
            repo.report_failures = false;
            repo.exec(io, &.{ "config", "--unset", "core.configLockTimeout" }) catch |err| std.debug.assert(err == error.GitFailed);
            repo.report_failures = true;
        }
        var native = try repo_mod.Repository.open(gpa, io, repo.dir, .{});
        defer native.deinit(io);
        // Held by another writer, which never lets go.
        try repo.writeFile(io, ".git/config.lock", "");
        const started = std.Io.Clock.awake.now(io);
        try expect.failure(error.LockHeld, native.writeConfig(io, .local, &.{.{ .set = .{ .name = "fixture.held", .value = "yes" } }}, .{}));
        const waited = started.durationTo(std.Io.Clock.awake.now(io)).toMilliseconds();
        std.testing.expect(waited >= case.at_least_ms and waited <= case.at_most_ms) catch |err| {
            std.debug.print("configLockTimeout {?s}: waited {d} ms\n", .{ case.setting, waited });
            return err;
        };
    }
}

test "core.hideDotFiles and core.unsetenvvars, read on Windows as git for Windows reads them" {
    if (builtin.target.os.tag != .windows) return error.SkipZigTest;
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    for ([_]struct { setting: ?[]const u8, hidden: bool }{
        .{ .setting = null, .hidden = true },
        .{ .setting = "dotGitOnly", .hidden = true },
        .{ .setting = "false", .hidden = false },
    }) |case| {
        var tmp = std.testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        var overrides: std.ArrayList([]const u8) = .empty;
        defer overrides.deinit(gpa);
        var buf: [64]u8 = undefined;
        if (case.setting) |s| try overrides.append(gpa, try std.mem.print(&buf, "core.hideDotFiles={s}", .{s}));
        var repo = try repo_mod.Repository.create(gpa, io, tmp.dir, .{ .default_branch = "main", .user_config = .{ .command = overrides.items } });
        defer repo.deinit(io);
        const found = (try fs_mod.permissionsAt(io, tmp.dir, ".git")).?;
        try expect.equal(case.hidden, @as(u32, @backingInt(found.permissions)) & 0x2 != 0);
    }
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var repo = try repo_mod.Repository.create(gpa, io, tmp.dir, .{ .default_branch = "main" });
    defer repo.deinit(io);
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    const with = repo.programs(.{ .environ = &env });
    try expect.equal(@as(usize, 1), with.unset.len);
    try std.testing.expectEqualStrings("PERL5LIB", with.unset[0]);
}

test "core.preferSymlinkRefs: a symbolic ref written as a link, and one git linked read as symbolic, as git's do" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var linked: [2][]u8 = undefined;
    for (0..2, [_]bool{ true, false }) |side, by_git| {
        var repo = try testgit.Repo.init(gpa, io, &.{});
        defer repo.deinit();
        try repo.writeFile(io, "a", "a\n");
        try repo.exec(io, &.{ "add", "a" });
        try repo.exec(io, &.{ "commit", "-qm", "a" });
        try repo.exec(io, &.{ "branch", "other" });
        try repo.exec(io, &.{ "config", "core.preferSymlinkRefs", "true" });
        if (by_git) {
            try repo.exec(io, &.{ "symbolic-ref", "HEAD", "refs/heads/other" });
            // relic reads git's link as the symbolic ref it is.
            var native = try repo_mod.Repository.open(gpa, io, repo.dir, .{});
            defer native.deinit(io);
            const head = (try native.head(io)).?;
            defer gpa.free(head.name);
            try std.testing.expectEqualStrings("refs/heads/other", head.name);
        } else {
            var native = try repo_mod.Repository.open(gpa, io, repo.dir, .{});
            defer native.deinit(io);
            var tx = native.beginRefs(null);
            defer tx.deinit(io);
            try tx.update("HEAD", .{ .symbolic = "refs/heads/other" }, .any);
            try tx.commit(io, null);
        }
        var buf: [256]u8 = undefined;
        const len = try repo.dir.readLink(io, ".git/HEAD", &buf);
        linked[side] = try gpa.dupe(u8, buf[0..len]);
        try expect.failure(error.FileNotFound, repo.dir.access(io, ".git/HEAD.lock", .{}));
        const status = try repo.run(io, &.{ "symbolic-ref", "HEAD" });
        defer gpa.free(status);
        try std.testing.expectEqualStrings("refs/heads/other\n", status);
    }
    defer for (linked) |l| gpa.free(l);
    try std.testing.expectEqualStrings(linked[0], linked[1]);
}

test "core.createObject: what relic writes under either mode git reads, and a mode git does not know is refused" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    for ([_][]const u8{ "link", "rename" }) |mode| {
        var repo = try testgit.Repo.init(gpa, io, &.{});
        defer repo.deinit();
        try repo.exec(io, &.{ "config", "core.createObject", mode });
        try repo.writeFile(io, "a", "content\n");
        const hex = try repo.line(io, &.{ "hash-object", "a" });
        defer gpa.free(hex);

        var native = try repo_mod.Repository.open(gpa, io, repo.dir, .{});
        defer native.deinit(io);
        // New: written, and readable by git.
        _ = try native.objectDatabase().write(io, .blob, "content\n");
        const shown = try repo.run(io, &.{ "cat-file", "-p", hex });
        defer gpa.free(shown);
        try std.testing.expectEqualStrings("content\n", shown);
    }
    var repo = try testgit.Repo.init(gpa, io, &.{});
    defer repo.deinit();
    try repo.exec(io, &.{ "config", "core.createObject", "copy" });
    try expect.failure(error.MalformedValue, repo_mod.Repository.open(gpa, io, repo.dir, .{}));
}

/// How many calls through `faults` made, changed or removed something.
fn writesOf(faults: *const shakedown.FaultIo) u64 {
    var made: u64 = 0;
    for ([_]shakedown.IoCall{
        .dirCreateDir,        .dirCreateDirPath,   .dirCreateDirPathOpen, .dirCreateFile,
        .dirCreateFileAtomic, .dirDeleteFile,      .dirDeleteDir,         .dirRename,
        .dirRenamePreserve,   .dirSymLink,         .dirHardLink,          .fileWritePositional,
        .fileSetLength,       .fileSetPermissions, .fileSetTimestamps,    .file_write_streaming,
    }) |call| made += faults.count(call);
    return made;
}

test "opening, reading a log and comparing trees write nothing in a read-only repository" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    const diff = @import("../diff/diff.zig");
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    for ([_][]const u8{ "one\n", "two\n" }) |text| {
        try git.writeFile(io, "a", text);
        try git.exec(io, &.{ "add", "a" });
        try git.exec(io, &.{ "commit", "-q", "-m", "change" });
    }
    const old = try git.line(io, &.{ "rev-parse", "HEAD~1^{tree}" });
    defer gpa.free(old);
    const new = try git.line(io, &.{ "rev-parse", "HEAD^{tree}" });
    defer gpa.free(new);

    // Every call is counted, so that a write the file system would refuse
    // here and allow elsewhere shows.
    const faults = try shakedown.FaultIo.init(gpa, io, .{});
    defer faults.deinit();
    var repo = try repo_mod.Repository.open(gpa, faults.io(), git.dir, .{});
    defer repo.deinit(io);
    var log = try repo.readLog(faults.io(), "HEAD");
    defer log.deinit();
    try expect.equal(@as(usize, 2), log.entries.len);
    var changes = try diff.tree(gpa, faults.io(), repo.objectDatabase(), .{ .old = try Oid.parse(.sha1, old), .new = try Oid.parse(.sha1, new) }, .{});
    defer changes.deinit();
    try expect.equal(@as(usize, 1), changes.items.len);
    try expect.equal(@as(u64, 0), writesOf(faults));
}

test "how finely times are kept is measured once, by the first index, and the file that measures it goes" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    try git.writeFile(io, "a", "one\n");
    try git.exec(io, &.{ "add", "a" });

    const faults = try shakedown.FaultIo.init(gpa, io, .{});
    defer faults.deinit();
    var repo = try repo_mod.Repository.open(gpa, faults.io(), git.dir, .{});
    defer repo.deinit(io);
    var first = try repo.openIndex(faults.io());
    defer first.deinit();
    try std.testing.expect(first.timestamp_resolution.measured);
    try std.testing.expect(first.timestamp_resolution.ns >= 1);
    try std.testing.expect(first.timestamp_resolution.ns <= std.time.ns_per_s);
    try expect.equal(@as(u64, 1), faults.count(.dirCreateFile));

    var again = try repo.openIndexAt(faults.io(), repo.gitDirectory(), "index");
    defer again.deinit();
    var state = try repo.loadWorktree(faults.io(), .{ .filters = .none });
    defer state.deinit(io);
    const rules = state.rules();
    const kept = try repo.timestampResolution(faults.io());
    for ([_]fs_mod.Resolution{ again.timestamp_resolution, rules.timestamp_resolution, kept }) |resolution| {
        try expect.equal(first.timestamp_resolution, resolution);
    }
    try expect.equal(@as(u64, 1), faults.count(.dirCreateFile));

    var git_dir = try git.gitDir(io);
    defer git_dir.close(io);
    var entries = git_dir.iterate();
    while (try entries.next(io)) |entry| try std.testing.expect(!std.mem.startsWith(u8, entry.name, "relic_tres_"));

    // Where no file can be made, every nanosecond is believed.
    var exact = try repo_mod.Repository.open(gpa, io, git.dir, .{});
    defer exact.deinit(io);
    var unwritable: testing_io.Unwritable = .init(io, .{});
    try expect.equal(fs_mod.Resolution.nanosecond, try exact.timestampResolution(unwritable.io()));
}

test "a repository archived is not written to, nor its times measured" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    const archive = @import("../archive/archive.zig");
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    try git.writeFile(io, "a", "one\n");
    try git.exec(io, &.{ "add", "a" });
    try git.exec(io, &.{ "commit", "-q", "-m", "one" });
    const head = try git.line(io, &.{ "rev-parse", "HEAD" });
    defer gpa.free(head);

    const faults = try shakedown.FaultIo.init(gpa, io, .{});
    defer faults.deinit();
    var repo = try repo_mod.Repository.open(gpa, faults.io(), git.dir, .{});
    defer repo.deinit(io);
    for ([_]bool{ false, true }) |worktree_attributes| {
        var out: Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        try archive.archive(gpa, faults.io(), &out.writer, .{ .repo = &repo, .treeish = try Oid.parse(.sha1, head) }, .{ .worktree_attributes = worktree_attributes, .grants = .{ .programs = null, .hooks = null, .filters = .configured } });
        try std.testing.expect(out.written().len != 0);
    }
    var apart = try repo.loadWorktree(faults.io(), .{ .filters = .configured, .attributes = .global });
    defer apart.deinit(io);
    try expect.equal(fs_mod.Resolution.nanosecond, apart.rules().timestamp_resolution);
    try expect.equal(@as(u64, 0), writesOf(faults));

    // The working tree's own files are compared by their times, so there
    // the file system is asked.
    var own = try repo.loadWorktree(faults.io(), .{ .filters = .none });
    defer own.deinit(io);
    try std.testing.expect(own.rules().timestamp_resolution.measured);
    try std.testing.expect(writesOf(faults) != 0);
}

test "the rules a repository gives hold its attributes, its ignore rules and its required filters" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    try git.setConfig(io, "filter.needed.required", "true");
    try git.setConfig(io, "filter.spare.required", "false");
    try git.setConfig(io, "core.checkRoundtripEncoding", "UTF-16");
    try git.writeFile(io, ".git/info/exclude", "*.log\n");
    try git.writeFile(io, ".git/info/attributes", "*.dos text eol=crlf\n*.up filter=needed\n*.any filter=spare\n");
    try git.writeFile(io, "skip.log", "ignored\n");
    try git.writeFile(io, "a.dos", "one\r\ntwo\r\n");
    try git.writeFile(io, "a.any", "kept\n");

    var repo = try repo_mod.Repository.open(gpa, io, git.dir, .{});
    defer repo.deinit(io);
    var state = try repo.loadWorktree(io, .{ .filters = .none });
    defer state.deinit(io);
    const rules = state.rules();
    try expect.equal(@as(usize, 1), rules.filters.without.len);
    try std.testing.expectEqualStrings("needed", rules.filters.without[0]);
    try std.testing.expectEqualStrings("UTF-16", rules.core.check_roundtrip_encoding);

    const theirs = theirs: {
        var twin = try testgit.Repo.copyOfUnrefreshed(gpa, io, &git);
        defer twin.deinit();
        try twin.exec(io, &.{ "add", "-A" });
        break :theirs try twin.run(io, &.{ "ls-files", "-s" });
    };
    defer gpa.free(theirs);
    {
        var locked = try repo.lockIndex(io);
        defer locked.deinit(io);
        _ = try worktree.addAll(gpa, io, git.dir, .{ .index = &locked.index, .db = repo.objectDatabase() }, .{ .rules = rules, .programs = null });
        try locked.commit(io);
    }
    const ours = try git.run(io, &.{ "ls-files", "-s" });
    defer gpa.free(ours);
    try std.testing.expectEqualStrings(theirs, ours);

    // The required one has no driver, or one that may not run.
    try git.writeFile(io, "a.up", "raw\n");
    var configured = try repo.loadWorktree(io, .{ .filters = .configured });
    defer configured.deinit(io);
    var drivers = try repo.loadFilters(io, .{});
    defer drivers.deinit(io);
    var lent = try repo.loadWorktree(io, .{ .filters = .{ .drivers = &drivers } });
    defer lent.deinit(io);
    try std.testing.expect(lent.rules().filters.drivers == &drivers);
    for ([_]*repo_mod.Repository.WorktreeState{ &state, &configured, &lent }) |each| {
        var locked = try repo.lockIndex(io);
        defer locked.deinit(io);
        try expect.failure(error.UnsupportedAttribute, worktree.addAll(gpa, io, git.dir, .{ .index = &locked.index, .db = repo.objectDatabase() }, .{ .rules = each.rules(), .programs = null }));
        try std.testing.expect(locked.index.find("a.up") == null);
    }
}

test "a loaded working tree outlives a refresh of the configuration" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    try git.setConfig(io, "filter.a-filter-with-a-long-name.required", "true");
    try git.setConfig(io, "core.checkRoundtripEncoding", "UTF-16, SHIFT-JIS");
    var repo = try repo_mod.Repository.open(gpa, io, git.dir, .{});
    defer repo.deinit(io);
    var state = try repo.loadWorktree(io, .{ .filters = .none });
    defer state.deinit(io);
    const rules = state.rules();

    // Read again after another program wrote it, and replaced from here.
    try git.exec(io, &.{ "config", "--unset", "filter.a-filter-with-a-long-name.required" });
    try git.exec(io, &.{ "config", "--unset", "core.checkRoundtripEncoding" });
    try std.testing.expect(try repo.refreshConfig(io, .{}));
    try repo.editConfig(io, &.{.{ .name = "filter.other.required", .value = "true" }}, .{});

    try expect.equal(@as(usize, 1), rules.filters.without.len);
    try std.testing.expectEqualStrings("a-filter-with-a-long-name", rules.filters.without[0]);
    try std.testing.expectEqualStrings("UTF-16, SHIFT-JIS", rules.core.check_roundtrip_encoding);
    var again = try repo.loadWorktree(io, .{ .filters = .none });
    defer again.deinit(io);
    try std.testing.expectEqualStrings("other", again.rules().filters.without[0]);
    try std.testing.expectEqualStrings("SHIFT-JIS", again.rules().core.check_roundtrip_encoding);
}

test "a cancel that lands in finding a repository is returned, never taken for no repository there" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "main");
    var main_dir = try tmp.dir.openDir(io, "main", .{ .iterate = true });
    defer main_dir.close(io);
    var made = try repo_mod.Repository.create(gpa, io, main_dir, .{ .default_branch = "main" });
    made.deinit(io);
    // Found by climbing from below a working tree, and through a `.git`
    // file naming the git directory, as a linked worktree has.
    try tmp.dir.createDirPath(io, "main/a/b");
    try tmp.dir.createDirPath(io, "linked/c");
    try tmp.dir.writeFile(io, .{ .sub_path = "linked/.git", .data = "gitdir: ../main/.git\n" });

    const Open = struct {
        root: Io.Dir,
        from: []const u8,
        pub fn setUp(_: *@This(), _: *shakedown.FaultIo) !void {}
        pub fn run(o: *@This(), run_io: Io) !void {
            var start = try o.root.openDir(run_io, o.from, .{ .iterate = true });
            defer start.close(run_io);
            var repo = try repo_mod.Repository.open(std.testing.allocator, run_io, start, .{});
            repo.deinit(run_io);
        }
        pub fn check(_: *@This(), check_io: Io, result: anyerror!void, injected: ?shakedown.Injected) !void {
            try testing_io.cancelKept(check_io, result, injected);
        }
        pub fn tearDown(_: *@This()) void {}
    };
    for ([_][]const u8{ "main/a/b", "linked/c" }) |from| {
        var open: Open = .{ .root = tmp.dir, .from = from };
        try testing_io.everyCancel(gpa, io, &open);
    }
}

test "a cancel that lands in finding the branches the worktrees hold is returned, not taken for a worktree that is not there" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    const head_mod = @import("head.zig");
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    try git.exec(io, &.{ "commit", "-q", "--allow-empty", "-m", "one" });
    // The main worktree alone: a linked one is listed by
    // `checkout.worktrees.list`, whose own reads are its file's to answer.
    var repo = try repo_mod.Repository.open(gpa, io, git.dir, .{});
    defer repo.deinit(io);

    const Find = struct {
        repo: *repo_mod.Repository,
        pub fn setUp(_: *@This(), _: *shakedown.FaultIo) !void {}
        pub fn run(f: *@This(), run_io: Io) !void {
            var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
            defer arena.deinit();
            const held = try head_mod.checkedOutBranches(arena.allocator(), run_io, f.repo);
            try std.testing.expect(held.contains("refs/heads/main"));
        }
        pub fn check(_: *@This(), check_io: Io, result: anyerror!void, injected: ?shakedown.Injected) !void {
            try testing_io.cancelKept(check_io, result, injected);
        }
        pub fn tearDown(_: *@This()) void {}
    };
    var find: Find = .{ .repo = &repo };
    try testing_io.everyCancel(gpa, io, &find);
}

test "a commit-graph is given only where git would read one: shallow, replaced and core.commitGraph=false give none" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    for ([_][]const u8{ "one", "two", "three" }) |message| try git.exec(io, &.{ "commit", "-q", "--allow-empty", "-m", message });
    const first = try git.line(io, &.{ "rev-parse", "HEAD~2" });
    defer gpa.free(first);
    const second = try git.line(io, &.{ "rev-parse", "HEAD~1" });
    defer gpa.free(second);
    const other = try git.line(io, &.{ "commit-tree", "-m", "other", "HEAD^{tree}" });
    defer gpa.free(other);
    try git.exec(io, &.{ "commit-graph", "write", "--reachable" });
    // With its object gone the second commit is in the graph alone, so git
    // lists the history exactly where it reads the graph.
    var path_buf: [64]u8 = undefined;
    try git.dir.deleteFile(io, try std.mem.print(&path_buf, ".git/objects/{s}/{s}", .{ second[0..2], second[2..] }));

    const Case = struct { setting: ?struct { []const u8, []const u8 } = null, shallow: bool = false, replaced: bool = false, given: bool };
    const cases = [_]Case{
        .{ .given = true },
        .{ .setting = .{ "core.commitGraph", "true" }, .given = true },
        .{ .setting = .{ "core.commitGraph", "false" }, .given = false },
        .{ .shallow = true, .given = false },
        .{ .replaced = true, .given = false },
        .{ .replaced = true, .setting = .{ "core.useReplaceRefs", "false" }, .given = true },
    };
    for (cases, 0..) |case, i| {
        errdefer std.log.err("case {d}", .{i});
        if (case.setting) |setting| try git.exec(io, &.{ "config", setting[0], setting[1] });
        if (case.shallow) {
            const line = try gpa.print("{s}\n", .{first});
            defer gpa.free(line);
            try git.dir.writeFile(io, .{ .sub_path = ".git/shallow", .data = line });
        }
        if (case.replaced) try git.exec(io, &.{ "replace", first, other });

        var theirs = try git.capture(io, &.{ "rev-list", "HEAD" });
        defer theirs.deinit(gpa);
        try expect.equal(case.given, theirs.code == 0);
        var repo = try repo_mod.Repository.open(gpa, io, git.dir, .{});
        defer repo.deinit(io);
        var graph = try repo.objectDatabase().commitGraph(io);
        defer if (graph) |*g| g.deinit();
        try expect.equal(case.given, graph != null);

        if (case.setting) |setting| try git.exec(io, &.{ "config", "--unset", setting[0] });
        if (case.shallow) try git.dir.deleteFile(io, ".git/shallow");
        if (case.replaced) try git.exec(io, &.{ "replace", "-d", first });
    }

    // A handle takes another process's setting at its next refresh.
    var repo = try repo_mod.Repository.open(gpa, io, git.dir, .{});
    defer repo.deinit(io);
    try git.exec(io, &.{ "config", "core.commitGraph", "false" });
    var before = (try repo.objectDatabase().commitGraph(io)).?;
    before.deinit();
    try std.testing.expect(try repo.refreshConfig(io, .{}));
    try std.testing.expect(try repo.objectDatabase().commitGraph(io) == null);
    // A value git dies on refuses the repository.
    try git.exec(io, &.{ "config", "core.commitGraph", "perhaps" });
    try expect.failure(error.NotABoolean, repo_mod.Repository.open(gpa, io, git.dir, .{}));
}

test "core.logAllRefUpdates is read as git reads it: always, any boolean, or a value that refuses the repository" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    try git.exec(io, &.{ "commit", "-q", "--allow-empty", "-m", "one" });
    const start = try git.readFile(io, ".git/config");
    defer gpa.free(start);
    // A name with no `=`, and every spelling of a boolean, integers too.
    for ([_][]const u8{ "", " = true", " = YES", " = 1", " = 2", " = -1", " = 1k", " = always", " = ALWAYS", " =", " = false", " = off", " = 0" }, 0..) |value, i| {
        errdefer std.log.err("logallrefupdates{s}", .{value});
        const text = try gpa.print("{s}[core]\n\tlogallrefupdates{s}\n", .{ start, value });
        defer gpa.free(text);
        try git.writeFile(io, ".git/config", text);
        var repo = try repo_mod.Repository.open(gpa, io, git.dir, .{});
        defer repo.deinit(io);
        const head = (try repo.refStore().readOid(gpa, io, "HEAD")).?;
        for ([_][]const u8{ "refs/heads", "refs/tags" }) |kind| {
            var theirs_buffer: [32]u8 = undefined;
            var ours_buffer: [32]u8 = undefined;
            const theirs = try std.mem.print(&theirs_buffer, "{s}/git{d}", .{ kind, i });
            const ours = try std.mem.print(&ours_buffer, "{s}/relic{d}", .{ kind, i });
            try git.exec(io, &.{ "update-ref", "-m", "made", theirs, "HEAD" });
            var tx = repo.beginRefs(null);
            defer tx.deinit(io);
            try tx.create(ours, .{ .direct = head });
            try tx.commit(io, .{ .who = fixture_who, .message = "made", .policy = repo.reflogPolicy() });
            try expect.equal(try repo.refStore().logExists(gpa, io, theirs), try repo.refStore().logExists(gpa, io, ours));
        }
    }
    // A value git dies on refuses the repository.
    const text = try gpa.print("{s}[core]\n\tlogallrefupdates = perhaps\n", .{start});
    defer gpa.free(text);
    try git.writeFile(io, ".git/config", text);
    var theirs = try git.capture(io, &.{ "update-ref", "refs/heads/never", "HEAD" });
    defer theirs.deinit(gpa);
    try std.testing.expect(theirs.code != 0);
    try expect.failure(error.NotABoolean, repo_mod.Repository.open(gpa, io, git.dir, .{}));
}

test "the working tree is where core.worktree says, and none where core.bare says there is none, as git has it" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    try git.writeFile(io, "kept", "one\n");
    try git.exec(io, &.{ "add", "-A" });
    try git.exec(io, &.{ "commit", "-q", "-m", "one" });
    try git.exec(io, &.{ "worktree", "add", "-q", "linked" });
    try git.writeFile(io, "site/kept", "one\n");
    const start = try git.readFile(io, ".git/config");
    defer gpa.free(start);
    // Without the `bare = false` git init writes.
    const unsaid = try std.mem.replaceOwned(u8, gpa, start, "bare = false", "logallrefupdates = true");
    defer gpa.free(unsaid);

    const Case = struct { config: []const u8 = "", own: ?[]const u8 = null, unsaid: bool = false, fails: bool = false };
    const extension = "[core]\n\trepositoryformatversion = 1\n[extensions]\n\tworktreeConfig = true\n";
    const cases = [_]Case{
        .{},
        .{ .unsaid = true },
        .{ .config = "[core]\n\tbare = true\n" },
        .{ .config = "[core]\n\tworktree = ../site\n" },
        .{ .config = "[core]\n\tworktree = ../site\n", .unsaid = true },
        .{ .config = "[core]\n\tworktree = ../site\n\tbare = true\n" },
        .{ .config = "[core]\n\tworktree = ../gone\n", .fails = true },
        .{ .config = "[core]\n\tworktree = HEAD\n", .fails = true },
        .{ .config = "[core]\n\tworktree =\n", .fails = true },
        // Only the repository's own files say where the working tree is,
        // and the last of them that says decides.
        .{ .config = "[include]\n\tpath = named\n" },
        .{ .config = extension, .own = "[core]\n\tworktree = ../site\n" },
        .{ .config = extension, .own = "[core]\n\tbare = true\n" },
        .{ .config = extension ++ "[core]\n\tbare = true\n", .own = "[core]\n\tbare = false\n" },
    };
    try git.writeFile(io, ".git/named", "[core]\n\tworktree = ../site\n");
    for (cases, 0..) |case, i| {
        const text = try std.mem.concat(gpa, u8, &.{ if (case.unsaid) unsaid else start, case.config });
        defer gpa.free(text);
        try git.writeFile(io, ".git/config", text);
        if (case.own) |own| try git.writeFile(io, ".git/config.worktree", own);
        defer if (case.own != null) git.dir.deleteFile(io, ".git/config.worktree") catch {};
        for ([_][]const u8{ ".", ".git", "linked" }) |from| {
            errdefer std.log.err("case {d} from {s}", .{ i, from });
            var dir = try git.dir.openDir(io, from, .{ .iterate = true });
            defer dir.close(io);
            var bare = try git.capture(io, &.{ "-C", from, "rev-parse", "--is-bare-repository" });
            defer bare.deinit(gpa);
            if (case.fails and !std.mem.eql(u8, from, "linked")) {
                try std.testing.expect(bare.code != 0);
                var diagnostic = repo_mod.Diagnostic.init(gpa);
                defer diagnostic.deinit();
                try expect.failure(error.UnusableWorkTree, repo_mod.Repository.open(gpa, io, dir, .{ .discover = false, .diagnostics = &diagnostic }));
                try std.testing.expectEqualStrings("core.worktree", diagnostic.unsupported_setting);
                // What reads its objects and refs alone still can.
                for ([_]repo_mod.Repository.OpenOptions.CoreWorktree{ .optional, .ignored }) |taken| {
                    var served = try repo_mod.Repository.open(gpa, io, dir, .{ .discover = false, .core_worktree = taken });
                    defer served.deinit(io);
                    try std.testing.expect(!served.isBare());
                }
                continue;
            }
            try expect.equal(@as(u8, 0), bare.code);
            var top = try git.capture(io, &.{ "-C", from, "rev-parse", "--show-toplevel" });
            defer top.deinit(gpa);
            var repo = try repo_mod.Repository.open(gpa, io, dir, .{ .discover = false });
            defer repo.deinit(io);
            var again = try repo.openAgain(io);
            defer again.deinit(io);
            for ([_]*repo_mod.Repository{ &repo, &again }) |r| {
                try expect.equal(std.mem.eql(u8, std.mem.trimEnd(u8, bare.stdout, "\r\n"), "true"), r.isBare());
                try expect.equal(top.code == 0, r.workDirectory() != null);
                const work = r.workDirectory() orelse continue;
                const path = try fs_mod.realPathAlloc(gpa, io, work, ".");
                defer gpa.free(path);
                try std.testing.expectEqualStrings(std.mem.trimEnd(u8, top.stdout, "\r\n"), path);
            }
        }
    }
}
