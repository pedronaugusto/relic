//! Dumb HTTP against git 2.56 (designs/relic.md §13): git's backend,
//! asked with no query string, answers as a static host would, `info/refs`
//! as the plain listing and every file as itself. Each case runs git's own
//! dumb client (`GIT_SMART_HTTP=0`) and relic's against the same server,
//! and compares what each made.

const std = @import("std");
const expect = @import("shakedown").expect;
const builtin = @import("builtin");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Environ = std.process.Environ;

const testgit = @import("git.zig");
const testremote = @import("remote.zig");
const object = @import("../object/object.zig");
const clone_mod = @import("../transport/clone.zig");
const transport = @import("../transport/transport.zig");
const fetch_mod = @import("../transport/fetch.zig");
const repo_mod = @import("../repo/repo.zig");
const fs = @import("../fs/fs.zig");
const config_mod = @import("../config/config.zig");
const testing_io = @import("io.zig");
const testnet = @import("net.zig");
const order = @import("../text.zig").order;

const who: object.Signature = .{ .name = "T", .email = "t@example.com", .when_secs = 1_700_000_000, .offset_minutes = 0 };

/// A server root holding repositories, and git's environment.
const Served = struct {
    gpa: Allocator,
    arena_state: std.heap.ArenaAllocator,
    root: testing.TmpDir,
    root_path: []const u8,
    out: testing.TmpDir,
    out_path: []const u8,
    env: Environ.Map,
    server: *testremote.HttpServer,

    fn init(gpa: Allocator, io: Io, options: testremote.HttpServer.HttpOptions) !*Served {
        const s = try gpa.create(Served);
        errdefer gpa.destroy(s);
        s.gpa = gpa;
        s.arena_state = .init(gpa);
        errdefer s.arena_state.deinit();
        const a = s.arena_state.allocator();
        s.root = testing.tmpDir(.{ .iterate = true });
        errdefer s.root.cleanup();
        s.root_path = try testremote.absolutePath(a, io, s.root.dir);
        s.out = testing.tmpDir(.{ .iterate = true });
        errdefer s.out.cleanup();
        s.out_path = try testremote.absolutePath(a, io, s.out.dir);
        s.env = try testremote.environ(gpa);
        errdefer s.env.deinit();
        try s.env.put("GIT_SMART_HTTP", "0");
        var opts = options;
        opts.static = true;
        s.server = try testremote.HttpServer.start(gpa, io, s.root.dir, opts);
        return s;
    }

    fn deinit(s: *Served) void {
        const gpa = s.gpa;
        s.server.stop();
        s.env.deinit();
        s.out.cleanup();
        s.root.cleanup();
        s.arena_state.deinit();
        gpa.destroy(s);
    }

    fn arena(s: *Served) Allocator {
        return s.arena_state.allocator();
    }

    /// git, in the output directory, under the dumb client's environment.
    fn git(s: *Served, io: Io, args: []const []const u8) ![]u8 {
        return testremote.gitInputEnv(s.arena(), io, s.out.dir, &s.env, args, "", true);
    }

    /// The same, `""` when git fails.
    fn gitOrEmpty(s: *Served, io: Io, args: []const []const u8) ![]u8 {
        return testremote.gitInputEnv(s.arena(), io, s.out.dir, &s.env, args, "", false) catch |err| switch (err) {
            error.GitFailed => "",
            else => |e| return e,
        };
    }

    /// `<root>/<name>`, a bare copy of `source`.
    fn publish(s: *Served, io: Io, source: *testgit.Repo, name: []const u8) ![]const u8 {
        const path = try std.Io.Dir.path.join(s.arena(), &.{ s.root_path, name });
        try source.exec(io, &.{ "clone", "-q", "--bare", ".", path });
        return path;
    }

    fn url(s: *Served, name: []const u8) ![]const u8 {
        return s.server.url(s.arena(), name);
    }

    /// An empty directory under the output, and its path.
    fn target(s: *Served, io: Io, name: []const u8) !struct { dir: Io.Dir, path: []const u8 } {
        try s.out.dir.createDirPath(io, name);
        return .{ .dir = try s.out.dir.openDir(io, name, .{ .iterate = true }), .path = try std.Io.Dir.path.join(s.arena(), &.{ s.out_path, name }) };
    }
};

/// What git and relic made are the same clone: refs, `HEAD`, remote and
/// branch configuration, the index and the work tree; and relic's is
/// whole.
fn expectSameClone(s: *Served, io: Io, theirs: []const u8, ours: []const u8, bare: bool) !void {
    var queries: std.ArrayList([]const []const u8) = .empty;
    try queries.appendSlice(s.arena(), &.{
        &.{ "for-each-ref", "--format=%(refname) %(objectname) %(*objectname) %(symref)" },
        &.{ "symbolic-ref", "-q", "HEAD" },
        &.{ "rev-parse", "HEAD" },
        &.{ "config", "--local", "--get-regexp", "^(remote|branch)\\." },
        &.{ "rev-parse", "--show-object-format" },
    });
    if (!bare) try queries.appendSlice(s.arena(), &.{ &.{ "ls-files", "-s" }, &.{ "status", "--porcelain" } });
    for (queries.items) |q| {
        const a = try s.gitOrEmpty(io, try std.mem.concat(s.arena(), []const u8, &.{ &.{ "-C", theirs }, q }));
        const b = try s.gitOrEmpty(io, try std.mem.concat(s.arena(), []const u8, &.{ &.{ "-C", ours }, q }));
        try testing.expectEqualStrings(a, b);
    }
    _ = try s.git(io, &.{ "-C", ours, "fsck", "--strict", "--no-dangling", "--no-progress" });
}

/// git's dumb clone and relic's of `name`, compared.
fn cloneBoth(s: *Served, io: Io, name: []const u8, tag: []const u8, git_args: []const []const u8, options: clone_mod.Options) !struct { theirs: []const u8, ours: []const u8 } {
    const arena = s.arena();
    const remote = try s.url(name);
    const theirs = try std.Io.Dir.path.join(arena, &.{ s.out_path, try std.mem.concat(arena, u8, &.{ "git-", tag }) });
    _ = try s.git(io, try std.mem.concat(arena, []const u8, &.{ &.{ "clone", "-q" }, git_args, &.{ remote, theirs } }));
    const made = try s.target(io, try std.mem.concat(arena, u8, &.{ "relic-", tag }));
    var dir = made.dir;
    defer dir.close(io);
    var opts = options;
    opts.who = who;
    opts.means = .{ .programs = .{ .environ = &s.env }, .network = &testnet.network };
    var repo = try clone_mod.clone(s.gpa, io, remote, dir, opts);
    repo.deinit(io);
    return .{ .theirs = theirs, .ours = made.path };
}

test "dumb HTTP: a clone of a repository all loose, all packed and mixed is the clone git's dumb client makes, and the refs are git's ls-remote" {
    const gpa = testing.allocator;
    const io = testing.io;
    const s = try Served.init(gpa, io, .{});
    defer s.deinit();
    var source = try testremote.historyRepo(gpa, io, 4);
    defer source.deinit();

    // All loose: a bare copy with its objects unpacked.
    const loose = try s.publish(io, &source, "loose.git");
    {
        const packs = try std.Io.Dir.path.join(s.arena(), &.{ loose, "objects", "pack" });
        _ = try s.git(io, &.{ "-C", loose, "repack", "-a", "-d", "-q" });
        const listed = try s.git(io, &.{ "-C", loose, "count-objects", "-v" });
        _ = listed;
        // Unpack every pack back into loose objects.
        var dir = try Io.Dir.cwd().openDir(io, packs, .{ .iterate = true });
        defer dir.close(io);
        var names: std.ArrayList([]const u8) = .empty;
        var it = dir.iterate();
        while (try it.next(io)) |entry| if (std.mem.endsWith(u8, entry.name, ".pack")) try names.append(s.arena(), try s.arena().dupe(u8, entry.name));
        for (names.items) |name| {
            const pack_path = try std.Io.Dir.path.join(s.arena(), &.{ packs, name });
            const bytes = try Io.Dir.cwd().readFileAlloc(io, pack_path, s.arena(), .unlimited);
            const base = name[0 .. name.len - ".pack".len];
            for ([_][]const u8{ ".pack", ".idx", ".rev" }) |ext| dir.deleteFile(io, try std.mem.concat(s.arena(), u8, &.{ base, ext })) catch |err| switch (err) {
                // Not every git writes a reverse index.
                error.FileNotFound => {},
                else => |e| return e,
            };
            _ = try testremote.gitInputEnv(s.arena(), io, s.out.dir, &s.env, &.{ "-C", loose, "unpack-objects", "-q" }, bytes, true);
        }
    }
    // All packed, the server's info files written as a static host needs.
    const packed_path = try s.publish(io, &source, "packed.git");
    _ = try s.git(io, &.{ "-C", packed_path, "repack", "-a", "-d", "-q" });
    _ = try s.git(io, &.{ "-C", packed_path, "update-server-info" });
    // Mixed: packed, then two commits more, loose.
    const mixed = try s.publish(io, &source, "mixed.git");
    _ = try s.git(io, &.{ "-C", mixed, "repack", "-a", "-d", "-q" });
    try testremote.addCommits(gpa, io, &source, 10, 2);
    try source.exec(io, &.{ "push", "-q", mixed, "HEAD:main" });

    for ([_][]const u8{ "loose.git", "packed.git", "mixed.git" }) |name| {
        const made = try cloneBoth(s, io, name, name, &.{}, .{ .means = testnet.means(null), .hooks = null, .who = who });
        try expectSameClone(s, io, made.theirs, made.ours, false);

        // The refs, as git's ls-remote lists them.
        const theirs = try s.git(io, &.{ "ls-remote", try s.url(name) });
        var session = try transport.Session.open(gpa, io, try s.url(name), .{ .service = .upload_pack }, .{ .who = who, .means = .{ .programs = .{ .environ = &s.env }, .network = &testnet.network } });
        defer session.deinit(io);
        var refs = try session.listRefs(gpa, io, &.{});
        defer refs.deinit();
        var ours: std.ArrayList(u8) = .empty;
        for (refs.refs) |ref| {
            var hex: [64]u8 = undefined;
            try ours.print(s.arena(), "{s}\t{s}\n", .{ ref.oid.hex(&hex), ref.name });
        }
        try testing.expectEqualStrings(theirs, ours.items);
    }
}

/// relic's listing of `remote`, as git's ls-remote prints one.
fn lsRemote(s: *Served, io: Io, remote: []const u8) ![]const u8 {
    var session = try transport.Session.open(s.gpa, io, remote, .{ .service = .upload_pack }, .{ .who = who, .means = .{ .programs = .{ .environ = &s.env }, .network = &testnet.network } });
    defer session.deinit(io);
    var refs = try session.listRefs(s.gpa, io, &.{});
    defer refs.deinit();
    var out: std.ArrayList(u8) = .empty;
    for (refs.refs) |ref| {
        var hex: [64]u8 = undefined;
        try out.print(s.arena(), "{s}\t{s}\n", .{ ref.oid.hex(&hex), ref.name });
    }
    return out.items;
}

test "dumb HTTP: a SHA-256 repository, a detached HEAD and a HEAD naming no listed ref clone and list as git's dumb client has them" {
    const gpa = testing.allocator;
    const io = testing.io;
    const s = try Served.init(gpa, io, .{});
    defer s.deinit();

    var sha256 = try testgit.Repo.init(gpa, io, &.{"--object-format=sha256"});
    defer sha256.deinit();
    try testremote.addCommits(gpa, io, &sha256, 0, 3);
    try sha256.exec(io, &.{ "tag", "-a", "v1", "-m", "one" });
    _ = try s.publish(io, &sha256, "sha256.git");

    var source = try testremote.historyRepo(gpa, io, 3);
    defer source.deinit();
    const detached = try s.publish(io, &source, "detached.git");
    const side = try s.git(io, &.{ "-C", detached, "rev-parse", "side" });
    _ = try s.git(io, &.{ "-C", detached, "update-ref", "--no-deref", "HEAD", std.mem.trimEnd(u8, side, "\n") });
    const nowhere = try s.publish(io, &source, "nowhere.git");
    _ = try s.git(io, &.{ "-C", nowhere, "symbolic-ref", "HEAD", "refs/heads/gone" });

    for ([_][]const u8{ "sha256.git", "detached.git", "nowhere.git" }) |name| {
        const made = try cloneBoth(s, io, name, name, &.{}, .{ .means = testnet.means(null), .hooks = null, .who = who });
        try expectSameClone(s, io, made.theirs, made.ours, false);
        const remote = try s.url(name);
        try testing.expectEqualStrings(try s.git(io, &.{ "ls-remote", remote }), try lsRemote(s, io, remote));
    }
}

test "dumb HTTP: objects borrowed through http-alternates (/, ../ and a URL) and alternates come as git's dumb client takes them, and only under http.followRedirects=true" {
    const gpa = testing.allocator;
    const io = testing.io;
    const s = try Served.init(gpa, io, .{});
    defer s.deinit();
    var source = try testremote.historyRepo(gpa, io, 3);
    defer source.deinit();
    const base = try s.publish(io, &source, "base.git");
    _ = try s.git(io, &.{ "-C", base, "repack", "-a", "-d", "-q" });
    try testremote.addCommits(gpa, io, &source, 10, 1);
    try source.exec(io, &.{ "push", "-q", base, "HEAD:main" });

    const port_url = try s.url("base.git/objects");
    const Case = struct { name: []const u8, file: []const u8, text: []const u8 };
    const cases = [_]Case{
        .{ .name = "slash.git", .file = "http-alternates", .text = "/base.git/objects\n" },
        .{ .name = "dots.git", .file = "http-alternates", .text = "../../base.git/objects\n" },
        .{ .name = "url.git", .file = "http-alternates", .text = try std.mem.concat(s.arena(), u8, &.{ port_url, "\n" }) },
        .{ .name = "plain.git", .file = "alternates", .text = "../../base.git/objects\n" },
    };
    var config = try config_mod.Config.parseText(gpa, "[http]\n\tfollowRedirects = true\n", .command);
    defer config.deinit();
    for (cases) |case| {
        const borrower = try std.Io.Dir.path.join(s.arena(), &.{ s.root_path, case.name });
        _ = try s.git(io, &.{ "clone", "-q", "--bare", "--shared", base, borrower });
        const info = try std.Io.Dir.path.join(s.arena(), &.{ borrower, "objects", "info" });
        var dir = try Io.Dir.cwd().openDir(io, info, .{});
        defer dir.close(io);
        // Relative to the objects directory, git's own reads it as well.
        try dir.writeFile(io, .{ .sub_path = "alternates", .data = "../../base.git/objects\n" });
        try dir.writeFile(io, .{ .sub_path = case.file, .data = case.text });

        const made = try cloneBoth(s, io, case.name, case.name, &.{ "-c", "http.followRedirects=true" }, .{ .means = testnet.means(null), .hooks = null, .who = who, .config = &config });
        try expectSameClone(s, io, made.theirs, made.ours, false);
    }

    // Under git's default, `initial`, neither takes an alternate.
    const refused = try std.Io.Dir.path.join(s.arena(), &.{ s.out_path, "git-refused" });
    try expect.failure(error.GitFailed, testremote.gitInputEnv(s.arena(), io, s.out.dir, &s.env, &.{ "clone", "-q", try s.url("slash.git"), refused }, "", false));
    const made = try s.target(io, "relic-refused");
    var dir = made.dir;
    defer dir.close(io);
    try expect.failure(error.ObjectMissing, clone_mod.clone(gpa, io, try s.url("slash.git"), dir, .{ .hooks = null, .who = who, .means = .{ .programs = .{ .environ = &s.env }, .network = &testnet.network } }));
}

test "dumb HTTP: a fetch takes only what is missing, as the server's log shows, and its refs are git's" {
    const gpa = testing.allocator;
    const io = testing.io;
    const s = try Served.init(gpa, io, .{});
    defer s.deinit();
    var source = try testremote.historyRepo(gpa, io, 3);
    defer source.deinit();
    const served = try s.publish(io, &source, "repo.git");
    const made = try cloneBoth(s, io, "repo.git", "repo", &.{}, .{ .means = testnet.means(null), .hooks = null, .who = who });
    const before = try s.git(io, &.{ "-C", served, "rev-parse", "main" });

    try testremote.addCommits(gpa, io, &source, 10, 2);
    try source.exec(io, &.{ "push", "-q", served, "HEAD:main" });
    _ = try s.git(io, &.{ "-C", made.theirs, "fetch", "-q", "origin" });
    const seen_before = (try s.server.requests(s.arena())).len;
    {
        var dir = try Io.Dir.cwd().openDir(io, made.ours, .{});
        defer dir.close(io);
        var repo = try repo_mod.Repository.open(gpa, io, dir, .{});
        defer repo.deinit(io);
        var fetched = try fetch_mod.fetch(gpa, io, &repo, "origin", .{ .hooks = null, .who = who, .means = .{ .programs = .{ .environ = &s.env }, .network = &testnet.network } });
        fetched.deinit();
    }
    try expectSameClone(s, io, made.theirs, made.ours, false);

    // Each object the new commits brought, asked for once, and no other.
    const new = try s.git(io, &.{ "-C", served, "rev-list", "--objects", "--no-object-names", "main", try std.mem.concat(s.arena(), u8, &.{ "^", std.mem.trimEnd(u8, before, "\n") }) });
    var wanted: std.ArrayList([]const u8) = .empty;
    var lines = std.mem.tokenizeScalar(u8, new, '\n');
    while (lines.next()) |hex| try wanted.append(s.arena(), try std.mem.concat(s.arena(), u8, &.{ "GET /repo.git/objects/", hex[0..2], "/", hex[2..], " -" }));
    order.bytes([]const u8, wanted.items);
    var asked: std.ArrayList([]const u8) = .empty;
    var log = std.mem.tokenizeScalar(u8, (try s.server.requests(s.arena()))[seen_before..], '\n');
    while (log.next()) |line| if (std.mem.find(u8, line, "/objects/") != null) try asked.append(s.arena(), line);
    order.bytes([]const u8, asked.items);
    try expect.equal(wanted.items.len, asked.items.len);
    for (wanted.items, asked.items) |w, a| try testing.expectEqualStrings(w, a);
}

test "dumb HTTP: a fetch into a shallow repository stops at its boundary, as git's does" {
    const gpa = testing.allocator;
    const io = testing.io;
    const s = try Served.init(gpa, io, .{});
    defer s.deinit();
    var source = try testremote.historyRepo(gpa, io, 3);
    defer source.deinit();
    const served = try publishLoose(s, io, &source, "repo.git");
    const below = std.mem.trimEnd(u8, try s.git(io, &.{ "-C", served, "rev-parse", "main~1" }), "\n");
    const local = try std.mem.concat(s.arena(), u8, &.{ "file://", served });
    const made = [2][]const u8{ "git-shallow", "relic-shallow" };
    for (made) |name| {
        _ = try s.git(io, &.{ "clone", "-q", "--no-tags", "--single-branch", "--depth", "1", local, name });
        _ = try s.git(io, &.{ "-C", name, "remote", "set-url", "origin", try s.url("repo.git") });
        _ = try s.git(io, &.{ "-C", name, "config", "remote.origin.tagOpt", "--no-tags" });
        // No ref says the boundary commit is here with all below it.
        for ([_][]const u8{ "refs/heads/main", "refs/remotes/origin/main" }) |ref| _ = try s.git(io, &.{ "-C", name, "update-ref", "-d", ref });
    }
    try testremote.addCommits(gpa, io, &source, 10, 1);
    try source.exec(io, &.{ "push", "-q", served, "HEAD:main" });

    _ = try s.git(io, &.{ "-C", made[0], "fetch", "-q", "origin" });
    {
        var dir = try s.out.dir.openDir(io, made[1], .{});
        defer dir.close(io);
        var repo = try repo_mod.Repository.open(gpa, io, dir, .{});
        defer repo.deinit(io);
        var fetched = try fetch_mod.fetch(gpa, io, &repo, "origin", .{ .hooks = null, .who = who, .means = .{ .programs = .{ .environ = &s.env }, .network = &testnet.network } });
        fetched.deinit();
    }
    for (made) |name| {
        try testing.expectEqualStrings("", try s.gitOrEmpty(io, &.{ "-C", name, "cat-file", "-t", below }));
        try testing.expectEqualStrings("2\n", try s.git(io, &.{ "-C", name, "rev-list", "--count", "refs/remotes/origin/main" }));
    }
    try testing.expectEqualStrings(
        try s.git(io, &.{ "-C", made[0], "rev-list", "--objects", "refs/remotes/origin/main" }),
        try s.git(io, &.{ "-C", made[1], "rev-list", "--objects", "refs/remotes/origin/main" }),
    );
}

test "dumb HTTP: a fetch that ended before an object came asks for that object the next time, and only then writes the ref" {
    const gpa = testing.allocator;
    const io = testing.io;
    const s = try Served.init(gpa, io, .{});
    defer s.deinit();
    var source = try testremote.historyRepo(gpa, io, 3);
    defer source.deinit();
    const served = try publishLoose(s, io, &source, "repo.git");
    const made = try cloneBoth(s, io, "repo.git", "repo", &.{}, .{ .means = testnet.means(null), .hooks = null, .who = who });

    try source.writeFile(io, "fresh.txt", "fresh\n");
    try source.exec(io, &.{ "add", "fresh.txt" });
    try source.exec(io, &.{ "commit", "-q", "-m", "fresh" });
    try source.exec(io, &.{ "push", "-q", served, "HEAD:main" });
    const blob = std.mem.trimEnd(u8, try s.git(io, &.{ "-C", served, "rev-parse", "main:fresh.txt" }), "\n");
    const tip = try s.git(io, &.{ "-C", served, "rev-parse", "main" });
    const before = try s.git(io, &.{ "-C", made.ours, "rev-parse", "refs/remotes/origin/main" });
    const path = try std.mem.concat(s.arena(), u8, &.{ "objects/", blob[0..2], "/", blob[2..] });
    var served_dir = try Io.Dir.cwd().openDir(io, served, .{});
    defer served_dir.close(io);
    // git's objects are read-only, and std opens what it renames for writing,
    // which Windows refuses.
    try fs.rename(io, served_dir, path, "held-back");

    var dir = try Io.Dir.cwd().openDir(io, made.ours, .{});
    defer dir.close(io);
    for ([_]bool{ false, true }) |whole| {
        if (whole) try fs.rename(io, served_dir, "held-back", path);
        var repo = try repo_mod.Repository.open(gpa, io, dir, .{});
        defer repo.deinit(io);
        const fetched = fetch_mod.fetch(gpa, io, &repo, "origin", .{ .hooks = null, .who = who, .means = .{ .programs = .{ .environ = &s.env }, .network = &testnet.network } });
        if (whole) {
            var outcome = try fetched;
            outcome.deinit();
        } else try expect.failure(error.ObjectMissing, fetched);
        try testing.expectEqualStrings(if (whole) tip else before, try s.git(io, &.{ "-C", made.ours, "rev-parse", "refs/remotes/origin/main" }));
    }
    try testing.expectEqualStrings("fresh\n", try s.git(io, &.{ "-C", made.ours, "cat-file", "blob", blob }));
    _ = try s.git(io, &.{ "-C", made.ours, "fsck", "--strict", "--no-dangling", "--no-progress" });
}

test "dumb HTTP: a host that refuses HEAD and answers other than 404 for a file it lacks is listed and fetched from, as git's dumb client does" {
    const gpa = testing.allocator;
    const io = testing.io;
    for ([_]std.http.Status{ .forbidden, .internal_server_error }) |absent| {
        const s = try Served.init(gpa, io, .{ .absent = absent });
        defer s.deinit();
        var source = try testremote.historyRepo(gpa, io, 3);
        defer source.deinit();
        const served = try s.publish(io, &source, "packed.git");
        _ = try s.git(io, &.{ "-C", served, "repack", "-a", "-d", "-q" });
        _ = try s.git(io, &.{ "-C", served, "update-server-info" });
        const remote = try s.url("packed.git");
        try testing.expectEqualStrings(try s.git(io, &.{ "ls-remote", remote }), try lsRemote(s, io, remote));

        for ([_][]const u8{ "by-git", "by-relic" }) |name| {
            _ = try s.git(io, &.{ "init", "-q", "--initial-branch=main", name });
            _ = try s.git(io, &.{ "-C", name, "remote", "add", "origin", remote });
        }
        _ = try s.git(io, &.{ "-C", "by-git", "fetch", "-q", "origin" });
        {
            var dir = try s.out.dir.openDir(io, "by-relic", .{});
            defer dir.close(io);
            var repo = try repo_mod.Repository.open(gpa, io, dir, .{});
            defer repo.deinit(io);
            var fetched = try fetch_mod.fetch(gpa, io, &repo, "origin", .{ .hooks = null, .who = who, .means = .{ .programs = .{ .environ = &s.env }, .network = &testnet.network } });
            fetched.deinit();
        }
        const refs = [_][]const u8{ "for-each-ref", "--format=%(refname) %(objectname)" };
        try testing.expectEqualStrings(try s.git(io, &([_][]const u8{ "-C", "by-git" } ++ refs)), try s.git(io, &([_][]const u8{ "-C", "by-relic" } ++ refs)));
        _ = try s.git(io, &.{ "-C", "by-relic", "fsck", "--strict", "--no-dangling", "--no-progress" });
    }
}

test "dumb HTTP: a listed pack whose index is gone or is none, and a listing or a pack that cannot be had, leave the objects to the other packs and the alternates, as git's dumb client goes on" {
    const gpa = testing.allocator;
    const io = testing.io;
    const s = try Served.init(gpa, io, .{ .absent = .forbidden, .stored_packs = true });
    defer s.deinit();
    const arena = s.arena();
    var source = try testremote.historyRepo(gpa, io, 3);
    defer source.deinit();
    const whole = try s.publish(io, &source, "whole.git");
    _ = try s.git(io, &.{ "-C", whole, "repack", "-a", "-d", "-q" });
    _ = try s.git(io, &.{ "-C", whole, "update-server-info" });
    var whole_dir = try Io.Dir.cwd().openDir(io, whole, .{});
    defer whole_dir.close(io);
    const borrowed = try whole_dir.readFileAlloc(io, "objects/info/packs", arena, .unlimited);
    const name = borrowed["P ".len..std.mem.find(u8, borrowed, ".pack").?];
    const index = try whole_dir.readFileAlloc(io, try arena.print("objects/pack/{s}.idx", .{name}), arena, .unlimited);
    const flipped = try arena.dupe(u8, index);
    flipped[flipped.len - 1] ^= 1;

    var follow = try config_mod.Config.parseText(gpa, "[http]\n\tfollowRedirects = true\n", .command);
    defer follow.deinit();
    const git_follow = [_][]const u8{ "-c", "http.followRedirects=true" };
    const options: clone_mod.Options = .{ .means = testnet.means(null), .hooks = null, .who = who, .config = &follow };

    // A pack listed before the one that holds everything: its index gone,
    // some other text, or one whose checksum is not its own.
    const stale = "pack-0000000000000000000000000000000000000000";
    for ([_]struct { tag: []const u8, index: ?[]const u8 }{
        .{ .tag = "gone", .index = null },
        .{ .tag = "text", .index = "<html>not an index</html>\n" },
        .{ .tag = "damaged", .index = flipped },
    }) |case| {
        const served = try arena.print("{s}.git", .{case.tag});
        const path = try s.publish(io, &source, served);
        _ = try s.git(io, &.{ "-C", path, "repack", "-a", "-d", "-q" });
        _ = try s.git(io, &.{ "-C", path, "update-server-info" });
        var dir = try Io.Dir.cwd().openDir(io, path, .{});
        defer dir.close(io);
        const listing = try dir.readFileAlloc(io, "objects/info/packs", arena, .unlimited);
        try dir.writeFile(io, .{ .sub_path = "objects/info/packs", .data = try arena.print("P {s}.pack\n{s}", .{ stale, listing }) });
        if (case.index) |bytes| try dir.writeFile(io, .{ .sub_path = "objects/pack/" ++ stale ++ ".idx", .data = bytes });
        const made = try cloneBoth(s, io, served, case.tag, &git_follow, options);
        try expectSameClone(s, io, made.theirs, made.ours, false);

        // With no other pack to go to, what that one failed with is why.
        if (case.index == null) continue;
        try dir.writeFile(io, .{ .sub_path = "objects/info/packs", .data = "P " ++ stale ++ ".pack\n\n" });
        try expectBothRefuse(s, io, try s.url(served), try arena.print("only-{s}", .{case.tag}), &git_follow, options, if (case.index.?.len < 100) error.TruncatedIndex else error.ChecksumMismatch);
    }

    // A repository that borrows everything: with no listing of its own to
    // be had, and with one naming a pack that is gone or damaged.
    for ([_]struct { tag: []const u8, listed: bool, pack: ?[]const u8 }{
        .{ .tag = "unlisted", .listed = false, .pack = null },
        .{ .tag = "packless", .listed = true, .pack = null },
        .{ .tag = "junk", .listed = true, .pack = "PACK but no more" },
    }) |case| {
        const served = try arena.print("{s}.git", .{case.tag});
        const path = try std.Io.Dir.path.join(arena, &.{ s.root_path, served });
        _ = try s.git(io, &.{ "clone", "-q", "--bare", "--shared", whole, path });
        _ = try s.git(io, &.{ "-C", path, "update-server-info" });
        var dir = try Io.Dir.cwd().openDir(io, path, .{});
        defer dir.close(io);
        try dir.writeFile(io, .{ .sub_path = "objects/info/alternates", .data = "../../whole.git/objects\n" });
        if (case.listed) {
            try dir.writeFile(io, .{ .sub_path = "objects/info/packs", .data = borrowed });
            try dir.writeFile(io, .{ .sub_path = try arena.print("objects/pack/{s}.idx", .{name}), .data = index });
            if (case.pack) |bytes| try dir.writeFile(io, .{ .sub_path = try arena.print("objects/pack/{s}.pack", .{name}), .data = bytes });
        } else try dir.deleteFile(io, "objects/info/packs");
        const made = try cloneBoth(s, io, served, case.tag, &git_follow, options);
        try expectSameClone(s, io, made.theirs, made.ours, false);
    }
}

test "dumb HTTP: a .gitattributes or .gitmodules in another pack than the tree that names it, or loose, clones as git's dumb client clones it, and is checked once it is here" {
    const gpa = testing.allocator;
    const io = testing.io;
    const s = try Served.init(gpa, io, .{});
    defer s.deinit();
    var source = try testremote.historyRepo(gpa, io, 2);
    defer source.deinit();
    try source.writeFile(io, ".gitattributes", "*.txt text\n");
    try source.writeFile(io, ".gitmodules", "[submodule \"lib\"]\n\tpath = lib\n\turl = ../lib\n");
    try source.exec(io, &.{ "add", "." });
    try source.exec(io, &.{ "commit", "-q", "-m", "named" });
    const two = try s.publish(io, &source, "two.git");
    _ = try s.git(io, &.{ "-C", two, "repack", "-a", "-d", "-q" });
    const loose = try publishLoose(s, io, &source, "loose.git");
    try testremote.addCommits(gpa, io, &source, 10, 1);
    for ([_][]const u8{ two, loose }) |served| {
        try source.exec(io, &.{ "push", "-q", served, "HEAD:main" });
        // The new objects alone go to a pack, whose trees name the blobs.
        const new = try s.git(io, &.{ "-C", served, "rev-list", "--objects", "--no-object-names", "main", "^main~1" });
        _ = try testremote.gitInputEnv(s.arena(), io, s.out.dir, &s.env, &.{ "-C", served, "pack-objects", "-q", try std.Io.Dir.path.join(s.arena(), &.{ served, "objects", "pack", "pack" }) }, new, true);
        _ = try s.git(io, &.{ "-C", served, "prune-packed", "-q" });
        _ = try s.git(io, &.{ "-C", served, "update-server-info" });
    }
    for ([_][]const u8{ "two.git", "loose.git" }) |name| {
        const made = try cloneBoth(s, io, name, name, &.{}, .{ .means = testnet.means(null), .hooks = null, .who = who });
        try expectSameClone(s, io, made.theirs, made.ours, false);
    }
}

test "dumb HTTP: what comes loose is checked as a pack's objects are: a tree with a .git entry and a .gitmodules whose URL is an option are refused, and refused again" {
    const gpa = testing.allocator;
    const io = testing.io;
    const s = try Served.init(gpa, io, .{});
    defer s.deinit();
    var source = try testremote.historyRepo(gpa, io, 2);
    defer source.deinit();
    for ([_]struct { name: []const u8, entry: []const u8, text: []const u8, refused: anyerror }{
        .{ .name = "dotgit.git", .entry = ".git", .text = "x\n", .refused = error.MalformedTree },
        .{ .name = "modules.git", .entry = ".gitmodules", .text = "[submodule \"lib\"]\n\tpath = lib\n\turl = -u./x\n", .refused = error.MalformedBlob },
    }) |case| {
        const served = try publishLoose(s, io, &source, case.name);
        const blob = std.mem.trimEnd(u8, try testremote.gitInputEnv(s.arena(), io, s.out.dir, &s.env, &.{ "-C", served, "hash-object", "-w", "--stdin" }, case.text, true), "\n");
        const tree = std.mem.trimEnd(u8, try testremote.gitInputEnv(s.arena(), io, s.out.dir, &s.env, &.{ "-C", served, "mktree" }, try s.arena().print("100644 blob {s}\t{s}\n", .{ blob, case.entry }), true), "\n");
        const commit = std.mem.trimEnd(u8, try s.git(io, &.{ "-C", served, "commit-tree", "-m", "odd", "-p", "main", tree }), "\n");
        _ = try s.git(io, &.{ "-C", served, "update-ref", "refs/heads/main", commit });

        const made = try s.target(io, case.name);
        var dir = made.dir;
        defer dir.close(io);
        _ = try s.git(io, &.{ "init", "-q", "--initial-branch=main", made.path });
        _ = try s.git(io, &.{ "-C", made.path, "remote", "add", "origin", try s.url(case.name) });
        for (0..2) |_| {
            var repo = try repo_mod.Repository.open(gpa, io, dir, .{});
            defer repo.deinit(io);
            try expect.failure(case.refused, fetch_mod.fetch(gpa, io, &repo, "origin", .{ .hooks = null, .who = who, .means = .{ .programs = .{ .environ = &s.env }, .network = &testnet.network } }));
            try testing.expectEqualStrings("", try s.git(io, &.{ "-C", made.path, "for-each-ref" }));
            // Nothing of it is here for the next fetch to take as had.
            try testing.expectEqualStrings("", try s.git(io, &.{ "-C", made.path, "cat-file", "--batch-all-objects", "--batch-check" }));
        }
    }
}

test "dumb HTTP: loose objects are asked for up to http.maxRequests at once, as git's dumb client asks for them" {
    const gpa = testing.allocator;
    const io = testing.io;
    const s = try Served.init(gpa, io, .{ .keep_alive = true, .static_backend = true });
    defer s.deinit();
    var source = try testremote.historyRepo(gpa, io, 8);
    defer source.deinit();
    _ = try publishLoose(s, io, &source, "repo.git");
    try s.env.put("GIT_HTTP_MAX_REQUESTS", "3");

    const arena = s.arena();
    const remote = try s.url("repo.git");
    const theirs = try std.Io.Dir.path.join(arena, &.{ s.out_path, "git-repo" });
    _ = s.server.mostAtOnce();
    _ = try s.git(io, &.{ "clone", "-q", remote, theirs });
    const git_most = s.server.mostAtOnce();
    const made = try s.target(io, "relic-repo");
    var dir = made.dir;
    defer dir.close(io);
    var repo = try clone_mod.clone(gpa, io, remote, dir, .{ .hooks = null, .who = who, .means = .{ .programs = .{ .environ = &s.env }, .network = &testnet.network } });
    repo.deinit(io);
    const ours_most = s.server.mostAtOnce();
    try expectSameClone(s, io, theirs, made.path, false);

    // git's, recorded beside relic's: both within the setting, and
    // relic's more than one where there are tasks to run them on.
    try testing.expect(git_most <= 3);
    try testing.expect(ours_most <= 3);
    if (!builtin.single_threaded) try testing.expect(ours_most >= 2);
}

/// `<root>/<name>`, a bare copy of `source` with every object loose.
fn publishLoose(s: *Served, io: Io, source: *testgit.Repo, name: []const u8) ![]const u8 {
    const path = try std.Io.Dir.path.join(s.arena(), &.{ s.root_path, name });
    _ = try s.git(io, &.{ "init", "-q", "--bare", "--initial-branch=main", path });
    _ = try s.git(io, &.{ "-C", path, "config", "receive.unpackLimit", "100000" });
    try source.exec(io, &.{ "push", "-q", "--mirror", path });
    return path;
}

/// git's dumb clone of `remote` fails, as relic's does with `expected`.
fn expectBothRefuse(s: *Served, io: Io, remote: []const u8, tag: []const u8, git_args: []const []const u8, options: clone_mod.Options, expected: anyerror) !void {
    const arena = s.arena();
    const theirs = try std.Io.Dir.path.join(arena, &.{ s.out_path, try std.mem.concat(arena, u8, &.{ "git-", tag }) });
    try expect.failure(error.GitFailed, testremote.gitInputEnv(arena, io, s.out.dir, &s.env, try std.mem.concat(arena, []const u8, &.{ &.{ "clone", "-q" }, git_args, &.{ remote, theirs } }), "", false));
    const made = try s.target(io, try std.mem.concat(arena, u8, &.{ "relic-", tag }));
    var dir = made.dir;
    defer dir.close(io);
    var opts = options;
    opts.means = .{ .programs = .{ .environ = &s.env }, .network = &testnet.network };
    try expect.failure(expected, clone_mod.clone(s.gpa, io, remote, dir, opts));
}

test "dumb HTTP: a corrupt or missing object, a depth or a date, a push and a redirect after the first request are refused as git refuses them, and an exclusion besides; a filter fetches everything, as git's" {
    const gpa = testing.allocator;
    const io = testing.io;
    const s = try Served.init(gpa, io, .{ .files = true, .redirect_objects = true });
    defer s.deinit();
    var source = try testremote.historyRepo(gpa, io, 3);
    defer source.deinit();
    const blob_out = try source.run(io, &.{ "rev-parse", "HEAD:src/a.txt" });
    defer gpa.free(blob_out);
    const other_out = try source.run(io, &.{ "rev-parse", "HEAD:docs/b.md" });
    defer gpa.free(other_out);
    const blob = std.mem.trimEnd(u8, blob_out, "\n");
    const other = std.mem.trimEnd(u8, other_out, "\n");
    const fan = try std.mem.concat(s.arena(), u8, &.{ "objects/", blob[0..2], "/", blob[2..] });

    // A loose file that inflates to another object.
    const corrupt = try publishLoose(s, io, &source, "corrupt.git");
    {
        var dir = try Io.Dir.cwd().openDir(io, corrupt, .{});
        defer dir.close(io);
        const misnamed = try dir.readFileAlloc(io, try std.mem.concat(s.arena(), u8, &.{ "objects/", other[0..2], "/", other[2..] }), s.arena(), .unlimited);
        try dir.deleteFile(io, fan);
        try dir.writeFile(io, .{ .sub_path = fan, .data = misnamed });
    }
    // An object nowhere.
    const missing = try publishLoose(s, io, &source, "missing.git");
    {
        var dir = try Io.Dir.cwd().openDir(io, missing, .{});
        defer dir.close(io);
        try dir.deleteFile(io, fan);
    }
    const whole = try publishLoose(s, io, &source, "whole.git");
    _ = whole;

    // Followed only where every redirect is.
    try expectBothRefuse(s, io, try s.url("whole.git"), "initial", &.{}, .{ .means = testnet.means(null), .hooks = null, .who = who }, error.HttpStatus);
    var follow = try config_mod.Config.parseText(gpa, "[http]\n\tfollowRedirects = true\n", .command);
    defer follow.deinit();
    const git_follow = [_][]const u8{ "-c", "http.followRedirects=true" };
    {
        const made = try cloneBoth(s, io, "whole.git", "followed", &git_follow, .{ .means = testnet.means(null), .hooks = null, .who = who, .config = &follow });
        try expectSameClone(s, io, made.theirs, made.ours, false);
    }
    try expectBothRefuse(s, io, try s.url("corrupt.git"), "corrupt", &git_follow, .{ .means = testnet.means(null), .hooks = null, .who = who, .config = &follow }, error.CorruptObject);
    try expectBothRefuse(s, io, try s.url("missing.git"), "missing", &git_follow, .{ .means = testnet.means(null), .hooks = null, .who = who, .config = &follow }, error.ObjectMissing);
    try expectBothRefuse(s, io, try s.url("whole.git"), "depth", &(git_follow ++ [_][]const u8{ "--depth", "1" }), .{ .means = testnet.means(null), .hooks = null, .who = who, .config = &follow, .depth = 1 }, error.DumbHttpShallow);
    try expectBothRefuse(s, io, try s.url("whole.git"), "since", &(git_follow ++ [_][]const u8{"--shallow-since=2000-01-01"}), .{ .means = testnet.means(null), .hooks = null, .who = who, .config = &follow, .shallow_since = .fromNanoseconds(946_684_800 * std.time.ns_per_s) }, error.DumbHttpShallow);

    // An exclusion, which git's `fetch_dumb` drops without a word
    // (remote-curl.c:1175), handing back a whole clone: relic refuses it,
    // a deliberate difference.
    {
        const theirs = try std.Io.Dir.path.join(s.arena(), &.{ s.out_path, "git-exclude" });
        _ = try s.git(io, &(git_follow ++ [_][]const u8{ "clone", "-q", "--shallow-exclude=side", try s.url("whole.git"), theirs }));
        try testing.expectEqualStrings("false\n", try s.git(io, &.{ "-C", theirs, "rev-parse", "--is-shallow-repository" }));
        const made = try s.target(io, "relic-exclude");
        var dir = made.dir;
        defer dir.close(io);
        try expect.failure(error.DumbHttpShallow, clone_mod.clone(gpa, io, try s.url("whole.git"), dir, .{ .hooks = null, .who = who, .config = &follow, .shallow_exclude = &.{"side"}, .means = .{ .programs = .{ .environ = &s.env }, .network = &testnet.network } }));
    }

    // A filter is never read: everything comes, and what each records of
    // it is git's.
    {
        const made = try cloneBoth(s, io, "whole.git", "filter", &(git_follow ++ [_][]const u8{"--filter=blob:none"}), .{ .means = testnet.means(null), .hooks = null, .who = who, .config = &follow, .filter = "blob:none" });
        try expectSameClone(s, io, made.theirs, made.ours, false);
    }

    // A push goes nowhere: git's needs WebDAV.
    try expect.failure(error.DumbHttpPushUnsupported, transport.Session.open(gpa, io, try s.url("whole.git"), .{ .service = .receive_pack }, .{ .who = who, .means = testnet.means(.{ .environ = &s.env }) }));
}

test "dumb HTTP: objects redirected to another host come from there, each asked for where the repository is, with its credential, as git's dumb client asks" {
    const gpa = testing.allocator;
    const io = testing.io;
    var source = try testremote.historyRepo(gpa, io, 3);
    defer source.deinit();
    // The host the objects moved to has them under `/files/` alone.
    const objects = try Served.init(gpa, io, .{ .files = true });
    defer objects.deinit();
    {
        var dir = try Io.Dir.cwd().openDir(io, try publishLoose(objects, io, &source, "repo.git"), .{});
        defer dir.close(io);
        try dir.deleteFile(io, "HEAD");
    }
    const elsewhere = try gpa.print("http://127.0.0.1:{d}", .{objects.server.port});
    defer gpa.free(elsewhere);
    var follow = try config_mod.Config.parseText(gpa, "[http]\n\tfollowRedirects = true\n", .command);
    defer follow.deinit();
    {
        const s = try Served.init(gpa, io, .{ .redirect_objects = true, .redirect_to = elsewhere });
        defer s.deinit();
        _ = try publishLoose(s, io, &source, "repo.git");
        const made = try cloneBoth(s, io, "repo.git", "elsewhere", &.{ "-c", "http.followRedirects=true" }, .{ .means = testnet.means(null), .hooks = null, .who = who, .config = &follow });
        try expectSameClone(s, io, made.theirs, made.ours, false);
    }
    const s = try Served.init(gpa, io, .{ .redirect_objects = true, .redirect_to = elsewhere, .basic_auth = .{ .user = "ada", .password = "secret" } });
    defer s.deinit();
    _ = try publishLoose(s, io, &source, "repo.git");
    const seen_before = (try objects.server.requests(objects.arena())).len;
    const made = try s.target(io, "with-credential");
    var dir = made.dir;
    defer dir.close(io);
    const remote = try s.arena().print("http://ada:secret@127.0.0.1:{d}/repo.git", .{s.server.port});
    var repo = try clone_mod.clone(gpa, io, remote, dir, .{ .hooks = null, .who = who, .config = &follow, .means = .{ .programs = .{ .environ = &s.env }, .network = &testnet.network } });
    repo.deinit(io);
    // The repository's host is shown the credential with every object asked
    // for, the other host never.
    var asked: usize = 0;
    var here = std.mem.tokenizeScalar(u8, try s.server.requests(s.arena()), '\n');
    while (here.next()) |line| if (std.mem.find(u8, line, "/objects/") != null) {
        asked += 1;
        try testing.expect(std.mem.endsWith(u8, line, " auth"));
    };
    try testing.expect(asked > 1);
    const there = (try objects.server.requests(objects.arena()))[seen_before..];
    try testing.expect(there.len != 0);
    try testing.expect(std.mem.find(u8, there, " auth") == null);
}

test "dumb HTTP: a cancel that stops any read of an answer or of the cookie file is Canceled, not a broken or corrupt download" {
    const gpa = testing.allocator;
    const io = testing.io;
    const s = try Served.init(gpa, io, .{ .keep_alive = true });
    defer s.deinit();
    var source = try testremote.historyRepo(gpa, io, 3);
    defer source.deinit();
    // A blob that does not compress, so its object's body takes reads of
    // its own past the answer's head.
    const big = try s.arena().alloc(u8, 256 * 1024);
    var prng: std.Random.DefaultPrng = .init(1);
    prng.random().bytes(big);
    try source.writeFile(io, "big.bin", big);
    try source.exec(io, &.{ "add", "big.bin" });
    try source.exec(io, &.{ "commit", "-q", "-m", "big" });
    // Loose objects, and a pack found through its index.
    _ = try publishLoose(s, io, &source, "loose.git");
    const packed_path = try s.publish(io, &source, "packed.git");
    _ = try s.git(io, &.{ "-C", packed_path, "repack", "-a", "-d", "-q" });
    _ = try s.git(io, &.{ "-C", packed_path, "update-server-info" });
    try s.out.dir.writeFile(io, .{ .sub_path = "cookies", .data = "127.0.0.1\tFALSE\t/\tFALSE\t0\tsession\tone\n" });
    const cookies = try config_mod.escapeValue(s.arena(), try std.Io.Dir.path.join(s.arena(), &.{ s.out_path, "cookies" }));
    var config = try config_mod.Config.parseText(gpa, try std.mem.concat(s.arena(), u8, &.{ "[http]\n\tcookieFile = ", cookies, "\n" }), .local);
    defer config.deinit();

    const Clone = struct {
        s: *Served,
        name: []const u8,
        runs: u32 = 0,
        pub fn run(c: *@This(), run_io: Io) !void {
            c.runs += 1;
            const made = try c.s.target(io, try c.s.arena().print("{s}-{d}", .{ c.name, c.runs }));
            var dir = made.dir;
            defer dir.close(io);
            var repo = try clone_mod.clone(gpa, run_io, try c.s.url(c.name), dir, .{ .hooks = null, .who = who, .means = .{ .programs = .{ .environ = &c.s.env }, .network = &testnet.network } });
            repo.deinit(run_io);
        }
    };
    // No task beside the clone's own: a cancel lands where the clone's
    // task would be canceled, never in a request begun early, which only
    // the clone cancels.
    var alone: Io.Threaded = .init(gpa, .{ .concurrent_limit = .nothing });
    defer alone.deinit();
    for ([_][]const u8{ "loose.git", "packed.git" }) |name| {
        var clone: Clone = .{ .s = s, .name = name };
        try testing_io.eachCallCanceled(gpa, alone.io(), &clone, .net_read);
    }
    const List = struct {
        s: *Served,
        config: *const config_mod.Config,
        pub fn run(l: *const @This(), run_io: Io) !void {
            var session = try transport.Session.open(gpa, run_io, try l.s.url("packed.git"), .{ .service = .upload_pack }, .{ .who = who, .config = l.config, .means = .{ .programs = .{ .environ = &l.s.env }, .network = &testnet.network } });
            defer session.deinit(run_io);
            var refs = try session.listRefs(gpa, run_io, &.{});
            refs.deinit();
        }
    };
    const list: List = .{ .s = s, .config = &config };
    try testing_io.eachCallCanceled(gpa, io, &list, .fileReadPositional);
    try testing_io.eachCallCanceled(gpa, io, &list, .net_read);
}
