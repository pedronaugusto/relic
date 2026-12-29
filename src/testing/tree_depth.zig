//! `core.maxTreeDepth` and `core.commitGraph`, which a repository gives its
//! object database: every walk of a tree stops at the one depth, and a
//! refreshed setting reaches the next walk, diff, checkout and merge.

const std = @import("std");
const expect = @import("shakedown").expect;
const Io = std.Io;
const Allocator = std.mem.Allocator;

const testgit = @import("git.zig");
const hash = @import("../hash/hash.zig");
const odb_mod = @import("../odb/odb.zig");
const repo_mod = @import("../repo/repo.zig");
const worktree = @import("../checkout/checkout.zig");
const diff = @import("../diff/diff.zig");
const ort = @import("../merge/ort.zig");
const merge = @import("../merge/merge.zig");
const rev_walk = @import("../walk/walk.zig");
const object_walk = @import("../walk/object/walk.zig");
const path_walk = @import("../rev_walk/path_walk.zig");
const describe = @import("../rev_walk/describe.zig");
const renames = @import("../worktree/renames.zig");
const snapshot = @import("../worktree/snapshot.zig");
const sparse_index = @import("../index/sparse_index.zig");
const sparse = @import("../patterns/sparse.zig");
const pathspec = @import("../patterns/pathspec.zig");
const fast_import = @import("../fast/importer.zig");
const archive = @import("../archive/archive.zig");
const grep = @import("../grep.zig");
const submodule = @import("../submodule/submodule.zig");

const Oid = hash.Oid;
const Repository = repo_mod.Repository;

/// A file five trees below the root.
const deep = "a/a/a/a/a/f";
/// A depth `deep` is within, and one it is past.
const within = 64;
const past = 3;

/// `main` is two commits that change `deep`, `topic` one that adds a file
/// beside it, and the index of `main` holds `deep` renamed: no two of the
/// trees are the same anywhere above it.
const Deep = struct {
    git: testgit.Repo,
    main: Oid,
    main_tree: Oid,
    base_tree: Oid,
    topic_tree: Oid,

    fn init(gpa: Allocator, io: Io) !Deep {
        var git = try testgit.Repo.init(gpa, io, &.{});
        errdefer git.deinit();
        try git.writeFile(io, deep, "one\n");
        try git.exec(io, &.{ "add", "-A" });
        try git.exec(io, &.{ "commit", "-q", "-m", "one" });
        try git.exec(io, &.{ "tag", "v1" });
        try git.exec(io, &.{ "checkout", "-q", "-b", "topic" });
        try git.writeFile(io, "a/a/a/a/a/beside", "beside\n");
        try git.exec(io, &.{ "add", "-A" });
        try git.exec(io, &.{ "commit", "-q", "-m", "topic" });
        try git.exec(io, &.{ "checkout", "-q", "-b", "changed", "v1" });
        try git.writeFile(io, deep, "two\n");
        try git.exec(io, &.{ "commit", "-q", "-a", "-m", "two" });
        const main = try oidOf(gpa, io, &git, "HEAD");
        const main_tree = try oidOf(gpa, io, &git, "HEAD^{tree}");
        const base_tree = try oidOf(gpa, io, &git, "v1^{tree}");
        const topic_tree = try oidOf(gpa, io, &git, "topic^{tree}");
        try git.exec(io, &.{ "mv", deep, "a/a/a/a/a/g" });
        return .{ .git = git, .main = main, .main_tree = main_tree, .base_tree = base_tree, .topic_tree = topic_tree };
    }

    fn deinit(d: *Deep) void {
        d.git.deinit();
        d.* = undefined;
    }

    fn setDepth(d: *Deep, io: Io, comptime depth: u32) !void {
        try d.git.exec(io, &.{ "config", "core.maxTreeDepth", std.fmt.comptimePrint("{d}", .{depth}) });
    }
};

fn oidOf(gpa: Allocator, io: Io, git: *testgit.Repo, rev: []const u8) !Oid {
    const text = try git.line(io, &.{ "rev-parse", rev });
    defer gpa.free(text);
    return Oid.parse(.sha1, text);
}

/// What walks a tree, each named for the function that counts its depth.
const Command = enum {
    walk_paths,
    path_walk,
    object_walk,
    diff_trees,
    diff_index,
    status,
    status_renames,
    checkout,
    merge_ort,
    merge_stages,
    sparse_index,
    describe_blob,
    snapshot,
    fast_import,
    attributes,
    archive,
    archive_pathspec,
    grep,
    submodule_branches,
};

fn run(gpa: Allocator, io: Io, d: *Deep, repo: *Repository, command: Command) !void {
    const db = repo.objectDatabase();
    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    switch (command) {
        .walk_paths => {
            var spec = try pathspec.parse(gpa, &.{deep});
            defer spec.deinit();
            var walk: rev_walk.Walk = .init(gpa, db);
            defer walk.deinit();
            walk.paths = &spec;
            try walk.push(d.main);
            _ = try walk.count(io);
        },
        .path_walk => {
            var spec = try pathspec.parse(gpa, &.{deep});
            defer spec.deinit();
            var walk = try path_walk.PathWalk.init(gpa, io, repo, .{ .include = &.{d.main} }, .{ .paths = &spec });
            defer walk.deinit();
            while (try walk.next(io)) |_| {}
        },
        .object_walk => {
            var found = try object_walk.missing(gpa, io, db, &.{d.main}, .{ .filter = .blob_none });
            defer found.deinit();
        },
        .diff_trees => {
            var changes = try diff.tree(gpa, io, db, .{ .old = d.base_tree, .new = d.main_tree }, .{});
            defer changes.deinit();
        },
        .diff_index => {
            var index = try repo.openIndex(io);
            defer index.deinit();
            var changes = try diff.index(gpa, io, db, .{ .tree = d.main_tree, .index = &index }, .{});
            defer changes.deinit();
        },
        .status, .status_renames => {
            var index = try repo.openIndex(io);
            defer index.deinit();
            const depth = db.maxTreeDepth();
            // The renames are asked for on their own, so the status they
            // start from is made within the limit.
            if (command == .status_renames) db.configureReads(.{ .use_commit_graph = true, .max_tree_depth = within });
            defer db.configureReads(.{ .use_commit_graph = true, .max_tree_depth = depth });
            var result = try worktree.status(gpa, io, d.git.dir, .{ .index = &index, .db = db }, .{
                .rules = .folder(null, null, .{ .without = &.{} }),
                .head_tree = d.main_tree,
                .programs = null,
            });
            defer result.deinit();
            if (command == .status) return;
            db.configureReads(.{ .use_commit_graph = true, .max_tree_depth = depth });
            const options = (try renames.configured(repo.configuration())).?;
            try renames.find(io, &result, .{ .index = &index, .db = db, .head_tree = d.main_tree }, options);
        },
        .checkout => {
            var index = try repo.openIndex(io);
            defer index.deinit();
            _ = try worktree.checkout(gpa, io, d.git.dir, .{ .index = &index, .db = db, .tree = d.main_tree, .mode = .force }, .{ .rules = .folder(null, null, .{ .without = &.{} }), .programs = null });
        },
        .merge_ort => {
            var merged = try ort.trees(gpa, io, db, .{ .base = d.base_tree, .ours = d.main_tree, .theirs = d.topic_tree }, .{});
            defer merged.deinit();
        },
        .merge_stages => {
            var merged = try merge.trees(gpa, io, db, .{ .base = d.base_tree, .ours = d.main_tree, .theirs = d.topic_tree }, .{});
            defer merged.deinit();
        },
        .sparse_index => {
            var index = try repo.openIndex(io);
            defer index.deinit();
            const depth = db.maxTreeDepth();
            // The index is made sparse within the limit, and expanded at it.
            db.configureReads(.{ .use_commit_graph = true, .max_tree_depth = within });
            defer db.configureReads(.{ .use_commit_graph = true, .max_tree_depth = depth });
            _ = try worktree.resetIndex(gpa, io, .{ .index = &index, .db = db, .tree = d.main_tree, .patterns = null });
            for (index.entries.items) |*entry| entry.skip_worktree = true;
            var top_only = try sparse.Patterns.fromText(gpa, "/*\n!/*/\n", .{ .cone = true });
            defer top_only.deinit();
            try std.testing.expect(try sparse_index.collapse(gpa, io, &index, db, &top_only));
            db.configureReads(.{ .use_commit_graph = true, .max_tree_depth = depth });
            try sparse_index.expand(gpa, io, &index, db, null);
        },
        .describe_blob => {
            const name = try describe.describe(gpa, io, repo, "changed:" ++ deep, .{ .tags = true, .grants = .none });
            defer gpa.free(name);
        },
        .snapshot => {
            var private = std.testing.tmpDir(.{ .iterate = true });
            defer private.cleanup();
            var store = try snapshot.Store.open(gpa, io, private.dir, .{});
            defer store.deinit(io);
            _ = try store.adoptTree(io, db, d.main_tree);
        },
        .fast_import => {
            var input: Io.Reader = .fixed("commit refs/heads/imported\ncommitter A <a@a> 1 +0000\ndata 0\nM 100644 inline " ++ deep ++ "\ndata 2\nx\n");
            var report = try fast_import.import(gpa, io, repo, &input, .{ .hooks = null, .force = true, .who = .{ .name = "Fixture", .email = "fixture@example.com", .when_secs = testgit.fixture_date, .offset_minutes = 0 } });
            report.deinit();
        },
        .attributes => {
            try d.git.exec(io, &.{ "config", "attr.tree", "changed" });
            var named = try Repository.open(gpa, io, d.git.dir, .{});
            defer named.deinit(io);
            try d.git.exec(io, &.{ "config", "--unset", "attr.tree" });
            var attrs = try named.loadAttrs(io);
            defer attrs.deinit();
        },
        .archive => try archive.archive(gpa, io, &out.writer, .{ .repo = repo, .treeish = d.main }, .{ .grants = .{ .programs = null, .hooks = null, .filters = .configured } }),
        .archive_pathspec => try archive.archive(gpa, io, &out.writer, .{ .repo = repo, .treeish = d.main }, .{ .pathspecs = &.{deep}, .grants = .{ .programs = null, .hooks = null, .filters = .configured } }),
        .submodule_branches => try submodule.createBranches(gpa, io, repo, .{ .name = "made", .start = "main" }, .{
            .hooks = null,
            .who = .{ .name = "Fixture", .email = "fixture@example.com", .when_secs = testgit.fixture_date, .offset_minutes = 0 },
        }),
        .grep => _ = try grep.grep(gpa, io, &out.writer, repo, .{ .patterns = &.{"two"}, .source = .{ .tree = .{ .oid = d.main } }, .threads = 1 }),
    }
}

test "a tree past core.maxTreeDepth is TreeTooDeep in every command that walks one" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var d = try Deep.init(gpa, io);
    defer d.deinit();
    inline for (.{ within, past }) |depth| {
        try d.setDepth(io, depth);
        var theirs = try d.git.capture(io, &.{ "ls-tree", "-r", "HEAD" });
        defer theirs.deinit(gpa);
        try expect.equal(depth == within, theirs.code == 0);
        var repo = try Repository.open(gpa, io, d.git.dir, .{});
        defer repo.deinit(io);
        for (std.enums.values(Command)) |command| {
            errdefer std.log.err("{t} at core.maxTreeDepth={d}", .{ command, depth });
            const done = run(gpa, io, &d, &repo, command);
            if (depth == within) try done else try expect.failure(error.TreeTooDeep, done);
        }
    }
}

test "a refreshed core.commitGraph and core.maxTreeDepth reach the next walk, diff, checkout and merge" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var d = try Deep.init(gpa, io);
    defer d.deinit();
    try d.git.exec(io, &.{ "commit-graph", "write", "--reachable" });
    // Only the graph has the first commit, so a walk says which it read.
    const first = try d.git.line(io, &.{ "rev-parse", "v1" });
    defer gpa.free(first);
    var path_buf: [64]u8 = undefined;
    try d.git.dir.deleteFile(io, try std.mem.print(&path_buf, ".git/objects/{s}/{s}", .{ first[0..2], first[2..] }));

    var repo = try Repository.open(gpa, io, d.git.dir, .{});
    defer repo.deinit(io);
    const db = repo.objectDatabase();
    const commands = [_]Command{ .diff_trees, .checkout, .merge_ort };
    try expect.equal(@as(usize, 2), try countFrom(gpa, io, db, d.main));
    for (commands) |command| try run(gpa, io, &d, &repo, command);

    try d.git.exec(io, &.{ "config", "core.commitGraph", "false" });
    try d.setDepth(io, past);
    // A handle keeps what it read until it is refreshed.
    try expect.equal(@as(usize, 2), try countFrom(gpa, io, db, d.main));
    for (commands) |command| try run(gpa, io, &d, &repo, command);

    try std.testing.expect(try repo.refreshConfig(io, .{}));
    try expect.failure(error.ObjectNotFound, countFrom(gpa, io, db, d.main));
    for (commands) |command| try expect.failure(error.TreeTooDeep, run(gpa, io, &d, &repo, command));
}

fn countFrom(gpa: Allocator, io: Io, db: *odb_mod.Odb, tip: Oid) !usize {
    var walk: rev_walk.Walk = .init(gpa, db);
    defer walk.deinit();
    try walk.push(tip);
    return walk.count(io);
}
