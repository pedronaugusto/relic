//! `apply` against `git apply`: the same patch, the same repository, and
//! the same working tree, index and `.rej` files afterwards, or the same
//! refusal with nothing changed.

const std = @import("std");
const expect = @import("shakedown").expect;
const repeat = @import("shakedown").corpus.repeat;
const shakedown = @import("shakedown");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const apply_mod = @import("apply.zig");
const fs = @import("../fs/fs.zig");
const repo_mod = @import("../repo/repo.zig");
const testgit = @import("../testing/git.zig");
const suite = @import("../testing/helpers.zig");
const testing_io = @import("../testing/io.zig");

const Repository = repo_mod.Repository;

/// Two repositories built by the same git commands: git applies to one and
/// relic to the other.
const Pair = struct {
    gpa: Allocator,
    git: testgit.Repo,
    ours: testgit.Repo,

    fn init(gpa: Allocator, io: Io) !Pair {
        var git = try testgit.Repo.init(gpa, io, &.{});
        errdefer git.deinit();
        const ours = try testgit.Repo.init(gpa, io, &.{});
        return .{ .gpa = gpa, .git = git, .ours = ours };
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

/// What a repository holds: every file the index or the working tree has,
/// with its type, executable bit and bytes, and the index's entries. One
/// `ls-files` lists both, each record tagged (`?` a file the index does
/// not have, `H`, `M` or `S` an index entry with its stage).
fn snapshot(gpa: Allocator, io: Io, r: *testgit.Repo) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    const listed = try r.run(io, &.{ "ls-files", "-t", "-s", "--cached", "--others", "-z" });
    defer gpa.free(listed);
    try out.appendSlice(gpa, "index:\n");
    var names: std.ArrayList([]const u8) = .empty;
    defer names.deinit(gpa);
    var it = std.mem.splitScalar(u8, listed, 0);
    while (it.next()) |record| {
        if (record.len == 0) continue;
        // An index entry's record names its path after a tab.
        const name = if (std.mem.startsWith(u8, record, "? ")) record[2..] else name: {
            try out.print(gpa, "{s}\n", .{record});
            const tab = std.mem.findScalar(u8, record, '\t') orelse return error.TestUnexpectedResult;
            break :name record[tab + 1 ..];
        };
        if (names.items.len > 0 and std.mem.eql(u8, names.items[names.items.len - 1], name)) continue;
        try names.append(gpa, name);
    }
    try out.appendSlice(gpa, "files:\n");
    for (names.items) |name| {
        const stat = r.dir.statFile(io, name, .{ .follow_symlinks = false }) catch |err| switch (err) {
            // A file where a directory of its path was: std's stat says
            // NotDir on Linux and FileNotFound elsewhere.
            error.FileNotFound, error.NotDir => {
                try out.print(gpa, "{s} missing\n", .{name});
                continue;
            },
            else => return err,
        };
        switch (stat.kind) {
            .sym_link => {
                var buf: [1024]u8 = undefined;
                const n = try r.dir.readLink(io, name, &buf);
                try out.print(gpa, "{s} link {s}\n", .{ name, buf[0..n] });
            },
            .file => {
                const bytes = try r.dir.readFileAlloc(io, name, gpa, .limited(1 << 20));
                defer gpa.free(bytes);
                const exec = builtin.target.os.tag != .windows and stat.permissions.toMode() & 0o100 != 0;
                try out.print(gpa, "{s} {s} {d}\n", .{ name, if (exec) "exec" else "file", bytes.len });
                try out.appendSlice(gpa, bytes);
                try out.append(gpa, '\n');
            },
            else => try out.print(gpa, "{s} {s}\n", .{ name, @tagName(stat.kind) }),
        }
    }
    return out.toOwnedSlice(gpa);
}

const Verdict = enum { clean, unclean, refused };

/// Apply `patch` with `git apply <args>` on one side and `apply` with
/// `options` on the other, and require the same verdict and the same
/// repositories afterwards.
fn compare(p: *Pair, io: Io, patch: []const u8, args: []const []const u8, options: apply_mod.Options) !void {
    const gpa = p.gpa;
    var git_dir = try p.git.gitDir(io);
    defer git_dir.close(io);
    try git_dir.writeFile(io, .{ .sub_path = "relic-test.patch", .data = patch });
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(gpa);
    try argv.append(gpa, "apply");
    try argv.appendSlice(gpa, args);
    try argv.append(gpa, ".git/relic-test.patch");
    var captured = try p.git.capture(io, argv.items);
    defer captured.deinit(gpa);
    const git_verdict: Verdict = switch (captured.code) {
        0 => .clean,
        1 => .unclean,
        else => .refused,
    };

    var repo = try Repository.open(gpa, io, p.ours.dir, .{});
    defer repo.deinit(io);
    var ours_verdict: Verdict = undefined;
    if (apply_mod.apply(gpa, io, &repo, patch, options)) |outcome_const| {
        var outcome = outcome_const;
        defer outcome.deinit();
        ours_verdict = if (outcome.clean()) .clean else .unclean;
    } else |err| switch (err) {
        error.PatchDoesNotApply => ours_verdict = .unclean,
        error.OutOfMemory => return err,
        else => ours_verdict = .refused,
    }
    // git apply exits 1 for a patch that does not apply and 128 for one it
    // cannot read or will not take; relic names both
    if (git_verdict != ours_verdict) {
        std.debug.print("git apply {s}: exit {d}\n{s}\nrelic: {s}\npatch:\n{s}\n", .{ if (args.len > 0) args[0] else "", captured.code, captured.stderr, @tagName(ours_verdict), patch });
        return error.TestExpectedEqual;
    }
    try git_dir.deleteFile(io, "relic-test.patch");
    const theirs = try snapshot(gpa, io, &p.git);
    defer gpa.free(theirs);
    const ours = try snapshot(gpa, io, &p.ours);
    defer gpa.free(ours);
    if (!std.mem.eql(u8, theirs, ours)) {
        std.debug.print("git apply {any}: exit {d}\n{s}\npatch:\n{s}\n", .{ args, captured.code, captured.stderr, patch });
    }
    try std.testing.expectEqualStrings(theirs, ours);
}

/// Put both repositories back at `base`, clean.
fn reset(p: *Pair, io: Io) !void {
    try p.both(io, &.{ "reset", "-q", "--hard", "base" });
    try p.both(io, &.{ "clean", "-q", "-f", "-d", "-x" });
}

const lines_a = "alpha\nbeta\ngamma\ndelta\nepsilon\nzeta\neta\ntheta\niota\nkappa\nlambda\nmu\nnu\nxi\nomicron\npi\nrho\nsigma\ntau\nupsilon\n";

fn setupBase(p: *Pair, io: Io) !void {
    try p.write(io, "a.txt", lines_a);
    try p.write(io, "b.txt", "one\ntwo\nthree\n");
    try p.write(io, "dir/c.txt", "c1\nc2\nc3\nc4\nc5\nc6\n");
    try p.write(io, "run.sh", "#!/bin/sh\necho hi\n");
    try p.write(io, "bin.dat", repeat("\x00\x01\x02binary\x00", 30));
    try p.both(io, &.{ "add", "-A" });
    try p.both(io, &.{ "commit", "-q", "-m", "base" });
    try p.both(io, &.{ "tag", "base" });
}

/// A patch git makes from the base to what `change` leaves, with `args`
/// for its `diff`; both sides are put back at the base afterwards.
fn makePatch(p: *Pair, io: Io, diff_args: []const []const u8, change: *const fn (*Pair, Io) anyerror!void) ![]u8 {
    try change(p, io);
    try p.git.exec(io, &.{ "add", "-A" });
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(p.gpa);
    try argv.appendSlice(p.gpa, &.{ "diff", "--cached" });
    try argv.appendSlice(p.gpa, diff_args);
    try argv.append(p.gpa, "base");
    const patch = try p.git.run(io, argv.items);
    try reset(p, io);
    return patch;
}

fn changeMany(p: *Pair, io: Io) !void {
    const r = &p.git;
    try r.writeFile(io, "a.txt", "ALPHA\nbeta\ngamma\ndelta\nepsilon\nzeta\neta\ntheta\nIOTA\nkappa\nlambda\nmu\nnu\nxi\nomicron\npi\nrho\nsigma\ntau\nupsilon\nphi\n");
    try r.writeFile(io, "new/file.txt", "created\n");
    try r.dir.deleteFile(io, "b.txt");
    try r.exec(io, &.{ "mv", "dir/c.txt", "dir/moved.txt" });
    try r.writeFile(io, "dir/moved.txt", "c1\nc2\nc3\nC4\nc5\nc6\n");
    try r.exec(io, &.{ "update-index", "--chmod=+x", "run.sh" });
    try r.writeFile(io, "bin.dat", repeat("\x00\x01\x02binary\x00", 29) ++ "\x00changed!");
}

test {
    _ = @import("input.zig");
}

test "a file is not put in the index beside a directory of its name, nor the other way round" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const made = "\nnew file mode 100644\n--- /dev/null\n+++ b/";
    const below = "diff --git a/n/x b/n/x" ++ made ++ "n/x\n@@ -0,0 +1 @@\n+new\n";
    const above = "diff --git a/n b/n" ++ made ++ "n\n@@ -0,0 +1 @@\n+new\n";
    for ([_]struct { []const u8, []const u8, []const u8 }{
        .{ "n", below, "n/x" },
        .{ "n/x", above, "n" },
    }) |case| {
        const held, const patch, const new = case;
        for ([_]struct { []const []const u8, apply_mod.Options }{
            .{ &.{"--cached"}, .{ .target = .cached, .grants = .none } },
            .{ &.{"--index"}, .{ .target = .index, .grants = .none } },
            .{ &.{"-N"}, .{ .intent_to_add = true, .grants = .none } },
        }) |way| {
            var p = try Pair.init(gpa, io);
            defer p.deinit();
            try p.write(io, held, "held\n");
            try p.both(io, &.{ "add", "-A" });
            try p.both(io, &.{ "commit", "-q", "-m", "base" });
            // Nothing in the working tree is in the way.
            for ([_]*testgit.Repo{ &p.git, &p.ours }) |r| {
                try r.dir.deleteFile(io, held);
                if (std.mem.eql(u8, held, "n/x")) try r.dir.deleteDir(io, "n");
            }

            var git_dir = try p.git.gitDir(io);
            defer git_dir.close(io);
            try git_dir.writeFile(io, .{ .sub_path = "relic-test.patch", .data = patch });
            var captured = try p.git.capture(io, &.{ "apply", way[0][0], ".git/relic-test.patch" });
            defer captured.deinit(gpa);
            try expect.equal(@as(@TypeOf(captured.code), 128), captured.code);

            var repo = try Repository.open(gpa, io, p.ours.dir, .{});
            defer repo.deinit(io);
            var diag: apply_mod.Diagnostic = .init(gpa);
            defer diag.deinit();
            var options = way[1];
            options.diagnostics = &diag;
            try expect.failure(error.PatchDoesNotApply, apply_mod.apply(gpa, io, &repo, patch, options));
            try expect.equal(apply_mod.Reason.already_in_index, diag.failures.items[0].reason);

            const theirs = try p.git.run(io, &.{ "ls-files", "-s" });
            defer gpa.free(theirs);
            const ours = try p.ours.run(io, &.{ "ls-files", "-s" });
            defer gpa.free(ours);
            try std.testing.expectEqualStrings(theirs, ours);
            // git has written the file by the time its index refuses it.
            try expect.failure(error.FileNotFound, p.ours.dir.access(io, new, .{}));
        }
    }

    // One that takes the other away has room.
    var p = try Pair.init(gpa, io);
    defer p.deinit();
    try p.write(io, "n", "held\n");
    try p.both(io, &.{ "add", "-A" });
    try p.both(io, &.{ "commit", "-q", "-m", "base" });
    const gone = "diff --git a/n b/n\ndeleted file mode 100644\n--- a/n\n+++ /dev/null\n@@ -1 +0,0 @@\n-held\n";
    try compare(&p, io, gone ++ below, &.{"--cached"}, .{ .target = .cached, .grants = .none });
}

test "a file missing from the working tree comes back as its own directory's attributes have it" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var p = try Pair.init(gpa, io);
    defer p.deinit();
    try p.write(io, "enc/.gitattributes", "*.txt working-tree-encoding=UTF-16BE\n*.crlf text eol=crlf\n");
    try p.write(io, "enc/a.txt", "\x00o\x00n\x00e\x00\n");
    try p.write(io, "enc/b.crlf", "one\r\n");
    try p.write(io, "z.txt", "one\n");
    try p.both(io, &.{ "add", "-A" });
    try p.both(io, &.{ "commit", "-q", "-m", "base" });
    try p.both(io, &.{ "tag", "base" });
    // The last file of the patch is in another directory than those.
    const patch = try makePatch(&p, io, &.{}, struct {
        fn change(q: *Pair, i: Io) anyerror!void {
            try q.git.writeFile(i, "enc/a.txt", "\x00t\x00w\x00o\x00\n");
            try q.git.writeFile(i, "enc/b.crlf", "two\r\n");
            try q.git.writeFile(i, "z.txt", "two\n");
        }
    }.change);
    defer gpa.free(patch);
    for ([_]bool{ true, false }) |check| {
        for ([_]*testgit.Repo{ &p.git, &p.ours }) |r| {
            for ([_][]const u8{ "enc/a.txt", "enc/b.crlf" }) |name| try r.dir.deleteFile(io, name);
        }
        const args: []const []const u8 = if (check) &.{ "--index", "--check" } else &.{"--index"};
        try compare(&p, io, patch, args, .{ .target = .index, .check = check, .grants = .none });
    }
}

test "a patch that takes files away and makes others, canceled anywhere, is applied whole, the index with it, or not at all" {
    const gpa = std.testing.allocator;
    const Sweep = struct {
        source: testgit.Repo,
        patch: []const u8,
        before: []const u8,
        after: []const u8,
        copy: ?testgit.Repo = null,

        pub fn setUp(s: *@This(), _: *shakedown.FaultIo) !void {
            const io = std.testing.io;
            s.copy = try testgit.Repo.copyOfUnrefreshed(gpa, io, &s.source);
            // One time for each run, the index after its files.
            const at: Io.Timestamp = .{ .nanoseconds = @as(i96, testgit.fixture_date) * std.time.ns_per_s };
            for ([_][]const u8{ "d1/a", "d2/b", "e", "keep" }) |name| {
                try fs.setTimestamps(io, s.copy.?.dir, name, .{ .modify_timestamp = .{ .new = at } });
            }
            try fs.setTimestamps(io, s.copy.?.dir, ".git/index", .{ .modify_timestamp = .{ .new = .{ .nanoseconds = at.nanoseconds + 10 * std.time.ns_per_s } } });
            // The patch puts a file in it.
            try s.copy.?.dir.createDir(io, "empty", .default_dir);
        }
        pub fn tearDown(s: *@This()) void {
            if (s.copy) |*c| c.deinit();
            s.copy = null;
        }
        pub fn run(s: *@This(), io: Io) !void {
            var repo = try Repository.open(gpa, io, s.copy.?.dir, .{});
            defer repo.deinit(io);
            var unwritable: testing_io.Unwritable = .init(std.testing.io, .{});
            _ = try repo.timestampResolution(unwritable.io());
            var outcome = try apply_mod.apply(gpa, io, &repo, s.patch, .{ .target = .index, .grants = .none });
            outcome.deinit();
        }
        pub fn check(s: *@This(), io: Io, result: anyerror!void, injected: ?shakedown.Injected) !void {
            // No old file stands aside, and the index has what the files do.
            const now = try snapshot(gpa, std.testing.io, &s.copy.?);
            defer gpa.free(now);
            const whole = std.mem.eql(u8, now, s.after);
            if (!whole) {
                try std.testing.expectEqualStrings(s.before, now);
                // The directories made for a file go with it, and no other.
                try expect.failure(error.FileNotFound, s.copy.?.dir.access(std.testing.io, "n", .{}));
                try s.copy.?.dir.access(std.testing.io, "empty", .{});
            }
            if (result) |_| try std.testing.expect(whole) else |_| {}
            try testing_io.cancelKept(io, result, injected);
        }
    };
    const io = std.testing.io;
    var p = try Pair.init(gpa, io);
    defer p.deinit();
    for ([_][]const u8{ "d1/a", "d2/b", "e", "keep" }) |name| try p.write(io, name, "one\n");
    try p.both(io, &.{ "add", "-A" });
    try p.both(io, &.{ "commit", "-q", "-m", "base" });
    try p.both(io, &.{ "tag", "base" });
    const patch = try makePatch(&p, io, &.{}, struct {
        fn change(q: *Pair, i: Io) anyerror!void {
            try q.git.exec(i, &.{ "rm", "-q", "-r", "d1", "d2", "e" });
            try q.git.writeFile(i, "e/f", "two\n");
            try q.git.writeFile(i, "empty/g", "two\n");
            try q.git.writeFile(i, "n/deep/h", "two\n");
        }
    }.change);
    defer gpa.free(patch);
    const before = try snapshot(gpa, io, &p.git);
    defer gpa.free(before);
    try compare(&p, io, patch, &.{"--index"}, .{ .target = .index, .grants = .none });
    const after = try snapshot(gpa, io, &p.git);
    defer gpa.free(after);
    try reset(&p, io);
    var s: Sweep = .{ .source = p.ours, .patch = patch, .before = before, .after = after };
    try testing_io.everyCancel(gpa, io, &s);
}

test "a patch with every kind of change applies as git applies it, to the working tree, the index or the index alone" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var p = try Pair.init(gpa, io);
    defer p.deinit();
    try setupBase(&p, io);
    const patch = try makePatch(&p, io, &.{ "-M", "--binary" }, changeMany);
    defer gpa.free(patch);
    try compare(&p, io, patch, &.{}, .{ .grants = .none });
    try reset(&p, io);
    try compare(&p, io, patch, &.{"--index"}, .{ .target = .index, .grants = .none });
    try reset(&p, io);
    try compare(&p, io, patch, &.{"--cached"}, .{ .target = .cached, .grants = .none });
    try reset(&p, io);
    try compare(&p, io, patch, &.{"--check"}, .{ .check = true, .grants = .none });
    // applied, then taken back out with -R
    try reset(&p, io);
    try compare(&p, io, patch, &.{"--index"}, .{ .target = .index, .grants = .none });
    try compare(&p, io, patch, &.{ "-R", "--index" }, .{ .target = .index, .reverse = true, .grants = .none });
}

fn shiftA(p: *Pair, io: Io) !void {
    const shifted = "added 1\nadded 2\nadded 3\n" ++ lines_a;
    try p.write(io, "a.txt", shifted);
}

fn changeA(p: *Pair, io: Io) !void {
    try p.git.writeFile(io, "a.txt", "alpha\nbeta\ngamma\nDELTA\nepsilon\nzeta\neta\ntheta\niota\nkappa\nlambda\nmu\nNU\nxi\nomicron\npi\nrho\nsigma\ntau\nupsilon\n");
}

test "a hunk that moved is found at its offset, and one whose context changed is rejected into a .rej as git rejects it" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var p = try Pair.init(gpa, io);
    defer p.deinit();
    try setupBase(&p, io);
    const patch = try makePatch(&p, io, &.{}, changeA);
    defer gpa.free(patch);

    try shiftA(&p, io);
    try compare(&p, io, patch, &.{}, .{ .grants = .none });

    // the second hunk's context is gone: refused whole, or rejected alone
    try reset(&p, io);
    const broken = "alpha\nbeta\ngamma\ndelta\nepsilon\nzeta\neta\ntheta\niota\nkappa\nLAMBDA\nMU\nnu\nXI\nomicron\npi\nrho\nsigma\ntau\nupsilon\n";
    try p.write(io, "a.txt", broken);
    try compare(&p, io, patch, &.{}, .{ .grants = .none });
    try compare(&p, io, patch, &.{"--reject"}, .{ .reject = true, .grants = .none });

    // with one line of context required, a reduced context still fits
    try reset(&p, io);
    const near = "alpha\nbeta\ngamma\ndelta\nepsilon\nzeta\neta\ntheta\niota\nkappa\nlambda\nmu\nnu\nxi\nomicron\nPI\nrho\nsigma\ntau\nupsilon\n";
    try p.write(io, "a.txt", near);
    try compare(&p, io, patch, &.{"-C1"}, .{ .min_context = 1, .grants = .none });
    try reset(&p, io);
    try p.write(io, "a.txt", near);
    try compare(&p, io, patch, &.{"-C3"}, .{ .min_context = 3, .grants = .none });
}

test "a patch that does not apply falls back to a three-way merge with git's stages and markers" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var p = try Pair.init(gpa, io);
    defer p.deinit();
    try setupBase(&p, io);
    const patch = try makePatch(&p, io, &.{}, changeA);
    defer gpa.free(patch);
    // ours changed the same line: a conflict
    try p.write(io, "a.txt", "alpha\nbeta\ngamma\nDelta-ours\nepsilon\nzeta\neta\ntheta\niota\nkappa\nlambda\nmu\nnu\nxi\nomicron\npi\nrho\nsigma\ntau\nupsilon\n");
    try p.both(io, &.{ "add", "a.txt" });
    try compare(&p, io, patch, &.{"--3way"}, .{ .three_way = true, .grants = .none });
    // ours changed a line the patch's context needs: merged cleanly
    try reset(&p, io);
    try p.write(io, "a.txt", "alpha\nbeta\nGAMMA\ndelta\nepsilon\nZETA\neta\ntheta\niota\nkappa\nlambda\nmu\nnu\nxi\nomicron\npi\nrho\nsigma\ntau\nupsilon\n");
    try p.both(io, &.{ "add", "a.txt" });
    try compare(&p, io, patch, &.{"--3way"}, .{ .three_way = true, .grants = .none });
    try reset(&p, io);
    try p.write(io, "a.txt", "alpha\nbeta\ngamma\nDelta-ours\nepsilon\nzeta\neta\ntheta\niota\nkappa\nlambda\nmu\nnu\nxi\nomicron\npi\nrho\nsigma\ntau\nupsilon\n");
    try p.both(io, &.{ "add", "a.txt" });
    try compare(&p, io, patch, &.{ "--3way", "--theirs" }, .{ .three_way = true, .resolve = .theirs, .grants = .none });
}

test "whitespace errors are warned of, refused or fixed, and changed whitespace in the context is overlooked when asked" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var p = try Pair.init(gpa, io);
    defer p.deinit();
    try setupBase(&p, io);
    const patch = "diff --git a/b.txt b/b.txt\n--- a/b.txt\n+++ b/b.txt\n@@ -1,3 +1,5 @@\n one\n+trailing   \n+ \tspace before tab\n two\n three\n";
    try compare(&p, io, patch, &.{}, .{ .grants = .none });
    try reset(&p, io);
    try compare(&p, io, patch, &.{"--whitespace=fix"}, .{ .whitespace = .fix, .grants = .none });
    try reset(&p, io);
    try compare(&p, io, patch, &.{"--whitespace=error"}, .{ .whitespace = .@"error", .grants = .none });
    try reset(&p, io);
    try compare(&p, io, patch, &.{"--whitespace=nowarn"}, .{ .whitespace = .nowarn, .grants = .none });
    // the file's context has different spacing from the patch's
    try reset(&p, io);
    try p.write(io, "b.txt", "one  \ntwo\nthree\n");
    try compare(&p, io, patch, &.{}, .{ .grants = .none });
    try compare(&p, io, patch, &.{"--ignore-space-change"}, .{ .ignore_space_change = true, .grants = .none });
}

test "traditional patches, strip counts, directories, limits and an empty input are read as git reads them" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var p = try Pair.init(gpa, io);
    defer p.deinit();
    try setupBase(&p, io);
    const traditional = "--- b.txt.orig\t2024-01-01 00:00:00.000000000 +0000\n+++ b.txt\t2024-01-01 00:00:01.000000000 +0000\n@@ -1,3 +1,3 @@\n one\n-two\n+TWO\n three\n";
    try compare(&p, io, traditional, &.{}, .{ .grants = .none });
    try reset(&p, io);
    const deep = "--- x/y/dir/c.txt\n+++ x/y/dir/c.txt\n@@ -1,2 +1,2 @@\n-c1\n+C1\n c2\n";
    try compare(&p, io, deep, &.{"-p3"}, .{ .strip = 3, .grants = .none });
    try reset(&p, io);
    const plain = "diff --git a/c.txt b/c.txt\n--- a/c.txt\n+++ b/c.txt\n@@ -1,2 +1,2 @@\n-c1\n+C1\n c2\n";
    try compare(&p, io, plain, &.{"--directory=dir"}, .{ .directory = "dir", .grants = .none });
    try reset(&p, io);
    try compare(&p, io, plain, &.{ "--directory=dir", "--exclude=dir/*" }, .{ .directory = "dir", .limits = &.{.{ .pattern = "dir/*", .include = false }}, .grants = .none });
    try reset(&p, io);
    try compare(&p, io, "nothing here\n", &.{}, .{ .grants = .none });
    try compare(&p, io, "nothing here\n", &.{"--allow-empty"}, .{ .allow_empty = true, .grants = .none });
    try reset(&p, io);
    const zero = "diff --git a/b.txt b/b.txt\n--- a/b.txt\n+++ b/b.txt\n@@ -2,0 +3 @@ two\n+inserted\n";
    try compare(&p, io, zero, &.{"--unidiff-zero"}, .{ .unidiff_zero = true, .grants = .none });
    try reset(&p, io);
    const miscounted = "diff --git a/b.txt b/b.txt\n--- a/b.txt\n+++ b/b.txt\n@@ -1,9 +1,9 @@\n one\n-two\n+TWO\n three\n";
    try compare(&p, io, miscounted, &.{"--recount"}, .{ .recount = true, .grants = .none });
}

test "an index line naming longer names than the repository's, and a quoted name holding a NUL, are read as git reads them" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var p = try Pair.init(gpa, io);
    defer p.deinit();
    try setupBase(&p, io);
    // 41 hex digits each side: past SHA-1's names, so git reads no index
    // line, and so no mode from it either.
    const long = "diff --git a/b.txt b/b.txt\nindex 11111111111111111111111111111111111111111..22222222222222222222222222222222222222222 100755\n--- a/b.txt\n+++ b/b.txt\n@@ -1,3 +1,3 @@\n one\n-two\n+TWO\n three\n";
    try compare(&p, io, long, &.{}, .{ .grants = .none });
    try reset(&p, io);
    // git keeps a name as a C string: `\000` inside the quotes ends it.
    const nul = "diff --git \"a/n\\000ul\" \"b/n\\000ul\"\nnew file mode 100644\n--- /dev/null\n+++ \"b/n\\000ul\"\n@@ -0,0 +1 @@\n+x\n";
    try compare(&p, io, nul, &.{}, .{ .grants = .none });
    try reset(&p, io);
    const traditional_nul = "--- /dev/null\n+++ \"b/t\\000ail\"\n@@ -0,0 +1 @@\n+x\n";
    try compare(&p, io, traditional_nul, &.{}, .{ .grants = .none });
}

test "a corrupt patch is refused by name and changes nothing" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var p = try Pair.init(gpa, io);
    defer p.deinit();
    try setupBase(&p, io);
    try compare(&p, io, "diff --git a/b.txt b/b.txt\n--- a/b.txt\n+++ b/b.txt\n@@ -1,3 +1,3 @@\n one\n-two\n+TWO\n", &.{}, .{ .grants = .none });
    try compare(&p, io, "@@ -1 +1 @@\n-one\n+ONE\n", &.{}, .{ .grants = .none });
    try compare(&p, io, "diff --git a/b.txt b/b.txt\nindex 1111111..2222222 100644\n", &.{}, .{ .grants = .none });
}

test "a hunk placed past what an int holds lands where git's lands it" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var p = try Pair.init(gpa, io);
    defer p.deinit();
    try setupBase(&p, io);
    // Git for Windows reads a position into a 32-bit `unsigned long` and
    // calls a wider one corrupt; elsewhere it is cut to an `int` as here.
    const wide = [_][]const u8{ "9223372036854775808", "18446744073709551615", "4294967297", "2147483649" };
    const positions = if (builtin.target.os.tag == .windows) wide[3..] else wide[0..];
    for (positions) |at| {
        const forward = try gpa.print("diff --git a/b.txt b/b.txt\n--- a/b.txt\n+++ b/b.txt\n@@ -1,3 +{s},3 @@\n one\n-two\n+TWO\n three\n", .{at});
        defer gpa.free(forward);
        try compare(&p, io, forward, &.{}, .{ .grants = .none });
        try reset(&p, io);
        const backward = try gpa.print("diff --git a/b.txt b/b.txt\n--- a/b.txt\n+++ b/b.txt\n@@ -{s},3 +1,3 @@\n one\n-TWO\n+two\n three\n", .{at});
        defer gpa.free(backward);
        try p.write(io, "b.txt", "one\nTWO\nthree\n");
        try compare(&p, io, backward, &.{"-R"}, .{ .reverse = true, .grants = .none });
        try reset(&p, io);
    }
    // A literal stating more than any object may be is refused, not tried.
    try compare(&p, io, "diff --git a/bin.dat b/bin.dat\nindex 1111111..2222222 100644\nGIT binary patch\nliteral 8000000000\nzcmV?d00001\n\nliteral 0\nHcmV?d00001\n\n", &.{}, .{ .grants = .none });
}

/// A random edit of `lines`: lines changed, removed and added.
fn randomEdit(gpa: Allocator, random: std.Random, lines: []const []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    for (lines) |line| {
        const roll = random.uintLessThan(u8, 10);
        switch (roll) {
            0 => {}, // removed
            1 => try out.print(gpa, "{s} changed\n", .{line}),
            2 => {
                try out.print(gpa, "{s}\n", .{line});
                try out.print(gpa, "inserted {d}\n", .{random.int(u16)});
            },
            else => try out.print(gpa, "{s}\n", .{line}),
        }
    }
    return out.toOwnedSlice(gpa);
}

fn randomFile(gpa: Allocator, random: std.Random, words: []const []const u8) ![][]const u8 {
    const n = 4 + random.uintLessThan(usize, 30);
    const lines = try gpa.alloc([]const u8, n);
    for (lines) |*l| l.* = words[random.uintLessThan(usize, words.len)];
    return lines;
}

fn joinLines(gpa: Allocator, lines: []const []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    for (lines) |l| try out.print(gpa, "{s}\n", .{l});
    return out.toOwnedSlice(gpa);
}

test "git apply and relic leave the same tree, index and rejects over generated patches and drifted targets, first batch" {
    try corpus(0, 5);
}

test "git apply and relic leave the same tree, index and rejects over generated patches and drifted targets, second batch" {
    try corpus(5, 10);
}

test "git apply and relic leave the same tree, index and rejects over generated patches and drifted targets, third batch" {
    try corpus(10, 15);
}

fn corpus(first: u64, end: u64) !void {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const words = [_][]const u8{ "{", "}", "", "return x;", "int a = 1;", "if (y) {", "  z();", "\tz();", "/* note */", "end", "begin", "trailing  ", " \tmixed", "        eight" };
    var p = try Pair.init(gpa, io);
    defer p.deinit();
    var seed: u64 = first;
    while (seed < end) : (seed += 1) {
        var prng: std.Random.DefaultPrng = .init(seed);
        const random = prng.random();
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const a = arena.allocator();
        // a fresh base each seed, on top of the last
        const names = [_][]const u8{ "f0.c", "f1.c", "sub/f2.c" };
        var bases: [names.len][][]const u8 = undefined;
        for (names, 0..) |name, i| {
            bases[i] = try randomFile(a, random, &words);
            try p.write(io, name, try joinLines(a, bases[i]));
        }
        try p.both(io, &.{ "add", "-A" });
        try p.both(io, &.{ "commit", "-q", "--allow-empty", "-m", "seed" });
        try p.both(io, &.{ "tag", "-f", "base" });
        // the change the patch carries
        for (names, 0..) |name, i| try p.git.writeFile(io, name, try randomEdit(a, random, bases[i]));
        try p.git.exec(io, &.{ "add", "-A" });
        const contexts = [_][]const u8{ "-U0", "-U1", "-U3" };
        const context = contexts[random.uintLessThan(usize, 3)];
        const patch = try p.git.run(io, &.{ "diff", "--cached", context, "base" });
        defer gpa.free(patch);
        try reset(&p, io);
        const variants = [_]struct { args: []const []const u8, options: apply_mod.Options, drift: bool }{
            .{ .args = &.{}, .options = .{ .grants = .none }, .drift = false },
            .{ .args = &.{}, .options = .{ .grants = .none }, .drift = true },
            .{ .args = &.{"--reject"}, .options = .{ .reject = true, .grants = .none }, .drift = true },
            .{ .args = &.{"--index"}, .options = .{ .target = .index, .grants = .none }, .drift = false },
            .{ .args = &.{"-C1"}, .options = .{ .min_context = 1, .grants = .none }, .drift = true },
            .{ .args = &.{"--3way"}, .options = .{ .three_way = true, .grants = .none }, .drift = true },
            .{ .args = &.{"--whitespace=fix"}, .options = .{ .whitespace = .fix, .grants = .none }, .drift = true },
            .{ .args = &.{"--ignore-whitespace"}, .options = .{ .ignore_space_change = true, .grants = .none }, .drift = true },
            .{ .args = &.{ "-R", "--reject" }, .options = .{ .reverse = true, .reject = true, .grants = .none }, .drift = true },
            .{ .args = &.{"--cached"}, .options = .{ .target = .cached, .grants = .none }, .drift = true },
        };
        for (variants) |v| {
            var args: std.ArrayList([]const u8) = .empty;
            try args.appendSlice(a, v.args);
            var options = v.options;
            if (std.mem.eql(u8, context, "-U0")) {
                try args.append(a, "--unidiff-zero");
                options.unidiff_zero = true;
            }
            if (v.drift) {
                // the target moved on: lines added at the top, one line
                // somewhere changed
                for (names, 0..) |name, i| {
                    var drifted: std.ArrayList(u8) = .empty;
                    const extra = random.uintLessThan(usize, 4);
                    for (0..extra) |k| try drifted.print(a, "drift {d}\n", .{k});
                    const touch = random.uintLessThan(usize, bases[i].len + 4);
                    for (bases[i], 0..) |l, k| {
                        if (k == touch) {
                            try drifted.print(a, "{s} drifted\n", .{l});
                        } else if (k == touch + 1 and random.boolean()) {
                            // the same line with its spacing changed
                            try drifted.print(a, " {s}\t\n", .{l});
                        } else try drifted.print(a, "{s}\n", .{l});
                    }
                    try p.write(io, name, drifted.items);
                }
                if (v.options.three_way or v.options.target == .cached) try p.both(io, &.{ "add", "-A" });
            }
            compare(&p, io, patch, args.items, options) catch |err| {
                std.debug.print("seed {d}, variant {any}\n", .{ seed, v.args });
                return err;
            };
            try reset(&p, io);
        }
    }
}

fn changeModesAndLinks(p: *Pair, io: Io) !void {
    const r = &p.git;
    try r.exec(io, &.{ "update-index", "--chmod=+x", "b.txt" });
    try r.dir.symLink(io, "a.txt", "link", .{});
    try r.exec(io, &.{ "add", "link" });
    try r.writeFile(io, "copy.txt", lines_a ++ "copied tail\n");
}

test "mode changes, symlinks and copies apply as git applies them" {
    // Windows has no executable bit, and Git for Windows keeps a link as a
    // file (core.symlinks is false there): neither side has what this applies.
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var p = try Pair.init(gpa, io);
    defer p.deinit();
    try setupBase(&p, io);
    const patch = try makePatch(&p, io, &.{ "-C", "--find-copies-harder" }, changeModesAndLinks);
    defer gpa.free(patch);
    try std.testing.expect(std.mem.find(u8, patch, "copy from a.txt") != null);
    try compare(&p, io, patch, &.{}, .{ .grants = .none });
    try reset(&p, io);
    try compare(&p, io, patch, &.{"--index"}, .{ .target = .index, .grants = .none });
    try compare(&p, io, patch, &.{ "-R", "--index" }, .{ .target = .index, .reverse = true, .grants = .none });
}

/// Apply `patch` on both sides and require both to refuse it, both
/// repositories to be left alike, and `.git/outside/secret`, what a link
/// points at, untouched.
fn expectBothRefuse(p: *Pair, io: Io, patch: []const u8) !void {
    const gpa = p.gpa;
    var git_dir = try p.git.gitDir(io);
    defer git_dir.close(io);
    try git_dir.writeFile(io, .{ .sub_path = "relic-test.patch", .data = patch });
    var captured = try p.git.capture(io, &.{ "apply", ".git/relic-test.patch" });
    defer captured.deinit(gpa);
    try git_dir.deleteFile(io, "relic-test.patch");
    if (captured.code == 0) {
        std.debug.print("git applied a patch it should refuse:\n{s}\n", .{patch});
        return error.TestUnexpectedResult;
    }
    var repo = try Repository.open(gpa, io, p.ours.dir, .{});
    defer repo.deinit(io);
    if (apply_mod.apply(gpa, io, &repo, patch, .{ .grants = .none })) |outcome_const| {
        var outcome = outcome_const;
        outcome.deinit();
        std.debug.print("relic applied a patch git refuses ({s}):\n{s}\n", .{ captured.stderr, patch });
        return error.TestUnexpectedResult;
    } else |err| switch (err) {
        error.OutOfMemory => return err,
        else => {},
    }
    const theirs = try snapshot(gpa, io, &p.git);
    defer gpa.free(theirs);
    const ours = try snapshot(gpa, io, &p.ours);
    defer gpa.free(ours);
    try std.testing.expectEqualStrings(theirs, ours);
    for ([_]*testgit.Repo{ &p.git, &p.ours }) |r| {
        const secret = try r.readFile(io, ".git/outside/secret");
        defer gpa.free(secret);
        try std.testing.expectEqualStrings("secret\n", secret);
    }
}

test "a patch that reads, removes or writes past a symbolic link is refused as git refuses it" {
    // Git for Windows keeps a link as a file (core.symlinks is false there),
    // so there is no link to write past.
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var p = try Pair.init(gpa, io);
    defer p.deinit();
    // The link points out of the working tree, at a directory git does not
    // track: what a hostile history would point at `..` or `/`.
    for ([_]*testgit.Repo{ &p.git, &p.ours }) |r| {
        try r.writeFile(io, ".git/outside/secret", "secret\n");
        try r.dir.symLink(io, ".git/outside", "link", .{});
    }
    try p.write(io, "b.txt", "one\n");
    try p.both(io, &.{ "add", "-A" });
    try p.both(io, &.{ "commit", "-q", "-m", "base" });
    try p.both(io, &.{ "tag", "base" });

    const patches = [_][]const u8{
        // Read through the link into a tracked file.
        "diff --git a/link/secret b/stolen\nsimilarity index 100%\ncopy from link/secret\ncopy to stolen\n",
        "diff --git a/link/secret b/stolen\nsimilarity index 100%\nrename from link/secret\nrename to stolen\n",
        // Remove what the link points at.
        "diff --git a/link/secret b/link/secret\ndeleted file mode 100644\n--- a/link/secret\n+++ /dev/null\n@@ -1 +0,0 @@\n-secret\n",
        // Write through it.
        "diff --git a/link/secret b/link/secret\n--- a/link/secret\n+++ b/link/secret\n@@ -1 +1 @@\n-secret\n+changed\n",
        // A link the patch makes, then a file written through it.
        "diff --git a/l2 b/l2\nnew file mode 120000\n--- /dev/null\n+++ b/l2\n@@ -0,0 +1 @@\n+.git/outside\n\\ No newline at end of file\n" ++
            "diff --git a/l2/secret b/l2/secret\n--- a/l2/secret\n+++ b/l2/secret\n@@ -1 +1 @@\n-secret\n+changed\n",
    };
    for (patches) |patch| {
        try expectBothRefuse(&p, io, patch);
        try reset(&p, io);
    }
}

test "a patch that names an invalid path is refused as git refuses it" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var p = try Pair.init(gpa, io);
    defer p.deinit();
    for ([_]*testgit.Repo{ &p.git, &p.ours }) |r| try r.writeFile(io, ".git/outside/secret", "secret\n");
    try p.write(io, "b.txt", "one\n");
    try p.both(io, &.{ "add", "-A" });
    try p.both(io, &.{ "commit", "-q", "-m", "base" });
    try p.both(io, &.{ "tag", "base" });

    const patches = [_][]const u8{
        // Names no working tree may hold.
        "diff --git a/../escape b/../escape\nnew file mode 100644\n--- /dev/null\n+++ b/../escape\n@@ -0,0 +1 @@\n+x\n",
        "diff --git a/.git/config b/.git/config\nnew file mode 100644\n--- /dev/null\n+++ b/.git/config\n@@ -0,0 +1 @@\n+x\n",
        // A `.gitmodules` that is a link, in two spellings.
        "diff --git a/.gitmodules b/.gitmodules\nnew file mode 120000\n--- /dev/null\n+++ b/.gitmodules\n@@ -0,0 +1 @@\n+/etc/passwd\n\\ No newline at end of file\n",
        "diff --git a/sub/.GITMODULES b/sub/.GITMODULES\nnew file mode 120000\n--- /dev/null\n+++ b/sub/.GITMODULES\n@@ -0,0 +1 @@\n+/etc/passwd\n\\ No newline at end of file\n",
    };
    for (patches) |patch| {
        try expectBothRefuse(&p, io, patch);
        try reset(&p, io);
    }
    // A `.gitmodules` that is a file is anyone's to add.
    try compare(&p, io, "diff --git a/.gitmodules b/.gitmodules\nnew file mode 100644\n--- /dev/null\n+++ b/.gitmodules\n@@ -0,0 +1 @@\n+x\n", &.{}, .{ .grants = .none });
}

test "line endings, the whitespace attribute, intent to add, no-add and include are honoured as git honours them" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var p = try Pair.init(gpa, io);
    defer p.deinit();
    try p.write(io, ".gitattributes", "*.crlf text eol=crlf\n*.loose whitespace=-trailing-space\n");
    try p.write(io, "w.crlf", "one\r\ntwo\r\nthree\r\n");
    try p.write(io, "x.loose", "a\nb\n");
    try p.write(io, "b.txt", "one\ntwo\nthree\n");
    try p.both(io, &.{ "add", "-A" });
    try p.both(io, &.{ "commit", "-q", "-m", "base" });
    try p.both(io, &.{ "tag", "base" });
    try p.both(io, &.{ "checkout", "-q", "--", "." });
    const crlf = "diff --git a/w.crlf b/w.crlf\n--- a/w.crlf\n+++ b/w.crlf\n@@ -1,3 +1,3 @@\n one\n-two\n+TWO\n three\n";
    try compare(&p, io, crlf, &.{}, .{ .grants = .none });
    try reset(&p, io);
    try compare(&p, io, crlf, &.{"--index"}, .{ .target = .index, .grants = .none });
    try reset(&p, io);
    const loose = "diff --git a/x.loose b/x.loose\n--- a/x.loose\n+++ b/x.loose\n@@ -1,2 +1,3 @@\n a\n+trail   \n b\n";
    try compare(&p, io, loose, &.{"--whitespace=error"}, .{ .whitespace = .@"error", .grants = .none });
    try reset(&p, io);
    const create = "diff --git a/n.txt b/n.txt\nnew file mode 100644\n--- /dev/null\n+++ b/n.txt\n@@ -0,0 +1 @@\n+new\n";
    try compare(&p, io, create, &.{"-N"}, .{ .intent_to_add = true, .grants = .none });
    try reset(&p, io);
    const mixed = "diff --git a/b.txt b/b.txt\n--- a/b.txt\n+++ b/b.txt\n@@ -1,3 +1,3 @@\n one\n-two\n+TWO\n three\n" ++ create;
    try compare(&p, io, mixed, &.{"--no-add"}, .{ .no_add = true, .grants = .none });
    try reset(&p, io);
    try compare(&p, io, mixed, &.{"--include=n.*"}, .{ .limits = &.{.{ .pattern = "n.*", .include = true }}, .grants = .none });
    try reset(&p, io);
    const no_eol = "diff --git a/b.txt b/b.txt\n--- a/b.txt\n+++ b/b.txt\n@@ -1,3 +1,3 @@\n one\n two\n-three\n+three\n\\ No newline at end of file\n";
    try compare(&p, io, no_eol, &.{}, .{ .grants = .none });
    try compare(&p, io, no_eol, &.{"-R"}, .{ .reverse = true, .grants = .none });
    try reset(&p, io);
    try compare(&p, io, no_eol, &.{"--inaccurate-eof"}, .{ .inaccurate_eof = true, .grants = .none });
}

test "a patch's name reaches the working tree only as a checked path" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var p = try Pair.init(gpa, io);
    defer p.deinit();
    try p.ours.writeFile(io, ".git/victim", "kept\n");
    try p.write(io, "b.txt", "one\n");
    try p.both(io, &.{ "add", "-A" });
    try p.both(io, &.{ "commit", "-q", "-m", "base" });
    // A deletion of a path git's verify_path refuses: read as the old file,
    // then removed, before the checked path.
    const patch = "diff --git a/.git/victim b/.git/victim\ndeleted file mode 100644\n--- a/.git/victim\n+++ /dev/null\n@@ -1 +0,0 @@\n-kept\n";
    var repo = try Repository.open(gpa, io, p.ours.dir, .{});
    defer repo.deinit(io);
    if (apply_mod.apply(gpa, io, &repo, patch, .{ .grants = .none })) |outcome_const| {
        var outcome = outcome_const;
        outcome.deinit();
    } else |err| switch (err) {
        error.OutOfMemory => return err,
        else => {},
    }
    const kept = try p.ours.readFile(io, ".git/victim");
    defer gpa.free(kept);
    try std.testing.expectEqualStrings("kept\n", kept);
}

/// Apply `patch` with `options` in `r` and require `PatchDoesNotApply`,
/// `path` refused for `reason`, with nothing in the repository moved.
fn expectRefused(io: Io, r: *testgit.Repo, patch: []const u8, options: apply_mod.Options, path: []const u8, reason: apply_mod.Reason) !void {
    const gpa = std.testing.allocator;
    const before = try snapshot(gpa, io, r);
    defer gpa.free(before);
    var repo = try Repository.open(gpa, io, r.dir, .{});
    defer repo.deinit(io);
    var diagnostic: apply_mod.Diagnostic = .init(gpa);
    defer diagnostic.deinit();
    var asked = options;
    asked.diagnostics = &diagnostic;
    try expect.failure(error.PatchDoesNotApply, apply_mod.apply(gpa, io, &repo, patch, asked));
    try expect.equal(@as(usize, 1), diagnostic.failures.items.len);
    try std.testing.expectEqualStrings(path, diagnostic.failures.items[0].path);
    try expect.equal(reason, diagnostic.failures.items[0].reason);
    const after = try snapshot(gpa, io, r);
    defer gpa.free(after);
    try std.testing.expectEqualStrings(before, after);
}

const change_b = "diff --git a/b.txt b/b.txt\n--- a/b.txt\n+++ b/b.txt\n@@ -1,3 +1,3 @@\n-one\n+ONE\n two\n three\n";

fn creation(comptime path: []const u8) []const u8 {
    return "diff --git a/" ++ path ++ " b/" ++ path ++ "\nnew file mode 100644\n--- /dev/null\n+++ b/" ++ path ++ "\n@@ -0,0 +1 @@\n+new\n";
}

test "a file with no room in the working tree refuses the patch before any file moves" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var r = try testgit.Repo.init(gpa, io, &.{});
    defer r.deinit();
    try r.writeFile(io, "b.txt", "one\ntwo\nthree\n");
    try r.exec(io, &.{ "add", "-A" });
    try r.exec(io, &.{ "commit", "-q", "-m", "base" });
    // Changes of its own that no object holds.
    try r.writeFile(io, "b.txt", "one\ntwo\nthree\nfour, uncommitted\n");
    try r.writeFile(io, "a/keep", "untracked\n");
    try r.writeFile(io, "a.file", "untracked\n");
    try expectRefused(io, &r, comptime creation("a") ++ change_b, .{ .grants = .none }, "a", .already_in_worktree);
    try expectRefused(io, &r, comptime creation("a.file/y") ++ change_b, .{ .grants = .none }, "a.file/y", .already_in_worktree);
    try expectRefused(io, &r, comptime creation("n") ++ creation("n/y") ++ change_b, .{ .grants = .none }, "n", .already_in_worktree);
    try expectRefused(io, &r, comptime creation("a") ++ change_b, .{ .check = true, .grants = .none }, "a", .already_in_worktree);
    // Under `reject` the file with no room is the one left out.
    var repo = try Repository.open(gpa, io, r.dir, .{});
    defer repo.deinit(io);
    var outcome = try apply_mod.apply(gpa, io, &repo, comptime creation("a") ++ change_b, .{ .reject = true, .grants = .none });
    defer outcome.deinit();
    try expect.equal(apply_mod.File.Status.rejected, outcome.files[0].status);
    try expect.equal(apply_mod.File.Status.applied, outcome.files[1].status);
    const kept = try r.readFile(io, "a/keep");
    defer gpa.free(kept);
    try std.testing.expectEqualStrings("untracked\n", kept);
    const changed = try r.readFile(io, "b.txt");
    defer gpa.free(changed);
    try std.testing.expectEqualStrings("ONE\ntwo\nthree\nfour, uncommitted\n", changed);
}

test "a file takes the place of a directory the patch empties, and a directory a file's, as git's apply has them" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var p = try Pair.init(gpa, io);
    defer p.deinit();
    try p.write(io, "b.txt", "one\n");
    try p.write(io, "dir/sub/c.txt", "c\n");
    try p.write(io, "dir/d.txt", "d\n");
    try p.both(io, &.{ "add", "-A" });
    try p.both(io, &.{ "commit", "-q", "-m", "base" });
    try p.both(io, &.{ "tag", "base" });
    const swapped = "diff --git a/dir/sub/c.txt b/dir/sub/c.txt\ndeleted file mode 100644\n--- a/dir/sub/c.txt\n+++ /dev/null\n@@ -1 +0,0 @@\n-c\n" ++
        "diff --git a/dir/d.txt b/dir/d.txt\ndeleted file mode 100644\n--- a/dir/d.txt\n+++ /dev/null\n@@ -1 +0,0 @@\n-d\n" ++
        "diff --git a/b.txt b/b.txt\ndeleted file mode 100644\n--- a/b.txt\n+++ /dev/null\n@@ -1 +0,0 @@\n-one\n" ++
        comptime creation("dir") ++ creation("b.txt/in");
    try compare(&p, io, swapped, &.{}, .{ .grants = .none });
    try reset(&p, io);
    try compare(&p, io, swapped, &.{"--index"}, .{ .target = .index, .grants = .none });
}

test "under reject a deletion with a hunk that finds no place leaves its file, and the rest of the patch applies" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var r = try testgit.Repo.init(gpa, io, &.{});
    defer r.deinit();
    try r.writeFile(io, "f", "");
    try r.writeFile(io, "b.txt", "one\ntwo\nthree\n");
    try r.exec(io, &.{ "add", "-A" });
    try r.exec(io, &.{ "commit", "-q", "-m", "base" });
    const deletion = "diff --git a/f b/f\ndeleted file mode 100644\n--- a/f\n+++ /dev/null\n@@ -1 +0,0 @@\n-hello\n";
    const reversed_creation = "diff --git a/f b/f\nnew file mode 100644\n--- /dev/null\n+++ b/f\n@@ -0,0 +1 @@\n+hello\n";
    for ([_]bool{ false, true }) |reverse| {
        var repo = try Repository.open(gpa, io, r.dir, .{});
        defer repo.deinit(io);
        var outcome = try apply_mod.apply(gpa, io, &repo, if (reverse) reversed_creation else deletion ++ change_b, .{ .reject = true, .reverse = reverse, .grants = .none });
        defer outcome.deinit();
        try expect.equal(apply_mod.File.Status.rejected, outcome.files[0].status);
        const left = try r.readFile(io, "f");
        defer gpa.free(left);
        try std.testing.expectEqualStrings("", left);
        const changed = try r.readFile(io, "b.txt");
        defer gpa.free(changed);
        try std.testing.expectEqualStrings("ONE\ntwo\nthree\n", changed);
    }
}

test "context is trimmed only as far as the hunk's images hold it, whatever the hunk counts" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var r = try testgit.Repo.init(gpa, io, &.{});
    defer r.deinit();
    try r.writeFile(io, "b.txt", "one\ntwo\nthree\n");
    try r.exec(io, &.{ "add", "-A" });
    try r.exec(io, &.{ "commit", "-q", "-m", "base" });
    const head = "diff --git a/b.txt b/b.txt\n--- a/b.txt\n+++ b/b.txt\n";
    // An empty context line a marker follows is counted by the header and
    // is in neither image, as in git.
    const unheld = "\n\\ No newline at end of file\n";
    const hunks = [_]struct { text: []const u8, min_context: usize }{
        .{ .text = head ++ "@@ -1,2 +1 @@\n-x\n" ++ unheld, .min_context = 0 },
        .{ .text = head ++ "@@ -1,3 +1,2 @@\n-x\n" ++ unheld ++ unheld, .min_context = 1 },
        .{ .text = head ++ "@@ -1,2 +1 @@\n" ++ unheld ++ "-x\n", .min_context = 0 },
        // The line to remove is no context, and is not trimmed as one.
        .{ .text = head ++ "@@ -1,2 +1,2 @@\n-x\n+y\n" ++ unheld, .min_context = 0 },
    };
    for (hunks) |hunk| try expectRefused(io, &r, hunk.text, .{ .min_context = hunk.min_context, .grants = .none }, "b.txt", .does_not_apply);
    // A hunk of context alone, which `recount` lets through.
    try expectRefused(io, &r, head ++ "@@ -1,2 +1,2 @@\n p\n q\n", .{ .min_context = 1, .recount = true, .grants = .none }, "b.txt", .does_not_apply);
}

test "with the index a file past a symbolic link does not match its entry, and what the link holds stays" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var r = try testgit.Repo.init(gpa, io, &.{});
    defer r.deinit();
    try r.writeFile(io, "data/f", "one\n");
    try r.writeFile(io, "b.txt", "one\ntwo\nthree\n");
    try r.exec(io, &.{ "add", "-A" });
    try r.exec(io, &.{ "commit", "-q", "-m", "base" });
    try r.dir.rename("data", r.dir, ".git/outside", io);
    try r.dir.symLink(io, ".git/outside", "data", .{ .is_directory = true });
    const patches = [_][]const u8{
        "diff --git a/data/f b/data/f\ndeleted file mode 100644\n--- a/data/f\n+++ /dev/null\n@@ -1 +0,0 @@\n-one\n",
        "diff --git a/data/f b/data/f\n--- a/data/f\n+++ b/data/f\n@@ -1 +1 @@\n-one\n+ONE\n",
        "diff --git a/data/f b/moved\nsimilarity index 100%\nrename from data/f\nrename to moved\n",
    };
    for (patches) |patch| {
        const with_b = try std.mem.concat(gpa, u8, &.{ patch, change_b });
        defer gpa.free(with_b);
        try expectRefused(io, &r, with_b, .{ .target = .index, .grants = .none }, "data/f", .does_not_match_index);
        const outside = try r.readFile(io, ".git/outside/f");
        defer gpa.free(outside);
        try std.testing.expectEqualStrings("one\n", outside);
    }
}

test "a file created or renamed onto a path in conflict takes its place and the index remembers its sides, and the old file of a patch in conflict is refused, as in git's apply" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var p = try Pair.init(gpa, io);
    defer p.deinit();
    try setupBase(&p, io);
    const create = comptime creation("n.txt");
    const rename = "diff --git a/b.txt b/n.txt\nsimilarity index 100%\nrename from b.txt\nrename to n.txt\n";
    const Case = struct { conflict: []const u8 = "n.txt", patch: []const u8 = create, args: []const []const u8, options: apply_mod.Options, remembered: bool = true };
    const cases = [_]Case{
        .{ .args = &.{"--index"}, .options = .{ .target = .index, .grants = .none } },
        .{ .args = &.{"--cached"}, .options = .{ .target = .cached, .grants = .none } },
        .{ .args = &.{ "--index", "--3way" }, .options = .{ .target = .index, .three_way = true, .grants = .none } },
        .{ .args = &.{"-N"}, .options = .{ .intent_to_add = true, .grants = .none } },
        .{ .patch = rename, .args = &.{"--index"}, .options = .{ .target = .index, .grants = .none } },
        .{ .patch = rename, .args = &.{"--cached"}, .options = .{ .target = .cached, .grants = .none } },
        .{ .conflict = "b.txt", .patch = rename, .args = &.{"--index"}, .options = .{ .target = .index, .grants = .none }, .remembered = false },
        .{ .conflict = "b.txt", .patch = change_b, .args = &.{"--cached"}, .options = .{ .target = .cached, .grants = .none }, .remembered = false },
    };
    for (cases, 0..) |case, n| {
        errdefer std.debug.print("conflict case {d}\n", .{n});
        try reset(&p, io);
        for ([_]*testgit.Repo{ &p.git, &p.ours }) |repo| {
            const blob = try repo.line(io, &.{ "rev-parse", "HEAD:a.txt" });
            defer gpa.free(blob);
            const entries = try gpa.print("0 {0s}\t{1s}\n100644 {0s} 1\t{1s}\n100644 {0s} 2\t{1s}\n100644 {0s} 3\t{1s}\n", .{ blob, case.conflict });
            defer gpa.free(entries);
            gpa.free(try repo.runInput(io, &.{ "update-index", "--index-info" }, entries));
        }
        try compare(&p, io, case.patch, case.args, case.options);
        const theirs = try p.git.run(io, &.{ "ls-files", "--resolve-undo" });
        defer gpa.free(theirs);
        const ours = try p.ours.run(io, &.{ "ls-files", "--resolve-undo" });
        defer gpa.free(ours);
        try expect.equal(case.remembered, theirs.len != 0);
        try std.testing.expectEqualStrings(theirs, ours);
    }
}

test "intent to add says nothing with the index as a target, as in git's apply" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var p = try Pair.init(gpa, io);
    defer p.deinit();
    try setupBase(&p, io);
    const patch = change_b ++ "diff --git a/run.sh b/run.sh\ndeleted file mode 100644\n--- a/run.sh\n+++ /dev/null\n@@ -1,2 +0,0 @@\n-#!/bin/sh\n-echo hi\n" ++
        comptime creation("n.txt");
    try compare(&p, io, patch, &.{ "--index", "-N" }, .{ .target = .index, .intent_to_add = true, .grants = .none });
    try reset(&p, io);
    try compare(&p, io, patch, &.{ "--cached", "-N" }, .{ .target = .cached, .intent_to_add = true, .grants = .none });
    try reset(&p, io);
    try compare(&p, io, patch, &.{ "--3way", "-N" }, .{ .three_way = true, .intent_to_add = true, .grants = .none });
}

test "a path outside the working tree refuses the patch with nothing written" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var r = try testgit.Repo.init(gpa, io, &.{});
    defer r.deinit();
    try r.writeFile(io, "b.txt", "one\ntwo\nthree\n");
    try r.exec(io, &.{ "add", "-A" });
    try r.exec(io, &.{ "commit", "-q", "-m", "base" });
    try r.writeFile(io, "b.txt", "one\ntwo\nthree\nfour, uncommitted\n");
    try expectRefused(io, &r, comptime creation("../x") ++ change_b, .{ .grants = .none }, "../x", .invalid_path);
}

test "with a hunk or a file rejected the index stays as it was, as git's apply leaves it" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var p = try Pair.init(gpa, io);
    defer p.deinit();
    try setupBase(&p, io);
    const two_hunks = try makePatch(&p, io, &.{}, changeA);
    defer gpa.free(two_hunks);
    const patch = try std.mem.concat(gpa, u8, &.{ two_hunks, change_b, comptime creation("n.txt") });
    defer gpa.free(patch);
    const variants = [_]struct { args: []const []const u8, options: apply_mod.Options }{
        .{ .args = &.{ "--index", "--reject" }, .options = .{ .target = .index, .reject = true, .grants = .none } },
        .{ .args = &.{ "-N", "--reject" }, .options = .{ .intent_to_add = true, .reject = true, .grants = .none } },
    };
    for (variants) |v| {
        // the second hunk's context is gone
        try p.write(io, "a.txt", "alpha\nbeta\ngamma\ndelta\nepsilon\nzeta\neta\ntheta\niota\nkappa\nLAMBDA\nMU\nnu\nXI\nomicron\npi\nrho\nsigma\ntau\nupsilon\n");
        try p.both(io, &.{ "add", "a.txt" });
        try compare(&p, io, patch, v.args, v.options);
        try reset(&p, io);
        // a whole file is left out: it is there already
        try p.write(io, "n.txt", "mine\n");
        try p.both(io, &.{ "add", "n.txt" });
        try compare(&p, io, patch, v.args, v.options);
        try reset(&p, io);
        // nothing is, and the index takes it all
        try compare(&p, io, patch, v.args, v.options);
        try reset(&p, io);
    }
    // the index alone, with a file left out
    try p.ours.writeFile(io, "n.txt", "mine\n");
    try p.ours.exec(io, &.{ "add", "n.txt" });
    const before = try snapshot(gpa, io, &p.ours);
    defer gpa.free(before);
    var repo = try Repository.open(gpa, io, p.ours.dir, .{});
    defer repo.deinit(io);
    var outcome = try apply_mod.apply(gpa, io, &repo, patch, .{ .target = .cached, .reject = true, .grants = .none });
    defer outcome.deinit();
    try std.testing.expect(!outcome.clean());
    const after = try snapshot(gpa, io, &p.ours);
    defer gpa.free(after);
    try std.testing.expectEqualStrings(before, after);
}

test "a file the patch creates and the index has is merged for the index alone, with a working tree and without" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var p = try Pair.init(gpa, io);
    defer p.deinit();
    try p.write(io, "new.txt", "ours\n");
    try p.both(io, &.{ "add", "-A" });
    try p.both(io, &.{ "commit", "-q", "-m", "base" });
    try p.both(io, &.{ "tag", "base" });
    const patch = comptime creation("new.txt");
    const options: apply_mod.Options = .{ .target = .cached, .three_way = true, .grants = .none };
    try compare(&p, io, patch, &.{ "--cached", "--3way" }, options);
    try reset(&p, io);
    try p.write(io, "new.txt", "changed\n");
    try compare(&p, io, patch, &.{ "--cached", "--3way" }, options);
    try reset(&p, io);

    // The file is not there: nothing puts it back.
    try p.ours.dir.deleteFile(io, "new.txt");
    {
        var repo = try Repository.open(gpa, io, p.ours.dir, .{});
        defer repo.deinit(io);
        var outcome = try apply_mod.apply(gpa, io, &repo, patch, options);
        defer outcome.deinit();
        try expect.equal(@as(usize, 1), outcome.conflicted.len);
        try std.testing.expectError(error.FileNotFound, p.ours.dir.access(io, "new.txt", .{}));
    }

    try p.ours.exec(io, &.{ "clone", "-q", "--bare", ".", "bare.git" });
    try p.ours.exec(io, &.{ "-C", "bare.git", "read-tree", "HEAD" });
    var dir = try p.ours.dir.openDir(io, "bare.git", .{});
    defer dir.close(io);
    var repo = try Repository.open(gpa, io, dir, .{});
    defer repo.deinit(io);
    var outcome = try apply_mod.apply(gpa, io, &repo, patch, options);
    defer outcome.deinit();
    try expect.equal(@as(usize, 1), outcome.conflicted.len);
    try std.testing.expectEqualStrings("new.txt", outcome.conflicted[0]);
    const staged = try p.ours.run(io, &.{ "-C", "bare.git", "ls-files", "-s" });
    defer gpa.free(staged);
    try std.testing.expectEqualStrings("100644 b19a1e93bec1317dc6097229e12afaffbfa74dc2 2\tnew.txt\n100644 3e757656cf36eca53338e520d134963a44f793f8 3\tnew.txt\n", staged);
}

test "a three-way rename or copy onto a file no object holds is refused, and onto the index's own replaces it as git does" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var p = try Pair.init(gpa, io);
    defer p.deinit();
    try setupBase(&p, io);
    const renamed = "diff --git a/dir/c.txt b/dir/moved.txt\nsimilarity index 80%\nrename from dir/c.txt\nrename to dir/moved.txt\n";
    const copied = "diff --git a/dir/c.txt b/dir/moved.txt\nsimilarity index 80%\ncopy from dir/c.txt\ncopy to dir/moved.txt\n";
    const oid = try p.git.line(io, &.{ "rev-parse", "HEAD:dir/c.txt" });
    defer gpa.free(oid);
    const body = try gpa.print("index {s}..1111111 100644\n--- a/dir/c.txt\n+++ b/dir/moved.txt\n@@ -1,3 +1,3 @@\n-c1\n+C1\n c2\n c3\n", .{oid});
    defer gpa.free(body);
    for ([_][]const u8{ renamed, copied }) |head| {
        const patch = try std.mem.concat(gpa, u8, &.{ head, body });
        defer gpa.free(patch);
        const options: apply_mod.Options = .{ .three_way = true, .grants = .none };
        // the index's own file, unchanged
        try p.write(io, "dir/moved.txt", "tracked\n");
        try p.both(io, &.{ "add", "-A" });
        try compare(&p, io, patch, &.{"--3way"}, options);
        try reset(&p, io);
        // the index's, with changes of its own
        try p.ours.writeFile(io, "dir/moved.txt", "tracked\n");
        try p.ours.exec(io, &.{ "add", "-A" });
        try p.ours.writeFile(io, "dir/moved.txt", "tracked, and notes\n");
        try expectRefused(io, &p.ours, patch, options, "dir/c.txt", .already_in_index);
        try reset(&p, io);
        // one git does not track
        try p.ours.writeFile(io, "dir/moved.txt", "notes\n");
        try expectRefused(io, &p.ours, patch, options, "dir/c.txt", .already_in_worktree);
        try reset(&p, io);
    }
}

test "a three-way merge follows the merge and conflict-marker-size attributes as git's apply does" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var p = try Pair.init(gpa, io);
    defer p.deinit();
    try p.write(io, ".gitattributes", "*.union merge=union\n*.lock -merge\n*.wide conflict-marker-size=11\n*.named merge=binary\n");
    try p.write(io, "sub/.gitattributes", "plain merge=union\n");
    const names = [_][]const u8{ "a.union", "a.lock", "a.wide", "a.named", "sub/plain", "z" };
    for (names) |name| try p.write(io, name, "one\ntwo\nthree\n");
    try p.both(io, &.{ "add", "-A" });
    try p.both(io, &.{ "commit", "-q", "-m", "base" });
    try p.both(io, &.{ "tag", "base" });
    for (names) |name| try p.git.writeFile(io, name, "one\ntheirs\nthree\n");
    const patch = try p.git.run(io, &.{ "diff", "--full-index", "base" });
    defer gpa.free(patch);
    try reset(&p, io);
    const variants = [_]struct { args: []const []const u8, resolve: @FieldType(apply_mod.Options, "resolve") }{
        .{ .args = &.{"--3way"}, .resolve = .markers },
        .{ .args = &.{ "--3way", "--ours" }, .resolve = .ours },
        .{ .args = &.{ "--3way", "--theirs" }, .resolve = .theirs },
        .{ .args = &.{ "--3way", "--union" }, .resolve = .both },
    };
    for (variants) |v| {
        for (names) |name| try p.write(io, name, "one\nours\nthree\n");
        try p.both(io, &.{ "add", "-A" });
        try compare(&p, io, patch, v.args, .{ .three_way = true, .resolve = v.resolve, .grants = .none });
        try reset(&p, io);
    }
    // A driver that is a program is refused by name, with nothing written.
    try p.ours.setConfig(io, "merge.tool.driver", "true");
    try p.ours.writeFile(io, ".git/info/attributes", "z merge=tool\n");
    try p.ours.writeFile(io, "z", "one\nours\nthree\n");
    try p.ours.exec(io, &.{ "add", "z" });
    const before = try snapshot(gpa, io, &p.ours);
    defer gpa.free(before);
    var repo = try Repository.open(gpa, io, p.ours.dir, .{});
    defer repo.deinit(io);
    try expect.failure(error.UnsupportedMergeDriver, apply_mod.apply(gpa, io, &repo, patch, .{ .three_way = true, .grants = .none }));
    const after = try snapshot(gpa, io, &p.ours);
    defer gpa.free(after);
    try std.testing.expectEqualStrings(before, after);
}

test "a patch with CRLF lines applies to a file in another encoding and to one with ident as git applies it" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var p = try Pair.init(gpa, io);
    defer p.deinit();
    try p.write(io, ".gitattributes", "*.rc -text working-tree-encoding=UTF-16LE\n*.id -text ident\n");
    try p.write(io, "x.rc", comptime utf16("one\r\ntwo\r\nthree\r\n"));
    try p.write(io, "x.id", "$Id$\r\ntwo\r\nthree\r\n");
    try p.both(io, &.{ "add", "-A" });
    try p.both(io, &.{ "commit", "-q", "-m", "base" });
    try p.both(io, &.{ "tag", "base" });
    // Checked out again, `x.id` holds its blob's name.
    for ([_]*testgit.Repo{ &p.git, &p.ours }) |r| try r.dir.deleteFile(io, "x.id");
    try p.both(io, &.{ "checkout", "-q", "--", "x.id" });
    const encoded = "diff --git a/x.rc b/x.rc\n--- a/x.rc\n+++ b/x.rc\n@@ -1,3 +1,3 @@\n one\r\n-two\r\n+TWO\r\n three\r\n";
    const named = "diff --git a/x.id b/x.id\n--- a/x.id\n+++ b/x.id\n@@ -1,3 +1,3 @@\n $Id$\r\n-two\r\n+TWO\r\n three\r\n";
    try compare(&p, io, encoded ++ named, &.{}, .{ .grants = .none });
    const changed = try p.ours.readFile(io, "x.rc");
    defer gpa.free(changed);
    try std.testing.expectEqualStrings(comptime utf16("one\r\nTWO\r\nthree\r\n"), changed);
}

/// ASCII `text` as UTF-16LE.
fn utf16(comptime text: []const u8) []const u8 {
    comptime var out: []const u8 = "";
    inline for (text) |c| out = out ++ [_]u8{ c, 0 };
    return out;
}

test "a file a required filter writes goes through it, and where it cannot run the patch is refused before any file moves" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const clean = try testgit.fixtureCommand(gpa, suite.path(.process_fixture), "upper");
    defer gpa.free(clean);
    const smudge = try testgit.fixtureCommand(gpa, suite.path(.process_fixture), "lower");
    defer gpa.free(smudge);
    var p = try Pair.init(gpa, io);
    defer p.deinit();
    try p.write(io, ".gitattributes", "*.up filter=up\n");
    try p.write(io, "gone.txt", "gone\n");
    try p.both(io, &.{ "add", "-A" });
    try p.both(io, &.{ "commit", "-q", "-m", "base" });
    for ([_]*testgit.Repo{ &p.git, &p.ours }) |r| {
        try r.setConfig(io, "filter.up.clean", clean);
        try r.setConfig(io, "filter.up.smudge", smudge);
        try r.setConfig(io, "filter.up.required", "true");
    }
    const patch = "diff --git a/gone.txt b/gone.txt\ndeleted file mode 100644\n--- a/gone.txt\n+++ /dev/null\n@@ -1 +0,0 @@\n-gone\n" ++
        "diff --git a/new.up b/new.up\nnew file mode 100644\n--- /dev/null\n+++ b/new.up\n@@ -0,0 +1 @@\n+NEW\n";

    var repo = try Repository.open(gpa, io, p.ours.dir, .{});
    defer repo.deinit(io);
    var drivers = try repo.loadFilters(io, .{});
    defer drivers.deinit(io);
    const before = try snapshot(gpa, io, &p.ours);
    defer gpa.free(before);
    for ([_]apply_mod.Options{ .{ .grants = .none }, .{ .target = .index, .grants = .none }, .{ .target = .index, .grants = .{ .programs = null, .hooks = null, .filters = .{ .drivers = &drivers } } } }) |options| {
        try expect.failure(error.UnsupportedAttribute, apply_mod.apply(gpa, io, &repo, patch, options));
        const after = try snapshot(gpa, io, &p.ours);
        defer gpa.free(after);
        try std.testing.expectEqualStrings(before, after);
    }

    try p.git.writeFile(io, ".git/relic-test.patch", patch);
    try p.git.exec(io, &.{ "apply", "--index", ".git/relic-test.patch" });
    var outcome = try apply_mod.apply(gpa, io, &repo, patch, .{ .target = .index, .grants = .{ .programs = .{ .environ = p.ours.environMap() }, .hooks = null, .filters = .{ .drivers = &drivers } } });
    defer outcome.deinit();
    try std.testing.expect(outcome.clean());
    const theirs = try snapshot(gpa, io, &p.git);
    defer gpa.free(theirs);
    const ours = try snapshot(gpa, io, &p.ours);
    defer gpa.free(ours);
    try std.testing.expectEqualStrings(theirs, ours);
    const written = try p.ours.readFile(io, "new.up");
    defer gpa.free(written);
    try std.testing.expectEqualStrings("new\n", written);
}

test "a write that fails brings back every file the patch renamed or deleted, with what no commit holds of it" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var r = try testgit.Repo.init(gpa, io, &.{});
    defer r.deinit();
    try r.writeFile(io, ".gitattributes", "*.bad filter=bad\n");
    for ([_][]const u8{ "b.txt", "one.txt", "two.txt", "dir/sub/c.txt", "file" }) |name| try r.writeFile(io, name, "base\n");
    try r.exec(io, &.{ "add", "-A" });
    try r.exec(io, &.{ "commit", "-q", "-m", "base" });
    // Changes of their own that no object holds.
    try r.writeFile(io, "b.txt", "base\nb, uncommitted\n");
    try r.writeFile(io, "one.txt", "base\none, uncommitted\n");
    try r.writeFile(io, "two.txt", "base\ntwo, uncommitted\n");
    try r.writeFile(io, "gone.txt", "gone, uncommitted\n");
    const writable = (try fs.permissionsAt(io, r.dir, "one.txt")).?.permissions;
    try fs.setFilePermissions(io, r.dir, "one.txt", fs.withReadOnly(writable, true));
    try r.setConfig(io, "filter.bad.required", "true");
    const patch = "diff --git a/b.txt b/moved/b.txt\nsimilarity index 100%\nrename from b.txt\nrename to moved/b.txt\n" ++
        "diff --git a/one.txt b/two.txt\nsimilarity index 100%\nrename from one.txt\nrename to two.txt\n" ++
        "diff --git a/two.txt b/one.txt\nsimilarity index 100%\nrename from two.txt\nrename to one.txt\n" ++
        "diff --git a/dir/sub/c.txt b/dir/sub/c.txt\ndeleted file mode 100644\n--- a/dir/sub/c.txt\n+++ /dev/null\n@@ -1 +0,0 @@\n-base\n" ++
        "diff --git a/file b/file\ndeleted file mode 100644\n--- a/file\n+++ /dev/null\n@@ -1 +0,0 @@\n-base\n" ++
        "diff --git a/gone.txt b/gone.txt\ndeleted file mode 100644\n--- a/gone.txt\n+++ /dev/null\n@@ -1 +0,0 @@\n-gone, uncommitted\n" ++
        comptime creation("dir") ++ creation("file/in") ++ creation("last.bad");
    const before = try snapshot(gpa, io, &r);
    defer gpa.free(before);

    var diagnostic: apply_mod.Diagnostic = .init(gpa);
    defer diagnostic.deinit();
    // The filter of the last file written fails; the second time another
    // process has a file of its own at an old name by then.
    for ([_][]const u8{ "exit 1", "echo theirs >b.txt; exit 1" }, 0..) |smudge, round| {
        try r.setConfig(io, "filter.bad.smudge", smudge);
        var repo = try Repository.open(gpa, io, r.dir, .{});
        defer repo.deinit(io);
        var drivers = try repo.loadFilters(io, .{});
        defer drivers.deinit(io);
        if (apply_mod.apply(gpa, io, &repo, patch, .{ .grants = .{ .programs = .{ .environ = r.environMap() }, .hooks = null, .filters = .{ .drivers = &drivers } }, .diagnostics = &diagnostic })) |applied| {
            var outcome = applied;
            outcome.deinit();
            return error.TestUnexpectedResult;
        } else |_| {}
        if (round == 0) {
            const after = try snapshot(gpa, io, &r);
            defer gpa.free(after);
            try std.testing.expectEqualStrings(before, after);
            try std.testing.expect(fs.isReadOnly((try fs.permissionsAt(io, r.dir, "one.txt")).?.permissions));
            try expect.equal(@as(usize, 0), diagnostic.failures.items.len);
            continue;
        }
        const theirs = try r.readFile(io, "b.txt");
        defer gpa.free(theirs);
        try std.testing.expectEqualStrings("theirs\n", theirs);
        try expect.equal(@as(usize, 1), diagnostic.failures.items.len);
        try expect.equal(apply_mod.Reason.old_file_kept_here, diagnostic.failures.items[0].reason);
        const kept = try r.readFile(io, diagnostic.failures.items[0].path);
        defer gpa.free(kept);
        try std.testing.expectEqualStrings("base\nb, uncommitted\n", kept);
    }
}
