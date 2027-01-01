//! The ref store against git: the root refs and the special refs, refs
//! with bad names, and another worktree's refs, in both ref formats.

const std = @import("std");
const expect = @import("shakedown").expect;
const shakedown = @import("shakedown");
const airlock_testing = @import("airlock.testing");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const refs = @import("refs.zig");
const names = @import("../names.zig").ref;
const hash = @import("../hash/hash.zig");
const fs = @import("../fs/fs.zig");
const repo_mod = @import("../repo/repo.zig");
const head_mod = @import("../repo/head.zig");
const rev_parse = @import("../repo/rev_parse.zig");
const branch_mod = @import("../commit/branch.zig");
const commit_mod = @import("../commit/commit.zig");
const prune_mod = @import("../maintenance/prune.zig");
const testgit = @import("../testing/git.zig");
const io_mod = @import("../testing/io.zig");

const Oid = hash.Oid;
const Repository = repo_mod.Repository;

const object = @import("../object/object.zig");

// The input seam's own tests: reached by no public name.
test {
    _ = @import("input.zig");
    _ = @import("undo.zig");
    _ = @import("durability.zig");
}

const who: object.Signature = .{ .name = "Fixture", .email = "fixture@example.com", .when_secs = 1_700_000_000, .offset_minutes = 0 };

/// A repository of two commits on `main`, and a branch `side` at the
/// first, its refs kept in `format`.
fn twoCommits(gpa: Allocator, io: Io, format: testgit.RefFormat) !testgit.Repo {
    var r = try testgit.Repo.init(gpa, io, format.initArgs());
    errdefer r.deinit();
    try r.writeFile(io, "f", "one\n");
    try r.exec(io, &.{ "add", "f" });
    try r.exec(io, &.{ "commit", "-q", "-m", "one" });
    try r.exec(io, &.{ "branch", "side" });
    try r.writeFile(io, "f", "two\n");
    try r.exec(io, &.{ "commit", "-q", "-am", "two" });
    return r;
}

fn oidOf(gpa: Allocator, io: Io, r: *testgit.Repo, rev: []const u8) !Oid {
    const text = try r.line(io, &.{ "rev-parse", "--verify", "-q", rev });
    defer gpa.free(text);
    return Oid.parse(.sha1, text);
}

/// Whether git finds `name`.
fn gitHas(io: Io, r: *testgit.Repo, name: []const u8) !bool {
    r.report_failures = false;
    defer r.report_failures = true;
    r.exec(io, &.{ "rev-parse", "--verify", "-q", name }) catch |err| switch (err) {
        error.GitFailed => return false,
        else => |e| return e,
    };
    return true;
}

test "a root ref is written, read and removed as itself, never through what it names, as git's are" {
    try testgit.eachRefFormat(struct {
        fn inFormat(format: testgit.RefFormat) !void {
            const gpa = std.testing.allocator;
            const io = std.testing.io;
            var r = try twoCommits(gpa, io, format);
            defer r.deinit();
            const tip = try oidOf(gpa, io, &r, "main");
            const side = try oidOf(gpa, io, &r, "side");
            var repo = try Repository.open(gpa, io, r.dir, .{});
            defer repo.deinit(io);
            const roots = repo.refStore().root();
            const orig = names.Root.orig_head.name();

            try std.testing.expect(!(try roots.exists(gpa, io, .orig_head)));
            try expect.equal(null, try roots.read(gpa, io, .orig_head));
            try roots.write(gpa, io, .orig_head, .{ .oid = tip, .hooks = null });
            try std.testing.expect((try roots.exists(gpa, io, .orig_head)));
            try std.testing.expect((try roots.read(gpa, io, .orig_head)).?.eql(tip));
            try std.testing.expect((try oidOf(gpa, io, &r, orig)).eql(tip));

            // One that names a branch is replaced, and the branch stays
            // where it was: git's `REF_NO_DEREF`.
            try r.exec(io, &.{ "symbolic-ref", orig, "refs/heads/side" });
            try roots.write(gpa, io, .orig_head, .{ .oid = tip, .hooks = null });
            try std.testing.expect((try oidOf(gpa, io, &r, "side")).eql(side));
            try std.testing.expect((try oidOf(gpa, io, &r, orig)).eql(tip));
            r.report_failures = false;
            try expect.failure(error.GitFailed, r.exec(io, &.{ "symbolic-ref", "-q", orig }));
            r.report_failures = true;
            try r.exec(io, &.{ "symbolic-ref", orig, "refs/heads/side" });
            try roots.delete(gpa, io, .orig_head, null);
            try std.testing.expect((try oidOf(gpa, io, &r, "side")).eql(side));
            try std.testing.expect(!try gitHas(io, &r, orig));

            try roots.delete(gpa, io, .orig_head, null);
            try std.testing.expect(!(try roots.exists(gpa, io, .orig_head)));

            // `HEAD` and the root refs, as git's `--include-root-refs`
            // lists them.
            try roots.write(gpa, io, .auto_merge, .{ .oid = side, .hooks = null });
            try roots.write(gpa, io, .cherry_pick_head, .{ .oid = tip, .hooks = null });
            var listing = try roots.list(gpa, io);
            defer listing.deinit();
            var seen: std.ArrayList(u8) = .empty;
            defer seen.deinit(gpa);
            for (listing.entries) |entry| try seen.print(gpa, "{s}\n", .{entry.name});
            try std.testing.expectEqualStrings("AUTO_MERGE\nCHERRY_PICK_HEAD\nHEAD\n", seen.items);
            const theirs = try r.run(io, &.{ "for-each-ref", "--include-root-refs", "--format=%(refname)", "--exclude=refs/" });
            defer gpa.free(theirs);
            var kept: std.ArrayList(u8) = .empty;
            defer kept.deinit(gpa);
            var lines = std.mem.tokenizeScalar(u8, theirs, '\n');
            while (lines.next()) |line| if (std.mem.findScalar(u8, line, '/') == null) try kept.print(gpa, "{s}\n", .{line});
            try std.testing.expectEqualStrings(kept.items, seen.items);
        }
    }.inFormat);
}

test "the special refs are files the store reads and replaces whole, and no transaction writes" {
    try testgit.eachRefFormat(struct {
        fn inFormat(format: testgit.RefFormat) !void {
            const gpa = std.testing.allocator;
            const io = std.testing.io;
            var r = try twoCommits(gpa, io, format);
            defer r.deinit();
            const tip = try oidOf(gpa, io, &r, "main");
            const side = try oidOf(gpa, io, &r, "side");
            var repo = try Repository.open(gpa, io, r.dir, .{});
            defer repo.deinit(io);
            const specials = repo.refStore().special();

            var hex: [2][hash.max_hex_len]u8 = undefined;
            const bytes = try std.mem.concat(gpa, u8, &.{ side.hex(&hex[0]), "\n", tip.hex(&hex[1]), "\n" });
            defer gpa.free(bytes);
            try std.testing.expect(!(try specials.exists(io, .merge_head)));
            try specials.write(gpa, io, .merge_head, bytes);
            try std.testing.expect((try specials.exists(io, .merge_head)));
            const back = (try specials.readAll(gpa, io, .merge_head)).?;
            defer gpa.free(back);
            try std.testing.expectEqualStrings(bytes, back);
            try std.testing.expect((try specials.read(gpa, io, .merge_head)).?.eql(side));
            // A file in the git directory in either format, which git reads
            // as its first object name.
            const file = try r.readFile(io, ".git/MERGE_HEAD");
            defer gpa.free(file);
            try std.testing.expectEqualStrings(bytes, file);
            try std.testing.expect((try oidOf(gpa, io, &r, names.Special.merge_head.name())).eql(side));

            {
                var tx = repo.beginRefs(null);
                defer tx.deinit(io);
                inline for (comptime std.enums.values(names.Special)) |special| {
                    try expect.failure(error.InvalidRefName, tx.update(special.name(), .{ .direct = tip }, .any));
                    try expect.failure(error.InvalidRefName, tx.delete(special.name(), .any));
                }
            }
            // Appended to under its lock, as `git fetch --append` adds lines.
            try specials.write(gpa, io, .fetch_head, "first\n");
            try specials.append(gpa, io, .fetch_head, "second\n");
            const appended = (try specials.readAll(gpa, io, .fetch_head)).?;
            defer gpa.free(appended);
            try std.testing.expectEqualStrings("first\nsecond\n", appended);
            try specials.delete(io, .fetch_head);
            try specials.append(gpa, io, .fetch_head, "only\n");
            const fresh = (try specials.readAll(gpa, io, .fetch_head)).?;
            defer gpa.free(fresh);
            try std.testing.expectEqualStrings("only\n", fresh);

            try specials.delete(io, .merge_head);
            try specials.delete(io, .merge_head);
            try std.testing.expect(!(try specials.exists(io, .merge_head)));
            try expect.equal(null, try specials.read(gpa, io, .merge_head));
        }
    }.inFormat);
}

test "a ref with a bad name is deleted by that name, as git deletes it, and an unsafe name deletes nothing" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var r = try twoCommits(gpa, io, .files);
    defer r.deinit();
    const tip = try oidOf(gpa, io, &r, "main");
    var hex: [hash.max_hex_len]u8 = undefined;
    const line = try std.mem.concat(gpa, u8, &.{ tip.hex(&hex), "\n" });
    defer gpa.free(line);
    // Names no ref may be given, which a stray file under `refs/` has.
    try r.writeFile(io, ".git/refs/heads/a..b", line);
    try r.writeFile(io, ".git/refs/heads/x.lock/y", line);
    var repo = try Repository.open(gpa, io, r.dir, .{});
    defer repo.deinit(io);
    const store = repo.refStore();
    try expect.failure(error.InvalidRefName, store.read(gpa, io, "refs/heads/a..b"));

    // A name that leaves `refs/` refuses the whole deletion.
    try expect.failure(error.InvalidRefName, store.deleteRefs(gpa, io, &.{ "refs/heads/a..b", "refs/../config" }, .{ .hooks = null }));
    try r.dir.access(io, ".git/refs/heads/a..b", .{});
    try r.dir.access(io, ".git/config", .{});

    try store.deleteRefs(gpa, io, &.{ "refs/heads/a..b", "refs/heads/x.lock/y", "refs/heads/never" }, .{ .hooks = null });
    try expect.failure(error.FileNotFound, r.dir.access(io, ".git/refs/heads/a..b", .{}));
    try expect.failure(error.FileNotFound, r.dir.access(io, ".git/refs/heads/x.lock/y", .{}));
    // git finds nothing wrong left behind.
    var captured = try r.capture(io, &.{"for-each-ref"});
    defer captured.deinit(gpa);
    try captured.expectEnd(&.{0});
    try std.testing.expectEqualStrings("", captured.stderr);
}

test "a transaction deletes a ref with a bad name through Transaction.delete, as git's update-ref -d does" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var r = try twoCommits(gpa, io, .files);
    defer r.deinit();
    const tip = try oidOf(gpa, io, &r, "main");
    var hex: [hash.max_hex_len]u8 = undefined;
    const line = try std.mem.concat(gpa, u8, &.{ tip.hex(&hex), "\n" });
    defer gpa.free(line);
    const bad = [_][]const u8{ "refs/heads/a..b", "refs/heads/p..q" };
    for (bad) |name| {
        const path = try std.mem.concat(gpa, u8, &.{ ".git/", name });
        defer gpa.free(path);
        try r.writeFile(io, path, line);
    }
    try r.exec(io, &.{ "update-ref", "-d", bad[0] });
    var repo = try Repository.open(gpa, io, r.dir, .{});
    defer repo.deinit(io);
    var tx = repo.refStore().begin(gpa, null);
    defer tx.deinit(io);
    try tx.delete(bad[1], .{ .matches = tip });
    try tx.commit(io, null);
    for ([_][]const u8{ ".git/refs/heads/a..b", ".git/refs/heads/p..q" }) |path| {
        try expect.failure(error.FileNotFound, r.dir.access(io, path, .{}));
    }
}

test "another worktree's HEAD and logs are read as git reads them, and a transaction does not write them" {
    try testgit.eachRefFormat(struct {
        fn inFormat(format: testgit.RefFormat) !void {
            const gpa = std.testing.allocator;
            const io = std.testing.io;
            var r = try twoCommits(gpa, io, format);
            defer r.deinit();
            try r.exec(io, &.{ "worktree", "add", "-q", "-b", "wt", "linked", "side" });
            var linked = try r.dir.openDir(io, "linked", .{ .iterate = true });
            defer linked.close(io);
            var in_linked: testgit.Repo = .{ .gpa = gpa, .tmp = undefined, .dir = linked };
            try in_linked.writeFile(io, "g", "g\n");
            try in_linked.exec(io, &.{ "add", "g" });
            try in_linked.exec(io, &.{ "commit", "-q", "-m", "in the linked worktree" });
            try in_linked.exec(io, &.{ "bisect", "start", "HEAD", "HEAD~1" });

            var main_repo = try Repository.open(gpa, io, r.dir, .{});
            defer main_repo.deinit(io);
            var linked_repo = try Repository.open(gpa, io, linked, .{});
            defer linked_repo.deinit(io);

            const cases = [_]struct { repo: *Repository, git: *testgit.Repo, name: []const u8 }{
                .{ .repo = &main_repo, .git = &r, .name = "worktrees/linked/HEAD" },
                .{ .repo = &main_repo, .git = &r, .name = "worktrees/linked/refs/bisect/bad" },
                .{ .repo = &main_repo, .git = &r, .name = "main-worktree/HEAD" },
                .{ .repo = &linked_repo, .git = &in_linked, .name = "main-worktree/HEAD" },
                .{ .repo = &linked_repo, .git = &in_linked, .name = "worktrees/linked/HEAD" },
                .{ .repo = &linked_repo, .git = &in_linked, .name = "HEAD" },
            };
            for (cases) |case| {
                const theirs = try oidOf(gpa, io, case.git, case.name);
                const ours = try rev_parse.resolve(gpa, io, case.repo.revisionSource(), case.name, .{});
                std.testing.expect(ours.eql(theirs)) catch |err| {
                    std.debug.print("{s} differs\n", .{case.name});
                    return err;
                };
                if (std.mem.endsWith(u8, case.name, "HEAD")) {
                    const count_text = try case.git.run(io, &.{ "rev-list", "--count", "--walk-reflogs", case.name });
                    defer gpa.free(count_text);
                    var log = try case.repo.readLog(io, case.name);
                    defer log.deinit();
                    try expect.equal(try std.fmt.parseInt(usize, std.mem.trimEnd(u8, count_text, "\n"), 10), log.entries.len);
                    try std.testing.expect(try case.repo.refStore().logExists(gpa, io, case.name));
                }
            }
            const target = (try main_repo.refStore().read(gpa, io, "worktrees/linked/HEAD")).?;
            defer gpa.free(target.symbolic);
            try std.testing.expectEqualStrings("refs/heads/wt", target.symbolic);
            try expect.equal(null, try main_repo.refStore().read(gpa, io, "worktrees/gone/HEAD"));
            try std.testing.expect(!try main_repo.refStore().logExists(gpa, io, "worktrees/gone/HEAD"));

            var tx = main_repo.beginRefs(null);
            defer tx.deinit(io);
            const tip = try oidOf(gpa, io, &r, "main");
            try expect.failure(error.OtherWorktreeRef, tx.update("main-worktree/HEAD", .{ .direct = tip }, .any));
            try expect.failure(error.OtherWorktreeRef, tx.update("worktrees/linked/refs/bisect/bad", .{ .direct = tip }, .any));
            // A deletion names a ref inside `refs/` or a root ref, as git's
            // `refname_is_safe` asks.
            try expect.failure(error.InvalidRefName, tx.delete("worktrees/linked/refs/bisect/bad", .any));
            // A prefix in front of a name no worktree keeps for itself is
            // part of a shared ref's name.
            try tx.update("worktrees/linked/refs/heads/x", .{ .direct = tip }, .any);
        }
    }.inFormat);
}

/// Keeps every entry of a log `expireLog` walks.
pub const KeepAll = struct {
    pub fn keep(_: *const KeepAll, _: refs.LogEntry, _: usize) Io.Cancelable!bool {
        return true;
    }
};

/// How many entries git reads in `name`'s log.
fn gitLogCount(gpa: Allocator, io: Io, r: *testgit.Repo, name: []const u8) !usize {
    const text = try r.run(io, &.{ "rev-list", "--count", "--walk-reflogs", name });
    defer gpa.free(text);
    return std.fmt.parseInt(usize, std.mem.trimEnd(u8, text, "\n"), 10);
}

test "another worktree's log is not written from here, as its refs are not" {
    try testgit.eachRefFormat(struct {
        fn inFormat(format: testgit.RefFormat) !void {
            const gpa = std.testing.allocator;
            const io = std.testing.io;
            var r = try twoCommits(gpa, io, format);
            defer r.deinit();
            try r.exec(io, &.{ "worktree", "add", "-q", "-b", "wt", "linked", "side" });
            var repo = try Repository.open(gpa, io, r.dir, .{});
            defer repo.deinit(io);
            const store = repo.refStore();
            const tip = try oidOf(gpa, io, &r, "main");
            const keep_all: KeepAll = .{};
            for ([_][]const u8{ "main-worktree/HEAD", "worktrees/linked/HEAD" }) |name| {
                const before = try gitLogCount(gpa, io, &r, name);
                try expect.failure(error.OtherWorktreeRef, store.appendLog(gpa, io, .{ .name = name, .old = tip, .new = tip }, .{ .who = who, .message = "from elsewhere" }));
                try expect.failure(error.OtherWorktreeRef, store.createLog(gpa, io, name));
                try expect.failure(error.OtherWorktreeRef, store.expireLog(gpa, io, &keep_all, .{ .name = name, .rewrite = true }));
                try expect.failure(error.OtherWorktreeRef, store.deleteLog(gpa, io, name));
                try expect.equal(before, try gitLogCount(gpa, io, &r, name));
            }
            // Nothing was written under the prefix as a shared ref's log.
            try expect.failure(error.FileNotFound, r.dir.access(io, ".git/logs/main-worktree", .{}));
            try expect.failure(error.FileNotFound, r.dir.access(io, ".git/logs/worktrees", .{}));
        }
    }.inFormat);
}

test "a symbolic ref that comes back to itself is refused, in either ref format" {
    try testgit.eachRefFormat(struct {
        fn inFormat(format: testgit.RefFormat) !void {
            const gpa = std.testing.allocator;
            const io = std.testing.io;
            var r = try twoCommits(gpa, io, format);
            defer r.deinit();
            try r.exec(io, &.{ "symbolic-ref", "refs/heads/a", "refs/heads/b" });
            try r.exec(io, &.{ "symbolic-ref", "refs/heads/b", "refs/heads/a" });
            var repo = try Repository.open(gpa, io, r.dir, .{});
            defer repo.deinit(io);
            try expect.failure(error.SymbolicRefLoop, repo.refStore().resolve(gpa, io, "refs/heads/a"));
            try expect.failure(error.SymbolicRefLoop, repo.refStore().readOid(gpa, io, "refs/heads/b"));
        }
    }.inFormat);
}

test "HEAD goes from a broken branch to another or to a commit, and the branch can go then, in either ref format" {
    try testgit.eachRefFormat(struct {
        fn inFormat(format: testgit.RefFormat) !void {
            const gpa = std.testing.allocator;
            const io = std.testing.io;
            for ([_]enum { empty, text, circle }{ .empty, .text, .circle }) |kind| {
                // Only a ref in a file of its own can hold no ref.
                if (kind != .circle and format != .files) continue;
                var r = try twoCommits(gpa, io, format);
                defer r.deinit();
                const side = try oidOf(gpa, io, &r, "side");
                switch (kind) {
                    .empty => try r.writeFile(io, ".git/refs/heads/main", ""),
                    .text => try r.writeFile(io, ".git/refs/heads/main", "no ref\n"),
                    .circle => {
                        try r.exec(io, &.{ "symbolic-ref", "refs/heads/round", "refs/heads/main" });
                        try r.exec(io, &.{ "symbolic-ref", "refs/heads/main", "refs/heads/round" });
                    },
                }
                var repo = try Repository.open(gpa, io, r.dir, .{});
                defer repo.deinit(io);
                // What would commit to the branch is refused, and what
                // leaves it is not.
                if (kind == .circle) try expect.failure(error.SymbolicRefLoop, head_mod.read(gpa, io, &repo)) else try expect.failure(error.MalformedRef, head_mod.read(gpa, io, &repo));
                var h = try head_mod.readToLeave(gpa, io, &repo);
                defer h.deinit(gpa);
                try std.testing.expect(h.branch == null and h.oid == null);
                var kept = try branch_mod.delete(gpa, io, &repo, .{ .names = &.{"side"} }, .{ .hooks = null });
                defer kept.deinit();
                try expect.equal(@as(usize, 1), kept.refused.len);
                try expect.equal(.not_merged, kept.refused[0].why);

                try head_mod.attach(io, &repo, "refs/heads/side", h.oid, .{ .who = who, .message = "to a branch", .hooks = null });
                const named = try r.line(io, &.{ "symbolic-ref", "HEAD" });
                defer gpa.free(named);
                try std.testing.expectEqualStrings("refs/heads/side", named);
                try r.exec(io, &.{ "symbolic-ref", "HEAD", "refs/heads/main" });
                try head_mod.detach(io, &repo, h.oid, side, .{ .who = who, .message = "to a commit", .hooks = null });
                try std.testing.expect((try oidOf(gpa, io, &r, "HEAD")).eql(side));

                if (kind != .circle) continue;
                var gone = try branch_mod.delete(gpa, io, &repo, .{ .names = &.{ "main", "round" } }, .{ .force = true, .hooks = null });
                defer gone.deinit();
                try expect.equal(@as(usize, 2), gone.deleted.len);
                try std.testing.expect(try repo.refStore().read(gpa, io, "refs/heads/main") == null);
            }
        }
    }.inFormat);
}

test "naming an unborn branch adds no line to HEAD's log, as git's symbolic-ref adds none" {
    try testgit.eachRefFormat(struct {
        fn inFormat(format: testgit.RefFormat) !void {
            const gpa = std.testing.allocator;
            const io = std.testing.io;
            var r = try twoCommits(gpa, io, format);
            defer r.deinit();
            var repo = try Repository.open(gpa, io, r.dir, .{});
            defer repo.deinit(io);
            var before = try repo.refStore().readLog(gpa, io, "HEAD");
            defer before.deinit();
            try r.exec(io, &.{ "symbolic-ref", "-m", "git's", "HEAD", "refs/heads/unborn" });
            {
                var tx = repo.beginRefs(null);
                defer tx.deinit(io);
                try tx.update("HEAD", .{ .symbolic = "refs/heads/elsewhere" }, .any);
                try tx.commit(io, .{ .who = who, .message = "the transaction's" });
            }
            try head_mod.attach(io, &repo, "refs/heads/unborn", null, .{ .who = who, .message = "the attach's", .hooks = null });
            var after = try repo.refStore().readLog(gpa, io, "HEAD");
            defer after.deinit();
            try expect.equal(before.entries.len, after.entries.len);
            // A branch that is there gets its line from each.
            const side = try oidOf(gpa, io, &r, "side");
            try head_mod.attach(io, &repo, "refs/heads/side", null, .{ .who = who, .message = "to side", .hooks = null });
            var moved = try repo.refStore().readLog(gpa, io, "HEAD");
            defer moved.deinit();
            try expect.equal(before.entries.len + 1, moved.entries.len);
            try std.testing.expect(moved.entries[moved.entries.len - 1].new.eql(side));
        }
    }.inFormat);
}

test "a commit is refused while a pick is stopped, in either ref format" {
    try testgit.eachRefFormat(struct {
        fn inFormat(format: testgit.RefFormat) !void {
            const gpa = std.testing.allocator;
            const io = std.testing.io;
            var r = try twoCommits(gpa, io, format);
            defer r.deinit();
            try r.exec(io, &.{ "checkout", "-q", "side" });
            try r.writeFile(io, "f", "three\n");
            try r.exec(io, &.{ "commit", "-q", "-am", "three" });
            r.report_failures = false;
            try expect.failure(error.GitFailed, r.exec(io, &.{ "cherry-pick", "main" }));
            r.report_failures = true;
            try r.writeFile(io, "f", "resolved\n");
            try r.exec(io, &.{ "add", "f" });
            try std.testing.expect(try gitHas(io, &r, names.Root.cherry_pick_head.name()));

            var repo = try Repository.open(gpa, io, r.dir, .{});
            defer repo.deinit(io);
            try expect.failure(error.OperationInProgress, commit_mod.commit(io, &repo, .{ .author = who, .committer = who, .message = "mine" }, .{ .grants = .none }));
        }
    }.inFormat);
}

test "a listing keeps what is no ref apart, as git's marks it broken, and shadows a packed ref with it" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var r = try twoCommits(gpa, io, .files);
    defer r.deinit();
    const tip = try oidOf(gpa, io, &r, "main");
    const side = try oidOf(gpa, io, &r, "side");
    var hex: [2][hash.max_hex_len]u8 = undefined;
    const tip_hex = tip.hex(&hex[0]);
    const side_hex = side.hex(&hex[1]);
    const packed_text = try std.mem.concat(gpa, u8, &.{
        refs.packed_header,
        side_hex,
        " refs/heads/garbage\n",
        side_hex,
        " refs/heads/packed\n",
        side_hex,
        " refs/heads/p..q\n",
    });
    defer gpa.free(packed_text);
    try r.writeFile(io, ".git/packed-refs", packed_text);
    const line = try std.mem.concat(gpa, u8, &.{ tip_hex, "\n" });
    defer gpa.free(line);
    try r.writeFile(io, ".git/refs/heads/a..b", line);
    try r.writeFile(io, ".git/refs/heads/garbage", "not a ref\n");
    try r.writeFile(io, ".git/refs/heads/zero", "0000000000000000000000000000000000000000\n");
    // Passed over without a word, as a lock is.
    try r.writeFile(io, ".git/refs/heads/.DS_Store", "not a ref\n");
    try r.writeFile(io, ".git/refs/.kept/below", "not a ref\n");

    var repo = try Repository.open(gpa, io, r.dir, .{});
    defer repo.deinit(io);
    var listing = try repo.refStore().list(gpa, io, "refs/");
    defer listing.deinit();

    var ours: std.ArrayList(u8) = .empty;
    defer ours.deinit(gpa);
    for (listing.entries) |entry| try ours.print(gpa, "{s}\n", .{entry.name});
    var captured = try r.capture(io, &.{ "for-each-ref", "--format=%(refname)" });
    defer captured.deinit(gpa);
    try captured.expectEnd(&.{0});
    try std.testing.expectEqualStrings(captured.stdout, ours.items);

    const expected = [_]struct { name: []const u8, why: refs.Broken.Why }{
        .{ .name = "refs/heads/a..b", .why = .bad_name },
        .{ .name = "refs/heads/garbage", .why = .bad_content },
        .{ .name = "refs/heads/p..q", .why = .bad_name },
        .{ .name = "refs/heads/zero", .why = .bad_content },
    };
    try expect.equal(expected.len, listing.broken.len);
    for (expected, listing.broken) |want, got| {
        try std.testing.expectEqualStrings(want.name, got.name);
        try expect.equal(want.why, got.why);
        // git warns of each by name.
        try std.testing.expect(std.mem.find(u8, captured.stderr, want.name) != null);
    }
    // One whose file holds no ref is refused, as git refuses it ("reference
    // broken"); each of the others is deleted by its name, a packed one
    // with its line.
    try expect.failure(error.MalformedRef, repo.refStore().deleteRefs(gpa, io, &.{"refs/heads/garbage"}, .{ .hooks = null }));
    try repo.refStore().deleteRefs(gpa, io, &.{ "refs/heads/a..b", "refs/heads/p..q", "refs/heads/zero" }, .{ .hooks = null });
    var after = try r.capture(io, &.{ "for-each-ref", "--format=%(refname)" });
    defer after.deinit(gpa);
    try after.expectEnd(&.{0});
    try std.testing.expectEqualStrings("refs/heads/main\nrefs/heads/packed\nrefs/heads/side\n", after.stdout);
    for ([_][]const u8{ "a..b", "p..q", "zero" }) |gone| try std.testing.expect(std.mem.find(u8, after.stderr, gone) == null);
    try std.testing.expect(std.mem.find(u8, after.stderr, "refs/heads/garbage") != null);
}

test "an edit to a symbolic value releases its target when the transaction cannot take it" {
    const Check = struct {
        fn run(gpa: Allocator) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var held_store = fs.OwnedDir.init(try tmp.dir.openDir(std.testing.io, ".", .{ .iterate = true }));
            defer held_store.deinit(std.testing.io);
            var store: refs.Store = try .init(gpa, .sha1, held_store.borrow().*, held_store.borrow().*, .{});
            defer store.deinit();
            var tx = store.begin(gpa, null);
            defer tx.deinit(std.testing.io);
            try tx.update("HEAD", .{ .symbolic = "refs/heads/main" }, .any);
        }
    };
    {
        var no_resize = shakedown.alloc.NoResize.init(std.testing.allocator);
        try std.testing.checkAllAllocationFailures(no_resize.allocator(), Check.run, .{});
    }
}

test "a transaction that allows failure refuses an edit alone, in git's words, and writes the rest" {
    try testgit.eachRefFormat(struct {
        fn inFormat(format: testgit.RefFormat) !void {
            const gpa = std.testing.allocator;
            const io = std.testing.io;
            var r = try twoCommits(gpa, io, format);
            defer r.deinit();
            const tip = try oidOf(gpa, io, &r, "main");
            const side = try oidOf(gpa, io, &r, "side");
            var repo = try Repository.open(gpa, io, r.dir, .{});
            defer repo.deinit(io);

            var tx = repo.beginRefs(null);
            defer tx.deinit(io);
            tx.allow_failure = true;
            try tx.create("refs/heads/side", .{ .direct = tip });
            try tx.update("refs/heads/main", .{ .direct = side }, .{ .matches = side });
            try tx.create("refs/heads/main/below", .{ .direct = tip });
            try tx.create("refs/heads/fresh", .{ .direct = tip });
            try tx.delete("refs/heads/never", .{ .matches = tip });
            try tx.commit(io, .{ .who = who, .message = "batch", .policy = repo.reflogPolicy() });

            var seen: std.ArrayList(u8) = .empty;
            defer seen.deinit(gpa);
            for (tx.rejected.items) |rejected| try seen.print(gpa, "{s} ({s}): {s}\n", .{ rejected.name, rejected.reason.message(), rejected.detail });
            const main_detail = try gpa.print("cannot lock ref 'refs/heads/main': is at {f} but expected {f}", .{ tip, side });
            defer gpa.free(main_detail);
            const below = switch (format) {
                .files => "cannot lock ref 'refs/heads/main/below': 'refs/heads/main' exists; cannot create 'refs/heads/main/below'",
                .reftable => "'refs/heads/main' exists; cannot create 'refs/heads/main/below'",
            };
            // The order git refuses them in: each edit as it is locked, the
            // names that conflict once all are; the files backend meets a
            // loose ref in the way as it locks.
            const expected = switch (format) {
                .files => try gpa.print("refs/heads/side (reference already exists): cannot lock ref 'refs/heads/side': reference already exists\nrefs/heads/main (incorrect old value provided): {s}\nrefs/heads/main/below (refname conflict): {s}\nrefs/heads/never (reference does not exist): cannot lock ref 'refs/heads/never': unable to resolve reference 'refs/heads/never'\n", .{ main_detail, below }),
                .reftable => try gpa.print("refs/heads/side (reference already exists): cannot lock ref 'refs/heads/side': reference already exists\nrefs/heads/main (incorrect old value provided): {s}\nrefs/heads/never (reference does not exist): cannot lock ref 'refs/heads/never': unable to resolve reference 'refs/heads/never'\nrefs/heads/main/below (refname conflict): {s}\n", .{ main_detail, below }),
            };
            defer gpa.free(expected);
            try std.testing.expectEqualStrings(expected, seen.items);
            // What was refused is as it was; the rest went ahead.
            try std.testing.expect((try oidOf(gpa, io, &r, "main")).eql(tip));
            try std.testing.expect((try oidOf(gpa, io, &r, "side")).eql(side));
            try std.testing.expect((try oidOf(gpa, io, &r, "fresh")).eql(tip));
            try std.testing.expect(!try gitHas(io, &r, "refs/heads/main/below"));
            try r.exec(io, &.{ "fsck", "--no-dangling" });
        }
    }.inFormat);
}

test "an edit refused at the ref a symbolic one names is listed by the name it was given" {
    try testgit.eachRefFormat(struct {
        fn inFormat(format: testgit.RefFormat) !void {
            const gpa = std.testing.allocator;
            const io = std.testing.io;
            var r = try twoCommits(gpa, io, format);
            defer r.deinit();
            try r.exec(io, &.{ "symbolic-ref", "refs/heads/named", "refs/heads/main" });
            const tip = try oidOf(gpa, io, &r, "main");
            const side = try oidOf(gpa, io, &r, "side");
            var repo = try Repository.open(gpa, io, r.dir, .{});
            defer repo.deinit(io);

            var tx = repo.beginRefs(null);
            defer tx.deinit(io);
            tx.allow_failure = true;
            try tx.update("refs/heads/named", .{ .direct = side }, .{ .matches = side });
            try tx.create("refs/heads/fresh", .{ .direct = tip });
            try tx.commit(io, .{ .who = who, .message = "batch", .policy = repo.reflogPolicy() });

            try expect.equal(1, tx.rejected.items.len);
            try std.testing.expectEqualStrings("refs/heads/named", tx.rejected.items[0].name);
            try expect.equal(.incorrect_old_value, tx.rejected.items[0].reason);
            try std.testing.expect((try oidOf(gpa, io, &r, "main")).eql(tip));
            try std.testing.expect((try oidOf(gpa, io, &r, "fresh")).eql(tip));
        }
    }.inFormat);
}

test "a ref is renamed and copied with its log as git's rename_ref and copy_existing_ref move it" {
    try testgit.eachRefFormat(struct {
        fn inFormat(format: testgit.RefFormat) !void {
            const gpa = std.testing.allocator;
            const io = std.testing.io;
            var theirs = try twoCommits(gpa, io, format);
            defer theirs.deinit();
            var ours = try twoCommits(gpa, io, format);
            defer ours.deinit();
            // A branch nothing has checked out, moved on and then below
            // its own name, and the checked-out one copied.
            try theirs.exec(io, &.{ "branch", "-m", "side", "moved" });
            try theirs.exec(io, &.{ "branch", "-m", "moved", "moved/deeper" });
            try theirs.exec(io, &.{ "branch", "-c", "main", "copied" });
            try ours.exec(io, &.{ "symbolic-ref", "refs/heads/named", "refs/heads/main" });
            {
                var repo = try Repository.open(gpa, io, ours.dir, .{});
                defer repo.deinit(io);
                const store = repo.refStore();
                try store.renameRef(gpa, io, .{ .old = "refs/heads/side", .new = "refs/heads/moved" }, .{ .log = .{ .who = who, .message = "Branch: renamed refs/heads/side to refs/heads/moved" }, .hooks = null });
                try store.renameRef(gpa, io, .{ .old = "refs/heads/moved", .new = "refs/heads/moved/deeper" }, .{ .log = .{ .who = who, .message = "Branch: renamed refs/heads/moved to refs/heads/moved/deeper" }, .hooks = null });
                try store.copyRef(gpa, io, .{ .old = "refs/heads/main", .new = "refs/heads/copied" }, .{ .log = .{ .who = who, .message = "Branch: copied refs/heads/main to refs/heads/copied" }, .hooks = null });

                // What stands in the way, or is not there to move, moves nothing.
                try expect.failure(error.RefNameConflict, store.renameRef(gpa, io, .{ .old = "refs/heads/copied", .new = "refs/heads/main/below" }, .{ .log = .{ .who = who }, .hooks = null }));
                try expect.failure(error.RefNameConflict, store.copyRef(gpa, io, .{ .old = "refs/heads/main", .new = "refs/heads/moved" }, .{ .log = .{ .who = who }, .hooks = null }));
                try expect.failure(error.NoSuchRef, store.renameRef(gpa, io, .{ .old = "refs/heads/side", .new = "refs/heads/other" }, .{ .log = .{ .who = who }, .hooks = null }));
                try expect.failure(error.SymbolicRef, store.renameRef(gpa, io, .{ .old = "refs/heads/named", .new = "refs/heads/other" }, .{ .log = .{ .who = who }, .hooks = null }));
                try expect.failure(error.InvalidRefName, store.renameRef(gpa, io, .{ .old = "HEAD", .new = "refs/heads/other" }, .{ .log = .{ .who = who }, .hooks = null }));
                try std.testing.expect(try gitHas(io, &ours, "refs/heads/copied"));
            }
            var mine = try Repository.open(gpa, io, ours.dir, .{});
            defer mine.deinit(io);
            var git = try Repository.open(gpa, io, theirs.dir, .{});
            defer git.deinit(io);
            for ([_][]const u8{ "refs/heads/side", "refs/heads/moved", "refs/heads/moved/deeper", "refs/heads/main", "refs/heads/copied", "HEAD" }) |name| {
                try expect.equal(try gitHas(io, &theirs, name), try gitHas(io, &ours, name));
                try expect.equal(try git.refStore().logExists(gpa, io, name), try mine.refStore().logExists(gpa, io, name));
                var expected = try git.refStore().readLog(gpa, io, name);
                defer expected.deinit();
                var got = try mine.refStore().readLog(gpa, io, name);
                defer got.deinit();
                try expect.equal(expected.entries.len, got.entries.len);
                for (expected.entries, got.entries) |e, g| {
                    try std.testing.expect(e.old.eql(g.old));
                    try std.testing.expect(e.new.eql(g.new));
                    try std.testing.expectEqualStrings(e.message, g.message);
                }
            }
        }
    }.inFormat);
}

test "a rename that fails on its way puts the old ref and its log back, as git's rollback does" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var r = try twoCommits(gpa, io, .files);
    defer r.deinit();
    const side = try oidOf(gpa, io, &r, "side");
    var repo = try Repository.open(gpa, io, r.dir, .{});
    defer repo.deinit(io);
    const store = repo.refStore();
    var before = try store.readLog(gpa, io, "refs/heads/side");
    defer before.deinit();
    // The new ref's lock is held, so the last step fails, with the old
    // ref deleted and its log set aside by then.
    try r.writeFile(io, ".git/refs/heads/moved.lock", "");
    try expect.failure(error.LockHeld, store.renameRef(gpa, io, .{ .old = "refs/heads/side", .new = "refs/heads/moved" }, .{ .log = .{ .who = who, .message = "Branch: renamed" }, .hooks = null }));
    try std.testing.expect((try oidOf(gpa, io, &r, "refs/heads/side")).eql(side));
    try std.testing.expect(!try gitHas(io, &r, "refs/heads/moved"));
    var after = try store.readLog(gpa, io, "refs/heads/side");
    defer after.deinit();
    try std.testing.expectEqualStrings(before.bytes, after.bytes);
    try std.testing.expect(!try store.logExists(gpa, io, "refs/heads/moved"));
}

test "a cancel at any step of a rename that fails leaves the old ref and its log as they were, and is not dropped" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var r = try twoCommits(gpa, io, .files);
    defer r.deinit();
    const log = try r.readFile(io, ".git/logs/refs/heads/side");
    defer gpa.free(log);
    // The new ref's lock is held, so the rename fails with the old ref
    // deleted and its log set aside.
    try r.writeFile(io, ".git/refs/heads/moved.lock", "");
    const Move = struct {
        r: *testgit.Repo,
        side: Oid,
        log: []const u8,
        /// Opened for each run, so none starts from what another read.
        repo: Repository = undefined,
        pub fn setUp(m: *@This(), _: *shakedown.FaultIo) !void {
            m.repo = try Repository.open(std.testing.allocator, std.testing.io, m.r.dir, .{});
            m.repo.refStore().configureLocks(.{ .packed_refs = .fail, .loose = .fail });
        }
        pub fn run(m: *@This(), task_io: Io) !void {
            m.repo.refStore().renameRef(std.testing.allocator, task_io, .{ .old = "refs/heads/side", .new = "refs/heads/moved" }, .{ .log = .{ .who = who, .message = "Branch: renamed" }, .hooks = null }) catch |err| switch (err) {
                error.LockHeld => return,
                else => |e| return e,
            };
            return error.TestExpectedError;
        }
        pub fn check(m: *@This(), task_io: Io, result: anyerror!void, injected: ?shakedown.Injected) !void {
            try io_mod.cancelKept(task_io, result, injected);
            const found = (try m.repo.refStore().readOid(std.testing.allocator, std.testing.io, "refs/heads/side")) orelse return error.TestExpectedEqual;
            try std.testing.expect(found.eql(m.side));
            const after = try m.r.readFile(std.testing.io, ".git/logs/refs/heads/side");
            defer std.testing.allocator.free(after);
            try std.testing.expectEqualStrings(m.log, after);
        }
        pub fn tearDown(m: *@This()) void {
            m.repo.deinit(std.testing.io);
        }
    };
    var move: Move = .{ .r = &r, .side = try oidOf(gpa, io, &r, "refs/heads/side"), .log = log };
    try io_mod.everyCancel(gpa, io, &move);
}

test "a rename over a branch, canceled at any step, is made whole or not at all, both branches and their logs, loose or packed" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    for ([_]bool{ false, true }) |is_packed| {
        var r = try twoCommits(gpa, io, .files);
        defer r.deinit();
        try r.exec(io, &.{ "branch", "taken", "main" });
        if (is_packed) try r.exec(io, &.{ "pack-refs", "--all" });
        const packed_refs = if (is_packed) try r.readFile(io, ".git/packed-refs") else null;
        defer if (packed_refs) |bytes| gpa.free(bytes);
        const side_log = try r.readFile(io, ".git/logs/refs/heads/side");
        defer gpa.free(side_log);
        const taken_log = try r.readFile(io, ".git/logs/refs/heads/taken");
        defer gpa.free(taken_log);
        const Move = struct {
            r: *testgit.Repo,
            side: Oid,
            main: Oid,
            packed_refs: ?[]const u8,
            side_log: []const u8,
            taken_log: []const u8,
            repo: Repository = undefined,

            fn put(m: *@This(), name: []const u8, oid: Oid) !void {
                var hex: [hash.max_hex_len]u8 = undefined;
                const path = try std.testing.allocator.print(".git/refs/heads/{s}", .{name});
                defer std.testing.allocator.free(path);
                try m.r.writeFile(std.testing.io, path, oid.hex(&hex));
            }
            pub fn setUp(m: *@This(), _: *shakedown.FaultIo) !void {
                try m.put("side", m.side);
                try m.r.writeFile(std.testing.io, ".git/logs/refs/heads/side", m.side_log);
                try m.r.writeFile(std.testing.io, ".git/logs/refs/heads/taken", m.taken_log);
                if (m.packed_refs) |bytes| {
                    m.r.dir.deleteFile(std.testing.io, ".git/refs/heads/taken") catch |err| if (err != error.FileNotFound) return err;
                    try m.r.writeFile(std.testing.io, ".git/packed-refs", bytes);
                } else try m.put("taken", m.main);
                m.repo = try Repository.open(std.testing.allocator, std.testing.io, m.r.dir, .{});
            }
            pub fn run(m: *@This(), task_io: Io) !void {
                try m.repo.refStore().renameRef(std.testing.allocator, task_io, .{ .old = "refs/heads/side", .new = "refs/heads/taken" }, .{ .log = .{ .who = who, .message = "Branch: renamed" }, .hooks = null });
            }
            pub fn check(m: *@This(), task_io: Io, result: anyerror!void, injected: ?shakedown.Injected) !void {
                try io_mod.cancelKept(task_io, result, injected);
                const gpa_in = std.testing.allocator;
                const done = if (result) |_| true else |_| false;
                const store = m.repo.refStore();
                const taken = (try store.readOid(gpa_in, std.testing.io, "refs/heads/taken")) orelse return error.TestExpectedEqual;
                try std.testing.expect(taken.eql(if (done) m.side else m.main));
                const log = try m.r.readFile(std.testing.io, ".git/logs/refs/heads/taken");
                defer gpa_in.free(log);
                if (done) {
                    try std.testing.expect(try store.readOid(gpa_in, std.testing.io, "refs/heads/side") == null);
                    try std.testing.expect(!try store.logExists(gpa_in, std.testing.io, "refs/heads/side"));
                    try std.testing.expect(std.mem.startsWith(u8, log, m.side_log));
                    try std.testing.expect(std.mem.endsWith(u8, log, "\tBranch: renamed\n"));
                    return;
                }
                try std.testing.expectEqualStrings(m.taken_log, log);
                const side = (try store.readOid(gpa_in, std.testing.io, "refs/heads/side")) orelse return error.TestExpectedEqual;
                try std.testing.expect(side.eql(m.side));
                const old_log = try m.r.readFile(std.testing.io, ".git/logs/refs/heads/side");
                defer gpa_in.free(old_log);
                try std.testing.expectEqualStrings(m.side_log, old_log);
            }
            pub fn tearDown(m: *@This()) void {
                m.repo.deinit(std.testing.io);
            }
        };
        var move: Move = .{ .r = &r, .side = try oidOf(gpa, io, &r, "refs/heads/side"), .main = try oidOf(gpa, io, &r, "refs/heads/main"), .packed_refs = packed_refs, .side_log = side_log, .taken_log = taken_log };
        try io_mod.everyCancel(gpa, io, &move);
    }
}

/// Another writer that moves `side` to `to`, with a line in its log, when a
/// planned call is reached, and lets go of the lock it did that under.
const Mover = struct {
    hook: shakedown.Hook = .{ .run = move },
    r: *testgit.Repo,
    to: Oid,
    /// Whether a rename has taken the log away with the ref: the writer
    /// starts another.
    starts_log: bool,
    lock: ?[]const u8 = null,

    const line = "1111111111111111111111111111111111111111 2222222222222222222222222222222222222222 Other <o@example.com> 1700000001 +0000\tanother writer's\n";

    fn move(hook: *shakedown.Hook, io: Io) void {
        const mover: *Mover = @alignCast(@fieldParentPtr("hook", hook));
        mover.moveTo(io) catch |err| std.debug.panic("the other writer: {t}", .{err});
    }

    fn moveTo(mover: *Mover, io: Io) !void {
        const gpa = std.testing.allocator;
        const path = ".git/logs/refs/heads/side";
        const before = if (mover.starts_log) try gpa.dupe(u8, "") else try mover.r.readFile(io, path);
        defer gpa.free(before);
        const after = try std.mem.concat(gpa, u8, &.{ before, line });
        defer gpa.free(after);
        try mover.r.writeFile(io, path, after);
        var hex: [hash.max_hex_len]u8 = undefined;
        try mover.r.writeFile(io, ".git/refs/heads/side", mover.to.hex(&hex));
        if (mover.lock) |lock| try mover.r.dir.deleteFile(io, lock);
    }
};

test "a rename or a copy that fails leaves a commit another writer made on the old branch meanwhile, and its log line" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const When = enum {
        /// The rename waits for the old branch's lock.
        before_rename,
        /// It waits for the new one's, the old branch gone by then.
        after_deletion,
        /// A copy waits for the new one's.
        in_copy,
    };
    for ([_]When{ .before_rename, .after_deletion, .in_copy }) |when| {
        var r = try twoCommits(gpa, io, .files);
        defer r.deinit();
        var repo = try Repository.open(gpa, io, r.dir, .{});
        defer repo.deinit(io);
        const store = repo.refStore();
        const main = try oidOf(gpa, io, &r, "main");
        const before = try r.readFile(io, ".git/logs/refs/heads/side");
        defer gpa.free(before);
        const old_lock = ".git/refs/heads/side.lock";
        try r.writeFile(io, if (when == .before_rename) old_lock else ".git/refs/heads/moved.lock", "");
        var mover: Mover = .{ .r = &r, .to = main, .starts_log = when == .after_deletion, .lock = if (when == .before_rename) old_lock else null };
        const plan = [_]shakedown.IoPlan.Entry{
            .{ .at = .{ .nth = .{ .call = .sleep, .n = 1 } }, .fault = .{ .call = .{ .hook = &mover.hook } }, .times = 1 },
        };
        const faults = try shakedown.FaultIo.init(gpa, io, .{ .plan = &plan });
        defer faults.deinit();
        const which: refs.Store.MoveNames = .{ .old = "refs/heads/side", .new = "refs/heads/moved" };
        const options: refs.Store.MoveOptions = .{ .log = .{ .who = who, .message = "Branch: moved" }, .hooks = null };
        switch (when) {
            .before_rename => try expect.failure(error.ExpectedValueMismatch, store.renameRef(gpa, faults.io(), which, options)),
            .after_deletion => try expect.failure(error.LockHeld, store.renameRef(gpa, faults.io(), which, options)),
            .in_copy => try expect.failure(error.LockHeld, store.copyRef(gpa, faults.io(), which, options)),
        }
        try expect.equal(@as(usize, 1), faults.fired().len);
        try std.testing.expect((try oidOf(gpa, io, &r, "refs/heads/side")).eql(main));
        try std.testing.expect(!try gitHas(io, &r, "refs/heads/moved"));
        const want = try std.mem.concat(gpa, u8, &.{ before, Mover.line });
        defer gpa.free(want);
        const after = try r.readFile(io, ".git/logs/refs/heads/side");
        defer gpa.free(after);
        try std.testing.expectEqualStrings(want, after);
    }
}

test "a copy onto the branch HEAD names writes the move's line in both logs, and keeps the log of the branch where the copied one has none" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    for ([_]bool{ true, false }) |logged| {
        var theirs = try twoCommits(gpa, io, .files);
        defer theirs.deinit();
        if (!logged) try theirs.dir.deleteFile(io, ".git/logs/refs/heads/side");
        var ours = try testgit.Repo.copyOf(gpa, io, &theirs);
        defer ours.deinit();
        const side = try oidOf(gpa, io, &ours, "side");
        var repo = try Repository.open(gpa, io, ours.dir, .{});
        defer repo.deinit(io);
        const store = repo.refStore();
        const before = try ours.readFile(io, if (logged) ".git/logs/refs/heads/side" else ".git/logs/refs/heads/main");
        defer gpa.free(before);
        try store.copyRef(gpa, io, .{ .old = "refs/heads/side", .new = "refs/heads/main" }, .{ .log = .{ .who = who, .message = "Branch: copied" }, .hooks = null });
        for ([_][]const u8{ "refs/heads/main", "HEAD" }) |name| {
            var log = try store.readLog(gpa, io, name);
            defer log.deinit();
            const last = log.entries[log.entries.len - 1];
            try std.testing.expect(last.old.eql(side) and last.new.eql(side));
            try std.testing.expectEqualStrings("Branch: copied", last.message);
            if (!std.mem.eql(u8, name, "HEAD")) try std.testing.expect(std.mem.startsWith(u8, log.bytes, before));
        }
    }
}

test "a canceled rename's undo waits no longer than git's default for a held lock, and the next rename goes" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var r = try twoCommits(gpa, io, .files);
    defer r.deinit();
    const side = try oidOf(gpa, io, &r, "side");
    var repo = try Repository.open(gpa, io, r.dir, .{});
    defer repo.deinit(io);
    const store = repo.refStore();
    store.configureLocks(.{ .packed_refs = .{ .wait = .max }, .loose = .{ .wait = .max } });
    var before = try store.readLog(gpa, io, "refs/heads/side");
    defer before.deinit();
    // The rename waits for the new ref's lock, the old ref deleted by then.
    // As it does, another writer takes the old one's lock and the task is
    // canceled; the undo waits for that lock, and is canceled too.
    try r.writeFile(io, ".git/refs/heads/moved.lock", "");
    var holder: Holder = .{ .dir = r.dir, .path = ".git/refs/heads/side.lock" };
    const cancel: shakedown.IoFault = .cancel;
    const plan = [_]shakedown.IoPlan.Entry{
        .{ .at = .{ .nth = .{ .call = .sleep, .n = 1 } }, .fault = .{ .call = .{ .hook = &holder.hook, .then = &cancel } }, .times = 1 },
        .{ .at = .{ .nth = .{ .call = .sleep, .n = 2 } }, .fault = .cancel, .times = 1 },
    };
    const faults = try shakedown.FaultIo.init(gpa, io, .{ .plan = &plan });
    defer faults.deinit();
    const canceled = faults.io();
    const which: refs.Store.MoveNames = .{ .old = "refs/heads/side", .new = "refs/heads/moved" };
    const options: refs.Store.MoveOptions = .{ .log = .{ .who = who, .message = "Branch: renamed" }, .hooks = null };
    try expect.failure(error.Canceled, store.renameRef(gpa, canceled, which, options));
    try expect.equal(@as(usize, 2), faults.fired().len);
    try expect.failure(error.Canceled, canceled.checkCancel());
    var after = try store.readLog(gpa, io, "refs/heads/side");
    defer after.deinit();
    try std.testing.expectEqualStrings(before.bytes, after.bytes);
    // The locks let go and the ref written again, the rename goes whole.
    try r.dir.deleteFile(io, holder.path);
    try r.dir.deleteFile(io, ".git/refs/heads/moved.lock");
    {
        var tx = store.begin(gpa, null);
        defer tx.deinit(io);
        try tx.update("refs/heads/side", .{ .direct = side }, .any);
        try tx.commit(io, null);
    }
    try store.renameRef(gpa, io, which, options);
    try std.testing.expect((try oidOf(gpa, io, &r, "refs/heads/moved")).eql(side));
    var moved = try store.readLog(gpa, io, "refs/heads/moved");
    defer moved.deinit();
    try std.testing.expect(std.mem.startsWith(u8, moved.bytes, before.bytes));
}

test "a cancel at any step of writing HEAD as a symbolic link leaves HEAD there, at the old branch or the new, and is not dropped" {
    // Windows has no link for core.preferSymlinkRefs to write.
    if (@import("builtin").target.os.tag == .windows) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var r = try twoCommits(gpa, io, .files);
    defer r.deinit();
    const Attach = struct {
        r: *testgit.Repo,
        repo: Repository = undefined,
        pub fn setUp(a: *@This(), _: *shakedown.FaultIo) !void {
            // Removed first: written through, the link would write the branch.
            try a.r.dir.deleteFile(std.testing.io, ".git/HEAD");
            try a.r.writeFile(std.testing.io, ".git/HEAD", "ref: refs/heads/main\n");
            a.repo = try Repository.open(std.testing.allocator, std.testing.io, a.r.dir, .{});
            a.repo.refStore().configureSymlinkRefs(true);
        }
        pub fn run(a: *@This(), task_io: Io) !void {
            var tx = a.repo.refStore().begin(std.testing.allocator, null);
            defer tx.deinit(task_io);
            try tx.change("HEAD", .{ .symbolic = "refs/heads/side" }, .any, .{ .no_deref = true });
            try tx.commit(task_io, null);
        }
        pub fn check(a: *@This(), task_io: Io, result: anyerror!void, injected: ?shakedown.Injected) !void {
            try io_mod.cancelKept(task_io, result, injected);
            const head = (try a.repo.refStore().read(std.testing.allocator, std.testing.io, "HEAD")) orelse return error.TestExpectedEqual;
            defer std.testing.allocator.free(head.symbolic);
            const moved = std.mem.eql(u8, head.symbolic, "refs/heads/side");
            try std.testing.expect(moved or std.mem.eql(u8, head.symbolic, "refs/heads/main"));
            if (result) |_| try std.testing.expect(moved) else |_| {}
        }
        pub fn tearDown(a: *@This()) void {
            a.repo.deinit(std.testing.io);
        }
    };
    var attach: Attach = .{ .r = &r };
    try io_mod.everyCancel(gpa, io, &attach);
}

/// Another writer that takes a lock when a planned call is reached.
const Holder = struct {
    hook: shakedown.Hook = .{ .run = take },
    dir: Io.Dir,
    path: []const u8,

    fn take(hook: *shakedown.Hook, io: Io) void {
        const holder: *Holder = @alignCast(@fieldParentPtr("hook", hook));
        holder.dir.writeFile(io, .{ .sub_path = holder.path, .data = "" }) catch |err| std.debug.panic("{s}: {t}", .{ holder.path, err });
    }
};

/// Another process packs every ref as the listing first looks into `refs`.
const PackedAtWalk = shakedown.Layer(struct { other: *Repository, packed_up: bool = false }, .{ .dirOpenDir = packAtRefs });

fn packAtRefs(userdata: ?*anyopaque, dir: Io.Dir, name: []const u8, options: Io.Dir.OpenOptions) Io.Dir.OpenError!Io.Dir {
    const l = PackedAtWalk.of(userdata);
    if (!l.state.packed_up and std.mem.eql(u8, name, "refs")) {
        l.state.packed_up = true;
        const store = l.state.other.refStore();
        store.pack(std.testing.allocator, l.base, .{ .objects = l.state.other.refObjects(), .hooks = null }) catch |err| std.debug.panic("the other process's pack: {t}", .{err});
    }
    return l.base.vtable.dirOpenDir(l.base.userdata, dir, name, options);
}

test "a ref being packed while the refs are listed is in the listing" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var r = try twoCommits(gpa, io, .files);
    defer r.deinit();
    try r.exec(io, &.{ "tag", "old", "side" });
    var repo = try Repository.open(gpa, io, r.dir, .{});
    defer repo.deinit(io);
    var other = try Repository.open(gpa, io, r.dir, .{});
    defer other.deinit(io);
    var layer: PackedAtWalk = .init(io, .{ .other = &other });
    var listing = try repo.refStore().list(gpa, layer.io(), "refs/");
    defer listing.deinit();
    try std.testing.expect(layer.state.packed_up);
    try expect.equal(@as(usize, 3), listing.entries.len);
    for ([_][]const u8{ "refs/heads/main", "refs/heads/side", "refs/tags/old" }, listing.entries) |want, got| {
        try std.testing.expectEqualStrings(want, got.name);
    }
}

test "a ref whose last component is @ is listed like any other, loose or packed, and a prune goes on" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var r = try twoCommits(gpa, io, .files);
    defer r.deinit();
    for ([_][]const u8{ "refs/tags/@", "refs/heads/topic/@" }) |name| try r.exec(io, &.{ "update-ref", name, "HEAD" });
    var repo = try Repository.open(gpa, io, r.dir, .{});
    defer repo.deinit(io);
    for ([_]bool{ false, true }) |is_packed| {
        errdefer std.debug.print("packed: {}\n", .{is_packed});
        if (is_packed) try repo.refStore().pack(gpa, io, .{ .include = &.{"*"}, .objects = repo.refObjects(), .hooks = null });
        var listing = try repo.refStore().list(gpa, io, "refs/");
        defer listing.deinit();
        try expect.equal(@as(usize, 0), listing.broken.len);
        var ours: std.ArrayList(u8) = .empty;
        defer ours.deinit(gpa);
        for (listing.entries) |entry| try ours.print(gpa, "{s}\n", .{entry.name});
        const theirs = try r.run(io, &.{ "for-each-ref", "--format=%(refname)" });
        defer gpa.free(theirs);
        try std.testing.expectEqualStrings(theirs, ours.items);
        _ = try prune_mod.prune(gpa, io, &repo, .{ .programs = null });
    }
}

/// Drops the newest entry of a log `expireLog` walks: `git reflog delete
/// <ref>@{0}`.
const DropNewest = struct {
    pub fn keep(_: *const DropNewest, _: refs.LogEntry, nth: usize) Io.Cancelable!bool {
        return nth != 0;
    }
};

test "an expiry that leaves a ref's deletion the newest entry leaves the ref as it is, as git does" {
    try testgit.eachRefFormat(struct {
        fn inFormat(format: testgit.RefFormat) !void {
            const gpa = std.testing.allocator;
            const io = std.testing.io;
            var r = try twoCommits(gpa, io, format);
            defer r.deinit();
            // HEAD's log gains the branch's deletion, then the checkout.
            try r.exec(io, &.{ "update-ref", "-d", "refs/heads/main" });
            try r.exec(io, &.{ "checkout", "-q", "-f", "--detach", "side" });
            var theirs = try testgit.Repo.copyOf(gpa, io, &r);
            defer theirs.deinit();
            try theirs.exec(io, &.{ "reflog", "delete", "--updateref", "HEAD@{0}" });

            var repo = try Repository.open(gpa, io, r.dir, .{});
            defer repo.deinit(io);
            const drop: DropNewest = .{};
            try repo.refStore().expireLog(gpa, io, &drop, .{ .name = "HEAD", .update_ref = true });
            for ([_][]const []const u8{ &.{ "rev-parse", "HEAD" }, &.{ "reflog", "show", "--format=%H %gs", "HEAD" } }) |args| {
                const want = try theirs.run(io, args);
                defer gpa.free(want);
                const got = try r.run(io, args);
                defer gpa.free(got);
                try std.testing.expectEqualStrings(want, got);
            }
            var log = try repo.refStore().readLog(gpa, io, "HEAD");
            defer log.deinit();
            try std.testing.expect(log.entries[log.entries.len - 1].new.isZero());
        }
    }.inFormat);
}

test "an edit's own words go with it through a symbolic ref, into every log on the way" {
    try testgit.eachRefFormat(struct {
        fn inFormat(format: testgit.RefFormat) !void {
            const gpa = std.testing.allocator;
            const io = std.testing.io;
            var r = try twoCommits(gpa, io, format);
            defer r.deinit();
            const side = try oidOf(gpa, io, &r, "side");
            var repo = try Repository.open(gpa, io, r.dir, .{});
            defer repo.deinit(io);
            var tx = repo.beginRefs(null);
            defer tx.deinit(io);
            try tx.change("HEAD", .{ .direct = side }, .any, .{ .message = "mine" });
            try tx.commit(io, .{ .who = who, .message = "the transaction's" });
            for ([_][]const u8{ "HEAD", "refs/heads/main" }) |name| {
                const said = try r.line(io, &.{ "reflog", "show", "-1", "--format=%H %gs", name });
                defer gpa.free(said);
                var hex: [hash.max_hex_len]u8 = undefined;
                const want = try gpa.print("{s} mine", .{side.hex(&hex)});
                defer gpa.free(want);
                try std.testing.expectEqualStrings(want, said);
            }
        }
    }.inFormat);
}

test "a store's first refs hold no name beside one under it in a reftable, and do in packed-refs, as a git clone has it" {
    try testgit.eachRefFormat(struct {
        fn inFormat(format: testgit.RefFormat) !void {
            const gpa = std.testing.allocator;
            const io = std.testing.io;
            var r = try twoCommits(gpa, io, format);
            defer r.deinit();
            const tip = try oidOf(gpa, io, &r, "main");
            var repo = try Repository.open(gpa, io, r.dir, .{});
            defer repo.deinit(io);
            const store = repo.refStore();
            // `a-x` sorts between the two. git, cloning into a reftable:
            // "cannot process 'a' and 'a/b' at the same time".
            const both = [_]refs.Store.Initial{
                .{ .name = "refs/remotes/origin/a", .oid = tip },
                .{ .name = "refs/remotes/origin/a-x", .oid = tip },
                .{ .name = "refs/remotes/origin/a/b", .oid = tip },
            };
            if (format == .files) {
                try store.writeInitial(gpa, io, &both, null);
                var listing = try store.list(gpa, io, "refs/remotes/");
                defer listing.deinit();
                try expect.equal(both.len, listing.entries.len);
                return;
            }
            try expect.failure(error.RefNameConflict, store.writeInitial(gpa, io, &both, null));
            // Nor beside one the store has, above it or under it.
            try expect.failure(error.RefNameConflict, store.writeInitial(gpa, io, &.{.{ .name = "refs/heads/main/x", .oid = tip }}, null));
            try store.writeInitial(gpa, io, both[2..], null);
            try expect.failure(error.RefNameConflict, store.writeInitial(gpa, io, both[0..1], null));
            var listing = try store.list(gpa, io, "refs/remotes/");
            defer listing.deinit();
            try expect.equal(@as(usize, 1), listing.entries.len);
        }
    }.inFormat);
}

/// The descriptors a prepared transaction holds, at most, however many refs it
/// changes: `packed-refs.lock` and its directory, and two to spare.
const held_descriptors = 4;

/// The `i`th of many branches, ten to a directory.
fn branchName(buffer: *[64]u8, i: usize) ![]const u8 {
    return std.mem.print(buffer, "refs/heads/many/{d}/b{d}", .{ i / 10, i });
}

/// Every file under `dir` whose name ends in `.lock`.
fn locksUnder(gpa: Allocator, io: Io, dir: Io.Dir) !usize {
    var found: usize = 0;
    var walker = try dir.walk(gpa);
    defer walker.deinit();
    while (try walker.next(io)) |entry| found += @intFromBool(std.mem.endsWith(u8, entry.basename, ".lock"));
    return found;
}

test "a transaction of hundreds of loose refs holds a few descriptors, whether it creates, moves or deletes them" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const count = 300;
    var r = try twoCommits(gpa, io, .files);
    defer r.deinit();
    const one = try oidOf(gpa, io, &r, "side");
    const two = try oidOf(gpa, io, &r, "main");
    var repo = try Repository.open(gpa, io, r.dir, .{});
    defer repo.deinit(io);
    const git_dir = try r.gitDir(io);
    defer git_dir.close(io);
    for ([_]enum { create, move, delete }{ .create, .move, .delete }) |step| {
        errdefer std.debug.print("{t}\n", .{step});
        // Each deletion then has a line to take out of `packed-refs`, whose
        // lock is held too.
        if (step == .delete) try r.exec(io, &.{ "pack-refs", "--all" });
        var tx = repo.beginRefs(null);
        defer tx.deinit(io);
        for (0..count) |i| {
            var buffer: [64]u8 = undefined;
            const name = try branchName(&buffer, i);
            switch (step) {
                .create => try tx.create(name, .{ .direct = one }),
                .move => try tx.update(name, .{ .direct = two }, .{ .matches = one }),
                .delete => try tx.delete(name, .{ .matches = two }),
            }
        }
        const before = airlock_testing.openDescriptors();
        try tx.prepare(io);
        try std.testing.expect(airlock_testing.openDescriptors() <= before + held_descriptors);
        // Held all the same.
        try expect.equal(@as(usize, count) + @intFromBool(step == .delete), try locksUnder(gpa, io, git_dir));
        try tx.commit(io, null);
        try expect.equal(@as(usize, 0), try locksUnder(gpa, io, git_dir));

        const listed = try r.run(io, &.{ "for-each-ref", "--format=%(objectname)", "refs/heads/many" });
        defer gpa.free(listed);
        var hex: [hash.max_hex_len]u8 = undefined;
        const at = (if (step == .create) one else two).hex(&hex);
        try expect.equal(@as(usize, if (step == .delete) 0 else count), std.mem.count(u8, listed, at));
    }
}

test "an aborted transaction of hundreds of loose refs leaves none of them, no lock and no directory" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const count = 300;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var store: refs.Store = try .init(gpa, .sha1, tmp.dir, tmp.dir, .{});
    defer store.deinit();
    const one = try Oid.parse(.sha1, &@as([40]u8, @splat('1')));
    var tx = store.begin(gpa, null);
    defer tx.deinit(io);
    for (0..count) |i| {
        var buffer: [64]u8 = undefined;
        try tx.create(try branchName(&buffer, i), .{ .direct = one });
    }
    const before = airlock_testing.openDescriptors();
    try tx.prepare(io);
    try std.testing.expect(airlock_testing.openDescriptors() <= before + held_descriptors);
    try expect.equal(@as(usize, count), try locksUnder(gpa, io, tmp.dir));
    tx.abort(io);
    try expect.equal(before, airlock_testing.openDescriptors());
    try expect.failure(error.FileNotFound, tmp.dir.access(io, "refs/heads/many", .{}));
}

test "a new value that cannot be synced fails the transaction before any ref moves" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const one = try Oid.parse(.sha1, &@as([40]u8, @splat('1')));
    // Few enough that their locks stay open, and more; the last one's sync.
    for ([_]u32{ 2, 8 }) |count| {
        errdefer std.debug.print("{d} refs\n", .{count});
        var tmp = std.testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        const seam = try airlock_testing.Seam.create(gpa, io, .{ .plan = &.{airlock_testing.fail(airlock_testing.data_sync, count, airlock_testing.io_error)} });
        defer seam.destroy();
        var store: refs.Store = try .init(gpa, .sha1, tmp.dir, tmp.dir, .{});
        defer store.deinit();
        var tx = store.begin(gpa, null);
        defer tx.deinit(seam.io());
        for (0..count) |i| {
            var buffer: [64]u8 = undefined;
            try tx.create(try branchName(&buffer, i), .{ .direct = one });
        }
        const before = airlock_testing.openDescriptors();
        try expect.failure(error.InputOutput, tx.prepare(seam.io()));
        try expect.equal(count, seam.count(airlock_testing.data_sync));
        try expect.equal(before, airlock_testing.openDescriptors());
        // Neither a ref nor a lock.
        try expect.failure(error.FileNotFound, tmp.dir.access(io, "refs/heads/many", .{}));
    }
}

test "a cancel ends a transaction that waits for a lock, however long it may wait, and moves nothing" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var store: refs.Store = try .init(gpa, .sha1, tmp.dir, tmp.dir, .{});
    defer store.deinit();
    store.configureLocks(.{ .loose = .{ .wait = .max } });
    const one = try Oid.parse(.sha1, &@as([40]u8, @splat('1')));
    {
        var tx = store.begin(gpa, null);
        defer tx.deinit(io);
        try tx.create("refs/heads/free", .{ .direct = one });
        try tx.create("refs/heads/held", .{ .direct = one });
        try tx.commit(io, null);
    }
    try tmp.dir.writeFile(io, .{ .sub_path = "refs/heads/held.lock", .data = "" });
    const plan = [_]shakedown.IoPlan.Entry{.{ .at = .{ .nth = .{ .call = .sleep, .n = 2 } }, .fault = .cancel, .times = 1 }};
    const faults = try shakedown.FaultIo.init(gpa, io, .{ .plan = &plan });
    defer faults.deinit();
    const waiting = faults.io();
    const two = try Oid.parse(.sha1, &@as([40]u8, @splat('2')));
    var tx = store.begin(gpa, null);
    defer tx.deinit(waiting);
    try tx.update("refs/heads/free", .{ .direct = two }, .any);
    try tx.update("refs/heads/held", .{ .direct = two }, .any);
    try expect.failure(error.Canceled, tx.commit(waiting, null));
    for ([_][]const u8{ "refs/heads/free", "refs/heads/held" }) |name| try expect.equal(@as(?Oid, one), try store.readOid(gpa, io, name));
}

test "a cancel at any step of a transaction whose locks are closed leaves no lock, and moves every ref, or none where it ends as canceled" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const Move = struct {
        const count = 6;
        one: Oid,
        two: Oid,
        /// Made for each run, so none starts from what another left.
        tmp: std.testing.TmpDir = undefined,
        store: refs.Store = undefined,

        fn change(m: *@This(), task_io: Io, new: Oid, expected: refs.Expected) !void {
            var tx = m.store.begin(std.testing.allocator, null);
            defer tx.deinit(task_io);
            for (0..count) |i| {
                var buffer: [64]u8 = undefined;
                try tx.update(try branchName(&buffer, i), .{ .direct = new }, expected);
            }
            const before = airlock_testing.openDescriptors();
            try tx.prepare(task_io);
            try std.testing.expect(airlock_testing.openDescriptors() <= before + held_descriptors);
            try tx.commit(task_io, null);
        }
        pub fn setUp(m: *@This(), _: *shakedown.FaultIo) !void {
            m.tmp = std.testing.tmpDir(.{ .iterate = true });
            errdefer m.tmp.cleanup();
            m.store = try .init(std.testing.allocator, .sha1, m.tmp.dir, m.tmp.dir, .{});
            errdefer m.store.deinit();
            try m.change(std.testing.io, m.one, .must_not_exist);
        }
        pub fn run(m: *@This(), task_io: Io) !void {
            try m.change(task_io, m.two, .{ .matches = m.one });
        }
        pub fn check(m: *@This(), task_io: Io, result: anyerror!void, injected: ?shakedown.Injected) !void {
            try io_mod.cancelKept(task_io, result, injected);
            try expect.equal(@as(usize, 0), try locksUnder(std.testing.allocator, std.testing.io, m.tmp.dir));
            const done = if (result) |_| true else |_| false;
            for (0..count) |i| {
                var buffer: [64]u8 = undefined;
                const found = (try m.store.readOid(std.testing.allocator, std.testing.io, try branchName(&buffer, i))) orelse return error.TestExpectedEqual;
                try std.testing.expect(found.eql(if (done) m.two else m.one));
            }
        }
        pub fn tearDown(m: *@This()) void {
            m.store.deinit();
            m.tmp.cleanup();
        }
    };
    var move: Move = .{ .one = try Oid.parse(.sha1, &@as([40]u8, @splat('1'))), .two = try Oid.parse(.sha1, &@as([40]u8, @splat('2'))) };
    try io_mod.everyCancel(gpa, io, &move);
}
