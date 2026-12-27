//! `backfill` against git 2.55's `git backfill`: two blobless clones of
//! one server, git backfilling one and this package the other, then hold
//! the same objects, promised the same ones, and got them in the same
//! batches -- each promisor pack holds the same objects as one of git's.
//!
//! The history is `t5620-backfill.sh`'s: four files at the root and in
//! `a`, `a/b`, `a/b/c`, `d` and `d/f`, two versions each over eight
//! commits; a side branch merged with files in `s`, and a branch never
//! merged with files in `o` and a `sparse:oid=` cone. The last commit of
//! `main` before the merge adds a submodule, which the walk passes by, and
//! a copy of `d/f` at `z/dup`, whose tree and blobs the walk takes at
//! `d/f` alone -- unless a cone takes in `z` and not `d`.

const std = @import("std");
const expect = @import("shakedown").expect;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const testing = std.testing;

const testgit = @import("git.zig");
const testremote = @import("remote.zig");
const repo_mod = @import("../repo/repo.zig");
const pathspec = @import("../patterns.zig").pathspec;
const backfill = @import("../transport/backfill.zig");
const testnet = @import("net.zig");
const order = @import("../text.zig").order;

const Server = struct {
    tmp: testing.TmpDir,
    url: []u8,
    env: std.process.Environ.Map,
    /// The case whose clone is in `clone` beside the repository served.
    last: ?struct { format: testgit.RefFormat, clone: []const []const u8, setup: []const []const []const u8 } = null,

    /// The server cloned in `format` and set up by git as `case` says: the
    /// last case's clone where that was made alike.
    fn cloned(s: *Server, gpa: Allocator, io: Io, format: testgit.RefFormat, case: Case) !Io.Dir {
        const kept = if (s.last) |last| last.format == format and sameWords(last.clone, case.clone) and last.setup.len == case.setup.len and for (last.setup, case.setup) |a, b| {
            if (!sameWords(a, b)) break false;
        } else true else false;
        if (!kept) {
            s.last = null;
            try s.tmp.dir.deleteTree(io, "clone");
            var argv: std.ArrayList([]const u8) = .empty;
            defer argv.deinit(gpa);
            try argv.appendSlice(gpa, &.{ "clone", "-q", "--filter=blob:none" });
            try argv.appendSlice(gpa, format.initArgs());
            try argv.appendSlice(gpa, case.clone);
            try argv.appendSlice(gpa, &.{ s.url, "clone" });
            gpa.free(try testremote.gitInputEnv(gpa, io, s.tmp.dir, &s.env, argv.items, "", true));
        }
        var clone = try s.tmp.dir.openDir(io, "clone", .{ .iterate = true });
        errdefer clone.close(io);
        if (!kept) for (case.setup) |args| gpa.free(try testremote.gitInputEnv(gpa, io, clone, &s.env, args, "", true));
        s.last = .{ .format = format, .clone = case.clone, .setup = case.setup };
        return clone;
    }

    fn deinit(s: *Server, gpa: Allocator) void {
        gpa.free(s.url);
        s.env.deinit();
        s.tmp.cleanup();
        s.* = undefined;
    }
};

fn sameWords(a: []const []const u8, b: []const []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| if (!std.mem.eql(u8, x, y)) return false;
    return true;
}

/// When the fixture's first commit is made; each one after is a minute on.
const dated_from: i64 = 1_700_000_000;

/// A server of a test's own: a copy of the one `builtServer` built.
fn served(gpa: Allocator, io: Io) !Server {
    const built = try builtServer(io);
    var tmp = testing.tmpDir(.{ .iterate = true });
    errdefer tmp.cleanup();
    try testgit.copyTree(gpa, io, built.dir, tmp.dir);
    const root = try testremote.absolutePath(gpa, io, tmp.dir);
    defer gpa.free(root);
    var env = try testremote.environ(gpa);
    errdefer env.deinit();
    return .{ .tmp = tmp, .url = try gpa.print("file://{s}/srv.git", .{root}), .env = env };
}

var built_server: ?testing.TmpDir = null;

/// The server's repository, `srv.git`, built by git the first time a test
/// asks for a server and copied for each: its commits' dates are fixed, so
/// every build was the same to the byte but for the files' times, and one is
/// some sixty processes of git's.
fn builtServer(io: Io) !*const testing.TmpDir {
    if (built_server) |*built| return built;
    // Kept to the run's end, past every test's leak check.
    const gpa = std.heap.page_allocator;
    var src = try testgit.Repo.init(gpa, io, &.{});
    defer src.deinit();
    // A minute between commits, from `dated_from`, for the date limits.
    var dated = try testgit.datedEnv(gpa, dated_from);
    defer dated.deinit();
    src.environ = &dated;
    var tick: i64 = dated_from;
    for ([_][]const u8{ "a/b/c", "d/f" }) |dir| try src.dir.createDirPath(io, dir);
    for (1..3) |i| for (1..5) |n| {
        for ([_][]const u8{ "", "a/", "a/b/", "a/b/c/", "d/", "d/f/" }) |dir| {
            const path = try gpa.print("{s}file.{d}.txt", .{ dir, n });
            defer gpa.free(path);
            const text = try gpa.print("Version {d} of file {s}{d}\n", .{ i, dir, n });
            defer gpa.free(text);
            try src.writeFile(io, path, text);
        }
        try src.exec(io, &.{ "add", "." });
        if (i == 2 and n == 4) {
            const tree = try src.line(io, &.{ "rev-parse", "HEAD:d/f" });
            defer gpa.free(tree);
            try src.exec(io, &.{ "read-tree", "--prefix=z/dup/", tree });
            const head = try src.line(io, &.{ "rev-parse", "HEAD" });
            defer gpa.free(head);
            const info = try gpa.print("160000,{s},sub", .{head});
            defer gpa.free(info);
            try src.exec(io, &.{ "update-index", "--add", "--cacheinfo", info });
        }
        const message = try gpa.print("Iteration {d}", .{n});
        defer gpa.free(message);
        tick += 60;
        try testgit.setDate(&dated, tick);
        try src.exec(io, &.{ "commit", "-q", "-m", message });
    };
    try src.exec(io, &.{ "checkout", "-q", "-b", "side" });
    try src.dir.createDirPath(io, "s");
    for (1..3) |v| {
        for (1..3) |n| {
            const path = try gpa.print("s/file.{d}.txt", .{n});
            defer gpa.free(path);
            const text = try gpa.print("Side version {d} of file {d}\n", .{ v, n });
            defer gpa.free(text);
            try src.writeFile(io, path, text);
        }
        try src.exec(io, &.{ "add", "." });
        tick += 60;
        try testgit.setDate(&dated, tick);
        try src.exec(io, &.{ "commit", "-q", "-m", "Side commit" });
    }
    try src.exec(io, &.{ "checkout", "-q", "main" });
    tick += 60;
    try testgit.setDate(&dated, tick);
    try src.exec(io, &.{ "merge", "-q", "--no-ff", "-m", "Merge side branch", "side" });
    try src.exec(io, &.{ "checkout", "-q", "-b", "other", "main~1" });
    try src.dir.createDirPath(io, "o");
    try src.writeFile(io, "o/file.1.txt", "Other content 1\n");
    try src.writeFile(io, "o/file.2.txt", "Other content 2\n");
    try src.writeFile(io, "cone", "/*\n!/*/\n/a/\n!/a/*/\n/a/b/\n/z/\n");
    try src.exec(io, &.{ "add", "." });
    tick += 60;
    try testgit.setDate(&dated, tick);
    try src.exec(io, &.{ "commit", "-q", "-m", "Other commit" });
    try src.exec(io, &.{ "checkout", "-q", "main" });

    var tmp = testing.tmpDir(.{ .iterate = true });
    errdefer tmp.cleanup();
    const root = try testremote.absolutePath(gpa, io, tmp.dir);
    defer gpa.free(root);
    const source = try testremote.absolutePath(gpa, io, src.dir);
    defer gpa.free(source);
    const bare = try gpa.print("{s}/srv.git", .{root});
    defer gpa.free(bare);
    try src.exec(io, &.{ "clone", "-q", "--bare", source, bare });
    try src.exec(io, &.{ "--git-dir", bare, "config", "uploadpack.allowFilter", "true" });
    try src.exec(io, &.{ "--git-dir", bare, "config", "uploadpack.allowAnySHA1InWant", "true" });
    built_server = tmp;
    return &built_server.?;
}

/// One backfill each way, from clones made and set up alike.
const Case = struct {
    /// What `git clone` is given besides the filter.
    clone: []const []const u8 = &.{"--no-checkout"},
    /// git commands run in both clones before the backfill.
    setup: []const []const []const u8 = &.{},
    /// `git backfill`'s arguments.
    args: []const []const u8 = &.{},
    inputs: backfill.Inputs = .{},
    paths: []const []const u8 = &.{},
    options: backfill.Options = .{},
};

const Twins = struct {
    tmp: testing.TmpDir,
    by_git: Io.Dir,
    by_relic: Io.Dir,

    /// `by-git` and `by-relic` copies of a clone made and set up by git, the
    /// same to the byte: a clone names no directory of its own, and another
    /// clone and setup is several processes of git's more. The clone is kept
    /// at `server` for the next case that clones and sets up alike. A copy's
    /// index, where there is one, is refreshed, as clean as git left the
    /// clone's.
    fn init(gpa: Allocator, io: Io, server: *Server, format: testgit.RefFormat, case: Case) !Twins {
        var clone = try server.cloned(gpa, io, format, case);
        defer clone.close(io);
        var tmp = testing.tmpDir(.{ .iterate = true });
        errdefer tmp.cleanup();
        var sides: [2]Io.Dir = undefined;
        for ([_][]const u8{ "by-git", "by-relic" }, &sides) |name, *side| {
            try tmp.dir.createDirPath(io, name);
            side.* = try tmp.dir.openDir(io, name, .{ .iterate = true });
            errdefer side.close(io);
            try testgit.copyTree(gpa, io, clone, side.*);
            if (side.access(io, ".git/index", .{})) |_| {
                gpa.free(try testremote.gitInputEnv(gpa, io, side.*, &server.env, &.{ "update-index", "-q", "--refresh" }, "", true));
            } else |err| switch (err) {
                error.FileNotFound => {},
                else => return err,
            }
        }
        return .{ .tmp = tmp, .by_git = sides[0], .by_relic = sides[1] };
    }

    fn deinit(t: *Twins, io: Io) void {
        t.by_git.close(io);
        t.by_relic.close(io);
        t.tmp.cleanup();
        t.* = undefined;
    }
};

fn sortedLines(gpa: Allocator, text: []const u8) ![]u8 {
    var lines: std.ArrayList([]const u8) = .empty;
    defer lines.deinit(gpa);
    var it = std.mem.tokenizeScalar(u8, text, '\n');
    while (it.next()) |line| try lines.append(gpa, line);
    order.bytes([]const u8, lines.items);
    return std.mem.join(gpa, "\n", lines.items);
}

/// The object names a version 2 pack index lists, a line each, as the
/// second column of `git show-index` says them, read here rather than by a
/// process of git's a pack: git reads every pack whole in `expectSame`'s
/// `rev-list --objects`. An index that is not one is refused.
fn indexedObjects(gpa: Allocator, idx: []const u8) ![]u8 {
    const header = 8 + 256 * 4;
    if (idx.len < header or !std.mem.eql(u8, idx[0..8], "\xfftOc\x00\x00\x00\x02")) return error.NotAPackIndex;
    var previous: u32 = 0;
    for (0..256) |i| {
        const count = std.mem.readInt(u32, idx[8 + 4 * i ..][0..4], .big);
        if (count < previous) return error.NotAPackIndex;
        previous = count;
    }
    const names = idx[header..];
    if (names.len < @as(usize, previous) * 20) return error.NotAPackIndex;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    for (0..previous) |i| try out.print(gpa, "{x}\n", .{names[20 * i ..][0..20]});
    return out.toOwnedSlice(gpa);
}

/// Each pack's objects, a pack to a paragraph, the packs sorted.
fn packs(gpa: Allocator, io: Io, dir: Io.Dir) ![]u8 {
    var pack_dir = try dir.openDir(io, ".git/objects/pack", .{ .iterate = true });
    defer pack_dir.close(io);
    var each: std.ArrayList([]u8) = .empty;
    defer {
        for (each.items) |p| gpa.free(p);
        each.deinit(gpa);
    }
    var it = pack_dir.iterate();
    while (try it.next(io)) |entry| {
        if (!std.mem.endsWith(u8, entry.name, ".idx")) continue;
        const idx = try pack_dir.readFileAlloc(io, entry.name, gpa, .unlimited);
        defer gpa.free(idx);
        const listed = try indexedObjects(gpa, idx);
        defer gpa.free(listed);
        try each.append(gpa, try sortedLines(gpa, listed));
    }
    order.bytes([]u8, each.items);
    return std.mem.join(gpa, "\n--\n", each.items);
}

fn expectSame(gpa: Allocator, io: Io, server: *Server, twins: *Twins) !void {
    var outputs: [2][2][]u8 = undefined;
    for ([_]Io.Dir{ twins.by_git, twins.by_relic }, 0..) |dir, i| {
        const listed = try testremote.gitInputEnv(gpa, io, dir, &server.env, &.{ "rev-list", "--objects", "--missing=print", "--all" }, "", true);
        defer gpa.free(listed);
        outputs[i][0] = try sortedLines(gpa, listed);
        outputs[i][1] = try packs(gpa, io, dir);
    }
    defer for (outputs) |pair| for (pair) |o| gpa.free(o);
    try testing.expectEqualStrings(outputs[0][0], outputs[1][0]);
    try testing.expectEqualStrings(outputs[0][1], outputs[1][1]);
}

fn run(gpa: Allocator, io: Io, server: *Server, format: testgit.RefFormat, case: Case) !void {
    var twins = try Twins.init(gpa, io, server, format, case);
    defer twins.deinit(io);
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(gpa);
    try argv.append(gpa, "backfill");
    try argv.appendSlice(gpa, case.args);
    gpa.free(try testremote.gitInputEnv(gpa, io, twins.by_git, &server.env, argv.items, "", true));

    var repo = try repo_mod.Repository.open(gpa, io, twins.by_relic, .{});
    defer repo.deinit(io);
    var paths = try pathspec.parse(gpa, case.paths);
    defer paths.deinit();
    var inputs = case.inputs;
    if (case.paths.len != 0) inputs.paths = &paths;
    var options = case.options;
    options.lazy.means = .{ .programs = .{ .environ = &server.env }, .network = &testnet.network };
    const said = try std.mem.join(gpa, " ", argv.items);
    defer gpa.free(said);
    _ = backfill.backfill(gpa, io, &repo, inputs, options) catch |err| {
        std.debug.print("{s}: {t}\n", .{ said, err });
        return err;
    };
    expectSame(gpa, io, server, &twins) catch |err| {
        std.debug.print("{s} differs\n", .{said});
        return err;
    };
}

/// `cases` against git in each ref format git writes, each format from a
/// server of its own. A test is a few comparisons: each one runs git's
/// backfill and a listing of every pack in two copies of a clone, and those
/// processes are slow to start on macOS and Windows.
fn eachFormat(comptime cases: []const Case) !void {
    try testgit.eachRefFormat(struct {
        fn f(format: testgit.RefFormat) !void {
            const gpa = testing.allocator;
            const io = testing.io;
            var server = try served(gpa, io);
            defer server.deinit(gpa);
            for (cases) |case| try run(gpa, io, &server, format, case);
        }
    }.f);
}

test "backfill fetches what git's does, in git's batches: HEAD, ranges with and without their edges" {
    try eachFormat(&.{
        .{},
        .{ .args = &.{"--min-batch-size=5"}, .options = .{ .min_batch_size = 5 } },
        .{ .args = &.{ "--min-batch-size=1", "main~3..main" }, .inputs = .{ .include = &.{"main"}, .exclude = &.{"main~3"} }, .options = .{ .min_batch_size = 1 } },
        .{ .args = &.{ "--no-include-edges", "main~3..main" }, .inputs = .{ .include = &.{"main"}, .exclude = &.{"main~3"} }, .options = .{ .include_edges = false } },
    });
}

test "backfill fetches what git's does from several tips, all branches and the first parent" {
    try eachFormat(&.{
        .{ .args = &.{ "--min-batch-size=1", "origin/other", "^main" }, .inputs = .{ .include = &.{"origin/other"}, .exclude = &.{"main"} }, .options = .{ .min_batch_size = 1 } },
        .{ .args = &.{ "--min-batch-size=1", "main", "^origin/side" }, .inputs = .{ .include = &.{"main"}, .exclude = &.{"origin/side"} }, .options = .{ .min_batch_size = 1 } },
        .{ .args = &.{ "--min-batch-size=3", "main", "origin/side", "origin/other" }, .inputs = .{ .include = &.{ "main", "origin/side", "origin/other" } }, .options = .{ .min_batch_size = 3 } },
        .{ .args = &.{ "--first-parent", "--min-batch-size=1", "main" }, .inputs = .{ .include = &.{"main"} }, .options = .{ .first_parent = true, .min_batch_size = 1 } },
        .{ .args = &.{ "--first-parent", "--min-batch-size=1", "main", "^main~4" }, .inputs = .{ .include = &.{"main"}, .exclude = &.{"main~4"} }, .options = .{ .first_parent = true, .min_batch_size = 1 } },
    });
}

test "backfill limited by date fetches what git's does: --since, --until and --since-as-filter" {
    // The fixture's commits are a minute apart from `dated_from`; the
    // fifth is at +300.
    try eachFormat(&.{
        .{ .args = &.{ "--min-batch-size=1", "--since=@1700000300", "main" }, .inputs = .{ .include = &.{"main"} }, .options = .{ .min_batch_size = 1, .max_age = dated_from + 300 } },
        .{ .args = &.{ "--min-batch-size=1", "--until=@1700000300", "main" }, .inputs = .{ .include = &.{"main"} }, .options = .{ .min_batch_size = 1, .min_age = dated_from + 300 } },
        .{ .args = &.{ "--min-batch-size=1", "--since=@1700000300", "main", "^main~6" }, .inputs = .{ .include = &.{"main"}, .exclude = &.{"main~6"} }, .options = .{ .min_batch_size = 1, .max_age = dated_from + 300 } },
        .{ .args = &.{ "--min-batch-size=1", "--since-as-filter=@1700000300", "main" }, .inputs = .{ .include = &.{"main"} }, .options = .{ .min_batch_size = 1, .max_age_as_filter = dated_from + 300 } },
    });
}

test "backfill under a pathspec walks the commits and the paths git's does, plain paths compared as git compares them" {
    const gpa = testing.allocator;
    const io = testing.io;
    var server = try served(gpa, io);
    defer server.deinit(gpa);
    for ([_]Case{
        .{ .args = &.{ "--min-batch-size=1", "--", "d/f" }, .paths = &.{"d/f"}, .options = .{ .min_batch_size = 1 } },
        .{ .args = &.{ "--min-batch-size=1", "--", "d/f", "a" }, .paths = &.{ "d/f", "a" }, .options = .{ .min_batch_size = 1 } },
        .{ .args = &.{ "--min-batch-size=1", "--", "d/file.*.txt" }, .paths = &.{"d/file.*.txt"}, .options = .{ .min_batch_size = 1 } },
        .{ .args = &.{ "--min-batch-size=1", "--", "a/b/file.1.txt", "z/dup" }, .paths = &.{ "a/b/file.1.txt", "z/dup" }, .options = .{ .min_batch_size = 1 } },
        .{ .args = &.{ "--", "d/" }, .paths = &.{"d/"} },
        .{ .args = &.{ "--", "." }, .paths = &.{"."} },
        .{ .args = &.{ "--min-batch-size=1", "--", ":/a/b" }, .paths = &.{":/a/b"}, .options = .{ .min_batch_size = 1 } },
        .{ .args = &.{ "--min-batch-size=1", "--", ":!a" }, .paths = &.{":!a"}, .options = .{ .min_batch_size = 1 } },
        .{ .args = &.{ "--min-batch-size=1", "main~2..main", "--", "s" }, .inputs = .{ .include = &.{"main"}, .exclude = &.{"main~2"} }, .paths = &.{"s"}, .options = .{ .min_batch_size = 1 } },
    }) |case| try run(gpa, io, &server, .files, case);
}

test "backfill within the sparse checkout, in cone mode and not, or a sparse:oid filter's cone" {
    const gpa = testing.allocator;
    const io = testing.io;
    var server = try served(gpa, io);
    defer server.deinit(gpa);
    for ([_]Case{
        .{ .clone = &.{"--sparse"}, .args = &.{"--min-batch-size=1"}, .options = .{ .min_batch_size = 1 } },
        .{ .clone = &.{"--sparse"}, .setup = &.{&.{ "sparse-checkout", "set", "d" }}, .args = &.{"--min-batch-size=1"}, .options = .{ .min_batch_size = 1 } },
        .{ .clone = &.{"--sparse"}, .setup = &.{&.{ "sparse-checkout", "set", "a/b", "z" }}, .args = &.{ "--sparse", "--min-batch-size=1" }, .options = .{ .sparse = true, .min_batch_size = 1 } },
        .{ .clone = &.{"--sparse"}, .setup = &.{&.{ "sparse-checkout", "set", "d" }}, .args = &.{"--no-sparse"}, .options = .{ .sparse = false } },
        .{ .setup = &.{ &.{ "sparse-checkout", "set", "--no-cone", "**/file.1.txt" }, &.{ "checkout", "-q", "main" } }, .args = &.{"--min-batch-size=1"}, .options = .{ .min_batch_size = 1 } },
        .{ .setup = &.{ &.{ "sparse-checkout", "set", "--no-cone", "**/file*", "!**/file.1.txt", "/d/" }, &.{ "checkout", "-q", "main" } }, .args = &.{"--min-batch-size=1"}, .options = .{ .min_batch_size = 1 } },
        .{ .setup = &.{ &.{ "sparse-checkout", "set", "--no-cone", "/a/", "/file.2.txt" }, &.{ "checkout", "-q", "main" } }, .args = &.{"--min-batch-size=1"}, .options = .{ .min_batch_size = 1 } },
        .{ .args = &.{ "--min-batch-size=1", "--filter=sparse:oid=origin/other:cone", "--objects" }, .options = .{ .min_batch_size = 1, .filter = "sparse:oid=origin/other:cone" } },
        .{ .args = &.{ "--min-batch-size=1", "--filter=blob:none", "--objects" }, .options = .{ .min_batch_size = 1, .filter = "blob:none" } },
        .{ .args = &.{ "--min-batch-size=1", "--objects", "--filter=combine:tree:0+object:type=blob" }, .options = .{ .min_batch_size = 1, .filter = "combine:tree:0+object:type=blob" } },
    }) |case| try run(gpa, io, &server, .files, case);
}

test "backfill refuses what git refuses: a blob size limit, a filter the path walk lacks, sparse checkout with no patterns, two sets of sparse patterns" {
    const gpa = testing.allocator;
    const io = testing.io;
    var server = try served(gpa, io);
    defer server.deinit(gpa);
    const cases = [_]struct { Case, anyerror }{
        .{ .{ .args = &.{ "--objects", "--filter=blob:limit=10m" }, .options = .{ .filter = "blob:limit=10m" } }, error.BlobSizeLimit },
        .{ .{ .args = &.{ "--objects", "--filter=tree:1" }, .options = .{ .filter = "tree:1" } }, error.FilterNotSupported },
        .{ .{ .args = &.{"--sparse"}, .options = .{ .sparse = true } }, error.NoSparseCheckout },
        .{ .{ .setup = &.{&.{ "config", "core.sparseCheckout", "true" }} }, error.NoSparseCheckout },
        .{ .{ .clone = &.{"--sparse"}, .args = &.{ "--objects", "--filter=sparse:oid=origin/other:cone" }, .options = .{ .filter = "sparse:oid=origin/other:cone" } }, error.SparseFilterWithPatterns },
        .{ .{ .args = &.{ "--objects", "--filter=sparse:oid=main:file.1.txt" }, .options = .{ .filter = "sparse:oid=main:file.1.txt" } }, error.SparseFilterNotCone },
    };
    for (cases) |case| {
        var twins = try Twins.init(gpa, io, &server, .files, case[0]);
        defer twins.deinit(io);
        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(gpa);
        try argv.append(gpa, "backfill");
        try argv.appendSlice(gpa, case[0].args);
        try expect.failure(error.GitFailed, testremote.gitInputEnv(gpa, io, twins.by_git, &server.env, argv.items, "", false));
        var repo = try repo_mod.Repository.open(gpa, io, twins.by_relic, .{});
        defer repo.deinit(io);
        var options = case[0].options;
        options.lazy.means = .{ .programs = .{ .environ = &server.env }, .network = &testnet.network };
        try expect.failure(case[1], backfill.backfill(gpa, io, &repo, case[0].inputs, options));
        try expectSame(gpa, io, &server, &twins);
    }
}
