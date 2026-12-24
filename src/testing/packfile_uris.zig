//! Packfile URIs against git 2.56: git's upload-pack, behind git's
//! http-backend, hands blobs `uploadpack.blobPackfileUri` names over as
//! URIs of packs a web server holds, under `sideband-all`, to a client
//! whose `fetch.uriProtocols` takes `http`. git's clone and fetch and this
//! package's take the same packs, the named ones byte for byte; a
//! `.gitmodules` that comes by URI is checked once it is in, as git's
//! `fsck_finish` checks it; a pack that is not the one named is refused.

const std = @import("std");
const expect = @import("shakedown").expect;
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const testing = std.testing;

const testgit = @import("git.zig");
const testremote = @import("remote.zig");
const suite = @import("helpers.zig");
const object = @import("../object/object.zig");
const config_mod = @import("../config/config.zig");
const repo_mod = @import("../repo/repo.zig");
const clone_mod = @import("../transport/clone.zig");
const fetch_mod = @import("../transport/fetch.zig");
const partial = @import("../transport/partial.zig");
const hash_mod = @import("../hash/hash.zig");
const testnet = @import("net.zig");
const order = @import("../text.zig").order;

const who: object.Signature = .{ .name = "T", .email = "t@example.com", .when_secs = 1_700_000_000, .offset_minutes = 0 };

/// The packs `path` holds, by name, sorted, one per line; and whether a
/// `.keep`, a `.promisor` or a temporary file is left beside them.
fn packsOf(gpa: Allocator, io: Io, path: []const u8) ![]u8 {
    const pack_path = try std.Io.Dir.path.join(gpa, &.{ path, ".git", "objects", "pack" });
    defer gpa.free(pack_path);
    var dir = try Io.Dir.cwd().openDir(io, pack_path, .{ .iterate = true });
    defer dir.close(io);
    var names: std.ArrayList([]const u8) = .empty;
    defer {
        for (names.items) |n| gpa.free(n);
        names.deinit(gpa);
    }
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (std.mem.endsWith(u8, entry.name, ".keep") or std.mem.endsWith(u8, entry.name, ".promisor") or std.mem.startsWith(u8, entry.name, "tmp_")) {
            try names.append(gpa, try gpa.dupe(u8, entry.name));
            continue;
        }
        if (!std.mem.endsWith(u8, entry.name, ".pack")) continue;
        try names.append(gpa, try gpa.dupe(u8, entry.name));
    }
    order.bytes([]const u8, names.items);
    var out: std.ArrayList(u8) = .empty;
    for (names.items) |n| try out.print(gpa, "{s}\n", .{n});
    return out.toOwnedSlice(gpa);
}

/// `oid`'s blob alone, packed into `<root>/<prefix>-<hash>.pack`, and
/// offered by `bare` as that URI. The pack's hash, the caller's.
fn offerByUri(gpa: Allocator, io: Io, src: *testgit.Repo, bare: []const u8, root: []const u8, server: *testremote.HttpServer, path: []const u8, prefix: []const u8, named_hash: ?[]const u8) ![]u8 {
    const spec = try std.mem.concat(gpa, u8, &.{ "HEAD:", path });
    defer gpa.free(spec);
    const oid = try src.line(io, &.{ "rev-parse", spec });
    defer gpa.free(oid);
    const base = try std.Io.Dir.path.join(gpa, &.{ root, prefix });
    defer gpa.free(base);
    const input = try std.mem.concat(gpa, u8, &.{ oid, "\n" });
    defer gpa.free(input);
    const out = try src.runInput(io, &.{ "-C", bare, "pack-objects", "-q", base }, input);
    defer gpa.free(out);
    const hash = std.mem.trimEnd(u8, out, "\n");
    const file = try std.mem.concat(gpa, u8, &.{ "files/", prefix, "-", hash, ".pack" });
    defer gpa.free(file);
    const uri = try server.url(gpa, file);
    defer gpa.free(uri);
    const value = try std.mem.concat(gpa, u8, &.{ oid, " ", named_hash orelse hash, " ", uri });
    defer gpa.free(value);
    try src.exec(io, &.{ "-C", bare, "config", "--add", "uploadpack.blobPackfileUri", value });
    return gpa.dupe(u8, hash);
}

/// Each `.promisor` file `path`'s packs have, by name, with what it says.
fn promisorsOf(gpa: Allocator, io: Io, path: []const u8) ![]u8 {
    const listing = try packsOf(gpa, io, path);
    defer gpa.free(listing);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var lines = std.mem.tokenizeScalar(u8, listing, '\n');
    while (lines.next()) |name| {
        if (!std.mem.endsWith(u8, name, ".promisor")) continue;
        const file = try std.Io.Dir.path.join(gpa, &.{ path, ".git", "objects", "pack", name });
        defer gpa.free(file);
        const text = try Io.Dir.cwd().readFileAlloc(io, file, gpa, .unlimited);
        defer gpa.free(text);
        try out.print(gpa, "{s}:\n{s}", .{ name, text });
    }
    return out.toOwnedSlice(gpa);
}

/// The pack git 2.56's fetch left a `.keep` beside in `path`, by name,
/// the `.keep` removed. When packs come by URI, `get_pack` has index-pack
/// keep the fetch's pack but records the lock for removal only under
/// `do_keep`, which a fetch leaves off, so the pack would never be
/// repacked; this package removes it as it does every other fetch's.
fn dropLeftKeep(arena: Allocator, gpa: Allocator, io: Io, path: []const u8) ![]u8 {
    const listing = try packsOf(gpa, io, path);
    defer gpa.free(listing);
    var lines = std.mem.tokenizeScalar(u8, listing, '\n');
    while (lines.next()) |line| if (std.mem.endsWith(u8, line, ".keep")) {
        const name = line[0 .. line.len - ".keep".len];
        const keep = try std.Io.Dir.path.join(gpa, &.{ path, ".git", "objects", "pack", line });
        defer gpa.free(keep);
        try Io.Dir.cwd().deleteFile(io, keep);
        return arena.dupe(u8, name);
    };
    return error.TestUnexpectedResult;
}

test "packfile URIs: a clone and a fetch take the blobs a server names by URI as git 2.56 does, a .gitmodules among them checked once it is in, and a pack not the one named refused" {
    const gpa = testing.allocator;
    const io = testing.io;
    var src = try testgit.Repo.init(gpa, io, &.{});
    defer src.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var root = testing.tmpDir(.{ .iterate = true });
    defer root.cleanup();
    const served = try testremote.absolutePath(arena, io, root.dir);
    var env = try testremote.environ(gpa);
    defer env.deinit();
    const server = try testremote.HttpServer.start(gpa, io, root.dir, .{ .files = true });
    defer server.stop();

    var big: std.ArrayList(u8) = .empty;
    for (0..2000) |i| try big.print(arena, "line {d} of a blob handed over by URI\n", .{i});
    try src.writeFile(io, "big.bin", big.items);
    try src.writeFile(io, "small.txt", "small\n");
    try src.exec(io, &.{ "add", "." });
    try src.exec(io, &.{ "commit", "-q", "-m", "first" });
    const bare = try std.Io.Dir.path.join(arena, &.{ served, "repo.git" });
    try src.exec(io, &.{ "clone", "-q", "--bare", ".", bare });
    try src.exec(io, &.{ "-C", bare, "config", "uploadpack.allowSidebandAll", "true" });
    const first_pack = try offerByUri(gpa, io, &src, bare, served, server, "big.bin", "big", null);
    defer gpa.free(first_pack);
    const url = try server.url(arena, "repo.git");

    var out = testing.tmpDir(.{ .iterate = true });
    defer out.cleanup();
    const outside = try testremote.absolutePath(arena, io, out.dir);
    const by_git = try std.Io.Dir.path.join(arena, &.{ outside, "by-git" });
    const settings = [_][]const u8{ "-c", "fetch.uriProtocols=http", "-c", "transfer.fsckObjects=true" };
    gpa.free(try testremote.gitInputEnv(gpa, io, out.dir, &env, &(settings ++ [_][]const u8{ "clone", "-q", "--no-checkout", url, by_git }), "", true));
    var config = try config_mod.Config.parseText(gpa, "[fetch]\n\turiProtocols = http\n[transfer]\n\tfsckObjects = true\n", .command);
    defer config.deinit();
    try out.dir.createDirPath(io, "by-relic");
    const by_relic = try std.Io.Dir.path.join(arena, &.{ outside, "by-relic" });
    var dir = try out.dir.openDir(io, "by-relic", .{});
    defer dir.close(io);
    var cloned = try clone_mod.clone(gpa, io, url, dir, .{ .hooks = null, .who = who, .checkout = false, .means = .{ .programs = .{ .environ = &env }, .network = &testnet.network }, .config = &config });
    cloned.deinit(io);

    // The same packs, the named one among them, and nothing kept.
    {
        const theirs = try packsOf(gpa, io, by_git);
        defer gpa.free(theirs);
        const ours = try packsOf(gpa, io, by_relic);
        defer gpa.free(ours);
        try testing.expectEqualStrings(theirs, ours);
        try testing.expect(std.mem.find(u8, ours, first_pack) != null);
        try expect.equal(@as(usize, 2), std.mem.count(u8, ours, "\n"));
        try src.exec(io, &.{ "-C", by_relic, "fsck", "--no-progress" });
    }

    // A commit whose `.gitmodules` comes by URI, fetched by each.
    try src.writeFile(io, ".gitmodules", "[submodule \"x\"]\n\tpath = x\n\turl = https://example.com/x\n");
    try src.exec(io, &.{ "add", ".gitmodules" });
    try src.exec(io, &.{ "commit", "-q", "-m", "second" });
    try src.exec(io, &.{ "push", "-q", bare, "HEAD:main" });
    const second_pack = try offerByUri(gpa, io, &src, bare, served, server, ".gitmodules", "modules", null);
    defer gpa.free(second_pack);
    gpa.free(try testremote.gitInputEnv(gpa, io, out.dir, &env, &(settings ++ [_][]const u8{ "-C", by_git, "fetch", "-q", "origin" }), "", true));
    const fetched_main = try dropLeftKeep(arena, gpa, io, by_git);
    try src.exec(io, &.{ "-C", by_relic, "config", "fetch.uriProtocols", "http" });
    try src.exec(io, &.{ "-C", by_relic, "config", "transfer.fsckObjects", "true" });
    var repo = try repo_mod.Repository.open(gpa, io, dir, .{});
    defer repo.deinit(io);
    var fetched = try fetch_mod.fetch(gpa, io, &repo, "origin", .{ .hooks = null, .who = who, .means = .{ .programs = .{ .environ = &env }, .network = &testnet.network } });
    fetched.deinit();
    {
        const theirs = try packsOf(gpa, io, by_git);
        defer gpa.free(theirs);
        const ours = try packsOf(gpa, io, by_relic);
        defer gpa.free(ours);
        try testing.expectEqualStrings(theirs, ours);
        try testing.expect(std.mem.find(u8, ours, second_pack) != null);
        try testing.expect(std.mem.find(u8, fetched_main, second_pack) == null and std.mem.find(u8, fetched_main, first_pack) == null);
        try testing.expect(std.mem.find(u8, ours, fetched_main) != null);
        try expect.equal(@as(usize, 4), std.mem.count(u8, ours, "\n"));
        const refs_theirs = try src.run(io, &.{ "-C", by_git, "for-each-ref", "--format=%(refname) %(objectname)" });
        defer gpa.free(refs_theirs);
        const refs_ours = try src.run(io, &.{ "-C", by_relic, "for-each-ref", "--format=%(refname) %(objectname)" });
        defer gpa.free(refs_ours);
        try testing.expectEqualStrings(refs_theirs, refs_ours);
        try src.exec(io, &.{ "-C", by_relic, "fsck", "--no-progress" });
    }
    const seen = try server.requests(gpa);
    defer gpa.free(seen);
    for ([_][]const u8{ first_pack, second_pack }) |pack_hash| {
        const get = try std.mem.concat(arena, u8, &.{ "-", pack_hash, ".pack" });
        try expect.equal(@as(usize, 2), std.mem.count(u8, seen, get));
    }

    // A pack named by a checksum it does not have: git's clone dies, and
    // this package's refuses it.
    try src.writeFile(io, "third.bin", "a third blob\n");
    try src.exec(io, &.{ "add", "third.bin" });
    try src.exec(io, &.{ "commit", "-q", "-m", "third" });
    try src.exec(io, &.{ "push", "-q", bare, "HEAD:main" });
    const third_pack = try offerByUri(gpa, io, &src, bare, served, server, "third.bin", "third", first_pack);
    defer gpa.free(third_pack);
    const refused_by_git = try std.Io.Dir.path.join(arena, &.{ outside, "refused-by-git" });
    try expect.failure(error.GitFailed, testremote.gitInputEnv(gpa, io, out.dir, &env, &(settings ++ [_][]const u8{ "clone", "-q", "--no-checkout", url, refused_by_git }), "", false));
    try out.dir.createDirPath(io, "refused");
    var refused = try out.dir.openDir(io, "refused", .{});
    defer refused.close(io);
    try expect.failure(error.PackfileUriMismatch, clone_mod.clone(gpa, io, url, refused, .{ .hooks = null, .who = who, .checkout = false, .means = .{ .programs = .{ .environ = &env }, .network = &testnet.network }, .config = &config }));
}

test "packfile URIs in a partial clone: the packs named by URI are promisor packs, as git 2.56 marks them, in a clone, a fetch and a lazy fetch" {
    const gpa = testing.allocator;
    const io = testing.io;
    var src = try testgit.Repo.init(gpa, io, &.{});
    defer src.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var root = testing.tmpDir(.{ .iterate = true });
    defer root.cleanup();
    const served = try testremote.absolutePath(arena, io, root.dir);
    var env = try testremote.environ(gpa);
    defer env.deinit();
    const server = try testremote.HttpServer.start(gpa, io, root.dir, .{ .files = true });
    defer server.stop();

    var big: std.ArrayList(u8) = .empty;
    for (0..2000) |i| try big.print(arena, "line {d} of a blob handed over by URI\n", .{i});
    try src.writeFile(io, "big.bin", big.items);
    try src.writeFile(io, "small.txt", "small\n");
    try src.exec(io, &.{ "add", "." });
    try src.exec(io, &.{ "commit", "-q", "-m", "first" });
    const bare = try std.Io.Dir.path.join(arena, &.{ served, "repo.git" });
    try src.exec(io, &.{ "clone", "-q", "--bare", ".", bare });
    try src.exec(io, &.{ "-C", bare, "config", "uploadpack.allowSidebandAll", "true" });
    try src.exec(io, &.{ "-C", bare, "config", "uploadpack.allowFilter", "true" });
    try src.exec(io, &.{ "-C", bare, "config", "uploadpack.allowAnySHA1InWant", "true" });
    const first_pack = try offerByUri(gpa, io, &src, bare, served, server, "big.bin", "big", null);
    defer gpa.free(first_pack);
    const url = try server.url(arena, "repo.git");

    var out = testing.tmpDir(.{ .iterate = true });
    defer out.cleanup();
    const outside = try testremote.absolutePath(arena, io, out.dir);
    const settings = [_][]const u8{ "-c", "fetch.uriProtocols=http" };
    var config = try config_mod.Config.parseText(gpa, "[fetch]\n\turiProtocols = http\n", .command);
    defer config.deinit();

    // A clone whose filter leaves every blob in: the main pack lists the
    // refs it came for, the pack named by URI nothing.
    const by_git = try std.Io.Dir.path.join(arena, &.{ outside, "by-git" });
    gpa.free(try testremote.gitInputEnv(gpa, io, out.dir, &env, &(settings ++ [_][]const u8{ "clone", "-q", "--no-checkout", "--filter=blob:limit=1m", url, by_git }), "", true));
    try out.dir.createDirPath(io, "by-relic");
    const by_relic = try std.Io.Dir.path.join(arena, &.{ outside, "by-relic" });
    var dir = try out.dir.openDir(io, "by-relic", .{});
    defer dir.close(io);
    var cloned = try clone_mod.clone(gpa, io, url, dir, .{ .hooks = null, .who = who, .checkout = false, .filter = "blob:limit=1m", .means = .{ .programs = .{ .environ = &env }, .network = &testnet.network }, .config = &config });
    cloned.deinit(io);
    try expectSamePacks(gpa, io, &src, by_git, by_relic, &.{first_pack}, 4);

    // A fetch into it: every pack a promisor pack, none naming refs.
    try src.writeFile(io, "other.bin", big.items[0 .. big.items.len / 2]);
    try src.exec(io, &.{ "add", "other.bin" });
    try src.exec(io, &.{ "commit", "-q", "-m", "second" });
    try src.exec(io, &.{ "push", "-q", bare, "HEAD:main" });
    const second_pack = try offerByUri(gpa, io, &src, bare, served, server, "other.bin", "other", null);
    defer gpa.free(second_pack);
    for ([_][]const u8{ by_git, by_relic }) |path| try src.exec(io, &.{ "-C", path, "config", "fetch.uriProtocols", "http" });
    gpa.free(try testremote.gitInputEnv(gpa, io, out.dir, &env, &.{ "-C", by_git, "fetch", "-q", "origin" }, "", true));
    _ = try dropLeftKeep(arena, gpa, io, by_git);
    {
        var repo = try repo_mod.Repository.open(gpa, io, dir, .{});
        defer repo.deinit(io);
        var fetched = try fetch_mod.fetch(gpa, io, &repo, "origin", .{ .hooks = null, .who = who, .means = .{ .programs = .{ .environ = &env }, .network = &testnet.network } });
        fetched.deinit();
    }
    try expectSamePacks(gpa, io, &src, by_git, by_relic, &.{ first_pack, second_pack }, 8);

    // A clone that leaves the blobs behind, then reads one the server
    // names by URI: the lazy fetch's packs are promisor packs too.
    const lazy_git = try std.Io.Dir.path.join(arena, &.{ outside, "lazy-git" });
    gpa.free(try testremote.gitInputEnv(gpa, io, out.dir, &env, &.{ "clone", "-q", "--no-checkout", "--filter=blob:none", url, lazy_git }, "", true));
    try out.dir.createDirPath(io, "lazy-relic");
    const lazy_relic = try std.Io.Dir.path.join(arena, &.{ outside, "lazy-relic" });
    var lazy_dir = try out.dir.openDir(io, "lazy-relic", .{});
    defer lazy_dir.close(io);
    var none = try clone_mod.clone(gpa, io, url, lazy_dir, .{ .hooks = null, .who = who, .checkout = false, .filter = "blob:none", .means = .{ .programs = .{ .environ = &env }, .network = &testnet.network } });
    none.deinit(io);
    for ([_][]const u8{ lazy_git, lazy_relic }) |path| try src.exec(io, &.{ "-C", path, "config", "fetch.uriProtocols", "http" });
    const blob_text = try src.line(io, &.{ "rev-parse", "HEAD:big.bin" });
    defer gpa.free(blob_text);
    gpa.free(try testremote.gitInputEnv(gpa, io, out.dir, &env, &.{ "-C", lazy_git, "cat-file", "-e", blob_text }, "", true));
    // git keeps the lazy fetch's own pack, which holds nothing, every
    // object it asked for having come by URI; this package keeps no pack
    // of no objects.
    {
        const empty = try dropLeftKeep(arena, gpa, io, lazy_git);
        const base = try std.Io.Dir.path.join(arena, &.{ lazy_git, ".git", "objects", "pack", empty });
        const pack = try Io.Dir.cwd().readFileAlloc(io, try std.mem.concat(arena, u8, &.{ base, ".pack" }), arena, .unlimited);
        try testing.expectEqualStrings("PACK", pack[0..4]);
        try expect.equal(@as(u32, 0), std.mem.readInt(u32, pack[8..12], .big));
        for ([_][]const u8{ ".pack", ".idx", ".rev", ".promisor" }) |ext| {
            Io.Dir.cwd().deleteFile(io, try std.mem.concat(arena, u8, &.{ base, ext })) catch |err| switch (err) {
                error.FileNotFound => {},
                else => return err,
            };
        }
    }
    {
        var repo = try repo_mod.Repository.open(gpa, io, lazy_dir, .{});
        defer repo.deinit(io);
        var lazy: partial.Lazy = .init(gpa, &repo, .{ .means = .{ .programs = .{ .environ = &env }, .network = &testnet.network } });
        defer lazy.deinit();
        lazy.install();
        const found = try repo.objectDatabase().read(io, try hash_mod.Oid.parse(repo.objectFormat(), blob_text));
        gpa.free(found.bytes);
        try expect.equal(@as(u32, 1), lazy.fetches);
    }
    try expectSamePacks(gpa, io, &src, lazy_git, lazy_relic, &.{first_pack}, 4);
}

/// `ours` holds the packs and promisor files `theirs` does, the URI packs
/// `named` among them, `lines` names in all.
fn expectSamePacks(gpa: Allocator, io: Io, src: *testgit.Repo, theirs: []const u8, ours: []const u8, named: []const []const u8, lines: usize) !void {
    const packs_theirs = try packsOf(gpa, io, theirs);
    defer gpa.free(packs_theirs);
    const packs_ours = try packsOf(gpa, io, ours);
    defer gpa.free(packs_ours);
    try testing.expectEqualStrings(packs_theirs, packs_ours);
    for (named) |n| try testing.expect(std.mem.find(u8, packs_ours, n) != null);
    try expect.equal(lines, std.mem.count(u8, packs_ours, "\n"));
    const marks_theirs = try promisorsOf(gpa, io, theirs);
    defer gpa.free(marks_theirs);
    const marks_ours = try promisorsOf(gpa, io, ours);
    defer gpa.free(marks_ours);
    try testing.expectEqualStrings(marks_theirs, marks_ours);
    try src.exec(io, &.{ "-C", ours, "fsck", "--no-progress" });
}

/// What `trace`, git's packet trace of a clone, says the server sent from
/// the `packfile-uris` section to `packfile`, a line each.
fn uriSection(gpa: Allocator, trace: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var in_section = false;
    var lines = std.mem.tokenizeScalar(u8, trace, '\n');
    while (lines.next()) |line| {
        const at = std.mem.find(u8, line, "< ") orelse continue;
        const said = line[at + 2 ..];
        if (std.mem.eql(u8, said, "\\1packfile-uris")) in_section = true;
        if (!in_section and !std.mem.eql(u8, said, "\\1packfile")) continue;
        try out.print(gpa, "{s}\n", .{said});
        if (std.mem.eql(u8, said, "\\1packfile")) break;
    }
    return out.toOwnedSlice(gpa);
}

test "packfile URIs from relic's upload-pack: git's clone is named the packs git's upload-pack names, loose objects alone, under sideband-all, and relic's pack dies on a setting git's pack-objects dies on, in its words, past a pipe's worth of wants" {
    const gpa = testing.allocator;
    const io = testing.io;
    const helper = try gpa.dupe(u8, suite.path(.upload_pack_helper));
    defer gpa.free(helper);
    if (builtin.target.os.tag == .windows) std.mem.replaceScalar(u8, helper, '\\', '/');
    var src = try testgit.Repo.init(gpa, io, &.{});
    defer src.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var root = testing.tmpDir(.{ .iterate = true });
    defer root.cleanup();
    const served = try testremote.absolutePath(arena, io, root.dir);
    var env = try testremote.environ(gpa);
    defer env.deinit();
    const server = try testremote.HttpServer.start(gpa, io, root.dir, .{ .files = true });
    defer server.stop();

    var big: std.ArrayList(u8) = .empty;
    for (0..2000) |i| try big.print(arena, "line {d} of a blob handed over by URI\n", .{i});
    try src.writeFile(io, "big.bin", big.items);
    try src.writeFile(io, "packed.txt", "a blob a pack holds\n");
    try src.writeFile(io, "secure.txt", "a blob named at an https URI\n");
    try src.exec(io, &.{ "add", "." });
    try src.exec(io, &.{ "commit", "-q", "-m", "first" });
    const bare = try std.Io.Dir.path.join(arena, &.{ served, "repo.git" });
    // A local clone's objects are loose, as the source's are: what git
    // sends by URI, but for the one a pack is made to hold below.
    try src.exec(io, &.{ "clone", "-q", "--bare", ".", bare });
    try src.exec(io, &.{ "-C", bare, "config", "uploadpack.allowSidebandAll", "true" });
    const uri_pack = try offerByUri(gpa, io, &src, bare, served, server, "big.bin", "big", null);
    defer gpa.free(uri_pack);
    const packed_pack = try offerByUri(gpa, io, &src, bare, served, server, "packed.txt", "packed", null);
    defer gpa.free(packed_pack);
    {
        const packed_oid = try src.line(io, &.{ "rev-parse", "HEAD:packed.txt" });
        defer gpa.free(packed_oid);
        const input = try std.mem.concat(arena, u8, &.{ packed_oid, "\n" });
        const pack_base = try std.Io.Dir.path.join(arena, &.{ bare, "objects", "pack", "pack" });
        gpa.free(try src.runInput(io, &.{ "-C", bare, "pack-objects", "-q", pack_base }, input));
    }
    // A client of `http` is no client of `https`: `<protocol>:` begins
    // the URI, as git matches it.
    const secure_value = blk: {
        const oid = try src.line(io, &.{ "rev-parse", "HEAD:secure.txt" });
        defer gpa.free(oid);
        break :blk try std.mem.concat(arena, u8, &.{ oid, " ", uri_pack, " https://example.invalid/secure.pack" });
    };
    try src.exec(io, &.{ "-C", bare, "config", "--add", "uploadpack.blobPackfileUri", secure_value });
    const url = try std.mem.concat(arena, u8, &.{ "file://", bare });

    var out = testing.tmpDir(.{ .iterate = true });
    defer out.cleanup();
    const outside = try testremote.absolutePath(arena, io, out.dir);
    var sections: [2][]u8 = undefined;
    var made: usize = 0;
    defer for (sections[0..made]) |text| gpa.free(text);
    for ([_]?[]const u8{ null, helper }, [_][]const u8{ "from-git", "from-relic" }, 0..) |upload_pack, name, i| {
        const trace = try std.mem.concat(arena, u8, &.{ outside, "/", name, ".trace" });
        try env.put("GIT_TRACE_PACKET", trace);
        defer _ = env.swapRemove("GIT_TRACE_PACKET");
        var args: std.ArrayList([]const u8) = .empty;
        try args.appendSlice(arena, &.{ "-c", "fetch.uriProtocols=http", "-c", "transfer.fsckObjects=true", "clone", "-q", "--no-checkout" });
        if (upload_pack) |p| try args.appendSlice(arena, &.{ "--upload-pack", p });
        try args.appendSlice(arena, &.{ url, name });
        gpa.free(try testremote.gitInputEnv(gpa, io, out.dir, &env, args.items, "", true));
        const traced = try Io.Dir.cwd().readFileAlloc(io, trace, gpa, .unlimited);
        defer gpa.free(traced);
        sections[i] = try uriSection(gpa, traced);
        made += 1;
        const path = try std.Io.Dir.path.join(arena, &.{ outside, name });
        const packs = try packsOf(gpa, io, path);
        defer gpa.free(packs);
        try testing.expect(std.mem.find(u8, packs, uri_pack) != null);
        try testing.expect(std.mem.find(u8, packs, packed_pack) == null);
        try expect.equal(@as(usize, 2), std.mem.count(u8, packs, "\n"));
        try src.exec(io, &.{ "-C", path, "fsck", "--no-progress" });
    }
    try testing.expectEqualStrings(sections[0], sections[1]);
    try testing.expect(std.mem.find(u8, sections[1], uri_pack) != null);
    for ([_][]const u8{ "rev-list --objects --all", "for-each-ref" }) |listing| {
        var words = std.mem.tokenizeScalar(u8, listing, ' ');
        var args: std.ArrayList([]const u8) = .empty;
        while (words.next()) |word| try args.append(arena, word);
        var said: [2][]u8 = undefined;
        for ([_][]const u8{ "from-git", "from-relic" }, 0..) |name, i| {
            const path = try std.Io.Dir.path.join(arena, &.{ outside, name });
            said[i] = try src.run(io, try std.mem.concat(arena, []const u8, &.{ &.{ "-C", path }, args.items }));
        }
        defer for (said) |text| gpa.free(text);
        try testing.expectEqualStrings(said[0], said[1]);
    }
    const seen = try server.requests(gpa);
    defer gpa.free(seen);
    try expect.equal(@as(usize, 2), std.mem.count(u8, seen, try std.mem.concat(arena, u8, &.{ "-", uri_pack, ".pack" })));
    try expect.equal(@as(usize, 0), std.mem.count(u8, seen, try std.mem.concat(arena, u8, &.{ "-", packed_pack, ".pack" })));

    // relic's client from relic's upload-pack, in process for `file://`.
    {
        var config = try config_mod.Config.parseText(gpa, "[fetch]\n\turiProtocols = http\n[transfer]\n\tfsckObjects = true\n", .command);
        defer config.deinit();
        try out.dir.createDirPath(io, "relic-both");
        var dir = try out.dir.openDir(io, "relic-both", .{});
        defer dir.close(io);
        var cloned = try clone_mod.clone(gpa, io, url, dir, .{ .hooks = null, .who = who, .checkout = false, .means = .{ .programs = .{ .environ = &env }, .network = &testnet.network }, .config = &config });
        cloned.deinit(io);
        const packs = try packsOf(gpa, io, try std.Io.Dir.path.join(arena, &.{ outside, "relic-both" }));
        defer gpa.free(packs);
        try testing.expect(std.mem.find(u8, packs, uri_pack) != null);
        try expect.equal(@as(usize, 2), std.mem.count(u8, packs, "\n"));
    }

    // A client of another protocol is sent every object in the pack.
    try src.exec(io, &.{ "-C", bare, "config", "--unset", "uploadpack.blobPackfileUri", "example\\.invalid" });
    for ([_]?[]const u8{ null, helper }, [_][]const u8{ "https-git", "https-relic" }) |upload_pack, name| {
        var args: std.ArrayList([]const u8) = .empty;
        try args.appendSlice(arena, &.{ "-c", "fetch.uriProtocols=https", "clone", "-q", "--no-checkout" });
        if (upload_pack) |p| try args.appendSlice(arena, &.{ "--upload-pack", p });
        try args.appendSlice(arena, &.{ url, name });
        gpa.free(try testremote.gitInputEnv(gpa, io, out.dir, &env, args.items, "", true));
        const packs = try packsOf(gpa, io, try std.Io.Dir.path.join(arena, &.{ outside, name }));
        defer gpa.free(packs);
        try expect.equal(@as(usize, 1), std.mem.count(u8, packs, "\n"));
    }

    // A pack-objects hook is handed the protocols, and what it prints
    // before the pack is relayed as git relays it.
    {
        // As a configuration value names it: `/`, never `\\`.
        const hook = try std.mem.concat(arena, u8, &.{ served, "/hook" });
        if (builtin.target.os.tag == .windows) std.mem.replaceScalar(u8, hook, '\\', '/');
        try root.dir.writeFile(io, .{ .sub_path = "hook", .data = "#!/bin/sh\nprintf '%s\\n' \"$*\" >>\"$(dirname \"$0\")/args\"\nexec \"$@\"\n" });
        if (builtin.target.os.tag != .windows) {
            const file = try root.dir.openFile(io, "hook", .{});
            defer file.close(io);
            try file.setPermissions(io, .fromMode(0o755));
        }
        const global = try std.mem.concat(arena, u8, &.{ served, "/global.gitconfig" });
        try root.dir.writeFile(io, .{ .sub_path = "global.gitconfig", .data = try std.mem.concat(arena, u8, &.{ "[uploadpack]\n\tpackObjectsHook = ", hook, "\n" }) });
        const isolated = try arena.dupe(u8, env.get("GIT_CONFIG_GLOBAL").?);
        try env.put("GIT_CONFIG_GLOBAL", global);
        var hooked: [2][2][]u8 = undefined;
        var kept: usize = 0;
        defer for (hooked[0..kept]) |pair| for (pair) |text| gpa.free(text);
        for ([_]?[]const u8{ null, helper }, [_][]const u8{ "hook-git", "hook-relic" }) |upload_pack, name| {
            root.dir.deleteFile(io, "args") catch |err| if (err != error.FileNotFound) return err;
            const trace = try std.mem.concat(arena, u8, &.{ outside, "/", name, ".trace" });
            try env.put("GIT_TRACE_PACKET", trace);
            defer _ = env.swapRemove("GIT_TRACE_PACKET");
            var args: std.ArrayList([]const u8) = .empty;
            try args.appendSlice(arena, &.{ "-c", "fetch.uriProtocols=http", "clone", "-q", "--no-checkout" });
            if (upload_pack) |p| try args.appendSlice(arena, &.{ "--upload-pack", p });
            try args.appendSlice(arena, &.{ url, name });
            gpa.free(try testremote.gitInputEnv(gpa, io, out.dir, &env, args.items, "", true));
            const traced = try Io.Dir.cwd().readFileAlloc(io, trace, gpa, .unlimited);
            defer gpa.free(traced);
            {
                const section = try uriSection(gpa, traced);
                errdefer gpa.free(section);
                hooked[kept] = .{ try root.dir.readFileAlloc(io, "args", gpa, .unlimited), section };
                // The outer `defer` frees both from here.
                kept += 1;
            }
            const packs = try packsOf(gpa, io, try std.Io.Dir.path.join(arena, &.{ outside, name }));
            defer gpa.free(packs);
            try testing.expect(std.mem.find(u8, packs, uri_pack) != null);
        }
        // The isolated global file again, never none.
        try env.put("GIT_CONFIG_GLOBAL", isolated);
        try testing.expect(std.mem.find(u8, hooked[0][0], "--uri-protocol=http") != null);
        for (0..2) |k| try testing.expectEqualStrings(hooked[0][k], hooked[1][k]);
        try testing.expectEqualStrings(sections[0], hooked[1][1]);
    }

    // A value not of git's form: relic's pack dies in the words git's pack-objects dies in,
    // relayed as git's upload-pack relays them. git's own upload-pack is no oracle for it:
    // it starts pack-objects and then writes it the wants, and a pack-objects that dies on
    // the setting before reading them leaves git's upload-pack to die of SIGPIPE, saying
    // nothing, and its client only that the remote end hung up (git 2.56.1,
    // odb/source-files.c; probe run 47734054831 on Ubuntu, where the race went that way).
    // Wants past a pipe's buffer make it go that way every time, so the clone here asks
    // for that many: relic's server takes them all and still says why it died.
    var many: std.ArrayList(u8) = .empty;
    for (0..2000) |i| try many.print(arena, "commit refs/heads/many/{d}\ncommitter T <t@example.com> 1700000000 +0000\ndata <<END\nmany {d}\nEND\n\n", .{ i, i });
    gpa.free(try src.runInput(io, &.{ "-C", bare, "fast-import", "--quiet" }, many.items));
    try src.exec(io, &.{ "-C", bare, "config", "--add", "uploadpack.blobPackfileUri", "not a value of the form" });
    // pack-objects reads its configuration before anything else, so it dies the same each
    // time, on its standard error, with nothing to race.
    const died = try src.capture(io, &.{ "-C", bare, "pack-objects", "--stdout" });
    defer gpa.free(died.stdout);
    defer gpa.free(died.stderr);
    try testing.expect(died.code != 0);
    const death = std.mem.trimEnd(u8, died.stderr, "\n");
    try testing.expect(std.mem.startsWith(u8, death, "fatal: value of uploadpack.blobpackfileuri must be of the form"));
    try testing.expect(std.mem.findScalar(u8, death, '\n') == null);
    const expected = try std.mem.concat(arena, u8, &.{ "remote: ", death, "\nfatal: remote error: aborting due to possible repository corruption on the remote side.\n" });

    const captured = try src.capture(io, &.{ "-C", outside, "-c", "fetch.uriProtocols=http", "clone", "-q", "--no-checkout", "--upload-pack", helper, url, "bad-relic" });
    defer gpa.free(captured.stdout);
    defer gpa.free(captured.stderr);
    try testing.expect(captured.code != 0);
    // What git's client says the server told it, each line without the spaces it pads a
    // relayed line with where its standard error is no terminal.
    var told: std.ArrayList(u8) = .empty;
    defer told.deinit(gpa);
    var lines = std.mem.tokenizeScalar(u8, captured.stderr, '\n');
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "remote: ") or std.mem.startsWith(u8, line, "fatal: remote error: ")) try told.print(gpa, "{s}\n", .{std.mem.trimEnd(u8, line, " ")});
    }
    try testing.expectEqualStrings(expected, told.items);
}
