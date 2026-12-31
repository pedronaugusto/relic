//! `Odb.holdWrites`: objects kept in memory, read there by everything that
//! reads the database, seen by nobody else, and then written out or dropped.

const std = @import("std");
const expect = @import("shakedown").expect;
const Io = std.Io;

const testgit = @import("git.zig");
const made_history = @import("made_history.zig");
const repo_mod = @import("../repo/repo.zig");
const odb_mod = @import("../odb/odb.zig");
const hash = @import("../hash/hash.zig");
const object = @import("../object/object.zig");
const merge = @import("../merge/merge.zig");

const Odb = odb_mod.Odb;
const Oid = hash.Oid;
const History = made_history.History;
const gpa = std.testing.allocator;
const io = std.testing.io;

const who: object.Signature = .{ .name = "T", .email = "t@example.invalid", .when_secs = 1_700_000_000, .offset_minutes = 0 };

fn blobName(bytes: []const u8) Oid {
    return hash.Hasher.object(.sha1, "blob", bytes);
}

/// How many loose objects and packs git finds in the repository.
fn onDisk(git: *testgit.Repo) !struct { loose: usize, packed_objects: usize, packs: usize } {
    const text = try git.run(io, &.{ "count-objects", "-v" });
    defer gpa.free(text);
    var found: [3]usize = @splat(0);
    for ([_][]const u8{ "count: ", "in-pack: ", "packs: " }, &found) |label, *n| {
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |line| {
            if (std.mem.cutPrefix(u8, line, label)) |digits| n.* = try std.fmt.parseInt(usize, digits, 10);
        }
    }
    return .{ .loose = found[0], .packed_objects = found[1], .packs = found[2] };
}

/// Whether git finds `oid` in the repository.
fn gitHas(git: *testgit.Repo, oid: Oid) !bool {
    var hex: [hash.max_hex_len]u8 = undefined;
    var ran = try git.capture(io, &.{ "cat-file", "-e", oid.hex(&hex) });
    defer ran.deinit(gpa);
    return ran.code == 0;
}

test "an object held in memory is read every way, seen by no other program, and gone once dropped" {
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    var repo = try repo_mod.Repository.open(gpa, io, git.dir, .{});
    defer repo.deinit(io);
    const db = repo.objectDatabase();
    const body = "held in memory\n";
    const stored = try db.write(io, .blob, "on the disk\n");

    db.holdWrites();
    const oid = try db.write(io, .blob, body);
    try std.testing.expect(oid.eql(blobName(body)));
    _ = try db.write(io, .blob, body);
    // One a file holds is not kept a second time.
    _ = try db.write(io, .blob, "on the disk\n");
    try expect.equal(Odb.HeldSize{ .objects = 1, .bytes = body.len }, db.heldSize());
    try expect.equal(@as(usize, 1), (try onDisk(&git)).loose);
    try std.testing.expect(!try gitHas(&git, oid));

    const read = try db.read(io, oid);
    defer gpa.free(read.bytes);
    try std.testing.expectEqualStrings(body, read.bytes);
    try expect.equal(object.Type.blob, read.type);
    var buffer: std.ArrayList(u8) = .empty;
    defer buffer.deinit(gpa);
    try std.testing.expectEqualStrings(body, (try db.readInto(io, oid, &buffer)).bytes);
    for ([_]u64{ body.len, body.len - 1 }) |limit| switch (try db.readOrStream(io, oid, limit)) {
        .whole => |whole| {
            defer gpa.free(whole.bytes);
            try std.testing.expect(limit == body.len);
            try std.testing.expectEqualStrings(body, whole.bytes);
        },
        .stream => |opened| {
            defer opened.close(io);
            try std.testing.expect(limit < body.len);
            try expect.equal(@as(u64, body.len), opened.size);
        },
    };
    try expect.equal(object.Header{ .type = .blob, .size = body.len }, try db.readHeader(io, oid));
    try std.testing.expect(try db.exists(io, oid));
    try std.testing.expect(!try db.existsOwn(io, oid));
    try expect.equal(@as(u64, 0), (try db.placement(io, oid)).disk_size);
    var hex: [hash.max_hex_len]u8 = undefined;
    try std.testing.expect(oid.eql(try db.findPrefix(io, oid.hex(&hex)[0..12])));
    var alike = try db.listPrefix(io, hex[0..12]);
    defer alike.deinit(gpa);
    try expect.equal(@as(usize, 1), alike.count());
    var all = try db.listObjects(io);
    defer all.deinit(gpa);
    try std.testing.expect(all.contains(oid) and all.contains(stored));

    // A stream open on it reads on when it is dropped.
    const stream = try db.stream(io, oid);
    defer stream.close(io);
    db.dropHeld();
    var streamed: [body.len]u8 = undefined;
    try stream.reader().readSliceAll(&streamed);
    try std.testing.expectEqualStrings(body, &streamed);
    try std.testing.expect(!try db.exists(io, oid));
    try expect.failure(error.ObjectNotFound, db.read(io, oid));
    try expect.equal(Odb.HeldSize{}, db.heldSize());
    try expect.equal(@as(usize, 1), (try onDisk(&git)).loose);

    // Nothing is held any more.
    _ = try db.write(io, .blob, body);
    try std.testing.expect(try gitHas(&git, oid));
}

test "a history held in memory is one pack, or loose files, that git reads whole" {
    for ([_]Odb.HeldAs{ .pack, .loose }) |as| {
        var git = try testgit.Repo.init(gpa, io, &.{});
        defer git.deinit();
        var repo = try repo_mod.Repository.open(gpa, io, git.dir, .{});
        defer repo.deinit(io);
        const db = repo.objectDatabase();
        var h: History = .{ .gpa = gpa, .arena = .init(gpa), .repo = &repo, .io = io };
        defer h.arena.deinit();
        var prng: std.Random.DefaultPrng = .init(0x3e1d);
        db.holdWrites();
        const commits = try h.grow(prng.random());
        const tip = commits[commits.len - 1].oid;
        const held = db.heldSize();
        try expect.equal(@as(usize, 0), (try onDisk(&git)).loose);

        // One of them reaches the disk another way before the rest.
        const known = try db.read(io, tip);
        defer gpa.free(known.bytes);
        gpa.free(try git.runInput(io, &.{ "hash-object", "-t", "commit", "-w", "--stdin" }, known.bytes));

        const report = try db.writeHeld(io, as);
        try expect.equal(Odb.HeldSize{}, db.heldSize());
        const there = try onDisk(&git);
        switch (as) {
            .pack => {
                try expect.equal(held.objects - 1, @as(usize, report.?.objects));
                try expect.equal(held.objects - 1, there.packed_objects);
                try expect.equal(@as(usize, 1), there.packs);
                try expect.equal(@as(usize, 1), there.loose);
            },
            .loose => {
                try std.testing.expect(report == null);
                try expect.equal(held.objects, there.loose);
                try expect.equal(@as(usize, 0), there.packs);
            },
        }
        try git.exec(io, &.{ "fsck", "--full", "--strict", "--no-dangling" });
        var hex: [hash.max_hex_len]u8 = undefined;
        try git.exec(io, &.{ "rev-list", "--objects", "--quiet", tip.hex(&hex) });
        // Nothing left to write is no pack.
        db.holdWrites();
        try std.testing.expect(try db.writeHeld(io, .pack) == null);
        try expect.equal(there.packs, (try onDisk(&git)).packs);
    }
}

test "no ref and no index names an object that is in memory alone" {
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    var repo = try repo_mod.Repository.open(gpa, io, git.dir, .{});
    defer repo.deinit(io);
    const db = repo.objectDatabase();
    db.holdWrites();
    const blob = try db.write(io, .blob, "a\n");
    var top: object.Tree.Builder = .init(gpa, .sha1);
    defer top.deinit();
    try top.add(.file, "a", blob);
    const bytes = try top.build();
    defer gpa.free(bytes);
    const tree = try db.write(io, .tree, bytes);
    const commit = try repo.writeCommit(io, .{ .tree = tree, .author = who, .committer = who, .message = "c\n" }, .{});

    {
        var tx = repo.beginRefs(null);
        defer tx.deinit(io);
        try tx.update("refs/heads/main", .{ .direct = commit }, .must_not_exist);
        try expect.failure(error.ObjectsHeld, tx.commit(io, .{ .who = who, .message = "m", .policy = repo.reflogPolicy() }));
        var locked = try repo.lockIndex(io);
        defer locked.deinit(io);
        try expect.failure(error.ObjectsHeld, locked.commit(io));
    }
    try expect.failure(error.ObjectsHeld, db.syncBatch(io));
    const refs = try git.run(io, &.{ "for-each-ref", "--format=%(refname)" });
    defer gpa.free(refs);
    try std.testing.expectEqualStrings("", refs);

    // The objects a commit reaches may be asked for by its name, and the
    // rest dropped.
    const other = try db.write(io, .blob, "of no commit\n");
    try db.makeDurable(io, &.{commit});
    db.dropHeld();
    try std.testing.expect(!try gitHas(&git, other));
    var tx = repo.beginRefs(null);
    defer tx.deinit(io);
    try tx.update("refs/heads/main", .{ .direct = commit }, .must_not_exist);
    try tx.commit(io, .{ .who = who, .message = "m", .policy = repo.reflogPolicy() });
    try git.exec(io, &.{ "fsck", "--full", "--strict" });
}

test "streams and packs begun while writes are held go to memory too, whole or not at all" {
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    var repo = try repo_mod.Repository.open(gpa, io, git.dir, .{});
    defer repo.deinit(io);
    const db = repo.objectDatabase();
    db.holdWrites();

    const filling = try db.beginPack(io, .{});
    {
        errdefer db.abortPack(io, filling);
        try std.testing.expect((try db.writeInto(io, filling, .blob, "into")).eql(blobName("into")));
        var in: Io.Reader = .fixed("read from");
        try std.testing.expect((try db.writeIntoFrom(io, filling, &in, .{ .type = .blob, .size = 9 })).eql(blobName("read from")));
        var short: Io.Reader = .fixed("short");
        try expect.failure(error.ShortRead, db.writeIntoFrom(io, filling, &short, .{ .type = .blob, .size = 9 }));
        var other: Io.Reader = .fixed("other");
        try expect.failure(error.ObjectNameMismatch, db.writeIntoFrom(io, filling, &other, .{ .type = .blob, .size = 5, .expect = blobName("into") }));
    }
    try std.testing.expect(try db.finishPack(io, filling) == null);
    try expect.equal(@as(usize, 2), db.heldSize().objects);

    {
        var stream: odb_mod.ObjectStream = undefined;
        try db.writeStream(io, .blob, 8, &stream);
        defer stream.deinit(io);
        try stream.write("in ");
        try stream.writer().writeAll("parts");
        try expect.failure(error.CorruptLooseObject, stream.write("!"));
        try std.testing.expect((try stream.finish(io)).eql(blobName("in parts")));
    }
    {
        var given_up: odb_mod.ObjectStream = undefined;
        try db.writeStream(io, .blob, 8, &given_up);
        try given_up.write("half");
        given_up.abort(io);
        var misnamed: odb_mod.ObjectStream = undefined;
        try db.writeStream(io, .blob, 1, &misnamed);
        defer misnamed.deinit(io);
        misnamed.expected = blobName("into");
        try misnamed.write("x");
        try expect.failure(error.ObjectNameMismatch, misnamed.finish(io));
    }
    try expect.equal(@as(usize, 3), db.heldSize().objects);
    {
        // One begun while writes were held, finished once they are not.
        var late: odb_mod.ObjectStream = undefined;
        try db.writeStream(io, .blob, 4, &late);
        defer late.deinit(io);
        try late.write("late");
        db.dropHeld();
        try std.testing.expect(try gitHas(&git, try late.finish(io)));
    }
    const there = try onDisk(&git);
    try expect.equal(@as(usize, 1), there.loose);
    try expect.equal(@as(usize, 0), there.packs);
}

test "a merge tried in memory gives the tree git gives, and writes nothing" {
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    var repo = try repo_mod.Repository.open(gpa, io, git.dir, .{});
    defer repo.deinit(io);
    const db = repo.objectDatabase();
    var h: History = .{ .gpa = gpa, .arena = .init(gpa), .repo = &repo, .io = io };
    defer h.arena.deinit();
    const a = h.arena.allocator();
    var files: History.Files = .empty;
    try files.put(a, "f", "1\n2\n3\n4\n5\n");
    const base = try h.commit(&files, &.{}, 1_700_000_000);
    try files.put(a, "f", "one\n2\n3\n4\n5\n");
    const ours = try h.commit(&files, &.{base}, 1_700_000_100);
    try files.put(a, "f", "1\n2\n3\n4\nfive\n");
    const theirs = try h.commit(&files, &.{base}, 1_700_000_200);

    const before = try onDisk(&git);
    db.holdWrites();
    var trees: [3]Oid = undefined;
    for ([_]Oid{ base, ours, theirs }, &trees) |commit, *tree| tree.* = (try db.peelTo(io, commit, .tree)).?;
    var merged = try merge.trees(gpa, io, db, .{ .base = trees[0], .ours = trees[1], .theirs = trees[2] }, .{ .content_merge = true });
    defer merged.deinit();
    const result = try merge.tree(io, db, &merged);
    try expect.equal(before, try onDisk(&git));
    const entry = (try db.treeEntry(io, result, "f")).?;
    const text = try db.read(io, entry.oid);
    defer gpa.free(text.bytes);
    try std.testing.expectEqualStrings("one\n2\n3\n4\nfive\n", text.bytes);
    db.dropHeld();

    var hexes: [2][hash.max_hex_len]u8 = undefined;
    const theirs_tree = try git.run(io, &.{ "merge-tree", "--write-tree", ours.hex(&hexes[0]), theirs.hex(&hexes[1]) });
    defer gpa.free(theirs_tree);
    var hex: [hash.max_hex_len]u8 = undefined;
    try std.testing.expectEqualStrings(std.mem.trim(u8, theirs_tree, "\n"), result.hex(&hex));
}

test "objects that could not be written out are in memory still" {
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    try git.dir.deleteDir(io, ".git/objects/pack");
    var repo = try repo_mod.Repository.open(gpa, io, git.dir, .{});
    defer repo.deinit(io);
    const db = repo.objectDatabase();
    db.holdWrites();
    const oid = try db.write(io, .blob, "kept\n");
    // A file where the packs' directory is to be.
    try git.writeFile(io, ".git/objects/pack", "");
    try expect.failure(error.NotDir, db.writeHeld(io, .pack));
    const read = try db.read(io, oid);
    defer gpa.free(read.bytes);
    try std.testing.expectEqualStrings("kept\n", read.bytes);
    try git.dir.deleteFile(io, ".git/objects/pack");
    try expect.equal(@as(u32, 1), (try db.writeHeld(io, .pack)).?.objects);
    try std.testing.expect(try gitHas(&git, oid));
}
