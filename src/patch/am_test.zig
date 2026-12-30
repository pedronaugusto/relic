//! `am` against `git am`: the same mailbox on the same repository makes
//! the same commits, stops at the same mail leaving the same state, and a
//! session either tool stopped is finished by the other.

const std = @import("std");
const expect = @import("shakedown").expect;
const Allocator = std.mem.Allocator;
const Io = std.Io;

const am = @import("am.zig");
const object = @import("../object/object.zig");
const repo_mod = @import("../repo/repo.zig");
const testgit = @import("../testing/git.zig");
const order = @import("../text.zig").order;

const Repository = repo_mod.Repository;

const committer: object.Signature = .{ .name = "Fixture", .email = "fixture@example.com", .when_secs = testgit.fixture_date, .offset_minutes = 0 };

const Pair = struct {
    gpa: Allocator,
    git: testgit.Repo,
    ours: testgit.Repo,

    fn init(gpa: Allocator, io: Io, format: testgit.RefFormat) !Pair {
        var git = try testgit.Repo.init(gpa, io, format.initArgs());
        errdefer git.deinit();
        return .{ .gpa = gpa, .git = git, .ours = try testgit.Repo.init(gpa, io, format.initArgs()) };
    }

    fn deinit(p: *Pair) void {
        p.git.deinit();
        p.ours.deinit();
        p.* = undefined;
    }

    fn both(p: *Pair, io: Io, args: []const []const u8) !void {
        try p.git.exec(io, args);
        try p.ours.exec(io, args);
    }

    fn write(p: *Pair, io: Io, path: []const u8, bytes: []const u8) !void {
        try p.git.writeFile(io, path, bytes);
        try p.ours.writeFile(io, path, bytes);
    }
};

/// A mailbox `git format-patch` makes of the commits `build` adds on top
/// of `base.txt` and `other.txt`, in a repository of its own.
fn makeMailbox(gpa: Allocator, io: Io, args: []const []const u8, build: *const fn (Io, *testgit.Repo) anyerror!void) ![]u8 {
    var src = try testgit.Repo.init(gpa, io, &.{});
    defer src.deinit();
    try baseFiles(io, &src);
    try src.exec(io, &.{ "add", "-A" });
    try src.exec(io, &.{ "commit", "-q", "-m", "base" });
    try src.exec(io, &.{ "tag", "base" });
    try build(io, &src);
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(gpa);
    try argv.appendSlice(gpa, &.{ "format-patch", "--stdout", "--no-signature" });
    try argv.appendSlice(gpa, args);
    try argv.append(gpa, "base..HEAD");
    return src.run(io, argv.items);
}

fn baseFiles(io: Io, r: *testgit.Repo) !void {
    try r.writeFile(io, "base.txt", "one\ntwo\nthree\nfour\nfive\nsix\nseven\neight\n");
    try r.writeFile(io, "other.txt", "alpha\nbeta\ngamma\n");
}

fn setupPair(p: *Pair, io: Io) !void {
    try baseFiles(io, &p.git);
    try baseFiles(io, &p.ours);
    try p.both(io, &.{ "add", "-A" });
    try p.both(io, &.{ "commit", "-q", "-m", "base" });
}

fn threeCommits(io: Io, r: *testgit.Repo) !void {
    try r.writeFile(io, "base.txt", "one\nTWO\nthree\nfour\nfive\nsix\nseven\neight\n");
    try r.exec(io, &.{ "commit", "-q", "-a", "-m", "First change\n\nWith a body." });
    try r.writeFile(io, "new.txt", "brand new\n");
    try r.exec(io, &.{ "add", "new.txt" });
    try r.exec(io, &.{ "-c", "user.name=Other Author", "-c", "user.email=other@example.com", "commit", "-q", "-m", "[topic] Second: add a file" });
    try r.writeFile(io, "base.txt", "one\nTWO\nthree\nfour\nfive\nsix\nseven\nEIGHT\n");
    try r.writeFile(io, "other.txt", "alpha\nbeta\nGAMMA\n");
    try r.exec(io, &.{ "commit", "-q", "-a", "-m", "Third change" });
}

/// Everything in `rebase-apply`, sorted, `patch-merge-index` left out: an
/// index file whose stat fields neither side fills.
fn stateFiles(gpa: Allocator, io: Io, r: *testgit.Repo) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var git_dir = try r.gitDir(io);
    defer git_dir.close(io);
    var dir = git_dir.openDir(io, "rebase-apply", .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return out.toOwnedSlice(gpa),
        else => return err,
    };
    defer dir.close(io);
    var names: std.ArrayList([]u8) = .empty;
    defer {
        for (names.items) |n| gpa.free(n);
        names.deinit(gpa);
    }
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (std.mem.eql(u8, entry.name, "patch-merge-index")) continue;
        try names.append(gpa, try gpa.dupe(u8, entry.name));
    }
    order.bytes([]u8, names.items);
    for (names.items) |name| {
        const bytes = try dir.readFileAlloc(io, name, gpa, .limited(1 << 20));
        defer gpa.free(bytes);
        try out.print(gpa, "== {s}\n", .{name});
        try out.appendSlice(gpa, bytes);
        try out.append(gpa, '\n');
    }
    return out.toOwnedSlice(gpa);
}

/// The history, the index, the files and the session's state.
fn snapshot(gpa: Allocator, io: Io, r: *testgit.Repo) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    const log = r.run(io, &.{ "log", "--format=%H %an <%ae> %ad %cn <%ce> %cd%n%B", "--date=raw" }) catch try gpa.dupe(u8, "(no commits)\n");
    defer gpa.free(log);
    try out.appendSlice(gpa, log);
    const reflog = r.run(io, &.{ "reflog", "--format=%H %gs" }) catch try gpa.dupe(u8, "(no reflog)\n");
    defer gpa.free(reflog);
    try out.appendSlice(gpa, reflog);
    // The root refs a session leaves, as git reads them in either format.
    for ([_][]const u8{ "ORIG_HEAD", "REBASE_HEAD" }) |name| {
        r.report_failures = false;
        defer r.report_failures = true;
        const value = r.run(io, &.{ "rev-parse", "--verify", "-q", name }) catch try gpa.dupe(u8, "(none)\n");
        defer gpa.free(value);
        try out.print(gpa, "{s} {s}", .{ name, value });
    }
    const staged = try r.run(io, &.{ "ls-files", "-s" });
    defer gpa.free(staged);
    try out.appendSlice(gpa, staged);
    const status = try r.run(io, &.{ "status", "--porcelain", "--untracked-files=all" });
    defer gpa.free(status);
    try out.appendSlice(gpa, status);
    const listed = try r.run(io, &.{ "ls-files", "-z" });
    defer gpa.free(listed);
    var files = std.mem.splitScalar(u8, listed, 0);
    while (files.next()) |name| {
        if (name.len == 0) continue;
        const bytes = r.dir.readFileAlloc(io, name, gpa, .limited(1 << 20)) catch continue;
        defer gpa.free(bytes);
        try out.print(gpa, "-- {s}\n{s}", .{ name, bytes });
    }
    const state = try stateFiles(gpa, io, r);
    defer gpa.free(state);
    try out.appendSlice(gpa, state);
    return out.toOwnedSlice(gpa);
}

fn expectSame(gpa: Allocator, io: Io, p: *Pair) !void {
    const theirs = try snapshot(gpa, io, &p.git);
    defer gpa.free(theirs);
    const ours = try snapshot(gpa, io, &p.ours);
    defer gpa.free(ours);
    try std.testing.expectEqualStrings(theirs, ours);
}

/// `git am <args>` over `mbox` on the git side; its exit code.
fn gitAm(gpa: Allocator, io: Io, p: *Pair, args: []const []const u8, mbox: []const u8) !u8 {
    var git_dir = try p.git.gitDir(io);
    defer git_dir.close(io);
    try git_dir.writeFile(io, .{ .sub_path = "relic-test.mbox", .data = mbox });
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(gpa);
    try argv.append(gpa, "am");
    try argv.appendSlice(gpa, args);
    try argv.append(gpa, ".git/relic-test.mbox");
    var c = try p.git.capture(io, argv.items);
    defer c.deinit(gpa);
    try git_dir.deleteFile(io, "relic-test.mbox");
    return c.code;
}

fn oursAm(gpa: Allocator, io: Io, p: *Pair, mbox: []const u8, options: am.Options) !?am.Stop {
    var repo = try Repository.open(gpa, io, p.ours.dir, .{});
    defer repo.deinit(io);
    var outcome = try am.start(gpa, io, &repo, &.{mbox}, options);
    defer outcome.deinit();
    if (outcome.stopped) |s| return .{ .number = s.number, .reason = s.reason, .subject = "" };
    return null;
}

test "a mailbox git format-patch wrote becomes the commits git am makes" {
    try testgit.eachRefFormat(struct {
        fn inFormat(format: testgit.RefFormat) !void {
            const gpa = std.testing.allocator;
            const io = std.testing.io;
            const mbox = try makeMailbox(gpa, io, &.{}, threeCommits);
            defer gpa.free(mbox);
            var p = try Pair.init(gpa, io, format);
            defer p.deinit();
            try setupPair(&p, io);
            try expect.equal(@as(u8, 0), try gitAm(gpa, io, &p, &.{}, mbox));
            try std.testing.expect((try oursAm(gpa, io, &p, mbox, .{ .committer = committer, .grants = .none })) == null);
            try expectSame(gpa, io, &p);
        }
    }.inFormat);
}

test "a malformed am.keepcr, am.threeway, am.messageid or mailinfo.scissors is refused, as git dies on it, where the default was taken" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const mbox = try makeMailbox(gpa, io, &.{}, threeCommits);
    defer gpa.free(mbox);
    for ([_][]const u8{ "am.keepcr", "am.threeway", "am.messageid", "mailinfo.scissors" }) |key| {
        var p = try Pair.init(gpa, io, .files);
        defer p.deinit();
        try setupPair(&p, io);
        try p.both(io, &.{ "config", key, "maybe" });
        std.testing.expect(try gitAm(gpa, io, &p, &.{}, mbox) != 0) catch |err| {
            std.debug.print("git am took {s} = maybe\n", .{key});
            return err;
        };
        expect.failure(error.NotABoolean, oursAm(gpa, io, &p, mbox, .{ .committer = committer, .grants = .none })) catch |err| {
            std.debug.print("{s} = maybe\n", .{key});
            return err;
        };
    }
}

test "keep, keep-non-patch, sign-off and message ids shape the commits as git's do" {
    try testgit.eachRefFormat(struct {
        fn inFormat(format: testgit.RefFormat) !void {
            const gpa = std.testing.allocator;
            const io = std.testing.io;
            const mbox = try makeMailbox(gpa, io, &.{"--thread"}, threeCommits);
            defer gpa.free(mbox);
            const variants = [_]struct { args: []const []const u8, options: am.Options }{
                .{ .args = &.{"-k"}, .options = .{ .committer = committer, .keep = .subject, .grants = .none } },
                .{ .args = &.{"--keep-non-patch"}, .options = .{ .committer = committer, .keep = .non_patch, .grants = .none } },
                .{ .args = &.{ "-s", "--message-id" }, .options = .{ .committer = committer, .signoff = true, .message_id = true, .grants = .none } },
                .{ .args = &.{"--committer-date-is-author-date"}, .options = .{ .committer = committer, .committer_date_is_author_date = true, .grants = .none } },
            };
            for (variants) |v| {
                // git spells the header it adds `Message-ID` since 2.41
                var p = try Pair.init(gpa, io, format);
                defer p.deinit();
                try setupPair(&p, io);
                try expect.equal(@as(u8, 0), try gitAm(gpa, io, &p, v.args, mbox));
                try std.testing.expect((try oursAm(gpa, io, &p, mbox, v.options)) == null);
                expectSame(gpa, io, &p) catch |err| {
                    std.debug.print("git am {any}\n", .{v.args});
                    return err;
                };
            }
        }
    }.inFormat);
}

fn addressless(io: Io, r: *testgit.Repo) !void {
    try r.writeFile(io, "new.txt", "brand new\n");
    try r.exec(io, &.{ "add", "new.txt" });
    try r.exec(io, &.{ "commit", "-q", "-m", "No address", "--author=alice <>" });
}

test "a mail whose author has no address is committed as its author's, as git's is" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const mbox = try makeMailbox(gpa, io, &.{}, addressless);
    defer gpa.free(mbox);
    var p = try Pair.init(gpa, io, .files);
    defer p.deinit();
    try setupPair(&p, io);
    try expect.equal(@as(u8, 0), try gitAm(gpa, io, &p, &.{}, mbox));
    try std.testing.expect((try oursAm(gpa, io, &p, mbox, .{ .committer = committer, .grants = .none })) == null);
    try expectSame(gpa, io, &p);
    const author = try p.ours.line(io, &.{ "log", "-1", "--format=%an <%ae>" });
    defer gpa.free(author);
    try std.testing.expectEqualStrings("alice <>", author);
}

test "a patch that does not apply stops both at the same mail with the same state, and either finishes the other's session" {
    try testgit.eachRefFormat(struct {
        fn inFormat(format: testgit.RefFormat) !void {
            const gpa = std.testing.allocator;
            const io = std.testing.io;
            const mbox = try makeMailbox(gpa, io, &.{}, threeCommits);
            defer gpa.free(mbox);
            for ([_]bool{ false, true }) |cross| {
                var p = try Pair.init(gpa, io, format);
                defer p.deinit();
                try setupPair(&p, io);
                // the target moved on where the third patch changes it
                try p.write(io, "other.txt", "alpha\nbeta\nGamma-ours\n");
                try p.both(io, &.{ "commit", "-q", "-a", "-m", "ours" });
                try std.testing.expect(try gitAm(gpa, io, &p, &.{}, mbox) != 0);
                const stop = (try oursAm(gpa, io, &p, mbox, .{ .committer = committer, .grants = .none })).?;
                try expect.equal(@as(usize, 3), stop.number);
                try expect.equal(am.StopReason.does_not_apply, stop.reason);
                try expectSame(gpa, io, &p);

                // resolve by hand, the same way on both sides
                try p.write(io, "other.txt", "alpha\nbeta\nGAMMA\n");
                try p.write(io, "base.txt", "one\nTWO\nthree\nfour\nfive\nsix\nseven\nEIGHT\n");
                try p.both(io, &.{ "add", "-A" });
                if (cross) {
                    // each tool continues the session the other stopped
                    var git_side = try Repository.open(gpa, io, p.git.dir, .{});
                    defer git_side.deinit(io);
                    var done = try am.proceed(gpa, io, &git_side, .{ .committer = committer, .grants = .none });
                    defer done.deinit();
                    try std.testing.expect(done.stopped == null);
                    try p.ours.exec(io, &.{ "am", "--continue" });
                } else {
                    try p.git.exec(io, &.{ "am", "--continue" });
                    var ours = try Repository.open(gpa, io, p.ours.dir, .{});
                    defer ours.deinit(io);
                    var done = try am.proceed(gpa, io, &ours, .{ .committer = committer, .grants = .none });
                    defer done.deinit();
                    try std.testing.expect(done.stopped == null);
                }
                try expectSame(gpa, io, &p);
            }
        }
    }.inFormat);
}

test "a session git am started with -C in any of git's integer spellings is finished by relic" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const mbox = try makeMailbox(gpa, io, &.{}, threeCommits);
    defer gpa.free(mbox);
    // `git apply`'s `-C` is `OPT_UNSIGNED`: base 0 and a size suffix.
    for ([_][]const u8{ "-C2", "-C0x2", "-C02", "-C+1", "-C0k" }) |context| {
        var p = try Pair.init(gpa, io, .files);
        defer p.deinit();
        try setupPair(&p, io);
        try p.write(io, "other.txt", "alpha\nbeta\nGamma-ours\n");
        try p.both(io, &.{ "commit", "-q", "-a", "-m", "ours" });
        try std.testing.expect(try gitAm(gpa, io, &p, &.{context}, mbox) != 0);
        try p.write(io, "other.txt", "alpha\nbeta\nGAMMA\n");
        try p.write(io, "base.txt", "one\nTWO\nthree\nfour\nfive\nsix\nseven\nEIGHT\n");
        try p.git.exec(io, &.{ "add", "-A" });
        var git_side = try Repository.open(gpa, io, p.git.dir, .{});
        defer git_side.deinit(io);
        errdefer std.debug.print("{s}\n", .{context});
        var done = try am.proceed(gpa, io, &git_side, .{ .committer = committer, .grants = .none });
        defer done.deinit();
        try std.testing.expect(done.stopped == null);
    }
}

test "a session git am started with -p in any of git's spellings is finished by relic, and one git refuses is refused" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const mbox = try makeMailbox(gpa, io, &.{}, threeCommits);
    defer gpa.free(mbox);
    // `git apply`'s `-p` is `strtol_i` of the whole word, not negative.
    const spellings = [_]struct { word: []const u8, ok: bool }{
        .{ .word = "-p1", .ok = true },    .{ .word = "-p+1", .ok = true },          .{ .word = "-p 1", .ok = true },
        .{ .word = "-p01", .ok = true },   .{ .word = "-p-1", .ok = false },         .{ .word = "-p1x", .ok = false },
        .{ .word = "-p0x1", .ok = false }, .{ .word = "-p2147483648", .ok = false }, .{ .word = "-p", .ok = false },
    };
    for (spellings) |spelling| {
        var p = try Pair.init(gpa, io, .files);
        defer p.deinit();
        try setupPair(&p, io);
        try p.write(io, "other.txt", "alpha\nbeta\nGamma-ours\n");
        try p.both(io, &.{ "commit", "-q", "-a", "-m", "ours" });
        errdefer std.debug.print("{s}\n", .{spelling.word});
        if (spelling.word.len == 2) {
            // git's parser takes no empty argument; the word is written by
            // hand into a session git stopped before its first patch.
            try std.testing.expect(try gitAm(gpa, io, &p, &.{"-p1x"}, mbox) != 0);
            try p.write(io, ".git/rebase-apply/apply-opt", " '-p'\n");
        } else try std.testing.expect(try gitAm(gpa, io, &p, &.{spelling.word}, mbox) != 0);
        try p.write(io, "other.txt", "alpha\nbeta\nGAMMA\n");
        try p.write(io, "base.txt", "one\nTWO\nthree\nfour\nfive\nsix\nseven\nEIGHT\n");
        try p.git.exec(io, &.{ "add", "-A" });
        var git_side = try Repository.open(gpa, io, p.git.dir, .{});
        defer git_side.deinit(io);
        if (!spelling.ok) {
            try expect.failure(error.UnsupportedApplyOption, am.proceed(gpa, io, &git_side, .{ .committer = committer, .grants = .none }));
            continue;
        }
        var done = try am.proceed(gpa, io, &git_side, .{ .committer = committer, .grants = .none });
        defer done.deinit();
        try std.testing.expect(done.stopped == null);
    }
}

test "a session whose next or last is no count git wrote is refused, where it ran to it" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const mbox = try makeMailbox(gpa, io, &.{}, threeCommits);
    defer gpa.free(mbox);
    // git holds each in an `int`: one past it, or below zero, git never wrote.
    const states = [_]struct { next: []const u8, last: []const u8 }{
        .{ .next = "1", .last = "2147483648" },
        .{ .next = "1", .last = "99999999999999" },
        .{ .next = "-1", .last = "3" },
        .{ .next = "2147483648", .last = "3" },
    };
    for (states) |state| {
        var p = try Pair.init(gpa, io, .files);
        defer p.deinit();
        try setupPair(&p, io);
        try p.write(io, "other.txt", "alpha\nbeta\nGamma-ours\n");
        try p.both(io, &.{ "commit", "-q", "-a", "-m", "ours" });
        try std.testing.expect(try gitAm(gpa, io, &p, &.{}, mbox) != 0);
        try p.write(io, ".git/rebase-apply/next", state.next);
        try p.write(io, ".git/rebase-apply/last", state.last);
        var git_side = try Repository.open(gpa, io, p.git.dir, .{});
        defer git_side.deinit(io);
        try expect.failure(error.MalformedState, am.skip(gpa, io, &git_side, .{ .committer = committer, .grants = .none }));
    }
}

test "the three-way fallback leaves git's conflict, and skip and abort put things back as git's do" {
    try testgit.eachRefFormat(struct {
        fn inFormat(format: testgit.RefFormat) !void {
            const gpa = std.testing.allocator;
            const io = std.testing.io;
            const mbox = try makeMailbox(gpa, io, &.{}, threeCommits);
            defer gpa.free(mbox);
            for ([_][]const u8{ "skip", "abort" }) |how| {
                var p = try Pair.init(gpa, io, format);
                defer p.deinit();
                try setupPair(&p, io);
                try p.write(io, "other.txt", "alpha\nbeta\nGamma-ours\n");
                try p.both(io, &.{ "commit", "-q", "-a", "-m", "ours" });
                try std.testing.expect(try gitAm(gpa, io, &p, &.{"--3way"}, mbox) != 0);
                const stop = (try oursAm(gpa, io, &p, mbox, .{ .committer = committer, .three_way = true, .grants = .none })).?;
                try expect.equal(am.StopReason.conflicts, stop.reason);
                try expectSame(gpa, io, &p);
                var ours = try Repository.open(gpa, io, p.ours.dir, .{});
                defer ours.deinit(io);
                if (std.mem.eql(u8, how, "skip")) {
                    try p.git.exec(io, &.{ "am", "--skip" });
                    var done = try am.skip(gpa, io, &ours, .{ .committer = committer, .grants = .none });
                    done.deinit();
                } else {
                    try p.git.exec(io, &.{ "am", "--abort" });
                    try am.abort(gpa, io, &ours, .{ .committer = committer, .grants = .none });
                }
                try expectSame(gpa, io, &p);
            }
        }
    }.inFormat);
}

fn changeThree(io: Io, r: *testgit.Repo) !void {
    try r.writeFile(io, "base.txt", "one\ntwo\nTHREE\nfour\nfive\nsix\nseven\neight\n");
    try r.exec(io, &.{ "commit", "-q", "-a", "-m", "three" });
}

test "the three-way fallback finds the blob an index line abbreviates among objects of other types, and stops where two blobs have the name, as git's does" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const mbox = try makeMailbox(gpa, io, &.{"--abbrev=4"}, changeThree);
    defer gpa.free(mbox);
    // `base.txt` is b00a0f1b, and each of these begins with b00a.
    try std.testing.expect(std.mem.find(u8, mbox, "\nindex b00a..") != null);
    const commit = "tree 4b825dc642cb6eb9a060e54bf8d69288fbee4904\nauthor Fixture <fixture@example.com> 101058 +0000\ncommitter Fixture <fixture@example.com> 1700000000 +0000\n\nsame digits\n";
    const blob = "7966\n";
    for ([_]struct { type: []const u8, bytes: []const u8, applies: bool }{
        .{ .type = "commit", .bytes = commit, .applies = true },
        .{ .type = "blob", .bytes = blob, .applies = false },
    }) |other| {
        var p = try Pair.init(gpa, io, .files);
        defer p.deinit();
        try setupPair(&p, io);
        for ([_]*testgit.Repo{ &p.git, &p.ours }) |r| {
            const named = try r.runInput(io, &.{ "hash-object", "-w", "-t", other.type, "--stdin" }, other.bytes);
            defer gpa.free(named);
            try std.testing.expect(std.mem.startsWith(u8, named, "b00a"));
        }
        // The context moved on, so the patch is merged.
        try p.write(io, "base.txt", "one\ntwo\nthree\nfour\nFIVE\nsix\nseven\neight\n");
        try p.both(io, &.{ "commit", "-q", "-a", "-m", "five" });
        try expect.equal(other.applies, try gitAm(gpa, io, &p, &.{"-3"}, mbox) == 0);
        const stop = try oursAm(gpa, io, &p, mbox, .{ .committer = committer, .three_way = true, .grants = .none });
        try expect.equal(@as(?am.StopReason, if (other.applies) null else .does_not_apply), if (stop) |at| at.reason else null);
        try expectSame(gpa, io, &p);
    }
}

/// The submodule `lib` recorded at the commit `digit` repeats, not checked
/// out.
fn recordLib(io: Io, r: *testgit.Repo, digit: u8) !void {
    try r.dir.createDirPath(io, "lib");
    var info: [128]u8 = undefined;
    const commit: [40]u8 = @splat(digit);
    try r.exec(io, &.{ "update-index", "--add", "--cacheinfo", try std.mem.print(&info, "160000,{s},lib", .{&commit}) });
}

fn moveLibAndThree(io: Io, r: *testgit.Repo) !void {
    try recordLib(io, r, '1');
    try r.exec(io, &.{ "commit", "-q", "-m", "lib" });
    try r.exec(io, &.{ "tag", "-f", "base" });
    try recordLib(io, r, '2');
    try r.writeFile(io, "base.txt", "one\ntwo\nTHREE\nfour\nfive\nsix\nseven\neight\n");
    try r.exec(io, &.{ "add", "base.txt" });
    try r.exec(io, &.{ "commit", "-q", "-m", "lib and three" });
}

test "the three-way fallback merges a patch that moves a submodule too, as git's does" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const mbox = try makeMailbox(gpa, io, &.{}, moveLibAndThree);
    defer gpa.free(mbox);
    // The mail as it is, and one whose submodule line names no whole commit.
    const cut = try std.mem.replaceOwned(u8, gpa, mbox, "-Subproject commit 1111", "-Subproject commit ");
    defer gpa.free(cut);
    for ([_][]const u8{ mbox, cut }, [_]bool{ true, false }) |mail, applies| {
        var p = try Pair.init(gpa, io, .files);
        defer p.deinit();
        try setupPair(&p, io);
        // The context moved on, so the patch is merged.
        try p.write(io, "base.txt", "one\ntwo\nthree\nfour\nFIVE\nsix\nseven\neight\n");
        for ([_]*testgit.Repo{ &p.git, &p.ours }) |r| {
            try recordLib(io, r, '1');
            try r.exec(io, &.{ "add", "base.txt" });
            try r.exec(io, &.{ "commit", "-q", "-m", "five" });
        }
        try expect.equal(applies, try gitAm(gpa, io, &p, &.{"-3"}, mail) == 0);
        const stop = try oursAm(gpa, io, &p, mail, .{ .committer = committer, .three_way = true, .grants = .none });
        try expect.equal(applies, stop == null);
        try expectSame(gpa, io, &p);
    }
}

/// Each side a cone-mode checkout of `in` with a sparse index, `out` one
/// entry in it.
fn sparsePair(gpa: Allocator, io: Io) !Pair {
    var p = try Pair.init(gpa, io, .files);
    errdefer p.deinit();
    for ([_][]const u8{ "in/f", "out/f", "out/deep/f", "top" }) |path| try p.write(io, path, "1\n2\n3\n4\n5\n6\n7\n8\n");
    try p.both(io, &.{ "add", "-A" });
    try p.both(io, &.{ "commit", "-q", "-m", "base" });
    try p.both(io, &.{ "sparse-checkout", "set", "--cone", "--sparse-index", "in" });
    for ([_]*testgit.Repo{ &p.git, &p.ours }) |r| {
        const collapsed = try r.run(io, &.{ "ls-files", "--sparse" });
        defer gpa.free(collapsed);
        try std.testing.expectEqualStrings("in/f\nout/\ntop\n", collapsed);
    }
    return p;
}

test "a session in a repository with a sparse index applies inside the cone and outside it, merges and goes on as git's does" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var source = try testgit.Repo.init(gpa, io, &.{});
    defer source.deinit();
    for ([_][]const u8{ "in/f", "out/f", "out/deep/f", "top" }) |path| try source.writeFile(io, path, "1\n2\n3\n4\n5\n6\n7\n8\n");
    try source.exec(io, &.{ "add", "-A" });
    try source.exec(io, &.{ "commit", "-q", "-m", "base" });
    try source.writeFile(io, "in/f", "1\n2\nTHREE\n4\n5\n6\n7\n8\n");
    try source.exec(io, &.{ "commit", "-q", "-a", "-m", "inside" });
    try source.writeFile(io, "out/f", "1\n2\nTHREE\n4\n5\n6\n7\n8\n");
    try source.exec(io, &.{ "commit", "-q", "-a", "-m", "outside" });
    const mbox = try source.run(io, &.{ "format-patch", "--stdout", "--no-signature", "HEAD~2" });
    defer gpa.free(mbox);

    for ([_]bool{ false, true }) |merged| {
        var p = try sparsePair(gpa, io);
        defer p.deinit();
        if (merged) {
            // The context moved on, so the first mail is merged.
            try p.write(io, "in/f", "1\n2\n3\n4\nFIVE\n6\n7\n8\n");
            try p.both(io, &.{ "commit", "-q", "-a", "-m", "ours" });
        }
        const args: []const []const u8 = if (merged) &.{"-3"} else &.{};
        try expect.equal(@as(u8, 0), try gitAm(gpa, io, &p, args, mbox));
        try std.testing.expect((try oursAm(gpa, io, &p, mbox, .{ .committer = committer, .three_way = merged, .grants = .none })) == null);
        try expectSame(gpa, io, &p);
    }
}

test "the three-way fallback reads the patch under --directory as the apply did, and a stray rebase-apply goes on abort and quit, as git's do" {
    try testgit.eachRefFormat(struct {
        fn inFormat(format: testgit.RefFormat) !void {
            const gpa = std.testing.allocator;
            const io = std.testing.io;
            const mbox = try makeMailbox(gpa, io, &.{}, threeCommits);
            defer gpa.free(mbox);
            var p = try Pair.init(gpa, io, format);
            defer p.deinit();
            try p.write(io, "sub/base.txt", "one\ntwo\nthree\nfour\nfive\nsix\nseven\neight\n");
            try p.write(io, "sub/other.txt", "alpha\nbeta\ngamma\n");
            try p.both(io, &.{ "add", "-A" });
            try p.both(io, &.{ "commit", "-q", "-m", "base, under sub" });
            try p.write(io, "sub/other.txt", "alpha\nbeta\nGamma-ours\n");
            try p.both(io, &.{ "commit", "-q", "-a", "-m", "ours" });
            try std.testing.expect(try gitAm(gpa, io, &p, &.{ "--3way", "--directory=sub" }, mbox) != 0);
            const stop = (try oursAm(gpa, io, &p, mbox, .{ .committer = committer, .three_way = true, .apply = .{ .directory = "sub" }, .grants = .none })).?;
            try expect.equal(am.StopReason.conflicts, stop.reason);
            try expectSame(gpa, io, &p);
            try p.git.exec(io, &.{ "am", "--abort" });
            {
                var ours = try Repository.open(gpa, io, p.ours.dir, .{});
                defer ours.deinit(io);
                try am.abort(gpa, io, &ours, .{ .committer = committer, .grants = .none });
            }
            try expectSame(gpa, io, &p);

            for ([_][]const u8{ "--abort", "--quit" }) |how| {
                try p.write(io, ".git/rebase-apply/stray", "left behind\n");
                try p.git.exec(io, &.{ "am", how });
                var ours = try Repository.open(gpa, io, p.ours.dir, .{});
                defer ours.deinit(io);
                if (std.mem.eql(u8, how, "--abort")) try am.abort(gpa, io, &ours, .{ .committer = committer, .grants = .none }) else try am.quit(io, &ours);
                try expect.failure(error.FileNotFound, p.ours.dir.statFile(io, ".git/rebase-apply", .{}));
                try expect.failure(error.NoAmInProgress, am.quit(io, &ours));
            }
        }
    }.inFormat);
}

fn mailWith(comptime headers: []const u8, comptime body: []const u8) []const u8 {
    return "From 0123456789abcdef0123456789abcdef01234567 Mon Sep 17 00:00:00 2001\n" ++ headers ++ "\n" ++ body;
}

const plain_patch =
    \\---
    \\ base.txt | 2 +-
    \\ 1 file changed, 1 insertion(+), 1 deletion(-)
    \\
    \\diff --git a/base.txt b/base.txt
    \\--- a/base.txt
    \\+++ b/base.txt
    \\@@ -1,3 +1,3 @@
    \\ one
    \\-two
    \\+TWO
    \\ three
    \\
;

test "mails in quoted-printable, base64, Latin-1, flowed and multipart text, with in-body headers and scissors, are read as git reads them" {
    try testgit.eachRefFormat(struct {
        fn inFormat(format: testgit.RefFormat) !void {
            const gpa = std.testing.allocator;
            const io = std.testing.io;
            const mails = [_]struct { mbox: []const u8, args: []const []const u8, options: am.Options }{
                .{ .mbox = mailWith("From: =?ISO-8859-1?Q?Ren=E9_Lat?= <rene@example.com>\nDate: Wed, 15 Nov 2023 10:00:00 +0100\nSubject: [PATCH] Quoted =?UTF-8?B?w6l0w6k=?=\nContent-Type: text/plain; charset=UTF-8\nContent-Transfer-Encoding: quoted-printable\n", "Caf=C3=A9 is =\nfolded.\n" ++ plain_patch), .args = &.{}, .options = .{ .committer = committer, .grants = .none } },
                .{ .mbox = mailWith("From: A Latin <latin@example.com>\nDate: Wed, 15 Nov 2023 10:00:00 -0500\nSubject: Latin body\nContent-Type: text/plain; charset=ISO-8859-1\nContent-Transfer-Encoding: 8bit\n", "Caf\xe9 in Latin-1.\n" ++ plain_patch), .args = &.{}, .options = .{ .committer = committer, .grants = .none } },
                .{ .mbox = mailWith("From: B64 <b64@example.com>\nDate: Wed, 15 Nov 2023 10:00:00 +0000\nSubject: Base64\nContent-Transfer-Encoding: base64\n", "QSBiYXNlNjQgYm9keS4KLS0tCiBiYXNlLnR4dCB8IDIgKy0KCmRpZmYgLS1naXQgYS9iYXNl\nLnR4dCBiL2Jhc2UudHh0Ci0tLSBhL2Jhc2UudHh0CisrKyBiL2Jhc2UudHh0CkBAIC0xLDMgKzEs\nMyBAQAogb25lCi10d28KK1RXTwogdGhyZWUK\n"), .args = &.{}, .options = .{ .committer = committer, .grants = .none } },
                .{ .mbox = mailWith("From: Sender <sender@example.com>\nDate: Wed, 15 Nov 2023 10:00:00 +0000\nSubject: [PATCH] Sent for someone\n", "From: Real Author <real@example.com>\nSubject: The real subject\n\nThe body.\n" ++ plain_patch), .args = &.{}, .options = .{ .committer = committer, .grants = .none } },
                .{ .mbox = mailWith("From: Cut <cut@example.com>\nDate: Wed, 15 Nov 2023 10:00:00 +0000\nSubject: Discussion\n", "Chatter to drop.\n\n-- >8 --\nSubject: After the scissors\n\nKept.\n" ++ plain_patch), .args = &.{"--scissors"}, .options = .{ .committer = committer, .scissors = true, .grants = .none } },
                .{ .mbox = mailWith("From: Flow <flow@example.com>\nDate: Wed, 15 Nov 2023 10:00:00 +0000\nSubject: Flowed\nContent-Type: text/plain; charset=UTF-8; format=flowed\n", "A line that is \nflowed together.\n" ++ plain_patch), .args = &.{}, .options = .{ .committer = committer, .grants = .none } },
                .{ .mbox = mailWith("From: Multi <multi@example.com>\nDate: Wed, 15 Nov 2023 10:00:00 +0000\nSubject: Multipart\nMIME-Version: 1.0\nContent-Type: multipart/mixed; boundary=\"XYZ\"\n", "This is a multi-part message in MIME format.\n--XYZ\nContent-Type: text/plain; charset=UTF-8\n\nThe text part.\n\n--XYZ\nContent-Type: text/x-patch; name=\"p.patch\"\nContent-Transfer-Encoding: 8bit\n\n" ++ plain_patch ++ "\n--XYZ--\n"), .args = &.{}, .options = .{ .committer = committer, .grants = .none } },
                .{ .mbox = mailWith("From: Empty <empty@example.com>\nDate: Wed, 15 Nov 2023 10:00:00 +0000\nSubject: Nothing\n", "No patch here.\n"), .args = &.{"--empty=keep"}, .options = .{ .committer = committer, .empty = .keep, .grants = .none } },
                .{ .mbox = mailWith("From: Empty <empty@example.com>\nDate: Wed, 15 Nov 2023 10:00:00 +0000\nSubject: Nothing\n", "No patch here.\n"), .args = &.{"--empty=drop"}, .options = .{ .committer = committer, .empty = .drop, .grants = .none } },
                .{ .mbox = mailWith("From: Empty <empty@example.com>\nDate: Wed, 15 Nov 2023 10:00:00 +0000\nSubject: Nothing\n", "No patch here.\n"), .args = &.{}, .options = .{ .committer = committer, .grants = .none } },
                .{ .mbox = mailWith("From: Spaces <spaces@example.com>\nDate: Wed, 15 Nov 2023 10:00:00 +0000\nSubject: Fix whitespace\n", "Body.\n---\ndiff --git a/base.txt b/base.txt\n--- a/base.txt\n+++ b/base.txt\n@@ -1,3 +1,4 @@\n one\n+trailing  \n two\n three\n"), .args = &.{"--whitespace=fix"}, .options = .{ .committer = committer, .apply = .{ .whitespace = .fix }, .grants = .none } },
            };
            for (mails, 0..) |m, i| {
                var p = try Pair.init(gpa, io, format);
                defer p.deinit();
                try setupPair(&p, io);
                const code = try gitAm(gpa, io, &p, m.args, m.mbox);
                const stop = oursAm(gpa, io, &p, m.mbox, m.options) catch |err| {
                    std.debug.print("mail {d}: {s} (git am exit {d})\n", .{ i, @errorName(err), code });
                    return err;
                };
                expect.equal(code == 0, stop == null) catch |err| {
                    std.debug.print("mail {d}: git am exit {d}\n", .{ i, code });
                    return err;
                };
                expectSame(gpa, io, &p) catch |err| {
                    std.debug.print("mail {d}\n", .{i});
                    return err;
                };
            }
        }
    }.inFormat);
}

test "a mail and its patch may be larger than a state file" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const mails = try makeMailbox(gpa, io, &.{}, threeCommits);
    defer gpa.free(mails);
    // What stands after the last mail's diff is in its patch too.
    const mbox = try gpa.alloc(u8, mails.len + (65 << 20));
    defer gpa.free(mbox);
    @memcpy(mbox[0..mails.len], mails);
    @memset(mbox[mails.len..], 'x');
    mbox[mbox.len - 1] = '\n';
    var p = try Pair.init(gpa, io, .files);
    defer p.deinit();
    try setupPair(&p, io);
    try expect.equal(@as(u8, 0), try gitAm(gpa, io, &p, &.{}, mbox));
    try std.testing.expect((try oursAm(gpa, io, &p, mbox, .{ .committer = committer, .grants = .none })) == null);
    try expectSame(gpa, io, &p);
}

/// What `am` held for a mailbox of `count` commits, applied as a rebase
/// has it apply them: at its most, and once it was done, the outcome's.
const Held = struct { peak: usize, kept: usize, mailbox: usize };

fn heldFor(gpa: Allocator, io: Io, count: usize) !Held {
    var r = try testgit.Repo.init(gpa, io, &.{});
    defer r.deinit();
    var stream: std.ArrayList(u8) = .empty;
    defer stream.deinit(gpa);
    const who = "committer Fixture <fixture@example.com> 1700000000 +0000";
    try stream.print(gpa, "commit refs/heads/main\nmark :1\n{s}\ndata 4\nbase\nM 100644 inline base\ndata 5\nbase\n\n", .{who});
    try stream.appendSlice(gpa, "reset refs/heads/topic\nfrom :1\n\n");
    var text: [1024]u8 = @splat('x');
    text[text.len - 1] = '\n';
    for (0..count) |i| {
        try stream.print(gpa, "commit refs/heads/topic\n{s}\ndata 7\nadd {d:0>3}\nM 100644 inline f{d:0>3}\ndata {d}\n{s}\n", .{ who, i, i, text.len, &text });
    }
    try stream.appendSlice(gpa, "done\n");
    gpa.free(try r.runInput(io, &.{ "fast-import", "--quiet", "--done" }, stream.items));
    try r.exec(io, &.{ "reset", "-q", "--hard", "main" });
    const mbox = try r.run(io, &.{ "format-patch", "--stdout", "--no-signature", "main..topic" });
    defer gpa.free(mbox);

    var repo = try Repository.open(gpa, io, r.dir, .{});
    defer repo.deinit(io);
    // Whether an allocation grows in place follows from what lies beside it.
    // Where none does, the peak follows from what was asked for.
    var no_resize = shakedown.alloc.NoResize.init(gpa);
    var counting: shakedown.alloc.Counting = .init(no_resize.allocator());
    var outcome = try am.start(counting.allocator(), io, &repo, &.{mbox}, .{ .committer = committer, .rebasing = true, .grants = .none });
    defer outcome.deinit();
    try std.testing.expect(outcome.stopped == null);
    try expect.equal(count, outcome.commits.len);
    return .{ .peak = counting.peak_bytes, .kept = counting.live_bytes, .mailbox = mbox.len };
}

test "a session holds one mail at a time: what more commits take is less than half their mail" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const once = try heldFor(gpa, io, 64);
    const twice = try heldFor(gpa, io, 128);
    errdefer std.debug.print("{any}\n{any}\n", .{ once, twice });
    for ([_]Held{ once, twice }) |held| try std.testing.expect(held.kept < held.mailbox / 4);
    try std.testing.expect(twice.peak < once.peak + (twice.mailbox - once.mailbox) / 2);
}

const shakedown = @import("shakedown");
const testing_io = @import("../testing/io.zig");
const settle = @import("../testing/every_cancel.zig").settle;

test "a cancel that lands in looking for a stray am directory is returned, not taken for no am" {
    const gpa = std.testing.allocator;
    var git = try testgit.Repo.init(gpa, std.testing.io, &.{});
    defer git.deinit();
    try git.exec(std.testing.io, &.{ "commit", "-q", "--allow-empty", "-m", "one" });
    const Quit = struct {
        git: *testgit.Repo,
        pub fn setUp(q: *@This(), _: *shakedown.FaultIo) !void {
            // A `rebase-apply` with no session in it, which `--quit` removes.
            try q.git.writeFile(std.testing.io, ".git/rebase-apply/patch", "stray\n");
        }
        pub fn run(q: *@This(), io: Io) !void {
            var repo = try repo_mod.Repository.open(std.testing.allocator, io, q.git.dir, .{});
            defer repo.deinit(io);
            var unwritable: testing_io.Unwritable = .init(std.testing.io, .{});
            _ = try repo.timestampResolution(unwritable.io());
            try am.quit(io, &repo);
        }
        pub fn check(_: *@This(), io: Io, result: anyerror!void, injected: ?shakedown.Injected) !void {
            try testing_io.cancelKept(io, result, injected);
        }
        pub fn tearDown(_: *@This()) void {}
    };
    var q: Quit = .{ .git = &git };
    try testing_io.everyCancel(gpa, std.testing.io, &q);
}

/// Two mails applied to a copy of `fixture` for each run.
const Apply = struct {
    fixture: *testgit.Repo,
    mbox: []const u8,
    before: usize,
    /// Where hooks may run; there is none in the repository.
    hooked: ?*const std.process.Environ.Map = null,
    copy: ?testgit.Repo = null,

    /// The lines of `HEAD`'s log, one for each commit.
    fn commits(git: *testgit.Repo) !usize {
        const log = try git.readFile(std.testing.io, ".git/logs/HEAD");
        defer std.testing.allocator.free(log);
        return std.mem.countScalar(u8, log, '\n');
    }
    pub fn setUp(a: *@This(), _: *shakedown.FaultIo) !void {
        a.copy = try testgit.Repo.copyOfUnrefreshed(std.testing.allocator, std.testing.io, a.fixture);
        try settle(std.testing.io, &a.copy.?);
    }
    pub fn run(a: *@This(), run_io: Io) !void {
        var repo = try repo_mod.Repository.open(std.testing.allocator, run_io, a.copy.?.dir, .{});
        defer repo.deinit(run_io);
        var unwritable: testing_io.Unwritable = .init(std.testing.io, .{});
        _ = try repo.timestampResolution(unwritable.io());
        const environ = a.hooked orelse {
            var outcome = try am.start(std.testing.allocator, run_io, &repo, &.{a.mbox}, .{ .committer = committer, .grants = .none });
            return outcome.deinit();
        };
        var runner = try repo.hookRunner(run_io, .{ .environ = environ }, .{ .output = .ignore });
        defer runner.deinit();
        var outcome = try am.start(std.testing.allocator, run_io, &repo, &.{a.mbox}, .{ .committer = committer, .grants = .{ .programs = null, .hooks = &runner, .filters = .none } });
        outcome.deinit();
    }
    pub fn check(a: *@This(), run_io: Io, result: anyerror!void, injected: ?shakedown.Injected) !void {
        try testing_io.cancelKept(run_io, result, injected);
        const made = try commits(&a.copy.?) - a.before;
        const next = a.copy.?.readFile(std.testing.io, ".git/rebase-apply/next") catch |err| switch (err) {
            error.FileNotFound => return,
            else => |e| return e,
        };
        defer std.testing.allocator.free(next);
        try expect.equal(made + 1, try std.fmt.parseInt(usize, std.mem.trim(u8, next, "\n"), 10));
    }
    pub fn tearDown(a: *@This()) void {
        if (a.copy) |*copy| copy.deinit();
        a.copy = null;
    }
};

/// The mails, and the repository they go to.
fn twoMails(gpa: std.mem.Allocator, io: Io) !struct { []const u8, testgit.Repo } {
    const mbox = try makeMailbox(gpa, io, &.{}, struct {
        fn build(build_io: Io, r: *testgit.Repo) !void {
            for ([_][]const u8{ "delta\n", "epsilon\n" }) |text| {
                try r.writeFile(build_io, "other.txt", text);
                try r.exec(build_io, &.{ "commit", "-q", "-a", "-m", "Other" });
            }
        }
    }.build);
    errdefer gpa.free(mbox);
    var fixture = try testgit.Repo.init(gpa, io, &.{});
    errdefer fixture.deinit();
    try baseFiles(io, &fixture);
    try fixture.exec(io, &.{ "add", "-A" });
    try fixture.exec(io, &.{ "commit", "-q", "-m", "base" });
    try fixture.slim(io);
    return .{ mbox, fixture };
}

fn cancelAm(range: shakedown.Shard) !void {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const mbox, var fixture = try twoMails(gpa, io);
    defer gpa.free(mbox);
    defer fixture.deinit();
    var apply: Apply = .{ .fixture = &fixture, .mbox = mbox, .before = try Apply.commits(&fixture) };
    try testing_io.everyCancelIn(gpa, io, &apply, range);
}

test "am canceled at any step has a patch in HEAD and is past its mail, or neither, 1 of 5" {
    try cancelAm(try testing_io.rangeOf(@src(), @embedFile("am_test.zig")));
}

test "am canceled at any step has a patch in HEAD and is past its mail, or neither, 2 of 5" {
    try cancelAm(try testing_io.rangeOf(@src(), @embedFile("am_test.zig")));
}

test "am canceled at any step has a patch in HEAD and is past its mail, or neither, 3 of 5" {
    try cancelAm(try testing_io.rangeOf(@src(), @embedFile("am_test.zig")));
}

test "am canceled at any step has a patch in HEAD and is past its mail, or neither, 4 of 5" {
    try cancelAm(try testing_io.rangeOf(@src(), @embedFile("am_test.zig")));
}

test "am canceled at any step has a patch in HEAD and is past its mail, or neither, 5 of 5" {
    try cancelAm(try testing_io.rangeOf(@src(), @embedFile("am_test.zig")));
}

test "am canceled as it looks for the hook that follows a commit is past its mail" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const mbox, var fixture = try twoMails(gpa, io);
    defer gpa.free(mbox);
    defer fixture.deinit();
    var environ = try testgit.programEnviron(gpa);
    defer environ.deinit();
    var apply: Apply = .{ .fixture = &fixture, .mbox = mbox, .before = try Apply.commits(&fixture), .hooked = &environ };
    const plan = [_]shakedown.IoPlan.Entry{.{ .at = .{ .nth = .{ .call = .dirAccess, .n = 1, .path = .{ .contains = "post-applypatch" } } }, .fault = .cancel, .times = 1 }};
    const faults = try shakedown.FaultIo.init(gpa, io, .{ .plan = &plan });
    defer faults.deinit();
    try apply.setUp(faults);
    defer apply.tearDown();
    const result = apply.run(faults.io());
    try expect.equal(@as(usize, 1), faults.fired().len);
    try apply.check(faults.io(), result, .{ .step = 0, .call = .dirAccess, .fault = .cancel });
}
