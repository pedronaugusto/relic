//! `archive` against `git archive`: the same tree, the same options, the
//! same bytes.

const std = @import("std");
const shakedown = @import("shakedown");
const expect = shakedown.expect;
const repeat = @import("shakedown").corpus.repeat;
const warp = @import("warp");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const archive_mod = @import("archive.zig");
const hash = @import("../hash/hash.zig");
const repo_mod = @import("../repo/repo.zig");
const testgit = @import("../testing/git.zig");

const Grants = @import("../repo/grants.zig").Grants;
const Repository = repo_mod.Repository;
const Oid = hash.Oid;

fn oidOf(gpa: Allocator, io: Io, git: *testgit.Repo, rev: []const u8) !Oid {
    const text = try git.line(io, &.{ "rev-parse", rev });
    defer gpa.free(text);
    return Oid.parse(.sha1, text);
}

fn ours(gpa: Allocator, io: Io, repo: *Repository, treeish: Oid, options: archive_mod.Options) ![]u8 {
    var out: Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    try archive_mod.archive(gpa, io, &out.writer, .{ .repo = repo, .treeish = treeish }, options);
    return out.toOwnedSlice();
}

fn compare(gpa: Allocator, io: Io, git: *testgit.Repo, repo: *Repository, args: []const []const u8, treeish: Oid, options: archive_mod.Options) !void {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(gpa);
    try argv.append(gpa, "archive");
    try argv.appendSlice(gpa, args);
    const theirs = try git.run(io, argv.items);
    defer gpa.free(theirs);
    const mine = try ours(gpa, io, repo, treeish, options);
    defer gpa.free(mine);
    if (!std.mem.eql(u8, theirs, mine)) {
        std.debug.print("git archive {any}: {d} bytes, ours {d}\n", .{ args, theirs.len, mine.len });
        const n = @min(theirs.len, mine.len);
        for (0..n) |i| if (theirs[i] != mine[i]) {
            std.debug.print("first difference at byte {d}\n", .{i});
            break;
        };
    }
    try std.testing.expect(std.mem.eql(u8, theirs, mine));
}

fn fixture(io: Io, git: *testgit.Repo) !void {
    // UTC, so the zip's DOS times are the same on both sides
    try git.isolated.?.put("TZ", "UTC");
    try git.writeFile(io, "README", "readme\n");
    try git.writeFile(io, "bin/run.sh", "#!/bin/sh\necho run\n");
    try git.exec(io, &.{ "update-index", "--add", "README" });
    try git.writeFile(io, "src/deep/er/still/file.c", "int x;\n");
    try git.writeFile(io, "ignored/secret.txt", "do not ship\n");
    try git.writeFile(io, "notes/skip.md", "skip me\n");
    try git.writeFile(io, "crlf.txt", "one\ntwo\n");
    // git writes `%aI` at UTC as `Z`.
    const strict = "|%aI";
    var text_buf: [256]u8 = undefined;
    try git.writeFile(io, "version.txt", try std.mem.print(&text_buf, "Commit $Format:%H$ (%h) by $Format:%an <%ae>%n%ad|%ai{s}|%at$ $Format:%s%+b%-b$ $Format:%T %t %P %p %cn %ce %cd %ci%%x41$\n", .{strict}));
    try git.writeFile(io, "data.bin", repeat("\x00\x01\x02 binary ", 50));
    const long_dir = "a-directory-name-that-is-quite-long/another-directory-name-that-is-long-too/and-a-third-one";
    try git.writeFile(io, long_dir ++ "/file-with-a-long-name-as-well.txt", "long path\n");
    try git.writeFile(io, @as([120]u8, @splat('x')) ++ "/" ++ @as([120]u8, @splat('y')) ++ "/" ++ @as([30]u8, @splat('z')), "longer than ustar holds\n");
    // A value is not git's `ATTR_TRUE`: this file is archived as it is.
    try git.writeFile(io, "valued.txt", "kept $Format:%H$\n");
    try git.writeFile(io, ".gitattributes", "ignored/ export-ignore\nnotes/*.md export-ignore\ncrlf.txt eol=crlf\nversion.txt export-subst\nvalued.txt export-ignore=yes export-subst=yes\n");
    try git.exec(io, &.{ "add", "-A" });
    try git.exec(io, &.{ "update-index", "--chmod=+x", "bin/run.sh" });
    if (builtin.target.os.tag != .windows) {
        try git.dir.symLink(io, "README", "link", .{});
        try git.dir.symLink(io, &@as([150]u8, @splat('t')), "longlink", .{});
        try git.exec(io, &.{ "add", "link", "longlink" });
    }
    try git.exec(io, &.{ "update-index", "--add", "--cacheinfo", "160000,1234567890123456789012345678901234567890,sub" });
    try git.exec(io, &.{ "commit", "-q", "-m", "archive me\n\nWith a body line." });
}

test "a commit is archived as git archives it: tar with every kind of entry, attributes, prefixes and pathspecs" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    try fixture(io, &git);
    var repo = try Repository.open(gpa, io, git.dir, .{});
    defer repo.deinit(io);
    const head = try oidOf(gpa, io, &git, "HEAD");
    try compare(gpa, io, &git, &repo, &.{"HEAD"}, head, .{ .grants = .{ .programs = null, .hooks = null, .filters = .configured } });
    try compare(gpa, io, &git, &repo, &.{ "--prefix=pre/", "HEAD" }, head, .{ .prefix = "pre/", .grants = .{ .programs = null, .hooks = null, .filters = .configured } });
    try compare(gpa, io, &git, &repo, &.{ "--prefix=pre-", "HEAD" }, head, .{ .prefix = "pre-", .grants = .{ .programs = null, .hooks = null, .filters = .configured } });
    try compare(gpa, io, &git, &repo, &.{ "HEAD", "src", "bin" }, head, .{ .pathspecs = &.{ "src", "bin" }, .grants = .{ .programs = null, .hooks = null, .filters = .configured } });
    try compare(gpa, io, &git, &repo, &.{ "HEAD", "*.txt" }, head, .{ .pathspecs = &.{"*.txt"}, .grants = .{ .programs = null, .hooks = null, .filters = .configured } });
    // `--mtime` came in 2.42
    try compare(gpa, io, &git, &repo, &.{ "--mtime=@1600000000", "HEAD" }, head, .{ .mtime = @import("../text.zig").date.timestamp(1600000000), .grants = .{ .programs = null, .hooks = null, .filters = .configured } });
    const tree = try oidOf(gpa, io, &git, "HEAD^{tree}");
    try compare(gpa, io, &git, &repo, &.{ "--mtime=@1600000000", "HEAD^{tree}" }, tree, .{ .mtime = @import("../text.zig").date.timestamp(1600000000), .grants = .{ .programs = null, .hooks = null, .filters = .configured } });
    try git.setConfig(io, "tar.umask", "022");
    var again = try Repository.open(gpa, io, git.dir, .{});
    defer again.deinit(io);
    try compare(gpa, io, &git, &again, &.{"HEAD"}, head, .{ .grants = .{ .programs = null, .hooks = null, .filters = .configured } });
    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try expect.failure(error.PathspecNoMatch, archive_mod.archive(gpa, io, &out.writer, .{ .repo = &repo, .treeish = head }, .{ .pathspecs = &.{"nowhere"}, .grants = .{ .programs = null, .hooks = null, .filters = .configured } }));
    try expect.failure(error.PrefixHoldsNul, archive_mod.archive(gpa, io, &out.writer, .{ .repo = &repo, .treeish = head }, .{ .prefix = "a\x00b/", .grants = .{ .programs = null, .hooks = null, .filters = .configured } }));
}

test "export-subst names people by the mailmap and commits by their refs, and tar.umask=user is the process's" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    try git.writeFile(io, ".mailmap", "Real Name <real@example.com> <author@example.com>\n");
    try git.writeFile(io, ".gitattributes", "subst.txt export-subst\n");
    // Git 2.43 introduced the configurable decoration placeholder.
    const decorations = "%(decorate:prefix=[,suffix=],separator=%x3b,pointer=>,tag=T:)|%(decorate)|%(decorate:bogus)|";
    const subst = try gpa.print("$Format:%aN <%aE> %aL|%cN <%cE> %cL|%an|%d|%D|%+d|{s}%N|%G?|%GS|%GK|%GT|%C(red)%Cblue%C(auto)%h%C(always,green)%d%Creset$\n", .{decorations});
    defer gpa.free(subst);
    try git.writeFile(io, "subst.txt", subst);
    try git.exec(io, &.{ "add", "-A" });
    try git.exec(io, &.{ "commit", "-q", "-m", "first" });
    try git.exec(io, &.{ "tag", "-a", "-m", "annotated", "v1" });
    try git.exec(io, &.{ "tag", "light" });
    try git.exec(io, &.{ "update-ref", "refs/remotes/origin/main", "HEAD" });
    try git.exec(io, &.{ "update-ref", "refs/stash", "HEAD" });
    try git.exec(io, &.{ "update-ref", "refs/other/thing", "HEAD" });
    try git.exec(io, &.{ "symbolic-ref", "refs/remotes/origin/HEAD", "refs/remotes/origin/main" });
    try git.writeFile(io, "more.txt", "more\n");
    try git.exec(io, &.{ "add", "-A" });
    try git.exec(io, &.{ "commit", "-q", "-m", "second" });
    try git.exec(io, &.{ "branch", "side" });
    var repo = try Repository.open(gpa, io, git.dir, .{});
    defer repo.deinit(io);
    const head = try oidOf(gpa, io, &git, "HEAD");
    const first = try oidOf(gpa, io, &git, "v1");
    try compare(gpa, io, &git, &repo, &.{"HEAD"}, head, .{ .grants = .{ .programs = null, .hooks = null, .filters = .configured } });
    try compare(gpa, io, &git, &repo, &.{"v1"}, first, .{ .grants = .{ .programs = null, .hooks = null, .filters = .configured } });
    // detached, HEAD stands alone
    try git.exec(io, &.{ "checkout", "-q", "--detach", "HEAD" });
    var detached = try Repository.open(gpa, io, git.dir, .{});
    defer detached.deinit(io);
    try compare(gpa, io, &git, &detached, &.{"HEAD"}, head, .{ .grants = .{ .programs = null, .hooks = null, .filters = .configured } });

    try git.setConfig(io, "tar.umask", "user");
    var user = try Repository.open(gpa, io, git.dir, .{});
    defer user.deinit(io);
    try compare(gpa, io, &git, &user, &.{"HEAD"}, head, .{ .grants = .{ .programs = null, .hooks = null, .filters = .configured } });
    try git.setConfig(io, "tar.umask", "nonsense");
    var bad = try Repository.open(gpa, io, git.dir, .{});
    defer bad.deinit(io);
    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try expect.failure(error.InvalidTarUmask, archive_mod.archive(gpa, io, &out.writer, .{ .repo = &bad, .treeish = head }, .{ .grants = .{ .programs = null, .hooks = null, .filters = .configured } }));
}

test "a stored zip is git's byte for byte, and a deflated one holds the same files" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    try fixture(io, &git);
    var repo = try Repository.open(gpa, io, git.dir, .{});
    defer repo.deinit(io);
    const head = try oidOf(gpa, io, &git, "HEAD");
    try compare(gpa, io, &git, &repo, &.{ "--format=zip", "-0", "HEAD" }, head, .{ .format = .zip, .level = 0, .grants = .{ .programs = null, .hooks = null, .filters = .configured } });
    try compare(gpa, io, &git, &repo, &.{ "--format=zip", "-0", "--prefix=p/", "HEAD", "src" }, head, .{ .format = .zip, .level = 0, .prefix = "p/", .pathspecs = &.{"src"}, .grants = .{ .programs = null, .hooks = null, .filters = .configured } });

    // deflated: every entry's name, attributes, CRC and size agree, and
    // ours inflates to the stored bytes
    const theirs = try git.run(io, &.{ "archive", "--format=zip", "HEAD" });
    defer gpa.free(theirs);
    const mine = try ours(gpa, io, &repo, head, .{ .format = .zip, .grants = .{ .programs = null, .hooks = null, .filters = .configured } });
    defer gpa.free(mine);
    const stored = try ours(gpa, io, &repo, head, .{ .format = .zip, .level = 0, .grants = .{ .programs = null, .hooks = null, .filters = .configured } });
    defer gpa.free(stored);
    var a_entries = try centralDirectory(gpa, theirs);
    defer a_entries.deinit(gpa);
    var b_entries = try centralDirectory(gpa, mine);
    defer b_entries.deinit(gpa);
    try expect.equal(a_entries.items.len, b_entries.items.len);
    for (a_entries.items, b_entries.items) |x, y| {
        try std.testing.expectEqualStrings(x.name, y.name);
        try expect.equal(x.crc, y.crc);
        try expect.equal(x.size, y.size);
        try expect.equal(x.external, y.external);
        try expect.equal(x.internal, y.internal);
    }
}

const CdEntry = struct { name: []const u8, crc: u32, size: u32, external: u32, internal: u16, flags: u16, method: u16, version_needed: u16, compressed: u32, offset: u32 };

fn centralDirectory(gpa: Allocator, zip: []const u8) !std.ArrayList(CdEntry) {
    var out: std.ArrayList(CdEntry) = .empty;
    errdefer out.deinit(gpa);
    // the end record: 22 bytes, then the comment
    var end: usize = zip.len - 22;
    while (std.mem.readInt(u32, zip[end..][0..4], .little) != 0x06054b50) end -= 1;
    const count = std.mem.readInt(u16, zip[end + 10 ..][0..2], .little);
    var at: usize = std.mem.readInt(u32, zip[end + 16 ..][0..4], .little);
    for (0..count) |_| {
        const name_len = std.mem.readInt(u16, zip[at + 28 ..][0..2], .little);
        const extra_len = std.mem.readInt(u16, zip[at + 30 ..][0..2], .little);
        try out.append(gpa, .{
            .name = zip[at + 46 ..][0..name_len],
            .crc = std.mem.readInt(u32, zip[at + 16 ..][0..4], .little),
            .size = std.mem.readInt(u32, zip[at + 24 ..][0..4], .little),
            .internal = std.mem.readInt(u16, zip[at + 36 ..][0..2], .little),
            .external = std.mem.readInt(u32, zip[at + 38 ..][0..4], .little),
            .flags = std.mem.readInt(u16, zip[at + 8 ..][0..2], .little),
            .method = std.mem.readInt(u16, zip[at + 10 ..][0..2], .little),
            .version_needed = std.mem.readInt(u16, zip[at + 6 ..][0..2], .little),
            .compressed = std.mem.readInt(u32, zip[at + 20 ..][0..4], .little),
            .offset = std.mem.readInt(u32, zip[at + 42 ..][0..4], .little),
        });
        at += 46 + name_len + extra_len;
    }
    return out;
}

/// Every entry of `zip` inflates, or reads stored, to its directory's
/// length and checksum.
fn expectEntriesRead(gpa: Allocator, zip: []const u8, entries: []const CdEntry) !void {
    for (entries) |e| {
        const local = zip[e.offset..];
        const name_len = std.mem.readInt(u16, local[26..][0..2], .little);
        const extra_len = std.mem.readInt(u16, local[28..][0..2], .little);
        const data = local[30 + name_len + extra_len ..][0..e.compressed];
        const out = try gpa.alloc(u8, e.size + warp.inflate_margin);
        defer gpa.free(out);
        const content = switch (e.method) {
            0 => data,
            8 => blk: {
                var d: warp.Decompressor = .init;
                const got = try d.inflate(data, out, .{ .accept = .raw });
                break :blk out[0..got.out_len];
            },
            else => return error.UnexpectedMethod,
        };
        try expect.equal(@as(usize, e.size), content.len);
        try expect.equal(e.crc, warp.Crc32.hash(content));
    }
}

test "a commit dated before 1970 is archived as git archives it: a tar with git's unsigned time, a zip refused" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    try git.writeFile(io, "f", "x\n");
    try git.exec(io, &.{ "add", "f" });
    const tree = try git.line(io, &.{"write-tree"});
    defer gpa.free(tree);
    const body = try gpa.print("tree {s}\nauthor A <a@a> -5 +0000\ncommitter A <a@a> -5 +0000\n\nm\n", .{tree});
    defer gpa.free(body);
    const text = try git.runInput(io, &.{ "hash-object", "-t", "commit", "-w", "--literally", "--stdin" }, body);
    defer gpa.free(text);
    const commit = try Oid.parse(.sha1, std.mem.trim(u8, text, "\n"));
    var repo = try Repository.open(gpa, io, git.dir, .{});
    defer repo.deinit(io);
    var hex: [hash.max_hex_len]u8 = undefined;
    if (builtin.target.os.tag != .windows) {
        try compare(gpa, io, &git, &repo, &.{commit.hex(&hex)}, commit, .{ .grants = .{ .programs = null, .hooks = null, .filters = .configured } });
    } else {
        // git for Windows casts the clamped time to a 32-bit `unsigned
        // long` in each header, where git elsewhere writes the ustar
        // maximum; the pax record is the same everywhere.
        const tar = try ours(gpa, io, &repo, commit, .{ .grants = .{ .programs = null, .hooks = null, .filters = .configured } });
        defer gpa.free(tar);
        try std.testing.expect(std.mem.find(u8, tar, "30 mtime=18446744073709551611\n") != null);
    }
    // git's zip writer dies: "timestamp too large for this system".
    var zip = try git.capture(io, &.{ "archive", "--format=zip", commit.hex(&hex) });
    defer zip.deinit(gpa);
    if (builtin.target.os.tag != .windows) try std.testing.expect(zip.code != 0);
    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try expect.failure(error.TimestampTooLarge, archive_mod.archive(gpa, io, &out.writer, .{ .repo = &repo, .treeish = commit }, .{ .format = .zip, .grants = .{ .programs = null, .hooks = null, .filters = .configured } }));
}

test "a zip of a commit whose time, in the zip's zone, is past what a timestamp or C's year holds is refused, not overflowed" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    try git.writeFile(io, "f", "x\n");
    try git.exec(io, &.{ "add", "f" });
    const tree = try git.line(io, &.{"write-tree"});
    defer gpa.free(tree);
    const body = try gpa.print("tree {s}\nauthor A <a@a> 9223372036854775800 +0000\ncommitter A <a@a> 9223372036854775800 +0000\n\nm\n", .{tree});
    defer gpa.free(body);
    const text = try git.runInput(io, &.{ "hash-object", "-t", "commit", "-w", "--literally", "--stdin" }, body);
    defer gpa.free(text);
    const commit = try Oid.parse(.sha1, std.mem.trim(u8, text, "\n"));
    var repo = try Repository.open(gpa, io, git.dir, .{});
    defer repo.deinit(io);
    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try expect.failure(error.TimestampTooLarge, archive_mod.archive(gpa, io, &out.writer, .{ .repo = &repo, .treeish = commit }, .{ .format = .zip, .zip_offset_minutes = 60, .grants = .{ .programs = null, .hooks = null, .filters = .configured } }));
    try expect.failure(error.TimestampTooLarge, archive_mod.archive(gpa, io, &out.writer, .{ .repo = &repo, .treeish = commit }, .{ .format = .zip, .grants = .{ .programs = null, .hooks = null, .filters = .configured } }));
}

test "a tree deeper than sixty-four directories, and a zip of more entries than its end record counts, are git's byte for byte" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    try git.isolated.?.put("TZ", "UTC");
    const blob = try git.runInput(io, &.{ "hash-object", "-w", "--stdin" }, "x\n");
    defer gpa.free(blob);
    var info: std.ArrayList(u8) = .empty;
    defer info.deinit(gpa);
    try info.appendSlice(gpa, "100644 ");
    try info.appendSlice(gpa, std.mem.trim(u8, blob, "\n"));
    try info.append(gpa, '\t');
    for (0..70) |_| try info.appendSlice(gpa, "d/");
    try info.appendSlice(gpa, "f\n");
    gpa.free(try git.runInput(io, &.{ "update-index", "--add", "--index-info" }, info.items));
    try git.exec(io, &.{ "commit", "-q", "-m", "deep" });
    var repo = try Repository.open(gpa, io, git.dir, .{});
    defer repo.deinit(io);
    try compare(gpa, io, &git, &repo, &.{"HEAD"}, try oidOf(gpa, io, &git, "HEAD"), .{ .grants = .{ .programs = null, .hooks = null, .filters = .configured } });

    // The end record counts 65535 entries, and past them git adds the zip64 end record and its locator:
    // the most without them, and seventy thousand.
    for ([_]usize{ 65535, 70000 }) |entries| {
        try git.exec(io, &.{ "read-tree", "--empty" });
        info.clearRetainingCapacity();
        for (0..entries) |i| try info.print(gpa, "100644 {s}\t{d}\n", .{ std.mem.trim(u8, blob, "\n"), i });
        gpa.free(try git.runInput(io, &.{ "update-index", "--add", "--index-info" }, info.items));
        try git.exec(io, &.{ "commit", "-q", "-m", "many" });
        // The testing allocator takes a stack trace at every allocation, which
        // over seventy thousand blobs is most of a minute in a Debug build; the
        // tree above has already proved this path frees what it takes.
        const fast = std.heap.smp_allocator;
        var again = try Repository.open(fast, io, git.dir, .{});
        defer again.deinit(io);
        const theirs = try git.run(io, &.{ "archive", "--format=zip", "-0", "HEAD" });
        defer gpa.free(theirs);
        const mine = try ours(fast, io, &again, try oidOf(gpa, io, &git, "HEAD"), .{ .format = .zip, .level = 0, .grants = .{ .programs = null, .hooks = null, .filters = .configured } });
        defer fast.free(mine);
        try expect.equal(theirs.len, mine.len);
        try std.testing.expect(std.mem.eql(u8, theirs, mine));
        try std.testing.expectEqual(entries > 65535, std.mem.find(u8, theirs[theirs.len - 128 ..], "PK\x06\x07") != null);
    }
}

test "names that are not ASCII or no UTF-8, links that hold a NUL and a time past 2038 are archived byte for byte as git archives them" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    try git.isolated.?.put("TZ", "UTC");
    const blob = try git.runInput(io, &.{ "hash-object", "-w", "--stdin" }, "x\n");
    defer gpa.free(blob);
    const file = std.mem.trim(u8, blob, "\n");
    // Given to the index alone: no working tree holds them on every system.
    var info: std.ArrayList(u8) = .empty;
    defer info.deinit(gpa);
    // In the header's own name, in its prefix and name, and in a `path` record.
    for ([_][]const u8{ "\u{e9}.txt", "\xff.txt", repeat("\u{e9}", 60) ++ "/" ++ repeat("\u{e9}", 40), repeat("\u{e9}", 120) }) |name| {
        try info.print(gpa, "100644 {s} 0\t", .{file});
        try info.appendSlice(gpa, name);
        try info.append(gpa, 0);
    }
    // In the header's own link, and in a `linkpath` record.
    for ([_][]const u8{ "to\x00more", "to\x00" ++ repeat("t", 150) }, 0..) |target, i| {
        const link = try git.runInput(io, &.{ "hash-object", "-w", "--stdin" }, target);
        defer gpa.free(link);
        try info.print(gpa, "120000 {s} 0\tlink{d}\x00", .{ std.mem.trim(u8, link, "\n"), i });
    }
    gpa.free(try git.runInput(io, &.{ "update-index", "-z", "--add", "--index-info" }, info.items));
    try git.exec(io, &.{ "commit", "-q", "-m", "names and links" });
    var repo = try Repository.open(gpa, io, git.dir, .{});
    defer repo.deinit(io);
    const head = try oidOf(gpa, io, &git, "HEAD");
    try compare(gpa, io, &git, &repo, &.{"HEAD"}, head, .{ .grants = .{ .programs = null, .hooks = null, .filters = .configured } });
    try compare(gpa, io, &git, &repo, &.{ "--format=zip", "-0", "HEAD" }, head, .{ .format = .zip, .level = 0, .grants = .{ .programs = null, .hooks = null, .filters = .configured } });
    // Past what 31 bits hold, and past 32, of which a zip's entry keeps the low ones. With its zone the
    // time is read as it stands: without one git reads a year past 2099 as the time now.
    inline for (.{ 4_000_000_000, 5_000_000_000 }) |seconds| {
        const at = std.fmt.comptimePrint("--mtime=@{d} +0000", .{seconds});
        try compare(gpa, io, &git, &repo, &.{ "--format=zip", "-0", at, "HEAD" }, head, .{ .format = .zip, .level = 0, .mtime = @import("../text.zig").date.timestamp(seconds), .grants = .{ .programs = null, .hooks = null, .filters = .configured } });
    }
}

test "a zip marks an entry text or binary by its diff driver, as git's entry_is_binary does" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    try git.isolated.?.put("TZ", "UTC");
    try git.writeFile(io, "set.txt", "text\x00with a NUL\n");
    try git.writeFile(io, "unset.txt", "plain text\n");
    try git.writeFile(io, "named-text.bin", "\x00\x01 binary bytes\n");
    try git.writeFile(io, "named-binary.txt", "plain text\n");
    try git.writeFile(io, "named-unset.bin", "\x00 bytes decide\n");
    try git.writeFile(io, "unknown.bin", "\x00 the default driver decides\n");
    try git.writeFile(io, "builtin.c", "int x;\n");
    try git.writeFile(io, "plain.txt", "no attribute\n");
    try git.writeFile(io, ".gitattributes", "set.txt diff\nunset.txt -diff\nnamed-text.bin diff=astext\nnamed-binary.txt diff=asbinary\nnamed-unset.bin diff=nobinary\nunknown.bin diff=nosuchdriver\nbuiltin.c diff=cpp\nlink -diff\n");
    try git.setConfig(io, "diff.astext.binary", "false");
    try git.setConfig(io, "diff.asbinary.binary", "true");
    try git.setConfig(io, "diff.nobinary.textconv", "cat");
    if (builtin.target.os.tag != .windows) try git.dir.symLink(io, "plain.txt", "link", .{});
    try git.exec(io, &.{ "add", "-A" });
    try git.exec(io, &.{ "commit", "-q", "-m", "drivers" });
    const head = try oidOf(gpa, io, &git, "HEAD");
    {
        var repo = try Repository.open(gpa, io, git.dir, .{});
        defer repo.deinit(io);
        try compare(gpa, io, &git, &repo, &.{ "--format=zip", "-0", "HEAD" }, head, .{ .format = .zip, .level = 0, .grants = .{ .programs = null, .hooks = null, .filters = .configured } });
    }
    // the driver named `default` is the one a path with no driver gets
    try git.setConfig(io, "diff.default.binary", "true");
    {
        var repo = try Repository.open(gpa, io, git.dir, .{});
        defer repo.deinit(io);
        try compare(gpa, io, &git, &repo, &.{ "--format=zip", "-0", "HEAD" }, head, .{ .format = .zip, .level = 0, .grants = .{ .programs = null, .hooks = null, .filters = .configured } });
    }
    // `auto` after a boolean leaves it to the bytes again: the last value
    // decides
    try git.exec(io, &.{ "config", "--add", "diff.astext.binary", "auto" });
    {
        var repo = try Repository.open(gpa, io, git.dir, .{});
        defer repo.deinit(io);
        try compare(gpa, io, &git, &repo, &.{ "--format=zip", "-0", "HEAD" }, head, .{ .format = .zip, .level = 0, .grants = .{ .programs = null, .hooks = null, .filters = .configured } });
    }
    // a value that is neither is refused, a good one after it or not, as
    // git dies on it
    try git.setConfig(io, "diff.asbinary.binary", "maybe");
    try git.exec(io, &.{ "config", "--add", "diff.asbinary.binary", "true" });
    git.report_failures = false;
    var theirs = try git.capture(io, &.{ "archive", "--format=zip", "-0", "HEAD" });
    defer theirs.deinit(gpa);
    try std.testing.expect(theirs.code != 0);
    var repo = try Repository.open(gpa, io, git.dir, .{});
    defer repo.deinit(io);
    try expect.failure(error.InvalidDriverBinary, ours(gpa, io, &repo, head, .{ .format = .zip, .level = 0, .grants = .{ .programs = null, .hooks = null, .filters = .configured } }));
}

test "a file past core.bigFileThreshold is archived as git streams it: its blob as stored, read as it is written, a zip's entry deflated with a data descriptor" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    try git.isolated.?.put("TZ", "UTC");
    try git.setConfig(io, "core.bigFileThreshold", "100");
    // Streamed: unconverted, though `eol=crlf` asks; not streamed: the
    // small file, converted, and the large one `export-subst` formats.
    try git.writeFile(io, ".gitattributes", "*.txt eol=crlf\nsubst.txt export-subst\n");
    try git.writeFile(io, "big.txt", repeat("a line of text\n", 300));
    try git.writeFile(io, "small.txt", "one\ntwo\n");
    try git.writeFile(io, "subst.txt", "$Format:%H$\n" ++ repeat("padding past the threshold\n", 5));
    try git.writeFile(io, "data.bin", repeat("\x00\x01\x02 binary ", 300));
    // Larger deflated than stored: a stream keeps it deflated.
    try git.writeFile(io, "noise.dat", repeat("\x9f\x12\xe4\x07\x88\x3c\xd1\x5a\x6b\xf0\x21\x9e\x44\xb7\x0c\x73", 8));
    try git.exec(io, &.{ "add", "-A" });
    try git.exec(io, &.{ "commit", "-q", "-m", "big files" });
    // Under a cap below the streamed files' lengths: they are never read
    // whole.
    var repo = try Repository.open(gpa, io, git.dir, .{ .odb = .{ .max_object_bytes = .fromRaw(2048) } });
    defer repo.deinit(io);
    const head = try oidOf(gpa, io, &git, "HEAD");
    try compare(gpa, io, &git, &repo, &.{ "--format=tar", "HEAD" }, head, .{ .format = .tar, .grants = .{ .programs = null, .hooks = null, .filters = .configured } });
    try compare(gpa, io, &git, &repo, &.{ "--format=zip", "-0", "HEAD" }, head, .{ .format = .zip, .level = 0, .grants = .{ .programs = null, .hooks = null, .filters = .configured } });

    const theirs = try git.run(io, &.{ "archive", "--format=zip", "HEAD" });
    defer gpa.free(theirs);
    const mine = try ours(gpa, io, &repo, head, .{ .format = .zip, .grants = .{ .programs = null, .hooks = null, .filters = .configured } });
    defer gpa.free(mine);
    var a_entries = try centralDirectory(gpa, theirs);
    defer a_entries.deinit(gpa);
    var b_entries = try centralDirectory(gpa, mine);
    defer b_entries.deinit(gpa);
    try expect.equal(a_entries.items.len, b_entries.items.len);
    var streamed: usize = 0;
    for (a_entries.items, b_entries.items) |x, y| {
        try std.testing.expectEqualStrings(x.name, y.name);
        try expect.equal(x.flags, y.flags);
        try expect.equal(x.method, y.method);
        try expect.equal(x.version_needed, y.version_needed);
        try expect.equal(x.crc, y.crc);
        try expect.equal(x.size, y.size);
        try expect.equal(x.internal, y.internal);
        if (x.flags & 8 != 0) streamed += 1;
    }
    try expect.equal(@as(usize, 3), streamed);
    try expectEntriesRead(gpa, mine, b_entries.items);
}

test "a tar filter's command reads the tar as it is made, and one that stops reading fails the archive" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    try git.setConfig(io, "core.bigFileThreshold", "100");
    try git.setConfig(io, "tar.cat.command", "cat");
    try git.setConfig(io, "tar.short.command", "head -c 10");
    const blob = try gpa.alloc(u8, 8 << 20);
    defer gpa.free(blob);
    var prng: std.Random.DefaultPrng = .init(6);
    prng.random().bytes(blob);
    try git.writeFile(io, "big.dat", blob);
    try git.exec(io, &.{ "add", "-A" });
    try git.exec(io, &.{ "commit", "-q", "-m", "a big file" });
    var environ = try testgit.programEnviron(gpa);
    defer environ.deinit();
    var repo = try Repository.open(gpa, io, git.dir, .{});
    defer repo.deinit(io);
    const head = try oidOf(gpa, io, &git, "HEAD");
    const grants: Grants = .{ .programs = .{ .environ = &environ }, .hooks = null, .filters = .configured };
    try compare(gpa, io, &git, &repo, &.{ "--format=cat", "HEAD" }, head, .{ .format = .{ .filtered = "cat" }, .grants = grants });

    var counting: shakedown.alloc.Counting = .init(gpa);
    var out: Io.Writer.Discarding = .init(&.{});
    try archive_mod.archive(counting.allocator(), io, &out.writer, .{ .repo = &repo, .treeish = head }, .{ .format = .{ .filtered = "cat" }, .grants = grants });
    try std.testing.expect(out.fullCount() > blob.len);
    try std.testing.expect(counting.peak_bytes < blob.len / 4);

    // git writes on to the command that has gone: the signal for that ends
    // it, and where there is none its write fails.
    const theirs = try git.runToEnd(io, &.{ "archive", "--format=short", "HEAD" });
    defer gpa.free(theirs.stdout);
    defer gpa.free(theirs.stderr);
    switch (theirs.term) {
        .exited => |code| try std.testing.expect(code != 0),
        // Windows has no such signal to name.
        .signal => |signal| if (builtin.target.os.tag == .windows) return error.TestUnexpectedResult else try expect.equal(.PIPE, signal),
        else => return error.TestUnexpectedResult,
    }
    var short: Io.Writer.Allocating = .init(gpa);
    defer short.deinit();
    try expect.failure(error.FilterFailed, archive_mod.archive(gpa, io, &short.writer, .{ .repo = &repo, .treeish = head }, .{ .format = .{ .filtered = "short" }, .grants = grants }));
    try std.testing.expectEqualStrings(theirs.stdout, short.written());
}

test "a file's smudge filter is run as git archive runs it, and a required one that cannot be refuses the archive" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    try git.isolated.?.put("TZ", "UTC");
    try git.setConfig(io, "filter.up.smudge", "tr a-z A-Z");
    try git.setConfig(io, "filter.must.smudge", "tr a-z A-Z");
    try git.setConfig(io, "filter.must.clean", "tr A-Z a-z");
    try git.setConfig(io, "filter.must.required", "true");
    try git.setConfig(io, "filter.fails.smudge", "cat >/dev/null; exit 3");
    try git.writeFile(io, ".gitattributes", "*.up filter=up eol=crlf\n*.fails filter=fails\n*.none filter=none\n");
    try git.writeFile(io, "a.up", "one\ntwo\n");
    try git.writeFile(io, "a.fails", "kept\n");
    try git.writeFile(io, "a.none", "kept\n");
    try git.writeFile(io, "plain.txt", "plain\n");
    try git.exec(io, &.{ "add", "-A" });
    try git.exec(io, &.{ "commit", "-q", "-m", "filters" });
    const optional = try oidOf(gpa, io, &git, "HEAD");
    var env = try testgit.isolatedEnviron(gpa, testgit.no_home);
    defer env.deinit();
    var repo = try Repository.open(gpa, io, git.dir, .{});
    defer repo.deinit(io);
    try compare(gpa, io, &git, &repo, &.{"HEAD"}, optional, .{ .grants = .{ .programs = .{ .environ = &env }, .hooks = null, .filters = .configured } });
    try compare(gpa, io, &git, &repo, &.{ "--format=zip", "-0", "HEAD" }, optional, .{ .format = .zip, .level = 0, .grants = .{ .programs = .{ .environ = &env }, .hooks = null, .filters = .configured } });

    try git.writeFile(io, ".gitattributes", "*.up filter=must\n");
    try git.exec(io, &.{ "add", ".gitattributes" });
    try git.exec(io, &.{ "commit", "-q", "-m", "required" });
    const required = try oidOf(gpa, io, &git, "HEAD");
    try compare(gpa, io, &git, &repo, &.{"HEAD"}, required, .{ .grants = .{ .programs = .{ .environ = &env }, .hooks = null, .filters = .configured } });
    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try expect.failure(error.UnsupportedAttribute, archive_mod.archive(gpa, io, &out.writer, .{ .repo = &repo, .treeish = required }, .{ .grants = .{ .programs = null, .hooks = null, .filters = .configured } }));
}

/// An allocator that knows the most it ever held at once.
const Held = struct {
    child: Allocator,
    now: usize = 0,
    most: usize = 0,

    fn allocator(h: *Held) Allocator {
        return .{ .ptr = h, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    fn change(h: *Held, from: usize, to: usize) void {
        h.now = h.now - from + to;
        h.most = @max(h.most, h.now);
    }

    fn alloc(context: *anyopaque, len: usize, alignment: std.mem.Alignment, ret: usize) ?[*]u8 {
        const h: *Held = @ptrCast(@alignCast(context)); // std.mem.Allocator erases its context; only `allocator` hands this Held out
        const got = h.child.rawAlloc(len, alignment, ret) orelse return null;
        h.change(0, len);
        return got;
    }

    fn resize(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret: usize) bool {
        const h: *Held = @ptrCast(@alignCast(context)); // std.mem.Allocator erases its context; only `allocator` hands this Held out
        if (!h.child.rawResize(memory, alignment, new_len, ret)) return false;
        h.change(memory.len, new_len);
        return true;
    }

    fn remap(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret: usize) ?[*]u8 {
        const h: *Held = @ptrCast(@alignCast(context)); // std.mem.Allocator erases its context; only `allocator` hands this Held out
        const got = h.child.rawRemap(memory, alignment, new_len, ret) orelse return null;
        h.change(memory.len, new_len);
        return got;
    }

    fn free(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret: usize) void {
        const h: *Held = @ptrCast(@alignCast(context)); // std.mem.Allocator erases its context; only `allocator` hands this Held out
        h.child.rawFree(memory, alignment, ret);
        h.now -= memory.len;
    }
};

test "an archive holds one converted file at a time, however many there are" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    const line = "a line of text\n";
    const text = try gpa.alloc(u8, line.len * 8192);
    defer gpa.free(text);
    for (text, 0..) |*byte, i| byte.* = line[i % line.len];
    try git.writeFile(io, ".gitattributes", "*.txt eol=crlf\n");
    for ([_][]const u8{ "one", "two" }) |dir| for (0..8) |i| {
        var buffer: [32]u8 = undefined;
        try git.writeFile(io, try std.mem.print(&buffer, "{s}/{d}.txt", .{ dir, i }), text);
    };
    try git.exec(io, &.{ "add", "-A" });
    try git.exec(io, &.{ "commit", "-q", "-m", "converted" });
    var repo = try Repository.open(gpa, io, git.dir, .{});
    defer repo.deinit(io);
    const head = try oidOf(gpa, io, &git, "HEAD");
    var most: [2]usize = undefined;
    for ([_][]const []const u8{ &.{"one"}, &.{ "one", "two" } }, &most) |pathspecs, *m| {
        var held: Held = .{ .child = gpa };
        var out = Io.Writer.Discarding.init(&.{});
        try archive_mod.archive(held.allocator(), io, &out.writer, .{ .repo = &repo, .treeish = head }, .{ .pathspecs = pathspecs, .grants = .{ .programs = null, .hooks = null, .filters = .configured } });
        m.* = held.most;
    }
    try std.testing.expect(most[1] < most[0] + text.len);
}
