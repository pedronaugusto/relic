//! A file under a filter its repository requires, met by an operation that
//! may run none: git has no such caller, and stops where the filter fails.
//! Every operation that would read the file or write one names it an error,
//! and leaves the index and the files as they were. And the same file, with
//! its filter lent, among every other setting a working tree is read by.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const testing = std.testing;

const expect = @import("shakedown").expect;
const suite = @import("helpers.zig");
const testgit = @import("git.zig");
const history = @import("history.zig");
const fs = @import("../fs/fs.zig");
const hash = @import("../hash/hash.zig");
const index_mod = @import("../index/index.zig");
const repo_mod = @import("../repo/repo.zig");
const worktree = @import("../checkout/checkout.zig");
const reset = @import("../worktree/reset.zig");
const stash = @import("../commit/stash.zig");
const three_way = @import("../merge/three_way.zig");
const describe = @import("../rev_walk/describe.zig");
const apply = @import("../patch/apply.zig");
const rebase = @import("../rebase/rebase.zig");
const remove = @import("../stage/remove.zig");
const archive = @import("../archive/archive.zig");
const snapshot = @import("../worktree/snapshot.zig");
const program = @import("../process.zig").program;

const long_ago: Io.File.SetTimestampsOptions = .{ .modify_timestamp = .{ .new = .{ .nanoseconds = 1_000_000_000 * std.time.ns_per_s } } };

/// `a.up` stored in capitals and lower case on the disk, as the filter `up`
/// has it, and `topic` with another. The file's time is not the index's, so
/// only its content says that nothing changed.
fn filtered(gpa: Allocator, io: Io, required: bool) !testgit.Repo {
    const upper = try testgit.fixtureCommand(gpa, suite.path(.process_fixture), "upper");
    defer gpa.free(upper);
    const lower = try testgit.fixtureCommand(gpa, suite.path(.process_fixture), "lower");
    defer gpa.free(lower);
    var git = try testgit.Repo.init(gpa, io, &.{});
    errdefer git.deinit();
    try git.writeFile(io, ".gitattributes", "*.up filter=up\n");
    try git.writeFile(io, "a.up", "HELLO\n");
    try git.exec(io, &.{ "add", "-A" });
    try git.exec(io, &.{ "commit", "-q", "-m", "base" });
    try git.exec(io, &.{ "checkout", "-q", "-b", "topic" });
    try git.writeFile(io, "a.up", "TOPIC\n");
    try git.exec(io, &.{ "commit", "-q", "-a", "-m", "topic" });
    try git.exec(io, &.{ "checkout", "-q", "main" });
    try git.setConfig(io, "filter.up.clean", upper);
    try git.setConfig(io, "filter.up.smudge", lower);
    if (required) try git.setConfig(io, "filter.up.required", "true");
    try git.writeFile(io, "a.up", "hello\n");
    try fs.setTimestamps(io, git.dir, "a.up", long_ago);
    return git;
}

/// What a refused operation leaves alone. The caller's.
fn stateOf(gpa: Allocator, io: Io, git: *testgit.Repo) ![]u8 {
    const entries = try git.run(io, &.{ "ls-files", "-s" });
    defer gpa.free(entries);
    const refs = try git.run(io, &.{ "for-each-ref", "--format=%(refname) %(objectname)" });
    defer gpa.free(refs);
    const file = try git.readFile(io, "a.up");
    defer gpa.free(file);
    return std.mem.concat(gpa, u8, &.{ entries, refs, file });
}

const Operation = enum {
    status,
    compare,
    add,
    checkout,
    write_paths,
    fast_forward,
    reset,
    stash,
    remove,
    describe,
    apply,
    rebase,
    archive,
    snapshot,

    /// Whether the operation is told the index, and so may be told one that
    /// is not the repository's.
    fn takesIndex(o: Operation) bool {
        return switch (o) {
            .status, .compare, .add, .checkout, .write_paths, .fast_forward, .reset => true,
            .stash, .remove, .describe, .apply, .rebase, .archive, .snapshot => false,
        };
    }

    /// Run it with no filter, on `index` where it takes one.
    fn run(o: Operation, gpa: Allocator, io: Io, repo: *repo_mod.Repository, index: *index_mod.Index, topic: hash.Oid) !void {
        const wt = repo.workDirectory().?;
        const db = repo.objectDatabase();
        const topic_tree = try repo.commitTree(io, topic);
        var state = try repo.loadWorktree(io, .{ .filters = .none });
        defer state.deinit(io);
        const rules = state.rules();
        switch (o) {
            .status => {
                var found = try worktree.status(gpa, io, wt, .{ .index = index, .db = db }, .{ .rules = rules, .head_tree = try repo.headTree(io), .programs = null });
                found.deinit();
            },
            .compare => _ = try worktree.differsFromIndex(gpa, io, wt, .{ .index = index, .entry = index.find("a.up").?.*, .db = db, .programs = null }, rules),
            .add => _ = try worktree.addAll(gpa, io, wt, .{ .index = index, .db = db }, .{ .rules = rules, .programs = null }),
            .checkout => _ = try worktree.checkout(gpa, io, wt, .{ .index = index, .db = db, .tree = topic_tree }, .{ .rules = rules, .programs = null }),
            .write_paths => {
                const entry = index.find("a.up").?.*;
                _ = try worktree.writePaths(gpa, io, wt, .{ .index = index, .db = db, .writes = &.{
                    .{ .path = "a.up", .blob = .{ .mode = entry.mode, .oid = entry.oid } },
                } }, .{ .rules = rules, .programs = null });
            },
            .fast_forward => {
                var moved = try three_way.fastForward(gpa, io, repo, .{ .index = index, .old = try repo.headTree(io), .new = topic_tree }, .{ .filters = null, .programs = null });
                moved.deinit();
            },
            .reset => try reset.toTree(gpa, io, repo, .{ .index = index, .tree = topic_tree, .mode = .merge, .filters = null, .programs = null }),
            .stash => _ = try stash.push(io, repo, .{ .who = history.who, .filters = null, .programs = null }),
            .remove => {
                var gone = try remove.remove(gpa, io, repo, .{ .pathspecs = &.{"a.up"}, .filters = null, .programs = null });
                gone.deinit();
            },
            .describe => gpa.free(try describe.head(gpa, io, repo, .{ .always = true, .dirty = "-dirty", .filters = null, .programs = null })),
            .apply => {
                var applied = try apply.apply(gpa, io, repo, "diff --git a/a.up b/a.up\n--- a/a.up\n+++ b/a.up\n@@ -1 +1 @@\n-HELLO\n+THERE\n", .{ .filters = null, .programs = null });
                applied.deinit();
            },
            .rebase => try rebase.requireClean(gpa, io, repo, .{ .filters = null, .programs = null }),
            .archive => {
                var out: Io.Writer.Allocating = .init(gpa);
                defer out.deinit();
                try archive.archive(gpa, io, &out.writer, .{ .repo = repo, .treeish = topic }, .{ .programs = null });
            },
            .snapshot => {
                var private = testing.tmpDir(.{ .iterate = true });
                defer private.cleanup();
                var store = try snapshot.Store.open(gpa, io, private.dir, .{});
                defer store.deinit(io);
                _ = try store.capture(io, .{ .repository = repo }, .{ .programs = null });
            },
        }
    }
};

test "a file under a required filter with no driver is refused by every command, in the repository's index and in a caller's" {
    const gpa = testing.allocator;
    const io = testing.io;
    var git = try filtered(gpa, io, true);
    defer git.deinit();
    const topic = try history.oidOf(gpa, io, &git, "topic");
    const before = try stateOf(gpa, io, &git);
    defer gpa.free(before);
    for (std.enums.values(Operation)) |operation| for ([_]bool{ false, true }) |callers| {
        if (callers and !operation.takesIndex()) continue;
        errdefer std.debug.print("{t}, {s} index\n", .{ operation, if (callers) "a caller's" else "the repository's" });
        var repo = try repo_mod.Repository.open(gpa, io, git.dir, .{});
        defer repo.deinit(io);
        if (callers) {
            // Read apart from the lock and never written.
            var own = try repo.openIndex(io);
            defer own.deinit();
            try expect.failure(error.UnsupportedAttribute, operation.run(gpa, io, &repo, &own, topic));
        } else if (operation.takesIndex()) {
            var locked = try repo.lockIndex(io);
            defer locked.deinit(io);
            try expect.failure(error.UnsupportedAttribute, operation.run(gpa, io, &repo, &locked.index, topic));
        } else {
            var unused: index_mod.Index = .initEmpty(gpa, repo.objectFormat());
            defer unused.deinit();
            try expect.failure(error.UnsupportedAttribute, operation.run(gpa, io, &repo, &unused, topic));
        }
        const after = try stateOf(gpa, io, &git);
        defer gpa.free(after);
        try testing.expectEqualStrings(before, after);
    };
}

test "a rebase asks a required filter before it calls the tree clean" {
    const gpa = testing.allocator;
    const io = testing.io;
    var env = try testgit.isolatedEnviron(gpa, testgit.no_home);
    defer env.deinit();
    const programs: program.Programs = .{ .environ = &env };
    for ([_]bool{ true, false }) |required| {
        var git = try filtered(gpa, io, required);
        defer git.deinit();
        var repo = try repo_mod.Repository.open(gpa, io, git.dir, .{});
        defer repo.deinit(io);
        var drivers = try repo.loadFilters(io, .{});
        defer drivers.deinit(io);

        // Nothing runs: refused where the filter is required, and read as it
        // lies on the disk, which is not what is stored, where it is not.
        const alone = if (required) error.UnsupportedAttribute else error.DirtyWorktree;
        try expect.failure(alone, rebase.requireClean(gpa, io, &repo, .{ .filters = null, .programs = null }));
        // Asked, it says what git's says.
        try rebase.requireClean(gpa, io, &repo, .{ .filters = &drivers, .programs = programs });
        try git.writeFile(io, "a.up", "other\n");
        try expect.failure(error.DirtyWorktree, rebase.requireClean(gpa, io, &repo, .{ .filters = &drivers, .programs = programs }));
        const theirs = try git.run(io, &.{ "status", "--porcelain" });
        defer gpa.free(theirs);
        try testing.expectEqualStrings(" M a.up\n", theirs);
        try git.writeFile(io, "a.up", "hello\n");
        const clean = try git.run(io, &.{ "status", "--porcelain" });
        defer gpa.free(clean);
        try testing.expectEqualStrings("", clean);
    }
}

/// `git status --porcelain --untracked-files=all` of a status with no
/// submodule and no rename. The caller's.
fn porcelain(gpa: Allocator, status: *const worktree.Status) ![]u8 {
    var tracked: std.ArrayList(u8) = .empty;
    defer tracked.deinit(gpa);
    var untracked: std.ArrayList(u8) = .empty;
    defer untracked.deinit(gpa);
    for (status.entries) |entry| {
        if (entry.unstaged == .untracked) {
            try untracked.print(gpa, "?? {s}\n", .{entry.path});
        } else try tracked.print(gpa, "{c}{c} {s}\n", .{ try letter(entry.staged), try letter(entry.unstaged), entry.path });
    }
    return std.mem.concat(gpa, u8, &.{ tracked.items, untracked.items });
}

fn letter(change: worktree.Change) !u8 {
    return switch (change) {
        .unmodified => ' ',
        .added => 'A',
        .modified => 'M',
        .deleted => 'D',
        .type_changed => 'T',
        .untracked, .ignored, .renamed, .copied => error.TestUnexpectedResult,
    };
}

test "status, add and a file brought back are what git says, in a repository of every setting" {
    const gpa = testing.allocator;
    const io = testing.io;
    var env = try testgit.isolatedEnviron(gpa, testgit.no_home);
    defer env.deinit();
    const programs: program.Programs = .{ .environ = &env };
    var ours = try filtered(gpa, io, true);
    defer ours.deinit();
    for ([_][2][]const u8{
        .{ "core.autocrlf", "input" },
        .{ "core.checkStat", "minimal" },
        .{ "core.trustctime", "false" },
        .{ "core.fileMode", "false" },
        .{ "core.bigFileThreshold", "64" },
    }) |setting| try ours.setConfig(io, setting[0], setting[1]);
    for ([_][3][]const u8{
        .{ "core.excludesFile", ".git/person-excludes", "*.person\n" },
        .{ "core.attributesFile", ".git/person-attributes", "*.dos text eol=crlf\n" },
    }) |file| {
        try ours.writeFile(io, file[1], file[2]);
        const path = try ours.dir.realPathFileAlloc(io, file[1], gpa);
        defer gpa.free(path);
        try ours.setConfig(io, file[0], path);
    }
    try ours.writeFile(io, ".git/info/exclude", "*.here\n");
    try ours.writeFile(io, ".git/info/attributes", "*.id ident\n");
    try ours.writeFile(io, ".gitignore", "*.log\n");
    for ([_][]const u8{ "same", "changed", "gone", "sub/crlf.dos", "sub/large", "x.id" }) |path| try ours.writeFile(io, path, "one\n");
    try ours.exec(io, &.{ "add", "-A" });
    try ours.exec(io, &.{ "commit", "-q", "-m", "every setting" });
    try ours.writeFile(io, "changed", "two\r\n");
    try ours.writeFile(io, "sub/crlf.dos", "one\r\ntwo\r\n");
    try ours.writeFile(io, "sub/large", "a line longer than the threshold, and so never held in memory whole\n");
    try ours.writeFile(io, "x.id", "$Id: an older name $\n");
    try ours.writeFile(io, "a.up", "changed\n");
    try ours.writeFile(io, "new.up", "new\n");
    try ours.writeFile(io, "new", "new\n");
    for ([_][]const u8{ "a.person", "a.here", "a.log" }) |path| try ours.writeFile(io, path, "ignored\n");
    try ours.dir.deleteFile(io, "gone");
    var theirs = try testgit.Repo.copyOfUnrefreshed(gpa, io, &ours);
    defer theirs.deinit();

    var repo = try repo_mod.Repository.open(gpa, io, ours.dir, .{});
    defer repo.deinit(io);
    var state = try repo.loadWorktree(io, .{ .filters = .configured });
    defer state.deinit(io);
    const rules = state.rules();
    const db = repo.objectDatabase();
    for ([_]bool{ false, true }) |staged| {
        errdefer std.debug.print("{s}\n", .{if (staged) "after the add" else "before the add"});
        if (staged) {
            try theirs.exec(io, &.{ "add", "-A" });
            var locked = try repo.lockIndex(io);
            defer locked.deinit(io);
            _ = try worktree.addAll(gpa, io, ours.dir, .{ .index = &locked.index, .db = db }, .{ .rules = rules, .programs = programs });
            try locked.commit(io);
        }
        const said = try theirs.run(io, &.{ "status", "--porcelain", "--no-renames", "--untracked-files=all" });
        defer gpa.free(said);
        var index = try repo.openIndex(io);
        defer index.deinit();
        var status = try worktree.status(gpa, io, ours.dir, .{ .index = &index, .db = db }, .{ .rules = rules, .head_tree = try repo.headTree(io), .programs = programs });
        defer status.deinit();
        const text = try porcelain(gpa, &status);
        defer gpa.free(text);
        try testing.expectEqualStrings(said, text);
        const named = try theirs.run(io, &.{ "ls-files", "-s" });
        defer gpa.free(named);
        const held = try ours.run(io, &.{ "ls-files", "-s" });
        defer gpa.free(held);
        try testing.expectEqualStrings(named, held);
    }

    // Each written again from the index, through the same settings.
    const paths = [_][]const u8{ "a.up", "changed", "new.up", "sub/crlf.dos", "sub/large", "x.id" };
    {
        var locked = try repo.lockIndex(io);
        defer locked.deinit(io);
        var writes: [paths.len]worktree.PathWrite = undefined;
        for (paths, &writes) |path, *write| {
            const entry = locked.index.find(path).?;
            write.* = .{ .path = path, .blob = .{ .mode = entry.mode, .oid = entry.oid } };
            try ours.dir.deleteFile(io, path);
            try theirs.dir.deleteFile(io, path);
        }
        _ = try worktree.writePaths(gpa, io, ours.dir, .{ .index = &locked.index, .db = db, .writes = &writes }, .{ .rules = rules, .programs = programs });
        try locked.commit(io);
    }
    try theirs.exec(io, &([_][]const u8{ "checkout", "--" } ++ paths));
    for (paths) |path| {
        const a = try theirs.readFile(io, path);
        defer gpa.free(a);
        const b = try ours.readFile(io, path);
        defer gpa.free(b);
        try testing.expectEqualStrings(a, b);
    }
}
