//! The stash against git's, in both directions.
//!
//! Every test runs in twin repositories built the same way by git with a
//! fixed date, so a stash commit made here and one made by `git stash` in
//! the other can be compared by name: the same name is the same bytes. What
//! git reads back — `stash list`, `stash show -p`, `stash apply` — is asked
//! of git, and what is left behind — `status --porcelain=v2`, the files
//! themselves — is compared with what git left in the other twin.

const std = @import("std");
const builtin = @import("builtin");
const airlock_testing = @import("airlock.testing");
const shakedown = @import("shakedown");
const expect = @import("shakedown").expect;
const ref_mod = @import("../names.zig").ref;
const suite = @import("../testing/helpers.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const testing = std.testing;

const testgit = @import("../testing/git.zig");
const stash = @import("stash.zig");
const object = @import("../object/object.zig");
const Oid = @import("../hash/hash.zig").Oid;
const Repository = @import("../repo/repo.zig").Repository;
const program = @import("../process.zig").program;
const testing_io = @import("../testing/io.zig");
const settle = @import("../testing/every_cancel.zig").settle;

const who: object.Signature = .{
    .name = "Fixture",
    .email = "fixture@example.com",
    .when_secs = 1_700_000_000,
    .offset_minutes = 0,
};

/// Where the twins keep their refs: every test runs in both formats.
const Format = enum {
    files,
    reftable,

    /// Both, where there is a git: `error.SkipZigTest` where there is none.
    fn all(gpa: Allocator, io: Io) ![]const Format {
        try testgit.requireGit(gpa, io);
        return &.{ .files, .reftable };
    }

    fn initArgs(f: Format) []const []const u8 {
        return switch (f) {
            .files => &.{},
            .reftable => &.{"--ref-format=reftable"},
        };
    }
};

const Twin = struct {
    git: testgit.Repo,
    relic: testgit.Repo,
    environ: std.process.Environ.Map,
    format: Format,

    fn create(gpa: Allocator, io: Io, format: Format) !*Twin {
        const t = try gpa.create(Twin);
        errdefer gpa.destroy(t);
        t.format = format;
        t.environ = try testgit.programEnviron(gpa);
        errdefer t.environ.deinit();
        try t.environ.put("GIT_AUTHOR_DATE", "@1700000000 +0000");
        try t.environ.put("GIT_COMMITTER_DATE", "@1700000000 +0000");
        t.git = try testgit.Repo.init(gpa, io, format.initArgs());
        errdefer t.git.deinit();
        t.relic = try testgit.Repo.init(gpa, io, format.initArgs());
        t.git.environ = &t.environ;
        t.relic.environ = &t.environ;
        return t;
    }

    /// The list of stashes the same in both: byte for byte in the files
    /// format, and in a reftable stack every entry's old and new value,
    /// who and message, as relic reads them, and what git shows.
    fn expectSameList(t: *Twin, gpa: Allocator, io: Io) !void {
        try t.expectSame(io, &.{ "stash", "list" });
        switch (t.format) {
            .files => try t.expectSameFile(io, ".git/logs/refs/stash"),
            .reftable => {
                var a = try Repository.open(gpa, io, t.git.dir, .{});
                defer a.deinit(io);
                var b = try Repository.open(gpa, io, t.relic.dir, .{});
                defer b.deinit(io);
                var by_git = try a.readLog(io, ref_mod.stash);
                defer by_git.deinit();
                var by_relic = try b.readLog(io, ref_mod.stash);
                defer by_relic.deinit();
                try expect.equal(by_git.entries.len, by_relic.entries.len);
                for (by_git.entries, by_relic.entries) |x, y| {
                    try testing.expect(x.old.eql(y.old));
                    try testing.expect(x.new.eql(y.new));
                    try testing.expectEqualStrings(x.who.name, y.who.name);
                    try testing.expectEqualStrings(x.who.email, y.who.email);
                    try expect.equal(x.who.when_secs, y.who.when_secs);
                    try testing.expectEqualStrings(x.message, y.message);
                }
            },
        }
    }

    /// No stash in the relic twin: no `refs/stash`, and no log of one.
    fn expectNoStash(t: *Twin, io: Io) !void {
        t.relic.report_failures = false;
        defer t.relic.report_failures = true;
        try expect.failure(error.GitFailed, t.relic.exec(io, &.{ "rev-parse", "-q", "--verify", "refs/stash" }));
        var captured = try t.relic.capture(io, &.{ "reflog", "exists", "refs/stash" });
        defer captured.deinit(t.relic.gpa);
        try testing.expect(captured.code != 0);
        try expect.failure(error.FileNotFound, t.relic.readFile(io, ".git/logs/refs/stash"));
    }

    fn destroy(t: *Twin, gpa: Allocator) void {
        t.git.deinit();
        t.relic.deinit();
        t.environ.deinit();
        t.* = undefined;
        gpa.destroy(t);
    }

    fn both(t: *Twin, io: Io, args: []const []const u8) !void {
        try t.git.exec(io, args);
        try t.relic.exec(io, args);
    }

    fn write(t: *Twin, io: Io, path: []const u8, bytes: []const u8) !void {
        try t.git.writeFile(io, path, bytes);
        try t.relic.writeFile(io, path, bytes);
    }

    fn remove(t: *Twin, io: Io, path: []const u8) !void {
        try t.git.dir.deleteFile(io, path);
        try t.relic.dir.deleteFile(io, path);
    }

    fn expectSame(t: *Twin, io: Io, args: []const []const u8) !void {
        const a = try t.git.run(io, args);
        defer t.git.gpa.free(a);
        const b = try t.relic.run(io, args);
        defer t.relic.gpa.free(b);
        testing.expectEqualStrings(a, b) catch |err| {
            std.debug.print("git {s} differs\n", .{args[0]});
            return err;
        };
    }

    fn expectSameFile(t: *Twin, io: Io, path: []const u8) !void {
        const a = t.git.readFile(io, path) catch |err| switch (err) {
            error.FileNotFound => {
                try expect.failure(error.FileNotFound, t.relic.readFile(io, path));
                return;
            },
            else => |e| return e,
        };
        defer t.git.gpa.free(a);
        const b = try t.relic.readFile(io, path);
        defer t.relic.gpa.free(b);
        try testing.expectEqualStrings(a, b);
    }

    /// The state both working trees and indexes are compared in: `HEAD`'s
    /// commit, and the mode and object of every index entry, each side's of
    /// a conflict, that is not that commit's.
    fn expectSameState(t: *Twin, io: Io, paths: []const []const u8) !void {
        try t.expectSame(io, &.{ "status", "--porcelain=v2", "--branch", "--untracked-files=all" });
        for (paths) |f| try t.expectSameFile(io, f);
    }

    fn open(t: *Twin, gpa: Allocator, io: Io) !Repository {
        return Repository.open(gpa, io, t.relic.dir, .{});
    }

    /// The history and the changes every test starts from, in twins still
    /// empty: both made copies of the one git builds for the test process.
    fn setUp(t: *Twin, io: Io) !void {
        const gpa = t.git.gpa;
        inline for (.{ &t.git, &t.relic }) |side| {
            var copy = switch (t.format) {
                inline else => |format| try testgit.Repo.copyOfKept(gpa, io, buildSetUp, .{format}),
            };
            copy.environ = &t.environ;
            side.deinit();
            side.* = copy;
        }
    }

    fn buildSetUp(kept: Allocator, format: Format) !testgit.Repo {
        const io = testing.io;
        const t = try Twin.create(kept, io, format);
        try t.build(io);
        t.relic.deinit();
        t.git.environ = null;
        return t.git;
    }

    /// A commit of three files, then a staged change, an unstaged change, a
    /// deletion, a new staged file and an untracked one.
    fn build(t: *Twin, io: Io) !void {
        try t.write(io, "a.txt", ten);
        try t.write(io, "b.txt", "bee\n");
        try t.write(io, "dir/c.txt", "sea\n");
        try t.write(io, ".gitignore", "*.log\nout/\n");
        try t.both(io, &.{ "add", "." });
        try t.both(io, &.{ "commit", "-q", "-m", "base\n\nwith a body" });
        try t.write(io, "a.txt", "1\n2, staged\n3\n4\n5\n6\n7\n8\n9\n10\n");
        try t.both(io, &.{ "add", "a.txt" });
        try t.write(io, "b.txt", "bee, unstaged\n");
        try t.remove(io, "dir/c.txt");
        try t.write(io, "new.txt", "new\n");
        try t.both(io, &.{ "add", "new.txt" });
        try t.write(io, "loose.txt", "untracked\n");
        try t.write(io, "build.log", "ignored\n");
        try t.write(io, "fresh/deep/x.txt", "untracked, deeper\n");
        try t.write(io, "out/o.txt", "ignored, in a directory\n");
    }
};

const ten = "1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n";

const files = [_][]const u8{ "a.txt", "b.txt", "dir/c.txt", "new.txt", "loose.txt", "build.log", "fresh/deep/x.txt", "out/o.txt" };

test "a stash pushed here is the stash git pushes, and git lists, shows and applies it" {
    const gpa = testing.allocator;
    const io = testing.io;
    for (try Format.all(gpa, io)) |format| {
        const Case = struct { args: []const []const u8, options: stash.PushOptions };
        const cases = [_]Case{
            .{ .args = &.{ "stash", "push", "-q" }, .options = .{ .who = who, .grants = .none } },
            .{ .args = &.{ "stash", "push", "-q", "-u" }, .options = .{ .who = who, .untracked = .include, .grants = .none } },
            .{ .args = &.{ "stash", "push", "-q", "-a" }, .options = .{ .who = who, .untracked = .all, .grants = .none } },
            .{ .args = &.{ "stash", "push", "-q", "--keep-index", "-m", "kept" }, .options = .{ .who = who, .keep_index = true, .message = "kept", .grants = .none } },
            .{ .args = &.{ "stash", "push", "-q", "--", "b.txt", "dir" }, .options = .{ .who = who, .paths = &.{ "b.txt", "dir" }, .grants = .none } },
            .{ .args = &.{ "stash", "push", "-q", "-u", "--", "a.txt", "loose.txt" }, .options = .{ .who = who, .untracked = .include, .paths = &.{ "a.txt", "loose.txt" }, .grants = .none } },
            .{ .args = &.{ "stash", "push", "-q", "--keep-index", "--", "a.txt", "b.txt", "new.txt" }, .options = .{ .who = who, .keep_index = true, .paths = &.{ "a.txt", "b.txt", "new.txt" }, .grants = .none } },
        };
        for (cases) |case| {
            var twin = try Twin.create(gpa, io, format);
            defer twin.destroy(gpa);
            try twin.setUp(io);

            try twin.git.exec(io, case.args);
            {
                var repo = try twin.open(gpa, io);
                defer repo.deinit(io);
                const made = try stash.push(io, &repo, case.options);
                try testing.expect(made != null);
            }

            // The same commits, so the same bytes, and the same list.
            try twin.expectSame(io, &.{ "rev-parse", "stash", "stash^1", "stash^2" });
            try twin.expectSame(io, &.{ "log", "-g", "--format=%H %gs", "refs/stash" });
            try twin.expectSame(io, &.{ "stash", "list" });
            try twin.expectSame(io, &.{ "stash", "show", "-p", "--include-untracked" });
            try twin.expectSameList(gpa, io);
            // And the working tree and index left behind.
            try twin.expectSameState(io, &files);

            // git brings back what was stashed here.
            try twin.both(io, &.{ "reset", "-q", "--hard" });
            try twin.both(io, &.{ "clean", "-q", "-fdx" });
            try twin.both(io, &.{ "stash", "pop", "-q", "--index" });
            try twin.expectSameState(io, &files);
        }
    }
}

test "nothing to stash is no stash" {
    const gpa = testing.allocator;
    const io = testing.io;
    for (try Format.all(gpa, io)) |format| {
        var fixture = try testgit.Repo.init(gpa, io, format.initArgs());
        defer fixture.deinit();
        try fixture.writeFile(io, "a.txt", "a\n");
        try fixture.exec(io, &.{ "add", "." });
        try fixture.exec(io, &.{ "commit", "-q", "-m", "a" });
        try fixture.writeFile(io, "loose.txt", "untracked\n");
        var repo = try Repository.open(gpa, io, fixture.dir, .{});
        defer repo.deinit(io);
        try testing.expect((try stash.push(io, &repo, .{ .who = who, .grants = .none })) == null);
        var refusal: stash.Refusal = .{};
        try expect.failure(error.PathspecUnmatched, stash.push(io, &repo, .{ .who = who, .paths = &.{"missing"}, .refusal = &refusal, .grants = .none }));
        try testing.expectEqualStrings("missing", refusal.path());
    }
}

test "git's stash is applied and popped here as git applies and pops it" {
    const gpa = testing.allocator;
    const io = testing.io;
    for (try Format.all(gpa, io)) |format| {
        for ([_]bool{ false, true }) |with_index| {
            var twin = try Twin.create(gpa, io, format);
            defer twin.destroy(gpa);
            try twin.setUp(io);
            try twin.both(io, &.{ "stash", "push", "-q", "-u" });
            // Something moves on meanwhile: a new commit touching another line,
            // and an unrelated file with changes of its own.
            try twin.write(io, "a.txt", "1\n2\n3\n4\n5\n6\n7\n8\n9\n10, committed\n");
            try twin.both(io, &.{ "commit", "-q", "-am", "moved on" });
            try twin.write(io, ".gitignore", "*.log\nout/\n# edited\n");

            if (with_index)
                try twin.git.exec(io, &.{ "stash", "apply", "-q", "--index" })
            else
                try twin.git.exec(io, &.{ "stash", "apply", "-q" });
            {
                var repo = try twin.open(gpa, io);
                defer repo.deinit(io);
                var applied = try stash.apply(io, &repo, 0, .{ .who = who, .index = with_index, .grants = .none });
                defer applied.deinit();
                try testing.expect(applied.isClean());
                try expect.equal(with_index, applied.index_restored);
            }
            try twin.expectSameState(io, &(files ++ [_][]const u8{".gitignore"}));
            try twin.expectSame(io, &.{"diff"});
            try twin.expectSame(io, &.{ "diff", "--cached" });
            try twin.expectSame(io, &.{ "stash", "list" });

            // Pop drops it, on a clean tree.
            try twin.both(io, &.{ "reset", "-q", "--hard" });
            try twin.both(io, &.{ "clean", "-q", "-fdx" });
            try twin.git.exec(io, &.{ "stash", "pop", "-q" });
            {
                var repo = try twin.open(gpa, io);
                defer repo.deinit(io);
                var popped = try stash.pop(io, &repo, 0, .{ .who = who, .grants = .none });
                defer popped.deinit();
                try testing.expect(popped.dropped);
            }
            try twin.expectSameState(io, &files);
            try twin.expectSame(io, &.{ "stash", "list" });
            try twin.expectNoStash(io);
        }
    }
}

test "an index git cannot restore as a patch is not restored here either" {
    const gpa = testing.allocator;
    const io = testing.io;
    for (try Format.all(gpa, io)) |format| {
        var twin = try Twin.create(gpa, io, format);
        defer twin.destroy(gpa);
        try twin.setUp(io);
        try twin.both(io, &.{ "stash", "push", "-q" });
        // Line five is context for the staged change to line two: the tree
        // merge would take both, the patch git applies cannot.
        try twin.write(io, "a.txt", "1\n2\n3\n4\n5, committed\n6\n7\n8\n9\n10\n");
        try twin.both(io, &.{ "commit", "-q", "-am", "near" });

        twin.git.report_failures = false;
        try expect.failure(error.GitFailed, twin.git.exec(io, &.{ "stash", "apply", "-q", "--index" }));
        var repo = try twin.open(gpa, io);
        defer repo.deinit(io);
        try expect.failure(error.IndexConflict, stash.apply(io, &repo, 0, .{ .who = who, .index = true, .grants = .none }));
        try twin.expectSameState(io, &files);

        // Without the index, both merge it.
        try twin.git.exec(io, &.{ "stash", "apply", "-q" });
        var applied = try stash.apply(io, &repo, 0, .{ .who = who, .grants = .none });
        defer applied.deinit();
        try twin.expectSameState(io, &files);
    }
}

test "a conflicting stash leaves git's stages and markers, and pop keeps it" {
    const gpa = testing.allocator;
    const io = testing.io;
    for (try Format.all(gpa, io)) |format| {
        var twin = try Twin.create(gpa, io, format);
        defer twin.destroy(gpa);
        try twin.setUp(io);
        try twin.both(io, &.{ "stash", "push", "-q" });
        try twin.write(io, "a.txt", "1\n2, committed\n3\n4\n5\n6\n7\n8\n9\n10\n");
        try twin.write(io, "b.txt", "bee, committed\n");
        try twin.both(io, &.{ "commit", "-q", "-am", "the same lines" });

        twin.git.report_failures = false;
        try expect.failure(error.GitFailed, twin.git.exec(io, &.{ "stash", "pop", "-q" }));
        {
            var repo = try twin.open(gpa, io);
            defer repo.deinit(io);
            var popped = try stash.pop(io, &repo, 0, .{ .who = who, .grants = .none });
            defer popped.deinit();
            try testing.expect(!popped.dropped);
            try expect.equal(@as(usize, 2), popped.conflicts.len);
            try testing.expectEqualStrings("a.txt", popped.conflicts[0]);
        }
        try twin.expectSameState(io, &files);
        try twin.expectSame(io, &.{ "stash", "list" });
    }
}

test "a stash whose directory rename splits stays, unclean with nothing conflicted, as git's does" {
    const gpa = testing.allocator;
    const io = testing.io;
    for (try Format.all(gpa, io)) |format| {
        var twin = try Twin.create(gpa, io, format);
        defer twin.destroy(gpa);
        try twin.write(io, "dir/a", "a\n");
        try twin.write(io, "dir/b", "b\n");
        try twin.both(io, &.{ "add", "." });
        try twin.both(io, &.{ "commit", "-q", "-m", "base" });
        try twin.remove(io, "dir/a");
        try twin.remove(io, "dir/b");
        try twin.write(io, "x/a", "a\n");
        try twin.write(io, "y/b", "b\n");
        try twin.both(io, &.{ "add", "-A" });
        try twin.both(io, &.{ "stash", "push", "-q" });
        try twin.write(io, "dir/c", "c\n");
        try twin.both(io, &.{ "add", "." });
        try twin.both(io, &.{ "commit", "-q", "-m", "adds" });

        twin.git.report_failures = false;
        try expect.failure(error.GitFailed, twin.git.exec(io, &.{ "stash", "pop", "-q" }));
        {
            var repo = try twin.open(gpa, io);
            defer repo.deinit(io);
            var popped = try stash.pop(io, &repo, 0, .{ .who = who, .grants = .none });
            defer popped.deinit();
            try testing.expect(!popped.dropped);
            try testing.expect(!popped.isClean());
            try expect.equal(@as(usize, 0), popped.conflicts.len);
        }
        try twin.expectSameState(io, &.{ "dir/a", "dir/b", "dir/c", "x/a", "y/b" });
        try twin.expectSame(io, &.{ "stash", "list" });
    }
}

test "a stash that would overwrite local changes or untracked files is refused and nothing moves" {
    const gpa = testing.allocator;
    const io = testing.io;
    for (try Format.all(gpa, io)) |format| {
        var twin = try Twin.create(gpa, io, format);
        defer twin.destroy(gpa);
        try twin.setUp(io);
        // Without the untracked files: git puts those back even when its merge
        // refuses, and here a refusal touches nothing.
        try twin.both(io, &.{ "stash", "push", "-q" });

        twin.git.report_failures = false;
        try twin.write(io, "b.txt", "bee, local\n");
        try expect.failure(error.GitFailed, twin.git.exec(io, &.{ "stash", "apply", "-q" }));
        var repo = try twin.open(gpa, io);
        defer repo.deinit(io);
        var refusal: stash.Refusal = .{};
        try expect.failure(error.LocalChangesWouldBeOverwritten, stash.apply(io, &repo, 0, .{ .who = who, .refusal = &refusal, .grants = .none }));
        try testing.expectEqualStrings("b.txt", refusal.path());
        try twin.expectSameState(io, &files);

        try twin.both(io, &.{ "checkout", "b.txt" });
        try twin.write(io, "new.txt", "in the way\n");
        try expect.failure(error.UntrackedWouldBeOverwritten, stash.apply(io, &repo, 0, .{ .who = who, .refusal = &refusal, .grants = .none }));
        try testing.expectEqualStrings("new.txt", refusal.path());
        const kept = try twin.relic.readFile(io, "new.txt");
        defer gpa.free(kept);
        try testing.expectEqualStrings("in the way\n", kept);
    }
}

test "an ignored file where a stash puts an untracked one back is refused and kept, as git keeps it" {
    const gpa = testing.allocator;
    const io = testing.io;
    var twin = try Twin.create(gpa, io, .files);
    defer twin.destroy(gpa);
    try twin.write(io, "a.txt", "one\n");
    try twin.both(io, &.{ "add", "-A" });
    try twin.both(io, &.{ "commit", "-q", "-m", "base" });
    try twin.write(io, "loose.txt", "stashed\n");
    try twin.both(io, &.{ "stash", "push", "-q", "-u" });
    try twin.write(io, ".git/info/exclude", "loose.txt\n");
    try twin.write(io, "loose.txt", "mine\n");

    twin.git.report_failures = false;
    try expect.failure(error.GitFailed, twin.git.exec(io, &.{ "stash", "apply", "-q" }));
    var repo = try twin.open(gpa, io);
    defer repo.deinit(io);
    var refusal: stash.Refusal = .{};
    try expect.failure(error.UntrackedWouldBeOverwritten, stash.apply(io, &repo, 0, .{ .who = who, .refusal = &refusal, .grants = .none }));
    try testing.expectEqualStrings("loose.txt", refusal.path());
    try twin.expectSameState(io, &.{ "a.txt", "loose.txt" });
}

test "dropping and clearing leave git's list" {
    const gpa = testing.allocator;
    const io = testing.io;
    for (try Format.all(gpa, io)) |format| {
        var twin = try Twin.create(gpa, io, format);
        defer twin.destroy(gpa);
        try twin.setUp(io);
        try twin.both(io, &.{ "stash", "push", "-q", "-m", "first" });
        try twin.write(io, "b.txt", "second\n");
        try twin.both(io, &.{ "stash", "push", "-q", "-m", "second" });
        try twin.write(io, "b.txt", "third\n");
        try twin.both(io, &.{ "stash", "push", "-q", "-m", "third" });

        var repo = try twin.open(gpa, io);
        defer repo.deinit(io);
        {
            var l = try stash.list(io, &repo);
            defer l.deinit();
            try expect.equal(@as(usize, 3), l.entries.len);
            try testing.expectEqualStrings("On main: third", l.entries[0].message);
        }

        {
            var changes = try stash.show(io, &repo, 1, .{});
            defer changes.deinit();
            var names: std.ArrayList(u8) = .empty;
            defer names.deinit(gpa);
            for (changes.items) |c| {
                try names.append(gpa, c.letter());
                try names.append(gpa, '\t');
                try names.appendSlice(gpa, c.path());
                try names.append(gpa, '\n');
            }
            const shown = try twin.git.run(io, &.{ "stash", "show", "--name-status", "stash@{1}" });
            defer gpa.free(shown);
            try testing.expectEqualStrings(shown, names.items);
        }

        try twin.git.exec(io, &.{ "stash", "drop", "-q", "stash@{1}" });
        _ = try stash.drop(io, &repo, 1, .{ .hooks = null });
        try twin.expectSameList(gpa, io);
        try twin.expectSame(io, &.{ "stash", "list" });
        try twin.expectSame(io, &.{ "rev-parse", "stash" });

        try twin.git.exec(io, &.{ "stash", "drop", "-q" });
        _ = try stash.drop(io, &repo, 0, .{ .hooks = null });
        try twin.expectSameList(gpa, io);
        try twin.expectSame(io, &.{ "rev-parse", "stash" });

        try twin.git.exec(io, &.{ "stash", "clear" });
        try stash.clear(io, &repo, .{ .hooks = null });
        try twin.expectSame(io, &.{ "stash", "list" });
        try twin.expectNoStash(io);
        try expect.failure(error.NoSuchStash, stash.drop(io, &repo, 0, .{ .hooks = null }));
    }
}

/// Another process's `git stash store` of `commit`, once, as the list is
/// opened the `at`th time.
const Pushed = shakedown.Layer(struct { repo: *Repository, commit: Oid, at: usize, opened: usize = 0, failure: ?anyerror = null }, .{ .dirOpenFile = pushOnOpen });

fn pushOnOpen(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, options: Io.Dir.OpenFileOptions) Io.File.OpenError!Io.File {
    const l = Pushed.of(userdata);
    if (std.mem.endsWith(u8, path, "logs/refs/stash")) {
        l.state.opened += 1;
        if (l.state.opened == l.state.at) stash.store(l.base, l.state.repo, l.state.commit, .{ .who = who, .hooks = null }) catch |err| {
            l.state.failure = err;
        };
    }
    return l.base.vtable.dirOpenFile(l.base.userdata, dir, path, options);
}

test "a pop and a drop take out the stash they were asked for, whatever was pushed meanwhile" {
    const gpa = testing.allocator;
    const io = testing.io;
    try testgit.requireGit(gpa, io);
    for ([_]bool{ true, false }) |popping| {
        var twin = try Twin.create(gpa, io, .files);
        defer twin.destroy(gpa);
        try twin.setUp(io);
        var other = try twin.open(gpa, io);
        defer other.deinit(io);
        const theirs = (try stash.create(io, &other, .{ .who = who, .message = "theirs", .grants = .none })).?;
        const ours = (try stash.push(io, &other, .{ .who = who, .message = "ours", .grants = .none })).?;
        try testing.expect(!ours.eql(theirs));

        // The list is read, and then read again to take the entry out.
        var pushed: Pushed = .init(io, .{ .repo = &other, .commit = theirs, .at = 2 });
        const watched = pushed.io();
        var repo = try twin.open(gpa, watched);
        defer repo.deinit(watched);
        if (popping) {
            var popped = try stash.pop(watched, &repo, 0, .{ .who = who, .grants = .none });
            defer popped.deinit();
            try testing.expect(popped.dropped);
        } else try testing.expect((try stash.drop(watched, &repo, 0, .{ .hooks = null })).eql(ours));
        try testing.expect(pushed.state.opened >= 2);
        if (pushed.state.failure) |err| return err;

        var left = try stash.list(io, &other);
        defer left.deinit();
        try expect.equal(@as(usize, 1), left.entries.len);
        try testing.expect(left.entries[0].commit.eql(theirs));
        const named = try twin.relic.line(io, &.{ "rev-parse", "refs/stash" });
        defer gpa.free(named);
        try testing.expect((try Oid.parse(.sha1, named)).eql(theirs));
    }
}

test "the only stash dropped, canceled at any step, goes with the ref that names it, or stays whole" {
    const Drop = struct {
        fixture: *testgit.Repo,
        copy: ?testgit.Repo = null,

        pub fn setUp(d: *@This(), _: *shakedown.FaultIo) !void {
            d.copy = try testgit.Repo.copyOfUnrefreshed(testing.allocator, testing.io, d.fixture);
            try settle(testing.io, &d.copy.?);
        }
        pub fn tearDown(d: *@This()) void {
            if (d.copy) |*copy| copy.deinit();
            d.copy = null;
        }
        pub fn run(d: *@This(), io: Io) !void {
            var repo = try Repository.open(testing.allocator, io, d.copy.?.dir, .{});
            defer repo.deinit(io);
            _ = try stash.drop(io, &repo, 0, .{ .hooks = null });
        }
        pub fn check(d: *@This(), run_io: Io, result: anyerror!void, injected: ?shakedown.Injected) !void {
            const io = testing.io;
            try testing_io.cancelKept(run_io, result, injected);
            var repo = try Repository.open(testing.allocator, io, d.copy.?.dir, .{});
            defer repo.deinit(io);
            const named = try repo.refStore().readOid(testing.allocator, io, "refs/stash") != null;
            var listed = try stash.list(io, &repo);
            defer listed.deinit();
            try expect.equal(@as(usize, if (named) 1 else 0), listed.entries.len);
            if (result) |_| try testing.expect(!named) else |_| {}
        }
    };
    try testgit.eachRefFormat(struct {
        fn f(format: testgit.RefFormat) !void {
            const gpa = testing.allocator;
            const io = testing.io;
            var fixture = try testgit.Repo.init(gpa, io, format.initArgs());
            defer fixture.deinit();
            try fixture.writeFile(io, "a", "one\n");
            try fixture.exec(io, &.{ "add", "a" });
            try fixture.exec(io, &.{ "commit", "-q", "-m", "one" });
            try fixture.writeFile(io, "a", "two\n");
            try fixture.exec(io, &.{ "stash", "push", "-q" });
            var drop: Drop = .{ .fixture = &fixture };
            try testing_io.everyCancel(gpa, io, &drop);
        }
    }.f);
}

test "stashes pushed and dropped here are git's list: two pushes keep both, the oldest, the newest and the last dropped" {
    const gpa = testing.allocator;
    const io = testing.io;
    for (try Format.all(gpa, io)) |format| {
        var twin = try Twin.create(gpa, io, format);
        defer twin.destroy(gpa);
        try twin.setUp(io);
        var repo = try twin.open(gpa, io);
        defer repo.deinit(io);
        for ([_][]const u8{ "first", "second", "third" }, 0..) |message, i| {
            if (i != 0) try twin.write(io, "b.txt", message);
            try twin.git.exec(io, &.{ "stash", "push", "-q", "-m", message });
            _ = (try stash.push(io, &repo, .{ .who = who, .message = message, .grants = .none })).?;
        }
        try twin.expectSame(io, &.{ "rev-parse", "stash@{0}", "stash@{1}", "stash@{2}" });
        try twin.expectSameList(gpa, io);

        // The oldest: the one after it takes the place of the first.
        try twin.git.exec(io, &.{ "stash", "drop", "-q", "stash@{2}" });
        _ = try stash.drop(io, &repo, 2, .{ .hooks = null });
        try twin.expectSameList(gpa, io);
        try twin.expectSame(io, &.{ "rev-parse", "stash" });

        // The newest: `refs/stash` moves back to the one before.
        try twin.git.exec(io, &.{ "stash", "drop", "-q" });
        _ = try stash.drop(io, &repo, 0, .{ .hooks = null });
        try twin.expectSameList(gpa, io);
        try twin.expectSame(io, &.{ "rev-parse", "stash" });

        // The last takes the ref and its log with it.
        try twin.git.exec(io, &.{ "stash", "drop", "-q" });
        _ = try stash.drop(io, &repo, 0, .{ .hooks = null });
        try twin.expectSame(io, &.{ "stash", "list" });
        try twin.expectNoStash(io);
        var l = try stash.list(io, &repo);
        defer l.deinit();
        try expect.equal(@as(usize, 0), l.entries.len);
    }
}

test "a stash goes through the clean and smudge filters as git's does" {
    const gpa = testing.allocator;
    const io = testing.io;
    for (try Format.all(gpa, io)) |format| {
        const clean = try testgit.fixtureCommand(gpa, suite.path(.process_fixture), "upper");
        defer gpa.free(clean);
        const smudge = try testgit.fixtureCommand(gpa, suite.path(.process_fixture), "lower");
        defer gpa.free(smudge);
        var twin = try Twin.create(gpa, io, format);
        defer twin.destroy(gpa);
        inline for (.{ &twin.git, &twin.relic }) |r| {
            try r.setConfig(io, "filter.up.clean", clean);
            try r.setConfig(io, "filter.up.smudge", smudge);
            try r.setConfig(io, "filter.up.required", "true");
        }
        try twin.write(io, ".gitattributes", "*.up filter=up\n");
        try twin.write(io, "a.up", "hello\n");
        try twin.both(io, &.{ "add", "." });
        try twin.both(io, &.{ "commit", "-q", "-m", "filtered" });
        try twin.write(io, "a.up", "hello, changed\n");
        try twin.write(io, "b.up", "new and untracked\n");

        try twin.git.exec(io, &.{ "stash", "push", "-q", "-u" });
        var repo = try twin.open(gpa, io);
        defer repo.deinit(io);
        var drivers = try repo.loadFilters(io, .{});
        defer drivers.deinit(io);
        const programs: program.Programs = .{ .environ = &twin.environ };
        // Without the permission to run the required filter, nothing is stashed.
        try expect.failure(error.UnsupportedAttribute, stash.push(io, &repo, .{ .who = who, .untracked = .include, .grants = .none }));
        _ = try stash.push(io, &repo, .{ .who = who, .untracked = .include, .grants = .{ .programs = programs, .hooks = null, .filters = .{ .drivers = &drivers } } });
        try twin.expectSame(io, &.{ "rev-parse", "stash", "stash^2", "stash^3" });
        try twin.expectSameState(io, &.{ "a.up", "b.up" });

        try twin.git.exec(io, &.{ "stash", "pop", "-q" });
        var popped = try stash.pop(io, &repo, 0, .{ .who = who, .grants = .{ .programs = programs, .hooks = null, .filters = .{ .drivers = &drivers } } });
        defer popped.deinit();
        try twin.expectSameState(io, &.{ "a.up", "b.up" });
    }
}

test "a stash in a sparse checkout leaves what is outside the patterns off the disk, as git's does" {
    const gpa = testing.allocator;
    const io = testing.io;
    for (try Format.all(gpa, io)) |format| {
        for ([_][]const u8{ "--no-sparse-index", "--sparse-index" }) |kind| {
            var twin = try Twin.create(gpa, io, format);
            defer twin.destroy(gpa);
            try twin.write(io, "a.txt", ten);
            try twin.write(io, "dir/c.txt", "sea\n");
            try twin.write(io, "out/x.txt", "x\n");
            try twin.write(io, "out/deep/y.txt", "y\n");
            try twin.both(io, &.{ "add", "." });
            try twin.both(io, &.{ "commit", "-q", "-m", "base" });
            try twin.both(io, &.{ "sparse-checkout", "set", "--cone", kind, "dir" });
            var repo = try twin.open(gpa, io);
            defer repo.deinit(io);

            // Nothing differs, so there is nothing to put aside.
            try testing.expect((try stash.push(io, &repo, .{ .who = who, .grants = .none })) == null);
            try testing.expect((try stash.createAutostash(io, &repo, .{ .ref = .merge_autostash }, .{ .who = who, .grants = .none })) == null);

            try twin.write(io, "dir/c.txt", "sea, changed\n");
            try twin.git.exec(io, &.{ "stash", "push", "-q" });
            _ = (try stash.push(io, &repo, .{ .who = who, .grants = .none })).?;
            try twin.expectSame(io, &.{ "rev-parse", "stash", "stash^2", "stash^{tree}" });
            try twin.expectSame(io, &.{ "ls-files", "-t" });
            try twin.expectSameState(io, &.{ "dir/c.txt", "out/x.txt", "out/deep/y.txt" });
            try twin.git.exec(io, &.{ "stash", "pop", "-q" });
            var popped = try stash.pop(io, &repo, 0, .{ .who = who, .grants = .none });
            defer popped.deinit();
            try twin.expectSame(io, &.{ "ls-files", "-t" });
            try twin.expectSameState(io, &.{ "dir/c.txt", "out/x.txt", "out/deep/y.txt" });

            // What is staged outside the patterns is stashed, and with
            // `--keep-index` comes onto the disk. git leaves it off with a
            // sparse index, and cannot pop the stash then: relic's is held
            // to what git does with a full one. It is staged there, since
            // `update-index` leaves a sparse directory beside its file.
            const blob = try twin.git.line(io, &.{ "rev-parse", ":a.txt" });
            defer gpa.free(blob);
            const info = try gpa.print("100644,{s},out/x.txt", .{blob});
            defer gpa.free(info);
            try twin.both(io, &.{ "sparse-checkout", "reapply", "--no-sparse-index" });
            try twin.both(io, &.{ "update-index", "--cacheinfo", info });
            try twin.both(io, &.{ "update-index", "--skip-worktree", "out/x.txt" });
            try twin.relic.exec(io, &.{ "sparse-checkout", "reapply", kind });
            try twin.git.exec(io, &.{ "stash", "push", "-q", "--keep-index" });
            _ = (try stash.push(io, &repo, .{ .who = who, .keep_index = true, .grants = .none })).?;
            try twin.expectSame(io, &.{ "rev-parse", "stash", "stash^2" });
            try twin.expectSame(io, &.{ "ls-files", "-t" });
            try twin.expectSameState(io, &.{ "dir/c.txt", "out/x.txt", "out/deep/y.txt" });
        }
    }
}

test "a stash records the file on the disk where only the index differs from HEAD, as git's does" {
    const gpa = testing.allocator;
    const io = testing.io;
    for (try Format.all(gpa, io)) |format| {
        for ([_]stash.Untracked{ .none, .include }) |untracked| {
            var twin = try Twin.create(gpa, io, format);
            defer twin.destroy(gpa);
            try twin.write(io, "a.txt", ten);
            try twin.write(io, "b.txt", "bee\n");
            try twin.both(io, &.{ "add", "." });
            try twin.both(io, &.{ "commit", "-q", "-m", "base" });
            // Staged, then taken back in the file; and, without the
            // untracked files, a file no longer tracked and still there.
            try twin.write(io, "a.txt", "staged\n");
            try twin.both(io, &.{ "add", "a.txt" });
            try twin.write(io, "a.txt", ten);
            if (untracked == .none) try twin.both(io, &.{ "rm", "-q", "--cached", "b.txt" });

            var repo = try twin.open(gpa, io);
            defer repo.deinit(io);
            try twin.git.exec(io, if (untracked == .none) &.{ "stash", "push", "-q" } else &.{ "stash", "push", "-q", "-u" });
            _ = (try stash.push(io, &repo, .{ .who = who, .untracked = untracked, .grants = .none })).?;
            try twin.expectSame(io, &.{ "rev-parse", "stash", "stash^2", "stash^{tree}" });
            try twin.expectSameState(io, &.{ "a.txt", "b.txt" });
            try twin.git.exec(io, &.{ "stash", "pop", "-q" });
            var popped = try stash.pop(io, &repo, 0, .{ .who = who, .grants = .none });
            defer popped.deinit();
            try testing.expect(popped.dropped);
            try twin.expectSameState(io, &.{ "a.txt", "b.txt" });
            const kept = try twin.relic.readFile(io, "b.txt");
            defer gpa.free(kept);
            try testing.expectEqualStrings("bee\n", kept);
        }
    }
}

test "a stash keeps a file staged as new whose file is gone, as git's does, and brings it back" {
    const gpa = testing.allocator;
    const io = testing.io;
    const Gone = enum { alone, changed_beside, in_directory, over_file, empty_directory_there, file_above };
    for (try Format.all(gpa, io)) |format| for (std.enums.values(Gone)) |gone| for ([_]bool{ false, true }) |with_index| {
        errdefer std.debug.print("{t} --index {}\n", .{ gone, with_index });
        var twin = try Twin.create(gpa, io, format);
        defer twin.destroy(gpa);
        try twin.write(io, "a", "one\n");
        try twin.write(io, "b", "one\n");
        try twin.both(io, &.{ "add", "." });
        try twin.both(io, &.{ "commit", "-q", "-m", "base" });
        const path = switch (gone) {
            .alone, .changed_beside, .empty_directory_there => "n",
            .in_directory, .file_above => "d/n",
            .over_file => "a/n",
        };
        if (gone == .over_file) try twin.both(io, &.{ "rm", "-q", "a" });
        try twin.write(io, path, "new\n");
        try twin.both(io, &.{ "add", path });
        try twin.remove(io, path);
        for ([_]*testgit.Repo{ &twin.git, &twin.relic }) |r| switch (gone) {
            .alone, .in_directory, .over_file => {},
            .changed_beside => try r.writeFile(io, "b", "two\n"),
            .empty_directory_there => try r.dir.createDir(io, "n", .default_dir),
            .file_above => {
                try r.dir.deleteDir(io, "d");
                try r.writeFile(io, "d", "untracked\n");
            },
        };
        var repo = try twin.open(gpa, io);
        defer repo.deinit(io);
        try twin.git.exec(io, &.{ "stash", "push", "-q" });
        _ = (try stash.push(io, &repo, .{ .who = who, .grants = .none })).?;
        try twin.expectSame(io, &.{ "rev-parse", "stash", "stash^2", "stash^{tree}" });
        if (gone == .file_above) continue;
        const paths = [_][]const u8{ "b", path };
        try twin.expectSameState(io, paths[0..1]);
        try twin.git.exec(io, if (with_index) &.{ "stash", "pop", "-q", "--index" } else &.{ "stash", "pop", "-q" });
        var popped = try stash.pop(io, &repo, 0, .{ .who = who, .index = with_index, .grants = .none });
        defer popped.deinit();
        try twin.expectSameState(io, &paths);
        const back = try twin.relic.readFile(io, path);
        defer gpa.free(back);
        try testing.expectEqualStrings("new\n", back);
    };
}

test "a stash takes a file standing where a directory of a file staged as new was, and not both" {
    const gpa = testing.allocator;
    const io = testing.io;
    var twin = try Twin.create(gpa, io, .files);
    defer twin.destroy(gpa);
    try twin.write(io, "a", "one\n");
    try twin.both(io, &.{ "add", "." });
    try twin.both(io, &.{ "commit", "-q", "-m", "base" });
    try twin.both(io, &.{ "rm", "-q", "a" });
    try twin.write(io, "a/n", "new\n");
    try twin.both(io, &.{ "add", "a" });
    const git = &twin.relic;
    try git.dir.deleteTree(io, "a");
    try git.writeFile(io, "a", "a file again\n");
    var repo = try twin.open(gpa, io);
    defer repo.deinit(io);
    _ = (try stash.push(io, &repo, .{ .who = who, .grants = .none })).?;
    try git.exec(io, &.{ "fsck", "--no-progress" });
    for ([_][2][]const u8{ .{ "stash", "a\n" }, .{ "stash^2", "a/n\n" } }) |each| {
        const names = try git.run(io, &.{ "ls-tree", "-r", "--name-only", each[0] });
        defer gpa.free(names);
        try testing.expectEqualStrings(each[1], names);
    }
}

test "a stash that does not hold what stands where a file goes back is refused before anything changes" {
    const gpa = testing.allocator;
    const io = testing.io;
    const Case = struct { gone: []const u8, made: []const u8 };
    for (try Format.all(gpa, io)) |format| {
        for ([_]Case{
            .{ .gone = "b.txt", .made = "b.txt/mine" },
            .{ .gone = "dir/c.txt", .made = "dir" },
        }) |case| {
            errdefer std.debug.print("{s} in the way\n", .{case.made});
            var twin = try Twin.create(gpa, io, format);
            defer twin.destroy(gpa);
            try twin.write(io, "b.txt", "bee\n");
            try twin.write(io, "dir/c.txt", "sea\n");
            try twin.both(io, &.{ "add", "." });
            try twin.both(io, &.{ "commit", "-q", "-m", "base" });
            for ([_]*testgit.Repo{ &twin.git, &twin.relic }) |r| {
                try r.dir.deleteFile(io, case.gone);
                if (std.mem.eql(u8, case.made, "dir")) try r.dir.deleteDir(io, "dir");
            }
            try twin.write(io, case.made, "mine\n");

            var repo = try twin.open(gpa, io);
            defer repo.deinit(io);
            var refusal: stash.Refusal = .{};
            try expect.failure(error.UntrackedWouldBeOverwritten, stash.push(io, &repo, .{ .who = who, .refusal = &refusal, .grants = .none }));
            try testing.expectEqualStrings(case.made, refusal.path());
            try expect.failure(error.UntrackedWouldBeOverwritten, stash.createAutostash(io, &repo, .{ .ref = .merge_autostash }, .{ .who = who, .grants = .none }));
            try twin.expectNoStash(io);
            try expect.failure(error.FileNotFound, twin.relic.readFile(io, ".git/MERGE_AUTOSTASH"));
            try twin.expectSameState(io, &.{case.made});

            // Asked to take it, the stash is git's.
            try twin.git.exec(io, &.{ "stash", "push", "-q", "-u" });
            _ = (try stash.push(io, &repo, .{ .who = who, .untracked = .include, .grants = .none })).?;
            try twin.expectSame(io, &.{ "rev-parse", "stash", "stash^3", "stash^{tree}" });
            try twin.expectSameState(io, &.{ "b.txt", "dir/c.txt" });
        }
    }
}

test "a stash is merged under the attributes and settings git's stash reads" {
    const gpa = testing.allocator;
    const io = testing.io;
    const Case = struct { attributes: []const u8 = "", key: []const u8 = "merge.conflictStyle", value: []const u8 = "merge", clean: bool = false };
    const cases = [_]Case{
        .{ .value = "diff3" },
        .{ .value = "zdiff3" },
        .{ .attributes = "log merge=union\n", .clean = true },
        .{ .attributes = "log -merge\n" },
        .{ .attributes = "log conflict-marker-size=12\n" },
        .{ .key = "merge.default", .value = "union", .clean = true },
        .{ .key = "diff.algorithm", .value = "patience" },
    };
    for (try Format.all(gpa, io)) |format| {
        for (cases) |case| {
            errdefer std.debug.print("{s}={s} {s}\n", .{ case.key, case.value, case.attributes });
            var twin = try Twin.create(gpa, io, format);
            defer twin.destroy(gpa);
            try twin.write(io, "log", "1\n2\n3\n");
            try twin.write(io, ".gitattributes", case.attributes);
            try twin.both(io, &.{ "add", "." });
            try twin.both(io, &.{ "commit", "-q", "-m", "base" });
            try twin.both(io, &.{ "config", case.key, case.value });
            try twin.write(io, "log", "1\n2\n3\nstashed\n");
            try twin.both(io, &.{ "stash", "push", "-q" });
            try twin.write(io, "log", "1\n2\n3\ncommitted\n");
            try twin.both(io, &.{ "commit", "-q", "-am", "moved on" });

            var theirs = try twin.git.capture(io, &.{ "stash", "pop", "-q" });
            defer theirs.deinit(gpa);
            try expect.equal(case.clean, theirs.code == 0);
            var repo = try twin.open(gpa, io);
            defer repo.deinit(io);
            var popped = try stash.pop(io, &repo, 0, .{ .who = who, .grants = .none });
            defer popped.deinit();
            try expect.equal(case.clean, popped.dropped);
            try twin.expectSameState(io, &.{ "log", ".gitattributes" });
            try twin.expectSame(io, &.{ "stash", "list" });
        }
    }
}

test "a stash whose file a configured merge driver merges is refused, the file named, and nothing moves" {
    const gpa = testing.allocator;
    const io = testing.io;
    for (try Format.all(gpa, io)) |format| {
        var fixture = try testgit.Repo.init(gpa, io, format.initArgs());
        defer fixture.deinit();
        try fixture.setConfig(io, "merge.ours.driver", "true");
        try fixture.writeFile(io, ".gitattributes", "log merge=ours\n");
        try fixture.writeFile(io, "log", "1\n");
        try fixture.exec(io, &.{ "add", "." });
        try fixture.exec(io, &.{ "commit", "-q", "-m", "base" });
        try fixture.writeFile(io, "log", "1\nstashed\n");
        try fixture.exec(io, &.{ "stash", "push", "-q" });
        try fixture.writeFile(io, "log", "1\ncommitted\n");
        try fixture.exec(io, &.{ "commit", "-q", "-am", "moved on" });
        var repo = try Repository.open(gpa, io, fixture.dir, .{});
        defer repo.deinit(io);
        var refusal: stash.Refusal = .{};
        try expect.failure(error.UnsupportedMergeDriver, stash.pop(io, &repo, 0, .{ .who = who, .refusal = &refusal, .grants = .none }));
        try testing.expectEqualStrings("log", refusal.path());
        const status = try fixture.run(io, &.{ "status", "--porcelain" });
        defer gpa.free(status);
        try testing.expectEqualStrings("", status);
        var kept = try stash.list(io, &repo);
        defer kept.deinit();
        try expect.equal(@as(usize, 1), kept.entries.len);
    }
}

test "a stash is refused before anything changes where something stands on the way to one of its files" {
    const gpa = testing.allocator;
    const io = testing.io;
    const Case = struct {
        /// The file the stash holds, staged or, without `add`, untracked.
        held: []const u8,
        add: bool = true,
        /// What is taken away before the stash is applied, and the file
        /// made after it.
        gone: ?[]const u8 = null,
        made: ?[]const u8 = null,
        err: anyerror = error.UntrackedWouldBeOverwritten,
        blocked: []const u8,
    };
    for (try Format.all(gpa, io)) |format| {
        for ([_]Case{
            .{ .held = "conf/x.txt", .made = "conf", .blocked = "conf" },
            .{ .held = "conf/x.txt", .add = false, .made = "conf", .blocked = "conf" },
            .{ .held = "dir/c.txt", .gone = "dir", .made = "dir", .err = error.LocalChangesWouldBeOverwritten, .blocked = "dir/c.txt" },
            // a directory where the tracked file was
            .{ .held = "dir/c.txt", .gone = "dir/c.txt", .made = "dir/c.txt/keep", .err = error.LocalChangesWouldBeOverwritten, .blocked = "dir/c.txt" },
            // the stash took the directory a tracked file had become
            .{ .held = "b.txt/x.txt", .add = false, .gone = "b.txt", .blocked = "b.txt" },
        }) |case| {
            errdefer std.debug.print("{s} for {s}\n", .{ case.blocked, case.held });
            var twin = try Twin.create(gpa, io, format);
            defer twin.destroy(gpa);
            try twin.write(io, "a.txt", ten);
            try twin.write(io, "b.txt", "bee\n");
            try twin.write(io, "dir/c.txt", "sea\n");
            try twin.both(io, &.{ "add", "." });
            try twin.both(io, &.{ "commit", "-q", "-m", "base" });
            try twin.write(io, "a.txt", "changed\n");
            const replaces = case.made == null;
            if (replaces) try twin.remove(io, case.gone.?);
            try twin.write(io, case.held, "held\n");
            if (case.add) try twin.both(io, &.{ "add", case.held });
            try twin.both(io, &.{ "stash", "push", "-q", "-u" });
            if (!replaces) if (case.gone) |path| {
                try twin.git.dir.deleteTree(io, path);
                try twin.relic.dir.deleteTree(io, path);
            };
            if (case.made) |path| try twin.write(io, path, "mine\n");

            const before = try twin.relic.run(io, &.{ "status", "--porcelain", "--untracked-files=all" });
            defer gpa.free(before);
            var repo = try twin.open(gpa, io);
            defer repo.deinit(io);
            var refusal: stash.Refusal = .{};
            try expect.failure(case.err, stash.apply(io, &repo, 0, .{ .who = who, .refusal = &refusal, .grants = .none }));
            try testing.expectEqualStrings(case.blocked, refusal.path());
            const after = try twin.relic.run(io, &.{ "status", "--porcelain", "--untracked-files=all" });
            defer gpa.free(after);
            try testing.expectEqualStrings(before, after);
            const a = try twin.relic.readFile(io, "a.txt");
            defer gpa.free(a);
            try testing.expectEqualStrings(ten, a);

            // git refuses too: before anything changes for a tracked file,
            // and with the rest applied for an untracked one.
            var theirs = try twin.git.capture(io, &.{ "stash", "apply", "-q" });
            defer theirs.deinit(gpa);
            try testing.expect(theirs.code != 0);
            if (case.add) try twin.expectSameState(io, &.{ "a.txt", "b.txt", case.made.? });
        }
    }
}

test "a stash is applied where its files are gone from the working tree, as git's is" {
    const gpa = testing.allocator;
    const io = testing.io;
    for (try Format.all(gpa, io)) |format| {
        for ([_]bool{ false, true }) |conflicts| {
            var twin = try Twin.create(gpa, io, format);
            defer twin.destroy(gpa);
            try twin.write(io, "a.txt", ten);
            try twin.write(io, "b.txt", "bee\n");
            try twin.write(io, "dir/c.txt", "sea\n");
            try twin.both(io, &.{ "add", "." });
            try twin.both(io, &.{ "commit", "-q", "-m", "base" });
            try twin.write(io, "b.txt", "bee, stashed\n");
            try twin.remove(io, "a.txt");
            // A file where the directory was, held as untracked.
            for ([_]*testgit.Repo{ &twin.git, &twin.relic }) |r| try r.dir.deleteTree(io, "dir");
            try twin.write(io, "dir", "a file now\n");
            try twin.both(io, &.{ "stash", "push", "-q", "-u" });
            if (conflicts) {
                try twin.write(io, "b.txt", "bee, committed\n");
                try twin.both(io, &.{ "commit", "-q", "-am", "moved on" });
            }
            try twin.remove(io, "b.txt");
            try twin.remove(io, "a.txt");

            var theirs = try twin.git.capture(io, &.{ "stash", "pop", "-q" });
            defer theirs.deinit(gpa);
            try expect.equal(!conflicts, theirs.code == 0);
            var repo = try twin.open(gpa, io);
            defer repo.deinit(io);
            var popped = try stash.pop(io, &repo, 0, .{ .who = who, .grants = .none });
            defer popped.deinit();
            try expect.equal(!conflicts, popped.dropped);
            try twin.expectSameState(io, &.{ "a.txt", "b.txt", "dir" });
            try twin.expectSame(io, &.{ "stash", "list" });
        }
    }
}

test "a stash a required filter cannot write is refused before anything changes" {
    const gpa = testing.allocator;
    const io = testing.io;
    for (try Format.all(gpa, io)) |format| {
        var fixture = try testgit.Repo.init(gpa, io, format.initArgs());
        defer fixture.deinit();
        // The attributes are there already, or come with the stash.
        for ([_][]const u8{ "there.up", "brought.up" }, [_]bool{ false, true }) |name, brought| {
            const rules = try gpa.print("{s} filter=up\n", .{name});
            defer gpa.free(rules);
            if (!brought) try fixture.writeFile(io, ".gitattributes", rules);
            try fixture.writeFile(io, "a.txt", name);
            try fixture.exec(io, &.{ "add", "." });
            try fixture.exec(io, &.{ "commit", "-q", "-m", "base" });
            if (brought) try fixture.writeFile(io, ".gitattributes", rules);
            try fixture.writeFile(io, "a.txt", "changed\n");
            try fixture.writeFile(io, name, "NEW\n");
            try fixture.exec(io, &.{ "add", "." });
            try fixture.exec(io, &.{ "stash", "push", "-q" });
            try fixture.setConfig(io, "filter.up.required", "true");
            {
                var repo = try Repository.open(gpa, io, fixture.dir, .{});
                defer repo.deinit(io);
                var refusal: stash.Refusal = .{};
                try expect.failure(error.UnsupportedAttribute, stash.apply(io, &repo, 0, .{ .who = who, .refusal = &refusal, .grants = .none }));
                try testing.expectEqualStrings(name, refusal.path());
            }
            const status = try fixture.run(io, &.{ "status", "--porcelain" });
            defer gpa.free(status);
            try testing.expectEqualStrings("", status);
            try fixture.setConfig(io, "filter.up.required", "false");
        }
    }
}

test "a file taken out of the index and kept comes back from a stash that took the untracked files too" {
    const gpa = testing.allocator;
    const io = testing.io;
    for (try Format.all(gpa, io)) |format| {
        for ([_][]const u8{ "bee\n", "bee, changed\n" }) |text| {
            var twin = try Twin.create(gpa, io, format);
            defer twin.destroy(gpa);
            try twin.write(io, "a.txt", ten);
            try twin.write(io, "b.txt", "bee\n");
            try twin.both(io, &.{ "add", "." });
            try twin.both(io, &.{ "commit", "-q", "-m", "base" });
            try twin.both(io, &.{ "rm", "-q", "--cached", "b.txt" });
            try twin.write(io, "a.txt", "changed\n");
            try twin.write(io, "b.txt", text);
            try twin.write(io, "loose.txt", "loose\n");

            var repo = try twin.open(gpa, io);
            defer repo.deinit(io);
            try twin.git.exec(io, &.{ "stash", "push", "-q", "-u" });
            _ = (try stash.push(io, &repo, .{ .who = who, .untracked = .include, .grants = .none })).?;
            try twin.expectSame(io, &.{ "rev-parse", "stash", "stash^2", "stash^3" });
            // git writes all of it, then stops at the file it wrote itself.
            var theirs = try twin.git.capture(io, &.{ "stash", "pop", "-q" });
            defer theirs.deinit(gpa);
            try testing.expect(theirs.code != 0);
            var popped = try stash.pop(io, &repo, 0, .{ .who = who, .grants = .none });
            defer popped.deinit();
            try testing.expect(popped.dropped);
            try twin.expectSameState(io, &.{ "a.txt", "b.txt", "loose.txt" });
            const kept = try twin.relic.readFile(io, "b.txt");
            defer gpa.free(kept);
            try testing.expectEqualStrings(text, kept);
        }
    }
}

test "a stash takes the file standing where HEAD has a submodule, staged or not, as git's does" {
    const gpa = testing.allocator;
    const io = testing.io;
    for (try Format.all(gpa, io)) |format| {
        for ([_]bool{ true, false }) |staged| {
            var twin = try Twin.create(gpa, io, format);
            defer twin.destroy(gpa);
            try twin.write(io, "a.txt", ten);
            try twin.both(io, &.{ "add", "." });
            try twin.both(io, &.{ "update-index", "--add", "--cacheinfo", "160000,1111111111111111111111111111111111111111,sub" });
            try twin.both(io, &.{ "commit", "-q", "-m", "base" });
            try twin.both(io, &.{ "rm", "-q", "--cached", "sub" });
            try twin.write(io, "sub", "staged\n");
            if (staged) try twin.both(io, &.{ "add", "sub" });
            try twin.write(io, "sub", "on the disk\n");
            try twin.write(io, "a.txt", "changed\n");

            var repo = try twin.open(gpa, io);
            defer repo.deinit(io);
            try twin.git.exec(io, &.{ "stash", "push", "-q" });
            _ = (try stash.push(io, &repo, .{ .who = who, .grants = .none })).?;
            try twin.expectSame(io, &.{ "rev-parse", "stash", "stash^2", "stash^{tree}" });
            try twin.expectSameState(io, &.{"a.txt"});
            try twin.git.exec(io, &.{ "stash", "pop", "-q" });
            var popped = try stash.pop(io, &repo, 0, .{ .who = who, .grants = .none });
            defer popped.deinit();
            try twin.expectSameState(io, &.{ "a.txt", "sub" });
            const kept = try twin.relic.readFile(io, "sub");
            defer gpa.free(kept);
            try testing.expectEqualStrings("on the disk\n", kept);
        }
    }
}

test "a stash brought back leaves one of a file and a directory of its name in the index, as git's does" {
    const gpa = testing.allocator;
    const io = testing.io;
    const Case = struct { head: []const u8, staged: []const u8 };
    for ([_]Case{
        .{ .head = "d/b/f", .staged = "d/b" },
        .{ .head = "d/b", .staged = "d/b/f" },
    }) |case| for ([_]bool{ false, true }) |with_index| {
        errdefer std.debug.print("{s} staged over {s}, --index {}\n", .{ case.staged, case.head, with_index });
        var twin = try Twin.create(gpa, io, .files);
        defer twin.destroy(gpa);
        try twin.write(io, case.head, "head\n");
        try twin.write(io, "z", "z\n");
        try twin.both(io, &.{ "add", "." });
        try twin.both(io, &.{ "commit", "-q", "-m", "base" });
        for ([_]*testgit.Repo{ &twin.git, &twin.relic }) |r| try r.dir.deleteTree(io, "d/b");
        try twin.write(io, case.staged, "own\n");
        try twin.both(io, &.{ "add", "-A" });
        try twin.both(io, &.{ "stash", "push", "-q" });

        try twin.git.exec(io, if (with_index) &.{ "stash", "pop", "-q", "--index" } else &.{ "stash", "pop", "-q" });
        var repo = try twin.open(gpa, io);
        defer repo.deinit(io);
        var applied = try stash.pop(io, &repo, 0, .{ .who = who, .index = with_index, .grants = .none });
        defer applied.deinit();
        try testing.expect(applied.dropped);
        try twin.expectSameState(io, &.{ case.staged, "z" });
    };
}

test "a stash brought back with its index resets as git's does, and ends the merge under way; without, or with nothing staged, it does neither" {
    const gpa = testing.allocator;
    const io = testing.io;
    const Case = struct { pop: bool, index: bool, staged: bool, moved: bool = false };
    for (try Format.all(gpa, io)) |format| for ([_]Case{
        .{ .pop = true, .index = true, .staged = true },
        .{ .pop = false, .index = true, .staged = true },
        .{ .pop = true, .index = true, .staged = true, .moved = true },
        .{ .pop = true, .index = false, .staged = true },
        .{ .pop = true, .index = true, .staged = false },
    }) |case| {
        errdefer std.debug.print("{t}: {any}\n", .{ format, case });
        var twin = try Twin.create(gpa, io, format);
        defer twin.destroy(gpa);
        try twin.write(io, "a.txt", ten);
        try twin.write(io, "b.txt", "bee\n");
        try twin.both(io, &.{ "add", "." });
        try twin.both(io, &.{ "commit", "-q", "-m", "base" });
        try twin.both(io, &.{ "branch", "side" });
        try twin.write(io, "a.txt", ten ++ "11\n");
        if (case.staged) try twin.both(io, &.{ "add", "a.txt" });
        try twin.write(io, "b.txt", "bee, unstaged\n");
        try twin.both(io, &.{ "stash", "push", "-q" });
        // `moved`: the staged change is merged onto another tree.
        if (case.moved) try twin.write(io, "a.txt", "0\n" ++ ten);
        try twin.both(io, &.{ "commit", "-q", "--allow-empty", "-am", "main" });
        try twin.both(io, &.{ "checkout", "-q", "side" });
        try twin.both(io, &.{ "commit", "-q", "--allow-empty", "-m", "side" });
        try twin.both(io, &.{ "checkout", "-q", "main" });
        // A merge under way with nothing staged, and an ORIG_HEAD that a
        // reset to HEAD changes.
        try twin.both(io, &.{ "merge", "-q", "-s", "ours", "--no-commit", "side" });
        try twin.both(io, &.{ "update-ref", "ORIG_HEAD", "HEAD~1" });

        try twin.git.exec(io, if (case.index) &.{ "stash", if (case.pop) "pop" else "apply", "-q", "--index" } else &.{ "stash", if (case.pop) "pop" else "apply", "-q" });
        var repo = try twin.open(gpa, io);
        defer repo.deinit(io);
        const options: stash.ApplyOptions = .{ .who = who, .index = case.index, .grants = .none };
        var applied = if (case.pop) try stash.pop(io, &repo, 0, options) else try stash.apply(io, &repo, 0, options);
        defer applied.deinit();
        try expect.equal(case.index and case.staged, applied.index_restored);
        try twin.expectSame(io, &.{ "log", "-g", "--format=%gd %H %gn %ge %gs", "HEAD" });
        try twin.expectSame(io, &.{ "rev-parse", "ORIG_HEAD", "AUTO_MERGE" });
        // Whether the merge is under way still, as git tells the person.
        try twin.expectSame(io, &.{"status"});
        try twin.expectSame(io, &.{ "stash", "list" });
        try twin.expectSameState(io, &.{ "a.txt", "b.txt" });
    };
}

test "a stash brought back applies the sparse patterns to every path but its own, as git's does" {
    const gpa = testing.allocator;
    const io = testing.io;
    const Case = struct {
        name: []const u8,
        /// Written, and staged where `staged` says so, before the stash.
        path: []const u8,
        staged: bool = false,
        /// What `out/x.txt` holds in the working tree the stash comes back to.
        there: ?[]const u8 = null,
        index: bool = false,
        /// Whether `out/x.txt` is among the paths left despite the patterns.
        named: bool = false,
    };
    for ([_]Case{
        .{ .name = "its own file outside, changed", .path = "out/x.txt" },
        .{ .name = "its own file outside, staged", .path = "out/x.txt", .staged = true },
        .{ .name = "its own file outside, staged again", .path = "out/x.txt", .staged = true, .index = true },
        .{ .name = "a new file outside", .path = "out/new.txt", .staged = true },
        .{ .name = "a new file outside, staged again", .path = "out/new.txt", .staged = true, .index = true },
        .{ .name = "another's file outside", .path = "a.txt", .there = "x\n" },
        .{ .name = "another's file outside, changed", .path = "a.txt", .there = "mine\n", .named = true },
        .{ .name = "another's file outside, changed, with the index", .path = "a.txt", .staged = true, .there = "mine\n", .index = true, .named = true },
    }) |case| for ([_][]const u8{ "--no-sparse-index", "--sparse-index" }) |kind| {
        errdefer std.debug.print("{s}, {s}\n", .{ case.name, kind });
        var twin = try Twin.create(gpa, io, .files);
        defer twin.destroy(gpa);
        for ([_][]const u8{ "a.txt", "dir/c.txt", "out/x.txt" }) |path| try twin.write(io, path, "x\n");
        try twin.both(io, &.{ "add", "." });
        try twin.both(io, &.{ "commit", "-q", "-m", "base" });
        try twin.both(io, &.{ "sparse-checkout", "set", "--cone", kind, "dir" });
        try twin.write(io, case.path, "stashed\n");
        if (case.staged) try twin.both(io, &.{ "add", "--sparse", case.path });
        try twin.both(io, &.{ "stash", "push", "-q" });
        if (case.there) |bytes| try twin.write(io, "out/x.txt", bytes);

        try twin.git.exec(io, if (case.index) &.{ "stash", "pop", "-q", "--index" } else &.{ "stash", "pop", "-q" });
        var repo = try twin.open(gpa, io);
        defer repo.deinit(io);
        var applied = try stash.pop(io, &repo, 0, .{ .who = who, .index = case.index, .grants = .none });
        defer applied.deinit();
        try twin.expectSame(io, &.{ "ls-files", "-v", "-s" });
        try twin.expectSameState(io, &.{ "a.txt", "out/x.txt", "out/new.txt" });
        try expect.equal(@as(usize, @intFromBool(case.named)), applied.despite_patterns.len);
        if (case.named) try testing.expectEqualStrings("out/x.txt", applied.despite_patterns[0]);
    };
}

test "a stash brought back with its index keeps a file outside the sparse patterns that holds more than was staged" {
    const gpa = testing.allocator;
    const io = testing.io;
    var fixture = try testgit.Repo.init(gpa, io, &.{});
    defer fixture.deinit();
    for ([_][]const u8{ "dir/c.txt", "out/x.txt" }) |path| try fixture.writeFile(io, path, "x\n");
    try fixture.exec(io, &.{ "add", "." });
    try fixture.exec(io, &.{ "commit", "-q", "-m", "base" });
    try fixture.exec(io, &.{ "sparse-checkout", "set", "--cone", "dir" });
    try fixture.writeFile(io, "out/x.txt", "staged\n");
    try fixture.exec(io, &.{ "add", "--sparse", "out/x.txt" });
    // git takes this file off the disk again, and with the stash dropped it
    // is gone.
    try fixture.writeFile(io, "out/x.txt", "not staged\n");
    try fixture.exec(io, &.{ "stash", "push", "-q" });
    var repo = try Repository.open(gpa, io, fixture.dir, .{});
    defer repo.deinit(io);
    var applied = try stash.pop(io, &repo, 0, .{ .who = who, .index = true, .grants = .none });
    defer applied.deinit();
    const kept = try fixture.readFile(io, "out/x.txt");
    defer gpa.free(kept);
    try testing.expectEqualStrings("not staged\n", kept);
    const staged = try fixture.run(io, &.{ "show", ":out/x.txt" });
    defer gpa.free(staged);
    try testing.expectEqualStrings("staged\n", staged);
    try expect.equal(@as(usize, 1), applied.despite_patterns.len);
}

const marks = [_][]const u8{ "--assume-unchanged", "--skip-worktree" };

test "a change of a file marked assume-unchanged or skip-worktree is nothing to stash, as in git, and no stash writes over it" {
    const gpa = testing.allocator;
    const io = testing.io;
    const Disk = enum { changed, executable, gone };
    try testgit.requireGit(gpa, io);
    for (marks) |mark| for (std.enums.values(Disk)) |disk| {
        if (disk == .executable and !Io.File.Permissions.has_executable_bit) continue;
        errdefer std.debug.print("{s}, the file {t}\n", .{ mark, disk });
        var twin = try Twin.create(gpa, io, .files);
        defer twin.destroy(gpa);
        try twin.write(io, "a.txt", "base\n");
        try twin.write(io, "b.txt", "base\n");
        try twin.both(io, &.{ "add", "." });
        try twin.both(io, &.{ "commit", "-q", "-m", "base" });
        try twin.both(io, &.{ "update-index", mark, "b.txt" });
        for ([_]*testgit.Repo{ &twin.git, &twin.relic }) |r| switch (disk) {
            .changed => try r.writeFile(io, "b.txt", "mine\n"),
            .executable => if (Io.File.Permissions.has_executable_bit) try r.dir.setFilePermissions(io, "b.txt", .fromMode(0o755), .{}),
            .gone => try r.dir.deleteFile(io, "b.txt"),
        };

        var repo = try twin.open(gpa, io);
        defer repo.deinit(io);
        try twin.git.exec(io, &.{ "stash", "push", "-q" });
        try testing.expect(try stash.push(io, &repo, .{ .who = who, .grants = .none }) == null);
        try twin.expectNoStash(io);
        try twin.expectSame(io, &.{ "stash", "list" });
        try twin.expectSame(io, &.{ "ls-files", "-v", "-s" });
        try twin.expectSameFile(io, "b.txt");

        // Beside another change it is in the stash as the index has it. The
        // file stays, by `push` with paths or none and under an autostash.
        const Way = enum { push, paths, autostash };
        for (std.enums.values(Way)) |way| {
            errdefer std.debug.print("by {t}\n", .{way});
            try twin.write(io, "a.txt", "changed\n");
            switch (way) {
                .push => {
                    try twin.git.exec(io, &.{ "stash", "push", "-q" });
                    _ = (try stash.push(io, &repo, .{ .who = who, .grants = .none })).?;
                    try twin.expectSame(io, &.{ "rev-parse", "stash", "stash^2" });
                },
                .paths => _ = (try stash.push(io, &repo, .{ .who = who, .paths = &.{ "a.txt", "b.txt" }, .grants = .none })).?,
                .autostash => _ = (try stash.createAutostash(io, &repo, stash.merge_autostash, .{ .who = who, .grants = .none })).?,
            }
            const put_back = try twin.relic.readFile(io, "a.txt");
            defer gpa.free(put_back);
            try testing.expectEqualStrings("base\n", put_back);
            const left = try twin.relic.readOptional(io, "b.txt");
            defer if (left) |bytes| gpa.free(bytes);
            try testing.expectEqualStrings(switch (disk) {
                .changed => "mine\n",
                .executable => "base\n",
                .gone => "(gone)",
            }, left orelse "(gone)");
            if (Io.File.Permissions.has_executable_bit) if (disk == .executable) try testing.expect((try twin.relic.dir.statFile(io, "b.txt", .{})).permissions.toMode() & 0o100 != 0);
        }
    };
}

test "a stash refuses to lose what a marked file has beside what is staged of it, as git's reset does, and makes nothing" {
    const gpa = testing.allocator;
    const io = testing.io;
    const Disk = enum { as_indexed, gone, changed };
    try testgit.requireGit(gpa, io);
    for (marks) |mark| for (std.enums.values(Disk)) |disk| {
        errdefer std.debug.print("{s}, the file {t}\n", .{ mark, disk });
        var twin = try Twin.create(gpa, io, .files);
        defer twin.destroy(gpa);
        try twin.write(io, "a.txt", "base\n");
        try twin.both(io, &.{ "add", "." });
        try twin.both(io, &.{ "commit", "-q", "-m", "base" });
        try twin.write(io, "a.txt", "staged\n");
        try twin.both(io, &.{ "add", "." });
        try twin.both(io, &.{ "update-index", mark, "a.txt" });
        switch (disk) {
            .as_indexed => {},
            .gone => try twin.remove(io, "a.txt"),
            .changed => try twin.write(io, "a.txt", "mine\n"),
        }

        var theirs = try twin.git.capture(io, &.{ "stash", "push", "-q" });
        defer theirs.deinit(gpa);
        try expect.equal(disk == .changed, theirs.code != 0);
        var repo = try twin.open(gpa, io);
        defer repo.deinit(io);
        if (disk == .changed) {
            for ([_][]const []const u8{ &.{}, &.{"a.txt"} }) |paths| {
                var refusal: stash.Refusal = .{};
                try expect.failure(error.LocalChangesWouldBeOverwritten, stash.push(io, &repo, .{ .who = who, .paths = paths, .refusal = &refusal, .grants = .none }));
                try testing.expectEqualStrings("a.txt", refusal.path());
            }
            try expect.failure(error.LocalChangesWouldBeOverwritten, stash.createAutostash(io, &repo, stash.merge_autostash, .{ .who = who, .grants = .none }));
            try twin.expectNoStash(io);
        } else {
            // By its path, which git stashes and then declines to reset
            // where it is marked `skip-worktree`, it is as after the whole.
            for ([_][]const []const u8{ &.{"a.txt"}, &.{} }) |paths| {
                errdefer std.debug.print("{d} paths\n", .{paths.len});
                var ours = try testgit.Repo.copyOf(gpa, io, &twin.relic);
                defer ours.deinit();
                var alone = try Repository.open(gpa, io, ours.dir, .{});
                defer alone.deinit(io);
                _ = (try stash.push(io, &alone, .{ .who = who, .paths = paths, .grants = .none })).?;
                const expected = try twin.git.run(io, &.{ "ls-files", "-v", "-s" });
                defer gpa.free(expected);
                const actual = try ours.run(io, &.{ "ls-files", "-v", "-s" });
                defer gpa.free(actual);
                try testing.expectEqualStrings(expected, actual);
                const put_back = try ours.readFile(io, "a.txt");
                defer gpa.free(put_back);
                try testing.expectEqualStrings("base\n", put_back);
            }
            _ = (try stash.push(io, &repo, .{ .who = who, .grants = .none })).?;
            try twin.expectSame(io, &.{ "rev-parse", "stash", "stash^2" });
        }
        try twin.expectSame(io, &.{ "ls-files", "-v", "-s" });
        try twin.expectSameFile(io, "a.txt");
    };
}

test "a symbolic link standing where a directory goes back is not lost by a stash" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    for (try Format.all(gpa, io)) |format| {
        var fixture = try testgit.Repo.init(gpa, io, format.initArgs());
        defer fixture.deinit();
        try fixture.writeFile(io, "dir/c.txt", "sea\n");
        try fixture.writeFile(io, "other/c.txt", "another\n");
        try fixture.exec(io, &.{ "add", "." });
        try fixture.exec(io, &.{ "commit", "-q", "-m", "base" });
        try fixture.dir.deleteTree(io, "dir");
        try fixture.dir.symLink(io, "other", "dir", .{});
        const before = try fixture.run(io, &.{ "status", "--porcelain" });
        defer gpa.free(before);

        var repo = try Repository.open(gpa, io, fixture.dir, .{});
        defer repo.deinit(io);
        var refusal: stash.Refusal = .{};
        try expect.failure(error.UntrackedWouldBeOverwritten, stash.push(io, &repo, .{ .who = who, .refusal = &refusal, .grants = .none }));
        try testing.expectEqualStrings("dir", refusal.path());

        // Asked to take it, the stash holds the link and not what is past it.
        _ = (try stash.push(io, &repo, .{ .who = who, .untracked = .include, .grants = .none })).?;
        const back = try fixture.readFile(io, "dir/c.txt");
        defer gpa.free(back);
        try testing.expectEqualStrings("sea\n", back);
        var popped = try stash.pop(io, &repo, 0, .{ .who = who, .grants = .none });
        defer popped.deinit();
        try testing.expect(popped.dropped);
        const after = try fixture.run(io, &.{ "status", "--porcelain" });
        defer gpa.free(after);
        try testing.expectEqualStrings(before, after);
        const past = try fixture.readFile(io, "other/c.txt");
        defer gpa.free(past);
        try testing.expectEqualStrings("another\n", past);
    }
}

test "a stash's new file takes the place of a directory of empty directories, as git's does" {
    const gpa = testing.allocator;
    const io = testing.io;
    for (try Format.all(gpa, io)) |format| {
        var twin = try Twin.create(gpa, io, format);
        defer twin.destroy(gpa);
        try twin.write(io, "a.txt", ten);
        try twin.both(io, &.{ "add", "." });
        try twin.both(io, &.{ "commit", "-q", "-m", "base" });
        try twin.write(io, "a.txt", "changed\n");
        try twin.write(io, "new.txt", "new\n");
        try twin.both(io, &.{ "add", "new.txt" });
        try twin.both(io, &.{ "stash", "push", "-q" });
        for ([_]*testgit.Repo{ &twin.git, &twin.relic }) |r| try r.dir.createDirPath(io, "new.txt/empty/deeper");

        try twin.git.exec(io, &.{ "stash", "pop", "-q" });
        var repo = try twin.open(gpa, io);
        defer repo.deinit(io);
        var popped = try stash.pop(io, &repo, 0, .{ .who = who, .grants = .none });
        defer popped.deinit();
        try testing.expect(popped.dropped);
        try twin.expectSameState(io, &.{ "a.txt", "new.txt" });
    }
}

test "a stash whose files are its base's leaves AUTO_MERGE and the resolutions the index remembers as they are, as git's does" {
    const gpa = testing.allocator;
    const io = testing.io;
    for (try Format.all(gpa, io)) |format| {
        var twin = try Twin.create(gpa, io, format);
        defer twin.destroy(gpa);
        try twin.write(io, "a.txt", "base\n");
        try twin.write(io, "b.txt", "base\n");
        try twin.both(io, &.{ "add", "." });
        try twin.both(io, &.{ "commit", "-q", "-m", "base" });
        // Staged, and gone from the file again.
        try twin.write(io, "b.txt", "staged\n");
        try twin.both(io, &.{ "add", "b.txt" });
        try twin.write(io, "b.txt", "base\n");
        try twin.both(io, &.{ "stash", "push", "-q" });

        // Nothing named by `AUTO_MERGE`, and then what a merge named.
        for ([_]bool{ false, true }) |merging| {
            errdefer std.debug.print("in a merge: {}\n", .{merging});
            if (merging) {
                try twin.both(io, &.{ "checkout", "-q", "-b", "side" });
                try twin.write(io, "a.txt", "side\n");
                try twin.both(io, &.{ "commit", "-q", "-am", "side" });
                try twin.both(io, &.{ "checkout", "-q", "-" });
                try twin.write(io, "a.txt", "ours\n");
                try twin.both(io, &.{ "commit", "-q", "-am", "ours" });
                for ([_]*testgit.Repo{ &twin.git, &twin.relic }) |r| {
                    var stopped = try r.capture(io, &.{ "merge", "-q", "side" });
                    defer stopped.deinit(gpa);
                    try testing.expect(stopped.code != 0);
                }
                try twin.write(io, "a.txt", "resolved\n");
                try twin.both(io, &.{ "add", "a.txt" });
            }
            try twin.git.exec(io, &.{ "stash", "apply", "-q" });
            var repo = try twin.open(gpa, io);
            defer repo.deinit(io);
            var applied = try stash.apply(io, &repo, 0, .{ .who = who, .grants = .none });
            defer applied.deinit();
            try testing.expect(applied.isClean());
            try twin.expectSame(io, &.{ "for-each-ref", "--include-root-refs", "--format=%(refname) %(objectname)", "AUTO_MERGE" });
            const undo = try twin.relic.run(io, &.{ "ls-files", "--resolve-undo" });
            defer gpa.free(undo);
            try expect.equal(merging, undo.len != 0);
            try twin.expectSame(io, &.{ "ls-files", "--resolve-undo" });
            try twin.expectSameState(io, &.{ "a.txt", "b.txt" });
        }
    }
}

test "an autostash a merge setting git dies on stops goes on the list, as git's does" {
    const gpa = testing.allocator;
    const io = testing.io;
    for (try Format.all(gpa, io)) |format| {
        for ([_][]const u8{ "merge.conflictStyle", "merge.renormalize", "diff.algorithm" }) |key| {
            errdefer std.debug.print("{s}\n", .{key});
            var twin = try Twin.create(gpa, io, format);
            defer twin.destroy(gpa);
            const fixture = &twin.relic;
            try fixture.writeFile(io, "a.txt", "base\n");
            try fixture.exec(io, &.{ "add", "." });
            try fixture.exec(io, &.{ "commit", "-q", "-m", "base" });
            try fixture.writeFile(io, "a.txt", "changed\n");
            try fixture.setConfig(io, key, "no such value");
            var repo = try twin.open(gpa, io);
            defer repo.deinit(io);
            const place: stash.Autostash = .{ .ref = .merge_autostash };
            const made = (try stash.createAutostash(io, &repo, place, .{ .who = who, .grants = .none })).?;
            const restored = (try stash.restoreAutostash(io, &repo, place, .{ .who = who, .grants = .none })).?;
            try expect.equal(stash.Restored.conflicted, restored);
            var kept = try stash.list(io, &repo);
            defer kept.deinit();
            try expect.equal(@as(usize, 1), kept.entries.len);
            try testing.expect(kept.entries[0].commit.eql(made));
            try testing.expect((try stash.restoreAutostash(io, &repo, place, .{ .who = who, .grants = .none })) == null);
        }
    }
}

test "an autostash whose reset cannot run a required filter leaves the work where it is and no name behind" {
    const gpa = testing.allocator;
    const io = testing.io;
    const clean = try testgit.fixtureCommand(gpa, suite.path(.process_fixture), "upper");
    defer gpa.free(clean);
    const smudge = try testgit.fixtureCommand(gpa, suite.path(.process_fixture), "lower");
    defer gpa.free(smudge);
    for (try Format.all(gpa, io)) |format| {
        for ([_]stash.Autostash{ .{ .ref = .merge_autostash }, .{ .file = "rebase-merge/autostash" } }) |place| {
            var twin = try Twin.create(gpa, io, format);
            defer twin.destroy(gpa);
            const fixture = &twin.relic;
            try fixture.setConfig(io, "filter.up.clean", clean);
            try fixture.setConfig(io, "filter.up.smudge", smudge);
            try fixture.setConfig(io, "filter.up.required", "true");
            try fixture.writeFile(io, ".gitattributes", "*.up filter=up\n");
            try fixture.writeFile(io, "a.up", "hello\n");
            try fixture.writeFile(io, "b.txt", "bee\n");
            try fixture.exec(io, &.{ "add", "." });
            try fixture.exec(io, &.{ "commit", "-q", "-m", "base" });
            // Nothing to put through the filter until the reset writes it back.
            try fixture.dir.deleteFile(io, "a.up");
            try fixture.writeFile(io, "b.txt", "bee, changed\n");
            const before = try fixture.run(io, &.{ "status", "--porcelain" });
            defer gpa.free(before);

            var repo = try twin.open(gpa, io);
            defer repo.deinit(io);
            var drivers = try repo.loadFilters(io, .{});
            defer drivers.deinit(io);
            try expect.failure(error.UnsupportedAttribute, stash.createAutostash(io, &repo, place, .{ .who = who, .grants = .none }));
            const after = try fixture.run(io, &.{ "status", "--porcelain" });
            defer gpa.free(after);
            try testing.expectEqualStrings(before, after);
            try twin.expectNoStash(io);
            try expect.failure(error.FileNotFound, fixture.dir.access(io, ".git/rebase-merge", .{}));

            // The next one is not stopped by a name left behind.
            const programs: program.Programs = .{ .environ = &twin.environ };
            _ = (try stash.createAutostash(io, &repo, place, .{ .who = who, .grants = .{ .programs = programs, .hooks = null, .filters = .{ .drivers = &drivers } } })).?;
            const restored = (try stash.restoreAutostash(io, &repo, place, .{ .who = who, .grants = .{ .programs = programs, .hooks = null, .filters = .{ .drivers = &drivers } } })).?;
            try expect.equal(stash.Restored.applied, restored);
            const again = try fixture.run(io, &.{ "status", "--porcelain" });
            defer gpa.free(again);
            try testing.expectEqualStrings(before, again);
        }
    }
}

/// Windows renames through the handle of the file.
const rename_call: airlock_testing.Call = if (builtin.target.os.tag == .windows) .win_rename_ex else .rename;

test "an autostash stopped at any rename leaves the work in the tree or on the list, and can be made again" {
    const gpa = testing.allocator;
    const io = testing.io;
    try testgit.requireGit(gpa, io);
    const paths = [_][]const u8{ "a.txt", "b.txt", "dir/c.txt" };
    // Stopped with nothing reset, with some of it reset, and not at all.
    var untouched: usize = 0;
    var listed: usize = 0;
    var n: u32 = 1;
    // More than it makes, so that one that never succeeds ends too.
    while (n < 200) : (n += 1) {
        errdefer std.debug.print("rename {d}\n", .{n});
        var fixture = try testgit.Repo.init(gpa, io, &.{});
        defer fixture.deinit();
        for (paths) |path| try fixture.writeFile(io, path, "base\n");
        try fixture.exec(io, &.{ "add", "." });
        try fixture.exec(io, &.{ "commit", "-q", "-m", "base" });
        for (paths) |path| try fixture.writeFile(io, path, "changed\n");

        const faults = [_]airlock_testing.Plan.Entry{airlock_testing.fail(rename_call, n, airlock_testing.io_error)};
        const seam = try airlock_testing.Seam.create(gpa, io, .{ .plan = &faults });
        defer seam.destroy();
        var repo = try Repository.open(gpa, seam.io(), fixture.dir, .{});
        defer repo.deinit(seam.io());
        const place: stash.Autostash = .{ .ref = .merge_autostash };
        if (stash.createAutostash(seam.io(), &repo, place, .{ .who = who, .grants = .none })) |made| {
            try testing.expect(made != null);
            break;
        } else |_| {}

        try expect.failure(error.FileNotFound, fixture.dir.access(io, ".git/MERGE_AUTOSTASH", .{}));
        var kept = try stash.list(io, &repo);
        defer kept.deinit();
        if (kept.entries.len == 0) untouched += 1 else listed += 1;
        for (paths) |path| {
            const spec = try gpa.print("stash@{{0}}:{s}", .{path});
            defer gpa.free(spec);
            const text = if (kept.entries.len == 0) try fixture.readFile(io, path) else try fixture.run(io, &.{ "show", spec });
            defer gpa.free(text);
            try testing.expectEqualStrings("changed\n", text);
        }
        _ = try stash.createAutostash(io, &repo, place, .{ .who = who, .grants = .none });
    } else return error.TestUnexpectedResult;
    try testing.expect(untouched > 0);
    try testing.expect(listed > 0);
}

test "an autostash whose name cannot be made durable leaves the work in the tree and no name, in either ref format" {
    try testgit.eachRefFormat(struct {
        fn f(format: testgit.RefFormat) !void {
            const gpa = testing.allocator;
            const io = testing.io;
            var fixture = try testgit.Repo.init(gpa, io, format.initArgs());
            defer fixture.deinit();
            try fixture.writeFile(io, "a.txt", "base\n");
            try fixture.exec(io, &.{ "add", "." });
            try fixture.exec(io, &.{ "commit", "-q", "-m", "base" });
            try fixture.writeFile(io, "a.txt", "changed\n");
            // Each sync of a directory fails in turn, until it succeeds.
            var stopped: usize = 0;
            var n: u32 = 1;
            while (n < 50) : (n += 1) {
                errdefer std.debug.print("directory sync {d}\n", .{n});
                const faults = [_]airlock_testing.Plan.Entry{airlock_testing.fail(.sync_dir, n, airlock_testing.io_error)};
                const seam = try airlock_testing.Seam.create(gpa, io, .{ .plan = &faults });
                defer seam.destroy();
                var repo = try Repository.open(gpa, seam.io(), fixture.dir, .{});
                defer repo.deinit(seam.io());
                if (stash.createAutostash(seam.io(), &repo, .{ .ref = .merge_autostash }, .{ .who = who, .grants = .none })) |made| {
                    try testing.expect(made != null);
                    break;
                } else |err| try testing.expect(err != error.PublishedNotDurable);
                stopped += 1;
                try testing.expect(!try repo.refStore().root().exists(gpa, io, .merge_autostash));
                const text = try fixture.readFile(io, "a.txt");
                defer gpa.free(text);
                try testing.expectEqualStrings("changed\n", text);
            } else return error.TestUnexpectedResult;
            try testing.expect(stopped > 0);
        }
    }.f);
}
