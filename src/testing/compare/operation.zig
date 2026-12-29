//! The operations a comparison draws. Each says the `git` command a person
//! types, the relic call that is the same, and what the command is asked to
//! give up: `--hard` the changes, `clean` the untracked files, and nearly
//! everything else nothing.
//!
//! What relic offers as parts (`git switch` is a fast-forward of the index
//! and the working tree and then `HEAD` moved) is put together here as the
//! README says to.

const std = @import("std");
const shakedown = @import("shakedown");
const testgit = @import("../git.zig");
const drawn = @import("state.zig");
const lefts = @import("left.zig");
const hash = @import("../../hash/hash.zig");
const object = @import("../../object/object.zig");
const Grants = @import("../../repo/grants.zig").Grants;
const Repository = @import("../../repo/repo.zig").Repository;
const head_mod = @import("../../repo/head.zig");
const worktree = @import("../../checkout/checkout.zig");
const pathspec = @import("../../patterns/pathspec.zig");
const three_way = @import("../../merge/three_way.zig");
const reset = @import("../../worktree/reset.zig");
const merging = @import("../../commit/merging.zig");
const sequencer = @import("../../commit/sequencer.zig");
const under_way = @import("../../repo/under_way.zig");
const commit_mod = @import("../../commit/commit.zig");
const stash = @import("../../commit/stash.zig");
const rebase = @import("../../rebase/rebase.zig");
const remove = @import("../../stage/remove.zig");
const move = @import("../../stage/move.zig");
const clean = @import("../../clean.zig");
const collect = @import("../../maintenance/collect.zig");
const repack = @import("../../maintenance/repack.zig");
const prune = @import("../../maintenance/prune.zig");
const gc = @import("../../maintenance/gc.zig");
const date = @import("../../text.zig").date;
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Oid = hash.Oid;
const Place = drawn.Place;
const State = drawn.State;
const Source = shakedown.Source;
const gen = shakedown.gen;

/// Whom relic is told commits, as the harness tells git.
const who: object.Signature = .{ .name = "Fixture", .email = "fixture@example.com", .when_secs = testgit.fixture_date, .offset_minutes = 0 };

/// How an operation ended.
pub const Ended = enum {
    done,
    /// Part of it is made and waits for the person: a conflict, or a commit
    /// that came to nothing.
    stopped,
    /// Nothing was made.
    refused,
};

/// What an operation is asked to give up. Everything else is to be there
/// after it.
pub const Gives = struct {
    /// Contents only the index has, and files that hold no more than the
    /// index does.
    staged: bool = false,
    /// Changes in the files the index names.
    tracked: bool = false,
    /// The file and the sides of a path in conflict, those that git takes
    /// too: `rm --cached` leaves the file, and no `rm` loses a side, which
    /// the index's resolve-undo record names.
    conflicted: bool = false,
    /// What the index has for a path with no file on the disk any more,
    /// where git takes it too: it does not where a directory stands there,
    /// or where a link above leads to a file.
    vanished: bool = false,
    /// Files the index does not name, those that git takes too.
    untracked: bool = false,
    /// Ignored files that git replaces too: a checkout or a merge writes
    /// over one without a word. A stash is to have what it takes away.
    ignored: bool = true,
    /// Everything the real git gives up too: a force, whose reach over
    /// untracked files and submodules is git's to say, and a stash's own
    /// commits once it is popped.
    as_git: bool = false,
    /// Only at this path and below it.
    under: ?[]const u8 = null,
};

/// The operations drawn together, a test for each.
pub const Group = enum { change, reset, merge, restore, add, remove, move, clean, stash, commit, pick, rebase, maintenance };

pub const Op = union(enum) {
    /// `git checkout topic`.
    change: struct { force: bool },
    reset: struct { mode: Mode, to_topic: bool },
    merge: struct { always_commit: bool, autostash: bool },
    /// `git checkout [topic] -- <path>`.
    restore: struct { place: Place, from_topic: bool },
    /// Everything, or one path.
    add: struct { place: ?Place },
    remove: struct { place: Place, cached: bool, force: bool, recursive: bool, sparse: bool },
    move: struct { place: Place, to: To, force: bool, skip: bool, sparse: bool },
    clean: struct { directories: bool, ignored: clean.Ignored, repositories: bool },
    stash_push: struct { untracked: stash.Untracked, keep_index: bool },
    stash_pop: struct { index: bool },
    commit: struct { amend: bool, allow_empty: bool },
    pick,
    revert,
    rebase: struct { autostash: bool },
    gc,
    repack: struct { cruft: bool },
    prune,
    pack_refs,
    /// What the operation before it left stopped, taken back.
    abort: Stoppable,

    pub const Mode = enum { soft, mixed, merge, hard };
    pub const To = union(enum) {
        /// A name nothing has.
        new,
        /// Into the directory `d`.
        directory,
        /// Over another of the paths.
        onto: Place,
    };
    pub const Stoppable = enum { merge, pick, revert, rebase };

    pub fn draw(s: *Source, group: Group, state: *const State) Op {
        return switch (group) {
            .change => .{ .change = .{ .force = one(s, 4) } },
            .reset => .{ .reset = .{ .mode = gen.enumValue(s, Mode), .to_topic = gen.boolean(s) } },
            .merge => .{ .merge = .{ .always_commit = one(s, 4), .autostash = one(s, 3) } },
            .restore => .{ .restore = .{ .place = restorable(s, state), .from_topic = gen.boolean(s) } },
            .add => .{ .add = .{ .place = if (gen.boolean(s)) gen.enumValue(s, Place) else null } },
            .remove => .{ .remove = .{
                .place = gen.enumValue(s, Place),
                .cached = one(s, 3),
                .force = one(s, 4),
                .recursive = !one(s, 4),
                .sparse = one(s, 4),
            } },
            .move => .{ .move = .{
                .place = gen.enumValue(s, Place),
                .to = switch (gen.weighted(s, &.{ 2, 1, 2 })) {
                    0 => .new,
                    1 => .directory,
                    else => .{ .onto = gen.enumValue(s, Place) },
                },
                .force = one(s, 3),
                .skip = one(s, 5),
                .sparse = one(s, 4),
            } },
            .clean => .{ .clean = .{
                .directories = gen.boolean(s),
                .ignored = if (one(s, 2)) gen.enumValue(s, clean.Ignored) else .keep,
                .repositories = one(s, 5),
            } },
            .stash => .{ .stash_push = .{
                .untracked = if (one(s, 2)) gen.enumValue(s, stash.Untracked) else .none,
                .keep_index = one(s, 3),
            } },
            .commit => .{ .commit = .{ .amend = one(s, 3), .allow_empty = one(s, 3) } },
            .pick => if (gen.boolean(s)) .revert else .pick,
            .rebase => .{ .rebase = .{ .autostash = one(s, 2) } },
            .maintenance => switch (gen.weighted(s, &.{ 1, 1, 1, 1 })) {
                0 => .gc,
                1 => .{ .repack = .{ .cruft = gen.boolean(s) } },
                2 => .prune,
                else => .pack_refs,
            },
        };
    }

    fn one(s: *Source, in: u32) bool {
        return gen.weighted(s, &.{ in - 1, 1 }) == 1;
    }

    /// A path a restore of one path is the same command for: not the
    /// submodule, whose files are its own, nor one a sparse checkout leaves
    /// out, which git's pathspec then does not match.
    fn restorable(s: *Source, state: *const State) Place {
        const inside = [_]Place{ .top, .first, .second, .turning, .away };
        return gen.oneOf(s, Place, if (state.settings.sparse == .none) &inside else inside[0..3]);
    }

    /// What takes back `op` where it stopped, or null.
    pub fn undone(op: Op) ?Op {
        return switch (op) {
            .merge => .{ .abort = .merge },
            .pick => .{ .abort = .pick },
            .revert => .{ .abort = .revert },
            .rebase => .{ .abort = .rebase },
            else => null,
        };
    }

    /// Whether it stashes the work in its way first, and brings it back.
    pub fn autostashes(op: Op) bool {
        return switch (op) {
            .merge => |o| o.autostash,
            .rebase => |o| o.autostash,
            else => false,
        };
    }

    /// Whether what it keeps and drops of the object database is its work.
    pub fn isMaintenance(op: Op) bool {
        return switch (op) {
            .gc, .repack, .prune, .pack_refs => true,
            else => false,
        };
    }

    /// Whether relic's end is the one git's exit code says. An add leaves it
    /// to its caller to say that a path named only what is ignored or left
    /// out by the sparse patterns, for which git exits with 1, and refuses
    /// what git dies on.
    pub fn endsAsGit(op: Op, relic: Ended, git: Ended, code: u8) bool {
        if (op == .add) return (relic == .refused) == (code == 128);
        return relic == git;
    }

    pub fn gives(op: Op) Gives {
        return switch (op) {
            .change => |o| if (o.force) .{ .staged = true, .tracked = true, .as_git = true } else .{},
            .reset => |o| switch (o.mode) {
                .soft => .{},
                .mixed => .{ .staged = true },
                .merge => .{ .staged = true, .conflicted = true },
                .hard => .{ .staged = true, .tracked = true, .as_git = true },
            },
            .restore => |o| .{ .staged = o.from_topic, .tracked = true, .as_git = true, .under = o.place.path() },
            .add => |o| .{ .staged = true, .under = if (o.place) |place| place.path() else null },
            // Without force too it settles a conflict, by taking the file a
            // merge left there, whatever it holds by now, and finishes the
            // removal of a file that is gone already. The three sides stay
            // to be had: git's index remembers them.
            .remove => |o| .{
                .staged = o.force,
                .tracked = o.force,
                .as_git = o.force,
                .conflicted = true,
                .vanished = true,
                .under = o.place.path(),
            },
            .move => |o| if (!o.force) .{} else switch (o.to) {
                .new, .directory => .{ .as_git = true },
                .onto => |place| .{ .staged = true, .tracked = true, .as_git = true, .under = place.path() },
            },
            // A repository goes only where it says so twice.
            .clean => |o| .{ .untracked = true, .as_git = o.repositories },
            // Without `--index` what was staged apart is not put back.
            .stash_pop => .{ .as_git = true },
            .abort => .{ .staged = true, .conflicted = true },
            .stash_push => .{ .ignored = false },
            .merge, .commit, .pick, .revert, .rebase, .gc, .repack, .prune, .pack_refs => .{},
        };
    }

    /// The arguments of `git`.
    pub fn typed(op: Op, arena: Allocator) ![]const []const u8 {
        var out: std.ArrayList([]const u8) = .empty;
        const Args = struct {
            to: *std.ArrayList([]const u8),
            arena: Allocator,
            fn add(a: @This(), words: []const []const u8) Allocator.Error!void {
                try a.to.appendSlice(a.arena, words);
            }
            fn when(a: @This(), on: bool, word: []const u8) Allocator.Error!void {
                if (on) try a.to.append(a.arena, word);
            }
        };
        const args: Args = .{ .to = &out, .arena = arena };
        switch (op) {
            .change => |o| {
                try args.add(&.{ "checkout", "-q" });
                try args.when(o.force, "-f");
                try args.add(&.{"topic"});
            },
            .reset => |o| try args.add(&.{ "reset", "-q", switch (o.mode) {
                .soft => "--soft",
                .mixed => "--mixed",
                .merge => "--merge",
                .hard => "--hard",
            }, if (o.to_topic) "topic" else "HEAD" }),
            .merge => |o| {
                try args.add(&.{ "merge", "-q", "--no-edit" });
                try args.when(o.always_commit, "--no-ff");
                try args.when(o.autostash, "--autostash");
                try args.add(&.{"topic"});
            },
            .restore => |o| {
                try args.add(&.{ "checkout", "-q" });
                try args.when(o.from_topic, "topic");
                try args.add(&.{ "--", o.place.path() });
            },
            .add => |o| if (o.place) |place| try args.add(&.{ "add", "--", place.path() }) else try args.add(&.{ "add", "-A" }),
            .remove => |o| {
                try args.add(&.{ "rm", "-q" });
                try args.when(o.cached, "--cached");
                try args.when(o.force, "-f");
                try args.when(o.recursive, "-r");
                try args.when(o.sparse, "--sparse");
                try args.add(&.{ "--", o.place.path() });
            },
            .move => |o| {
                try args.add(&.{"mv"});
                try args.when(o.force, "-f");
                try args.when(o.skip, "-k");
                try args.when(o.sparse, "--sparse");
                try args.add(&.{ "--", o.place.path(), destination(o.to) });
            },
            .clean => |o| {
                try args.add(&.{ "clean", "-q", if (o.repositories) "-ff" else "-f" });
                try args.when(o.directories, "-d");
                try args.when(o.ignored == .too, "-x");
                try args.when(o.ignored == .only, "-X");
            },
            .stash_push => |o| {
                try args.add(&.{ "stash", "push", "-q" });
                try args.when(o.untracked == .include, "--include-untracked");
                try args.when(o.untracked == .all, "--all");
                try args.when(o.keep_index, "--keep-index");
            },
            .stash_pop => |o| {
                try args.add(&.{ "stash", "pop", "-q" });
                try args.when(o.index, "--index");
            },
            .commit => |o| {
                try args.add(&.{ "commit", "-q", "-m", "made" });
                try args.when(o.amend, "--amend");
                try args.when(o.allow_empty, "--allow-empty");
            },
            .pick => try args.add(&.{ "cherry-pick", "topic" }),
            .revert => try args.add(&.{ "revert", "--no-edit", "HEAD" }),
            .rebase => |o| {
                try args.add(&.{ "rebase", "-q" });
                try args.when(o.autostash, "--autostash");
                try args.add(&.{"topic"});
            },
            .gc => try args.add(&.{ "gc", "-q", "--prune=now" }),
            .repack => |o| {
                try args.add(&.{ "repack", "-q", "-d" });
                try args.add(&.{if (o.cruft) "--cruft" else "-a"});
            },
            .prune => try args.add(&.{ "prune", "--expire=now" }),
            .pack_refs => try args.add(&.{ "pack-refs", "--all" }),
            .abort => |of| try args.add(&.{ switch (of) {
                .merge => "merge",
                .pick => "cherry-pick",
                .revert => "revert",
                .rebase => "rebase",
            }, "--abort" }),
        }
        return out.items;
    }

    fn destination(to: To) []const u8 {
        return switch (to) {
            .new => "n",
            .directory => "d",
            .onto => |place| place.path(),
        };
    }

    /// The same by relic. An error is a refusal, or a fault the caller
    /// made.
    pub fn run(op: Op, gpa: Allocator, io: Io, repo: *Repository, grants: Grants) anyerror!Ended {
        switch (op) {
            .change => |o| try change(gpa, io, repo, o.force, grants),
            .reset => |o| try resetTo(gpa, io, repo, o.mode, if (o.to_topic) "topic" else "HEAD", grants),
            .merge => |o| {
                const target = try merging.resolve(gpa, io, repo, "topic");
                var outcome = try merging.start(gpa, io, repo, target, .{
                    .who = who,
                    .fast_forward = if (o.always_commit) .never else .allow,
                    .autostash = o.autostash,
                    .grants = grants,
                });
                defer outcome.deinit();
                if (outcome.result == .conflicted) return .stopped;
            },
            .restore => |o| try restore(gpa, io, repo, o.place, o.from_topic, grants),
            .add => |o| try add(gpa, io, repo, o.place, grants),
            .remove => |o| {
                var outcome = try remove.remove(gpa, io, repo, .{
                    .pathspecs = &.{o.place.path()},
                    .cached = o.cached,
                    .force = o.force,
                    .recursive = o.recursive,
                    .sparse = o.sparse,
                    .grants = grants,
                });
                defer outcome.deinit();
                if (outcome.refused() or outcome.sparse_only.len != 0) return .refused;
            },
            .move => |o| {
                var outcome = try move.move(gpa, io, repo, .{
                    .sources = &.{o.place.path()},
                    .destination = destination(o.to),
                    .force = o.force,
                    .skip_errors = o.skip,
                    .sparse = o.sparse,
                    .grants = grants,
                });
                defer outcome.deinit();
                if (outcome.refused()) return .refused;
            },
            .clean => |o| {
                var outcome = try clean.clean(gpa, io, repo, .{
                    .force = if (o.repositories) .nested_repositories else .yes,
                    .directories = o.directories,
                    .ignored = o.ignored,
                });
                defer outcome.deinit();
                if (outcome.failures.len != 0) return outcome.failures[0].err;
            },
            .stash_push => |o| _ = try stash.push(io, repo, .{ .who = who, .untracked = o.untracked, .keep_index = o.keep_index, .grants = grants }),
            .stash_pop => |o| {
                var applied = try stash.pop(io, repo, 0, .{ .who = who, .index = o.index, .grants = grants });
                defer applied.deinit();
                if (!applied.isClean()) return .stopped;
            },
            .commit => |o| _ = try commit_mod.commit(io, repo, .{ .author = who, .committer = who, .message = "made\n" }, .{
                .amend = o.amend,
                .allow_empty = o.allow_empty,
                .grants = grants,
            }),
            .pick, .revert => {
                const commits = [_]Oid{try named(gpa, io, repo, if (op == .pick) "refs/heads/topic" else "HEAD")};
                const options: sequencer.Options = .{ .who = who, .grants = grants };
                var outcome = if (op == .pick)
                    try sequencer.pick(gpa, io, repo, &commits, options)
                else
                    try sequencer.revert(gpa, io, repo, &commits, options);
                defer outcome.deinit();
                if (outcome.stopped != null) return .stopped;
            },
            .rebase => |o| {
                var outcome = try rebase.start(gpa, io, repo, try named(gpa, io, repo, "refs/heads/topic"), .{
                    .who = who,
                    .onto_name = "topic",
                    .autostash = o.autostash,
                    .grants = grants,
                });
                defer outcome.deinit();
                if (outcome.result == .stopped) return .stopped;
            },
            .gc => _ = try collect.collect(gpa, io, repo, .{
                .clock = .{ .now = date.timestamp(testgit.fixture_date) },
                .prune = .now,
                .pack = .{ .threads = 1 },
                .hooks = null,
                .programs = grants.programs,
            }),
            .repack => |o| _ = try repack.repack(gpa, io, repo, .{
                .mode = if (o.cruft) .cruft else .all,
                .delete = true,
                .pack = .{ .threads = 1 },
                .programs = grants.programs,
            }),
            .prune => _ = try prune.prune(gpa, io, repo, .{ .programs = grants.programs }),
            .pack_refs => try gc.packRefs(io, repo, .{ .include = &.{"*"}, .hooks = null }),
            .abort => |of| switch (of) {
                .merge => _ = try merging.abort(gpa, io, repo, .{ .who = who, .grants = grants }),
                .pick, .revert => try sequencer.abort(gpa, io, repo, .{ .who = who, .grants = grants }),
                .rebase => _ = try rebase.abort(gpa, io, repo, .{ .who = who, .grants = grants }),
            },
        }
        return .done;
    }
};

/// How an operation that did not go through ended, from what it left. git
/// exits with 1 for a conflict and for a refusal both, and relic says of a
/// revert that comes to nothing that it stopped, where nothing is under way.
pub fn stoppedOrRefused(before: *const lefts.Left, after: *const lefts.Left) Ended {
    return if (after.stopped and !before.stopped) .stopped else .refused;
}

/// What the ref `name` leads to.
fn named(gpa: Allocator, io: Io, repo: *Repository, name: []const u8) !Oid {
    const found = try repo.refStore().resolve(gpa, io, name) orelse return error.NoSuchRef;
    gpa.free(found.name);
    return found.oid;
}

/// `git checkout topic`: the files and the index brought from `HEAD`'s tree
/// to the other branch's, what is staged and changed beside them kept, and
/// `HEAD` moved; what a command in progress left goes.
fn change(gpa: Allocator, io: Io, repo: *Repository, force: bool, grants: Grants) !void {
    var head = try head_mod.read(gpa, io, repo);
    defer head.deinit(gpa);
    const tree = try repo.commitTree(io, try named(gpa, io, repo, "refs/heads/topic"));
    {
        var locked = try repo.lockIndex(io);
        defer locked.deinit(io);
        if (force) {
            try reset.toTree(gpa, io, repo, .{ .index = &locked.index, .tree = tree, .mode = .hard, .grants = grants });
        } else {
            var moved = try three_way.fastForward(gpa, io, repo, .{ .index = &locked.index, .old = try repo.headTree(io), .new = tree }, .{ .grants = grants });
            moved.deinit();
        }
        try locked.commit(io);
    }
    var hex: [hash.max_hex_len]u8 = undefined;
    const from = head.shortName() orelse (head.oid orelse return error.UnbornBranch).hex(&hex);
    var message: [128]u8 = undefined;
    try head_mod.attach(io, repo, "refs/heads/topic", head.oid, .{ .who = who, .message = try std.mem.print(&message, "checkout: moving from {s} to topic", .{from}), .hooks = null });
    // What a rebase or a pick before it left.
    try under_way.endAll(io, repo, .{ .who = who, .hooks = null });
}

/// `git reset --<mode> <name>`.
fn resetTo(gpa: Allocator, io: Io, repo: *Repository, mode: Op.Mode, name: []const u8, grants: Grants) !void {
    var head = try head_mod.read(gpa, io, repo);
    defer head.deinit(gpa);
    const current = head.oid orelse return error.UnbornBranch;
    const to = if (std.mem.eql(u8, name, "HEAD")) current else try named(gpa, io, repo, "refs/heads/topic");
    if (mode == .merge) return sequencer.resetMerge(gpa, io, repo, if (to.eql(current)) null else to, .{ .who = who, .grants = grants, .target_name = name });
    if (mode == .soft) {
        // git resets nothing softly while a merge waits or a path is in
        // conflict.
        var index = try repo.openIndex(io);
        defer index.deinit();
        for (index.items()) |entry| if (entry.stage != 0) return error.UnmergedIndex;
    } else {
        var locked = try repo.lockIndex(io);
        defer locked.deinit(io);
        const tree = try repo.commitTree(io, to);
        if (mode == .hard) {
            try reset.toTree(gpa, io, repo, .{ .index = &locked.index, .tree = tree, .mode = .hard, .grants = grants });
        } else {
            var left_out: three_way.LeftOut = try .read(gpa, io, repo);
            defer left_out.deinit();
            _ = try worktree.resetIndex(gpa, io, .{ .index = &locked.index, .db = repo.objectDatabase(), .tree = tree, .patterns = if (left_out.patterns) |*patterns| patterns else null });
        }
        try locked.commit(io);
    }
    try repo.refStore().root().replace(repo.allocator(), io, .orig_head, .{ .oid = current, .hooks = null });
    var message: [64]u8 = undefined;
    try head_mod.advance(io, repo, head, to, .{ .who = who, .message = try std.mem.print(&message, "reset: moving to {s}", .{name}), .hooks = null });
}

/// `git checkout [topic] -- <path>`: each entry at the path or below it, of
/// the index or of the other branch, written over what is there, a file over
/// a directory and a directory over a file among it.
fn restore(gpa: Allocator, io: Io, repo: *Repository, place: Place, from_topic: bool, grants: Grants) !void {
    var arena_instance: std.heap.ArenaAllocator = .init(gpa);
    defer arena_instance.deinit();
    const arena = arena_instance.allocator();
    var locked = try repo.lockIndex(io);
    defer locked.deinit(io);
    var writes: std.ArrayList(worktree.PathWrite) = .empty;
    if (from_topic) {
        const tree = try repo.commitTree(io, try named(gpa, io, repo, "refs/heads/topic"));
        const flat = try worktree.flatten(arena, io, repo.objectDatabase(), tree);
        var it = flat.iterator();
        while (it.next()) |item| if (drawn.isUnder(item.key_ptr.*, place.path())) {
            try writes.append(arena, .{ .path = item.key_ptr.*, .blob = .{ .mode = item.value_ptr.mode, .oid = item.value_ptr.oid } });
        };
    } else for (locked.index.items()) |entry| {
        if (!drawn.isUnder(entry.path, place.path())) continue;
        if (entry.stage != 0) return error.UnmergedIndex;
        // git has no content for a path staged as coming.
        if (entry.intent_to_add) return error.PathspecUnmatched;
        try writes.append(arena, .{ .path = try arena.dupe(u8, entry.path), .blob = .{ .mode = entry.mode, .oid = entry.oid } });
    }
    if (writes.items.len == 0) return error.PathspecUnmatched;
    var state = try repo.loadWorktree(io, .{ .filters = grants.filters });
    defer state.deinit(io);
    _ = try worktree.writePaths(gpa, io, repo.workDirectory().?, .{
        .index = &locked.index,
        .db = repo.objectDatabase(),
        .writes = writes.items,
        .force = true,
        .replace_directories = true,
    }, .{ .rules = state.rules(), .programs = grants.programs });
    try locked.commit(io);
}

/// `git add -A`, or `git add -- <path>`.
fn add(gpa: Allocator, io: Io, repo: *Repository, place: ?Place, grants: Grants) !void {
    var locked = try repo.lockIndex(io);
    defer locked.deinit(io);
    var state = try repo.loadWorktree(io, .{ .filters = grants.filters });
    defer state.deinit(io);
    var spec: ?pathspec.Pathspec = if (place) |p| try pathspec.parse(gpa, &.{p.path()}) else null;
    defer if (spec) |*parsed| parsed.deinit();
    _ = try worktree.addAll(gpa, io, repo.workDirectory().?, .{ .index = &locked.index, .db = repo.objectDatabase() }, .{
        .rules = state.rules(),
        .paths = if (spec) |*parsed| parsed else null,
        .programs = grants.programs,
    });
    try locked.commit(io);
}
