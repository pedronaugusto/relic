//! The object database beside other processes: what git, or another handle,
//! does to the files under `objects/` while a database has them open, and
//! what each of its operations then leaves for whoever reads them next.
const std = @import("std");
const builtin = @import("builtin");
const expect = @import("shakedown").expect;
const testgit = @import("../testing/git.zig");
const fs = @import("../fs/fs.zig");
const hash = @import("../hash/hash.zig");
const odb_mod = @import("odb.zig");
const pack_mod = @import("pack.zig");
const retention = @import("keep.zig");
const shakedown = @import("shakedown");
const airlock_testing = @import("airlock.testing");
const testing = std.testing;
const Io = std.Io;
const Oid = hash.Oid;
const Odb = odb_mod.Odb;
const gpa = testing.allocator;
const io = testing.io;

/// A database over `repo`'s objects.
fn openDatabase(repo: *testgit.Repo) !Odb {
    const git_dir = try repo.gitDir(io);
    defer git_dir.close(io);
    return Odb.open(gpa, io, git_dir, .sha1, .{});
}

/// `text` in the file `path`, committed.
fn commitFile(repo: *testgit.Repo, path: []const u8, text: []const u8) !void {
    try repo.writeFile(io, path, text);
    try repo.exec(io, &.{ "add", path });
    try repo.exec(io, &.{ "commit", "-qm", path });
}

/// Each of `contents` a blob no ref reaches, all in one pack and no longer
/// loose; the pack's base name, the caller's.
fn packBlobs(repo: *testgit.Repo, contents: []const []const u8) ![]u8 {
    var names: std.ArrayList(u8) = .empty;
    defer names.deinit(gpa);
    for (contents) |bytes| {
        const name = try repo.runInput(io, &.{ "hash-object", "-w", "--stdin" }, bytes);
        defer gpa.free(name);
        try names.appendSlice(gpa, name);
    }
    const made = try repo.runInput(io, &.{ "pack-objects", "-q", ".git/objects/pack/pack" }, names.items);
    defer gpa.free(made);
    try repo.exec(io, &.{"prune-packed"});
    return gpa.print("pack-{s}", .{std.mem.trim(u8, made, "\r\n")});
}

/// The name in a pack's base name, `pack-<name>`.
fn packName(base: []const u8) !Oid {
    return Oid.parse(.sha1, base["pack-".len..]);
}

fn blobName(bytes: []const u8) Oid {
    return hash.Hasher.object(.sha1, "blob", bytes);
}

/// Where a loose object's file is, from the working tree; the caller's.
fn loosePath(oid: Oid) ![]u8 {
    var hex: [hash.max_hex_len]u8 = undefined;
    const text = oid.hex(&hex);
    return gpa.print(".git/objects/{s}/{s}", .{ text[0..2], text[2..] });
}

/// That git reads each of `contents` as a blob.
fn expectBlobs(repo: *testgit.Repo, contents: []const []const u8) !void {
    for (contents) |bytes| {
        var hex: [hash.max_hex_len]u8 = undefined;
        const read = try repo.run(io, &.{ "cat-file", "blob", blobName(bytes).hex(&hex) });
        defer gpa.free(read);
        try testing.expectEqualStrings(bytes, read);
    }
}

test "an object whose pack another process removed is written again, by every way in" {
    // Windows does not remove a file held open.
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    var repo = try testgit.Repo.init(gpa, io, &.{});
    defer repo.deinit();
    try commitFile(&repo, "a", "reached\n");
    const contents = [_][]const u8{ "written\n", "written into a pack\n", "read into a pack\n", "owned\n" };
    gpa.free(try packBlobs(&repo, &contents));
    var db = try openDatabase(&repo);
    defer db.deinit(io);
    for (contents) |bytes| try testing.expect(try db.exists(io, blobName(bytes)));

    // One pack of what the refs reach; the blobs' goes.
    try repo.exec(io, &.{ "repack", "-a", "-d", "-q" });
    _ = try db.write(io, .blob, contents[0]);
    const filling = try db.beginPack(io, .{});
    {
        errdefer db.abortPack(io, filling);
        _ = try db.writeInto(io, filling, .blob, contents[1]);
        var in: Io.Reader = .fixed(contents[2]);
        _ = try db.writeIntoFrom(io, filling, &in, .{ .type = .blob, .size = contents[2].len });
    }
    try db.own(io, blobName(contents[3]));
    const written = (try db.finishPack(io, filling)) orelse return error.TestUnexpectedResult;
    try expect.equal(@as(u32, 2), written.objects);
    try expectBlobs(&repo, &contents);
}

test "a pack gone from the directory is searched no more after a scan, and one that replaced it is" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    var repo = try testgit.Repo.init(gpa, io, &.{});
    defer repo.deinit();
    try commitFile(&repo, "a", "reached\n");
    const contents = [_][]const u8{"dropped\n"};
    gpa.free(try packBlobs(&repo, &contents));
    var db = try openDatabase(&repo);
    defer db.deinit(io);
    // A stream open over the pack reads on when it goes.
    const stream = try db.stream(io, blobName(contents[0]));
    defer stream.close(io);

    try repo.exec(io, &.{ "repack", "-a", "-d", "-q" });
    try db.refresh(io);
    try expect.equal(@as(usize, 1), db.packCount());
    try testing.expect(!try db.exists(io, blobName(contents[0])));
    try expect.failure(error.ObjectNotFound, db.read(io, blobName(contents[0])));
    try testing.expect(try db.exists(io, blobName("reached\n")));
    var read: [contents[0].len]u8 = undefined;
    try stream.reader().readSliceAll(&read);
    try testing.expectEqualStrings(contents[0], &read);
}

test "writing an object already there sets the time of the file that holds it, and a cruft pack holds none" {
    var repo = try testgit.Repo.init(gpa, io, &.{});
    defer repo.deinit();
    const contents = [_][]const u8{ "in a pack\n", "in a cruft pack\n", "loose\n" };
    const plain = try packBlobs(&repo, contents[0..1]);
    defer gpa.free(plain);
    const cruft = try packBlobs(&repo, contents[1..2]);
    defer gpa.free(cruft);
    const mtimes = try gpa.print(".git/objects/pack/{s}.mtimes", .{cruft});
    defer gpa.free(mtimes);
    try repo.writeFile(io, mtimes, "");
    const pack_path = try gpa.print(".git/objects/pack/{s}.pack", .{plain});
    defer gpa.free(pack_path);

    var db = try openDatabase(&repo);
    defer db.deinit(io);
    _ = try db.write(io, .blob, contents[2]);
    const loose_path = try loosePath(blobName(contents[2]));
    defer gpa.free(loose_path);
    const long_ago: Io.File.SetTimestampsOptions = .{ .modify_timestamp = .{ .new = .{ .nanoseconds = 1_000_000_000 * std.time.ns_per_s } } };
    for ([_][]const u8{ pack_path, loose_path }) |path| try fs.setTimestamps(io, repo.dir, path, long_ago);
    for (contents) |bytes| _ = try db.write(io, .blob, bytes);
    for ([_][]const u8{ pack_path, loose_path }) |path| {
        const stat = try repo.dir.statFile(io, path, .{});
        try testing.expect(stat.mtime.nanoseconds > 1_100_000_000 * std.time.ns_per_s);
    }
    // The cruft pack's object is loose now, and dated by its own file.
    const freed = try loosePath(blobName(contents[1]));
    defer gpa.free(freed);
    try repo.dir.access(io, freed, .{});
}

test "a loose object is taken for packed only while its pack's files are there" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    var repo = try testgit.Repo.init(gpa, io, &.{});
    defer repo.deinit();
    const contents = [_][]const u8{ "first\n", "second\n", "third\n" };
    const base = try packBlobs(&repo, &contents);
    defer gpa.free(base);
    var ours = try openDatabase(&repo);
    defer ours.deinit(io);
    var theirs = try openDatabase(&repo);
    defer theirs.deinit(io);

    // Another handle stores the pack's objects loose and takes it away.
    try theirs.unpackPack(io, try packName(base), .{});
    try expect.equal(@as(u32, 0), try ours.prunePacked(io, false));
    try expectBlobs(&repo, &contents);

    // Packed again, where this handle has not looked since, they go.
    var names: std.ArrayList(u8) = .empty;
    defer names.deinit(gpa);
    for (contents[0..2]) |bytes| try names.print(gpa, "{f}\n", .{blobName(bytes)});
    gpa.free(try repo.runInput(io, &.{ "pack-objects", "-q", ".git/objects/pack/pack" }, names.items));
    try expect.equal(@as(u32, 2), try ours.prunePacked(io, false));
    try expectBlobs(&repo, &contents);
}

/// A token over the pack `base` of `repo`, as a fetch or a push that
/// brought it holds one.
fn holdPack(repo: *testgit.Repo, base: []const u8) !retention.Token {
    var dir = try repo.dir.openDir(io, ".git/objects/pack", .{});
    defer dir.close(io);
    return retention.Token.open(gpa, io, dir, try packName(base));
}

test "two packs unpacked at once leave loose what only the two of them hold" {
    // Windows removes no file that is open.
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    var repo = try testgit.Repo.init(gpa, io, &.{});
    defer repo.deinit();
    const contents = [_][]const u8{ "in both\n", "in the first\n", "in the second\n" };
    const first = try packBlobs(&repo, contents[0..2]);
    defer gpa.free(first);
    const second = try packBlobs(&repo, &.{ contents[0], contents[2] });
    defer gpa.free(second);
    var ours = try openDatabase(&repo);
    defer ours.deinit(io);
    var theirs = try openDatabase(&repo);
    defer theirs.deinit(io);
    var our_token = try holdPack(&repo, first);
    defer our_token.deinit(io);
    var their_token = try holdPack(&repo, second);
    defer their_token.deinit(io);

    // The second pack's receiver may have seen the first one hold it.
    try ours.unpackPack(io, try packName(first), .{ .held = (&our_token)[0..1] });
    const path = try loosePath(blobName(contents[0]));
    defer gpa.free(path);
    try repo.dir.access(io, path, .{});
    // Nor is a loose object there for the pack's sake to be let go.
    try expect.equal(@as(u32, 0), try ours.prunePacked(io, false));

    try theirs.unpackPack(io, try packName(second), .{ .held = (&their_token)[0..1] });
    try expect.equal(@as(usize, 0), try countPackFiles(&repo, ".pack"));
    try expect.equal(@as(usize, 0), try countPackFiles(&repo, ".keep"));
    try expectBlobs(&repo, &contents);
}

test "an object made durable while its pack is about to be unpacked is durable loose" {
    var repo = try testgit.Repo.init(gpa, io, &.{});
    defer repo.deinit();
    const text = "in a pack that goes\n";
    const base = try packBlobs(&repo, &.{text});
    defer gpa.free(base);
    var token = try holdPack(&repo, base);
    defer token.deinit(io);
    const seam = try airlock_testing.Seam.create(gpa, io, .{});
    defer seam.destroy();
    const git_dir = try repo.gitDir(io);
    defer git_dir.close(io);
    var db = try Odb.open(gpa, seam.io(), git_dir, .sha1, .{ .fsync = .off });
    defer db.deinit(seam.io());
    const path = try loosePath(blobName(text));
    defer gpa.free(path);

    // The pack's files are not what is synced.
    const pack_files = [_]airlock_testing.Plan.Entry{ failsSync(".pack"), failsSync(".idx") };
    seam.setPlan(&pack_files);
    try db.makeDurable(seam.io(), &.{blobName(text)});
    try repo.dir.access(io, path, .{});
    // The loose file is.
    const loose = [_]airlock_testing.Plan.Entry{failsSync(std.Io.Dir.path.basename(path))};
    seam.setPlan(&loose);
    if (db.makeDurable(seam.io(), &.{blobName(text)})) |_| return error.TestUnexpectedResult else |_| {}
}

/// The plan entry that fails each open, for a sync, of a file whose name
/// ends in `suffix`.
fn failsSync(suffix: []const u8) airlock_testing.Plan.Entry {
    return .{ .at = .{ .nth = .{ .call = .open_file, .n = 1, .path = .{ .suffix = suffix } } }, .fault = .{ .code = airlock_testing.io_error }, .times = 0 };
}

test "an object only an alternate and a pack about to be unpacked hold is taken in all the same" {
    var lender = try testgit.Repo.init(gpa, io, &.{});
    defer lender.deinit();
    var repo = try testgit.Repo.init(gpa, io, &.{});
    defer repo.deinit();
    const text = "borrowed\n";
    gpa.free(try packBlobs(&lender, &.{text}));
    const base = try packBlobs(&repo, &.{text});
    defer gpa.free(base);
    const objects = try lender.dir.realPathFileAlloc(io, ".git/objects", gpa);
    defer gpa.free(objects);
    const line = try gpa.print("{s}\n", .{objects});
    defer gpa.free(line);
    try repo.writeFile(io, ".git/objects/info/alternates", line);
    var db = try openDatabase(&repo);
    defer db.deinit(io);
    var token = try holdPack(&repo, base);
    defer token.deinit(io);
    try db.own(io, blobName(text));
    const path = try loosePath(blobName(text));
    defer gpa.free(path);
    try repo.dir.access(io, path, .{});
}

/// Every pack in the repository a promisor remote's, by an empty mark.
fn markPromised(repo: *testgit.Repo) !void {
    var dir = try repo.dir.openDir(io, ".git/objects/pack", .{ .iterate = true });
    defer dir.close(io);
    var names: std.ArrayList([]u8) = .empty;
    defer {
        for (names.items) |name| gpa.free(name);
        names.deinit(gpa);
    }
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (!std.mem.endsWith(u8, entry.name, ".pack")) continue;
        try names.ensureUnusedCapacity(gpa, 1);
        names.appendAssumeCapacity(try gpa.print("{s}.promisor", .{entry.name[0 .. entry.name.len - ".pack".len]}));
    }
    for (names.items) |name| try dir.writeFile(io, .{ .sub_path = name, .data = "" });
}

/// How many files in the pack directory end in `extension`.
fn countPackFiles(repo: *testgit.Repo, extension: []const u8) !usize {
    var dir = try repo.dir.openDir(io, ".git/objects/pack", .{ .iterate = true });
    defer dir.close(io);
    var count: usize = 0;
    var it = dir.iterate();
    while (try it.next(io)) |entry| count += @intFromBool(std.mem.endsWith(u8, entry.name, extension));
    return count;
}

test "a repack removes no pack for the sake of one a fetch or a push under way holds" {
    // Windows removes no file that is open.
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    var repo = try testgit.Repo.init(gpa, io, &.{});
    defer repo.deinit();
    const contents = [_][]const u8{ "in both\n", "in the old pack\n", "received\n" };
    gpa.free(try packBlobs(&repo, contents[0..2]));
    const received = try packBlobs(&repo, &.{ contents[0], contents[2] });
    defer gpa.free(received);
    var token = try holdPack(&repo, received);
    defer token.deinit(io);
    {
        var db = try openDatabase(&repo);
        defer db.deinit(io);
        _ = try db.repack(io, .{ .remove_packs = true });
    }
    // Its receiver saw the old pack hold the object, and takes its own away.
    var dir = try repo.dir.openDir(io, ".git/objects/pack", .{ .iterate = true });
    defer dir.close(io);
    for ([_][]const u8{ ".idx", ".pack" }) |extension| {
        const name = try gpa.print("{s}{s}", .{ received, extension });
        defer gpa.free(name);
        try dir.deleteFile(io, name);
    }
    try expectBlobs(&repo, contents[0..2]);
}

test "a pack goes with each file beside it that has room for its name" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    // With `.pack` 250 bytes are 255, the longest name of a file, and with
    // `.bitmap` two more.
    const long: [250]u8 = @splat('p');
    for ([_]usize{ 200, 250 }) |len| {
        for ([_][]const u8{ ".idx", ".pack", ".rev" }) |extension| {
            const name = try gpa.print("{s}{s}", .{ long[0..len], extension });
            defer gpa.free(name);
            try tmp.dir.writeFile(io, .{ .sub_path = name, .data = "" });
        }
        try testing.expect(try Odb.removePackFiles(io, tmp.dir, long[0..len]));
        try testing.expect(!try Odb.removePackFiles(io, tmp.dir, long[0..len]));
        var left = tmp.dir.iterate();
        try testing.expect(try left.next(io) == null);
    }
}

test "a pack whose .keep may not be read is kept, and stops nothing, as git only looks for the file" {
    // Windows has no mode that keeps a file's own user from reading it.
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    // Root reads everything.
    if ((@import("../fs/platform.zig").effectiveUid() orelse 0) == 0) return error.SkipZigTest;
    var repo = try testgit.Repo.init(gpa, io, &.{});
    defer repo.deinit();
    const contents = [_][]const u8{ "in the kept pack\n", "in the other\n" };
    const base = try packBlobs(&repo, contents[0..1]);
    defer gpa.free(base);
    gpa.free(try packBlobs(&repo, contents[1..2]));
    var dir = try repo.dir.openDir(io, ".git/objects/pack", .{ .iterate = true });
    defer dir.close(io);
    const marker = try gpa.print("{s}.keep", .{base});
    defer gpa.free(marker);
    try dir.writeFile(io, .{ .sub_path = marker, .data = "" });
    try dir.setFilePermissions(io, marker, .fromMode(0), .{});

    var db = try openDatabase(&repo);
    defer db.deinit(io);
    const listed = try db.listPacks(gpa, io, .own);
    defer gpa.free(listed);
    try expect.equal(@as(usize, 2), listed.len);
    for (listed) |each| try expect.equal(std.mem.eql(u8, each.name, base), each.kept);
    _ = try db.prunePacked(io, false);
    _ = try db.repack(io, .{ .remove_packs = true });
    try dir.access(io, marker, .{});
    try repo.exec(io, &.{ "repack", "-adq" });
    try expectBlobs(&repo, contents[0..1]);
}

test "a repack removes only packs it collected, one that came since the database last looked among them" {
    var repo = try testgit.Repo.init(gpa, io, &.{});
    defer repo.deinit();
    try commitFile(&repo, "a", "promised\n");
    try repo.exec(io, &.{ "repack", "-a", "-d", "-q" });
    try markPromised(&repo);
    var db = try openDatabase(&repo);
    defer db.deinit(io);

    // git packs what was made here, and one object more is loose.
    try commitFile(&repo, "b", "packed by git\n");
    try repo.exec(io, &.{ "repack", "-d", "-q" });
    try commitFile(&repo, "c", "loose\n");
    const report = try db.repack(io, .{ .remove_packs = true });
    try expect.equal(@as(u32, 2), report.packs_removed);
    try expect.equal(@as(usize, 2), try countPackFiles(&repo, ".pack"));
    try expect.equal(@as(usize, 1), try countPackFiles(&repo, ".promisor"));
    try repo.exec(io, &.{ "fsck", "--no-progress" });
    try expectBlobs(&repo, &.{ "promised\n", "packed by git\n", "loose\n" });
}

test "a repack that removes packs a multi-pack index names removes the index, as git's does" {
    var repo = try testgit.Repo.init(gpa, io, &.{});
    defer repo.deinit();
    for ([_][]const u8{ "a", "b" }) |path| {
        try commitFile(&repo, path, path);
        try repo.exec(io, &.{ "repack", "-d", "-q" });
    }
    try repo.exec(io, &.{ "multi-pack-index", "write" });
    var db = try openDatabase(&repo);
    defer db.deinit(io);
    try expect.equal(@as(usize, 1), db.multiPackIndexCount());
    const report = try db.repack(io, .{ .remove_packs = true });
    try expect.equal(@as(u32, 2), report.packs_removed);
    try expect.equal(@as(usize, 0), db.multiPackIndexCount());
    try expect.equal(@as(usize, 0), try countPackFiles(&repo, "multi-pack-index"));
    try repo.exec(io, &.{ "fsck", "--no-progress" });
    try expectBlobs(&repo, &.{ "a", "b" });
}

test "a repack of nothing but promisor packs leaves one, and reports it" {
    var repo = try testgit.Repo.init(gpa, io, &.{});
    defer repo.deinit();
    for ([_][]const u8{ "a", "b" }) |path| {
        try commitFile(&repo, path, path);
        try repo.exec(io, &.{ "repack", "-d", "-q" });
    }
    try markPromised(&repo);
    var db = try openDatabase(&repo);
    defer db.deinit(io);
    const report = try db.repack(io, .{ .remove_packs = true });
    try expect.equal(@as(u32, 2), report.packs_removed);
    try expect.equal(@as(u32, 6), report.written.?.objects);
    try expect.equal(@as(usize, 1), try countPackFiles(&repo, ".pack"));
    try expect.equal(@as(usize, 1), try countPackFiles(&repo, ".promisor"));
    try repo.exec(io, &.{ "fsck", "--no-progress" });
    // Again, and there is one still.
    _ = try db.repack(io, .{ .remove_packs = true });
    try expect.equal(@as(usize, 1), try countPackFiles(&repo, ".pack"));
}

/// The object `rev` names in `repo`.
fn revision(repo: *testgit.Repo, rev: []const u8) !Oid {
    const text = try repo.line(io, &.{ "rev-parse", rev });
    defer gpa.free(text);
    return Oid.parse(.sha1, text);
}

test "a shallow clone's commit is made durable without the parents it was cut from" {
    var repo = try testgit.Repo.init(gpa, io, &.{});
    defer repo.deinit();
    try commitFile(&repo, "a", "cut\n");
    try commitFile(&repo, "b", "kept\n");
    const head = try revision(&repo, "HEAD");
    const parent_path = try loosePath(try revision(&repo, "HEAD~1"));
    defer gpa.free(parent_path);
    try repo.dir.deleteFile(io, parent_path);

    var db = try openDatabase(&repo);
    defer db.deinit(io);
    // A parent missing where nothing cut the history is damage.
    try expect.failure(error.ObjectNotFound, db.makeDurable(io, &.{head}));
    try db.shallow.put(gpa, head, {});
    try db.makeDurable(io, &.{head});
}

test "an object past the whole-read limit is made durable unread" {
    var repo = try testgit.Repo.init(gpa, io, &.{});
    defer repo.deinit();
    const big: [4096]u8 = @splat('b');
    try commitFile(&repo, "big", &big);
    const git_dir = try repo.gitDir(io);
    defer git_dir.close(io);
    var db = try Odb.open(gpa, io, git_dir, .sha1, .{ .max_object_bytes = .fromRaw(1024) });
    defer db.deinit(io);
    try expect.failure(error.ObjectTooLarge, db.read(io, blobName(&big)));
    try db.makeDurable(io, &.{try revision(&repo, "HEAD")});
}

/// `bytes` written through an `ObjectStream`.
fn streamBlob(db: *Odb, bytes: []const u8, copy: bool) !Oid {
    var stream: odb_mod.ObjectStream = undefined;
    try db.writeStream(io, .blob, bytes.len, &stream);
    defer stream.deinit(io);
    stream.copy = copy;
    try stream.write(bytes);
    return stream.finish(io);
}

test "a streamed object git already stored is that object, compressed as git left it" {
    var repo = try testgit.Repo.init(gpa, io, &.{});
    defer repo.deinit();
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(gpa);
    for (0..20_000) |i| try text.print(gpa, "line {d}\n", .{i * 7919});
    // git's zlib at its best, which no other deflate writes the same.
    gpa.free(try repo.runInput(io, &.{ "-c", "core.looseCompression=9", "hash-object", "-w", "--stdin" }, text.items));
    const oid = blobName(text.items);
    const path = try loosePath(oid);
    defer gpa.free(path);
    const before = try repo.readFile(io, path);
    defer gpa.free(before);

    var db = try openDatabase(&repo);
    defer db.deinit(io);
    // Held already; and, asked for a loose copy whatever holds it, compared
    // with the one there.
    for ([_]bool{ false, true }) |copy| {
        try testing.expect((try streamBlob(&db, text.items, copy)).eql(oid));
        const after = try repo.readFile(io, path);
        defer gpa.free(after);
        try testing.expectEqualSlices(u8, before, after);
    }
    // One in a pack is not written loose beside it.
    const held = [_][]const u8{"in a pack\n"};
    gpa.free(try packBlobs(&repo, &held));
    try db.refresh(io);
    _ = try streamBlob(&db, held[0], false);
    const beside = try loosePath(blobName(held[0]));
    defer gpa.free(beside);
    try expect.failure(error.FileNotFound, repo.dir.access(io, beside, .{}));

    var it = db.objectsDirectory().iterate();
    while (try it.next(io)) |entry| try testing.expect(!std.mem.startsWith(u8, entry.name, "tmp_obj_"));
}

test "a streamed object whose file here is another's, or none, is refused" {
    var repo = try testgit.Repo.init(gpa, io, &.{});
    defer repo.deinit();
    gpa.free(try repo.runInput(io, &.{ "hash-object", "-w", "--stdin" }, "other"));
    const other_path = try loosePath(blobName("other"));
    defer gpa.free(other_path);
    const other = try repo.readFile(io, other_path);
    defer gpa.free(other);
    var db = try openDatabase(&repo);
    defer db.deinit(io);
    const path = try loosePath(blobName("bytes"));
    defer gpa.free(path);
    for ([_][]const u8{ other, "no object\n" }) |there| {
        try repo.writeFile(io, path, there);
        try expect.failure(error.LooseObjectDiffers, streamBlob(&db, "bytes", true));
    }
}

test "verifying a pack holds its budget and an object more, however small its objects are stored" {
    var repo = try testgit.Repo.init(gpa, io, &.{});
    defer repo.deinit();
    // Each inflates to a quarter of a mebibyte and is stored in a few
    // hundred bytes: all of them fit one read of the pack.
    const body = try gpa.alloc(u8, 256 << 10);
    defer gpa.free(body);
    @memset(body, 'z');
    var names: std.ArrayList(u8) = .empty;
    defer names.deinit(gpa);
    const count = 48;
    for (0..count) |i| {
        body[0] = @intCast(' ' + i);
        const name = try repo.runInput(io, &.{ "hash-object", "-w", "--stdin" }, body);
        defer gpa.free(name);
        try names.appendSlice(gpa, name);
    }
    gpa.free(try repo.runInput(io, &.{ "pack-objects", "-q", "--window=0", ".git/objects/pack/pack" }, names.items));
    try repo.exec(io, &.{"prune-packed"});

    var counting: shakedown.alloc.Counting = .init(gpa);
    const git_dir = try repo.gitDir(io);
    defer git_dir.close(io);
    var db = try Odb.open(counting.allocator(), io, git_dir, .sha1, .{});
    defer db.deinit(io);
    counting.resetPeak();
    const before = counting.live_bytes;
    var report = try db.verify(io);
    defer report.deinit();
    try expect.equal(@as(usize, 0), report.findings.len);
    try expect.equal(@as(u32, count), report.packed_objects);
    try expect.equal(@as(u64, count * (256 << 10)), report.bytes);
    // Besides the budget, a mebibyte under test: the tasks' readers.
    const readers = (std.Thread.getCpuCount() catch 1) * @sizeOf(pack_mod.Pack.EntryReader);
    try testing.expect(counting.peak_bytes - before < (3 << 20) + readers);
}

test "a fan-out directory emptied into a pack is not left to sync" {
    var repo = try testgit.Repo.init(gpa, io, &.{});
    defer repo.deinit();
    const git_dir = try repo.gitDir(io);
    defer git_dir.close(io);
    var db = try Odb.open(gpa, io, git_dir, .sha1, .{
        .fsync = .{ .components = .initOne(.loose_object), .method = .batch },
    });
    defer db.deinit(io);
    const oid = try db.write(io, .blob, "packed before it is synced\n");
    const line = try gpa.print("{f}\n", .{oid});
    defer gpa.free(line);
    gpa.free(try repo.runInput(io, &.{ "pack-objects", "-q", ".git/objects/pack/pack" }, line));
    try expect.equal(@as(u32, 1), try db.prunePacked(io, false));
    var fan_out_buf: [32]u8 = undefined;
    const fan_out = try std.mem.print(&fan_out_buf, ".git/objects/{s}", .{line[0..2]});
    try expect.failure(error.FileNotFound, repo.dir.access(io, fan_out, .{}));

    try db.syncBatch(io);
    // Later objects are synced as ever.
    _ = try db.write(io, .blob, "another\n");
    try db.syncBatch(io);
}

/// How many directory syncs the seam counts for `n`: Linux hands airlock a
/// handle it cannot sync and airlock syncs one it reopens, the refused call
/// counted too.
fn directorySyncs(seam: *airlock_testing.Seam, n: u32) u32 {
    return n + if (builtin.target.os.tag == .linux) seam.count(.getfl) else 0;
}

test "an object in place is synced with the rest, whichever call a cancel lands in as it is written" {
    for ([_]bool{ false, true }) |streamed| {
        var step: u32 = 1;
        while (try cancelsWrite(streamed, step)) step += 1;
        // The write has calls for a cancel to end it at.
        try testing.expect(step > 1);
    }
}

/// Whether a cancel at the write's call number `step` ends it. The object it left in place, or
/// wrote, is synced by `Odb.syncBatch` with its two directories.
fn cancelsWrite(streamed: bool, step: u32) !bool {
    const bytes = "in place\n";
    var repo = try testgit.Repo.init(gpa, io, &.{});
    defer repo.deinit();
    const git_dir = try repo.gitDir(io);
    defer git_dir.close(io);
    const faults = try shakedown.FaultIo.init(gpa, io, .{ .trace = .all, .track_paths = false });
    defer faults.deinit();
    const seam = try airlock_testing.Seam.over(gpa, faults, .{});
    defer seam.destroy();
    const seam_io = seam.io();
    var db = try Odb.open(gpa, seam_io, git_dir, .sha1, .{
        .fsync = .{ .components = .initOne(.loose_object), .method = .batch },
    });
    defer db.deinit(seam_io);
    errdefer std.debug.print("streamed {}, a cancel at call {d}\n", .{ streamed, step });

    const plan = [_]shakedown.IoPlan.Entry{.{ .at = .{ .nth = .{ .n = step } }, .fault = .cancel, .times = 1 }};
    try faults.setPlan(&plan);
    const canceled = if (writeInPlace(&db, seam_io, streamed, bytes)) |_| false else |err| switch (err) {
        error.Canceled => true,
        else => |e| return e,
    };
    const landed = faults.fired().len != 0;
    try faults.setPlan(&.{});
    if (!canceled) try testing.expect(try db.exists(io, blobName(bytes)));
    if (try db.exists(io, blobName(bytes))) {
        seam.reset();
        try db.syncBatch(seam_io);
        try expect.equal(directorySyncs(seam, 2), seam.count(.sync_dir));
    }
    return canceled or landed;
}

fn writeInPlace(db: *Odb, on: std.Io, streamed: bool, bytes: []const u8) !void {
    if (!streamed) {
        _ = try db.write(on, .blob, bytes);
        return;
    }
    var stream: odb_mod.ObjectStream = undefined;
    try db.writeStream(on, .blob, bytes.len, &stream);
    defer stream.deinit(on);
    try stream.write(bytes);
    _ = try stream.finish(on);
}

test "an object found where another writer put it is synced as one written, and so is a directory it made" {
    const bytes = "found\n";
    // Another object of the same fan-out directory.
    var beside_buf: [16]u8 = undefined;
    var n: u32 = 0;
    const beside = while (true) : (n += 1) {
        const text = try std.mem.print(&beside_buf, "{d}\n", .{n});
        if (blobName(text).raw()[0] == blobName(bytes).raw()[0]) break text;
    };
    for ([_]struct { fsync: fs.Fsync, syncs: u32 }{
        .{ .fsync = .{ .components = fs.Fsync.default.components }, .syncs = 0 },
        .{ .fsync = .{ .components = .initOne(.loose_object) }, .syncs = 2 },
        .{ .fsync = .{ .components = .initOne(.loose_object), .method = .batch }, .syncs = 2 },
    }) |case| {
        for (std.enums.values(enum { write, loosen, beside })) |how| {
            var repo = try testgit.Repo.init(gpa, io, &.{});
            defer repo.deinit();
            const git_dir = try repo.gitDir(io);
            defer git_dir.close(io);
            var other = try openDatabase(&repo);
            defer other.deinit(io);
            const oid = try other.write(io, .blob, bytes);

            const seam = try airlock_testing.Seam.create(gpa, io, .{});
            defer seam.destroy();
            const seam_io = seam.io();
            var db = try Odb.open(gpa, seam_io, git_dir, .sha1, .{ .fsync = case.fsync });
            defer db.deinit(seam_io);
            switch (how) {
                .write => {
                    try testing.expect(oid.eql(try db.write(seam_io, .blob, bytes)));
                    try expect.equal(@as(u64, 1), db.stats.loose_present);
                },
                .loosen => try testing.expect(!try db.loosen(seam_io, oid, null)),
                .beside => _ = try db.write(seam_io, .blob, beside),
            }
            seam.reset();
            try db.syncBatch(seam_io);
            const want = if (case.syncs == 0) 0 else directorySyncs(seam, case.syncs);
            try expect.equal(want, seam.count(.sync_dir));
        }
    }
}

test "the commit-graph is read once, and again when another is written" {
    var repo = try testgit.Repo.init(gpa, io, &.{});
    defer repo.deinit();
    try repo.exec(io, &.{ "commit", "-q", "--allow-empty", "-m", "one" });
    try repo.exec(io, &.{ "commit-graph", "write", "--reachable" });
    var db = try openDatabase(&repo);
    defer db.deinit(io);
    const faults = try shakedown.FaultIo.init(gpa, io, .{ .track_paths = false });
    defer faults.deinit();
    const read_io = faults.io();
    var first = (try db.commitGraph(read_io)).?;
    defer first.deinit();
    try expect.equal(@as(u32, 1), first.count);

    // The file is not opened again while it is the one that was read.
    const plan = [_]shakedown.IoPlan.Entry{.{ .at = .{ .nth = .{ .call = .dirOpenFile, .n = 1, .path = .{ .suffix = "commit-graph" } } }, .fault = .{ .fail = error.AccessDenied }, .times = 0 }};
    try faults.setPlan(&plan);
    for (0..3) |_| {
        var again = (try db.commitGraph(read_io)).?;
        defer again.deinit();
        try expect.equal(@as(u32, 1), again.count);
    }

    // Another one that cannot be read is no graph, and is not tried again
    // while it is the same file, readable since or not.
    try repo.exec(io, &.{ "commit", "-q", "--allow-empty", "-m", "two" });
    try repo.exec(io, &.{ "commit-graph", "write", "--reachable" });
    try testing.expect(try db.commitGraph(read_io) == null);
    const opened = faults.count(.dirOpenFile);
    for (0..3) |_| {
        try testing.expect(try db.commitGraph(read_io) == null);
        try expect.equal(@as(anyerror, error.AccessDenied), @as(anyerror, (try db.commitGraphStatus(read_io)).unreadable.err));
    }
    try faults.setPlan(&.{});
    try testing.expect(try db.commitGraph(read_io) == null);
    try expect.equal(opened, faults.count(.dirOpenFile));

    // Another one is read, and the one lent before it stays as it was.
    try repo.exec(io, &.{ "commit", "-q", "--allow-empty", "-m", "three" });
    try repo.exec(io, &.{ "commit-graph", "write", "--reachable" });
    var second = (try db.commitGraph(read_io)).?;
    defer second.deinit();
    try expect.equal(@as(u32, 3), second.count);
    try testing.expect(try first.find(try first.nameAt(0)) != null);
    // One removed is no graph.
    try repo.dir.deleteFile(io, ".git/objects/info/commit-graph");
    try testing.expect(try db.commitGraph(read_io) == null);
    try testing.expect(try db.commitGraphStatus(read_io) == .absent);
}

test "a commit-graph that cannot be looked at is not read again until it can" {
    // A mode that refuses a directory is POSIX's, and refuses no one as root.
    if (builtin.target.os.tag == .windows or std.c.getuid() == 0) return error.SkipZigTest;
    var repo = try testgit.Repo.init(gpa, io, &.{});
    defer repo.deinit();
    try repo.exec(io, &.{ "commit", "-q", "--allow-empty", "-m", "one" });
    try repo.exec(io, &.{ "commit-graph", "write", "--reachable" });
    var db = try openDatabase(&repo);
    defer db.deinit(io);
    const faults = try shakedown.FaultIo.init(gpa, io, .{ .track_paths = false });
    defer faults.deinit();
    const read_io = faults.io();
    const searchable: Io.File.Permissions = @fromBackingInt(@intCast(@as(std.posix.mode_t, 0o755)));
    try repo.dir.setFilePermissions(io, ".git/objects/info", @fromBackingInt(@intCast(@as(std.posix.mode_t, 0))), .{});
    defer repo.dir.setFilePermissions(io, ".git/objects/info", searchable, .{}) catch {};
    try testing.expect(try db.commitGraph(read_io) == null);
    const opened = faults.count(.dirOpenFile);
    for (0..3) |_| try testing.expect(try db.commitGraphStatus(read_io) == .unreadable);
    try expect.equal(opened, faults.count(.dirOpenFile));
    try repo.dir.setFilePermissions(io, ".git/objects/info", searchable, .{});
    var graph = (try db.commitGraph(read_io)).?;
    defer graph.deinit();
    try testing.expect(try db.commitGraphStatus(read_io) == .used);
}

test "the pack directory a pack of the loose objects makes is durable before they go" {
    // How many directories were synced, the pack directory there and not.
    var synced: [2]u32 = undefined;
    for (&synced, [_]bool{ true, false }) |*count, there| {
        var repo = try testgit.Repo.init(gpa, io, &.{});
        defer repo.deinit();
        const git_dir = try repo.gitDir(io);
        defer git_dir.close(io);
        const seam = try airlock_testing.Seam.create(gpa, io, .{});
        defer seam.destroy();
        const text = "loose until now\n";
        if (!there) try git_dir.deleteTree(io, "objects/pack");
        {
            var db = try Odb.open(gpa, seam.io(), git_dir, .sha1, .{});
            defer db.deinit(seam.io());
            _ = try db.write(io, .blob, text);
            seam.reset();
            const report = try db.packLoose(seam.io(), .{});
            try expect.equal(@as(u32, 1), report.loose_removed);
            count.* = seam.count(.sync_dir);
        }
        try expectBlobs(&repo, &.{text});
    }
    try testing.expect(synced[1] > synced[0]);
}

test "a pack goes only after the loose objects that replace it are durable" {
    var repo = try testgit.Repo.init(gpa, io, &.{});
    defer repo.deinit();
    const contents = [_][]const u8{ "first\n", "second\n", "third\n" };
    const base = try packBlobs(&repo, &contents);
    defer gpa.free(base);
    var fan_outs: std.bit_set.Static(256) = .empty;
    for (contents) |bytes| fan_outs.set(blobName(bytes).raw()[0]);

    // The first file of the pack to go, its index, is refused, so that what was synced
    // is what was synced before it.
    const plan = [_]shakedown.IoPlan.Entry{.{ .at = .{ .nth = .{ .call = .dirDeleteFile, .n = 1, .path = .{ .suffix = ".idx" } } }, .fault = .{ .fail = error.AccessDenied }, .times = 0 }};
    const faults = try shakedown.FaultIo.init(gpa, io, .{ .trace = .all, .track_paths = false, .plan = &plan });
    defer faults.deinit();
    const seam = try airlock_testing.Seam.over(gpa, faults, .{});
    defer seam.destroy();
    const refused = seam.io();
    const git_dir = try repo.gitDir(io);
    defer git_dir.close(io);
    var db = try Odb.open(gpa, refused, git_dir, .sha1, .{
        .fsync = .{ .components = .initOne(.loose_object), .method = .batch },
    });
    defer db.deinit(refused);
    try expect.failure(error.AccessDenied, db.unpackPack(refused, try packName(base), .{}));
    try testing.expect(seam.count(.sync_dir) >= fan_outs.count() + 1);
    try expectBlobs(&repo, &contents);
}

/// `trees` loose trees of 82,000 bytes each, and the blob they name.
fn writeWideTrees(db: *Odb, trees: usize) !void {
    const blob = try db.write(io, .blob, "one blob\n");
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(gpa);
    for (0..trees) |t| {
        text.clearRetainingCapacity();
        for (0..2000) |i| {
            try text.print(gpa, "100644 {d:0>6}-{d:0>6}\x00", .{ t, i });
            try text.appendSlice(gpa, blob.raw());
        }
        _ = try db.write(io, .tree, text.items);
    }
}

test "collecting a packed repository's trees holds one of them at a time" {
    var repo = try testgit.Repo.init(gpa, io, &.{});
    defer repo.deinit();
    const trees = 48;
    {
        var db = try openDatabase(&repo);
        defer db.deinit(io);
        try writeWideTrees(&db, trees);
        // Whole, so that no delta base is kept while they are read.
        _ = try db.repack(io, .{ .pack = .{ .delta = .none } });
    }
    var no_resize = shakedown.alloc.NoResize.init(gpa);
    var counting: shakedown.alloc.Counting = .init(no_resize.allocator());
    const git_dir = try repo.gitDir(io);
    defer git_dir.close(io);
    var db = try Odb.open(counting.allocator(), io, git_dir, .sha1, .{});
    defer db.deinit(io);
    counting.resetPeak();
    const before = counting.live_bytes;
    var collected = try db.collectAll(io, .{});
    defer collected.deinit();
    try expect.equal(@as(usize, trees + 1), collected.entries.len);
    // Each takes 82,000 bytes. The blocks the pack is read through are
    // counted too, and stay well under half of what all the trees take.
    try testing.expect(counting.peak_bytes - before < trees / 2 * 82_000);

    // A repack goes through them alike.
    counting.resetPeak();
    const held = counting.live_bytes;
    _ = try db.repack(io, .{ .pack = .{ .delta = .none, .threads = 1 } });
    try testing.expect(counting.peak_bytes - held < trees / 2 * 82_000);
}

test "collecting loose trees on one task holds one of them at a time" {
    var repo = try testgit.Repo.init(gpa, io, &.{});
    defer repo.deinit();
    const trees = 48;
    {
        var db = try openDatabase(&repo);
        defer db.deinit(io);
        try writeWideTrees(&db, trees);
    }
    var no_resize = shakedown.alloc.NoResize.init(gpa);
    var counting: shakedown.alloc.Counting = .init(no_resize.allocator());
    const git_dir = try repo.gitDir(io);
    defer git_dir.close(io);
    var db = try Odb.open(counting.allocator(), io, git_dir, .sha1, .{});
    defer db.deinit(io);
    counting.resetPeak();
    const before = counting.live_bytes;
    var collected = try db.collectLoose(io, .{ .threads = 1 });
    defer collected.deinit();
    try expect.equal(@as(usize, trees + 1), collected.entries.len);
    try testing.expect(counting.peak_bytes - before < trees / 2 * 82_000);
}

test "a pack of packed objects is written without looking for one of them loose" {
    var repo = try testgit.Repo.init(gpa, io, &.{});
    defer repo.deinit();
    var oids: [96]Oid = undefined;
    {
        var db = try openDatabase(&repo);
        defer db.deinit(io);
        for (&oids, 0..) |*oid, i| {
            var body: [32]u8 = undefined;
            oid.* = try db.write(io, .blob, try std.mem.print(&body, "object {d}\n", .{i}));
        }
        _ = try db.packLoose(io, .{});
    }
    const faults = try shakedown.FaultIo.init(gpa, io, .{ .track_paths = false });
    defer faults.deinit();
    const counted = faults.io();
    const git_dir = try repo.gitDir(io);
    defer git_dir.close(io);
    var db = try Odb.open(gpa, counted, git_dir, .sha1, .{});
    defer db.deinit(counted);
    var entries: [oids.len]odb_mod.PackEntry = undefined;
    for (&entries, oids) |*entry, oid| entry.* = .{ .oid = oid };
    for ([_]u16{ 1, 4 }) |threads| {
        faults.reset();
        var sink: Io.Writer.Discarding = .init(&.{});
        const report = try db.writePackTo(counted, &sink.writer, &entries, .{ .threads = threads });
        try expect.equal(@as(u32, oids.len), report.objects);
        try expect.equal(@as(u64, 0), faults.count(.dirOpenFile));
    }
    faults.reset();
    try expect.equal(@as(u64, "object 0\n".len), (try db.readHeader(counted, oids[0])).size);
    try expect.equal(@as(u64, 0), faults.count(.dirOpenFile));
}

test "a multi-pack index is read again only when it is another one" {
    var repo = try testgit.Repo.init(gpa, io, &.{});
    defer repo.deinit();
    try commitFile(&repo, "a", "first pack\n");
    try repo.exec(io, &.{ "repack", "-d", "-q" });
    try repo.exec(io, &.{ "multi-pack-index", "write" });
    const faults = try shakedown.FaultIo.init(gpa, io, .{ .track_paths = false });
    defer faults.deinit();
    const watched = faults.io();
    const git_dir = try repo.gitDir(io);
    defer git_dir.close(io);
    var db = try Odb.open(gpa, watched, git_dir, .sha1, .{});
    defer db.deinit(watched);
    try expect.equal(@as(usize, 1), db.multiPackIndexCount());

    // Every read of an absent object scans the packs again; the index, the
    // same file, is not opened.
    const unread = [_]shakedown.IoPlan.Entry{.{ .at = .{ .nth = .{ .call = .dirOpenFile, .n = 1, .path = .{ .exact = "multi-pack-index" } } }, .fault = .{ .fail = error.AccessDenied }, .times = 0 }};
    try faults.setPlan(&unread);
    for (0..10) |_| try expect.failure(error.ObjectNotFound, db.read(watched, blobName("absent\n")));
    try expect.equal(@as(usize, 1), db.multiPackIndexCount());
    try faults.setPlan(&.{});

    // A pack come since is found by the index that names it.
    try commitFile(&repo, "b", "second pack\n");
    try repo.exec(io, &.{ "repack", "-d", "-q" });
    try repo.exec(io, &.{ "multi-pack-index", "write" });
    try db.refresh(watched);
    for ([_][]const u8{ "first pack\n", "second pack\n" }) |text| {
        const hits = db.stats.midx_hits;
        const found = try db.read(watched, blobName(text));
        defer gpa.free(found.bytes);
        try testing.expectEqualStrings(text, found.bytes);
        try testing.expect(db.stats.midx_hits > hits);
    }

    // One that cannot be read is none, and is not tried again while it is
    // the same file; the packs answer.
    try commitFile(&repo, "c", "third pack\n");
    try repo.exec(io, &.{ "repack", "-d", "-q" });
    try repo.exec(io, &.{ "multi-pack-index", "write" });
    try faults.setPlan(&unread);
    try db.refresh(watched);
    try expect.equal(@as(usize, 0), db.multiPackIndexCount());
    try faults.setPlan(&.{});
    try db.refresh(watched);
    try expect.equal(@as(usize, 0), db.multiPackIndexCount());
    const third = try db.read(watched, blobName("third pack\n"));
    defer gpa.free(third.bytes);
    try testing.expectEqualStrings("third pack\n", third.bytes);
    try commitFile(&repo, "d", "fourth pack\n");
    try repo.exec(io, &.{ "repack", "-d", "-q" });
    try repo.exec(io, &.{ "multi-pack-index", "write" });
    try db.refresh(watched);
    try expect.equal(@as(usize, 1), db.multiPackIndexCount());

    // And one removed is gone here too.
    try repo.dir.deleteFile(io, ".git/objects/pack/multi-pack-index");
    try db.refresh(watched);
    try expect.equal(@as(usize, 0), db.multiPackIndexCount());
}

test "a bitmap is no one's where its pack's index is gone, and one beside a pack held is found past it" {
    var repo = try testgit.Repo.init(gpa, io, &.{});
    defer repo.deinit();
    for ([_][]const u8{ "a", "b", "c" }) |path| try commitFile(&repo, path, path);
    try repo.exec(io, &.{ "repack", "-a", "-d", "-b", "-q" });
    const base = base: {
        var db = try openDatabase(&repo);
        defer db.deinit(io);
        const packs = try db.listPacks(gpa, io, .own);
        defer gpa.free(packs);
        break :base try gpa.print(".git/objects/pack/{s}", .{packs[0].name});
    };
    defer gpa.free(base);
    const path = try gpa.print("{s}.bitmap", .{base});
    defer gpa.free(path);
    const bytes = try repo.readFile(io, path);
    defer gpa.free(bytes);
    // Listed before the pack's own, or after it.
    const strays = [_][]const u8{
        ".git/objects/pack/pack-" ++ @as([40]u8, @splat('0')) ++ ".bitmap",
        ".git/objects/pack/pack-" ++ @as([40]u8, @splat('f')) ++ ".bitmap",
    };
    for (strays) |stray| try repo.writeFile(io, stray, bytes);
    {
        var db = try openDatabase(&repo);
        defer db.deinit(io);
        try testing.expect(try db.reachabilityBitmap(io) != null);
    }
    try repo.dir.deleteFile(io, path);
    var db = try openDatabase(&repo);
    defer db.deinit(io);
    try testing.expect(try db.reachabilityBitmap(io) == null);
}

test "a bitmap is opened beside the indexes the database holds, which are read once" {
    var repo = try testgit.Repo.init(gpa, io, &.{});
    defer repo.deinit();
    for ([_][]const u8{ "a", "b", "c" }) |path| try commitFile(&repo, path, path);
    try repo.exec(io, &.{ "repack", "-a", "-d", "-b", "-q" });
    const git_dir = try repo.gitDir(io);
    defer git_dir.close(io);
    for ([_]bool{ false, true }) |many| {
        if (many) try repo.exec(io, &.{ "multi-pack-index", "write", "--bitmap" });
        const faults = try shakedown.FaultIo.init(gpa, io, .{ .track_paths = false });
        defer faults.deinit();
        const watched = faults.io();
        var db = try Odb.open(gpa, watched, git_dir, .sha1, .{});
        defer db.deinit(watched);
        try expect.equal(@as(usize, @intFromBool(many)), db.multiPackIndexCount());
        const unread = [_]shakedown.IoPlan.Entry{
            .{ .at = .{ .nth = .{ .call = .dirOpenFile, .n = 1, .path = .{ .exact = "multi-pack-index" } } }, .fault = .{ .fail = error.AccessDenied }, .times = 0 },
            .{ .at = .{ .nth = .{ .call = .dirOpenFile, .n = 1, .path = .{ .suffix = ".idx" } } }, .fault = .{ .fail = error.AccessDenied }, .times = 0 },
        };
        try faults.setPlan(&unread);
        const store = (try db.reachabilityBitmap(watched)) orelse return error.TestUnexpectedResult;
        try expect.equal(@as(usize, 9), store.names.len);
        const reached = (try store.reach(gpa, try revision(&repo, "HEAD"))) orelse return error.TestUnexpectedResult;
        gpa.free(reached);
    }
}

test "a bitmap that cannot be read is none, and one refused for a cancel is not" {
    var repo = try testgit.Repo.init(gpa, io, &.{});
    defer repo.deinit();
    for ([_][]const u8{ "a", "b", "c" }) |path| try commitFile(&repo, path, path);
    try repo.exec(io, &.{ "repack", "-a", "-d", "-b", "-q" });
    const git_dir = try repo.gitDir(io);
    defer git_dir.close(io);
    for ([_]bool{ false, true }) |many| {
        if (many) try repo.exec(io, &.{ "multi-pack-index", "write", "--bitmap" });
        const faults = try shakedown.FaultIo.init(gpa, io, .{ .track_paths = false });
        defer faults.deinit();
        const watched = faults.io();
        var db = try Odb.open(gpa, watched, git_dir, .sha1, .{});
        defer db.deinit(watched);
        for ([_]Io.File.OpenError{ error.Canceled, error.AccessDenied }) |err| {
            const plan = [_]shakedown.IoPlan.Entry{.{ .at = .{ .nth = .{ .call = .dirOpenFile, .n = 1, .path = .{ .suffix = ".bitmap" } } }, .fault = .{ .fail = err }, .times = 0 }};
            try faults.setPlan(&plan);
            if (err == error.Canceled) {
                try expect.failure(error.Canceled, db.reachabilityBitmap(watched));
            } else try testing.expect(try db.reachabilityBitmap(watched) == null);
        }
    }
}

test "what a history reaches is collected whole, or what is missing named" {
    var repo = try testgit.Repo.init(gpa, io, &.{});
    defer repo.deinit();
    try commitFile(&repo, "a", "cut\n");
    try commitFile(&repo, "dir/b", "kept\n");
    const head = try revision(&repo, "HEAD");
    const tree = try revision(&repo, "HEAD^{tree}");
    const parent = try revision(&repo, "HEAD~1");
    var db = try openDatabase(&repo);
    defer db.deinit(io);
    {
        // Two commits, their two trees, `dir`, and two blobs.
        var all = try db.collectReachable(io, &.{head}, .{});
        defer all.deinit();
        try expect.equal(@as(usize, 7), all.entries.len);
        // A tree named as a tip brings what is under it: `a`, `dir`, `dir/b`.
        var below = try db.collectReachable(io, &.{tree}, .{});
        defer below.deinit();
        try expect.equal(@as(usize, 4), below.entries.len);
    }
    try expect.failure(error.ObjectNotFound, db.collectReachable(io, &.{blobName("no such tip\n")}, .{}));

    const parent_path = try loosePath(parent);
    defer gpa.free(parent_path);
    try repo.dir.deleteFile(io, parent_path);
    try expect.failure(error.ObjectNotFound, db.collectReachable(io, &.{head}, .{}));
    // Left out, it is not the caller's to have.
    var without = try db.collectReachable(io, &.{head}, .{ .exclude = &.{parent} });
    without.deinit();
    try db.shallow.put(gpa, head, {});
    var cut = try db.collectReachable(io, &.{head}, .{});
    defer cut.deinit();
    try expect.equal(@as(usize, 5), cut.entries.len);

    const tree_path = try loosePath(tree);
    defer gpa.free(tree_path);
    try repo.dir.deleteFile(io, tree_path);
    try expect.failure(error.ObjectNotFound, db.collectReachable(io, &.{head}, .{}));
}

test "collecting a history takes memory for its objects, not for each tree's every entry" {
    const Collect = struct {
        /// The bytes the result of a history of `commits` holds, each
        /// changing one file of a directory of `files`.
        fn held(files: usize, commits: usize) !usize {
            var repo = try testgit.Repo.init(gpa, io, &.{});
            defer repo.deinit();
            var script: std.ArrayList(u8) = .empty;
            defer script.deinit(gpa);
            for (0..commits) |c| {
                try script.print(gpa, "commit refs/heads/main\ncommitter F <f@example.com> {d} +0000\ndata 2\nc\n", .{1_700_000_000 + c});
                for (0..if (c == 0) files else 1) |f| try script.print(gpa, "M 100644 inline a-directory-of-some-length/file-{d:0>8}\ndata 9\n{d:0>8}\n\n", .{ f, c * files + f });
            }
            gpa.free(try repo.runInput(io, &.{ "fast-import", "--quiet" }, script.items));
            var db = try openDatabase(&repo);
            defer db.deinit(io);
            var collected = try db.collectReachable(io, &.{try revision(&repo, "refs/heads/main")}, .{});
            defer collected.deinit();
            // Each commit has itself, two trees and a blob, the first a blob
            // for each file.
            try expect.equal(files + 4 * commits - 1, collected.entries.len);
            return collected.arena.queryCapacity();
        }
    };
    const short = try Collect.held(500, 2);
    const long = try Collect.held(500, 102);
    // Four hundred objects more: their entries, and room for the arena to
    // grow in.
    try testing.expect(long < short + 400 * 4 * (@sizeOf(odb_mod.PackEntry) + 64));
}

test "a pack that comes out over the limit is replaced under any prefix, and one there before is left" {
    var repo = try testgit.Repo.init(gpa, io, &.{});
    defer repo.deinit();
    var db = try openDatabase(&repo);
    defer db.deinit(io);
    var entries: [4]odb_mod.PackEntry = undefined;
    var prng: std.Random.DefaultPrng = .init(0x12e14);
    for (&entries) |*entry| {
        // Bytes no deflate shrinks, so each entry is as long in any pack.
        var body: [1000]u8 = undefined;
        prng.random().bytes(&body);
        entry.* = .{ .oid = try db.write(io, .blob, &body) };
    }
    const options: odb_mod.PackOptions = .{ .delta = .none, .prefix = "x" };
    _ = try db.packLoose(io, .{ .pack = .{ .delta = .none } });
    // What the entries take, and so too little for the header and the
    // trailer of a pack of all four.
    var limit: u64 = 0;
    for (entries) |entry| limit += (try db.placement(io, entry.oid)).disk_size;

    for ([_]usize{ 2, 3 }, [_][]const u8{ "new", "there" }) |packs, sub_path| {
        try repo.dir.createDirPath(io, sub_path);
        const dir = try repo.dir.openDir(io, sub_path, .{ .iterate = true });
        defer dir.close(io);
        const before = if (packs == 3) try db.writePack(io, dir, &entries, options) else null;
        const reports = try db.writePacks(io, dir, &entries, .{ .pack = options, .max_bytes = limit });
        defer gpa.free(reports);
        try expect.equal(@as(usize, 2), reports.len);
        for (reports) |report| try testing.expect(report.pack_bytes <= limit);
        var found: usize = 0;
        var it = dir.iterate();
        while (try it.next(io)) |entry| found += @intFromBool(std.mem.startsWith(u8, entry.name, "x-") and std.mem.endsWith(u8, entry.name, ".pack"));
        try expect.equal(packs, found);
        if (before) |report| for ([_][]const u8{ "pack", "idx" }) |extension| {
            const name = try gpa.print("x-{f}.{s}", .{ report.name, extension });
            defer gpa.free(name);
            try dir.access(io, name, .{});
        };
    }
}

/// The files taken away by name, those of a pack named `x-` counted: files
/// that were there, since a pack asks after the `.mtimes` of a cruft pack of
/// its name and finds none.
const Removals = shakedown.Layer(struct { packs: usize = 0 }, .{ .dirDeleteFile = countRemoval });

fn countRemoval(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8) Io.Dir.DeleteFileError!void {
    const l = Removals.of(userdata);
    try l.base.vtable.dirDeleteFile(l.base.userdata, dir, path);
    l.state.packs += @intFromBool(std.mem.startsWith(u8, path, "x-"));
}

test "a pack that comes out over the limit takes no file of its name away, which another process may have put there" {
    var repo = try testgit.Repo.init(gpa, io, &.{});
    defer repo.deinit();
    var removals: Removals = .init(io, .{});
    const watched = removals.io();
    var db = try openDatabase(&repo);
    defer db.deinit(io);
    var entries: [4]odb_mod.PackEntry = undefined;
    var prng: std.Random.DefaultPrng = .init(0x12e15);
    for (&entries) |*entry| {
        var body: [1000]u8 = undefined;
        prng.random().bytes(&body);
        entry.* = .{ .oid = try db.write(io, .blob, &body) };
    }
    _ = try db.packLoose(io, .{ .pack = .{ .delta = .none } });
    var limit: u64 = 0;
    for (entries) |entry| limit += (try db.placement(io, entry.oid)).disk_size;
    try repo.dir.createDirPath(io, "packs");
    const dir = try repo.dir.openDir(io, "packs", .{ .iterate = true });
    defer dir.close(io);
    const reports = try db.writePacks(watched, dir, &entries, .{ .pack = .{ .delta = .none, .prefix = "x", .threads = 1 }, .max_bytes = limit });
    defer gpa.free(reports);
    try expect.equal(@as(usize, 2), reports.len);
    try expect.equal(@as(usize, 0), removals.state.packs);
}

test "a short name in capitals finds a loose object where names have a case" {
    var repo = try testgit.Repo.init(gpa, io, &.{});
    defer repo.deinit();
    // What a case-sensitive file system answers, on any.
    const plan = [_]shakedown.IoPlan.Entry{.{ .at = .{ .nth = .{ .call = .dirOpenDir, .n = 1, .path = .{ .exact = "CE" } } }, .fault = .{ .fail = error.FileNotFound }, .times = 0 }};
    const faults = try shakedown.FaultIo.init(gpa, io, .{ .track_paths = false, .plan = &plan });
    defer faults.deinit();
    const git_dir = try repo.gitDir(io);
    defer git_dir.close(io);
    var db = try Odb.open(gpa, faults.io(), git_dir, .sha1, .{});
    defer db.deinit(faults.io());
    // ce013625030ba8dba906f756967f9e9ca394464a
    const oid = try db.write(faults.io(), .blob, "hello\n");
    for ([_][]const u8{ "CE01", "Ce013625", "ce01" }) |prefix| try testing.expect((try db.findPrefix(faults.io(), prefix)).eql(oid));
}

test "a short name finds an object packed since the database last looked" {
    var repo = try testgit.Repo.init(gpa, io, &.{});
    defer repo.deinit();
    try commitFile(&repo, "a", "hello\n");
    var db = try openDatabase(&repo);
    defer db.deinit(io);
    try testing.expect((try db.findPrefix(io, "ce0136")).eql(blobName("hello\n")));
    try repo.exec(io, &.{ "gc", "-q" });
    try testing.expect((try db.findPrefix(io, "ce0136")).eql(blobName("hello\n")));
    try expect.failure(error.ObjectNotFound, db.findPrefix(io, "ffffffff"));
    try expect.failure(error.ObjectNotFound, db.findPrefix(io, "no digits"));
}

test "the objects of a pack that holds one twice are read as git reads them, and packed again once each" {
    var repo = try testgit.Repo.init(gpa, io, &.{});
    defer repo.deinit();
    const contents = [_][]const u8{"in one pack twice\n"};
    const base = try packBlobs(&repo, &contents);
    defer gpa.free(base);
    const path = try gpa.print(".git/objects/pack/{s}.pack", .{base});
    defer gpa.free(path);
    const once = try repo.readFile(io, path);
    defer gpa.free(once);
    // The entry again, the count and the trailer to match.
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(gpa);
    try bytes.appendSlice(gpa, once[0 .. once.len - 20]);
    try bytes.appendSlice(gpa, once[12 .. once.len - 20]);
    std.mem.writeInt(u32, bytes.items[8..12], 2, .big);
    var hasher: hash.Hasher = .init(.sha1);
    hasher.update(bytes.items);
    try bytes.appendSlice(gpa, hasher.final().raw());
    try repo.dir.deleteTree(io, ".git/objects/pack");
    try repo.dir.createDirPath(io, ".git/objects/pack");
    try repo.writeFile(io, ".git/objects/pack/pack-twice.pack", bytes.items);
    try repo.exec(io, &.{ "index-pack", ".git/objects/pack/pack-twice.pack" });
    try expectBlobs(&repo, &contents);

    var db = try openDatabase(&repo);
    defer db.deinit(io);
    const oid = blobName(contents[0]);
    const read = try db.read(io, oid);
    defer gpa.free(read.bytes);
    try testing.expectEqualStrings(contents[0], read.bytes);
    var hex: [hash.max_hex_len]u8 = undefined;
    try testing.expect((try db.findPrefix(io, oid.hex(&hex)[0..7])).eql(oid));
    var verified = try db.verify(io);
    defer verified.deinit();
    try expect.equal(@as(usize, 0), verified.findings.len);
    try expect.equal(@as(u32, 2), verified.packed_objects);
    const report = try db.repack(io, .{ .remove_packs = true });
    try expect.equal(@as(u32, 1), report.written.?.objects);
    try expectBlobs(&repo, &contents);
}

test "a pack with a version 1 index verifies on one task, which has no checksum of an entry to compare" {
    var repo = try testgit.Repo.init(gpa, io, &.{});
    defer repo.deinit();
    try commitFile(&repo, "a", "a blob past the length checked as it is read\n");
    try repo.exec(io, &.{ "-c", "pack.indexVersion=1", "repack", "-a", "-d", "-q" });
    var pack_dir = try repo.dir.openDir(io, ".git/objects/pack", .{ .iterate = true });
    defer pack_dir.close(io);
    var db = try openDatabase(&repo);
    defer db.deinit(io);
    const packs = try db.listPacks(gpa, io, .own);
    defer gpa.free(packs);
    var p = try pack_mod.Pack.open(gpa, io, pack_dir, .{ .base = packs[0].name, .kind = .sha1 }, .{});
    defer p.deinit(io);
    try expect.equal(@as(u32, 1), p.index.version);
    for ([_]u64{ std.math.maxInt(u64), 16 }) |past| {
        try expect.equal(@as(u32, 3), (try p.verify(io, .{ .stream_past = past })).objects);
    }
}

test "a packed object whose bytes carry the signature of a collision is refused, whatever the index names" {
    var repo = try testgit.Repo.init(gpa, io, &.{});
    defer repo.deinit();
    const base = try packBlobs(&repo, &.{"an object\n"});
    defer gpa.free(base);
    var pack_dir = try repo.dir.openDir(io, ".git/objects/pack", .{ .iterate = true });
    defer pack_dir.close(io);
    var p = try pack_mod.Pack.open(gpa, io, pack_dir, .{ .base = base, .kind = .sha1 }, .{});
    defer p.deinit(io);
    const checked: hash.Hasher.Options = .{ .detect_collisions = true };
    try expect.equal(@as(u32, 1), (try p.verifyNaming(io, .{}, checked)).objects);
    try expect.equal(@as(u32, 1), (try p.verifyNaming(io, .{ .stream_past = 4 }, checked)).objects);

    // No object of git's is half of a published collision, the header moving
    // the message: the check's answer is given here as a name that met one.
    const oid = try p.index.nameAt(0);
    try p.checkName(0, .{ .oid = oid, .collision_attack = false });
    try expect.failure(error.CollisionAttack, p.checkName(0, .{ .oid = oid, .collision_attack = true }));
    try expect.failure(error.ObjectNameMismatch, p.checkName(0, .{ .oid = blobName("another\n"), .collision_attack = false }));
}

test "a streamed object is compressed as core.looseCompression says" {
    const text: [40_000]u8 = @splat('a');
    var stored: [2]u64 = undefined;
    for ([_]pack_mod.Compression{ .none, .best }, &stored) |level, *size| {
        var repo = try testgit.Repo.init(gpa, io, &.{});
        defer repo.deinit();
        const git_dir = try repo.gitDir(io);
        defer git_dir.close(io);
        var db = try Odb.open(gpa, io, git_dir, .sha1, .{ .packing = .{ .loose_compression = level } });
        defer db.deinit(io);
        const oid = try streamBlob(&db, &text, false);
        const path = try loosePath(oid);
        defer gpa.free(path);
        size.* = (try repo.dir.statFile(io, path, .{})).size;
        var hex: [hash.max_hex_len]u8 = undefined;
        const kind = try repo.line(io, &.{ "cat-file", "-t", oid.hex(&hex) });
        defer gpa.free(kind);
        try testing.expectEqualStrings("blob", kind);
    }
    // zlib's level 0 stores.
    try testing.expect(stored[0] > text.len);
    try testing.expect(stored[1] < text.len / 10);
}

test "the alternates are changed under git's lock, and left as they were while another holds it" {
    var repo = try testgit.Repo.init(gpa, io, &.{});
    defer repo.deinit();
    var other = try testgit.Repo.init(gpa, io, &.{});
    defer other.deinit();
    const objects = try other.dir.realPathFileAlloc(io, ".git/objects", gpa);
    defer gpa.free(objects);
    var db = try openDatabase(&repo);
    defer db.deinit(io);
    try db.addAlternate(io, objects);
    const file = ".git/objects/info/alternates";
    const before = try repo.readFile(io, file);
    defer gpa.free(before);

    try repo.writeFile(io, file ++ ".lock", "");
    try expect.failure(error.LockHeld, db.addAlternate(io, "/another/objects"));
    try expect.failure(error.LockHeld, db.removeAlternate(io, objects));
    try expect.failure(error.LockHeld, db.removeAlternates(io));
    const held = try repo.readFile(io, file);
    defer gpa.free(held);
    try testing.expectEqualStrings(before, held);

    // Given up, it is taken for the change and gone after, as when nothing
    // was there to change.
    try repo.dir.deleteFile(io, file ++ ".lock");
    try db.removeAlternate(io, "/another/objects");
    try expect.failure(error.FileNotFound, repo.dir.access(io, file ++ ".lock", .{}));
    try db.removeAlternate(io, objects);
    try expect.failure(error.FileNotFound, repo.dir.access(io, file ++ ".lock", .{}));
    var listed = try db.listAlternates(gpa, io);
    defer listed.deinit();
    try expect.equal(@as(usize, 0), listed.paths.len);

    // Nothing is removed where there is nothing, `info` itself among it.
    try repo.dir.deleteTree(io, ".git/objects/info");
    try db.removeAlternate(io, objects);
    try db.removeAlternates(io);
    try expect.failure(error.FileNotFound, repo.dir.access(io, ".git/objects/info", .{}));
    try db.addAlternate(io, objects);
    try repo.dir.access(io, file, .{});
}

test "where a pack's objects are is answered from one sorting of its entries, as git answers it" {
    var repo = try testgit.Repo.init(gpa, io, &.{});
    defer repo.deinit();
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(gpa);
    for (0..400) |i| try text.print(gpa, "line {d}\n", .{i * 7919});
    for (0..12) |i| {
        try text.print(gpa, "added {d}\n", .{i});
        try commitFile(&repo, "a", text.items);
    }
    try repo.exec(io, &.{ "repack", "-a", "-d", "-f", "-q" });
    var db = try openDatabase(&repo);
    defer db.deinit(io);

    const listed = try repo.run(io, &.{ "cat-file", "--batch-all-objects", "--batch-check=%(objectname) %(objectsize:disk) %(deltabase)" });
    defer gpa.free(listed);
    var sorted: ?[*]const u64 = null;
    var deltas: usize = 0;
    var lines = std.mem.tokenizeScalar(u8, listed, '\n');
    while (lines.next()) |line| {
        var fields = std.mem.splitScalar(u8, line, ' ');
        const oid = try Oid.parse(.sha1, fields.next().?);
        const disk_size = try std.fmt.parseInt(u64, fields.next().?, 10);
        const base = try Oid.parse(.sha1, fields.next().?);
        const placed = try db.placement(io, oid);
        try expect.equal(disk_size, placed.disk_size);
        if (placed.delta_base) |mine| {
            try testing.expect(mine.eql(base));
            deltas += 1;
        } else try testing.expect(base.isZero());
        // Made for the first and kept with the pack for the others.
        const order = db.state.sources.items[0].packs.items[0].order.?;
        if (sorted) |first| try testing.expect(first == order.offsets.ptr) else sorted = order.offsets.ptr;
    }
    try testing.expect(deltas > 0);
}

test "a path through a file or a gitlink names nothing, as git's does" {
    var repo = try testgit.Repo.init(gpa, io, &.{});
    defer repo.deinit();
    try repo.writeFile(io, "file", "file\n");
    try repo.writeFile(io, "dir/deep/leaf", "leaf\n");
    try repo.exec(io, &.{ "add", "-A" });
    try repo.exec(io, &.{ "update-index", "--add", "--cacheinfo", "160000,1111111111111111111111111111111111111111,link" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "one" });
    const text = try repo.line(io, &.{ "rev-parse", "HEAD^{tree}" });
    defer gpa.free(text);
    const tree = try Oid.parse(.sha1, text);
    var db = try openDatabase(&repo);
    defer db.deinit(io);

    repo.report_failures = false;
    for ([_][]const u8{
        "",               "file",               "dir",   "dir/",      "dir/deep",       "dir/deep/",
        "link",           "dir/deep/leaf",      "file/", "file/leaf", "link/",          "link/leaf",
        "/",              "/file",              "dir//", "dir//deep", "nothing",        "dir/nothing",
        "dir/deep/leaf/", "dir/deep/leaf/more", "fil",   "files",     "dir/deep//leaf",
    }) |path| {
        errdefer std.debug.print("for '{s}'\n", .{path});
        const expr = try gpa.print("{s}:{s}", .{ text, path });
        defer gpa.free(expr);
        const theirs: ?[]u8 = repo.line(io, &.{ "rev-parse", "--verify", "--quiet", expr }) catch |err| switch (err) {
            error.GitFailed => null,
            else => return err,
        };
        defer if (theirs) |t| gpa.free(t);
        const ours = try db.treeEntry(io, tree, path);
        var hex: [hash.max_hex_len]u8 = undefined;
        try testing.expectEqualStrings(theirs orelse "nothing", if (ours) |entry| entry.oid.hex(&hex) else "nothing");
    }
    try expect.equal(.file, (try db.treeEntry(io, tree, "file")).?.mode);
    try expect.equal(.tree, (try db.treeEntry(io, tree, "dir/")).?.mode);
    try expect.equal(.gitlink, (try db.treeEntry(io, tree, "link")).?.mode);
    // What is no tree holds nothing.
    try expect.equal(null, try db.treeEntry(io, blobName("file\n"), "file"));
}
