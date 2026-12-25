//! Crashes during the writes a repository lives by (design §12c), on
//! shakedown's simulated disk: a ref update, a transaction of more refs
//! than it keeps locks open for, a received pack and the ref
//! that publishes it, an index write, a checkout, `pack-refs`,
//! `reflog expire`, `prune` and `repack` (`-a -d`, `--cruft -d` and
//! `--geometric=2 -d --write-midx`), the commit graph `gc` writes and
//! `maintenance`'s loose-objects and incremental-repack tasks, and what
//! writes loose objects and then moves a ref to them (a commit, a merge, a
//! rebase, a cherry-pick, a tag, a fetch below `fetch.unpackLimit`),
//! a patch applied to the index, an autostash, an object another handle had
//! written, a push to the repository itself and a commit's objects under
//! `core.fsyncMethod=batch`, each stopped before
//! every `Io` call it makes and every state the disk could come back in
//! after that tried. airlock's syncs and renames reach the simulated disk
//! through its seam, at the strength each one has.
//!
//! What every state must be: a repository relic opens, whose index reads
//! whole and whose status never calls a changed file clean (git's racy
//! rule, with the disk's clock at one second, so every file written in the
//! second the index is written is racily clean); and, copied out of the
//! simulation, a repository `git fsck --full` passes, with every ref the
//! run changes at its old value or its new one and no commit lost. Once the
//! run has returned, what it made durable is what is there: a ref in a
//! reftable at its new value, an autostash named, a durable checkout's files
//! in the working tree. A ref in a file of its own and the index are synced
//! and their names are not, as git leaves them, so either value is right
//! there after the return too. The
//! repository asks for every sync git has (`core.fsync=all`), by
//! `core.fsyncMethod=fsync` in every case but the one of `batch`, and the
//! checkout syncs what it writes, so what git promises under that
//! configuration is what is held.
//!
//! Each distinct state is checked by git once, after the simulation, so a
//! state reached from many crash points costs one `git fsck`.
const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const testing = std.testing;
const Io = std.Io;
const shakedown = @import("shakedown");
const seam = @import("airlock.testing");
const testgit = @import("git.zig");
const testing_io = @import("io.zig");
const repo_mod = @import("../repo/repo.zig");
const checkout = @import("../checkout/checkout.zig");
const hash = @import("../hash/hash.zig");
const object = @import("../object/object.zig");
const refs = @import("../refs/refs.zig");
const reflog = @import("../refs/reflog.zig");
const fs_mod = @import("../fs/fs.zig");
const gc = @import("../maintenance/gc.zig");
const prune = @import("../maintenance/prune.zig");
const repack = @import("../maintenance/repack.zig");
const maintenance = @import("../maintenance/maintenance.zig");
const maintenance_run = @import("../maintenance/run.zig");
const commit_mod = @import("../commit/commit.zig");
const merging = @import("../commit/merging.zig");
const sequencer = @import("../commit/sequencer.zig");
const rebase_mod = @import("../rebase/rebase.zig");
const stash = @import("../commit/stash.zig");
const apply = @import("../patch/apply.zig");
const fetch_mod = @import("../transport/fetch.zig");
const push_mod = @import("../transport/push.zig");
const platform = @import("../fs/platform.zig");
const date = @import("../text.zig").date;
const order = @import("../text.zig").order;
const Oid = hash.Oid;

const os = builtin.target.os.tag;

/// The simulated disk's names, as this platform's file systems compare them.
const names: @FieldType(shakedown.Sim.Fs.Options, "names") = if (os.isDarwin()) .darwin else if (os == .windows) .windows else .posix;

/// git's racy-git granularity: a file system that keeps whole seconds.
const granularity: Io.Duration = .fromSeconds(1);

const who: object.Signature = .{ .name = "Fixture", .email = "fixture@example.com", .when_secs = testgit.fixture_date, .offset_minutes = 0 };

const Kind = enum { ref_update, many_refs, pack_receive, index_write, checkout, pack_refs, reflog_expire, prune, repack, repack_cruft, repack_geometric, commit_graph, loose_objects, incremental_repack, commit, merge, rebase, cherry_pick, tag, fetch, apply_index, autostash, autostash_ref, retried, found, push_here, batch };

/// A directory tree held in memory: what is put on the simulated disk
/// before a run, and what a crash state holds.
const Image = struct {
    /// Directories, parents first.
    dirs: std.ArrayList([]u8) = .empty,
    files: std.ArrayList(File) = .empty,

    const File = struct { path: []u8, bytes: []u8, mtime: i96 = 0 };

    fn deinit(image: *Image, gpa: std.mem.Allocator) void {
        for (image.dirs.items) |d| gpa.free(d);
        image.dirs.deinit(gpa);
        for (image.files.items) |f| {
            gpa.free(f.path);
            gpa.free(f.bytes);
        }
        image.files.deinit(gpa);
    }

    /// Everything under `dir`, read through `io`; `.git/hooks` left out.
    fn read(gpa: std.mem.Allocator, io: Io, dir: Io.Dir) !Image {
        var image: Image = .{};
        errdefer image.deinit(gpa);
        try image.readInto(gpa, io, dir, "");
        std.mem.sortUnstable(File, image.files.items, {}, struct {
            fn less(_: void, a: File, b: File) bool {
                return std.mem.lessThan(u8, a.path, b.path);
            }
        }.less);
        return image;
    }

    fn readInto(image: *Image, gpa: std.mem.Allocator, io: Io, dir: Io.Dir, prefix: []const u8) !void {
        var it = dir.iterate();
        while (try it.next(io)) |entry| {
            const path = if (prefix.len == 0) try gpa.dupe(u8, entry.name) else try std.Io.Dir.path.join(gpa, &.{ prefix, entry.name });
            var kept = false;
            defer if (!kept) gpa.free(path);
            switch (entry.kind) {
                .directory => {
                    if (std.mem.eql(u8, path, ".git/hooks")) continue;
                    try image.dirs.append(gpa, path);
                    kept = true;
                    var sub = try dir.openDir(io, entry.name, .{ .iterate = true });
                    defer sub.close(io);
                    try image.readInto(gpa, io, sub, path);
                },
                .file => {
                    const bytes = try dir.readFileAlloc(io, entry.name, gpa, .limited(16 << 20));
                    errdefer gpa.free(bytes);
                    const stat = try dir.statFile(io, entry.name, .{});
                    try image.files.append(gpa, .{ .path = path, .bytes = bytes, .mtime = stat.mtime.nanoseconds });
                    kept = true;
                },
                else => return error.UnexpectedEntry,
            }
        }
    }

    /// The image's identity: every path and its bytes, in order.
    fn digest(image: *const Image) [32]u8 {
        var h: std.crypto.hash.sha2.Sha256 = .init(.{});
        for (image.files.items) |f| {
            h.update(f.path);
            h.update(&std.mem.toBytes(@as(u64, f.bytes.len)));
            h.update(f.bytes);
            h.update(&std.mem.toBytes(f.mtime));
        }
        for (image.dirs.items) |d| {
            h.update(d);
            h.update("/");
        }
        return h.finalResult();
    }

    /// Write the image into `dir` through `io`.
    fn write(image: *const Image, io: Io, dir: Io.Dir) !void {
        for (image.dirs.items) |d| try dir.createDirPath(io, d);
        for (image.files.items) |f| try dir.writeFile(io, .{ .sub_path = f.path, .data = f.bytes });
    }
};

/// The repositories every case starts from, made by git.
const Seeds = struct {
    /// `main` at the first commit, its objects loose.
    before: Image,
    /// `main` at the first commit, checked out; `next` at the second; packed.
    after: Image,
    /// `after` with what `prune` takes away: an unreachable blob and
    /// commit, loose copies of packed objects, a stale temporary file.
    pruning: Image,
    /// The objects nothing reaches in `pruning`, as `unreachableObjects` gives
    /// them: with every reachable one, what a repack keeps at every crash.
    pruning_unreachable: []u8,
    /// `before` with a bare repository in `.git/source.git` whose only
    /// branch is `next` at the second commit.
    fetching: Image,
    /// `main` a commit of its own past the first, checked out, and `next` at
    /// the second: what a merge, a rebase and a cherry-pick join. Packed.
    diverged: Image,
    /// The second commit's objects that the first lacks.
    pack: []u8,
    first: [40]u8,
    second: [40]u8,
    /// `main` in `diverged`.
    third: [40]u8,

    fn make(gpa: std.mem.Allocator, io: Io, format: testgit.RefFormat) !Seeds {
        var git = try testgit.Repo.init(gpa, io, format.initArgs());
        defer git.deinit();
        try git.exec(io, &.{ "config", "core.fsync", "all" });
        try git.exec(io, &.{ "config", "core.fsyncMethod", "fsync" });
        try git.writeFile(io, "a", "one\n");
        try git.writeFile(io, "dir/b", "bee\n");
        try git.exec(io, &.{ "add", "." });
        try git.exec(io, &.{ "commit", "-qm", "first" });
        var seeds: Seeds = undefined;
        seeds.before = try Image.read(gpa, io, git.dir);
        errdefer seeds.before.deinit(gpa);

        try git.exec(io, &.{ "checkout", "-qb", "next" });
        try git.writeFile(io, "a", "two\n");
        try git.writeFile(io, "dir/c", "sea\n");
        try git.exec(io, &.{ "add", "." });
        try git.exec(io, &.{ "commit", "-qm", "second" });
        try git.exec(io, &.{ "checkout", "-q", "main" });
        seeds.pack = try git.runInput(io, &.{ "pack-objects", "--revs", "--stdout", "-q" }, "next\n^main\n");
        errdefer gpa.free(seeds.pack);
        try git.exec(io, &.{ "repack", "-adq" });
        seeds.after = try Image.read(gpa, io, git.dir);
        errdefer seeds.after.deinit(gpa);

        const dangling = try git.runInput(io, &.{ "hash-object", "-w", "--stdin" }, "nothing reaches this\n");
        gpa.free(dangling);
        const tree = try git.line(io, &.{ "rev-parse", "main^{tree}" });
        defer gpa.free(tree);
        gpa.free(try git.line(io, &.{ "commit-tree", tree, "-m", "nothing reaches this either" }));
        try git.writeFile(io, ".git/objects/pack/tmp_pack_stale", "x");
        seeds.pruning = try Image.read(gpa, io, git.dir);
        errdefer seeds.pruning.deinit(gpa);
        seeds.pruning_unreachable = try unreachableObjects(&git, io);
        errdefer gpa.free(seeds.pruning_unreachable);
        // Loose copies of packed objects: the first commit's, as they were
        // before the repack. git writes none of an object a pack holds.
        for (seeds.before.files.items) |f| {
            if (!std.mem.startsWith(u8, f.path, ".git/objects/") or f.path.len != ".git/objects/".len + 41) continue;
            const path = try gpa.dupe(u8, f.path);
            errdefer gpa.free(path);
            const bytes = try gpa.dupe(u8, f.bytes);
            errdefer gpa.free(bytes);
            try seeds.pruning.files.append(gpa, .{ .path = path, .bytes = bytes, .mtime = f.mtime });
        }
        for (seeds.before.dirs.items) |d| {
            if (!std.mem.startsWith(u8, d, ".git/objects/") or d.len != ".git/objects/".len + 2) continue;
            for (seeds.pruning.dirs.items) |have| {
                if (std.mem.eql(u8, have, d)) break;
            } else {
                const dir = try gpa.dupe(u8, d);
                errdefer gpa.free(dir);
                try seeds.pruning.dirs.append(gpa, dir);
            }
        }

        const first = try git.line(io, &.{ "rev-parse", "main" });
        defer gpa.free(first);
        const second = try git.line(io, &.{ "rev-parse", "next" });
        defer gpa.free(second);
        @memcpy(&seeds.first, first);
        @memcpy(&seeds.second, second);

        try git.exec(io, &.{ "clone", "-q", "--bare", "--no-local", "--single-branch", "--template=", "-b", "next", ".", ".git/source.git" });
        seeds.fetching = try beside(gpa, io, &seeds.before, git.dir, ".git/source.git");
        errdefer seeds.fetching.deinit(gpa);
        seeds.diverged = try diverge(gpa, io, format, &seeds);
        return seeds;
    }

    /// `base` and, at its path, the directory `path` of `dir`.
    fn beside(gpa: std.mem.Allocator, io: Io, base: *const Image, dir: Io.Dir, path: []const u8) !Image {
        var image: Image = .{};
        errdefer image.deinit(gpa);
        for (base.dirs.items) |d| try image.dirs.append(gpa, try gpa.dupe(u8, d));
        for (base.files.items) |f| try image.files.append(gpa, .{ .path = try gpa.dupe(u8, f.path), .bytes = try gpa.dupe(u8, f.bytes), .mtime = f.mtime });
        try image.dirs.append(gpa, try gpa.dupe(u8, path));
        var sub = try dir.openDir(io, path, .{ .iterate = true });
        defer sub.close(io);
        try image.readInto(gpa, io, sub, path);
        return image;
    }

    /// `diverged`, its first two commits the other seeds', and `third`.
    fn diverge(gpa: std.mem.Allocator, io: Io, format: testgit.RefFormat, seeds: *Seeds) !Image {
        var git = try testgit.Repo.init(gpa, io, format.initArgs());
        defer git.deinit();
        try git.exec(io, &.{ "config", "core.fsync", "all" });
        try git.exec(io, &.{ "config", "core.fsyncMethod", "fsync" });
        try git.writeFile(io, "a", "one\n");
        try git.writeFile(io, "dir/b", "bee\n");
        try git.exec(io, &.{ "add", "." });
        try git.exec(io, &.{ "commit", "-qm", "first" });
        try git.exec(io, &.{ "checkout", "-qb", "next" });
        try git.writeFile(io, "a", "two\n");
        try git.writeFile(io, "dir/c", "sea\n");
        try git.exec(io, &.{ "add", "." });
        try git.exec(io, &.{ "commit", "-qm", "second" });
        const second = try git.line(io, &.{ "rev-parse", "next" });
        defer gpa.free(second);
        try testing.expectEqualStrings(&seeds.second, second);
        try git.exec(io, &.{ "checkout", "-q", "main" });
        try git.writeFile(io, "dir/b", "bay\n");
        try git.exec(io, &.{ "commit", "-qam", "third" });
        const third = try git.line(io, &.{ "rev-parse", "main" });
        defer gpa.free(third);
        @memcpy(&seeds.third, third);
        try git.exec(io, &.{ "repack", "-adq" });
        return Image.read(gpa, io, git.dir);
    }
};

/// Whether a reftable's tables are merged after a transaction, by git's
/// geometric rule, or kept as they were written.
const Tables = enum { merged, kept };

/// One operation, run by `shakedown.everyCrash`.
pub const Case = struct {
    kind: Kind,
    tables: Tables,
    /// What the exploration allocates from: `everyCrash`'s.
    gpa: std.mem.Allocator,
    seeds: *const Seeds,
    format: testgit.RefFormat,
    /// Every state the crashes left, by digest: git checks each once.
    states: std.array_hash_map.Auto([32]u8, State) = .empty,
    /// Whether the run has returned: what it made durable is owed from then.
    returned: bool = false,
    /// Whether the transaction of `many_refs` is prepared: every new value is
    /// whole in its lock from then.
    prepared: bool = false,
    /// What relic allocates in a run: a crash abandons the run's task
    /// without its defers, so the run's memory is freed with this.
    arena: std.heap.ArenaAllocator,
    h: ?*seam.Seam = null,
    /// What the last run that failed by itself met: `everyCrash` says only
    /// that its first run, which nothing stops, did.
    met: ?anyerror = null,

    /// What a crash left, and whether a crash after the run had returned
    /// left it: such a state holds what the run made durable.
    const State = struct { image: Image, returned: bool };

    fn deinit(c: *Case) void {
        for (c.states.values()) |*state| state.image.deinit(c.gpa);
        c.states.deinit(c.gpa);
        c.arena.deinit();
    }

    fn seed(c: *const Case) *const Image {
        return switch (c.kind) {
            .pack_receive => &c.seeds.before,
            .fetch => &c.seeds.fetching,
            .merge, .rebase, .cherry_pick => &c.seeds.diverged,
            .prune, .repack, .repack_cruft, .repack_geometric, .commit_graph, .loose_objects, .incremental_repack => &c.seeds.pruning,
            else => &c.seeds.after,
        };
    }

    pub fn setUp(c: *Case, sim: *shakedown.Sim) !void {
        c.returned = false;
        c.prepared = false;
        const fs = sim.fs();
        const image = c.seed();
        for (image.dirs.items) |d| try fs.mkdir(d);
        for (image.files.items) |f| {
            if (c.kind != .batch or !std.mem.eql(u8, f.path, ".git/config")) {
                try fs.write(f.path, f.bytes);
                continue;
            }
            const method = "fsyncMethod = fsync";
            try testing.expectEqual(1, std.mem.count(u8, f.bytes, method));
            const config = try std.mem.replaceOwned(u8, c.gpa, f.bytes, method, "fsyncMethod = batch");
            defer c.gpa.free(config);
            try fs.write(f.path, config);
        }
        if (c.kind == .autostash or c.kind == .autostash_ref) try fs.write("a", uncommitted);
        if (c.kind == .index_write or c.kind == .commit) {
            try fs.write("a", "thr\n");
            try fs.write("dir/d", "dee\n");
        }
        c.h = try seam.Seam.create(c.gpa, sim.io(), .{ .trace = .off });
    }

    pub fn tearDown(c: *Case) void {
        if (c.h) |h| h.destroy();
        c.h = null;
        _ = c.arena.reset(.free_all);
    }

    /// The repository at the simulated disk's root. The file that measures
    /// its times is not what is under test, so it is never made: with a
    /// clock that keeps whole seconds every file written in the index's own
    /// second has its nanoseconds zero, and is racily clean all the same.
    fn open(c: *Case, io: Io) !repo_mod.Repository {
        var repo = try repo_mod.Repository.open(c.arena.allocator(), io, Io.Dir.cwd(), .{
            .discover = false,
            .ownership = .trust,
        });
        var unwritable: testing_io.Unwritable = .init(testing.io, .{});
        _ = try repo.timestampResolution(unwritable.io());
        if (c.tables == .kept) {
            var options = repo.refStore().reftableOptions();
            options.auto_compact = false;
            repo.refStore().configureReftable(options);
        }
        return repo;
    }

    pub fn run(c: *Case, base: Io) !void {
        _ = base;
        c.operate() catch |err| {
            c.met = err;
            return err;
        };
    }

    fn operate(c: *Case) !void {
        const io = c.h.?.io();
        const gpa = c.arena.allocator();
        var repo = try c.open(io);
        switch (c.kind) {
            .ref_update => try c.moveRef(io, &repo, "refs/heads/main", .{ .direct = try Oid.parse(.sha1, &c.seeds.second) }),
            .many_refs => {
                var tx = repo.beginRefs(null);
                defer tx.deinit(io);
                for (many_tags) |name| try tx.create(name, .{ .direct = try Oid.parse(.sha1, &c.seeds.second) });
                try tx.prepare(io);
                c.prepared = true;
                try tx.commit(io, .{ .who = who, .message = "crash" });
            },
            .pack_receive => {
                var reader: Io.Reader = .fixed(c.seeds.pack);
                var received = try repo.objectDatabase().receivePack(io, &reader, .{});
                try c.moveRef(io, &repo, "refs/heads/next", .{ .direct = try Oid.parse(.sha1, &c.seeds.second) });
                received.deinit(io);
            },
            .index_write => {
                var locked = try repo.lockIndex(io);
                var state = try repo.loadWorktree(io, .{ .filters = .none });
                defer state.deinit(io);
                _ = try checkout.addAll(gpa, io, repo.workDirectory().?, .{ .index = &locked.index, .db = repo.objectDatabase() }, .{ .rules = state.rules(), .programs = null });
                try locked.commit(io);
                locked.deinit(io);
                // The same size in the same second: only the content
                // tells it from what the index holds.
                try Io.Dir.cwd().writeFile(io, .{ .sub_path = "a", .data = "fou\n" });
            },
            .checkout => {
                var locked = try repo.lockIndex(io);
                const tree = try repo.commitTree(io, try Oid.parse(.sha1, &c.seeds.second));
                var state = try repo.loadWorktree(io, .{ .filters = .none });
                defer state.deinit(io);
                _ = try checkout.checkout(gpa, io, repo.workDirectory().?, .{ .index = &locked.index, .db = repo.objectDatabase(), .tree = tree, .mode = .replace_staged }, .{
                    .durability = .durable,
                    .rules = state.rules(),
                    .programs = null,
                });
                try locked.commit(io);
                locked.deinit(io);
                try c.moveRef(io, &repo, "HEAD", .{ .symbolic = "refs/heads/next" });
            },
            .commit => {
                var locked = try repo.lockIndex(io);
                var state = try repo.loadWorktree(io, .{ .filters = .none });
                defer state.deinit(io);
                _ = try checkout.addAll(gpa, io, repo.workDirectory().?, .{ .index = &locked.index, .db = repo.objectDatabase() }, .{ .rules = state.rules(), .programs = null });
                try locked.commit(io);
                locked.deinit(io);
                _ = try commit_mod.commit(io, &repo, .{ .author = who, .committer = who, .message = moved }, .{ .grants = .none });
            },
            .merge => {
                const outcome = try merging.start(gpa, io, &repo, .{ .oid = try Oid.parse(.sha1, &c.seeds.second), .name = "next", .kind = .branch }, .{ .who = who, .message = moved, .grants = .none });
                if (outcome.result != .merged) return error.NotMerged;
            },
            .rebase => {
                const outcome = try rebase_mod.start(gpa, io, &repo, try Oid.parse(.sha1, &c.seeds.second), .{ .who = who, .grants = .none });
                if (outcome.result != .done) return error.NotRebased;
            },
            .cherry_pick => {
                const outcome = try sequencer.pick(gpa, io, &repo, &.{try Oid.parse(.sha1, &c.seeds.second)}, .{ .who = who, .grants = .none });
                if (outcome.stopped != null) return error.NotPicked;
            },
            .tag => {
                const tag = try repo.writeTag(io, .{ .target = try Oid.parse(.sha1, &c.seeds.first), .target_type = .commit, .name = "v1", .tagger = who, .message = moved }, .{});
                try c.moveRef(io, &repo, "refs/tags/v1", .{ .direct = tag });
            },
            .fetch => {
                const outcome = try fetch_mod.fetch(gpa, io, &repo, "./.git/source.git", .{ .refspecs = &.{"refs/heads/next:refs/heads/next"}, .tags = .none, .hooks = null, .who = who, .means = .none });
                // Below `fetch.unpackLimit`: stored loose.
                if (outcome.pack != null or outcome.objects == 0) return error.NotLoose;
            },
            .apply_index => {
                const outcome = try apply.apply(gpa, io, &repo, "diff --git a/a b/a\n--- a/a\n+++ b/a\n@@ -1 +1 @@\n-one\n+six\n", .{ .target = .cached, .grants = .none });
                if (!outcome.written) return error.NotApplied;
            },
            .autostash, .autostash_ref => {
                const place: stash.Autostash = if (c.kind == .autostash) .{ .file = autostash_file } else .{ .ref = .merge_autostash };
                if (try stash.createAutostash(io, &repo, place, .{ .who = who, .grants = .none }) == null) return error.NothingStashed;
            },
            .retried => try c.tagRetried(io, &repo),
            .found => {
                // Another handle's, which names it nowhere and syncs no name.
                const tag: object.Tag.Fields = .{ .target = try Oid.parse(.sha1, &c.seeds.first), .target_type = .commit, .name = "v1", .tagger = who, .message = moved };
                var other = try c.open(io);
                _ = try other.writeTag(io, tag, .{});
                try c.moveRef(io, &repo, "refs/tags/v1", .{ .direct = try repo.writeTag(io, tag, .{}) });
                other.deinit(io);
            },
            .push_here => {
                const tag = try repo.writeTag(io, .{ .target = try Oid.parse(.sha1, &c.seeds.first), .target_type = .commit, .name = "v1", .tagger = who, .message = moved }, .{});
                const outcome = try push_mod.push(gpa, io, &repo, "./.git", .{ .refspecs = &.{try gpa.print("{f}:refs/tags/v1", .{tag})}, .hooks = null, .who = who, .means = .none });
                if (!outcome.unpack_ok or outcome.anyRejected()) return error.NotPushed;
            },
            .batch => try c.commitBatch(io, &repo),
            .pack_refs => try gc.packRefs(io, &repo, .{ .include = &.{"*"}, .hooks = null }),
            .reflog_expire => try gc.expireReflogs(gpa, io, &repo, .{ .clock = .{ .now = date.timestamp(testgit.fixture_date) }, .expire = date.expire_all }),
            .prune => _ = try prune.prune(gpa, io, &repo, .{ .programs = null }),
            .repack => _ = try repack.repack(gpa, io, &repo, .{ .mode = .all, .delete = true, .update_server_info = false, .pack = .{ .threads = 1 }, .programs = null }),
            .repack_cruft => _ = try repack.repack(gpa, io, &repo, .{ .mode = .cruft, .delete = true, .update_server_info = false, .pack = .{ .threads = 1 }, .programs = null }),
            .repack_geometric => _ = try repack.repack(gpa, io, &repo, .{ .geometric = 2, .delete = true, .write_midx = true, .update_server_info = false, .pack = .{ .threads = 1 }, .programs = null }),
            .commit_graph => _ = try maintenance.writeConfiguredCommitGraph(gpa, io, &repo, .gc),
            .loose_objects, .incremental_repack => {
                const report = try maintenance_run.run(gpa, io, &repo, .{ .clock = .{ .now = date.timestamp(testgit.fixture_date) }, .tasks = &.{if (c.kind == .loose_objects) .loose_objects else .incremental_repack}, .pack = .{ .threads = 1 }, .programs = null, .hooks = null });
                for (std.enums.values(maintenance_run.Task)) |task| switch (report.outcomes.get(task)) {
                    .failed => |err| return err,
                    else => {},
                };
            },
        }
        c.returned = true;
        repo.deinit(io);
    }

    /// A tag refused once its directory is made: the second try finds that
    /// there, and owes its name all the same.
    fn tagRetried(c: *Case, io: Io, repo: *repo_mod.Repository) !void {
        const tag: object.Tag.Fields = .{ .target = try Oid.parse(.sha1, &c.seeds.first), .target_type = .commit, .name = "v1", .tagger = who, .message = moved };
        c.h.?.setPlan(&.{seam.fail(seam.data_sync, 1, seam.io_error)});
        if (repo.writeTag(io, tag, .{})) |_| return error.NotRefused else |_| {}
        c.h.?.setPlan(&.{});
        try c.moveRef(io, repo, "refs/tags/v1", .{ .direct = try repo.writeTag(io, tag, .{}) });
    }

    /// Two blobs, their tree and a commit: each object's bytes ordered
    /// before its name, and the names made durable before the ref.
    fn commitBatch(c: *Case, io: Io, repo: *repo_mod.Repository) !void {
        const gpa = c.arena.allocator();
        const db = repo.objectDatabase();
        if (db.settings().fsync.sync(.loose_object) != .batch) return error.NotBatched;
        var tree: object.Tree.Builder = .init(gpa, .sha1);
        try tree.add(.file, "a", try db.write(io, .blob, "thr\n"));
        try tree.add(.file, "d", try db.write(io, .blob, "dee\n"));
        const commit = try repo.writeCommit(io, .{ .tree = try db.write(io, .tree, try tree.build()), .parents = &.{try Oid.parse(.sha1, &c.seeds.first)}, .author = who, .committer = who, .message = moved }, .{});
        try c.moveRef(io, repo, "refs/heads/main", .{ .direct = commit });
    }

    /// What `check` compares a state with besides the storage: whether the
    /// run had returned, where it makes durable what it did, and whether its
    /// locks hold whole values. A state right while the run was under way is
    /// judged again there.
    pub fn promised(c: *const Case) u64 {
        return @as(u64, @intFromBool(c.owed())) | (@as(u64, @intFromBool(c.prepared)) << 1);
    }

    /// Whether what the run did is to be there after a crash now.
    fn owed(c: *const Case) bool {
        return c.returned and c.durable();
    }

    /// Whether what the run did outlasts a crash once it has returned.
    fn durable(c: *const Case) bool {
        return switch (c.kind) {
            // A reftable's list is durable, name and all, before the
            // transaction ends; a ref's own file is synced and its name is
            // not, as git leaves it. A merge of the tables right after a
            // transaction syncs the same directory, and so makes up for a
            // sync the transaction left out: the case whose tables are
            // `kept` is the one that holds the transaction to its own.
            .ref_update, .many_refs, .pack_receive, .commit, .merge, .rebase, .cherry_pick, .tag, .retried, .found, .push_here, .fetch, .batch => c.format == .reftable,
            .checkout, .autostash, .autostash_ref => true,
            // The index's name is not synced, as git leaves it.
            .index_write, .apply_index => false,
            // These say the same in fewer files, or take away what nothing
            // needs: the repository before is right after them too.
            .pack_refs, .reflog_expire, .prune, .repack, .repack_cruft, .repack_geometric, .commit_graph, .loose_objects, .incremental_repack => false,
        };
    }

    fn moveRef(c: *Case, io: Io, repo: *repo_mod.Repository, name: []const u8, new: refs.Ref) !void {
        _ = c;
        var tx = repo.beginRefs(null);
        defer tx.deinit(io);
        try tx.change(name, new, .any, .{ .no_deref = true });
        try tx.prepare(io);
        try tx.commit(io, .{ .who = who, .message = "crash" });
    }

    /// What a person does after a crash before git runs again: removes the
    /// locks the crashed run held. A prepared transaction's hold their
    /// values: whatever is renamed next is whole.
    pub fn recover(c: *Case, io: Io, _: std.mem.Allocator) !void {
        const dir = try openRoot(io);
        defer dir.close(io);
        if (c.prepared) for (many_tags) |name| {
            var path: [64]u8 = undefined;
            var buffer: [64]u8 = undefined;
            const held = dir.readFile(io, try std.mem.print(&path, ".git/{s}.lock", .{name}), &buffer) catch |err| switch (err) {
                error.FileNotFound => continue,
                else => |e| return e,
            };
            if (held.len == c.seeds.second.len + 1 and std.mem.startsWith(u8, held, &c.seeds.second) and held[held.len - 1] == '\n') continue;
            std.debug.print("{s}.lock of a prepared transaction holds '{s}'\n", .{ name, held });
            return error.TornLock;
        };
        try removeLocks(io, dir);
    }

    /// `recovery` is the recovery's own allocator, whose blocks are freed
    /// before it returns; the states seen outlive it, on `c.gpa`.
    pub fn check(c: *Case, io: Io, recovery: std.mem.Allocator) !void {
        // A state is its files, their bytes and their times: one seen
        // before is checked already.
        var image = image: {
            const dir = try openRoot(io);
            defer dir.close(io);
            break :image try Image.read(c.gpa, io, dir);
        };
        const slot = try c.states.getOrPut(c.gpa, image.digest());
        const returned = c.owed();
        if (slot.found_existing) {
            // git, which has not looked yet, holds it to the most.
            slot.value_ptr.returned = slot.value_ptr.returned or returned;
            return image.deinit(c.gpa);
        }
        slot.value_ptr.* = .{ .image = image, .returned = returned };
        try c.honest(io, recovery);
    }

    /// relic reads the state whole, and its status calls no changed file
    /// clean.
    fn honest(c: *Case, base: Io, recovery: std.mem.Allocator) !void {
        defer _ = c.arena.reset(.free_all);
        // airlock's calls reach the recovered disk through a seam of its own.
        const h = try seam.Seam.create(recovery, base, .{ .trace = .off });
        defer h.destroy();
        const io = h.io();
        const gpa = c.arena.allocator();
        var repo = try c.open(io);
        defer repo.deinit(io);
        var index = try repo.openIndex(io);
        defer index.deinit();
        const wt = repo.workDirectory().?;
        var state = try repo.loadWorktree(io, .{ .filters = .none });
        defer state.deinit(io);
        var status = try checkout.status(gpa, io, wt, .{ .index = &index, .db = repo.objectDatabase() }, .{
            .rules = state.rules(),
            .head_tree = try repo.headTree(io),
            .programs = null,
        });
        defer status.deinit();
        for (index.entries.items) |entry| {
            const bytes = wt.readFileAlloc(io, entry.path, gpa, .limited(1 << 20)) catch |err| switch (err) {
                error.FileNotFound => continue,
                else => |e| return e,
            };
            if (hash.Hasher.object(.sha1, "blob", bytes).eql(entry.oid)) continue;
            const reported = status.find(entry.path) orelse return c.lied(entry.path);
            if (reported.unstaged == .unmodified) return c.lied(entry.path);
        }
    }

    fn lied(c: *Case, path: []const u8) error{RacilyClean} {
        std.debug.print("crash {t}: status calls {s} clean, its content changed\n", .{ c.kind, path });
        return error.RacilyClean;
    }

    /// Every state through git: `git fsck --full`, and each ref the run
    /// changes at its old value or its new one.
    fn checkStates(c: *Case, gpa: std.mem.Allocator, io: Io, format: testgit.RefFormat, from: usize) !void {
        var git = try testgit.Repo.init(gpa, io, &.{});
        defer git.deinit();
        for (c.states.values()[from..], from..) |*state, i| {
            try clear(io, git.dir);
            try state.image.write(io, git.dir);
            checkState(c, io, &git, state.returned) catch |err| {
                std.debug.print("crash {t} ({t} refs), state {d} of {d}, {s}:\n", .{ c.kind, format, i + 1, c.states.count(), if (state.returned) "after the run had returned" else "before the run had returned" });
                for (state.image.files.items) |f| std.debug.print("  {s} ({d} bytes)\n", .{ f.path, f.bytes.len });
                return err;
            };
        }
    }

    /// `returned`: a crash after the run had returned left it, so what the
    /// run made durable is there.
    fn checkState(c: *Case, io: Io, git: *testgit.Repo, returned: bool) !void {
        switch (c.kind) {
            // A repack moves no ref and loses no object: the unreachable
            // ones stay loose, or go into the cruft pack before the loose
            // copies go. fsck passing holds every reachable one, and the
            // objects it finds unreachable are the seed's.
            .repack, .repack_cruft, .repack_geometric, .loose_objects, .incremental_repack => {
                const held = try unreachableObjects(git, io);
                defer git.gpa.free(held);
                if (!std.mem.eql(u8, held, c.seeds.pruning_unreachable)) {
                    std.debug.print("unreachable before:\n{s}after:\n{s}", .{ c.seeds.pruning_unreachable, held });
                    return error.ObjectLost;
                }
            },
            else => {
                var fsck = try git.capture(io, &.{ "fsck", "--full", "--cache", "--no-progress", "--no-dangling" });
                defer fsck.deinit(git.gpa);
                if (fsck.code != 0) {
                    std.debug.print("git fsck ({d}):\n{s}{s}\n", .{ fsck.code, fsck.stdout, fsck.stderr });
                    return error.FsckFailed;
                }
            },
        }
        // No commit lost: both are where they were, or where the run put them.
        const first: []const u8 = &c.seeds.first;
        const second: []const u8 = &c.seeds.second;
        switch (c.kind) {
            .pack_receive => {
                try expectHeads(io, git, &.{first}, if (returned) &.{second} else &.{ "", second });
            },
            .ref_update => {
                try expectHeads(io, git, if (returned) &.{second} else &.{ first, second }, &.{second});
            },
            .many_refs => {
                var wanted: [2 + many_tags.len]Wanted = undefined;
                wanted[0] = .{ .name = "refs/heads/main", .old = first };
                wanted[1] = .{ .name = "refs/heads/next", .old = second };
                for (many_tags, wanted[2..]) |name, *want| want.* = .{ .name = name, .subject = "second" };
                try expectRefs(io, git, returned, &wanted);
            },
            // The ref where it was, or at an object git reads and that is
            // the run's. A rebase and a pick keep the message they replay.
            .commit, .batch => try expectRefs(io, git, returned, &.{ .{ .name = "refs/heads/main", .old = first, .subject = moved }, .{ .name = "refs/heads/next", .old = second } }),
            .merge => try expectRefs(io, git, returned, &.{ .{ .name = "refs/heads/main", .old = &c.seeds.third, .subject = moved }, .{ .name = "refs/heads/next", .old = second } }),
            .rebase => try expectRefs(io, git, returned, &.{ .{ .name = "refs/heads/main", .old = &c.seeds.third, .subject = "third" }, .{ .name = "refs/heads/next", .old = second } }),
            .cherry_pick => try expectRefs(io, git, returned, &.{ .{ .name = "refs/heads/main", .old = &c.seeds.third, .subject = "second" }, .{ .name = "refs/heads/next", .old = second } }),
            .tag, .retried, .found, .push_here => try expectRefs(io, git, returned, &.{ .{ .name = "refs/heads/main", .old = first }, .{ .name = "refs/heads/next", .old = second }, .{ .name = "refs/tags/v1", .subject = moved } }),
            .fetch => try expectRefs(io, git, returned, &.{ .{ .name = "refs/heads/main", .old = first }, .{ .name = "refs/heads/next", .subject = "second" } }),
            .autostash, .autostash_ref => {
                try expectHeads(io, git, &.{first}, &.{second});
                try expectWork(io, git, c.kind, returned);
            },
            // Packing moves no ref, and expiring and pruning move none:
            // each is where it was at every crash.
            .pack_refs, .reflog_expire, .prune, .commit_graph => {
                try expectHeads(io, git, &.{first}, &.{second});
            },
            .repack, .repack_cruft, .repack_geometric, .loose_objects, .incremental_repack => {
                try expectHeads(io, git, &.{first}, &.{second});
            },
            .index_write, .apply_index, .checkout => {
                try expectHeads(io, git, &.{first}, &.{second});
                const head = try git.line(io, &.{ "symbolic-ref", "HEAD" });
                defer git.gpa.free(head);
                const heads: []const []const u8 = if (c.kind == .checkout) if (returned and c.format == .reftable) &.{"refs/heads/next"} else &.{ "refs/heads/main", "refs/heads/next" } else &.{"refs/heads/main"};
                try expectOneOf(head, heads);
                if (returned) for ([_][]const u8{ "a", "dir/c" }, [_][]const u8{ "two\n", "sea\n" }) |path, wanted| {
                    const here = try git.readFile(io, path);
                    defer git.gpa.free(here);
                    try testing.expectEqualStrings(wanted, here);
                };
                // The index reads whole.
                git.gpa.free(try git.run(io, &.{ "ls-files", "-s" }));
            },
        }
    }
};

/// `git fsck --full`, which must pass, and the objects it finds nothing
/// reaches, one line each, sorted: one git process where a state's checks
/// are most of a crash test's time.
fn unreachableObjects(git: *testgit.Repo, io: Io) ![]u8 {
    var fsck = try git.capture(io, &.{ "fsck", "--full", "--no-progress", "--no-dangling", "--unreachable" });
    defer fsck.deinit(git.gpa);
    if (fsck.code != 0) {
        std.debug.print("git fsck ({d}):\n{s}{s}\n", .{ fsck.code, fsck.stdout, fsck.stderr });
        return error.FsckFailed;
    }
    var lines: std.ArrayList([]const u8) = .empty;
    defer lines.deinit(git.gpa);
    var it = std.mem.tokenizeScalar(u8, fsck.stdout, '\n');
    while (it.next()) |line| try lines.append(git.gpa, line);
    order.bytes([]const u8, lines.items);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(git.gpa);
    for (lines.items) |line| {
        try out.appendSlice(git.gpa, line);
        try out.append(git.gpa, '\n');
    }
    return out.toOwnedSlice(git.gpa);
}

/// `refs/heads/main` and `refs/heads/next` each at one of its allowed
/// values, "" for none, read by one `git for-each-ref`: a git process a
/// state, where a state's checks are most of a crash test's time.
fn expectHeads(io: Io, git: *testgit.Repo, main: []const []const u8, next: []const []const u8) !void {
    var got = try git.capture(io, &.{ "for-each-ref", "--format=%(refname) %(objectname)", "refs/heads/main", "refs/heads/next" });
    defer got.deinit(git.gpa);
    if (got.code != 0) {
        std.debug.print("git for-each-ref ({d}):\n{s}\n", .{ got.code, got.stderr });
        return error.UnexpectedValue;
    }
    const heads = [_][]const u8{ "refs/heads/main", "refs/heads/next" };
    var values: [heads.len][]const u8 = .{ "", "" };
    var lines = std.mem.tokenizeScalar(u8, got.stdout, '\n');
    while (lines.next()) |line| {
        const space = std.mem.findScalar(u8, line, ' ') orelse return error.UnexpectedValue;
        for (heads, &values) |name, *value| {
            if (std.mem.eql(u8, line[0..space], name)) value.* = line[space + 1 ..];
        }
    }
    for (heads, values, [_][]const []const u8{ main, next }) |name, value, allowed| {
        expectOneOf(value, allowed) catch |err| {
            std.debug.print("{s} is '{s}'\n", .{ name, value });
            return err;
        };
    }
}

/// What `many_refs` creates: enough that the files format closes their locks.
const many_tags = [_][]const u8{ "refs/tags/t1", "refs/tags/t2", "refs/tags/t3", "refs/tags/t4", "refs/tags/t5" };

/// The subject of what the run writes.
const moved = "moved";

/// What `a` holds that no commit does when an autostash is made.
const uncommitted = "new\n";
const autostash_file = "rebase-merge/autostash";

/// The uncommitted work is in the working tree still, or in the stash the
/// autostash's name leads git to; once the run has returned, in that stash.
fn expectWork(io: Io, git: *testgit.Repo, kind: Kind, returned: bool) !void {
    if (!returned) if (git.readFile(io, "a")) |here| {
        defer git.gpa.free(here);
        if (std.mem.eql(u8, here, uncommitted)) return;
    } else |err| if (err != error.FileNotFound) return err;
    const name = if (kind == .autostash_ref) try git.gpa.dupe(u8, "MERGE_AUTOSTASH") else git.readFile(io, ".git/" ++ autostash_file) catch |err| switch (err) {
        error.FileNotFound => {
            std.debug.print("the uncommitted work is gone, and no autostash names it\n", .{});
            return error.WorkLost;
        },
        else => |e| return e,
    };
    defer git.gpa.free(name);
    const spec = try git.gpa.print("{s}:a", .{std.mem.trimEnd(u8, name, "\n")});
    defer git.gpa.free(spec);
    var kept = try git.capture(io, &.{ "cat-file", "blob", spec });
    defer kept.deinit(git.gpa);
    if (kept.code == 0 and std.mem.eql(u8, kept.stdout, uncommitted)) return;
    std.debug.print("the uncommitted work is gone: git cat-file blob {s} ({d}):\n{s}{s}\n", .{ spec, kept.code, kept.stdout, kept.stderr });
    return error.WorkLost;
}

/// A ref, the object it was at, "" for none, and the subject of the one the
/// run may have put it at, `null` where it moves none.
const Wanted = struct { name: []const u8, old: []const u8 = "", subject: ?[]const u8 = null };

/// Every branch and tag is one of `wanted`, at its old object or its new one,
/// and once the run has `returned` at its new one where the run moves it, by one `git for-each-ref`, which reads each object a ref names.
fn expectRefs(io: Io, git: *testgit.Repo, returned: bool, wanted: []const Wanted) !void {
    var got = try git.capture(io, &.{ "for-each-ref", "--format=%(refname) %(objectname) %(subject)", "refs/heads", "refs/tags" });
    defer got.deinit(git.gpa);
    if (got.code != 0) {
        std.debug.print("git for-each-ref ({d}):\n{s}\n", .{ got.code, got.stderr });
        return error.UnexpectedValue;
    }
    var found: usize = 0;
    for (wanted) |want| {
        var lines = std.mem.tokenizeScalar(u8, got.stdout, '\n');
        const here = while (lines.next()) |line| {
            if (std.mem.startsWith(u8, line, want.name) and line[want.name.len] == ' ') break line[want.name.len + 1 ..];
        } else {
            if (want.old.len == 0 and !returned) continue;
            std.debug.print("{s} is gone\n", .{want.name});
            return error.UnexpectedValue;
        };
        found += 1;
        const space = std.mem.findScalar(u8, here, ' ') orelse return error.UnexpectedValue;
        if (std.mem.eql(u8, here[0..space], want.old)) {
            if (!returned or want.subject == null) continue;
        } else if (want.subject) |subject| if (std.mem.eql(u8, here[space + 1 ..], subject)) continue;
        std.debug.print("{s} is '{s}'\n", .{ want.name, here });
        return error.UnexpectedValue;
    }
    if (std.mem.countScalar(u8, got.stdout, '\n') != found) {
        std.debug.print("a ref nobody made:\n{s}", .{got.stdout});
        return error.UnexpectedValue;
    }
}

fn expectOneOf(value: []const u8, allowed: []const []const u8) !void {
    for (allowed) |a| if (std.mem.eql(u8, value, a)) return;
    return error.UnexpectedValue;
}

/// The simulated disk's root, opened to be listed: `Dir.cwd()` itself is not.
fn openRoot(io: Io) Io.Dir.OpenError!Io.Dir {
    return Io.Dir.cwd().openDir(io, ".", .{ .iterate = true });
}

/// Remove every `*.lock` file under `dir`.
fn removeLocks(io: Io, dir: Io.Dir) !void {
    var it = dir.iterate();
    while (try it.next(io)) |entry| switch (entry.kind) {
        .directory => {
            var sub = try dir.openDir(io, entry.name, .{ .iterate = true });
            defer sub.close(io);
            try removeLocks(io, sub);
        },
        else => if (std.mem.endsWith(u8, entry.name, ".lock")) try dir.deleteFile(io, entry.name),
    };
}

/// Empty `dir`.
fn clear(io: Io, dir: Io.Dir) !void {
    var it = dir.iterate();
    while (try it.next(io)) |entry| try dir.deleteTree(io, entry.name);
}

/// `kind` stopped at the crash points of `shard`: one test covers a short
/// operation whole, and a long one is several, each of a range of its points,
/// so that none is a job's last minutes by itself.
fn everyCrash(kind: Kind, format: testgit.RefFormat, tables: Tables, shard: shakedown.EveryCrashOptions.Shard) !void {
    // Every crash point is a simulation, and every state it can leave is
    // another, each allocating: tens of thousands of runs. They allocate
    // from an allocator that checks for leaks as `testing.allocator` does
    // but records no stack trace per allocation (on macOS a DWARF unwind,
    // which was most of a run's time) and does not scan freed memory for
    // late writes (the simulated disk frees every state it leaves behind,
    // and the scan was half of what was left).
    var safe: std.heap.SafeAllocator = .init(std.heap.page_allocator, .{ .stack_trace_frames = 0, .check_write_after_free = false });
    defer if (safe.deinit() != 0) std.debug.panic("the crash exploration leaked", .{});
    const gpa = safe.allocator();
    const io = testing.io;
    var case: Case = .{ .kind = kind, .tables = tables, .format = format, .gpa = gpa, .seeds = try seedsOf(io, format), .arena = .init(gpa) };
    defer case.deinit();
    const started = Io.Clock.awake.now(io);
    var report: shakedown.EveryFaultReport = .{};
    defer report.deinit();
    const result = shakedown.everyCrash(gpa, &case, .{
        .sim = .{
            // The files are this user's: a fetch checks who owns the
            // repository it reads.
            .fs = .{ .names = names, .timestamp_granularity = granularity, .uid = platform.effectiveUid() orelse 1000 },
            .stack_size = .fromRaw(512 << 10),
            .watchdog = null,
        },
        // Fewest writes kept first, so a ref kept without what it names is
        // among the first: what a merge leaves unsynced in the working tree
        // and `.git` multiplies the states after those.
        .max_states = switch (kind) {
            .merge, .rebase, .cherry_pick, .fetch, .commit, .autostash, .autostash_ref, .push_here, .many_refs => 64,
            else => 256,
        },
        .max_steps = 1_000_000,
        .shard = shard,
        .diagnostics = &report,
    });
    const done = result catch |err| {
        if (report.failure) |f| std.debug.print("every crash {t} ({t} refs): {t} at {any}\n{s}\n", .{ kind, format, f.err, f.injected, f.trace }) else if (case.met) |met| std.debug.print("every crash {t} ({t} refs): the run nothing stopped met {t}\n", .{ kind, format, met });
        // The state relic refused is the last one kept: what git says of it.
        const states = case.states.count();
        if (states != 0) case.checkStates(gpa, io, format, states - 1) catch |by_git| std.debug.print("git refuses it too: {t}\n", .{by_git});
        return err;
    };
    std.debug.print("crash {t} ({t} refs), {d} of {d}: {d} points, {d} recoveries, {d} distinct states, {d} bounded\n", .{ kind, format, shard.index + 1, shard.count, done.steps + 1, done.runs, case.states.count(), done.bounded });
    try case.checkStates(gpa, io, format, 0);
    std.debug.print("  {d} ms\n", .{@divTrunc(started.durationTo(Io.Clock.awake.now(io)).nanoseconds, std.time.ns_per_ms)});
}

/// The seeds git made in each ref format, made on first use and kept for
/// the test process: every case of a format starts from the same ones.
/// Made on the page allocator, past every exploration's leak check. Tests
/// run one at a time in the process.
var made_seeds: std.EnumArray(testgit.RefFormat, ?Seeds) = .initFill(null);

fn seedsOf(io: Io, format: testgit.RefFormat) !*const Seeds {
    const slot = made_seeds.getPtr(format);
    if (slot.* == null) slot.* = try Seeds.make(std.heap.page_allocator, io, format);
    return &slot.*.?;
}

fn inFormat(kind: Kind, format: testgit.RefFormat) !void {
    return inFormatWith(kind, format, .merged, .{});
}

/// The sweeps that between them reach each sync relic asks for: a loose
/// ref's, a reftable's and its directory's, a loose object's, a checkout's
/// files' and a batch's barrier and flush. A reftable's keep their tables,
/// so no merge makes up for a sync left out.
fn few(kind: Kind, format: testgit.RefFormat, tables: Tables) bool {
    return switch (kind) {
        .ref_update => format == .files or tables == .kept,
        .retried => true,
        .checkout => format == .files,
        .batch => format == .reftable,
        else => false,
    };
}

/// Part `part` of `count`, from 1.
fn inParts(kind: Kind, format: testgit.RefFormat, part: u32, count: u32) !void {
    return inFormatWith(kind, format, .merged, .{ .index = part - 1, .count = count });
}

fn inFormatWith(kind: Kind, format: testgit.RefFormat, tables: Tables, shard: shakedown.EveryCrashOptions.Shard) !void {
    // `build.zig` says which builds leave the sweeps out. Each names its ref
    // format, so `-Dref-formats` leaves none out.
    if (os == .windows or !build_options.crash_sweeps) return error.SkipZigTest;
    if (build_options.few_crash_sweeps and !few(kind, format, tables)) return error.SkipZigTest;
    try testgit.requireGit(testing.allocator, testing.io);
    return everyCrash(kind, format, tables, shard);
}

test "every crash: a ref update, files" {
    try inFormat(.ref_update, .files);
}

test "every crash: a ref update, reftable" {
    try inFormat(.ref_update, .reftable);
}

test "every crash: a ref update whose tables no merge follows, reftable" {
    try inFormatWith(.ref_update, .reftable, .kept, .{});
}

test "every crash: a transaction of many refs, files" {
    try inFormat(.many_refs, .files);
}

test "every crash: a received pack and the ref that publishes it, files" {
    try inFormat(.pack_receive, .files);
}

test "every crash: a received pack and the ref that publishes it, reftable" {
    try inFormat(.pack_receive, .reftable);
}

test "every crash: a commit and its branch, files" {
    try inFormat(.commit, .files);
}

test "every crash: a commit and its branch, reftable, 1 of 2" {
    try inParts(.commit, .reftable, 1, 2);
}

test "every crash: a commit and its branch, reftable, 2 of 2" {
    try inParts(.commit, .reftable, 2, 2);
}

test "every crash: a merge commit and its branch, files" {
    try inFormat(.merge, .files);
}

test "every crash: a merge commit and its branch, reftable, 1 of 3" {
    try inParts(.merge, .reftable, 1, 3);
}

test "every crash: a merge commit and its branch, reftable, 2 of 3" {
    try inParts(.merge, .reftable, 2, 3);
}

test "every crash: a merge commit and its branch, reftable, 3 of 3" {
    try inParts(.merge, .reftable, 3, 3);
}

test "every crash: a rebased branch, files, 1 of 3" {
    try inParts(.rebase, .files, 1, 3);
}

test "every crash: a rebased branch, files, 2 of 3" {
    try inParts(.rebase, .files, 2, 3);
}

test "every crash: a rebased branch, files, 3 of 3" {
    try inParts(.rebase, .files, 3, 3);
}

test "every crash: a rebased branch, reftable, 1 of 8" {
    try inParts(.rebase, .reftable, 1, 8);
}

test "every crash: a rebased branch, reftable, 2 of 8" {
    try inParts(.rebase, .reftable, 2, 8);
}

test "every crash: a rebased branch, reftable, 3 of 8" {
    try inParts(.rebase, .reftable, 3, 8);
}

test "every crash: a rebased branch, reftable, 4 of 8" {
    try inParts(.rebase, .reftable, 4, 8);
}

test "every crash: a rebased branch, reftable, 5 of 8" {
    try inParts(.rebase, .reftable, 5, 8);
}

test "every crash: a rebased branch, reftable, 6 of 8" {
    try inParts(.rebase, .reftable, 6, 8);
}

test "every crash: a rebased branch, reftable, 7 of 8" {
    try inParts(.rebase, .reftable, 7, 8);
}

test "every crash: a rebased branch, reftable, 8 of 8" {
    try inParts(.rebase, .reftable, 8, 8);
}

test "every crash: a cherry-pick and its branch, files" {
    try inFormat(.cherry_pick, .files);
}

test "every crash: a cherry-pick and its branch, reftable, 1 of 4" {
    try inParts(.cherry_pick, .reftable, 1, 4);
}

test "every crash: a cherry-pick and its branch, reftable, 2 of 4" {
    try inParts(.cherry_pick, .reftable, 2, 4);
}

test "every crash: a cherry-pick and its branch, reftable, 3 of 4" {
    try inParts(.cherry_pick, .reftable, 3, 4);
}

test "every crash: a cherry-pick and its branch, reftable, 4 of 4" {
    try inParts(.cherry_pick, .reftable, 4, 4);
}

test "every crash: an annotated tag and its ref, files" {
    try inFormat(.tag, .files);
}

test "every crash: an annotated tag and its ref, reftable" {
    try inFormat(.tag, .reftable);
}

test "every crash: a fetch stored loose and its ref, files" {
    try inFormat(.fetch, .files);
}

test "every crash: a fetch stored loose and its ref, reftable, 1 of 2" {
    try inParts(.fetch, .reftable, 1, 2);
}

test "every crash: a fetch stored loose and its ref, reftable, 2 of 2" {
    try inParts(.fetch, .reftable, 2, 2);
}

test "every crash: a patch applied to the index" {
    // The index is the same file whatever the refs are kept in.
    try inFormat(.apply_index, .files);
}

test "every crash: an autostash a file names" {
    // The name is the same file whatever the refs are kept in.
    try inFormat(.autostash, .files);
}

test "every crash: an autostash a ref names, files" {
    try inFormat(.autostash_ref, .files);
}

test "every crash: an autostash a ref names, reftable" {
    try inFormat(.autostash_ref, .reftable);
}

test "every crash: an object written at the second try, and its ref" {
    try inFormat(.retried, .files);
}

test "every crash: an object another handle had written, and its ref" {
    try inFormat(.found, .files);
}

test "every crash: a push to the repository itself" {
    try inFormat(.push_here, .files);
}

test "every crash: a commit's objects written in a batch, and its ref, files" {
    try inFormat(.batch, .files);
}

test "every crash: a commit's objects written in a batch, and its ref, reftable" {
    // The return promises the new value here: the tables are kept, so no merge of them makes up for a sync left out.
    try inFormatWith(.batch, .reftable, .kept, .{});
}

test "every crash: an index write, racily clean files included" {
    // The index is the same file whatever the refs are kept in.
    try inFormat(.index_write, .files);
}

test "every crash: a checkout of another branch, files" {
    try inFormat(.checkout, .files);
}

test "every crash: a checkout of another branch, reftable" {
    try inFormat(.checkout, .reftable);
}

test "every crash: pack-refs, files" {
    try inFormat(.pack_refs, .files);
}

test "every crash: pack-refs, reftable" {
    try inFormat(.pack_refs, .reftable);
}

test "every crash: reflog expire, files" {
    try inFormat(.reflog_expire, .files);
}

test "every crash: reflog expire, reftable" {
    try inFormat(.reflog_expire, .reftable);
}

test "every crash: prune, files" {
    try inFormat(.prune, .files);
}

test "every crash: prune, reftable" {
    try inFormat(.prune, .reftable);
}

test "every crash: repack -a -d, files" {
    try inFormat(.repack, .files);
}

test "every crash: repack -a -d, reftable" {
    try inFormat(.repack, .reftable);
}

test "every crash: repack --cruft -d, files, 1 of 2" {
    try inParts(.repack_cruft, .files, 1, 2);
}

test "every crash: repack --cruft -d, files, 2 of 2" {
    try inParts(.repack_cruft, .files, 2, 2);
}

test "every crash: repack --cruft -d, reftable, 1 of 2" {
    try inParts(.repack_cruft, .reftable, 1, 2);
}

test "every crash: repack --cruft -d, reftable, 2 of 2" {
    try inParts(.repack_cruft, .reftable, 2, 2);
}

test "every crash: repack --geometric=2 -d --write-midx, files" {
    try inFormat(.repack_geometric, .files);
}

test "every crash: repack --geometric=2 -d --write-midx, reftable" {
    try inFormat(.repack_geometric, .reftable);
}

test "every crash: the commit graph gc writes, files" {
    try inFormat(.commit_graph, .files);
}

test "every crash: the commit graph gc writes, reftable" {
    try inFormat(.commit_graph, .reftable);
}

test "every crash: maintenance's loose-objects task, files" {
    try inFormat(.loose_objects, .files);
}

test "every crash: maintenance's loose-objects task, reftable" {
    try inFormat(.loose_objects, .reftable);
}

test "every crash: maintenance's incremental-repack task, files" {
    try inFormat(.incremental_repack, .files);
}

test "every crash: maintenance's incremental-repack task, reftable" {
    try inFormat(.incremental_repack, .reftable);
}

/// A log, the entry a crash stops at every call and in every state the disk
/// keeps of it, and the next one, added after the crash.
const LogCase = struct {
    /// What relic allocates in a run a crash abandons.
    arena: std.heap.ArenaAllocator,
    h: ?*seam.Seam = null,
    returned: bool = false,
    /// States whose last line has no newline: without one, nothing was tried.
    cut: usize = 0,

    const ref = "refs/heads/main";
    const words = [_][]const u8{ "before the crash", "cut short", "after the crash" };

    fn add(gpa: std.mem.Allocator, io: Io, nth: usize, sync: fs_mod.Sync) !void {
        try reflog.append(gpa, io, Io.Dir.cwd(), .{ .ref = ref, .old = .zero(.sha1), .new = hash.Hasher.object(.sha1, "blob", words[nth]), .who = who, .message = words[nth], .sync = sync });
    }

    pub fn setUp(c: *LogCase, sim: *shakedown.Sim) !void {
        c.returned = false;
        const line = try c.arena.allocator().print("{f} {f} Fixture <fixture@example.com> 1700000000 +0000\t{s}\n", .{ Oid.zero(.sha1), hash.Hasher.object(.sha1, "blob", words[0]), words[0] });
        for ([_][]const u8{ "logs", "logs/refs", "logs/refs/heads" }) |d| try sim.fs().mkdir(d);
        try sim.fs().write("logs/" ++ ref, line);
        c.h = try seam.Seam.create(testing.allocator, sim.io(), .{ .trace = .off });
    }

    pub fn tearDown(c: *LogCase) void {
        if (c.h) |h| h.destroy();
        c.h = null;
        _ = c.arena.reset(.free_all);
    }

    pub fn run(c: *LogCase, _: Io) !void {
        try add(c.arena.allocator(), c.h.?.io(), 1, .per_file);
        c.returned = true;
    }

    pub fn promised(c: *const LogCase) u64 {
        return @intFromBool(c.returned);
    }

    pub fn recover(c: *LogCase, io: Io, gpa: std.mem.Allocator) !void {
        const text = try Io.Dir.cwd().readFileAlloc(io, "logs/" ++ ref, gpa, .limited(4096));
        defer gpa.free(text);
        c.cut += @intFromBool(!std.mem.endsWith(u8, text, "\n"));
        try add(gpa, io, 2, .none);
    }

    pub fn check(c: *LogCase, io: Io, gpa: std.mem.Allocator) !void {
        var log = try reflog.read(gpa, io, Io.Dir.cwd(), ref, .sha1);
        defer log.deinit();
        for (words, [_]bool{ true, c.returned, true }) |message, owed| {
            const kept = for (log.entries) |entry| {
                if (std.mem.eql(u8, entry.message, message)) break true;
            } else false;
            if (kept or !owed) continue;
            std.debug.print("the entry '{s}' is lost\n", .{message});
            return error.EntryLost;
        }
    }
};

test "a reflog entry a crash cuts short takes neither the one before it nor the next one with it" {
    if (os == .windows) return error.SkipZigTest;
    var case: LogCase = .{ .arena = .init(testing.allocator) };
    defer case.arena.deinit();
    var report: shakedown.EveryFaultReport = .{};
    defer report.deinit();
    // A line is three sectors, so a state keeps any part of it.
    _ = shakedown.everyCrash(testing.allocator, &case, .{
        .sim = .{ .fs = .{ .names = names, .sector = 64 }, .stack_size = .fromRaw(512 << 10), .watchdog = null },
        .max_states = 256,
        .diagnostics = &report,
    }) catch |err| {
        if (report.failure) |f| std.debug.print("{t} at {any}\n{s}\n", .{ f.err, f.injected, f.trace });
        return err;
    };
    try testing.expect(case.cut != 0);
}
