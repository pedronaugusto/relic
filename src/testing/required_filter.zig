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
const Grants = @import("../repo/grants.zig").Grants;
const worktree = @import("../checkout/checkout.zig");
const reset = @import("../worktree/reset.zig");
const merging = @import("../commit/merging.zig");
const sequencer = @import("../commit/sequencer.zig");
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
    const file = try git.readOptional(io, "a.up");
    defer if (file) |text| gpa.free(text);
    return std.mem.concat(gpa, u8, &.{ entries, refs, file orelse "(gone)" });
}

const Operation = enum {
    status,
    compare,
    add,
    checkout,
    write_paths,
    fast_forward,
    reset,
    reset_merge,
    merge,
    cherry_pick,
    stash,
    stash_create,
    autostash,
    remove,
    describe,
    apply,
    require_clean,
    rebase,
    archive,
    snapshot,

    /// Whether the operation is told the index, and so may be told one that
    /// is not the repository's.
    fn takesIndex(o: Operation) bool {
        return switch (o) {
            .status, .compare, .add, .checkout, .write_paths, .fast_forward, .reset => true,
            .reset_merge, .merge, .cherry_pick, .stash, .stash_create, .autostash, .remove, .describe, .apply, .require_clean, .rebase, .archive, .snapshot => false,
        };
    }

    /// Whether the operation is told what it may run in a `Grants`. The rest
    /// are the engine's, told their filters in their rules, and a snapshot.
    fn takesGrants(o: Operation) bool {
        return switch (o) {
            .status, .compare, .add, .checkout, .write_paths, .snapshot => false,
            .fast_forward, .reset, .reset_merge, .merge, .cherry_pick, .stash, .stash_create, .autostash, .remove, .describe, .apply, .require_clean, .rebase, .archive => true,
        };
    }

    /// Run it with `grants`, or with no filter where it takes none, on
    /// `index` where it takes one.
    fn run(o: Operation, gpa: Allocator, io: Io, repo: *repo_mod.Repository, index: *index_mod.Index, topic: hash.Oid, grants: Grants) !void {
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
            .checkout => _ = try worktree.checkout(gpa, io, wt, .{ .index = index, .db = db, .tree = topic_tree, .mode = .replace_staged }, .{ .rules = rules, .programs = null }),
            .write_paths => {
                const entry = index.find("a.up").?.*;
                _ = try worktree.writePaths(gpa, io, wt, .{ .index = index, .db = db, .writes = &.{
                    .{ .path = "a.up", .blob = .{ .mode = entry.mode, .oid = entry.oid } },
                } }, .{ .rules = rules, .programs = null });
            },
            .fast_forward => {
                var moved = try three_way.fastForward(gpa, io, repo, .{ .index = index, .old = try repo.headTree(io), .new = topic_tree }, .{ .grants = grants });
                moved.deinit();
            },
            .reset => try reset.toTree(gpa, io, repo, .{ .index = index, .tree = topic_tree, .mode = .merge, .grants = grants }),
            .reset_merge => try sequencer.resetMerge(gpa, io, repo, topic, .{ .who = history.who, .grants = grants }),
            .merge => {
                var merged = try merging.start(gpa, io, repo, try merging.resolve(gpa, io, repo, "topic"), .{ .who = history.who, .grants = grants });
                merged.deinit();
            },
            .cherry_pick => {
                var picked = try sequencer.pick(gpa, io, repo, &.{topic}, .{ .who = history.who, .allow_ff = true, .grants = grants });
                picked.deinit();
            },
            .stash => _ = try stash.push(io, repo, .{ .who = history.who, .grants = grants }),
            .stash_create => _ = try stash.create(io, repo, .{ .who = history.who, .grants = grants }),
            .autostash => _ = try stash.createAutostash(io, repo, .{ .ref = .merge_autostash }, .{ .who = history.who, .grants = grants }),
            .remove => {
                var gone = try remove.remove(gpa, io, repo, .{ .pathspecs = &.{"a.up"}, .grants = grants });
                gone.deinit();
            },
            .describe => gpa.free(try describe.head(gpa, io, repo, .{ .always = true, .dirty = "-dirty", .grants = grants })),
            .apply => {
                var applied = try apply.apply(gpa, io, repo, "diff --git a/a.up b/a.up\n--- a/a.up\n+++ b/a.up\n@@ -1 +1 @@\n-HELLO\n+THERE\n", .{ .grants = grants });
                applied.deinit();
            },
            .require_clean => try rebase.requireClean(gpa, io, repo, .{ .grants = grants }),
            .rebase => {
                var rebased = try rebase.start(gpa, io, repo, topic, .{ .who = history.who, .onto_name = "topic", .grants = grants });
                rebased.deinit();
            },
            .archive => {
                var out: Io.Writer.Allocating = .init(gpa);
                defer out.deinit();
                try archive.archive(gpa, io, &out.writer, .{ .repo = repo, .treeish = topic }, .{ .grants = grants });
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
    // The drivers the configuration names, without the permission to start
    // one, refuse as none do.
    const without_programs: Grants = .{ .programs = null, .hooks = null, .filters = .configured };
    for (std.enums.values(Operation)) |operation| for ([_]bool{ false, true }) |callers| for ([_]Grants{ .none, without_programs }) |grants| {
        if (callers and !operation.takesIndex()) continue;
        if (grants.filters == .configured and !operation.takesGrants()) continue;
        errdefer std.debug.print("{t}, {s} index, filters {t}\n", .{ operation, if (callers) "a caller's" else "the repository's", grants.filters });
        var repo = try repo_mod.Repository.open(gpa, io, git.dir, .{});
        defer repo.deinit(io);
        if (callers) {
            // Read apart from the lock and never written.
            var own = try repo.openIndex(io);
            defer own.deinit();
            try expect.failure(error.UnsupportedAttribute, operation.run(gpa, io, &repo, &own, topic, grants));
        } else if (operation.takesIndex()) {
            var locked = try repo.lockIndex(io);
            defer locked.deinit(io);
            try expect.failure(error.UnsupportedAttribute, operation.run(gpa, io, &repo, &locked.index, topic, grants));
        } else {
            var unused: index_mod.Index = .initEmpty(gpa, repo.objectFormat());
            defer unused.deinit();
            try expect.failure(error.UnsupportedAttribute, operation.run(gpa, io, &repo, &unused, topic, grants));
        }
        const after = try stateOf(gpa, io, &git);
        defer gpa.free(after);
        try testing.expectEqualStrings(before, after);
    };
}

test "an operation told the configured filters runs what it runs with them lent" {
    const gpa = testing.allocator;
    const io = testing.io;
    var env = try testgit.isolatedEnviron(gpa, testgit.no_home);
    defer env.deinit();
    const programs: program.Programs = .{ .environ = &env };
    var base = try filtered(gpa, io, true);
    defer base.deinit();
    const topic = try history.oidOf(gpa, io, &base, "topic");
    for (std.enums.values(Operation)) |operation| {
        if (!operation.takesGrants()) continue;
        errdefer std.debug.print("{t}\n", .{operation});
        var left: [2][]u8 = undefined;
        var made: usize = 0;
        defer for (left[0..made]) |text| gpa.free(text);
        for ([_]bool{ false, true }) |lends| {
            var git = try testgit.Repo.copyOfUnrefreshed(gpa, io, &base);
            defer git.deinit();
            var repo = try repo_mod.Repository.open(gpa, io, git.dir, .{});
            defer repo.deinit(io);
            var drivers = try repo.loadFilters(io, .{});
            defer drivers.deinit(io);
            const grants: Grants = .{ .programs = programs, .hooks = null, .filters = if (lends) .{ .drivers = &drivers } else .configured };
            if (operation.takesIndex()) {
                var locked = try repo.lockIndex(io);
                defer locked.deinit(io);
                try operation.run(gpa, io, &repo, &locked.index, topic, grants);
            } else {
                var unused: index_mod.Index = .initEmpty(gpa, repo.objectFormat());
                defer unused.deinit();
                try operation.run(gpa, io, &repo, &unused, topic, grants);
            }
            left[made] = try stateOf(gpa, io, &git);
            made += 1;
        }
        try testing.expectEqualStrings(left[1], left[0]);
    }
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
        try expect.failure(alone, rebase.requireClean(gpa, io, &repo, .{ .grants = .none }));
        // Asked, it says what git's says.
        try rebase.requireClean(gpa, io, &repo, .{ .grants = .{ .programs = programs, .hooks = null, .filters = .{ .drivers = &drivers } } });
        try git.writeFile(io, "a.up", "other\n");
        try expect.failure(error.DirtyWorktree, rebase.requireClean(gpa, io, &repo, .{ .grants = .{ .programs = programs, .hooks = null, .filters = .{ .drivers = &drivers } } }));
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
    // The harness's own `core.autocrlf` and `core.excludesFile` would stand
    // before the repository's.
    theirs.defaults = &.{ "-c", "core.safecrlf=false" };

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
