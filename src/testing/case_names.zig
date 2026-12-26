//! Names the disk spells in another case than the index, under
//! `core.ignoreCase`: every command that asks the index for a name the disk
//! has, against git's, on a disk that folds case and on one that does not.

const std = @import("std");
const builtin = @import("builtin");
const testgit = @import("git.zig");
const object = @import("../object/object.zig");
const Repository = @import("../repo/repo.zig").Repository;
const Grants = @import("../repo/grants.zig").Grants;
const worktree = @import("../checkout/checkout.zig");
const pathspec = @import("../patterns/pathspec.zig");
const three_way = @import("../merge/three_way.zig");
const reset = @import("../worktree/reset.zig");
const stash = @import("../commit/stash.zig");
const remove = @import("../stage/remove.zig");
const move = @import("../stage/move.zig");
const clean = @import("../clean.zig");
const apply = @import("../patch/apply.zig");
const order = @import("../text.zig").order;
const Allocator = std.mem.Allocator;
const Io = std.Io;

const who: object.Signature = .{ .name = "Fixture", .email = "fixture@example.com", .when_secs = testgit.fixture_date, .offset_minutes = 0 };
const grants: Grants = .none;

/// One change to a working tree.
const Change = union(enum) {
    rename: [2][]const u8,
    write: [2][]const u8,
    delete: []const u8,
    /// Everything staged, by git.
    stage,

    fn make(c: Change, io: Io, repo: *testgit.Repo) !void {
        switch (c) {
            .rename => |names| try repo.dir.rename(names[0], repo.dir, names[1], io),
            .write => |file| try repo.writeFile(io, file[0], file[1]),
            .delete => |path| try repo.dir.deleteTree(io, path),
            .stage => try repo.exec(io, &.{ "add", "-A" }),
        }
    }
};

const Layout = struct { name: []const u8, changes: []const Change };

const layouts = [_]Layout{
    .{ .name = "nothing renamed", .changes = &.{.{ .write = .{ "Src/new", "new\n" } }} },
    .{ .name = "a directory renamed", .changes = &.{ .{ .rename = .{ "Src", "src" } }, .{ .write = .{ "src/new", "new\n" } } } },
    .{ .name = "a directory renamed, a file in it edited", .changes = &.{ .{ .rename = .{ "Src", "src" } }, .{ .write = .{ "src/a", "edited\n" } } } },
    .{ .name = "a directory gone and back", .changes = &.{ .{ .delete = "Src" }, .{ .write = .{ "src/new", "new\n" } } } },
    .{ .name = "a directory below gone and back", .changes = &.{ .{ .rename = .{ "Src", "src" } }, .{ .delete = "src/Deep" }, .{ .write = .{ "src/deep/new", "new\n" } } } },
    .{ .name = "a file renamed", .changes = &.{.{ .rename = .{ "Keep", "keep" } }} },
    .{ .name = "a file renamed and edited", .changes = &.{ .{ .rename = .{ "Keep", "keep" } }, .{ .write = .{ "keep", "edited\n" } } } },
    .{ .name = "a directory for a file", .changes = &.{ .{ .delete = "Keep" }, .{ .write = .{ "keep/new", "new\n" } } } },
    .{ .name = "a file for a directory", .changes = &.{ .{ .delete = "Src" }, .{ .write = .{ "src", "new\n" } } } },
    .{ .name = "a directory for a file, staged", .changes = &.{ .{ .delete = "Keep" }, .{ .write = .{ "keep/new", "new\n" } }, .stage } },
    .{ .name = "a file for a directory, staged", .changes = &.{ .{ .delete = "Src" }, .{ .write = .{ "src", "new\n" } }, .stage } },
    .{ .name = "new directories of one name", .changes = &.{ .{ .write = .{ "Made/x", "x\n" } }, .{ .write = .{ "made/y", "y\n" } } } },
    .{ .name = "new files of one name", .changes = &.{ .{ .write = .{ "Made", "x\n" } }, .{ .write = .{ "made", "y\n" } } } },
};

const Op = struct {
    git: []const []const u8,
    /// What git runs after it, where that went through.
    then: []const []const u8 = &.{},
    ours: *const fn (Allocator, Io, *Repository) anyerror!void,
};

const patch =
    \\diff --git a/src/patched b/src/patched
    \\new file mode 100644
    \\--- /dev/null
    \\+++ b/src/patched
    \\@@ -0,0 +1 @@
    \\+patched
    \\
;

fn adding(comptime spec: ?[]const u8) *const fn (Allocator, Io, *Repository) anyerror!void {
    return struct {
        fn run(gpa: Allocator, io: Io, repo: *Repository) !void {
            var locked = try repo.lockIndex(io);
            defer locked.deinit(io);
            var state = try repo.loadWorktree(io, .{ .filters = .none });
            defer state.deinit(io);
            var paths: ?pathspec.Pathspec = if (spec) |s| try pathspec.parse(gpa, &.{s}) else null;
            defer if (paths) |*p| p.deinit();
            _ = try worktree.addAll(gpa, io, repo.workDirectory().?, .{ .index = &locked.index, .db = repo.objectDatabase() }, .{
                .rules = state.rules(),
                .paths = if (paths) |*p| p else null,
                .programs = null,
            });
            try locked.commit(io);
        }
    }.run;
}

fn removing(comptime spec: []const u8) *const fn (Allocator, Io, *Repository) anyerror!void {
    return struct {
        fn run(gpa: Allocator, io: Io, repo: *Repository) !void {
            var outcome = try remove.remove(gpa, io, repo, .{ .pathspecs = &.{spec}, .recursive = true, .force = true, .grants = grants });
            defer outcome.deinit();
            if (outcome.refused()) return error.Refused;
        }
    }.run;
}

fn moving(comptime from: []const u8, comptime to: []const u8) *const fn (Allocator, Io, *Repository) anyerror!void {
    return struct {
        fn run(gpa: Allocator, io: Io, repo: *Repository) !void {
            var outcome = try move.move(gpa, io, repo, .{ .sources = &.{from}, .destination = to, .grants = grants });
            defer outcome.deinit();
            if (outcome.refused()) return error.Refused;
        }
    }.run;
}

fn stashing(comptime untracked: stash.Untracked, comptime pops: bool) *const fn (Allocator, Io, *Repository) anyerror!void {
    return struct {
        fn run(_: Allocator, io: Io, repo: *Repository) !void {
            _ = try stash.push(io, repo, .{ .who = who, .untracked = untracked, .grants = grants }) orelse return;
            if (!pops) return;
            var applied = try stash.pop(io, repo, 0, .{ .who = who, .grants = grants });
            defer applied.deinit();
            if (!applied.isClean()) return error.Conflict;
        }
    }.run;
}

fn applying(comptime target: apply.Target) *const fn (Allocator, Io, *Repository) anyerror!void {
    return struct {
        fn run(gpa: Allocator, io: Io, repo: *Repository) !void {
            var outcome = try apply.apply(gpa, io, repo, patch, .{ .target = target, .grants = grants });
            defer outcome.deinit();
            if (!outcome.clean()) return error.Refused;
        }
    }.run;
}

fn cleaning(gpa: Allocator, io: Io, repo: *Repository) !void {
    var outcome = try clean.clean(gpa, io, repo, .{ .force = .yes, .directories = true });
    defer outcome.deinit();
}

fn resetting(gpa: Allocator, io: Io, repo: *Repository) !void {
    var locked = try repo.lockIndex(io);
    defer locked.deinit(io);
    try reset.toTree(gpa, io, repo, .{ .index = &locked.index, .tree = (try repo.headTree(io)).?, .mode = .hard, .grants = grants });
    try locked.commit(io);
}

/// The files and the index of `git checkout topic`; `HEAD` stays.
fn switching(gpa: Allocator, io: Io, repo: *Repository) !void {
    const found = (try repo.refStore().readOid(gpa, io, "refs/heads/topic")).?;
    const tree = try repo.commitTree(io, found);
    var locked = try repo.lockIndex(io);
    defer locked.deinit(io);
    var moved = try three_way.fastForward(gpa, io, repo, .{ .index = &locked.index, .old = try repo.headTree(io), .new = tree }, .{ .grants = grants });
    moved.deinit();
    try locked.commit(io);
}

const ops = [_]Op{
    .{ .git = &.{ "add", "-A" }, .ours = adding(null) },
    .{ .git = &.{ "add", "src" }, .ours = adding("src") },
    .{ .git = &.{ "add", "src/new" }, .ours = adding("src/new") },
    .{ .git = &.{ "add", "src/a" }, .ours = adding("src/a") },
    .{ .git = &.{ "add", "Src/a" }, .ours = adding("Src/a") },
    .{ .git = &.{ "add", "keep" }, .ours = adding("keep") },
    .{ .git = &.{ "add", "Keep" }, .ours = adding("Keep") },
    .{ .git = &.{ "clean", "-q", "-f", "-d" }, .ours = cleaning },
    .{ .git = &.{ "rm", "-q", "-r", "-f", "Src" }, .ours = removing("Src") },
    .{ .git = &.{ "rm", "-q", "-r", "-f", "src" }, .ours = removing("src") },
    .{ .git = &.{ "mv", "Keep", "Kept" }, .ours = moving("Keep", "Kept") },
    .{ .git = &.{ "mv", "Keep", "keep" }, .ours = moving("Keep", "keep") },
    .{ .git = &.{ "mv", "Src", "src" }, .ours = moving("Src", "src") },
    .{ .git = &.{ "mv", "Keep", "src" }, .ours = moving("Keep", "src") },
    .{ .git = &.{ "stash", "push", "-q" }, .ours = stashing(.none, false) },
    .{ .git = &.{ "stash", "push", "-q", "-u" }, .ours = stashing(.include, false) },
    .{ .git = &.{ "stash", "push", "-q", "-u" }, .then = &.{ "stash", "pop", "-q" }, .ours = stashing(.include, true) },
    .{ .git = &.{ "reset", "-q", "--hard" }, .ours = resetting },
    .{ .git = &.{ "checkout", "-q", "topic" }, .ours = switching },
    .{ .git = &.{ "apply", ".git/patch" }, .ours = applying(.worktree) },
    .{ .git = &.{ "apply", "--index", ".git/patch" }, .ours = applying(.index) },
};

/// The stash, the index and the files of `repo`. A directory is not told of
/// by itself. Where the disk folds case a file is named without it: git and
/// relic write one again or leave it, and either gives it the name it has.
fn left(arena: Allocator, io: Io, repo: *testgit.Repo, folds: bool) ![]const u8 {
    var out: Io.Writer.Allocating = .init(arena);
    {
        var opened = try Repository.open(arena, io, repo.dir, .{ .discover = false });
        defer opened.deinit(io);
        if (try opened.refStore().readOid(arena, io, "refs/stash")) |oid| try out.writer.print("stash {f}\n", .{try opened.commitTree(io, oid)});
        var index = try opened.openIndex(io);
        defer index.deinit();
        for (index.items()) |entry| try out.writer.print("{o:0>6} {f} {d} {s}\n", .{ entry.mode.raw(), entry.oid, entry.stage, entry.path });
    }
    var files: std.ArrayList([]const u8) = .empty;
    var walker = try repo.dir.walk(arena);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file or std.mem.startsWith(u8, entry.path, ".git")) continue;
        const path = if (folds) try std.ascii.allocLowerString(arena, entry.path) else try arena.dupe(u8, entry.path);
        std.mem.replaceScalar(u8, path, '\\', '/');
        try files.append(arena, try arena.print("{s}: {s}", .{ path, try repo.dir.readFileAlloc(io, entry.path, arena, .unlimited) }));
    }
    order.bytes([]const u8, files.items);
    for (files.items) |line| try out.writer.writeAll(line);
    return out.written();
}

/// Where relic does other than git on purpose, and what of it.
fn onPurpose(layout: Layout, op: Op, folds: bool, ended: ?anyerror) bool {
    const is = struct {
        fn is(a: []const u8, b: []const u8) bool {
            return std.mem.eql(u8, a, b);
        }
    }.is;
    // git refuses to add two names that are one under `core.ignoreCase`,
    // and relic adds both files the disk has.
    if (!folds and is(layout.name, "new files of one name") and is(op.git[1], "-A")) return ended == null;
    // git finds nothing at a directory typed in another case than the
    // disk's, and says nothing; relic adds what the disk has there.
    if (folds and is(op.git[0], "add") and ((is(layout.name, "nothing renamed") and is(op.git[1], "src")) or (is(layout.name, "a directory for a file") and is(op.git[1], "Keep")))) return ended == null;
    // git's stash loses an untracked file it was not asked to take, where
    // one of another kind goes back.
    if (folds and is(op.git[0], "stash") and op.git.len == 3 and (is(layout.name, "a directory for a file") or is(layout.name, "a file for a directory"))) return if (ended) |err| err == error.UntrackedWouldBeOverwritten else false;
    // git's switch drops a staged file that stands where a directory of the
    // other branch goes, and relic refuses.
    if (folds and is(op.git[0], "checkout") and is(layout.name, "a file for a directory, staged")) return if (ended) |err| err == error.UntrackedWouldBeOverwritten else false;
    // git for Windows says it applied a patch that makes a file below
    // another file, and writes nothing; elsewhere git refuses it, as relic does.
    if (builtin.target.os.tag == .windows and is(op.git[0], "apply") and op.git.len == 2 and std.mem.startsWith(u8, layout.name, "a file for a directory")) return if (ended) |err| err == error.PatchDoesNotApply else false;
    return false;
}

test "a command that asks the index for a name in another case finds what git finds" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var base = try testgit.Repo.init(gpa, io, &.{});
    defer base.deinit();
    try base.setConfig(io, "core.ignorecase", "true");
    for ([_][2][]const u8{ .{ "Keep", "keep\n" }, .{ "Src/a", "a\n" }, .{ "Src/Deep/b", "b\n" }, .{ "Top", "top\n" } }) |file| try base.writeFile(io, file[0], file[1]);
    try base.exec(io, &.{ "add", "-A" });
    try base.exec(io, &.{ "commit", "-q", "-m", "one" });
    try base.exec(io, &.{ "checkout", "-q", "-b", "topic" });
    try base.writeFile(io, "Src/t", "t\n");
    try base.writeFile(io, "Top", "topic\n");
    try base.exec(io, &.{ "add", "-A" });
    try base.exec(io, &.{ "commit", "-q", "-m", "two" });
    try base.exec(io, &.{ "checkout", "-q", "main" });

    try base.dir.writeFile(io, .{ .sub_path = ".git/patch", .data = patch });
    const folds = if (base.dir.access(io, "KEEP", .{})) |_| true else |_| false;

    var differ: usize = 0;
    for (layouts) |layout| {
        var changed = try testgit.Repo.copyOf(gpa, io, &base);
        defer changed.deinit();
        for (layout.changes) |change| try change.make(io, &changed);
        for (ops) |op| {
            var arena_state: std.heap.ArenaAllocator = .init(gpa);
            defer arena_state.deinit();
            const arena = arena_state.allocator();
            var theirs = try testgit.Repo.copyOfUnrefreshed(gpa, io, &changed);
            defer theirs.deinit();
            var ours = try testgit.Repo.copyOfUnrefreshed(gpa, io, &changed);
            defer ours.deinit();
            var code: u8 = 0;
            for ([_][]const []const u8{ op.git, op.then }) |args| if (code == 0 and args.len != 0) {
                var said = try theirs.capture(io, args);
                defer said.deinit(gpa);
                code = said.code;
                // With nothing to stash there is nothing to bring back.
                if (std.mem.eql(u8, args[0], "stash") and !try stashed(gpa, io, &theirs)) break;
            };
            const ended: ?anyerror = ended: {
                var repo = try Repository.open(gpa, io, ours.dir, .{ .discover = false });
                defer repo.deinit(io);
                op.ours(gpa, io, &repo) catch |err| break :ended err;
                break :ended null;
            };
            const want = try left(arena, io, &theirs, folds);
            const have = try left(arena, io, &ours, folds);
            if ((code == 0) == (ended == null) and std.mem.eql(u8, want, have)) continue;
            if (onPurpose(layout, op, folds, ended)) continue;
            differ += 1;
            std.debug.print("DIFF [{s}] git {s}: git ended with {d}, relic with {?t}\n--- git\n{s}--- relic\n{s}\n", .{ layout.name, try std.mem.join(arena, " ", op.git), code, ended, want, have });
        }
    }
    if (differ != 0) {
        std.debug.print("{d} differ\n", .{differ});
        return error.TestUnexpectedResult;
    }
}

fn stashed(gpa: Allocator, io: Io, git: *testgit.Repo) !bool {
    var repo = try Repository.open(gpa, io, git.dir, .{ .discover = false });
    defer repo.deinit(io);
    return try repo.refStore().readOid(gpa, io, "refs/stash") != null;
}
