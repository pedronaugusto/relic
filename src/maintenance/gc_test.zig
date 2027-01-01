//! `pack-refs` and `reflog expire` held to git's: the same fixture built
//! twice, git's command run in one and relic's in the other, and what each
//! left compared.
const std = @import("std");
const expect = @import("shakedown").expect;
const date = @import("../text.zig").date;
const testgit = @import("../testing/git.zig");
const gc = @import("gc.zig");
const repo_mod = @import("../repo/repo.zig");
const order = @import("../text.zig").order;
const io = std.testing.io;
const gpa = std.testing.allocator;

const day = std.time.s_per_day;

fn at(repo: *testgit.Repo, secs: i64) !void {
    var buffer: [32]u8 = undefined;
    const value = try std.mem.print(&buffer, "@{d} +0000", .{secs});
    try repo.isolated.?.put("GIT_AUTHOR_DATE", value);
    try repo.isolated.?.put("GIT_COMMITTER_DATE", value);
}

fn commitAt(repo: *testgit.Repo, secs: i64, message: []const u8) !void {
    try at(repo, secs);
    try repo.writeFile(io, "file.txt", message);
    try repo.exec(io, &.{ "add", "file.txt" });
    try repo.exec(io, &.{ "commit", "-q", "-m", message });
}

/// Branches nested and not, a lightweight and an annotated tag and a tag
/// of a tag, a symbolic ref, refs packed already and one of them moved
/// since, so its loose file shadows the packed line.
fn refsFixture(format: testgit.RefFormat) !testgit.Repo {
    var repo = try testgit.Repo.init(gpa, io, format.initArgs());
    errdefer repo.deinit();
    const base: i64 = 1_700_000_000;
    try commitAt(&repo, base, "one");
    try repo.exec(io, &.{ "branch", "feature/a" });
    try repo.exec(io, &.{ "branch", "feature/b/c" });
    try repo.exec(io, &.{ "tag", "light" });
    try repo.exec(io, &.{ "tag", "-a", "-m", "annotated", "v1" });
    try repo.exec(io, &.{ "tag", "-a", "-m", "nested", "v1-of-v1", "v1" });
    try repo.exec(io, &.{ "update-ref", "refs/remotes/origin/main", "HEAD" });
    try repo.exec(io, &.{ "symbolic-ref", "refs/remotes/origin/HEAD", "refs/remotes/origin/main" });
    try repo.exec(io, &.{ "pack-refs", "--include", "refs/heads/feature/*" });
    try commitAt(&repo, base + 10, "two");
    try repo.exec(io, &.{ "update-ref", "refs/heads/feature/a", "HEAD" });
    try repo.exec(io, &.{ "tag", "-a", "-m", "later", "v2" });
    try repo.exec(io, &.{ "update-ref", "refs/bisect/bad", "HEAD" });
    return repo;
}

/// Every file under `.git/refs`, and `packed-refs`, or `for-each-ref`'s
/// account of a reftable with its table count: what a pack leaves.
fn refsState(repo: *testgit.Repo, format: testgit.RefFormat) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    const listed = try repo.run(io, &.{ "for-each-ref", "--format=%(refname) %(objectname) %(*objectname) %(symref)" });
    defer gpa.free(listed);
    try out.appendSlice(gpa, listed);
    switch (format) {
        .files => {
            const packed_refs = repo.readFile(io, ".git/packed-refs") catch |err| switch (err) {
                error.FileNotFound => try gpa.dupe(u8, "(none)\n"),
                else => |e| return e,
            };
            defer gpa.free(packed_refs);
            try out.appendSlice(gpa, packed_refs);
            var dir = try repo.dir.openDir(io, ".git/refs", .{ .iterate = true });
            defer dir.close(io);
            var walker = try dir.walk(gpa);
            defer walker.deinit();
            var paths: std.ArrayList([]u8) = .empty;
            defer {
                for (paths.items) |p| gpa.free(p);
                paths.deinit(gpa);
            }
            while (try walker.next(io)) |entry| try paths.append(gpa, try gpa.print("{t} {s}", .{ entry.kind, entry.path }));
            order.bytes([]u8, paths.items);
            for (paths.items) |p| {
                try out.appendSlice(gpa, p);
                try out.append(gpa, '\n');
            }
        },
        .reftable => {
            const list = try repo.readFile(io, ".git/reftable/tables.list");
            defer gpa.free(list);
            try out.print(gpa, "tables: {d}\n", .{std.mem.count(u8, list, "\n")});
            var dir = try repo.dir.openDir(io, ".git/reftable", .{ .iterate = true });
            defer dir.close(io);
            var files: usize = 0;
            var it = dir.iterate();
            while (try it.next(io)) |_| files += 1;
            try out.print(gpa, "files: {d}\n", .{files});
        },
    }
    return out.toOwnedSlice(gpa);
}

const PackCase = struct { args: []const []const u8, options: gc.PackRefsOptions };

const pack_cases = [_]PackCase{
    .{ .args = &.{}, .options = .{ .hooks = null } },
    .{ .args = &.{"--all"}, .options = .{ .include = &.{"*"}, .hooks = null } },
    .{ .args = &.{ "--include", "refs/heads/feature/*", "--exclude", "refs/heads/feature/b/*" }, .options = .{ .include = &.{"refs/heads/feature/*"}, .exclude = &.{"refs/heads/feature/b/*"}, .hooks = null } },
    .{ .args = &.{ "--all", "--no-prune" }, .options = .{ .include = &.{"*"}, .prune = false, .hooks = null } },
};

fn packInFormat(format: testgit.RefFormat) !void {
    // Built once, and each side of each case a copy.
    var built = try refsFixture(format);
    defer built.deinit();
    for (pack_cases, 0..) |case, n| {
        var theirs = try testgit.Repo.copyOfDated(gpa, io, &built);
        defer theirs.deinit();
        var ours = try testgit.Repo.copyOfDated(gpa, io, &built);
        defer ours.deinit();
        // A ref naming an object that is not there stays loose.
        if (format == .files) for ([_]*testgit.Repo{ &theirs, &ours }) |r| {
            try r.writeFile(io, ".git/refs/heads/dangling", "1111111111111111111111111111111111111111\n");
        };
        // A table no list names, older than the stack: what a compaction
        // that could not remove it leaves, and what a pack cleans away.
        if (format == .reftable) for ([_]*testgit.Repo{ &theirs, &ours }) |r| {
            const list = try r.readFile(io, ".git/reftable/tables.list");
            defer gpa.free(list);
            const first = list[0..std.mem.findScalar(u8, list, '\n').?];
            const from = try gpa.print(".git/reftable/{s}", .{first});
            defer gpa.free(from);
            try r.dir.copyFile(from, r.dir, ".git/reftable/0x000000000001-0x000000000001-0badc0de.ref", io, .{});
        };
        var args: std.ArrayList([]const u8) = .empty;
        defer args.deinit(gpa);
        try args.append(gpa, "pack-refs");
        try args.appendSlice(gpa, case.args);
        // git reports the dangling ref and packs the rest.
        var said = try theirs.capture(io, args.items);
        defer said.deinit(gpa);
        try said.expectEnd(&.{0});
        var native = try repo_mod.Repository.open(gpa, io, ours.dir, .{});
        defer native.deinit(io);
        try gc.packRefs(io, &native, case.options);
        if (format == .files) for ([_]*testgit.Repo{ &theirs, &ours }) |r| {
            try r.dir.deleteFile(io, ".git/refs/heads/dangling");
        };
        const expected = try refsState(&theirs, format);
        defer gpa.free(expected);
        const actual = try refsState(&ours, format);
        defer gpa.free(actual);
        std.testing.expectEqualStrings(expected, actual) catch |err| {
            std.debug.print("pack-refs case {d}\n", .{n});
            return err;
        };
        try ours.exec(io, &.{ "refs", "verify" });
    }
}

test "pack-refs packs, peels and prunes as git's, with --all, --include, --exclude and --no-prune, in both ref formats" {
    try testgit.eachRefFormat(packInFormat);
}

test "pack-refs --auto waits for as many loose refs as git's measure of packed-refs asks" {
    for ([_]usize{ 15, 16 }) |count| {
        var pair: [2]testgit.Repo = undefined;
        for (&pair, 0..) |*r, i| {
            r.* = try testgit.Repo.init(gpa, io, &.{});
            errdefer for (pair[0 .. i + 1]) |*made| made.deinit();
            try commitAt(r, 1_700_000_000, "one");
            for (0..count) |n| {
                var name: [32]u8 = undefined;
                try r.exec(io, &.{ "tag", try std.mem.print(&name, "t{d}", .{n}) });
            }
        }
        defer for (&pair) |*r| r.deinit();
        try pair[0].exec(io, &.{ "pack-refs", "--auto" });
        var native = try repo_mod.Repository.open(gpa, io, pair[1].dir, .{});
        defer native.deinit(io);
        try gc.packRefs(io, &native, .{ .auto = true, .hooks = null });
        const expected = try refsState(&pair[0], .files);
        defer gpa.free(expected);
        const actual = try refsState(&pair[1], .files);
        defer gpa.free(actual);
        try std.testing.expectEqualStrings(expected, actual);
    }
}

test "a deletion holds packed-refs.lock to its end even when the ref is only loose, as git's does" {
    var repo = try testgit.Repo.init(gpa, io, &.{});
    defer repo.deinit();
    try commitAt(&repo, 1_700_000_000, "one");
    try repo.exec(io, &.{ "branch", "gone" });
    var native = try repo_mod.Repository.open(gpa, io, repo.dir, .{});
    defer native.deinit(io);
    var tx = native.beginRefs(null);
    defer tx.deinit(io);
    try tx.delete("refs/heads/gone", .any);
    try tx.prepare(io);
    try repo.dir.access(io, ".git/packed-refs.lock", .{});
    try tx.commit(io, null);
    try expect.failure(error.FileNotFound, repo.dir.access(io, ".git/packed-refs.lock", .{}));
    try expect.failure(error.FileNotFound, repo.dir.access(io, ".git/packed-refs", .{}));
}

/// Logs with entries on both sides of the expiries: a branch moved back
/// past commits it no longer reaches, a second branch, a stash, and a
/// detached `HEAD` along the way.
fn logsFixture(format: testgit.RefFormat, now: i64) !testgit.Repo {
    var repo = try testgit.Repo.init(gpa, io, format.initArgs());
    errdefer repo.deinit();
    const ages = [_]i64{ 200, 150, 100, 70, 45, 35, 20 };
    for (ages, 0..) |age, i| {
        var message: [16]u8 = undefined;
        try commitAt(&repo, now - age * day, try std.mem.print(&message, "c{d}", .{i}));
    }
    try at(&repo, now - 12 * day);
    try repo.exec(io, &.{ "reset", "-q", "--hard", "HEAD~4" });
    try at(&repo, now - 11 * day);
    try repo.exec(io, &.{ "checkout", "-q", "-b", "topic" });
    try commitAt(&repo, now - 10 * day, "t1");
    try at(&repo, now - 9 * day);
    try repo.exec(io, &.{ "reset", "-q", "--hard", "HEAD~1" });
    try at(&repo, now - 8 * day);
    try repo.exec(io, &.{ "checkout", "-q", "main" });
    try at(&repo, now - 120 * day);
    try repo.writeFile(io, "file.txt", "stashed");
    try repo.exec(io, &.{ "stash", "-q" });
    try at(&repo, now - 3 * day);
    try repo.exec(io, &.{ "checkout", "-q", "--detach", "HEAD~1" });
    try repo.exec(io, &.{ "checkout", "-q", "main" });
    return repo;
}

/// Every log's entries as `reflog show` gives them, and in the files
/// format the log files' bytes. Every log's entries come from one `reflog
/// show`, each named by its log and its place in it (`%gD`).
fn logsState(repo: *testgit.Repo, format: testgit.RefFormat) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    const names = try repo.run(io, &.{ "reflog", "list" });
    defer gpa.free(names);
    try out.appendSlice(gpa, names);
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(gpa);
    try argv.appendSlice(gpa, &.{ "reflog", "show", "--format=%gD %H %gs %ct" });
    var lines = std.mem.tokenizeScalar(u8, names, '\n');
    while (lines.next()) |name| try argv.append(gpa, name);
    if (argv.items.len > 3) {
        try argv.append(gpa, "--");
        const shown = try repo.run(io, argv.items);
        defer gpa.free(shown);
        try out.appendSlice(gpa, shown);
    }
    lines.reset();
    while (lines.next()) |name| {
        if (format == .files) {
            const path = try gpa.print(".git/logs/{s}", .{name});
            defer gpa.free(path);
            const bytes = try repo.readFile(io, path);
            defer gpa.free(bytes);
            try out.appendSlice(gpa, bytes);
        }
    }
    const listed = try repo.run(io, &.{ "for-each-ref", "--format=%(refname) %(objectname)" });
    defer gpa.free(listed);
    try out.appendSlice(gpa, listed);
    return out.toOwnedSlice(gpa);
}

const ExpireCase = struct {
    config: []const []const [2][]const u8,
    args: []const []const u8,
    options: gc.ReflogExpireOptions,
};

fn expireInFormat(format: testgit.RefFormat) !void {
    const now = std.Io.Clock.real.now(io).toSeconds();
    const clock: @import("../text.zig").date.Context = .{ .now = .fromNanoseconds(@as(i96, now) * std.time.ns_per_s) };
    const both = [_][2][]const u8{ .{ "gc.reflogExpire", "90.days.ago" }, .{ "gc.reflogExpireUnreachable", "30.days.ago" } };
    const cases = [_]ExpireCase{
        .{ .config = &.{}, .args = &.{"--all"}, .options = .{ .clock = clock } },
        .{ .config = &.{&.{.{ "gc.reflogExpire", "90.days.ago" }}}, .args = &.{"--all"}, .options = .{ .clock = clock } },
        .{ .config = &.{&.{.{ "gc.reflogExpireUnreachable", "never" }}}, .args = &.{"--all"}, .options = .{ .clock = clock } },
        .{ .config = &.{&both}, .args = &.{"--all"}, .options = .{ .clock = clock } },
        .{ .config = &.{ &both, &.{ .{ "gc.refs/heads/topic.reflogExpire", "never" }, .{ "gc.refs/heads/*.reflogExpireUnreachable", "5.days.ago" } } }, .args = &.{"--all"}, .options = .{ .clock = clock } },
        .{ .config = &.{&.{ .{ "gc.reflogExpire", "160.days.ago" }, .{ "gc.reflogExpireUnreachable", "never" } }}, .args = &.{"--all"}, .options = .{ .clock = clock } },
        .{ .config = &.{&.{ .{ "gc.reflogExpire", "1.day.ago" }, .{ "gc.refs/stash.reflogExpire", "never" } }}, .args = &.{"--all"}, .options = .{ .clock = clock } },
        .{ .config = &.{&both}, .args = &.{ "--expire-unreachable=now", "--rewrite", "--updateref", "refs/heads/main", "HEAD" }, .options = .{ .clock = clock, .refs = &.{ "refs/heads/main", "HEAD" }, .expire_unreachable = date.expire_all, .rewrite = true, .update_ref = true } },
        .{ .config = &.{&both}, .args = &.{ "--expire=40.days.ago", "--all" }, .options = .{ .clock = clock, .expire = .fromRaw(now - 40 * day) } },
    };
    // Built once, and each side of each case a copy.
    var built = try logsFixture(format, now);
    defer built.deinit();
    for (cases, 0..) |case, n| {
        var theirs = try testgit.Repo.copyOfDated(gpa, io, &built);
        defer theirs.deinit();
        var ours = try testgit.Repo.copyOfDated(gpa, io, &built);
        defer ours.deinit();
        // The settings, as `git config` writes them, by this package's
        // writer: the expiry is what is compared.
        var edits: std.ArrayList(repo_mod.Repository.ConfigEdit) = .empty;
        defer edits.deinit(gpa);
        for (case.config) |group| for (group) |pair| try edits.append(gpa, .{ .set = .{ .name = pair[0], .value = pair[1] } });
        if (edits.items.len != 0) for ([_]*testgit.Repo{ &theirs, &ours }) |r| try r.configure(io, edits.items);
        var args: std.ArrayList([]const u8) = .empty;
        defer args.deinit(gpa);
        try args.appendSlice(gpa, &.{ "reflog", "expire" });
        try args.appendSlice(gpa, case.args);
        try theirs.exec(io, args.items);
        var native = try repo_mod.Repository.open(gpa, io, ours.dir, .{});
        defer native.deinit(io);
        try gc.expireReflogs(gpa, io, &native, case.options);
        const expected = try logsState(&theirs, format);
        defer gpa.free(expected);
        const actual = try logsState(&ours, format);
        defer gpa.free(actual);
        std.testing.expectEqualStrings(expected, actual) catch |err| {
            std.debug.print("reflog expire case {d}\n", .{n});
            return err;
        };
    }
}

test "reflog expire keeps and drops what git's does: git 2.55's defaults, gc.reflogExpire*, patterns, refs/stash, HEAD, --rewrite and --updateref, in both ref formats" {
    try testgit.eachRefFormat(expireInFormat);
}

test "a log entry naming a commit below a shallow repository's boundary is one its ref does not reach, as git's reflog expire has it" {
    try testgit.eachRefFormat(struct {
        fn inFormat(format: testgit.RefFormat) !void {
            var theirs = try testgit.Repo.init(gpa, io, format.initArgs());
            defer theirs.deinit();
            for ([_][]const u8{ "one", "two", "three" }, 0..) |message, i| try commitAt(&theirs, testgit.fixture_date + @as(i64, @intCast(i)) * 60, message);
            const boundary = try theirs.run(io, &.{ "rev-parse", "HEAD~1" });
            defer gpa.free(boundary);
            try theirs.writeFile(io, ".git/shallow", boundary);
            var ours = try testgit.Repo.copyOfDated(gpa, io, &theirs);
            defer ours.deinit();

            try theirs.exec(io, &.{ "reflog", "expire", "--expire=never", "--expire-unreachable=now", "--all" });
            var native = try repo_mod.Repository.open(gpa, io, ours.dir, .{});
            defer native.deinit(io);
            try gc.expireReflogs(gpa, io, &native, .{ .clock = .{ .now = std.Io.Clock.real.now(io) }, .expire = .fromRaw(0), .expire_unreachable = date.expire_all });
            const expected = try logsState(&theirs, format);
            defer gpa.free(expected);
            const actual = try logsState(&ours, format);
            defer gpa.free(actual);
            try std.testing.expectEqualStrings(expected, actual);
            var log = try native.readLog(io, "refs/heads/main");
            defer log.deinit();
            try expect.equal(@as(usize, 1), log.entries.len);
        }
    }.inFormat);
}

test "logs judged by what their refs reach read each commit once, and none below the oldest expiry that no entry asks for" {
    const now: i64 = 1_700_000_000;
    const recent = 100;
    const old = 200;
    const last = recent + old - 1;
    // Two logs, and twelve, of refs at one tip.
    var opened: [2]u64 = undefined;
    for ([_]usize{ 2, 12 }, &opened) |count, *out| {
        var repo = try testgit.Repo.init(gpa, io, &.{});
        defer repo.deinit();
        var stream: std.ArrayList(u8) = .empty;
        defer stream.deinit(gpa);
        // Oldest first: `old` commits long past the expiry, then a run of
        // recent ones, and one no ref reaches.
        for (0..recent + old) |i| {
            const age: i64 = if (i < old) 200 * day else 50 * day;
            try stream.print(gpa, "commit refs/heads/main\nmark :{d}\ncommitter Fixture <fixture@example.com> {d} +0000\ndata 1\nc\n", .{ i + 1, now - age + @as(i64, @intCast(i)) });
        }
        try stream.print(gpa, "commit refs/heads/dropped\nmark :1000\ncommitter Fixture <fixture@example.com> {d} +0000\ndata 1\nd\nfrom :{d}\n", .{ now - 45 * day, last });
        try stream.appendSlice(gpa, "done\n");
        // Each commit a file of its own, so one read is one file opened.
        gpa.free(try repo.runInput(io, &.{ "-c", "fastimport.unpackLimit=10000", "fast-import", "--quiet", "--done" }, stream.items));
        const names = try repo.line(io, &.{ "rev-parse", "main", "main~1", "dropped" });
        defer gpa.free(names);
        var each = std.mem.tokenizeAny(u8, names, "\r\n");
        const tip = each.next().?;
        const before_it = each.next().?;
        const dropped = each.next().?;
        try repo.exec(io, &.{ "branch", "-D", "dropped" });

        var refs: std.ArrayList([]const u8) = .empty;
        defer {
            for (refs.items) |name| gpa.free(name);
            refs.deinit(gpa);
        }
        try repo.dir.createDirPath(io, ".git/logs/refs/heads");
        for (0..count) |i| {
            const name = try gpa.print("refs/heads/b{d}", .{i});
            refs.append(gpa, name) catch |err| {
                gpa.free(name);
                return err;
            };
            var path: [64]u8 = undefined;
            var line: [256]u8 = undefined;
            try repo.writeFile(io, try std.mem.print(&path, ".git/{s}", .{name}), try std.mem.print(&line, "{s}\n", .{tip}));
            try repo.writeFile(io, try std.mem.print(&path, ".git/logs/{s}", .{name}), try std.mem.print(&line, "{s} {s} Fixture <fixture@example.com> {d} +0000\tmoved\n", .{ before_it, tip, now - 40 * day }));
        }
        const options: gc.ReflogExpireOptions = .{
            .clock = .{ .now = .fromNanoseconds(@as(i96, now) * std.time.ns_per_s) },
            .refs = refs.items,
            .expire = .fromRaw(now - 90 * day),
            .expire_unreachable = .fromRaw(now - 30 * day),
        };
        const faults = try shakedown.FaultIo.init(gpa, io, .{ .track_paths = false });
        defer faults.deinit();
        {
            var native = try repo_mod.Repository.open(gpa, faults.io(), repo.dir, .{});
            defer native.deinit(faults.io());
            const start = faults.count(.dirOpenFile);
            try gc.expireReflogs(gpa, faults.io(), &native, options);
            out.* = faults.count(.dirOpenFile) - start;
            for (refs.items) |name| {
                var log = try native.readLog(io, name);
                defer log.deinit();
                try expect.equal(@as(usize, 1), log.entries.len);
            }
        }
        // An entry naming a commit far below the expiry stays, and one
        // naming a commit the ref does not reach goes: both are walked for,
        // to the root.
        var root: [64]u8 = undefined;
        const first = try repo.line(io, &.{ "rev-parse", try std.mem.print(&root, "main~{d}", .{last}) });
        defer gpa.free(first);
        var lines: [512]u8 = undefined;
        try repo.writeFile(io, ".git/logs/refs/heads/b0", try std.mem.print(&lines, "{s} {s} Fixture <fixture@example.com> {d} +0000\tback\n{s} {s} Fixture <fixture@example.com> {d} +0000\tgone\n", .{ first, tip, now - 40 * day, dropped, tip, now - 40 * day }));
        var native = try repo_mod.Repository.open(gpa, io, repo.dir, .{});
        defer native.deinit(io);
        try gc.expireReflogs(gpa, io, &native, options);
        var log = try native.readLog(io, "refs/heads/b0");
        defer log.deinit();
        try expect.equal(@as(usize, 1), log.entries.len);
        try std.testing.expectEqualStrings("back", log.entries[0].message);
    }
    // Fifty files a log are enough for its own reading, judging and writing.
    try std.testing.expect(opened[0] < recent + 2 * 50);
    try std.testing.expect(opened[1] - opened[0] < 10 * 50);
}

test "an expiry git dies on is refused" {
    var repo = try testgit.Repo.init(gpa, io, &.{});
    defer repo.deinit();
    try commitAt(&repo, 1_700_000_000, "one");
    try repo.setConfig(io, "gc.reflogExpire", "not a date at all");
    repo.report_failures = false;
    try expect.failure(error.GitFailed, repo.exec(io, &.{ "reflog", "expire", "--all" }));
    var native = try repo_mod.Repository.open(gpa, io, repo.dir, .{});
    defer native.deinit(io);
    try expect.failure(error.InvalidExpiryDate, gc.expireReflogs(gpa, io, &native, .{ .clock = .{ .now = .fromNanoseconds(1_700_000_000 * std.time.ns_per_s) } }));
}

fn worktreeLogsInFormat(format: testgit.RefFormat) !void {
    const now = std.Io.Clock.real.now(io).toSeconds();
    const clock: @import("../text.zig").date.Context = .{ .now = .fromNanoseconds(@as(i96, now) * std.time.ns_per_s) };
    var states: [2][]u8 = undefined;
    for (0..2) |side| {
        var repo = try testgit.Repo.init(gpa, io, format.initArgs());
        defer repo.deinit();
        for ([_]i64{ 100, 60, 50 }, 0..) |age, i| {
            var message: [16]u8 = undefined;
            try commitAt(&repo, now - age * day, try std.mem.print(&message, "c{d}", .{i}));
        }
        try at(&repo, now - 45 * day);
        try repo.exec(io, &.{ "worktree", "add", "-q", "--detach", "linked", "HEAD~2" });
        try at(&repo, now - 44 * day);
        try repo.exec(io, &.{ "-C", "linked", "checkout", "-q", "--detach", "HEAD~0" });
        try at(&repo, now - 5 * day);
        try repo.exec(io, &.{ "-C", "linked", "checkout", "-q", "--detach", "main" });
        if (side == 0) {
            try repo.exec(io, &.{ "reflog", "expire", "--all", "--expire=40.days.ago" });
        } else {
            var native = try repo_mod.Repository.open(gpa, io, repo.dir, .{});
            defer native.deinit(io);
            try gc.expireReflogs(gpa, io, &native, .{ .clock = clock, .expire = .fromRaw(now - 40 * day) });
        }
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(gpa);
        const main_state = try logsState(&repo, format);
        defer gpa.free(main_state);
        try out.appendSlice(gpa, main_state);
        const linked = try repo.run(io, &.{ "-C", "linked", "reflog", "show", "--format=%H %gs %ct", "HEAD" });
        defer gpa.free(linked);
        try out.appendSlice(gpa, linked);
        states[side] = try out.toOwnedSlice(gpa);
    }
    defer for (states) |s| gpa.free(s);
    try std.testing.expectEqualStrings(states[0], states[1]);
}

test "reflog expire --all reaches every worktree's own logs, in both ref formats" {
    try testgit.eachRefFormat(worktreeLogsInFormat);
}

const shakedown = @import("shakedown");
const testing_io = @import("../testing/io.zig");

/// `main`'s log with an entry gone by age, entries whose commits `main`
/// reaches, and two of a commit a reset left behind: an expiry that judges
/// reachability reads objects in the keeper, under the lock.
fn expireCanceledInFormat(format: testgit.RefFormat) !void {
    const base: i64 = 1_700_000_000;
    var git = try testgit.Repo.init(gpa, io, format.initArgs());
    defer git.deinit();
    try commitAt(&git, base, "one");
    try commitAt(&git, base + 10, "two");
    try commitAt(&git, base + 20, "three");
    try at(&git, base + 30);
    try git.exec(io, &.{ "reset", "-q", "--hard", "HEAD~1" });
    const options: gc.ReflogExpireOptions = .{
        .clock = .{ .now = .fromNanoseconds(@as(i96, base + 100) * std.time.ns_per_s) },
        .refs = &.{"refs/heads/main"},
        .expire = .fromRaw(base + 5),
        .expire_unreachable = .fromRaw(base + 1000),
    };
    const before = try logsState(&git, format);
    defer gpa.free(before);
    const after = after: {
        var copy = try testgit.Repo.copyOfUnrefreshed(gpa, io, &git);
        defer copy.deinit();
        var native = try repo_mod.Repository.open(gpa, io, copy.dir, .{});
        defer native.deinit(io);
        try gc.expireReflogs(gpa, io, &native, options);
        break :after try logsState(&copy, format);
    };
    defer gpa.free(after);
    // The expiry the sweep cancels takes more than the entry gone by age.
    try std.testing.expect(!std.mem.eql(u8, before, after));
    const Expire = struct {
        source: *testgit.Repo,
        format: testgit.RefFormat,
        options: gc.ReflogExpireOptions,
        before: []const u8,
        after: []const u8,
        copy: ?testgit.Repo = null,
        // Neither an expiry nor `logsState` reads the index.
        pub fn setUp(e: *@This(), _: *shakedown.FaultIo) !void {
            e.copy = try testgit.Repo.copyOfUnrefreshed(gpa, io, e.source);
        }
        pub fn tearDown(e: *@This()) void {
            if (e.copy) |*c| c.deinit();
            e.copy = null;
        }
        pub fn run(e: *@This(), run_io: std.Io) !void {
            var native = try repo_mod.Repository.open(gpa, run_io, e.copy.?.dir, .{});
            defer native.deinit(run_io);
            try gc.expireReflogs(gpa, run_io, &native, e.options);
        }
        pub fn check(e: *@This(), check_io: std.Io, result: anyerror!void, injected: ?shakedown.Injected) !void {
            try testing_io.cancelKept(check_io, result, injected);
            const fault = injected orelse return;
            if (fault.fault != .cancel) return;
            // Canceled, the log and the ref are as they were or wholly
            // expired, never kept from the canceled entry on.
            const now = try logsState(&e.copy.?, e.format);
            defer gpa.free(now);
            if (std.mem.eql(u8, now, e.before) or std.mem.eql(u8, now, e.after)) return;
            std.debug.print("a cancel at step {d} ({t}) left the log half expired:\n{s}\n", .{ fault.step, fault.call, now });
            return error.HalfExpired;
        }
    };
    var e: Expire = .{ .source = &git, .format = format, .options = options, .before = before, .after = after };
    try testing_io.everyCancel(gpa, io, &e);
}

// One test for each ref format: both under one ran past the 120 s bound on
// Windows (push run 44642088256).
test "a cancel that lands in judging a log entry stops reflog expire before the log or the ref is written, in the files format" {
    try testgit.inRefFormat(.files, expireCanceledInFormat);
}

test "a cancel that lands in judging a log entry stops reflog expire before the log or the ref is written, in the reftable format" {
    try testgit.inRefFormat(.reftable, expireCanceledInFormat);
}
