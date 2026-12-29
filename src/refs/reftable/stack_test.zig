const std = @import("std");
const expect = @import("shakedown").expect;
const shakedown = @import("shakedown");
const seam = @import("airlock.testing");
const hash_mod = @import("../../hash/hash.zig");
const reftablestack_mod = @import("stack.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const object = @import("../../object/object.zig");
const refs = @import("../refs.zig");
const reflog = @import("../reflog.zig");
const reftable = @import("table.zig");
const testgit = @import("../../testing/git.zig");
const io_mod = @import("../../testing/io.zig");
const repo_mod = @import("../../repo/repo.zig");
const config_mod = @import("../../config/config.zig");

test "a zone is git's hhmm number both ways" {
    try expect.equal(@as(i16, 130), reftablestack_mod.zoneFromMinutes(90));
    try expect.equal(@as(i16, -500), reftablestack_mod.zoneFromMinutes(-300));
    try expect.equal(@as(i16, 90), reftablestack_mod.minutesFromZone(130));
    try expect.equal(@as(i16, -300), reftablestack_mod.minutesFromZone(-500));
    try expect.equal(@as(i16, 0), reftablestack_mod.minutesFromZone(0));
}

fn fixtureWho(when: i64) object.Signature {
    return .{ .name = "Fixture", .email = "fixture@example.com", .when_secs = when, .offset_minutes = 90 };
}

/// `git for-each-ref` as text, from a listing.
fn forEachRef(gpa: Allocator, listing: *const refs.Store.Listing) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var hex: [hash_mod.max_hex_len]u8 = undefined;
    for (listing.entries) |entry| {
        switch (entry.target) {
            .direct => |oid| try out.print(gpa, "{s} {s}\n", .{ entry.name, oid.hex(&hex) }),
            .symbolic => |target| try out.print(gpa, "{s} -> {s}\n", .{ entry.name, target }),
        }
    }
    return out.toOwnedSlice(gpa);
}

fn gitForEachRef(io: Io, repo: *testgit.Repo) ![]u8 {
    return repo.run(io, &.{ "for-each-ref", "--format=%(refname)%(if)%(symref)%(then) -> %(symref)%(else) %(objectname)%(end)" });
}

/// `git log -g` as text, from a log: newest first, the new name and the
/// message.
fn reflogText(gpa: Allocator, log: *const reflog.Log) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var hex: [hash_mod.max_hex_len]u8 = undefined;
    var i = log.entries.len;
    while (i > 0) {
        i -= 1;
        const e = log.entries[i];
        try out.print(gpa, "{s}\t{s}\n", .{ e.new.hex(&hex), e.message });
    }
    return out.toOwnedSlice(gpa);
}

fn gitReflog(io: Io, repo: *testgit.Repo, name: []const u8) ![]u8 {
    return repo.run(io, &.{ "log", "-g", "--format=%H%x09%gs", name, "--" });
}

test "a reftable repository git made is read through the refs API" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var git = try testgit.Repo.init(gpa, io, &.{"--ref-format=reftable"});
    defer git.deinit();
    try git.writeFile(io, "a.txt", "a\n");
    try git.exec(io, &.{ "add", "-A" });
    try git.exec(io, &.{ "commit", "-q", "-m", "one" });
    try git.exec(io, &.{ "branch", "topic" });
    try git.writeFile(io, "a.txt", "b\n");
    try git.exec(io, &.{ "commit", "-q", "-am", "two" });
    try git.exec(io, &.{ "tag", "-a", "-m", "annotated", "v1" });
    try git.exec(io, &.{ "tag", "light" });
    try git.exec(io, &.{ "branch", "gone" });
    try git.exec(io, &.{ "branch", "-D", "gone" });
    try git.exec(io, &.{ "symbolic-ref", "refs/heads/alias", "refs/heads/main" });
    try git.exec(io, &.{ "checkout", "-q", "topic" });

    var repo = try repo_mod.Repository.open(gpa, io, git.dir, .{});
    defer repo.deinit(io);
    try expect.equal(refs.Format.reftable, repo.refStore().refFormat());

    const head = (try repo.head(io)).?;
    defer gpa.free(head.name);
    try std.testing.expectEqualStrings("refs/heads/topic", head.name);
    const branch = (try repo.refStore().currentBranch(gpa, io)).?;
    defer gpa.free(branch);
    try std.testing.expectEqualStrings("topic", branch);
    try std.testing.expect(try repo.refStore().read(gpa, io, "refs/heads/gone") == null);

    var listing = try repo.refStore().list(gpa, io, "refs/");
    defer listing.deinit();
    const ours = try forEachRef(gpa, &listing);
    defer gpa.free(ours);
    const theirs = try gitForEachRef(io, &git);
    defer gpa.free(theirs);
    try std.testing.expectEqualStrings(theirs, ours);
    // git records the annotated tag's target beside it.
    try std.testing.expect(listing.find("refs/tags/v1").?.peeled != null);

    for ([_][]const u8{ "HEAD", "refs/heads/main", "refs/heads/topic" }) |name| {
        var log = try repo.readLog(io, name);
        defer log.deinit();
        const text = try reflogText(gpa, &log);
        defer gpa.free(text);
        const expected = try gitReflog(io, &git, name);
        defer gpa.free(expected);
        try std.testing.expectEqualStrings(expected, text);
        try std.testing.expect(log.entries.len > 0);
    }
}

test "what this writes into a reftable repository git reads, logs and all" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var repo = try repo_mod.Repository.create(gpa, io, tmp.dir, .{ .default_branch = "main", .ref_format = .reftable });
    defer repo.deinit(io);

    const tree = try repo.objectDatabase().write(io, .tree, "");
    var commits: [12]hash_mod.Oid = undefined;
    var parent: ?hash_mod.Oid = null;
    for (&commits, 0..) |*c, i| {
        c.* = try repo.writeCommit(io, .{
            .tree = tree,
            .parents = if (parent) |p| &.{p} else &.{},
            .author = fixtureWho(1_700_000_000 + @as(i64, @intCast(i))),
            .committer = fixtureWho(1_700_000_000 + @as(i64, @intCast(i))),
            .message = "a commit\n",
        }, .{});
        parent = c.*;
    }
    const tag = try repo.writeTag(io, .{
        .target = commits[3],
        .target_type = .commit,
        .name = "v1",
        .tagger = fixtureWho(1_700_000_100),
        .message = "a tag\n",
    }, .{ .diagnostics = null });

    // One transaction per commit, each moving main and HEAD's log with it,
    // and the geometric rule compacting as they pile up.
    for (commits, 0..) |c, i| {
        var tx = repo.beginRefs(null);
        defer tx.deinit(io);
        try tx.update("refs/heads/main", .{ .direct = c }, if (i == 0) .must_not_exist else .{ .matches = commits[i - 1] });
        try tx.update("HEAD", .{ .symbolic = "refs/heads/main" }, .any);
        try tx.commit(io, .{ .who = fixtureWho(1_700_000_000 + @as(i64, @intCast(i))), .message = "commit: a commit" });
    }
    {
        var tx = repo.beginRefs(null);
        defer tx.deinit(io);
        try tx.create("refs/tags/v1", .{ .direct = tag });
        try tx.create("refs/heads/topic", .{ .direct = commits[5] });
        try tx.create("refs/heads/doomed", .{ .direct = commits[6] });
        try tx.create("refs/heads/link", .{ .symbolic = "refs/heads/topic" });
        try tx.commit(io, .{ .who = fixtureWho(1_700_000_200), .message = "branch: made" });
    }
    {
        var tx = repo.beginRefs(null);
        defer tx.deinit(io);
        try tx.delete("refs/heads/doomed", .must_exist);
        try tx.commit(io, .{ .who = fixtureWho(1_700_000_300), .message = "branch: deleted" });
    }

    // Compaction kept the stack short.
    {
        var dir = try repo.gitDirectory().openDir(io, "reftable", .{});
        defer dir.close(io);
        var stack = try reftablestack_mod.Stack.load(gpa, io, dir, .sha1);
        defer stack.deinit();
        try std.testing.expect(stack.tables.len < 6);
        for (stack.tables) |*t| try t.verify(gpa);
    }

    var git: testgit.Repo = .{ .gpa = gpa, .tmp = undefined, .dir = tmp.dir };
    try git.exec(io, &.{ "fsck", "--no-progress" });
    try refsVerify(io, &git, &.{});
    const shown = try git.run(io, &.{ "show-ref", "--head", "-d" });
    defer gpa.free(shown);
    var hex: [hash_mod.max_hex_len]u8 = undefined;
    var tag_hex: [hash_mod.max_hex_len]u8 = undefined;
    var peel_hex: [hash_mod.max_hex_len]u8 = undefined;
    var topic_hex: [hash_mod.max_hex_len]u8 = undefined;
    const want = try gpa.print("{s} HEAD\n{s} refs/heads/link\n{s} refs/heads/main\n{s} refs/heads/topic\n{s} refs/tags/v1\n{s} refs/tags/v1^{{}}\n", .{
        commits[11].hex(&hex),
        commits[5].hex(&topic_hex),
        commits[11].hex(&hex),
        commits[5].hex(&topic_hex),
        tag.hex(&tag_hex),
        commits[3].hex(&peel_hex),
    });
    defer gpa.free(want);
    try std.testing.expectEqualStrings(want, shown);

    var log = try repo.readLog(io, "refs/heads/main");
    defer log.deinit();
    try expect.equal(@as(usize, 12), log.entries.len);
    const ours = try reflogText(gpa, &log);
    defer gpa.free(ours);
    const theirs = try gitReflog(io, &git, "refs/heads/main");
    defer gpa.free(theirs);
    try std.testing.expectEqualStrings(theirs, ours);
    const head_log = try gitReflog(io, &git, "HEAD");
    defer gpa.free(head_log);
    try expect.equal(@as(usize, 12), std.mem.count(u8, head_log, "\n"));
    // The deleted branch's log went with it.
    var doomed = try repo.readLog(io, "refs/heads/doomed");
    defer doomed.deinit();
    try expect.equal(@as(usize, 0), doomed.entries.len);

    // And git's own next write lands on the stack this left.
    try git.exec(io, &.{ "branch", "after", "main" });
    try git.exec(io, &.{"pack-refs"});
    const after = (try repo.refStore().read(gpa, io, "refs/heads/after")).?;
    try std.testing.expect(after.direct.eql(commits[11]));
}

test "a table written for a transaction is the table git writes for it" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    // `update-ref --stdin`'s symref-create is git 2.46's.
    var twins: [2]testgit.Repo = undefined;
    var made: usize = 0;
    defer for (twins[0..made]) |*t| t.deinit();
    var blob_text: []u8 = &.{};
    defer gpa.free(blob_text);
    var tag_text: []u8 = &.{};
    defer gpa.free(tag_text);
    for (&twins) |*t| {
        t.* = try testgit.Repo.init(gpa, io, &.{"--ref-format=reftable"});
        made += 1;
        // Objects written the same way in both, so both have the same names:
        // a blob, and an annotated tag of it with a fixed date.
        try t.writeFile(io, "blob.txt", "the same blob\n");
        gpa.free(blob_text);
        blob_text = try t.line(io, &.{ "hash-object", "-w", "blob.txt" });
        const tag_body = try gpa.print("object {s}\ntype blob\ntag v1\ntagger Fixture <fixture@example.com> 1700000000 +0000\n\nannotated\n", .{blob_text});
        defer gpa.free(tag_body);
        try t.writeFile(io, "tag.txt", tag_body);
        gpa.free(tag_text);
        tag_text = try t.line(io, &.{ "hash-object", "-t", "tag", "-w", "tag.txt" });

        // A large base, written and compacted by git in both, so that the
        // table under test is small beside it and nothing compacts it away.
        var base: std.ArrayList(u8) = .empty;
        defer base.deinit(gpa);
        for (0..1500) |i| try base.print(gpa, "create refs/base/b{d:0>4} {s}\n", .{ i, blob_text });
        try runWithInput(io, t, &.{ "update-ref", "--stdin" }, base.items);
    }

    // git: tags in one transaction, some of them the annotated one, and a
    // symbolic ref. Tags get no log under the default policy.
    var script: std.ArrayList(u8) = .empty;
    defer script.deinit(gpa);
    for (0..120) |i| try script.print(gpa, "create refs/tags/t{d:0>3} {s}\n", .{ i, if (i % 7 == 0) tag_text else blob_text });
    try script.print(gpa, "symref-create refs/tags/zz-link refs/heads/main\n", .{});
    try runWithInput(io, &twins[0], &.{ "update-ref", "--stdin" }, script.items);

    var repo = try repo_mod.Repository.open(gpa, io, twins[1].dir, .{});
    defer repo.deinit(io);
    {
        const blob_oid = try hash_mod.Oid.parse(.sha1, blob_text);
        const tag_oid = try hash_mod.Oid.parse(.sha1, tag_text);
        var tx = repo.beginRefs(null);
        defer tx.deinit(io);
        var names: [120][16]u8 = undefined;
        for (0..120) |i| {
            const name = try std.mem.print(&names[i], "refs/tags/t{d:0>3}", .{i});
            try tx.create(name, .{ .direct = if (i % 7 == 0) tag_oid else blob_oid });
        }
        try tx.create("refs/tags/zz-link", .{ .symbolic = "refs/heads/main" });
        try tx.commit(io, .{ .who = fixtureWho(1_700_000_000), .message = "bulk" });
    }

    var lists: [2][]u8 = undefined;
    var newest: [2][]u8 = undefined;
    for (&twins, 0..) |*t, i| {
        lists[i] = try t.readFile(io, ".git/reftable/tables.list");
        var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, lists[i], "\n"), '\n');
        var last: []const u8 = "";
        while (lines.next()) |line| last = line;
        var path_buf: [128]u8 = undefined;
        newest[i] = try t.readFile(io, try std.mem.print(&path_buf, ".git/reftable/{s}", .{last}));
    }
    defer for (lists) |bytes| gpa.free(bytes);
    defer for (newest) |bytes| gpa.free(bytes);
    // The same stack shape on both sides: nothing compacted the new table.
    try expect.equal(std.mem.count(u8, lists[0], "\n"), std.mem.count(u8, lists[1], "\n"));
    try std.testing.expect(std.mem.count(u8, lists[1], "\n") >= 2);
    try expect.equalSlices(u8, newest[0], newest[1]);

    const a = try gitForEachRef(io, &twins[0]);
    defer gpa.free(a);
    const b = try gitForEachRef(io, &twins[1]);
    defer gpa.free(b);
    try std.testing.expectEqualStrings(a, b);
}

test "a held tables.list.lock refuses the transaction and changes nothing" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var repo = try repo_mod.Repository.create(gpa, io, tmp.dir, .{ .default_branch = "main", .ref_format = .reftable });
    defer repo.deinit(io);
    const before = try tmp.dir.readFileAlloc(io, ".git/reftable/tables.list", gpa, .limited(4096));
    defer gpa.free(before);

    const blocker = try tmp.dir.createFile(io, ".git/reftable/tables.list.lock", .{ .exclusive = true });
    blocker.close(io);
    {
        var tx = repo.beginRefs(null);
        defer tx.deinit(io);
        try tx.create("refs/heads/main", .{ .direct = hash_mod.Oid.zero(.sha1) });
        try expect.failure(error.LockHeld, tx.commit(io, null));
    }
    try tmp.dir.access(io, ".git/reftable/tables.list.lock", .{});
    const after = try tmp.dir.readFileAlloc(io, ".git/reftable/tables.list", gpa, .limited(4096));
    defer gpa.free(after);
    try std.testing.expectEqualStrings(before, after);
    try std.testing.expect(try repo.refStore().read(gpa, io, "refs/heads/main") == null);
}

test "a name and a directory of names conflict with what is already there" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var repo = try repo_mod.Repository.create(gpa, io, tmp.dir, .{ .default_branch = "main", .ref_format = .reftable });
    defer repo.deinit(io);
    const one = try hash_mod.Oid.parse(.sha1, &@as([40]u8, @splat('1')));
    {
        var tx = repo.beginRefs(null);
        defer tx.deinit(io);
        try tx.create("refs/heads/a", .{ .direct = one });
        try tx.commit(io, null);
    }
    {
        var tx = repo.beginRefs(null);
        defer tx.deinit(io);
        try tx.create("refs/heads/a/b", .{ .direct = one });
        try expect.failure(error.RefNameConflict, tx.commit(io, null));
    }
    {
        // Deleting the one in the way in the same transaction is allowed.
        var tx = repo.beginRefs(null);
        defer tx.deinit(io);
        try tx.delete("refs/heads/a", .must_exist);
        try tx.create("refs/heads/a-b", .{ .direct = one });
        try tx.commit(io, null);
    }
    try std.testing.expect(try repo.refStore().read(gpa, io, "refs/heads/a") == null);
}

test "FETCH_HEAD and MERGE_HEAD are files no transaction writes, and the other pseudorefs are in the stack, as git keeps them" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var git = try testgit.Repo.init(gpa, io, &.{"--ref-format=reftable"});
    defer git.deinit();
    try git.writeFile(io, "a.txt", "a\n");
    try git.exec(io, &.{ "add", "-A" });
    try git.exec(io, &.{ "commit", "-q", "-m", "one" });
    const tip_text = try git.line(io, &.{ "rev-parse", "HEAD" });
    defer gpa.free(tip_text);
    const tip = try hash_mod.Oid.parse(.sha1, tip_text);

    var repo = try repo_mod.Repository.open(gpa, io, git.dir, .{});
    defer repo.deinit(io);
    var line_buf: [64]u8 = undefined;
    const want_line = try std.mem.print(&line_buf, "{s}\n", .{tip_text});
    {
        var tx = repo.beginRefs(null);
        defer tx.deinit(io);
        // git's "refusing to update pseudoref": fetch and merge write these
        // files themselves.
        for ([_][]const u8{ "FETCH_HEAD", "MERGE_HEAD" }) |name| {
            try expect.failure(error.InvalidRefName, tx.create(name, .{ .direct = tip }));
            const path = try gpa.print(".git/{s}", .{name});
            defer gpa.free(path);
            try git.writeFile(io, path, want_line);
        }
        for ([_][]const u8{ "ORIG_HEAD", "CHERRY_PICK_HEAD" }) |name| {
            try tx.create(name, .{ .direct = tip });
        }
        try tx.commit(io, .{ .who = fixtureWho(1_700_000_000), .message = "pseudorefs" });
    }
    for ([_][]const u8{ ".git/FETCH_HEAD", ".git/MERGE_HEAD" }) |path| {
        const text = try git.readFile(io, path);
        defer gpa.free(text);
        try std.testing.expectEqualStrings(want_line, text);
    }
    try expect.failure(error.FileNotFound, git.dir.access(io, ".git/ORIG_HEAD", .{}));
    try expect.failure(error.FileNotFound, git.dir.access(io, ".git/CHERRY_PICK_HEAD", .{}));
    for ([_][]const u8{ "FETCH_HEAD", "MERGE_HEAD", "ORIG_HEAD", "CHERRY_PICK_HEAD" }) |name| {
        const seen = try git.line(io, &.{ "rev-parse", "--verify", "-q", name });
        defer gpa.free(seen);
        try std.testing.expectEqualStrings(tip_text, seen);
        const ours = (try repo.refStore().read(gpa, io, name)).?;
        try std.testing.expect(ours.direct.eql(tip));
    }
    // The special ones get no log.
    var fetch_log = try repo.readLog(io, "FETCH_HEAD");
    defer fetch_log.deinit();
    try expect.equal(@as(usize, 0), fetch_log.entries.len);

    {
        var tx = repo.beginRefs(null);
        defer tx.deinit(io);
        try expect.failure(error.InvalidRefName, tx.delete("MERGE_HEAD", .{ .matches = tip }));
        try tx.delete("CHERRY_PICK_HEAD", .must_exist);
        try tx.commit(io, null);
    }
    try git.dir.access(io, ".git/MERGE_HEAD", .{});
    git.report_failures = false;
    try expect.failure(error.GitFailed, git.exec(io, &.{ "rev-parse", "--verify", "-q", "CHERRY_PICK_HEAD" }));
    git.report_failures = true;
    try refsVerify(io, &git, &.{});
}

test "git waits on the lock a prepared transaction holds, and reads the result" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var git = try testgit.Repo.init(gpa, io, &.{"--ref-format=reftable"});
    defer git.deinit();
    try git.writeFile(io, "a.txt", "a\n");
    try git.exec(io, &.{ "add", "-A" });
    try git.exec(io, &.{ "commit", "-q", "-m", "one" });
    const tip_text = try git.line(io, &.{ "rev-parse", "HEAD" });
    defer gpa.free(tip_text);
    const tip = try hash_mod.Oid.parse(.sha1, tip_text);

    var repo = try repo_mod.Repository.open(gpa, io, git.dir, .{});
    defer repo.deinit(io);
    var tx = repo.beginRefs(null);
    defer tx.deinit(io);
    try tx.create("refs/heads/ours", .{ .direct = tip });
    try tx.prepare(io);

    // git gives up on `tables.list.lock` after its timeout rather than
    // break it, and writes nothing.
    git.report_failures = false;
    try expect.failure(error.GitFailed, git.exec(io, &.{ "-c", "reftable.lockTimeout=0", "branch", "theirs" }));
    git.report_failures = true;

    try tx.commit(io, .{ .who = fixtureWho(1_700_000_000), .message = "branch: Created" });
    try git.exec(io, &.{ "branch", "theirs" });
    const ours = try git.line(io, &.{ "rev-parse", "refs/heads/ours" });
    defer gpa.free(ours);
    try std.testing.expectEqualStrings(tip_text, ours);
    try std.testing.expect(try repo.refStore().read(gpa, io, "refs/heads/theirs") != null);
}

test "a repository's stack is kept between reads and read again only when it changes" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var git = try testgit.Repo.init(gpa, io, &.{"--ref-format=reftable"});
    defer git.deinit();
    try git.writeFile(io, "a.txt", "a\n");
    try git.exec(io, &.{ "add", "-A" });
    try git.exec(io, &.{ "commit", "-q", "-m", "one" });

    var repo = try repo_mod.Repository.open(gpa, io, git.dir, .{});
    defer repo.deinit(io);
    const cache = repo.refStore().state.cache.?;
    for (0..50) |_| {
        const head = (try repo.head(io)).?;
        gpa.free(head.name);
    }
    try expect.equal(@as(u64, 0), cache.reloads(io));

    // git adds a table, then compacts the stack away under the reader: the
    // next read sees both.
    try git.exec(io, &.{ "branch", "later" });
    try std.testing.expect(try repo.refStore().read(gpa, io, "refs/heads/later") != null);
    try expect.equal(@as(u64, 1), cache.reloads(io));
    try git.exec(io, &.{ "branch", "-D", "later" });
    try git.exec(io, &.{"pack-refs"});
    try std.testing.expect(try repo.refStore().read(gpa, io, "refs/heads/later") == null);
    const main = (try repo.refStore().read(gpa, io, "refs/heads/main")).?;
    try std.testing.expect(main == .direct);
    try std.testing.expect(cache.reloads(io) >= 2);
    const settled = cache.reloads(io);
    var listing = try repo.refStore().list(gpa, io, "refs/");
    defer listing.deinit();
    try expect.equal(settled, cache.reloads(io));
}

test "a kept stack holds the list it read open, so that no list that replaces it has its inode" {
    // A held file could keep others from replacing it there, so none is.
    if (@import("builtin").target.os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var git = try testgit.Repo.init(gpa, io, &.{"--ref-format=reftable"});
    defer git.deinit();
    try git.exec(io, &.{ "commit", "-q", "--allow-empty", "-m", "one" });
    var repo = try repo_mod.Repository.open(gpa, io, git.dir, .{});
    defer repo.deinit(io);
    const cache = repo.refStore().state.cache.?;
    // As read first, and as read again.
    for ([_][]const u8{ "first", "second" }) |name| {
        try std.testing.expect(try repo.refStore().read(gpa, io, "refs/heads/main") != null);
        try git.exec(io, &.{ "branch", name });
        var guard = try cache.held.acquire(io);
        defer guard.deinit(io);
        const stack = &guard.value().stacks.?.main;
        const held = try stack.list_file.?.borrow().*.stat(io);
        const now = try git.dir.statFile(io, ".git/reftable/tables.list", .{});
        // Replaced, and open here still: the system cannot give its inode away.
        try expect.equal(@as(Io.File.NLink, 0), held.nlink);
        try std.testing.expect(held.inode != now.inode);
        try expect.equal(held.inode, stack.seen.inode);
    }
    try std.testing.expect(try repo.refStore().read(gpa, io, "refs/heads/second") != null);
}

test "a log entry goes into the stack, where git looks for it, and no file is written" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var git = try testgit.Repo.init(gpa, io, &.{"--ref-format=reftable"});
    defer git.deinit();
    try git.writeFile(io, "a.txt", "a\n");
    try git.exec(io, &.{ "add", "-A" });
    try git.exec(io, &.{ "commit", "-q", "-m", "one" });
    const tip_text = try git.line(io, &.{ "rev-parse", "HEAD" });
    defer gpa.free(tip_text);
    const tip = try hash_mod.Oid.parse(.sha1, tip_text);

    var repo = try repo_mod.Repository.open(gpa, io, git.dir, .{});
    defer repo.deinit(io);
    try repo.refStore().appendLog(gpa, io, .{ .name = "refs/heads/main", .old = tip, .new = tip }, .{ .who = fixtureWho(1_700_000_000), .message = "reset: moving to HEAD" });
    try expect.failure(error.FileNotFound, git.dir.access(io, ".git/logs/refs/heads/main", .{}));
    const shown = try gitReflog(io, &git, "refs/heads/main");
    defer gpa.free(shown);
    try std.testing.expect(std.mem.startsWith(u8, shown, tip_text));
    try std.testing.expect(std.mem.find(u8, shown, "\treset: moving to HEAD\n") != null);
    try expect.equal(@as(usize, 2), std.mem.count(u8, shown, "\n"));
    var log = try repo.readLog(io, "refs/heads/main");
    defer log.deinit();
    try std.testing.expectEqualStrings("reset: moving to HEAD", log.entries[log.entries.len - 1].message);
}

test "whether a ref has a log is told by one entry of it, however long the log" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    const oid = try hash_mod.Oid.parse(.sha1, &@as([40]u8, @splat('1')));
    const moved = try hash_mod.Oid.parse(.sha1, &@as([40]u8, @splat('2')));
    const names = [_][]const u8{ "refs/heads/main", "refs/tags/v1" };
    var bytes: [2]usize = undefined;
    for ([_]usize{ 10, 5_000 }, &bytes) |count, *out| {
        var tmp = std.testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        var repo = try threeTables(gpa, io, tmp.dir);
        defer repo.deinit(io);
        const store = repo.refStore();
        try addLogTable(gpa, io, tmp.dir, store.reftableOptions(), &names, count);

        var counting: std.testing.FailingAllocator = .init(gpa, .{});
        const counted = counting.allocator();
        for (names) |name| try std.testing.expect(try store.logExists(counted, io, name));
        // One ref every policy logs, and one logged for its log alone.
        for (names) |name| {
            var tx = store.begin(counted, null);
            defer tx.deinit(io);
            try tx.update(name, .{ .direct = moved }, .any);
            try tx.commit(io, .{ .who = fixtureWho(1_700_000_000), .message = "moved" });
        }
        const who: refs.LogMessage = .{ .who = fixtureWho(1_700_000_000), .message = "noted" };
        for (names) |name| try store.appendLog(counted, io, .{ .name = name, .old = oid, .new = oid }, who);
        for (names) |name| try store.createLog(counted, io, name);
        out.* = counting.allocated_bytes;

        for (names) |name| {
            var log = try store.readLog(gpa, io, name);
            defer log.deinit();
            try expect.equal(count + 2, log.entries.len);
        }
        // A log whose every entry a newer table takes out is none.
        try store.deleteLog(gpa, io, names[1]);
        try std.testing.expect(!try store.logExists(gpa, io, names[1]));
        try store.appendLog(gpa, io, .{ .name = names[1], .old = oid, .new = oid }, who);
        try std.testing.expect(!try store.logExists(gpa, io, names[1]));
        try store.createLog(gpa, io, names[1]);
        try std.testing.expect(try store.logExists(gpa, io, names[1]));
    }
    // The longer log is found through an index and in fuller blocks.
    try std.testing.expect(bytes[1] < bytes[0] + 2 * 1024 * 1024);
}

test "the directories refs share are looked up once for a transaction that creates them, however deep" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    const oid = try hash_mod.Oid.parse(.sha1, &@as([40]u8, @splat('1')));
    var reads: [2]u64 = undefined;
    for ([_][]const u8{ "refs/heads", "refs/heads/a/b/c/d/e/f/g/h" }, &reads) |folder, *out| {
        var tmp = std.testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        // The tables opened through it are closed with the repository.
        const faults = try shakedown.FaultIo.init(gpa, io, .{ .track_paths = false });
        defer faults.deinit();
        var repo = try threeTables(gpa, io, tmp.dir);
        defer repo.deinit(io);
        var tx = repo.beginRefs(null);
        defer tx.deinit(faults.io());
        for (0..200) |i| {
            var name: [64]u8 = undefined;
            try tx.create(try std.mem.print(&name, "{s}/v{d}", .{ folder, i }), .{ .direct = oid });
        }
        try tx.prepare(faults.io());
        out.* = faults.count(.fileReadPositional);
    }
    // Eight directories more, each looked for in three tables of a block.
    try std.testing.expect(reads[1] < reads[0] + 100);
}

/// Put a table of `count` log entries for each of `names`, sorted, on top of
/// the stack of the repository in `dir`.
fn addLogTable(gpa: Allocator, io: Io, dir: Io.Dir, options: reftablestack_mod.Options, names: []const []const u8, count: usize) !void {
    const oid = try hash_mod.Oid.parse(.sha1, &@as([40]u8, @splat('1')));
    const first = 100;
    const logs = try gpa.alloc(reftable.LogRecord, names.len * count);
    defer gpa.free(logs);
    for (logs, 0..) |*log, i| log.* = .{ .name = names[i / count], .update_index = first + count - 1 - i % count, .value = .{ .update = .{
        .old = oid,
        .new = oid,
        .name = "Fixture",
        .email = "fixture@example.com",
        .time = 1_700_000_000,
        .tz_offset = 130,
        .message = "commit: a message as long as the subject of a change is\n",
    } } };
    const table = try reftable.write(gpa, .sha1, .{ .updates = .{ .min = first, .max = first + count - 1 }, .refs = &.{}, .logs = logs }, options.write);
    defer gpa.free(table);
    var stack_dir = try dir.openDir(io, ".git/reftable", .{});
    defer stack_dir.close(io);
    var name_buf: [64]u8 = undefined;
    const name = try std.mem.print(&name_buf, "0x{x:0>12}-0x{x:0>12}-00000001.ref", .{ first, first + count - 1 });
    try stack_dir.writeFile(io, .{ .sub_path = name, .data = table });
    const list = try stack_dir.readFileAlloc(io, "tables.list", gpa, .limited(4096));
    defer gpa.free(list);
    const longer = try gpa.print("{s}{s}\n", .{ list, name });
    defer gpa.free(longer);
    try stack_dir.writeFile(io, .{ .sub_path = "tables.list", .data = longer });
}

fn createMain(io: Io, repo: *repo_mod.Repository) refs.TransactionError!void {
    var tx = repo.beginRefs(null);
    defer tx.deinit(io);
    try tx.create("refs/heads/main", .{ .direct = hash_mod.Oid.zero(.sha1) });
    try tx.commit(io, null);
}

fn openWithTimeout(gpa: Allocator, io: Io, dir: Io.Dir, text: []const u8) !repo_mod.Repository {
    const config = try dir.readFileAlloc(io, ".git/config", gpa, .limited(1 << 16));
    defer gpa.free(config);
    const with = try gpa.print("{s}[reftable]\n\tlockTimeout = {s}\n", .{ config, text });
    defer gpa.free(with);
    try dir.writeFile(io, .{ .sub_path = ".git/config", .data = with });
    return repo_mod.Repository.open(gpa, io, dir, .{});
}

test "a writer waits for tables.list.lock as long as reftable.lockTimeout says" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    {
        var made = try repo_mod.Repository.create(gpa, io, tmp.dir, .{ .default_branch = "main", .ref_format = .reftable });
        made.deinit(io);
    }
    {
        var repo = try openWithTimeout(gpa, io, tmp.dir, "0");
        defer repo.deinit(io);
        try std.testing.expect(repo.refStore().reftableOptions().lock == .fail);
    }
    // The writer's waits are on a clock the test moves.
    var clock = shakedown.Clock.init(io, .{});
    const clock_io = clock.io();
    var repo = try openWithTimeout(gpa, clock_io, tmp.dir, "10000");
    defer repo.deinit(clock_io);
    try expect.equal(@as(i64, 10000), repo.refStore().reftableOptions().lock.wait.toMilliseconds());

    // Held, then let go while the writer is waiting on it: the writer gets
    // the lock and commits rather than giving up.
    const blocker = try tmp.dir.createFile(io, ".git/reftable/tables.list.lock", .{ .exclusive = true });
    blocker.close(io);
    var pending = clock_io.concurrent(createMain, .{ clock_io, &repo }) catch {
        try tmp.dir.deleteFile(io, ".git/reftable/tables.list.lock");
        return error.SkipZigTest;
    };
    try clock.awaitArmed(1, .none);
    try tmp.dir.deleteFile(io, ".git/reftable/tables.list.lock");
    _ = clock.advanceToNext();
    try pending.await(clock_io);
    try std.testing.expect(try repo.refStore().read(gpa, io, "refs/heads/main") != null);
}

/// `git refs verify`.
fn refsVerify(io: Io, repo: *testgit.Repo, prefix: []const []const u8) !void {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(repo.gpa);
    try argv.appendSlice(repo.gpa, prefix);
    try argv.appendSlice(repo.gpa, &.{ "refs", "verify" });
    try repo.exec(io, argv.items);
}

test "an update goes through HEAD, a deletion takes its log, and the hook hears what git's does, in a reftable" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    // What the reference-transaction hook hears is git 2.54's: a
    // "preparing" state, and a symbolic ref's updates among the others.
    const hooks = @import("../../hooks.zig");
    var environ = try testgit.programEnviron(gpa);
    defer environ.deinit();
    try environ.put("GIT_AUTHOR_DATE", "@1700000000 +0000");
    try environ.put("GIT_COMMITTER_DATE", "@1700000000 +0000");
    var twins: [2]testgit.Repo = undefined;
    var made: usize = 0;
    defer for (twins[0..made]) |*t| t.deinit();
    for (&twins) |*r| {
        r.* = try testgit.Repo.init(gpa, io, &.{"--ref-format=reftable"});
        made += 1;
        r.environ = &environ;
        defer r.environ = null;
        try r.writeFile(io, "a.txt", "a\n");
        try r.exec(io, &.{ "add", "a.txt" });
        try r.exec(io, &.{ "commit", "-q", "-m", "one" });
        try r.exec(io, &.{ "commit", "-q", "--allow-empty", "-m", "two" });
        try testgit.fixtureHook(gpa, io, r.dir, ".git/hooks/reference-transaction", "record_stdin", ".git/rt.log\n");
    }
    const first_text = try twins[0].line(io, &.{ "rev-parse", "HEAD~1" });
    defer gpa.free(first_text);
    const second_text = try twins[0].line(io, &.{ "rev-parse", "HEAD" });
    defer gpa.free(second_text);
    const first = try hash_mod.Oid.parse(.sha1, first_text);
    const second = try hash_mod.Oid.parse(.sha1, second_text);

    const git_steps = [_][]const []const u8{
        &.{ "update-ref", "-m", "through HEAD", "HEAD", first_text, second_text },
        &.{ "update-ref", "-m", "the branch by name", "refs/heads/main", second_text },
        &.{ "update-ref", "--no-deref", "-m", "detached", "HEAD", first_text },
        &.{ "update-ref", "--no-deref", "-m", "attached", "HEAD", second_text },
        &.{ "symbolic-ref", "HEAD", "refs/heads/main" },
        &.{ "update-ref", "-m", "a topic", "refs/heads/topic", first_text },
        &.{ "update-ref", "-d", "-m", "gone", "refs/heads/topic" },
    };
    twins[0].environ = &environ;
    for (git_steps) |args| {
        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(gpa);
        try argv.appendSlice(gpa, &.{ "-c", "core.hooksPath=.git/hooks" });
        try argv.appendSlice(gpa, args);
        try twins[0].exec(io, argv.items);
    }
    twins[0].environ = null;

    var repo = try repo_mod.Repository.open(gpa, io, twins[1].dir, .{});
    defer repo.deinit(io);
    var config = try config_mod.Config.parseText(gpa, "", .local);
    defer config.deinit();
    var runner = try hooks.Runner.init(gpa, io, .{
        .config = &config,
        .git_dir = .of(repo.gitDirectory()),
        .common_dir = .of(repo.commonDirectory()),
        .work_dir = if (repo.workDirectory()) |work| .of(work) else null,
    }, .{ .environ = &environ }, .{ .output = .ignore });
    defer runner.deinit();
    const Step = struct { name: []const u8, new: ?refs.Ref, expected: refs.Expected, no_deref: bool = false, message: ?[]const u8 };
    const steps = [_]Step{
        .{ .name = "HEAD", .new = .{ .direct = first }, .expected = .{ .matches = second }, .message = "through HEAD" },
        .{ .name = "refs/heads/main", .new = .{ .direct = second }, .expected = .any, .message = "the branch by name" },
        .{ .name = "HEAD", .new = .{ .direct = first }, .expected = .any, .no_deref = true, .message = "detached" },
        .{ .name = "HEAD", .new = .{ .direct = second }, .expected = .any, .no_deref = true, .message = "  attached \n" },
        .{ .name = "HEAD", .new = .{ .symbolic = "refs/heads/main" }, .expected = .any, .message = "" },
        .{ .name = "refs/heads/topic", .new = .{ .direct = first }, .expected = .any, .message = "a topic" },
        .{ .name = "refs/heads/topic", .new = null, .expected = .any, .message = "gone" },
    };
    const fixed: object.Signature = .{ .name = "Fixture", .email = "fixture@example.com", .when_secs = 1_700_000_000, .offset_minutes = 0 };
    for (steps) |step| {
        var tx = repo.beginRefs(&runner);
        defer tx.deinit(io);
        try tx.change(step.name, step.new, step.expected, .{ .no_deref = step.no_deref });
        try tx.commit(io, if (step.message) |m| .{ .who = fixed, .message = m } else null);
    }

    const a = try twins[0].readFile(io, ".git/rt.log");
    defer gpa.free(a);
    const b = try twins[1].readFile(io, ".git/rt.log");
    defer gpa.free(b);
    try std.testing.expectEqualStrings(a, b);
    for ([_][]const u8{ "HEAD", "refs/heads/main", "refs/heads/topic" }) |name| {
        twins[0].report_failures = false;
        twins[1].report_failures = false;
        const x = gitReflog(io, &twins[0], name) catch "";
        defer if (x.len != 0) gpa.free(x);
        const y = gitReflog(io, &twins[1], name) catch "";
        defer if (y.len != 0) gpa.free(y);
        try std.testing.expectEqualStrings(x, y);
    }
    const x = try gitForEachRef(io, &twins[0]);
    defer gpa.free(x);
    const y = try gitForEachRef(io, &twins[1]);
    defer gpa.free(y);
    try std.testing.expectEqualStrings(x, y);
    const head_a = try twins[0].line(io, &.{ "symbolic-ref", "HEAD" });
    defer gpa.free(head_a);
    const head_b = try twins[1].line(io, &.{ "symbolic-ref", "HEAD" });
    defer gpa.free(head_b);
    try std.testing.expectEqualStrings(head_a, head_b);
}

/// Run git with `input` on its standard input.
fn runWithInput(io: Io, repo: *testgit.Repo, args: []const []const u8, input: []const u8) !void {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(repo.gpa);
    try argv.append(repo.gpa, testgit.program());
    try argv.appendSlice(repo.gpa, repo.defaults);
    try argv.appendSlice(repo.gpa, args);
    var child = try testgit.spawn(repo.gpa, io, .{
        .argv = argv.items,
        .cwd = .{ .dir = repo.dir },
        .environ_map = repo.environMap(),
        .stdin = .pipe,
        .stdout = .ignore,
        .stderr = .inherit,
    });
    defer child.deinit(io);
    var said = try child.exchange(repo.gpa, io, input, .{});
    defer said.deinit();
    switch (said.term()) {
        .exited => |code| if (code != 0) return error.GitFailed,
        else => return error.GitFailed,
    }
}

test "a linked worktree keeps its own HEAD in its own stack, both ways" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    const worktrees = @import("../../checkout/worktrees.zig");
    var git = try testgit.Repo.init(gpa, io, &.{"--ref-format=reftable"});
    defer git.deinit();
    try git.writeFile(io, "a.txt", "a\n");
    try git.exec(io, &.{ "add", "-A" });
    try git.exec(io, &.{ "commit", "-q", "-m", "one" });
    try git.exec(io, &.{ "worktree", "add", "-q", "-b", "theirs", "trees/theirs" });
    const commit_text = try git.line(io, &.{ "rev-parse", "HEAD" });
    defer gpa.free(commit_text);
    const tip = try hash_mod.Oid.parse(.sha1, commit_text);

    var repo = try repo_mod.Repository.open(gpa, io, git.dir, .{});
    defer repo.deinit(io);
    {
        var tx = repo.beginRefs(null);
        defer tx.deinit(io);
        try tx.create("refs/heads/ours", .{ .direct = tip });
        try tx.commit(io, .{ .who = fixtureWho(1_700_000_000), .message = "branch: Created from main" });
    }
    try git.dir.createDirPath(io, "trees/ours");
    var dest = try git.dir.openDir(io, "trees/ours", .{ .iterate = true });
    defer dest.close(io);
    var added = try worktrees.add(gpa, io, repo.refStore(), .{ .name = "ours", .dest_dir = .of(dest) }, .{ .branch = "ours" });
    defer added.admin_dir.deinit(io);
    defer gpa.free(added.name);
    defer added.work_dir.deinit(io);

    // git reads the worktree this made, and this reads the one git made.
    const listed = try git.run(io, &.{ "worktree", "list", "--porcelain" });
    defer gpa.free(listed);
    try std.testing.expect(std.mem.find(u8, listed, "branch refs/heads/ours") != null);
    try std.testing.expect(std.mem.find(u8, listed, "branch refs/heads/theirs") != null);
    var ours = try repo.listWorktrees(io);
    defer ours.deinit();
    try std.testing.expectEqualStrings("ours", ours.find("ours").?.branch.?);
    try std.testing.expectEqualStrings("theirs", ours.find("theirs").?.branch.?);

    // Inside it, HEAD comes from its stack and the branch from the shared
    // one; a per-worktree ref written there stays there.
    var linked = try repo_mod.Repository.open(gpa, io, added.work_dir.borrow().*, .{ .discover = false });
    defer linked.deinit(io);
    const head = (try linked.head(io)).?;
    defer gpa.free(head.name);
    try std.testing.expectEqualStrings("refs/heads/ours", head.name);
    try std.testing.expect(head.oid.eql(tip));
    {
        var tx = linked.beginRefs(null);
        defer tx.deinit(io);
        try tx.create("refs/bisect/good", .{ .direct = tip });
        try tx.change("HEAD", .{ .direct = tip }, .any, .{ .no_deref = true });
        try tx.commit(io, .{ .who = fixtureWho(1_700_000_100), .message = "checkout: moving to detached" });
    }
    const detached = try git.line(io, &.{ "-C", "trees/ours", "rev-parse", "--symbolic-full-name", "HEAD" });
    defer gpa.free(detached);
    try std.testing.expectEqualStrings("HEAD", detached);
    const bisect = try git.line(io, &.{ "-C", "trees/ours", "rev-parse", "refs/bisect/good" });
    defer gpa.free(bisect);
    try std.testing.expectEqualStrings(commit_text, bisect);
    // The main worktree's HEAD did not move, and does not see the other's
    // per-worktree ref.
    const main_head = try git.line(io, &.{ "symbolic-ref", "HEAD" });
    defer gpa.free(main_head);
    try std.testing.expectEqualStrings("refs/heads/main", main_head);
    var shared = try repo.refStore().list(gpa, io, "refs/");
    defer shared.deinit();
    try std.testing.expect(shared.find("refs/bisect/good") == null);
    var own = try linked.refStore().list(gpa, io, "refs/");
    defer own.deinit();
    try std.testing.expect(own.find("refs/bisect/good") != null);
    try std.testing.expect(own.find("refs/heads/ours") != null);
    try refsVerify(io, &git, &.{ "-C", "trees/ours" });
}

/// A repository of three tables: its `HEAD`'s, and one for each of two
/// branches, which nothing has merged.
fn threeTables(gpa: Allocator, io: Io, dir: Io.Dir) !repo_mod.Repository {
    var repo = try repo_mod.Repository.create(gpa, io, dir, .{ .default_branch = "main", .ref_format = .reftable });
    errdefer repo.deinit(io);
    var options = repo.refStore().reftableOptions();
    options.auto_compact = false;
    repo.refStore().configureReftable(options);
    for ([_][]const u8{ "refs/heads/main", "refs/heads/topic" }) |name| {
        var tx = repo.beginRefs(null);
        defer tx.deinit(io);
        try tx.create(name, .{ .direct = try hash_mod.Oid.parse(.sha1, &@as([40]u8, @splat('1'))) });
        try tx.commit(io, null);
    }
    return repo;
}

/// Every table the list names is there and none besides, unless `spare`
/// allows old ones, and a repository opened now reads `HEAD` and both
/// branches of `threeTables`.
fn expectWholeStack(gpa: Allocator, io: Io, dir: Io.Dir, tables: usize, spare: bool) !void {
    var stack_dir = try dir.openDir(io, ".git/reftable", .{ .iterate = true });
    defer stack_dir.close(io);
    const list = try stack_dir.readFileAlloc(io, "tables.list", gpa, .limited(4096));
    defer gpa.free(list);
    var named: usize = 0;
    var lines = std.mem.tokenizeScalar(u8, list, '\n');
    while (lines.next()) |name| : (named += 1) try stack_dir.access(io, name, .{});
    try expect.equal(tables, named);
    var there: usize = 0;
    var it = stack_dir.iterate();
    while (try it.next(io)) |entry| {
        if (std.mem.endsWith(u8, entry.name, ".ref")) there += 1;
        try std.testing.expect(!std.mem.endsWith(u8, entry.name, ".lock"));
    }
    try std.testing.expect(if (spare) there >= named else there == named);

    var repo = try repo_mod.Repository.open(gpa, io, dir, .{});
    defer repo.deinit(io);
    const head = (try repo.head(io)).?;
    defer gpa.free(head.name);
    try std.testing.expectEqualStrings("refs/heads/main", head.name);
    try std.testing.expect(try repo.refStore().read(gpa, io, "refs/heads/topic") != null);
}

/// The base, where another process gives the stack's one table another name
/// just before a reader opens it, `left` times over. The reader's pauses are
/// counted and take no time.
const Outrun = shakedown.Layer(struct { left: usize, pauses: usize = 0 }, .{ .dirOpenFile = renameAtOpen, .sleep = countPause });

fn renameAtOpen(userdata: ?*anyopaque, dir: Io.Dir, name: []const u8, options: Io.Dir.OpenFileOptions) Io.File.OpenError!Io.File {
    const l = Outrun.of(userdata);
    if (l.state.left != 0 and std.mem.endsWith(u8, name, ".ref")) {
        l.state.left -= 1;
        var buffer: [64]u8 = undefined;
        const line = std.mem.print(&buffer, "0x000000000001-0x000000000003-{x:0>8}.ref\n", .{l.state.left}) catch |err| std.debug.panic("a table's name: {t}", .{err});
        dir.rename(name, dir, line[0 .. line.len - 1], l.base) catch |err| std.debug.panic("{s}: {t}", .{ name, err });
        dir.writeFile(l.base, .{ .sub_path = "tables.list", .data = line }) catch |err| std.debug.panic("tables.list: {t}", .{err});
    }
    return l.base.vtable.dirOpenFile(l.base.userdata, dir, name, options);
}

fn countPause(userdata: ?*anyopaque, _: Io.Timeout) Io.Cancelable!void {
    Outrun.of(userdata).state.pauses += 1;
}

test "a reader that compactions outrun goes back to the list after a pause until it has every table, and a table no compaction took is missing at once" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var repo = try threeTables(gpa, io, tmp.dir);
    defer repo.deinit(io);
    const store = repo.refStore();
    try reftablestack_mod.compactIn(gpa, io, store.commonDir(), .{ .kind = .sha1, .which = .all }, store.reftableOptions());
    var dir = try tmp.dir.openDir(io, ".git/reftable", .{});
    defer dir.close(io);
    {
        var outrun: Outrun = .init(io, .{ .left = 20 });
        var stack = try reftablestack_mod.Stack.load(gpa, outrun.io(), dir, .sha1);
        defer stack.deinit();
        try expect.equal(@as(usize, 1), stack.tables.len);
        try expect.equal(@as(usize, 20), outrun.state.pauses);
    }
    // One that never holds still ends the read, within its bound.
    {
        var outrun: Outrun = .init(io, .{ .left = std.math.maxInt(usize) });
        try expect.failure(error.ReftableMissing, reftablestack_mod.Stack.load(gpa, outrun.io(), dir, .sha1));
        // 127 ms by pauses that double, then 100 ms each.
        try expect.equal(@as(usize, 7 + 29), outrun.state.pauses);
    }
    // The list is what it was, and its table is gone.
    const list = try dir.readFileAlloc(io, "tables.list", gpa, .limited(4096));
    defer gpa.free(list);
    try dir.deleteFile(io, list[0 .. list.len - 1]);
    var gone: Outrun = .init(io, .{ .left = 0 });
    try expect.failure(error.ReftableMissing, reftablestack_mod.Stack.load(gpa, gone.io(), dir, .sha1));
    try expect.equal(@as(usize, 1), gone.state.pauses);
}

test "a compaction that fails or is canceled at a directory sync leaves every table its list names" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    // The directory is synced twice: once the merged table has its name, and
    // once the list that names it is in place.
    for ([_]u32{ 1, 2 }) |nth| for ([_]bool{ false, true }) |canceled| {
        var tmp = std.testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        var repo = try threeTables(gpa, io, tmp.dir);
        defer repo.deinit(io);
        const store = repo.refStore();

        const cancel = [_]shakedown.IoPlan.Entry{.{ .at = .{ .nth = .{ .call = .dirOpenDir, .n = nth, .path = .{ .exact = "." } } }, .fault = .cancel, .times = 1 }};
        const faults = try shakedown.FaultIo.init(gpa, io, .{ .plan = if (canceled) &cancel else &.{}, .track_paths = false });
        defer faults.deinit();
        const failed = [_]seam.Plan.Entry{seam.fail(.sync_dir, nth, seam.io_error)};
        const h = try seam.Seam.over(gpa, faults, .{ .plan = if (canceled) &.{} else &failed });
        defer h.destroy();
        const result = reftablestack_mod.compactIn(gpa, h.io(), store.commonDir(), .{ .kind = .sha1, .which = .all }, store.reftableOptions());
        // From the list's rename on, no cancel lands.
        const done = canceled and nth == 2;
        if (done) try result else if (canceled) try expect.failure(error.Canceled, result) else try expect.failure(error.InputOutput, result);
        if (canceled) try expect.equal(@as(usize, 1), faults.fired().len);
        // The list is the old one until the second sync, and then the new
        // one, beside the tables it took the place of where the sync failed:
        // a crash may bring the old list back.
        try expectWholeStack(gpa, io, tmp.dir, if (nth == 1) 3 else 1, nth == 2 and !done);
    };
}

/// The base, where a cancel of the task lands as the directory is synced the
/// second time: `tables.list` names the merged table by then.
const CanceledAtListSync = shakedown.Layer(struct { syncs: u32 = 0, listed: bool = false, syncing: Io.Event = .unset }, .{ .dirOpenDir = openOnceCanceled });

fn openOnceCanceled(userdata: ?*anyopaque, dir: Io.Dir, name: []const u8, options: Io.Dir.OpenOptions) Io.Dir.OpenError!Io.Dir {
    const l = CanceledAtListSync.of(userdata);
    if (std.mem.eql(u8, name, ".")) {
        l.state.syncs += 1;
        if (l.state.syncs == 2) {
            l.state.listed = true;
            const protection = l.base.swapCancelProtection(.unblocked);
            defer _ = l.base.swapCancelProtection(protection);
            l.state.syncing.set(l.base);
            // The bound of a test whose cancel never comes.
            l.base.sleep(.fromSeconds(30), .awake) catch l.base.recancel();
        }
    }
    return l.base.vtable.dirOpenDir(l.base.userdata, dir, name, options);
}

test "a compaction canceled as its list is synced removes the tables it replaced, and the cancel reaches the task after it" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var repo = try threeTables(gpa, io, tmp.dir);
    defer repo.deinit(io);
    const Compact = struct {
        fn run(l: *CanceledAtListSync, r: *repo_mod.Repository) !void {
            defer l.state.syncing.set(l.base);
            const task_io = l.io();
            const store = r.refStore();
            try reftablestack_mod.compactIn(std.testing.allocator, task_io, store.commonDir(), .{ .kind = .sha1, .which = .all }, store.reftableOptions());
            try task_io.checkCancel();
        }
    };
    var canceled: CanceledAtListSync = .init(io, .{});
    var task = io.concurrent(Compact.run, .{ &canceled, &repo }) catch return error.SkipZigTest;
    canceled.state.syncing.waitUncancelable(io);
    try expect.failure(error.Canceled, task.cancel(io));
    try std.testing.expect(canceled.state.listed);
    try expectWholeStack(gpa, io, tmp.dir, 1, false);
}

/// The base, where a cancel of the task lands just as the first lock of a
/// table is removed: the call waits for it, whatever protection the task
/// has, and puts it back before it goes on.
const CanceledAtUnlock = shakedown.Layer(struct { reached: bool = false, unlocking: Io.Event = .unset }, .{ .dirDeleteFile = deleteOnceCanceled });

fn deleteOnceCanceled(userdata: ?*anyopaque, dir: Io.Dir, name: []const u8) Io.Dir.DeleteFileError!void {
    const l = CanceledAtUnlock.of(userdata);
    if (!l.state.reached and std.mem.endsWith(u8, name, ".ref.lock")) {
        l.state.reached = true;
        const protection = l.base.swapCancelProtection(.unblocked);
        defer _ = l.base.swapCancelProtection(protection);
        l.state.unlocking.set(l.base);
        // The bound of a test whose cancel never comes.
        l.base.sleep(.fromSeconds(30), .awake) catch l.base.recancel();
    }
    return l.base.vtable.dirDeleteFile(l.base.userdata, dir, name);
}

test "a compaction canceled as it lets a table's lock go leaves no lock, and the cancel reaches the task after it" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var repo = try threeTables(gpa, io, tmp.dir);
    defer repo.deinit(io);
    const Compact = struct {
        fn run(l: *CanceledAtUnlock, r: *repo_mod.Repository) !void {
            // A compaction that removes no lock ends the test's wait too.
            defer l.state.unlocking.set(l.base);
            const task_io = l.io();
            const store = r.refStore();
            try reftablestack_mod.compactIn(std.testing.allocator, task_io, store.commonDir(), .{ .kind = .sha1, .which = .all }, store.reftableOptions());
            try task_io.checkCancel();
        }
    };
    var canceled: CanceledAtUnlock = .init(io, .{});
    var task = io.concurrent(Compact.run, .{ &canceled, &repo }) catch return error.SkipZigTest;
    canceled.state.unlocking.waitUncancelable(io);
    try expect.failure(error.Canceled, task.cancel(io));
    try expectWholeStack(gpa, io, tmp.dir, 1, false);
}

test "a table whose list was never put in place is not left behind" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    // The tables opened through it are closed with the repository.
    const h = try seam.Seam.create(gpa, io, .{ .plan = &.{seam.fail(.sync_dir, 1, seam.io_error)} });
    defer h.destroy();
    var repo = try threeTables(gpa, io, tmp.dir);
    defer repo.deinit(io);
    {
        var tx = repo.beginRefs(null);
        defer tx.deinit(h.io());
        try tx.create("refs/heads/more", .{ .direct = try hash_mod.Oid.parse(.sha1, &@as([40]u8, @splat('2'))) });
        try expect.failure(error.InputOutput, tx.commit(h.io(), null));
    }
    try expectWholeStack(gpa, io, tmp.dir, 3, false);
}

test "a transaction whose list is in place has moved every ref, whatever fails after it, and the hook hears so" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    const hooks = @import("../../hooks.zig");
    var environ = try testgit.programEnviron(gpa);
    defer environ.deinit();
    const two = try hash_mod.Oid.parse(.sha1, &@as([40]u8, @splat('2')));
    // The second sync of the directory is of the list in place, and the
    // third is the compaction's, of the table it merged.
    for ([_]u32{ 2, 3 }) |nth| {
        var tmp = std.testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        const failed = [_]seam.Plan.Entry{seam.fail(.sync_dir, nth, seam.io_error)};
        // The tables opened through it are closed with the repository.
        const h = try seam.Seam.create(gpa, io, .{ .plan = &failed });
        defer h.destroy();
        var repo = try threeTables(gpa, io, tmp.dir);
        defer repo.deinit(io);
        var options = repo.refStore().reftableOptions();
        options.auto_compact = true;
        repo.refStore().configureReftable(options);
        try testgit.fixtureHook(gpa, io, tmp.dir, ".git/hooks/reference-transaction", "record_stdin", ".git/rt.log\n");
        var config = try config_mod.Config.parseText(gpa, "", .local);
        defer config.deinit();
        var runner = try hooks.Runner.init(gpa, io, .{
            .config = &config,
            .git_dir = .of(repo.gitDirectory()),
            .common_dir = .of(repo.commonDirectory()),
            .work_dir = .of(repo.workDirectory().?),
        }, .{ .environ = &environ }, .{ .output = .ignore });
        defer runner.deinit();
        {
            var tx = repo.beginRefs(&runner);
            defer tx.deinit(h.io());
            for ([_][]const u8{ "refs/heads/main", "refs/heads/topic" }) |name| try tx.update(name, .{ .direct = two }, .any);
            const result = tx.commit(h.io(), null);
            if (nth == 2) try expect.failure(error.PublishedNotDurable, result) else try result;
        }
        try std.testing.expect(h.count(.sync_dir) >= nth);
        for ([_][]const u8{ "refs/heads/main", "refs/heads/topic" }) |name| {
            const found = (try repo.refStore().readOid(gpa, io, name)) orelse return error.TestExpectedEqual;
            try std.testing.expect(found.eql(two));
        }
        const told = try tmp.dir.readFileAlloc(io, ".git/rt.log", gpa, .limited(4096));
        defer gpa.free(told);
        try std.testing.expect(std.mem.containsAtLeast(u8, told, 1, "committed"));
        try std.testing.expect(!std.mem.containsAtLeast(u8, told, 1, "aborted"));
        try expect.failure(error.FileNotFound, tmp.dir.access(io, ".git/reftable/tables.list.lock", .{}));
    }
}

/// The base, its randomness a count: tables made through it are called the
/// same each time.
const Counted = shakedown.Layer(struct { drawn: u8 = 0 }, .{ .random = countDrawn });

fn countDrawn(userdata: ?*anyopaque, buffer: []u8) void {
    const l = Counted.of(userdata);
    l.state.drawn += 1;
    @memset(buffer, l.state.drawn);
}

test "a transaction canceled at any step has moved every ref, with the cancel kept for the task, or none" {
    const Move = struct {
        one: hash_mod.Oid,
        two: hash_mod.Oid,
        tmp: std.testing.TmpDir = undefined,
        /// What the tables are made through; a stack the store keeps is
        /// closed through what it was read with.
        counted: Counted = undefined,
        repo: repo_mod.Repository = undefined,
        const names = [_][]const u8{ "refs/heads/main", "refs/heads/topic" };

        pub fn setUp(m: *@This(), _: *shakedown.FaultIo) !void {
            m.tmp = std.testing.tmpDir(.{ .iterate = true });
            errdefer m.tmp.cleanup();
            // Every run is held to the first one's calls, names included.
            m.counted = .init(std.testing.io, .{});
            m.repo = try threeTables(std.testing.allocator, m.counted.io(), m.tmp.dir);
            // The tables are of a size, so the transaction's compaction
            // merges them.
            var options = m.repo.refStore().reftableOptions();
            options.auto_compact = true;
            m.repo.refStore().configureReftable(options);
        }
        pub fn run(m: *@This(), task_io: Io) !void {
            var tx = m.repo.beginRefs(null);
            defer tx.deinit(task_io);
            for (names) |name| try tx.update(name, .{ .direct = m.two }, .{ .matches = m.one });
            try tx.commit(task_io, null);
        }
        pub fn check(m: *@This(), task_io: Io, result: anyerror!void, injected: ?shakedown.Injected) !void {
            try io_mod.cancelKept(task_io, result, injected);
            const expected = if (result) |_| m.two else |_| m.one;
            for (names) |name| {
                const found = (try m.repo.refStore().readOid(std.testing.allocator, std.testing.io, name)) orelse return error.TestExpectedEqual;
                try std.testing.expect(found.eql(expected));
            }
        }
        pub fn tearDown(m: *@This()) void {
            m.repo.deinit(std.testing.io);
            m.tmp.cleanup();
        }
    };
    var move: Move = .{ .one = try hash_mod.Oid.parse(.sha1, &@as([40]u8, @splat('1'))), .two = try hash_mod.Oid.parse(.sha1, &@as([40]u8, @splat('2'))) };
    try io_mod.everyCancel(std.testing.allocator, std.testing.io, &move);
}

test "a linked worktree's transaction canceled at any step has moved the branch and written its own HEAD's log, or neither" {
    const worktrees = @import("../../checkout/worktrees.zig");
    const Move = struct {
        one: hash_mod.Oid,
        two: hash_mod.Oid,
        tmp: std.testing.TmpDir = undefined,
        counted: Counted = undefined,
        repo: repo_mod.Repository = undefined,
        dest: Io.Dir = undefined,
        added: worktrees.Added = undefined,
        linked: repo_mod.Repository = undefined,

        pub fn setUp(m: *@This(), _: *shakedown.FaultIo) !void {
            const gpa = std.testing.allocator;
            const io = std.testing.io;
            m.tmp = std.testing.tmpDir(.{ .iterate = true });
            errdefer m.tmp.cleanup();
            m.counted = .init(io, .{});
            const named = m.counted.io();
            m.repo = try threeTables(gpa, named, m.tmp.dir);
            errdefer m.repo.deinit(io);
            try m.tmp.dir.createDirPath(io, "linked");
            m.dest = try m.tmp.dir.openDir(io, "linked", .{ .iterate = true });
            errdefer m.dest.close(io);
            m.added = try worktrees.add(gpa, named, m.repo.refStore(), .{ .name = "linked", .dest_dir = .of(m.dest) }, .{ .branch = "topic" });
            errdefer m.release();
            m.linked = try repo_mod.Repository.open(gpa, named, m.added.work_dir.borrow().*, .{ .discover = false });
            var options = m.linked.refStore().reftableOptions();
            options.auto_compact = false;
            m.linked.refStore().configureReftable(options);
        }
        fn release(m: *@This()) void {
            m.added.admin_dir.deinit(std.testing.io);
            m.added.work_dir.deinit(std.testing.io);
            std.testing.allocator.free(m.added.name);
        }
        pub fn run(m: *@This(), task_io: Io) !void {
            var tx = m.linked.beginRefs(null);
            defer tx.deinit(task_io);
            try tx.update("HEAD", .{ .direct = m.two }, .{ .matches = m.one });
            try tx.commit(task_io, .{ .who = fixtureWho(1_700_000_000), .message = "moved" });
        }
        pub fn check(m: *@This(), task_io: Io, result: anyerror!void, injected: ?shakedown.Injected) !void {
            const gpa = std.testing.allocator;
            const io = std.testing.io;
            try io_mod.cancelKept(task_io, result, injected);
            const store = m.linked.refStore();
            const found = (try store.readOid(gpa, io, "refs/heads/topic")) orelse return error.TestExpectedEqual;
            const moved = if (result) |_| true else |_| false;
            try std.testing.expect(found.eql(if (moved) m.two else m.one));
            try expect.equal(moved, try store.logExists(gpa, io, "HEAD"));
        }
        pub fn tearDown(m: *@This()) void {
            m.linked.deinit(std.testing.io);
            m.release();
            m.dest.close(std.testing.io);
            m.repo.deinit(std.testing.io);
            m.tmp.cleanup();
        }
    };
    var move: Move = .{ .one = try hash_mod.Oid.parse(.sha1, &@as([40]u8, @splat('1'))), .two = try hash_mod.Oid.parse(.sha1, &@as([40]u8, @splat('2'))) };
    try io_mod.everyCancel(std.testing.allocator, std.testing.io, &move);
}

/// The base, where another process runs `git pack-refs --auto` twice while a
/// compaction is in hand: as the merged table's file is made, and as each
/// directory sync begins.
const PackedMeanwhile = shakedown.Layer(struct { packs: usize = 0, refused: usize = 0, other: *repo_mod.Repository }, .{ .dirDeleteFile = packAtDelete, .dirOpenDir = packAtSync });

fn packMeanwhile(l: *PackedMeanwhile) void {
    const store = l.state.other.refStore();
    if (store.pack(std.testing.allocator, l.base, .{ .auto = true, .objects = l.state.other.refObjects(), .hooks = null })) |_| {
        l.state.packs += 1;
    } else |err| switch (err) {
        // The list is locked: the compaction is putting its table in place.
        error.LockHeld => l.state.refused += 1,
        else => std.debug.panic("the other process's pack: {t}", .{err}),
    }
}

fn packAtDelete(userdata: ?*anyopaque, dir: Io.Dir, name: []const u8) Io.Dir.DeleteFileError!void {
    const l = PackedMeanwhile.of(userdata);
    if (std.mem.endsWith(u8, name, ".ref~pid.lock")) packMeanwhile(l);
    return l.base.vtable.dirDeleteFile(l.base.userdata, dir, name);
}

fn packAtSync(userdata: ?*anyopaque, dir: Io.Dir, name: []const u8, options: Io.Dir.OpenOptions) Io.Dir.OpenError!Io.Dir {
    const l = PackedMeanwhile.of(userdata);
    if (std.mem.eql(u8, name, ".")) packMeanwhile(l);
    return l.base.vtable.dirOpenDir(l.base.userdata, dir, name, options);
}

test "a table being merged is no table to a pack beside it, which cleans up what no list names" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var repo = try threeTables(gpa, io, tmp.dir);
    defer repo.deinit(io);
    const store = repo.refStore();
    try store.pack(gpa, io, .{ .objects = repo.refObjects(), .hooks = null });
    // Each table is more than twice the one after it, so the other process
    // finds nothing to merge and goes on to its cleaning.
    for ([_]usize{ 60, 12, 1 }, 0..) |count, table| {
        var tx = repo.beginRefs(null);
        defer tx.deinit(io);
        for (0..count) |i| {
            var name: [32]u8 = undefined;
            try tx.create(try std.mem.print(&name, "refs/tags/{d}-{d:0>3}", .{ table, i }), .{ .direct = try hash_mod.Oid.parse(.sha1, &@as([40]u8, @splat('1'))) });
        }
        try tx.commit(io, null);
        // The first table takes the one before it in.
        if (table == 0) try store.pack(gpa, io, .{ .objects = repo.refObjects(), .hooks = null });
    }
    try std.testing.expect(!try store.packRequired(gpa, io, .{ .auto = true, .objects = repo.refObjects(), .hooks = null }));

    var other = try repo_mod.Repository.open(gpa, io, tmp.dir, .{});
    defer other.deinit(io);
    var between: PackedMeanwhile = .init(io, .{ .other = &other });
    try reftablestack_mod.compactIn(gpa, between.io(), store.commonDir(), .{ .kind = .sha1, .which = .all }, store.reftableOptions());
    try std.testing.expect(between.state.packs != 0);

    try expectWholeStack(gpa, io, tmp.dir, 1, false);
    var after = try repo_mod.Repository.open(gpa, io, tmp.dir, .{});
    defer after.deinit(io);
    var tags = try after.refStore().list(gpa, io, "refs/tags/");
    defer tags.deinit();
    try expect.equal(@as(usize, 73), tags.entries.len);
}

test "a ref past the first block of the top of a table's index is read, in a table git wrote" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var git = try testgit.Repo.init(gpa, io, &.{"--ref-format=reftable"});
    defer git.deinit();
    try git.setConfig(io, "reftable.blockSize", "256");
    try git.exec(io, &.{ "commit", "-q", "--allow-empty", "-m", "one" });
    const head = try git.line(io, &.{ "rev-parse", "HEAD" });
    defer gpa.free(head);
    var input: std.ArrayList(u8) = .empty;
    defer input.deinit(gpa);
    for (0..400) |i| try input.print(gpa, "create refs/tags/t{d:0>3} {s}\n", .{ i, head });
    try runWithInput(io, &git, &.{ "update-ref", "--stdin" }, input.items);
    try git.exec(io, &.{"pack-refs"});

    var repo = try repo_mod.Repository.open(gpa, io, git.dir, .{});
    defer repo.deinit(io);
    for (0..400) |i| {
        var name: [32]u8 = undefined;
        try std.testing.expect(try repo.refStore().read(gpa, io, try std.mem.print(&name, "refs/tags/t{d:0>3}", .{i})) != null);
    }
    var tags = try repo.refStore().list(gpa, io, "refs/tags/");
    defer tags.deinit();
    try expect.equal(@as(usize, 400), tags.entries.len);
}

test "a symbolic ref to a ref with a name of more than a kilobyte is updated and logged, as git does it" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var git = try testgit.Repo.init(gpa, io, &.{"--ref-format=reftable"});
    defer git.deinit();
    try git.exec(io, &.{ "commit", "-q", "--allow-empty", "-m", "one" });
    const long = "refs/heads/" ++ @as([1200]u8, @splat('n'));
    const text = try git.line(io, &.{ "rev-parse", "HEAD" });
    defer gpa.free(text);
    const tip = try hash_mod.Oid.parse(.sha1, text);
    const who: object.Signature = .{ .name = "Fixture", .email = "fixture@example.com", .when_secs = 1_700_000_000, .offset_minutes = 0 };
    var repo = try repo_mod.Repository.open(gpa, io, git.dir, .{});
    defer repo.deinit(io);
    {
        var tx = repo.beginRefs(null);
        defer tx.deinit(io);
        try tx.create(long, .{ .direct = tip });
        try tx.commit(io, null);
    }
    // The line of `HEAD`'s log takes what the long name resolves to.
    {
        var tx = repo.beginRefs(null);
        defer tx.deinit(io);
        try tx.change("HEAD", .{ .symbolic = long }, .any, .{ .no_deref = true });
        try tx.commit(io, .{ .who = who, .message = "to the long name", .policy = .standard });
    }
    // And so does what an edit of `HEAD` itself expects of it.
    {
        var tx = repo.beginRefs(null);
        defer tx.deinit(io);
        try tx.change("HEAD", .{ .direct = tip }, .{ .matches = tip }, .{ .no_deref = true });
        try tx.prepare(io);
        tx.abort(io);
    }
    const at = try git.line(io, &.{ "symbolic-ref", "HEAD" });
    defer gpa.free(at);
    try std.testing.expectEqualStrings(long, at);
    const logged = try git.line(io, &.{ "reflog", "-1", "--format=%H %gs", "HEAD" });
    defer gpa.free(logged);
    const want = try gpa.print("{s} to the long name", .{text});
    defer gpa.free(want);
    try std.testing.expectEqualStrings(want, logged);
}

test "refs with names too long for two to share a block are written, and git reads them" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var git = try testgit.Repo.init(gpa, io, &.{"--ref-format=reftable"});
    defer git.deinit();
    try git.exec(io, &.{ "commit", "-q", "--allow-empty", "-m", "one" });
    const head = try git.line(io, &.{ "rev-parse", "HEAD" });
    defer gpa.free(head);
    var repo = try repo_mod.Repository.open(gpa, io, git.dir, .{});
    defer repo.deinit(io);
    var names: [6]["refs/heads/".len + 2100]u8 = undefined;
    {
        var tx = repo.beginRefs(null);
        defer tx.deinit(io);
        for (&names, "abcdef") |*name, letter| {
            name["refs/heads/".len..].* = @splat(letter);
            name[0.."refs/heads/".len].* = "refs/heads/".*;
            try tx.create(name, .{ .direct = try hash_mod.Oid.parse(.sha1, head) });
        }
        try tx.commit(io, null);
    }
    for (&names) |*name| {
        const read = try git.line(io, &.{ "rev-parse", "--verify", name });
        defer gpa.free(read);
        try std.testing.expectEqualStrings(head, read);
    }
}
