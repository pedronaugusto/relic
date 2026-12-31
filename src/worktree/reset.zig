//! Putting the index and the working tree back to a commit's tree: `git
//! reset --merge` and `git reset --hard`, which is how every history-editing
//! command is aborted, and `git reset --keep`.
//!
//! `merge` is the careful one, and it is what `git merge --abort` and `git
//! cherry-pick --abort` run: a path whose index entry already matches the
//! tree keeps whatever the working tree has, so changes a person made before
//! the command started survive it; a conflicted path is put back whatever it
//! holds, because its markers were written by the command being undone; and
//! any other path is put back only if the file still matches the index and
//! nothing untracked stands in its way, since otherwise the only copy of
//! something would be lost. `hard` puts everything back, which is what `git
//! rebase --abort` does, and refuses one thing: to change a path marked
//! `skip-worktree` or assume-unchanged whose file has changes, which nothing
//! has shown. `keep` is `git reset --keep`, for a person who goes to another
//! commit with their changes. None moves `HEAD`, and none
//! removes a submodule's checkout from where a submodule goes back. In a
//! sparse checkout a path left out of the working tree stays out of it, and once
//! the tree is there the patterns are applied to every path.

const std = @import("std");
const expect = @import("shakedown").expect;
const git_mod = @import("../testing/git.zig");
const Allocator = std.mem.Allocator;
const aegis = @import("aegis");
const Io = std.Io;

const hash = @import("../hash/hash.zig");
const index_mod = @import("../index/index.zig");
const sparse_index = @import("../index/sparse_index.zig");
const worktree = @import("../checkout/checkout.zig");
const convert = @import("../checkout/convert.zig");
const Grants = @import("../repo/grants.zig").Grants;
const program = @import("../process.zig").program;
const fs = @import("../fs/fs.zig");
const disk_names = @import("../fs.zig").disk_names;
const odb_mod = @import("../odb/odb.zig");
const repo_mod = @import("../repo/repo.zig");
const three_way = @import("../merge/three_way.zig");
const losses = @import("losses.zig");
const sparse_checkout = @import("sparse_checkout.zig");
const object = @import("../object/object.zig");
const order = @import("../text.zig").order;

const Oid = hash.Oid;
const Index = index_mod.Index;
const Repository = repo_mod.Repository;
const LeftOut = three_way.LeftOut;
/// The working tree, which the repository opened and closes.
const WorkTree = aegis.own.Unowned(Io.Dir);

/// Errors from a reset.
pub const Error = three_way.Error;

/// How much of the working tree a reset may overwrite.
pub const Mode = enum {
    /// `--merge`: refuse to lose a change that is not the command's own.
    merge,
    /// `--hard`: overwrite everything but the changes of a file whose path
    /// is marked `skip-worktree` or assume-unchanged. Where the tree changes
    /// such a path the reset is `error.LocalChangesWouldBeOverwritten`; where
    /// it does not, the first is left as it is and the second written again.
    hard,
};

/// Target state and overwrite policy for a reset.
pub const Options = struct {
    index: *Index,
    tree: Oid,
    mode: Mode = .merge,
    /// With `hard`, leave a file whose path is marked assume-unchanged as it
    /// is, changed or gone, where the index already has the path as the tree
    /// has it: git's reset before an autostash, whose index takes that file
    /// to be unchanged.
    keep_assumed: bool = false,
    blocked: ?*three_way.Blocked = null,
    /// The filters the files are compared and written through. With none a
    /// required one is refused and any other passed over. No hook runs
    /// here.
    grants: Grants,
    /// `--recurse-submodules`: what moves the submodules, as
    /// `worktree.engine.Rules.submodules`. `hard` moves every one to the commit
    /// the tree records, forced, as git's `read-tree --reset`; `merge`
    /// moves those whose gitlink changes, refused where a submodule would
    /// lose work or a file would go over its checkout. Without one a submodule's checkout is left where it is.
    submodules: ?*worktree.SubmoduleMover = null,
    /// Where a refused submodule is listed, and in a sparse checkout, once
    /// the reset is made, each path left despite the patterns.
    obstructions: ?*worktree.Obstructions = null,
};

/// Make `index` and the working tree hold `tree`, as `mode` allows.
/// `blocked`, when given, is where a refusal writes the path that caused it;
/// what is refused is refused before anything is touched.
/// The caller writes the index, which a sparse one leaves here full: an
/// entry for each file, marked `skip-worktree` where it is left out.
pub fn toTree(
    gpa: Allocator,
    io: Io,
    repo: *Repository,
    options: Options,
) Error!void {
    const index = options.index;
    const tree = options.tree;
    var arena_instance: std.heap.ArenaAllocator = .init(gpa);
    defer arena_instance.deinit();
    const arena = arena_instance.allocator();
    const wt = repo.workDirectory() orelse return error.BareRepository;
    const db = repo.objectDatabase();

    var state = try repo.loadWorktree(io, .{ .filters = options.grants.filters });
    defer state.deinit(io);
    var rules = state.rules();
    rules.submodules = options.submodules;

    var plan: Plan = .{ .wanted = try worktree.flatten(arena, io, db, tree) };
    // Every path of the tree, before any reaches the working tree: one git
    // refuses would otherwise be deleted below or written through.
    _ = try worktree.refuseUnsafePaths(arena, &plan.wanted, rules.protect, null);
    var left_out: LeftOut = try .read(gpa, io, repo);
    defer left_out.deinit();
    // As git reads the index: full, with no entry marked `skip-worktree` in
    // a sparse checkout whose file is there after all, unless such files are
    // expected there: then they stay as they are, with their marks.
    _ = try sparse_checkout.unmarkPresent(io, repo, index);
    try sparse_index.expand(gpa, io, index, db, null);
    try readCurrent(arena, index, &plan.current);
    // `hard` brings back a path the patterns include whatever its mark says,
    // over what stands there.
    if (options.mode == .hard) if (left_out.patterns) |*patterns| for (plan.current.values()) |*current| {
        if (current.*) |*entry| if (entry.mode != .gitlink and patterns.includes(entry.path, .file)) {
            entry.skip_worktree = false;
        };
    };
    try plan.choose(gpa, arena, io, .{ .wt = .of(wt), .index = index, .mode = options.mode, .keep_assumed = options.keep_assumed, .db = db, .programs = options.grants.programs, .rules = rules, .left_out = &left_out });
    const updates = try plan.updates(arena);
    var replaced: worktree.Replaced = .init(gpa);
    defer replaced.deinit();
    try verify(gpa, io, repo, &updates, rules, &replaced, options);
    if (rules.submodules != null) worktree.gitmodulesFirst([]const u8, plan.rewrite.items);

    // Git's checkout reads attributes from the index it is installing.
    // Keep the old rules for the local-change checks above, then use the
    // target tree's files for every path written below.
    var write_attrs = try repo.loadAttrs(io);
    defer write_attrs.deinit();
    try worktree.addTreeAttributes(arena, io, db, &write_attrs, &plan.wanted);
    const check_rules = rules;
    rules.attrs = &write_attrs;
    var conv: convert.Session = .open(gpa, io, .{
        .wt = .of(wt),
        .kind = db.objectFormat(),
        .core = rules.core,
        .filters = rules.filters,
        .programs = options.grants.programs,
    });
    defer conv.deinit(io);
    // A required filter that cannot run is found before anything goes.
    var files: std.ArrayList(convert.Session.Coming) = .empty;
    for (plan.rewrite.items) |path| {
        const want = plan.wanted.get(path).?;
        if (want.mode == .gitlink or want.mode == .symlink) continue;
        try files.append(arena, .{ .path = path, .blob = want.oid });
        conv.verifyToWorktree(path, try write_attrs.lookup(arena, path, .file)) catch |err| {
            if (options.blocked) |b| b.set(path);
            return err;
        };
    }
    if (try conv.fetchAhead(db, &write_attrs, files.items)) {
        // A download takes its time, and what was checked before it may
        // have changed.
        replaced.deinit();
        replaced = .init(gpa);
        try verify(gpa, io, repo, &updates, check_rules, &replaced, options);
    }

    try replaced.remove(io, wt);
    try removeAll(io, wt, plan.remove.items, &plan.current, rules);
    var stats: std.StringHashMapUnmanaged(fs.Stat) = .empty;
    for (plan.rewrite.items) |path| {
        const want = plan.wanted.get(path).?;
        try makeWay(io, wt, path, want.mode, options.mode);
        try write_attrs.enter(io, rules.from(wt), path);
        const written = try worktree.writeEntry(gpa, io, wt, .{ .db = db, .conv = &conv, .path = path, .mode = want.mode, .oid = want.oid, .rules = rules });
        try stats.put(arena, path, written.stat);
    }

    try install(arena, index, tree, &plan, &stats);
    if (left_out.patterns) |*patterns| try worktree.followPatterns(gpa, io, wt, .{ .index = index, .db = db, .patterns = patterns }, .{
        .rules = rules,
        .programs = options.grants.programs,
        .obstructions = options.obstructions,
    });
}

/// Errors from `keep`.
pub const KeepError = Error || error{
    /// A merge is in progress, which this reset would leave half undone.
    MergeInProgress,
};

/// Where `keep` goes, and how.
pub const KeepOptions = struct {
    index: *Index,
    tree: Oid,
    /// Where a refusal writes the path that caused it.
    blocked: ?*three_way.Blocked = null,
    /// `Options.grants`.
    grants: Grants,
    /// `Options.submodules`, moved as `merge` moves them.
    submodules: ?*worktree.SubmoduleMover = null,
};

/// `git reset --keep`: the working tree taken from `HEAD`'s tree to
/// `options.tree` with every change a person made in it kept, and the index
/// made that tree, so that what was staged is staged no more. A changed or
/// staged file the two trees differ in is refused with nothing touched
/// (`error.LocalChangesWouldBeOverwritten`, `error.DirtyIndex`), unless it is
/// staged just as the tree has it; so are an unresolved conflict
/// (`error.UnmergedIndex`) and a merge in progress. An unborn branch's tree
/// is the empty one, where git refuses to go from it. The caller writes the
/// index, then moves `HEAD`.
pub fn keep(gpa: Allocator, io: Io, repo: *Repository, options: KeepOptions) KeepError!void {
    if (try repo.refStore().special().exists(io, .merge_head)) return error.MergeInProgress;
    const from = try repo.headTree(io);
    var moved = try three_way.fastForward(gpa, io, repo, .{ .index = options.index, .old = from, .new = options.tree }, .{
        .blocked = options.blocked,
        .grants = options.grants,
        .submodules = options.submodules,
    });
    defer moved.deinit();
    var left_out: LeftOut = try .read(gpa, io, repo);
    defer left_out.deinit();
    _ = try worktree.resetIndex(gpa, io, .{
        .index = options.index,
        .db = repo.objectDatabase(),
        .tree = options.tree,
        .patterns = if (left_out.patterns) |*patterns| patterns else null,
    });
}

/// Refuse a reset that would lose work, or move a submodule that will not
/// go, with nothing touched. `replaced` is given the ignored files in the
/// way.
fn verify(gpa: Allocator, io: Io, repo: *Repository, updates: *const losses.Updates, rules: worktree.Rules, replaced: *worktree.Replaced, options: Options) Error!void {
    const index = options.index;
    const inputs: worktree.VerifyInputs = .{ .index = index, .updates = updates, .db = repo.objectDatabase() };
    const checks: losses.Options = .{
        .rules = rules,
        .programs = options.grants.programs,
        .replaced = replaced,
        .blocked = options.blocked,
    };
    switch (options.mode) {
        .merge => try losses.refuse(gpa, io, repo, inputs, checks),
        .hard => try losses.refuseUnwatched(gpa, io, repo, inputs, checks),
    }
    const mover = rules.submodules orelse return;
    try worktree.verifySubmoduleMoves(gpa, io, repo.workDirectory().?, .{ .index = index, .updates = updates }, .{
        .mover = mover,
        .force = options.mode == .hard,
        .obstructions = options.obstructions,
    });
}

/// What a reset does to each path. Everything in it lives in the reset's
/// arena.
const Plan = struct {
    /// The tree, flattened.
    wanted: std.StringHashMapUnmanaged(worktree.TreeEntry),
    /// What the index has, `null` for a path in conflict.
    current: std.array_hash_map.String(?index_mod.Entry) = .empty,
    /// The paths written, and the paths removed, each sorted.
    rewrite: std.ArrayList([]const u8) = .empty,
    remove: std.ArrayList([]const u8) = .empty,
    /// The paths new to the index that the sparse patterns leave out of the
    /// working tree.
    skipped: std.StringHashMapUnmanaged(void) = .empty,

    const Inputs = struct {
        wt: WorkTree,
        index: *const Index,
        mode: Mode,
        keep_assumed: bool,
        db: *odb_mod.Odb,
        programs: ?program.Programs,
        rules: worktree.Rules,
        left_out: *const LeftOut,

        /// Whether nothing is written or removed for an entry marked
        /// `skip-worktree`: one the sparse checkout leaves out, and for
        /// `merge` one a merge leaves alone, so that what a merge changed
        /// is put back.
        fn staysOut(inputs: Inputs, io: Io, entry: index_mod.Entry) Error!bool {
            return switch (inputs.mode) {
                .merge => three_way.staysOut(io, inputs.wt.get(), entry, inputs.left_out),
                .hard => entry.skip_worktree and inputs.left_out.enabled,
            };
        }
    };

    /// Sort every path of the index and of the tree into the ones written,
    /// the ones removed and the ones left as they are.
    fn choose(plan: *Plan, gpa: Allocator, arena: Allocator, io: Io, inputs: Inputs) Error!void {
        const wt = inputs.wt.get();
        for (plan.current.keys(), plan.current.values()) |path, entry| {
            if (entry) |e| if (try inputs.staysOut(io, e)) continue;
            const want = plan.wanted.get(path) orelse {
                try plan.remove.append(arena, path);
                continue;
            };
            if (entry) |e| if (want.mode == e.mode and want.oid.eql(e.oid)) {
                // `read-tree --reset` brings every submodule to its commit,
                // and a file back where it is gone (`oneway_merge`'s failed
                // `lstat`).
                const moved = e.mode == .gitlink and inputs.rules.submodules != null;
                if (inputs.mode == .merge or e.skip_worktree or (e.assume_valid and inputs.keep_assumed)) continue;
                if (!moved and !try worktree.missingOrDiffers(gpa, io, wt, .{ .index = inputs.index, .entry = e, .db = inputs.db, .programs = inputs.programs }, inputs.rules)) continue;
            };
            try plan.rewrite.append(arena, path);
        }
        var wanted_it = plan.wanted.keyIterator();
        while (wanted_it.next()) |path| {
            if (plan.current.contains(path.*)) continue;
            if (inputs.left_out.names(path.*)) {
                try plan.skipped.put(arena, path.*, {});
            } else try plan.rewrite.append(arena, path.*);
        }
        order.bytes([]const u8, plan.rewrite.items);
        order.bytes([]const u8, plan.remove.items);
    }

    /// The paths whose index entry the reset changes, each to what the tree
    /// has there, `null` for the ones it removes. A path rewritten only
    /// because its file changed is not one.
    fn updates(plan: *const Plan, arena: Allocator) Allocator.Error!losses.Updates {
        var out: losses.Updates = .empty;
        for (plan.remove.items) |path| try out.put(arena, path, null);
        for (plan.rewrite.items) |path| {
            const want = plan.wanted.get(path).?;
            if (plan.current.get(path)) |maybe| {
                if (maybe) |old| {
                    if (old.mode == want.mode and old.oid.eql(want.oid)) continue;
                }
            }
            try out.put(arena, path, want);
        }
        return out;
    }
};

/// Take away what stands where `path` is about to be written as `mode`:
/// a directory where a file goes, a file or a link where a directory goes.
/// A submodule's checkout stays where a submodule goes, for the mover to
/// move or, with none, as git leaves it. `hard` takes a directory with all
/// it holds; `merge` only one the reset has emptied, and no file above, which
/// was put there since the reset looked. Nothing is reached through a symbolic
/// link.
fn makeWay(io: Io, wt: Io.Dir, path: []const u8, mode: object.Mode, how: Mode) Error!void {
    if (try worktree.notDirectoryAbove(io, wt, path)) |above| return switch (how) {
        .hard => fs.deleteFile(io, wt, above),
        .merge => error.UntrackedWouldBeOverwritten,
    };
    const found = (try fs.statAt(io, wt, path)) orelse return;
    if (mode == .gitlink) {
        if (found.kind != .directory) try fs.deleteFile(io, wt, path);
    } else if (found.kind == .directory) switch (how) {
        .hard => try disk_names.deleteTree(io, wt, path),
        .merge => try worktree.removeEmptyTree(io, wt, path),
    };
}

/// Every path the index has, at any stage, into `current`, `null` for a
/// conflicted one.
fn readCurrent(
    arena: Allocator,
    index: *const Index,
    current: *std.array_hash_map.String(?index_mod.Entry),
) Allocator.Error!void {
    for (index.entries.items) |entry| {
        const path = try arena.dupe(u8, entry.path);
        if (entry.stage != 0) {
            try current.put(arena, path, null);
            continue;
        }
        var copy = entry;
        copy.path = path;
        try current.put(arena, path, copy);
    }
}

/// Make the index `tree`, keeping what it knew of paths it already had
/// right and the stat of every file just written.
fn install(
    arena: Allocator,
    index: *Index,
    tree: Oid,
    plan: *const Plan,
    stats: *const std.StringHashMapUnmanaged(fs.Stat),
) Error!void {
    var fresh: std.ArrayList(index_mod.Entry) = .empty;
    var it = plan.wanted.iterator();
    while (it.next()) |pair| {
        const path = pair.key_ptr.*;
        const want = pair.value_ptr.*;
        var entry: index_mod.Entry = .{ .path = path, .oid = want.oid, .mode = want.mode };
        if (plan.current.get(path)) |maybe| {
            if (maybe) |old| {
                if (old.oid.eql(want.oid) and old.mode == want.mode) entry = old;
                entry.skip_worktree = old.skip_worktree;
            }
        }
        if (plan.skipped.contains(path)) entry.skip_worktree = true;
        if (stats.get(path)) |stat| entry.stat = stat;
        entry.path = path;
        try fresh.append(arena, entry);
    }
    index.clear();
    try index.addMany(fresh.items);
    // One entry for each path of the tree, at stage 0.
    aegis.assert.invariant(index.entries.items.len == plan.wanted.count(), "the index holds one entry for each path of the tree");
    try index.recordTree(tree);
    index.dropResolveUndo();
}

/// Remove `paths`, sorted, last first: a submodule as `rules.submodules`
/// takes it away, anything else as a file.
fn removeAll(io: Io, wt: Io.Dir, paths: []const []const u8, current: *const std.array_hash_map.String(?index_mod.Entry), rules: worktree.Rules) Error!void {
    var i = paths.len;
    while (i > 0) {
        i -= 1;
        const old = current.get(paths[i]).?;
        if (old != null and old.?.mode == .gitlink) {
            try worktree.removeGitlink(io, wt, paths[i], rules);
        } else {
            try worktree.removeEntry(io, wt, paths[i], rules.protect);
        }
    }
}

test "reset writes through the target tree's attributes as git reset hard does" {
    const testgit = git_mod;
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var fixture = try testgit.Repo.init(gpa, io, &.{});
    defer fixture.deinit();
    try fixture.writeFile(io, ".gitattributes", "file text eol=lf\n");
    try fixture.writeFile(io, "file", "old\n");
    try fixture.exec(io, &.{ "add", "-A" });
    try fixture.exec(io, &.{ "commit", "-qm", "old" });
    try fixture.exec(io, &.{ "tag", "old" });
    try fixture.writeFile(io, ".gitattributes", "file text eol=crlf\n");
    try fixture.writeFile(io, "file", "new\n");
    try fixture.exec(io, &.{ "add", "-A" });
    try fixture.exec(io, &.{ "commit", "-qm", "new" });
    try fixture.exec(io, &.{ "tag", "new" });
    const tree_text = try fixture.run(io, &.{ "rev-parse", "new^{tree}" });
    defer gpa.free(tree_text);
    const tree = try Oid.parse(.sha1, std.mem.trim(u8, tree_text, "\r\n"));

    try fixture.exec(io, &.{ "reset", "-q", "--hard", "old" });
    try fixture.exec(io, &.{ "reset", "-q", "--hard", "new" });
    const expected = try fixture.dir.readFileAlloc(io, "file", gpa, .limited(100));
    defer gpa.free(expected);
    try std.testing.expectEqualStrings("new\r\n", expected);
    try fixture.exec(io, &.{ "reset", "-q", "--hard", "old" });
    var repo = try Repository.open(gpa, io, fixture.dir, .{});
    defer repo.deinit(io);
    var idx = try repo.openIndex(io);
    defer idx.deinit();
    try toTree(gpa, io, &repo, .{ .index = &idx, .tree = tree, .mode = .hard, .grants = .none });
    const actual = try fixture.dir.readFileAlloc(io, "file", gpa, .limited(100));
    defer gpa.free(actual);
    try expect.equalSlices(u8, expected, actual);
}

test "only an emptied directory makes way for a file in a merge reset, and no file for a directory" {
    const io = std.testing.io;
    var arena_instance: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_instance.deinit();
    const arena = arena_instance.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "x/empty");
    try tmp.dir.createDirPath(io, "x/deep/er");
    try tmp.dir.writeFile(io, .{ .sub_path = "x/deep/er/notes", .data = "mine\n" });
    try expect.failure(error.UntrackedWouldBeOverwritten, makeWay(io, tmp.dir, "x", .file, .merge));
    const kept = try tmp.dir.readFileAlloc(io, "x/deep/er/notes", arena, .limited(100));
    try std.testing.expectEqualStrings("mine\n", kept);
    try tmp.dir.deleteFile(io, "x/deep/er/notes");
    try makeWay(io, tmp.dir, "x", .file, .merge);
    try expect.failure(error.FileNotFound, tmp.dir.access(io, "x", .{}));
    // A file where a directory goes, which the reset found nothing at.
    try tmp.dir.writeFile(io, .{ .sub_path = "y", .data = "mine\n" });
    try expect.failure(error.UntrackedWouldBeOverwritten, makeWay(io, tmp.dir, "y/in", .file, .merge));
    try std.testing.expectEqualStrings("mine\n", try tmp.dir.readFileAlloc(io, "y", arena, .limited(100)));
    try makeWay(io, tmp.dir, "y/in", .file, .hard);
    try expect.failure(error.FileNotFound, tmp.dir.access(io, "y", .{}));
}
