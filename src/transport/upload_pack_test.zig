//! relic's upload-pack held to git's: real git clones and fetches from it —
//! handed it as `--upload-pack` — and what it ends with is compared with
//! what it ends with from its own upload-pack, full, shallow by depth, date
//! and ref, deepened and unshallowed, and filtered, in protocol v2 and v0;
//! and relic fetches from it in process for a `file://` remote.

const config_mod = @import("../config/config.zig");
const std = @import("std");
const expect = @import("shakedown").expect;
const suite = @import("../testing/helpers.zig");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const testing = std.testing;

const object = @import("../object/object.zig");
const hash = @import("../hash/hash.zig");
const repo_mod = @import("../repo/repo.zig");
const clone_mod = @import("clone.zig");
const fetch_mod = @import("fetch.zig");
const push_mod = @import("push.zig");
const connection = @import("../wire.zig").connection;
const warning = @import("../report.zig").warning;
const testgit = @import("../testing/git.zig");
const testremote = @import("../testing/remote.zig");
const local = @import("local.zig");
const upload_pack_mod = @import("upload_pack.zig");
const transport = @import("transport.zig");
const pkt_line = @import("../codec.zig").pkt_line;
const protocol = @import("../wire.zig").protocol;
const program = @import("../process.zig").program;
const testnet = @import("../testing/net.zig");
const order = @import("../text.zig").order;
const shakedown = @import("shakedown");

const test_who: object.Signature = .{ .name = "F", .email = "f@example.com", .when_secs = 1, .offset_minutes = 0 };

const sparse_spec = "/file\n/dir/\n!/dir/deep/\n";

/// Eight commits a day apart on `main`, a branch, a lightweight and an
/// annotated tag, a file large enough for `blob:limit`, and filters
/// allowed: `<root>/repo.git`.
fn served(gpa: Allocator, io: Io, root: Io.Dir) ![]u8 {
    const root_path = try testremote.absolutePath(gpa, io, root);
    defer gpa.free(root_path);
    const bare = try gpa.print("{s}/repo.git", .{root_path});
    errdefer gpa.free(bare);
    var maker = try testgit.Repo.init(gpa, io, &.{});
    defer maker.deinit();
    try maker.exec(io, &.{ "init", "-q", "--bare", "-b", "main", bare });
    var stream: std.ArrayList(u8) = .empty;
    defer stream.deinit(gpa);
    const day = 86400;
    var big: std.ArrayList(u8) = .empty;
    defer big.deinit(gpa);
    for (0..300) |i| try big.print(gpa, "a line of a file larger than a kilobyte, {d}\n", .{i});
    for (1..9) |mark| {
        try stream.print(gpa, "commit refs/heads/main\nmark :{d}\ncommitter C <c@example.com> {d} +0000\ndata 2\n{d}\n", .{ mark, 1_600_000_000 + mark * day, mark });
        if (mark > 1) try stream.print(gpa, "from :{d}\n", .{mark - 1});
        try stream.print(gpa, "M 100644 inline file\ndata 2\n{d}\n", .{mark});
        try stream.print(gpa, "M 100644 inline dir/deep/note\ndata 2\n{d}\n", .{mark});
        if (mark == 3) try stream.print(gpa, "M 100644 inline big\ndata {d}\n{s}\n", .{ big.items.len, big.items });
        // Sparse patterns for `sparse:oid=`: a file, and a directory with
        // a part taken back out.
        if (mark == 1) try stream.print(gpa, "M 100644 inline spec\ndata {d}\n{s}\n", .{ sparse_spec.len, sparse_spec });
        try stream.appendSlice(gpa, "\n");
    }
    try stream.print(gpa, "commit refs/heads/side\nmark :20\ncommitter C <c@example.com> {d} +0000\ndata 5\nside\nfrom :4\nM 100644 inline side\ndata 5\nside\n\n", .{1_600_000_000 + 20 * day});
    try stream.appendSlice(gpa, "reset refs/tags/light\nfrom :2\n\n");
    try stream.print(gpa, "tag v6\nfrom :6\ntagger T <t@example.com> {d} +0000\ndata 3\nv6\n\n", .{1_600_000_000 + 30 * day});
    try stream.appendSlice(gpa, "done\n");
    var dir = try Io.Dir.cwd().openDir(io, bare, .{});
    defer dir.close(io);
    const out = try testremote.gitInput(gpa, io, dir, &.{ "fast-import", "--quiet", "--done" }, stream.items);
    gpa.free(out);
    try maker.exec(io, &.{ "--git-dir", bare, "config", "uploadpack.allowFilter", "true" });
    return bare;
}

fn git(gpa: Allocator, io: Io, dir: Io.Dir, env: *const std.process.Environ.Map, args: []const []const u8) ![]u8 {
    return testremote.gitInputEnv(gpa, io, dir, env, args, "", true);
}

/// What two clones are compared on: every ref, the boundary, every object
/// git can find and every one it is promised, and git's own check.
fn expectSame(gpa: Allocator, io: Io, env: *const std.process.Environ.Map, a: Io.Dir, b: Io.Dir) !void {
    for ([_][]const []const u8{
        &.{ "for-each-ref", "--format=%(refname) %(objectname) %(symref)" },
        &.{ "rev-list", "--objects", "--missing=print", "--all" },
    }) |args| {
        const theirs = try git(gpa, io, a, env, args);
        defer gpa.free(theirs);
        const ours = try git(gpa, io, b, env, args);
        defer gpa.free(ours);
        const sorted_theirs = try sortLines(gpa, theirs);
        defer gpa.free(sorted_theirs);
        const sorted_ours = try sortLines(gpa, ours);
        defer gpa.free(sorted_ours);
        try testing.expectEqualStrings(sorted_theirs, sorted_ours);
    }
    // Shallow or not is whether the file is there: neither side has it alone.
    for ([_][]const u8{ ".git/shallow", "shallow" }) |name| {
        var sides: [2]?[]u8 = @splat(null);
        defer for (sides) |side| if (side) |text| gpa.free(text);
        for ([_]Io.Dir{ a, b }, &sides) |dir, *side| side.* = dir.readFileAlloc(io, name, gpa, .unlimited) catch |err| switch (err) {
            error.FileNotFound => null,
            else => |e| return e,
        };
        try testing.expectEqualStrings(sides[0] orelse "(not shallow)", sides[1] orelse "(not shallow)");
    }
    const checked = try git(gpa, io, b, env, &.{ "fsck", "--no-dangling" });
    gpa.free(checked);
}

fn sortLines(gpa: Allocator, text: []const u8) ![]u8 {
    var lines: std.ArrayList([]const u8) = .empty;
    defer lines.deinit(gpa);
    var it = std.mem.tokenizeScalar(u8, text, '\n');
    while (it.next()) |line| try lines.append(gpa, line);
    order.bytes([]const u8, lines.items);
    return std.mem.join(gpa, "\n", lines.items);
}

/// One request a server that keeps nothing between requests is asked, as
/// git's and as relic's answer it.
const Request = struct {
    remote_path: []const u8,
    version: protocol.Version,
    text: []const u8,
    options: upload_pack_mod.Options = .{ .programs = null },

    /// relic's answer into `out`, the repository opened for it alone.
    fn ours(r: Request, gpa: Allocator, io: Io, out: *Io.Writer) !void {
        var remote = try local.Remote.open(gpa, io, r.remote_path, .{});
        defer remote.deinit(io);
        var options = r.options;
        options.stateless = true;
        var server: upload_pack_mod.Server = try .init(gpa, io, &remote, r.version, options);
        var fixed: Io.Reader = .fixed(r.text);
        var buffer: [pkt_line.max_line]u8 = undefined;
        var in = fixed.limited(.unlimited, &buffer);
        try server.serveRequest(out, &in.interface);
    }

    /// git's answer, the caller's; `error.GitFailed` when it dies on it.
    fn theirs(r: Request, gpa: Allocator, io: Io) ![]u8 {
        var env = try testremote.environ(gpa);
        defer env.deinit();
        if (r.version == .v2) try env.put("GIT_PROTOCOL", "version=2");
        return testremote.gitInputEnv(gpa, io, Io.Dir.cwd(), &env, &.{ "upload-pack", "--stateless-rpc", r.remote_path }, r.text, false);
    }
};

/// A fetch of `want` in `version`, `lines` between the want and the `done`;
/// `caps` are what a v0 client asks for.
fn fetchRequest(w: *Io.Writer, version: protocol.Version, want: []const u8, caps: []const u8, lines: []const []const u8) !void {
    if (version == .v2) {
        try pkt_line.write(w, "command=fetch\n");
        try pkt_line.delim(w);
        try pkt_line.print(w, "want {s}\n", .{want});
        for (lines) |line| try pkt_line.print(w, "{s}\n", .{line});
        try pkt_line.write(w, "done\n");
        return pkt_line.flush(w);
    }
    try pkt_line.print(w, "want {s}{s}\n", .{ want, caps });
    for (lines) |line| try pkt_line.print(w, "{s}\n", .{line});
    try pkt_line.flush(w);
    try pkt_line.write(w, "done\n");
}

/// What `rev` names in the repository at `path`, the caller's.
fn revParse(gpa: Allocator, io: Io, path: []const u8, rev: []const u8) ![]u8 {
    const said = try testremote.gitInput(gpa, io, Io.Dir.cwd(), &.{ "--git-dir", path, "rev-parse", rev }, "");
    defer gpa.free(said);
    return gpa.dupe(u8, std.mem.trimEnd(u8, said, "\n"));
}

test "a depth is one git's upload-pack takes, a positive int, in v2 and v0, relative or not" {
    const gpa = testing.allocator;
    const io = testing.io;
    var root = testing.tmpDir(.{ .iterate = true });
    defer root.cleanup();
    const bare = try served(gpa, io, root.dir);
    defer gpa.free(bare);
    const tip = try revParse(gpa, io, bare, "main");
    defer gpa.free(tip);
    // git reads a depth with `strtol` and cuts it to an `int`. Where a C
    // `long` has 32 bits, as on Windows, one past an `int` stops at
    // 2147483647 and is taken; with 64 bits the cut leaves these below zero.
    // relic refuses them everywhere.
    const past_int_taken = @bitSizeOf(c_long) == 32;
    const Case = struct { depth: []const u8, taken: bool, git_takes: ?bool = null };
    for ([_]Case{
        .{ .depth = "deepen 4294967295", .taken = false, .git_takes = past_int_taken },
        .{ .depth = "deepen 2147483648", .taken = false, .git_takes = past_int_taken },
        .{ .depth = "deepen 0", .taken = false },
        .{ .depth = "deepen -1", .taken = false },
        .{ .depth = "deepen 2147483647", .taken = true },
        .{ .depth = "deepen 2147483646", .taken = true },
    }) |case| for ([_]protocol.Version{ .v2, .v0 }) |version| for ([_]bool{ false, true }) |relative| {
        errdefer std.debug.print("{s}, relative {}, in {t}\n", .{ case.depth, relative, version });
        var text: Io.Writer.Allocating = .init(gpa);
        defer text.deinit();
        // v2 says it in a line, v0 among the capabilities.
        const lines: []const []const u8 = if (relative and version == .v2) &.{ case.depth, "deepen-relative" } else &.{case.depth};
        try fetchRequest(&text.writer, version, tip, if (relative) " side-band-64k deepen-relative" else " side-band-64k", lines);
        const request: Request = .{ .remote_path = bare, .version = version, .text = text.written() };
        var out: Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        if (case.git_takes orelse case.taken) {
            gpa.free(try request.theirs(gpa, io));
        } else try expect.failure(error.GitFailed, request.theirs(gpa, io));
        if (case.taken) {
            try request.ours(gpa, io, &out.writer);
        } else try expect.failure(error.ProtocolError, request.ours(gpa, io, &out.writer));
    };
}

test "git clones from relic's upload-pack what it clones from its own, in v2 and v0, whole, shallow and filtered" {
    const gpa = testing.allocator;
    const io = testing.io;
    const shell_helper = try gpa.dupe(u8, suite.path(.upload_pack_helper));
    defer gpa.free(shell_helper);
    if (builtin.target.os.tag == .windows) std.mem.replaceScalar(u8, shell_helper, '\\', '/');
    // git before 2.43 cannot walk what a combine: filter with object:type=
    // left.
    var root = testing.tmpDir(.{ .iterate = true });
    defer root.cleanup();
    const bare = try served(gpa, io, root.dir);
    defer gpa.free(bare);
    const url = try gpa.print("file://{s}", .{bare});
    defer gpa.free(url);
    var env = try testremote.environ(gpa);
    defer env.deinit();

    const day = 86400;
    var since_buf: [64]u8 = undefined;
    const since = try std.mem.print(&since_buf, "--shallow-since={d}", .{1_600_000_000 + 5 * day + 1});
    const cases = [_][]const []const u8{
        &.{},
        &.{"--depth=1"},
        &.{"--depth=3"},
        &.{ "--depth=2", "--no-single-branch" },
        &.{since},
        &.{"--shallow-exclude=light"},
        &.{"--filter=blob:none"},
        &.{"--filter=blob:limit=1k"},
        &.{"--filter=tree:1"},
        &.{ "--filter=blob:none", "--depth=2" },
        &.{"--filter=sparse:oid=main:spec"},
        &.{"--filter=sparse:oid=main~3^{tree}:spec"},
        &.{"--filter=combine:blob:none+tree:2"},
        &.{"--filter=combine:blob:limit=1k+tree:3"},
        &.{"--filter=combine:tree:3+blob:limit=1k"},
        &.{"--filter=combine:sparse:oid=main%3Aspec+tree:2"},
        &.{"--filter=combine:object:type=tree+tree:2"},
        &.{"--filter=blob:limit=2"},
        &.{"--filter=tree:0"},
        &.{"--filter=tree:2"},
        &.{"--filter=object:type=tree"},
        &.{"--filter=object:type=commit"},
        &.{"--filter=combine:tree:2+sparse:oid=main%3Aspec"},
        &.{"--filter=object:type=blob"},
    };
    for ([_][]const u8{ "2", "0" }) |version| for (cases) |extra| {
        var tmp = testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        for ([_]?[]const u8{ null, shell_helper }, [_][]const u8{ "by-git", "by-relic" }) |upload_pack, name| {
            var args: std.ArrayList([]const u8) = .empty;
            defer args.deinit(gpa);
            const version_setting = try gpa.print("protocol.version={s}", .{version});
            defer gpa.free(version_setting);
            try args.appendSlice(gpa, &.{ "-c", version_setting, "clone", "-q", "--no-checkout" });
            if (upload_pack) |p| try args.appendSlice(gpa, &.{ "--upload-pack", p });
            try args.appendSlice(gpa, extra);
            try args.appendSlice(gpa, &.{ url, name });
            const out = git(gpa, io, tmp.dir, &env, args.items) catch |err| {
                for (extra) |arg| std.debug.print("{s} ", .{arg});
                std.debug.print("in protocol v{s}, cloned by {s}\n", .{ version, name });
                return err;
            };
            gpa.free(out);
        }
        var a = try tmp.dir.openDir(io, "by-git", .{});
        defer a.close(io);
        var b = try tmp.dir.openDir(io, "by-relic", .{});
        defer b.close(io);
        expectSame(gpa, io, &env, a, b) catch |err| {
            for (extra) |arg| std.debug.print("{s} ", .{arg});
            std.debug.print("in protocol v{s}\n", .{version});
            return err;
        };
    };
}

/// A bare repository whose `main` is `commits` commits long, a day apart,
/// and whose `apart` is one commit of a history of its own, each object
/// loose.
fn longHistory(gpa: Allocator, io: Io, commits: usize) !testgit.Repo {
    var repo = try testgit.Repo.init(gpa, io, &.{"--bare"});
    errdefer repo.deinit();
    var stream: std.ArrayList(u8) = .empty;
    defer stream.deinit(gpa);
    for (1..commits + 1) |mark| {
        try stream.print(gpa, "commit refs/heads/main\nmark :{d}\ncommitter C <c@example.com> {d} +0000\ndata 0\n", .{ mark, 1_600_000_000 + mark * 86400 });
        if (mark > 1) try stream.print(gpa, "from :{d}\n", .{mark - 1});
        try stream.print(gpa, "M 100644 inline file\ndata 4\n{d:0>4}\n\n", .{mark});
    }
    try stream.print(gpa, "commit refs/heads/apart\ncommitter C <c@example.com> {d} +0000\ndata 0\nM 100644 inline file\ndata 5\napart\n\n", .{1_600_000_000 + commits * 86400});
    try stream.appendSlice(gpa, "done\n");
    const out = try testremote.gitInput(gpa, io, repo.dir, &.{ "-c", "fastimport.unpackLimit=100000", "fast-import", "--quiet", "--done" }, stream.items);
    gpa.free(out);
    return repo;
}

test "whether the server is ready is answered as git answers it, and reads each commit once however many haves it does not have" {
    const gpa = testing.allocator;
    const io = testing.io;
    const commits = 60;
    var source = try longHistory(gpa, io, commits);
    defer source.deinit();
    const path = try source.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(path);
    const tip = try revParse(gpa, io, path, "main");
    defer gpa.free(tip);
    const below = try revParse(gpa, io, path, "main~1");
    defer gpa.free(below);
    const first = try revParse(gpa, io, path, std.fmt.comptimePrint("main~{d}", .{commits - 1}));
    defer gpa.free(first);
    const apart = try revParse(gpa, io, path, "apart");
    defer gpa.free(apart);

    // Two wants that reach the common commit; then one that never does,
    // so the server is never ready.
    for ([_][]const u8{ below, apart }) |other| {
        var opened: [2]u64 = undefined;
        for ([_]usize{ 1, 100 }, &opened) |unknown, *count| {
            var text: Io.Writer.Allocating = .init(gpa);
            defer text.deinit();
            const w = &text.writer;
            try pkt_line.print(w, "want {s} multi_ack_detailed side-band-64k\n", .{tip});
            try pkt_line.print(w, "want {s}\n", .{other});
            try pkt_line.flush(w);
            try pkt_line.print(w, "have {s}\n", .{first});
            for (1..unknown + 1) |i| try pkt_line.print(w, "have {x:0>40}\n", .{i});
            try pkt_line.flush(w);
            const request: Request = .{ .remote_path = path, .version = .v0, .text = text.written() };
            const theirs = try request.theirs(gpa, io);
            defer gpa.free(theirs);
            var ours: Io.Writer.Allocating = .init(gpa);
            defer ours.deinit();
            const faults = try shakedown.FaultIo.init(gpa, io, .{});
            defer faults.deinit();
            try request.ours(gpa, faults.io(), &ours.writer);
            count.* = faults.count(.dirOpenFile);
            try testing.expectEqualStrings(theirs, ours.written());
            try expect.equal(!std.mem.eql(u8, other, apart), std.mem.find(u8, theirs, " ready\n") != null);
        }
        // A have not here is looked for and no more. Reading the history
        // again for each would open sixty and more.
        try testing.expect(opened[1] <= opened[0] + 10 * 99);
    }
}

test "a v0 want a ref has moved past since it was advertised is taken over HTTP and refused over a pipe, as git's upload-pack does" {
    const gpa = testing.allocator;
    const io = testing.io;
    var root = testing.tmpDir(.{ .iterate = true });
    defer root.cleanup();
    const bare = try served(gpa, io, root.dir);
    defer gpa.free(bare);
    var env = try testremote.environ(gpa);
    defer env.deinit();
    const new = try revParse(gpa, io, bare, "main");
    defer gpa.free(new);
    const old = try revParse(gpa, io, bare, "main~1");
    defer gpa.free(old);
    const old_tag = try revParse(gpa, io, bare, "v6");
    defer gpa.free(old_tag);
    const said = try git(gpa, io, root.dir, &env, &.{ "--git-dir", bare, "commit-tree", "-m", "of no ref", "main^{tree}" });
    defer gpa.free(said);
    const unnamed = std.mem.trimEnd(u8, said, "\n");

    // The client reads the refs, and then they move.
    gpa.free(try git(gpa, io, root.dir, &env, &.{ "--git-dir", bare, "update-ref", "refs/heads/main", old }));
    {
        var remote = try local.Remote.open(gpa, io, bare, .{});
        defer remote.deinit(io);
        var server: upload_pack_mod.Server = try .init(gpa, io, &remote, .v0, .{ .stateless = true, .programs = null });
        var advertised: Io.Writer.Allocating = .init(gpa);
        defer advertised.deinit();
        try server.advertise(&advertised.writer);
        for ([_][]const u8{ old, old_tag }) |oid| try testing.expect(std.mem.find(u8, advertised.written(), oid) != null);
    }
    gpa.free(try git(gpa, io, root.dir, &env, &.{ "--git-dir", bare, "update-ref", "refs/heads/main", new }));
    gpa.free(try git(gpa, io, root.dir, &env, &.{ "--git-dir", bare, "tag", "-d", "v6" }));

    const Case = struct { want: []const u8, taken: bool };
    for ([_]Case{
        .{ .want = old, .taken = true },
        .{ .want = old_tag, .taken = true },
        .{ .want = unnamed, .taken = false },
        .{ .want = "1111111111111111111111111111111111111111", .taken = false },
    }) |case| {
        errdefer std.debug.print("want {s}\n", .{case.want});
        var text: Io.Writer.Allocating = .init(gpa);
        defer text.deinit();
        try fetchRequest(&text.writer, .v0, case.want, " side-band-64k", &.{});
        const request: Request = .{ .remote_path = bare, .version = .v0, .text = text.written() };
        var out: Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        if (case.taken) {
            const theirs = try request.theirs(gpa, io);
            defer gpa.free(theirs);
            try request.ours(gpa, io, &out.writer);
            for ([_][]const u8{ theirs, out.written() }) |answer| try testing.expect(std.mem.find(u8, answer, "\x01PACK") != null);
        } else {
            try expect.failure(error.GitFailed, request.theirs(gpa, io));
            try expect.failure(error.NotOurRef, request.ours(gpa, io, &out.writer));
        }

        // Over a pipe the refs are those this server just sent.
        try expect.failure(error.GitFailed, testremote.gitInputEnv(gpa, io, root.dir, &env, &.{ "upload-pack", bare }, text.written(), false));
        var remote = try local.Remote.open(gpa, io, bare, .{});
        defer remote.deinit(io);
        var server: upload_pack_mod.Server = try .init(gpa, io, &remote, .v0, .{ .programs = null });
        var fixed: Io.Reader = .fixed(text.written());
        var buffer: [pkt_line.max_line]u8 = undefined;
        var in = fixed.limited(.unlimited, &buffer);
        out.clearRetainingCapacity();
        try expect.failure(error.NotOurRef, server.serve(&out.writer, &in.interface));
    }
}

test "the v0 wants the refs reach are found by one walk of the history, however many there are" {
    const gpa = testing.allocator;
    const io = testing.io;
    var source = try longHistory(gpa, io, 160);
    defer source.deinit();
    const path = try source.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(path);
    const listed = try testremote.gitInput(gpa, io, source.dir, &.{ "rev-list", "--skip=100", "--max-count=20", "main" }, "");
    defer gpa.free(listed);
    var opened: [2]u64 = undefined;
    for ([_]usize{ 1, 20 }, &opened) |wants, *count| {
        var text: Io.Writer.Allocating = .init(gpa);
        defer text.deinit();
        var it = std.mem.tokenizeScalar(u8, listed, '\n');
        for (0..wants) |i| try pkt_line.print(&text.writer, "want {s}{s}\n", .{ it.next().?, if (i == 0) " side-band-64k" else "" });
        try pkt_line.flush(&text.writer);
        try pkt_line.write(&text.writer, "done\n");
        const request: Request = .{ .remote_path = path, .version = .v0, .text = text.written(), .options = .{ .allow_reachable = true, .programs = null } };
        var out: Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        const faults = try shakedown.FaultIo.init(gpa, io, .{});
        defer faults.deinit();
        try request.ours(gpa, faults.io(), &out.writer);
        try testing.expect(std.mem.find(u8, out.written(), "\x01PACK") != null);
        count.* = faults.count(.dirOpenFile);
    }
    // The pack is the same one. A walk for each want would open more than a
    // hundred commits for every one of the nineteen.
    try testing.expect(opened[1] <= opened[0] + 5 * 19);
}

test "a v2 command with no arguments needs no delimiter before its flush, as git's upload-pack takes it" {
    const gpa = testing.allocator;
    const io = testing.io;
    var root = testing.tmpDir(.{ .iterate = true });
    defer root.cleanup();
    const bare = try served(gpa, io, root.dir);
    defer gpa.free(bare);
    for ([_][]const u8{ "0014command=ls-refs\n0000", "0014command=ls-refs\n00010000" }) |text| {
        const request: Request = .{ .remote_path = bare, .version = .v2, .text = text };
        const theirs = try request.theirs(gpa, io);
        defer gpa.free(theirs);
        try testing.expect(std.mem.find(u8, theirs, " refs/heads/main\n") != null);
        var ours: Io.Writer.Allocating = .init(gpa);
        defer ours.deinit();
        try request.ours(gpa, io, &ours.writer);
        try testing.expectEqualStrings(theirs, ours.written());
    }
}

test "an argument a command does not have is refused, as git's upload-pack refuses it, and so is a second command" {
    const gpa = testing.allocator;
    const io = testing.io;
    var root = testing.tmpDir(.{ .iterate = true });
    defer root.cleanup();
    const bare = try served(gpa, io, root.dir);
    defer gpa.free(bare);
    for ([_][]const u8{ "ls-refs", "fetch" }) |command| for ([_]bool{ false, true }) |twice| {
        var text: Io.Writer.Allocating = .init(gpa);
        defer text.deinit();
        try pkt_line.print(&text.writer, "command={s}\n", .{command});
        if (twice) try pkt_line.print(&text.writer, "command={s}\n", .{command});
        try pkt_line.delim(&text.writer);
        if (!twice) try pkt_line.write(&text.writer, "no-such-argument\n");
        try pkt_line.flush(&text.writer);
        const request: Request = .{ .remote_path = bare, .version = .v2, .text = text.written() };
        try expect.failure(error.GitFailed, request.theirs(gpa, io));
        var answer: Io.Writer.Allocating = .init(gpa);
        defer answer.deinit();
        try expect.failure(error.ProtocolError, request.ours(gpa, io, &answer.writer));
        if (!twice) try testing.expect(std.mem.find(u8, answer.written(), "unexpected line: 'no-such-argument'") != null);
    };
}

test "a client that names 65536 prefixes is sent every ref, as git's upload-pack sends them, and one that names fewer those that match" {
    const gpa = testing.allocator;
    const io = testing.io;
    var root = testing.tmpDir(.{ .iterate = true });
    defer root.cleanup();
    const bare = try served(gpa, io, root.dir);
    defer gpa.free(bare);
    for ([_]usize{ 65535, 65536 }) |count| {
        var text: Io.Writer.Allocating = .init(gpa);
        defer text.deinit();
        try pkt_line.write(&text.writer, "command=ls-refs\n");
        try pkt_line.delim(&text.writer);
        for (0..count) |i| try pkt_line.print(&text.writer, "ref-prefix no/{d}\n", .{i});
        try pkt_line.flush(&text.writer);
        const request: Request = .{ .remote_path = bare, .version = .v2, .text = text.written() };
        const theirs = try request.theirs(gpa, io);
        defer gpa.free(theirs);
        var answer: Io.Writer.Allocating = .init(gpa);
        defer answer.deinit();
        try request.ours(gpa, io, &answer.writer);
        try testing.expectEqualStrings(theirs, answer.written());
        try testing.expect((count == 65536) == (answer.written().len > "0000".len));
    }
}

test "a clone, a fetch and a push hold the other side to max_message_bytes, and the message names it" {
    const gpa = testing.allocator;
    const io = testing.io;
    var root = testing.tmpDir(.{ .iterate = true });
    defer root.cleanup();
    const bare = try served(gpa, io, root.dir);
    defer gpa.free(bare);
    const url = try gpa.print("file://{s}", .{bare});
    defer gpa.free(url);
    var env = try testremote.environ(gpa);
    defer env.deinit();
    const means: transport.Means = .{ .programs = .{ .environ = &env }, .network = &testnet.network };
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var message: connection.Message = .{};
    try tmp.dir.createDirPath(io, "refused");
    var refused = try tmp.dir.openDir(io, "refused", .{ .iterate = true });
    defer refused.close(io);
    try expect.failure(error.MessageTooLarge, clone_mod.clone(gpa, io, url, refused, .{ .means = means, .hooks = null, .who = test_who, .max_message_bytes = .fromRaw(100), .message = &message }));
    const words = "the server said more than 100 bytes in one message";
    try testing.expectEqualStrings(words, message.text());
    try tmp.dir.createDirPath(io, "taken");
    var taken = try tmp.dir.openDir(io, "taken", .{ .iterate = true });
    defer taken.close(io);
    var repo = try clone_mod.clone(gpa, io, url, taken, .{ .means = means, .hooks = null, .who = test_who });
    defer repo.deinit(io);
    for ([_]bool{ false, true }) |push| {
        message = .{};
        if (push) {
            try expect.failure(error.MessageTooLarge, push_mod.push(gpa, io, &repo, "origin", .{ .means = means, .hooks = null, .who = test_who, .refspecs = &.{"main:refs/heads/more"}, .max_message_bytes = .fromRaw(100), .message = &message }));
        } else try expect.failure(error.MessageTooLarge, fetch_mod.fetch(gpa, io, &repo, "origin", .{ .means = means, .hooks = null, .who = test_who, .max_message_bytes = .fromRaw(100), .message = &message }));
        try testing.expectEqualStrings(words, message.text());
    }
}

test "a request names one filter, as git's upload-pack holds it to, and a filter nested without end is refused" {
    const gpa = testing.allocator;
    const io = testing.io;
    var root = testing.tmpDir(.{ .iterate = true });
    defer root.cleanup();
    const bare = try served(gpa, io, root.dir);
    defer gpa.free(bare);
    gpa.free(try testremote.gitInput(gpa, io, Io.Dir.cwd(), &.{ "--git-dir", bare, "config", "uploadpack.allowFilter", "true" }, ""));
    const tip = try revParse(gpa, io, bare, "main");
    defer gpa.free(tip);
    // Each level decodes all that is below it.
    const levels = 6000;
    var nested: std.ArrayList(u8) = .empty;
    defer nested.deinit(gpa);
    try nested.appendSlice(gpa, "filter ");
    for (0..levels) |_| try nested.appendSlice(gpa, "combine:");
    try nested.appendSlice(gpa, "blob%");
    for (1..levels) |_| try nested.appendSlice(gpa, "25");
    try nested.appendSlice(gpa, "3anone");
    for ([_]protocol.Version{ .v2, .v0 }) |version| {
        const twice: []const []const u8 = &.{ "filter blob:none", "filter blob:none" };
        for ([_]struct { lines: []const []const u8, taken: bool, asks_git: bool = true }{
            .{ .lines = twice[0..1], .taken = true },
            .{ .lines = twice, .taken = false },
            // git reads any depth.
            .{ .lines = &.{nested.items}, .taken = false, .asks_git = false },
        }) |case| {
            var text: Io.Writer.Allocating = .init(gpa);
            defer text.deinit();
            try fetchRequest(&text.writer, version, tip, " side-band-64k filter", case.lines);
            const request: Request = .{ .remote_path = bare, .version = version, .text = text.written() };
            if (case.asks_git) {
                if (case.taken) gpa.free(try request.theirs(gpa, io)) else try expect.failure(error.GitFailed, request.theirs(gpa, io));
            }
            var out: Io.Writer.Allocating = .init(gpa);
            defer out.deinit();
            if (case.taken) try request.ours(gpa, io, &out.writer) else try expect.failure(error.FilterRefused, request.ours(gpa, io, &out.writer));
        }
    }
}

test "a v0 client that asks for no side band is sent the pack as it is, as git's upload-pack sends it" {
    const gpa = testing.allocator;
    const io = testing.io;
    var root = testing.tmpDir(.{ .iterate = true });
    defer root.cleanup();
    const root_path = try testremote.absolutePath(gpa, io, root.dir);
    defer gpa.free(root_path);
    const path = try gpa.print("{s}/repo.git", .{root_path});
    defer gpa.free(path);
    var source = try testgit.Repo.init(gpa, io, &.{});
    defer source.deinit();
    // A pack longer than what is buffered on the way to the client.
    const big = try gpa.alloc(u8, 5 * pkt_line.max_line);
    defer gpa.free(big);
    var prng: std.Random.DefaultPrng = .init(1);
    prng.random().bytes(big);
    try source.writeFile(io, "big.bin", big);
    try source.exec(io, &.{ "add", "big.bin" });
    try source.exec(io, &.{ "commit", "-q", "-m", "big" });
    try source.exec(io, &.{ "clone", "-q", "--bare", ".", path });
    const tip = try revParse(gpa, io, path, "HEAD");
    defer gpa.free(tip);
    var text: Io.Writer.Allocating = .init(gpa);
    defer text.deinit();
    try fetchRequest(&text.writer, .v0, tip, "", &.{});
    const request: Request = .{ .remote_path = path, .version = .v0, .text = text.written() };
    const theirs = try request.theirs(gpa, io);
    defer gpa.free(theirs);
    var ours: Io.Writer.Allocating = .init(gpa);
    defer ours.deinit();
    try request.ours(gpa, io, &ours.writer);

    for ([_][]const u8{ theirs, ours.written() }) |answer| {
        const nak = "0008NAK\n";
        try testing.expect(std.mem.startsWith(u8, answer, nak));
        var into = try testgit.Repo.init(gpa, io, &.{"--bare"});
        defer into.deinit();
        gpa.free(try testremote.gitInput(gpa, io, into.dir, &.{ "index-pack", "--stdin", "--strict" }, answer[nak.len..]));
        const blob = try gpa.print("{s}:big.bin", .{tip});
        defer gpa.free(blob);
        const got = try testremote.gitInput(gpa, io, into.dir, &.{ "cat-file", "blob", blob }, "");
        defer gpa.free(got);
        try testing.expect(std.mem.eql(u8, big, got));
    }
}

test "a date or an exclusion that leaves no commit to send is refused, as git's upload-pack refuses it, and nothing is cloned" {
    const gpa = testing.allocator;
    const io = testing.io;
    const shell_helper = try gpa.dupe(u8, suite.path(.upload_pack_helper));
    defer gpa.free(shell_helper);
    if (builtin.target.os.tag == .windows) std.mem.replaceScalar(u8, shell_helper, '\\', '/');
    var root = testing.tmpDir(.{ .iterate = true });
    defer root.cleanup();
    const bare = try served(gpa, io, root.dir);
    defer gpa.free(bare);
    const url = try gpa.print("file://{s}", .{bare});
    defer gpa.free(url);
    var env = try testremote.environ(gpa);
    defer env.deinit();

    const Case = struct { arg: []const u8, since: ?Io.Timestamp = null, exclude: []const []const u8 = &.{} };
    const cases = [_]Case{
        .{ .arg = "--shallow-since=4000000000", .since = .fromNanoseconds(4_000_000_000 * std.time.ns_per_s) },
        .{ .arg = "--shallow-exclude=main", .exclude = &.{"main"} },
    };
    for ([_][]const u8{ "2", "0" }) |version| for (cases) |case| {
        errdefer std.debug.print("{s} in protocol v{s}\n", .{ case.arg, version });
        var tmp = testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        const version_setting = try gpa.print("protocol.version={s}", .{version});
        defer gpa.free(version_setting);
        for ([_]?[]const u8{ null, shell_helper }) |upload_pack| {
            var args: std.ArrayList([]const u8) = .empty;
            defer args.deinit(gpa);
            try args.appendSlice(gpa, &.{ "-c", version_setting, "clone", "-q", "--no-checkout" });
            if (upload_pack) |p| try args.appendSlice(gpa, &.{ "--upload-pack", p });
            try args.appendSlice(gpa, &.{ case.arg, url, "by-git" });
            try expect.failure(error.GitFailed, testremote.gitInputEnv(gpa, io, tmp.dir, &env, args.items, "", false));
        }

        // relic's client is told why.
        try tmp.dir.createDirPath(io, "by-relic");
        var into = try tmp.dir.openDir(io, "by-relic", .{ .iterate = true });
        defer into.close(io);
        const setting = try gpa.print("[protocol]\nversion = {s}\n", .{version});
        defer gpa.free(setting);
        var config = try config_mod.Config.parseText(gpa, setting, .command);
        defer config.deinit();
        try expect.failure(error.RemoteError, clone_mod.clone(gpa, io, url, into, .{
            .hooks = null,
            .who = test_who,
            .means = .{ .programs = .{ .environ = &env }, .network = &testnet.network },
            .config = &config,
            .shallow_since = case.since,
            .shallow_exclude = case.exclude,
        }));
    };
}

test "git deepens, unshallows and fetches again from relic's upload-pack as from its own" {
    const gpa = testing.allocator;
    const io = testing.io;
    const shell_helper = try gpa.dupe(u8, suite.path(.upload_pack_helper));
    defer gpa.free(shell_helper);
    if (builtin.target.os.tag == .windows) std.mem.replaceScalar(u8, shell_helper, '\\', '/');
    var root = testing.tmpDir(.{ .iterate = true });
    defer root.cleanup();
    const bare = try served(gpa, io, root.dir);
    defer gpa.free(bare);
    const url = try gpa.print("file://{s}", .{bare});
    defer gpa.free(url);
    var env = try testremote.environ(gpa);
    defer env.deinit();

    for ([_][]const u8{ "2", "0" }) |version| {
        var tmp = testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        const version_setting = try gpa.print("protocol.version={s}", .{version});
        defer gpa.free(version_setting);
        for ([_]?[]const u8{ null, shell_helper }, [_][]const u8{ "by-git", "by-relic" }) |upload_pack, name| {
            var args: std.ArrayList([]const u8) = .empty;
            defer args.deinit(gpa);
            try args.appendSlice(gpa, &.{ "-c", version_setting, "clone", "-q", "--depth=1" });
            if (upload_pack) |p| try args.appendSlice(gpa, &.{ "--upload-pack", p });
            try args.appendSlice(gpa, &.{ url, name });
            const out = try git(gpa, io, tmp.dir, &env, args.items);
            gpa.free(out);
        }
        var a = try tmp.dir.openDir(io, "by-git", .{});
        defer a.close(io);
        var b = try tmp.dir.openDir(io, "by-relic", .{});
        defer b.close(io);
        for ([_][]const []const u8{ &.{"--deepen=2"}, &.{"--depth=4"}, &.{"--unshallow"}, &.{} }) |step| {
            for ([_]Io.Dir{ a, b }, [_]bool{ false, true }) |dir, relic_server| {
                var args: std.ArrayList([]const u8) = .empty;
                defer args.deinit(gpa);
                try args.appendSlice(gpa, &.{ "-c", version_setting });
                const setting = try gpa.print("remote.origin.uploadpack={s}", .{shell_helper});
                defer gpa.free(setting);
                if (relic_server) try args.appendSlice(gpa, &.{ "-c", setting });
                try args.appendSlice(gpa, &.{ "fetch", "-q" });
                try args.appendSlice(gpa, step);
                try args.append(gpa, "origin");
                const out = try git(gpa, io, dir, &env, args.items);
                gpa.free(out);
            }
            try expectSame(gpa, io, &env, a, b);
        }
    }
}

test "a ref whose object is gone, and a tag of one, are listed as git's upload-pack lists them" {
    const gpa = testing.allocator;
    const io = testing.io;
    var root = testing.tmpDir(.{ .iterate = true });
    defer root.cleanup();
    const bare = try served(gpa, io, root.dir);
    defer gpa.free(bare);
    const url = try gpa.print("file://{s}", .{bare});
    defer gpa.free(url);
    var env = try testremote.environ(gpa);
    defer env.deinit();
    var dir = try Io.Dir.cwd().openDir(io, bare, .{});
    defer dir.close(io);

    // Tags of a blob, and of a tag, that are then taken away.
    const blob = try testremote.gitInputEnv(gpa, io, dir, &env, &.{ "hash-object", "-w", "--stdin" }, "lost\n", true);
    defer gpa.free(blob);
    const blob_hex = std.mem.trimEnd(u8, blob, "\r\n");
    gpa.free(try git(gpa, io, dir, &env, &.{ "tag", "-a", "-m", "t", "of-lost", blob_hex }));
    gpa.free(try git(gpa, io, dir, &env, &.{ "tag", "-a", "-m", "t", "inner", "main" }));
    gpa.free(try git(gpa, io, dir, &env, &.{ "tag", "-a", "-m", "t", "of-inner", "inner" }));
    const inner = try git(gpa, io, dir, &env, &.{ "rev-parse", "inner" });
    defer gpa.free(inner);
    gpa.free(try git(gpa, io, dir, &env, &.{ "tag", "-d", "inner" }));
    for ([_][]const u8{ blob_hex, std.mem.trimEnd(u8, inner, "\r\n") }) |hex| {
        const path = try gpa.print("objects/{s}/{s}", .{ hex[0..2], hex[2..] });
        defer gpa.free(path);
        try dir.deleteFile(io, path);
    }
    try dir.writeFile(io, .{ .sub_path = "refs/heads/gone", .data = "1234567890123456789012345678901234567890\n" });

    const theirs = try git(gpa, io, dir, &env, &.{ "ls-remote", url });
    defer gpa.free(theirs);
    try testing.expect(std.mem.find(u8, theirs, "refs/heads/gone") != null);
    for ([_]bool{ true, false }) |v2| {
        var session = try transport.Session.open(gpa, io, url, .{ .service = .upload_pack }, .{ .means = testnet.means(null), .protocol_v2 = v2 });
        defer session.deinit(io);
        var refs = try session.listRefs(gpa, io, &.{});
        defer refs.deinit();
        var ours: std.ArrayList(u8) = .empty;
        defer ours.deinit(gpa);
        for (refs.refs) |ref| {
            try ours.print(gpa, "{f}\t{s}\n", .{ ref.oid, ref.name });
            if (ref.peeled) |peeled| try ours.print(gpa, "{f}\t{s}^{{}}\n", .{ peeled, ref.name });
        }
        try testing.expectEqualStrings(theirs, ours.items);
    }
}

test "relic clones and fetches over file:// through its own upload-pack, and ignores a depth for a path as git does" {
    const gpa = testing.allocator;
    const io = testing.io;
    var root = testing.tmpDir(.{ .iterate = true });
    defer root.cleanup();
    const bare = try served(gpa, io, root.dir);
    defer gpa.free(bare);
    const url = try gpa.print("file://{s}", .{bare});
    defer gpa.free(url);
    var env = try testremote.environ(gpa);
    defer env.deinit();

    const Case = struct { git_args: []const []const u8, options: clone_mod.Options };
    for ([_]Case{
        .{ .git_args = &.{"--depth=2"}, .options = .{ .means = testnet.means(null), .hooks = null, .who = test_who, .depth = 2 } },
        .{ .git_args = &.{"--filter=blob:none"}, .options = .{ .means = testnet.means(null), .hooks = null, .who = test_who, .filter = "blob:none" } },
        .{ .git_args = &.{}, .options = .{ .means = testnet.means(null), .hooks = null, .who = test_who } },
    }) |case| {
        var tmp = testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        var args: std.ArrayList([]const u8) = .empty;
        defer args.deinit(gpa);
        try args.appendSlice(gpa, &.{ "clone", "-q" });
        try args.appendSlice(gpa, case.git_args);
        try args.appendSlice(gpa, &.{ url, "by-git" });
        const out = try git(gpa, io, tmp.dir, &env, args.items);
        gpa.free(out);
        try tmp.dir.createDirPath(io, "by-relic");
        var b = try tmp.dir.openDir(io, "by-relic", .{ .iterate = true });
        defer b.close(io);
        var options = case.options;
        options.means = .{ .programs = .{ .environ = &env }, .network = &testnet.network };
        var repo = try clone_mod.clone(gpa, io, url, b, options);
        repo.deinit(io);
        var a = try tmp.dir.openDir(io, "by-git", .{});
        defer a.close(io);
        try expectSame(gpa, io, &env, a, b);
        // A deepening fetch goes the same way.
        if (case.options.depth != null) {
            const fetched = try git(gpa, io, a, &env, &.{ "fetch", "-q", "--deepen=3", "origin" });
            gpa.free(fetched);
            var again = try repo_mod.Repository.open(gpa, io, b, .{});
            defer again.deinit(io);
            var outcome = try fetch_mod.fetch(gpa, io, &again, "origin", .{ .hooks = null, .who = test_who, .deepen = 3, .means = .{ .programs = .{ .environ = &env }, .network = &testnet.network } });
            outcome.deinit();
            try expectSame(gpa, io, &env, a, b);
        }
    }

    // A path is a local clone: the depth is ignored, and said to be, as git
    // says it.
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var warnings: warning.Warnings = .init(gpa);
    defer warnings.deinit();
    var repo = try clone_mod.clone(gpa, io, bare, tmp.dir, .{ .means = testnet.means(null), .hooks = null, .who = test_who, .depth = 1, .warnings = &warnings });
    repo.deinit(io);
    try expect.equal(@as(usize, 1), warnings.items.items.len);
    const text = try warnings.items.items[0].message(warnings.arena.allocator());
    try testing.expectEqualStrings("--depth is ignored in local clones; use file:// instead.", text);
    const shallow = try git(gpa, io, tmp.dir, &env, &.{ "rev-parse", "--is-shallow-repository" });
    defer gpa.free(shallow);
    try testing.expectEqualStrings("false\n", shallow);
}

test "git and relic clone over HTTP from relic's upload-pack, one request at a time, what they clone from git's" {
    const gpa = testing.allocator;
    const io = testing.io;
    var root = testing.tmpDir(.{ .iterate = true });
    defer root.cleanup();
    const bare = try served(gpa, io, root.dir);
    defer gpa.free(bare);
    var env = try testremote.environ(gpa);
    defer env.deinit();
    const theirs_server = try testremote.HttpServer.start(gpa, io, root.dir, .{});
    defer theirs_server.stop();
    const ours_server = try testremote.HttpServer.start(gpa, io, root.dir, .{ .upload_pack = suite.path(.upload_pack_helper) });
    defer ours_server.stop();
    const theirs_url = try theirs_server.url(gpa, "repo.git");
    defer gpa.free(theirs_url);
    const ours_url = try ours_server.url(gpa, "repo.git");
    defer gpa.free(ours_url);

    for ([_][]const u8{ "2", "0" }) |version| for ([_][]const []const u8{ &.{}, &.{"--depth=2"}, &.{"--filter=blob:none"} }) |extra| {
        var tmp = testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        const version_setting = try gpa.print("protocol.version={s}", .{version});
        defer gpa.free(version_setting);
        for ([_][]const u8{ theirs_url, ours_url }, [_][]const u8{ "by-git", "from-relic" }) |url, name| {
            var args: std.ArrayList([]const u8) = .empty;
            defer args.deinit(gpa);
            try args.appendSlice(gpa, &.{ "-c", version_setting, "clone", "-q", "--no-checkout" });
            try args.appendSlice(gpa, extra);
            try args.appendSlice(gpa, &.{ url, name });
            const out = git(gpa, io, tmp.dir, &env, args.items) catch |err| {
                for (extra) |arg| std.debug.print("{s} ", .{arg});
                std.debug.print("in protocol v{s}, cloned by {s}\n", .{ version, name });
                return err;
            };
            gpa.free(out);
        }
        var a = try tmp.dir.openDir(io, "by-git", .{});
        defer a.close(io);
        var b = try tmp.dir.openDir(io, "from-relic", .{});
        defer b.close(io);
        try expectSame(gpa, io, &env, a, b);

        // relic's own client, from relic's server.
        try tmp.dir.createDirPath(io, "relic-both");
        var c = try tmp.dir.openDir(io, "relic-both", .{ .iterate = true });
        defer c.close(io);
        var config = try config_mod.Config.parseText(gpa, if (std.mem.eql(u8, version, "0")) "[protocol]\nversion = 0\n" else "", .command);
        defer config.deinit();
        var options: clone_mod.Options = .{ .hooks = null, .who = test_who, .checkout = false, .means = .{ .programs = .{ .environ = &env }, .network = &testnet.network }, .config = &config };
        for (extra) |arg| {
            if (std.mem.eql(u8, arg, "--depth=2")) options.depth = 2;
            if (std.mem.eql(u8, arg, "--filter=blob:none")) options.filter = "blob:none";
        }
        var repo = try clone_mod.clone(gpa, io, ours_url, c, options);
        repo.deinit(io);
        try expectSame(gpa, io, &env, a, c);
    };
}

test "git 2.56, relic's upload-pack answers bundle-uri as git's under uploadpack.advertiseBundleURIs: every bundle.* setting with a value, its section and variable in lower case" {
    const gpa = testing.allocator;
    const io = testing.io;
    var root = testing.tmpDir(.{ .iterate = true });
    defer root.cleanup();
    const bare = try served(gpa, io, root.dir);
    defer gpa.free(bare);
    var env = try testremote.environ(gpa);
    defer env.deinit();
    try env.put("GIT_PROTOCOL", "version=2");
    const config_path = try std.Io.Dir.path.join(gpa, &.{ bare, "config" });
    defer gpa.free(config_path);
    const config = try Io.Dir.cwd().readFileAlloc(io, config_path, gpa, .unlimited);
    defer gpa.free(config);
    const more = "[uploadpack]\n\tadvertiseBundleURIs = yes\n[Bundle]\n\tVersion = 1\n\tbare\n\tmode = all\n[bundle \"One.B\"]\n\tURI = https://example.com/one.bundle\n\tempty =\n\tcreationToken = 3\n[core]\n\tbundled = no\n";
    const joined = try std.mem.concat(gpa, u8, &.{ config, more });
    defer gpa.free(joined);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = config_path, .data = joined });

    const request = "0017command=bundle-uri\n00010000";
    const theirs = try testremote.gitInputEnv(gpa, io, root.dir, &env, &.{ "upload-pack", "--stateless-rpc", bare }, request, true);
    defer gpa.free(theirs);
    var remote = try local.Remote.open(gpa, io, bare, .{});
    defer remote.deinit(io);
    var said: warning.Warnings = .init(gpa);
    defer said.deinit();
    var server: upload_pack_mod.Server = try .init(gpa, io, &remote, .v2, .{ .stateless = true, .warnings = &said, .programs = null });
    var fixed: Io.Reader = .fixed(request);
    var buffer: [pkt_line.max_line]u8 = undefined;
    var in = fixed.limited(.unlimited, &buffer);
    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try server.serveRequest(&out.writer, &in.interface);
    try testing.expectEqualStrings(theirs, out.written());
    try testing.expect(std.mem.find(u8, theirs, "bundle.One.B.uri=https://example.com/one.bundle") != null);
    // Neither setting without a value is sent; each is said, as git's
    // upload-pack says it on its standard error.
    try testing.expect(std.mem.find(u8, theirs, "bare") == null and std.mem.find(u8, theirs, "empty") == null);
    try expect.equal(@as(usize, 2), said.items.items.len);
    try testing.expectEqualStrings("config 'bundle.bare' has no value", said.items.items[0].bundle_uri);
    try testing.expectEqualStrings("config 'bundle.One.B.empty' has no value", said.items.items[1].bundle_uri);

    // The advertisement names it where git's does: after object-format.
    var advertised: Io.Writer.Allocating = .init(gpa);
    defer advertised.deinit();
    try server.advertise(&advertised.writer);
    try testing.expect(std.mem.find(u8, advertised.written(), "object-format=sha1\n000fbundle-uri\n") != null);
}

test "uploadpack.allowRefInWant and uploadpackfilter.* are held to as git's upload-pack holds to them" {
    const gpa = testing.allocator;
    const io = testing.io;
    const shell_helper = try gpa.dupe(u8, suite.path(.upload_pack_helper));
    defer gpa.free(shell_helper);
    if (builtin.target.os.tag == .windows) std.mem.replaceScalar(u8, shell_helper, '\\', '/');
    var root = testing.tmpDir(.{ .iterate = true });
    defer root.cleanup();
    const bare = try served(gpa, io, root.dir);
    defer gpa.free(bare);
    const url = try gpa.print("file://{s}", .{bare});
    defer gpa.free(url);
    var env = try testremote.environ(gpa);
    defer env.deinit();
    var served_dir = try Io.Dir.cwd().openDir(io, bare, .{});
    defer served_dir.close(io);
    const settings = [_][2][]const u8{
        .{ "uploadpack.allowRefInWant", "true" },
        .{ "uploadpack.allowFilter", "true" },
        .{ "uploadpackfilter.allow", "false" },
        .{ "uploadpackfilter.blob:none.allow", "true" },
        .{ "uploadpackfilter.tree.maxDepth", "1k" },
    };
    for (settings) |kv| gpa.free(try git(gpa, io, served_dir, &env, &.{ "config", kv[0], kv[1] }));
    // A clone by ref name, with filters the settings allow and refuse.
    const cases = [_][]const []const u8{
        &.{},
        &.{"--filter=blob:none"},
        &.{"--filter=tree:1"},
        &.{"--filter=tree:1024"},
        &.{"--filter=tree:1025"},
        &.{"--filter=blob:limit=1k"},
        &.{"--filter=combine:blob:none+tree:1"},
    };
    for (cases) |extra| {
        var tmp = testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        var outcomes: [2]?[]u8 = undefined;
        for ([_]?[]const u8{ null, shell_helper }, [_][]const u8{ "by-git", "by-relic" }, 0..) |upload_pack, name, i| {
            var args: std.ArrayList([]const u8) = .empty;
            defer args.deinit(gpa);
            try args.appendSlice(gpa, &.{ "-c", "protocol.version=2", "clone", "-q", "--no-checkout" });
            if (upload_pack) |p| try args.appendSlice(gpa, &.{ "--upload-pack", p });
            try args.appendSlice(gpa, extra);
            try args.appendSlice(gpa, &.{ url, name });
            outcomes[i] = testremote.gitInputEnv(gpa, io, tmp.dir, &env, args.items, "", false) catch null;
        }
        defer for (outcomes) |o| if (o) |text| gpa.free(text);
        try expect.equal(outcomes[0] == null, outcomes[1] == null);
        if (outcomes[0] == null) continue;
        var a = try tmp.dir.openDir(io, "by-git", .{});
        defer a.close(io);
        var b = try tmp.dir.openDir(io, "by-relic", .{});
        defer b.close(io);
        try expectSame(gpa, io, &env, a, b);
        // A fetch of one more ref by name.
        for ([_]Io.Dir{ a, b }) |d| gpa.free(try git(gpa, io, d, &env, &.{ "-c", "protocol.version=2", "fetch", "-q", "origin", "refs/heads/main:refs/heads/fetched" }));
        try expectSame(gpa, io, &env, a, b);
    }
}

test "git 2.56, a client's object-info says what cat-file's remote-object-info says, of a repository on this machine and over HTTP" {
    const gpa = testing.allocator;
    const io = testing.io;
    var root = testing.tmpDir(.{ .iterate = true });
    defer root.cleanup();
    const bare = try served(gpa, io, root.dir);
    defer gpa.free(bare);
    var env = try testremote.environ(gpa);
    defer env.deinit();
    var served_dir = try Io.Dir.cwd().openDir(io, bare, .{});
    defer served_dir.close(io);
    gpa.free(try git(gpa, io, served_dir, &env, &.{ "config", "transfer.advertiseObjectInfo", "true" }));
    const named = try git(gpa, io, served_dir, &env, &.{ "rev-parse", "main", "main^{tree}", "main~3", "main:file" });
    defer gpa.free(named);
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var oids: std.ArrayList(hash.Oid) = .empty;
    var it = std.mem.tokenizeScalar(u8, named, '\n');
    while (it.next()) |hex| try oids.append(arena, try hash.Oid.parse(.sha1, hex));
    try oids.append(arena, try hash.Oid.parse(.sha1, "1111111111111111111111111111111111111111"));

    const server = try testremote.HttpServer.start(gpa, io, root.dir, .{ .protocol_v2 = true });
    defer server.stop();
    const urls = [_][]const u8{ try arena.print("file://{s}", .{bare}), try server.url(arena, "repo.git") };
    for (urls) |url| {
        errdefer std.debug.print("url: {s}\n", .{url});
        // git's: cat-file --batch-command in a repository with the remote.
        var client = try testgit.Repo.init(gpa, io, &.{});
        defer client.deinit();
        try client.addRemote(io, "origin", url);
        var input: std.ArrayList(u8) = .empty;
        try input.appendSlice(arena, "remote-object-info origin");
        for (oids.items) |oid| try input.print(arena, " {f}", .{oid});
        try input.append(arena, '\n');
        const theirs = try testremote.gitInputEnv(gpa, io, client.dir, &env, &.{ "-c", "protocol.version=2", "cat-file", "--batch-command=%(objectname) %(objecttype) %(objectsize)" }, input.items, true);
        defer gpa.free(theirs);

        var session = try transport.Session.open(gpa, io, url, .{ .service = .upload_pack, .kind = .sha1 }, .{ .protocol_v2 = true, .means = .{ .programs = .{ .environ = &env }, .network = &testnet.network } });
        defer session.deinit(io);
        const info = try session.objectInfo(arena, .{ .oids = oids.items, .size = true, .type = true });
        var ours: std.ArrayList(u8) = .empty;
        for (oids.items, 0..) |oid, i| {
            if (info.unrecognized[i]) {
                try ours.print(arena, "{f} missing\n", .{oid});
            } else try ours.print(arena, "{f} {s} {d}\n", .{ oid, info.types.?[i].name(), info.sizes.?[i] });
        }
        try testing.expectEqualStrings(theirs, ours.items);
    }
}

test "git 2.56, object-info answers each object's size and type as git's upload-pack does, and both name a session under transfer.advertiseSID" {
    const gpa = testing.allocator;
    const io = testing.io;
    const helper = try gpa.dupe(u8, suite.path(.upload_pack_helper));
    defer gpa.free(helper);
    var root = testing.tmpDir(.{ .iterate = true });
    defer root.cleanup();
    const bare = try served(gpa, io, root.dir);
    defer gpa.free(bare);
    var env = try testremote.environ(gpa);
    defer env.deinit();
    try env.put("GIT_PROTOCOL", "version=2");
    var served_dir = try Io.Dir.cwd().openDir(io, bare, .{});
    defer served_dir.close(io);
    gpa.free(try git(gpa, io, served_dir, &env, &.{ "config", "transfer.advertiseObjectInfo", "true" }));
    gpa.free(try git(gpa, io, served_dir, &env, &.{ "config", "transfer.advertiseSID", "true" }));
    const main_oid = try git(gpa, io, served_dir, &env, &.{ "rev-parse", "main", "main^{tree}" });
    defer gpa.free(main_oid);
    var oids = std.mem.tokenizeScalar(u8, main_oid, '\n');
    const commit = oids.next().?;
    const tree = oids.next().?;

    // Each request has every kind of line: a commit and a tree, an object
    // neither has, a name that is none, a line not asked for; and the
    // attributes asked for in each order, and none.
    for ([_][]const []const u8{ &.{"size"}, &.{"type"}, &.{ "type", "size" }, &.{} }) |attributes| {
        var request: Io.Writer.Allocating = .init(gpa);
        defer request.deinit();
        const w = &request.writer;
        try pkt_line.write(w, "command=object-info");
        try pkt_line.write(w, "object-format=sha1");
        try pkt_line.delim(w);
        for (attributes) |a| try pkt_line.write(w, a);
        try pkt_line.print(w, "oid {s}", .{commit});
        try pkt_line.print(w, "oid {s}", .{tree});
        try pkt_line.write(w, "oid 0123456789012345678901234567890123456789");
        try pkt_line.write(w, "oid nothing");
        try pkt_line.write(w, "bogus");
        try pkt_line.flush(w);
        var answers: [2][]u8 = undefined;
        for ([_][]const u8{ "git", helper }, 0..) |program_name, i| {
            const argv: []const []const u8 = if (i == 0) &.{ program_name, "upload-pack", "--stateless-rpc", bare } else &.{ program_name, "--stateless-rpc", bare };
            const outcome = try program.run(gpa, io, .{ .environ = &env }, .{ .argv = argv }, .{ .input = request.written() });
            defer gpa.free(outcome.stderr);
            errdefer gpa.free(outcome.stdout);
            if (i == 0) try testgit.expectEnd(outcome.term, outcome.stderr, &.{0});
            answers[i] = outcome.stdout;
        }
        defer for (answers) |a| gpa.free(a);
        try testing.expectEqualStrings(answers[0], answers[1]);
    }

    // Each advertises a session and the command.
    for ([_][]const u8{ "git", helper }, 0..) |program_name, i| {
        const argv: []const []const u8 = if (i == 0) &.{ program_name, "upload-pack", "--advertise-refs", bare } else &.{ program_name, "--advertise-refs", bare };
        var outcome = try program.run(gpa, io, .{ .environ = &env }, .{ .argv = argv }, .{});
        defer outcome.deinit(gpa);
        if (i == 0) try testgit.expectEnd(outcome.term, outcome.stderr, &.{0});
        try testing.expect(std.mem.find(u8, outcome.stdout, "session-id=") != null);
        try testing.expect(std.mem.find(u8, outcome.stdout, "object-info=size type\n") != null);
    }
}

test "git 2.56, uploadpack.packObjectsHook makes the pack as git's upload-pack has it made, read only where the repository cannot write it, and uploadpack.keepAlive speaks while it works" {
    const gpa = testing.allocator;
    const io = testing.io;
    const shell_helper = try gpa.dupe(u8, suite.path(.upload_pack_helper));
    defer gpa.free(shell_helper);
    if (builtin.target.os.tag == .windows) std.mem.replaceScalar(u8, shell_helper, '\\', '/');
    var root = testing.tmpDir(.{ .iterate = true });
    defer root.cleanup();
    const bare = try served(gpa, io, root.dir);
    defer gpa.free(bare);
    const url = try gpa.print("file://{s}", .{bare});
    defer gpa.free(url);
    const root_path = try testremote.absolutePath(gpa, io, root.dir);
    defer gpa.free(root_path);
    if (builtin.target.os.tag == .windows) std.mem.replaceScalar(u8, root_path, '\\', '/');

    // The hook notes what it is handed, then makes the pack as asked.
    const script =
        \\#!/bin/sh
        \\d=$(dirname "$0")
        \\printf '%s\n' "$*" >>"$d/args"
        \\if test -n "$SLOW_HOOK"; then sleep 3; fi
        \\tee -a "$d/stdin" | "$@"
        \\
    ;
    try root.dir.writeFile(io, .{ .sub_path = "hook", .data = script });
    try root.dir.writeFile(io, .{ .sub_path = "evil", .data = "#!/bin/sh\ntouch \"$(dirname \"$0\")/evil-ran\"\nexec \"$@\"\n" });
    if (builtin.target.os.tag != .windows) for ([_][]const u8{ "hook", "evil" }) |name| {
        const file = try root.dir.openFile(io, name, .{});
        defer file.close(io);
        try file.setPermissions(io, .fromMode(0o755));
    };
    const global = try gpa.print("[uploadpack]\n\tpackObjectsHook = {s}/hook\n\tkeepAlive = 1\n", .{root_path});
    defer gpa.free(global);
    try root.dir.writeFile(io, .{ .sub_path = "global.gitconfig", .data = global });
    const global_path = try gpa.print("{s}/global.gitconfig", .{root_path});
    defer gpa.free(global_path);
    var env = try testremote.environ(gpa);
    defer env.deinit();
    try env.put("GIT_CONFIG_GLOBAL", global_path);
    // The repository's own word is not taken.
    const evil = try gpa.print("{s}/evil", .{root_path});
    defer gpa.free(evil);
    const set_evil = try git(gpa, io, root.dir, &env, &.{ "--git-dir", bare, "config", "uploadpack.packObjectsHook", evil });
    gpa.free(set_evil);

    const cases = [_][]const []const u8{
        &.{},
        &.{"--depth=2"},
        &.{"--filter=blob:limit=1k"},
        &.{ "--filter=combine:blob:none+tree:3", "--depth=3" },
    };
    for ([_][]const u8{ "2", "0" }) |version| for (cases) |extra| {
        var tmp = testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        var said: [2][2][]u8 = undefined;
        for ([_]?[]const u8{ null, shell_helper }, [_][]const u8{ "by-git", "by-relic" }, 0..) |upload_pack, name, i| {
            for ([_][]const u8{ "args", "stdin" }) |log| root.dir.deleteFile(io, log) catch |err| if (err != error.FileNotFound) return err;
            var args: std.ArrayList([]const u8) = .empty;
            defer args.deinit(gpa);
            const version_setting = try gpa.print("protocol.version={s}", .{version});
            defer gpa.free(version_setting);
            try args.appendSlice(gpa, &.{ "-c", version_setting, "clone", "-q", "--no-checkout" });
            if (upload_pack) |p| try args.appendSlice(gpa, &.{ "--upload-pack", p });
            try args.appendSlice(gpa, extra);
            try args.appendSlice(gpa, &.{ url, name });
            const out = try git(gpa, io, tmp.dir, &env, args.items);
            gpa.free(out);
            // A shallow clone deepened: haves, and the boundary moved.
            if (extra.len != 0 and std.mem.startsWith(u8, extra[extra.len - 1], "--depth")) {
                var d = try tmp.dir.openDir(io, name, .{});
                defer d.close(io);
                const fetched = try git(gpa, io, d, &env, &.{ "-c", version_setting, "fetch", "-q", "--deepen=1" });
                gpa.free(fetched);
            }
            said[i][0] = try root.dir.readFileAlloc(io, "args", gpa, .unlimited);
            said[i][1] = try root.dir.readFileAlloc(io, "stdin", gpa, .unlimited);
        }
        defer for (said) |pair| for (pair) |text| gpa.free(text);
        for (0..2) |k| testing.expectEqualStrings(said[0][k], said[1][k]) catch |err| {
            for (extra) |arg| std.debug.print("{s} ", .{arg});
            std.debug.print("in protocol v{s}\n", .{version});
            return err;
        };
        var a = try tmp.dir.openDir(io, "by-git", .{});
        defer a.close(io);
        var b = try tmp.dir.openDir(io, "by-relic", .{});
        defer b.close(io);
        try expectSame(gpa, io, &env, a, b);
    };
    try expect.failure(error.FileNotFound, root.dir.access(io, "evil-ran", .{}));

    // A hook slow to start: the client hears keepalives meanwhile.
    try env.put("SLOW_HOOK", "1");
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const tmp_path = try testremote.absolutePath(gpa, io, tmp.dir);
    defer gpa.free(tmp_path);
    for ([_]?[]const u8{ null, shell_helper }, [_][]const u8{ "by-git", "by-relic" }) |upload_pack, name| {
        const trace = try gpa.print("{s}/{s}.trace", .{ tmp_path, name });
        defer gpa.free(trace);
        try env.put("GIT_TRACE_PACKET", trace);
        var args: std.ArrayList([]const u8) = .empty;
        defer args.deinit(gpa);
        try args.appendSlice(gpa, &.{ "clone", "-q", "--no-checkout" });
        if (upload_pack) |p| try args.appendSlice(gpa, &.{ "--upload-pack", p });
        try args.appendSlice(gpa, &.{ url, name });
        const out = try git(gpa, io, tmp.dir, &env, args.items);
        gpa.free(out);
        const traced = try Io.Dir.cwd().readFileAlloc(io, trace, gpa, .unlimited);
        defer gpa.free(traced);
        testing.expect(std.mem.count(u8, traced, "sideband< \\1\n") >= 1) catch |err| {
            std.debug.print("{s}: no keepalive in\n{s}\n", .{ name, traced });
            return err;
        };
    }
}
