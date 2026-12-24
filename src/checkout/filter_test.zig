//! Filters against the real git: the same filters configured in two
//! repositories, git staging one and relic the other, and the trees, the
//! checked-out files and the status compared.
//!
//! The command-line filters need `sh`, so these tests stand aside on
//! Windows; the long-running one is `relic-filter-helper`, which the build
//! compiles and hands the tests when they run (`testing/helpers.zig`).

const std = @import("std");
const expect = @import("shakedown").expect;
const suite = @import("../testing/helpers.zig");
const builtin = @import("builtin");
const Io = std.Io;

const testgit = @import("../testing/git.zig");
const testing_io = @import("../testing/io.zig");
const repo_mod = @import("../repo/repo.zig");
const worktree = @import("checkout.zig");
const filter = @import("filter.zig");
const program = @import("../process.zig").program;
const fs = @import("../fs/fs.zig");

const Oid = @import("../hash/hash.zig").Oid;

const testing = std.testing;

const ft = @import("../testing/filters.zig");
const environ = ft.environ;
const relicAdd = ft.relicAdd;
const relicCheckout = ft.relicCheckout;
const emptyWorktree = ft.emptyWorktree;
const treeOf = ft.treeOf;
const expectSameFile = ft.expectSameFile;
const Twin = ft.Twin;

test "command-line filters store what git stores and check out what git checks out" {
    const gpa = testing.allocator;
    const io = testing.io;
    var env = try environ(gpa);
    defer env.deinit();

    const fixture = suite.path(.process_fixture);
    const up = try testgit.fixtureCommand(gpa, fixture, "upper");
    defer gpa.free(up);
    const down = try testgit.fixtureCommand(gpa, fixture, "lower");
    defer gpa.free(down);
    const tag = try testgit.fixtureCommand(gpa, fixture, "tag %f");
    defer gpa.free(tag);
    const drop = try testgit.fixtureCommand(gpa, fixture, "drop-first-line");
    defer gpa.free(drop);
    const crlf_command = try testgit.fixtureCommand(gpa, fixture, "crlf");
    defer gpa.free(crlf_command);
    const copy = try testgit.fixtureCommand(gpa, fixture, "copy");
    defer gpa.free(copy);
    const fail = try testgit.fixtureCommand(gpa, fixture, "fail");
    defer gpa.free(fail);

    var twin = try Twin.init(gpa, io, &.{
        .{ "filter.up.clean", up },
        .{ "filter.up.smudge", down },
        // `%f` is the path, quoted so a space and a quote stay one argument.
        .{ "filter.tag.clean", tag },
        .{ "filter.tag.smudge", drop },
        // Carriage returns out of the clean filter are normalised after it,
        // and put back before the smudge.
        .{ "filter.crlf.clean", crlf_command },
        .{ "filter.crlf.smudge", copy },
        .{ "filter.broken.clean", fail },
        .{ "filter.broken.smudge", fail },
    }, &.{
        .{ ".gitattributes", "*.up filter=up\n*.tag filter=tag\n*.crlf filter=crlf text eol=crlf\n*.txt ident\n*.broken filter=broken\n*.none filter=undefined\n" },
        .{ "a.up", "hello, world\n" },
        .{ "dir/it's a file.tag", "tagged\ncontent\n" },
        .{ "x.crlf", "one\ntwo\n" },
        .{ "id.txt", "$Id$\nbody\n" },
        .{ "b.broken", "raw\n" },
        .{ "c.none", "untouched\n" },
    });
    defer twin.deinit();

    try twin.theirs.exec(io, &.{ "add", "-A" });
    const theirs_tree = try treeOf(gpa, io, &twin.theirs);
    var report: filter.Report = .init(gpa);
    defer report.deinit();
    const ours_tree = try relicAdd(gpa, io, twin.ours.dir, .{ .programs = .{ .environ = &env }, .report = &report });
    try testing.expect(ours_tree.eql(theirs_tree));
    // The broken filter was passed over, and said so.
    try expect.equal(@as(u32, 1), report.passed_over);
    try testing.expectEqualStrings("b.broken", report.failure.?.path);
    try expect.equal(filter.Reason.exited, report.failure.?.reason);

    const blob = try twin.theirs.run(io, &.{ "cat-file", "blob", ":dir/it's a file.tag" });
    defer gpa.free(blob);
    try testing.expectEqualStrings("path=dir/it's a file.tag\ntagged\ncontent\n", blob);

    // Out again: git from its index, relic from the tree into an empty
    // working tree.
    try emptyWorktree(io, twin.theirs.dir);
    try twin.theirs.exec(io, &.{ "checkout", "--", "." });
    try emptyWorktree(io, twin.ours.dir);
    var out_report: filter.Report = .init(gpa);
    defer out_report.deinit();
    const written = try relicCheckout(gpa, io, twin.ours.dir, ours_tree, .{ .programs = .{ .environ = &env }, .report = &out_report });
    try expect.equal(@as(u32, 7), written.written);
    for ([_][]const u8{ "a.up", "dir/it's a file.tag", "x.crlf", "id.txt", "b.broken", "c.none", ".gitattributes" }) |path| {
        try expectSameFile(gpa, io, &twin.ours, &twin.theirs, path);
    }
    const crlf = try twin.ours.readFile(io, "x.crlf");
    defer gpa.free(crlf);
    try testing.expectEqualStrings("one\r\ntwo\r\n", crlf);
    try expect.equal(@as(u32, 1), out_report.passed_over);

    // And git finds nothing to stage between relic's index and relic's
    // working tree, which it asks through the same filters.
    const diff = try twin.ours.run(io, &.{ "diff", "--stat" });
    defer gpa.free(diff);
    try testing.expectEqualStrings("", diff);
}

test "the conversion order is the order git runs, not the one its manual gives" {
    const gpa = testing.allocator;
    const io = testing.io;
    // On the way in the line endings are decided before `ident` removes a
    // lone carriage return; on the way out `$Id$` names the blob as stored.
    var twin = try Twin.init(gpa, io, &.{}, &.{
        .{ ".gitattributes", "*.in text=auto ident\n*.out text eol=crlf ident\n" },
        .{ "f.in", "$Id: a\rb $\r\nline\r\n" },
        .{ "g.out", "$Id$\nx\n" },
    });
    defer twin.deinit();
    try twin.theirs.exec(io, &.{ "add", "-A" });
    const theirs_tree = try treeOf(gpa, io, &twin.theirs);
    const ours_tree = try relicAdd(gpa, io, twin.ours.dir, .{});
    try testing.expect(ours_tree.eql(theirs_tree));
    const stored = try twin.theirs.run(io, &.{ "cat-file", "blob", ":f.in" });
    defer gpa.free(stored);
    try testing.expectEqualStrings("$Id$\r\nline\r\n", stored);

    try emptyWorktree(io, twin.theirs.dir);
    try twin.theirs.exec(io, &.{ "checkout", "--", "." });
    try emptyWorktree(io, twin.ours.dir);
    _ = try relicCheckout(gpa, io, twin.ours.dir, ours_tree, .{});
    try expectSameFile(gpa, io, &twin.ours, &twin.theirs, "f.in");
    try expectSameFile(gpa, io, &twin.ours, &twin.theirs, "g.out");
    const g = try twin.ours.readFile(io, "g.out");
    defer gpa.free(g);
    try testing.expectEqualStrings("$Id: 093cd7cf40884a9ffe9014d667e7edf3593ec7fb $\r\nx\r\n", g);
}

/// The helper as a `filter.<driver>.process` command line.
fn helperCommand(gpa: std.mem.Allocator, args: []const u8) ![]u8 {
    return testgit.fixtureCommand(gpa, suite.path(.filter_helper), args);
}

/// Give each caller its own process logs, independent of later git commands.
fn loggedHelperCommand(gpa: std.mem.Allocator, io: Io, dir: Io.Dir) ![]u8 {
    const path = try dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(path);
    if (builtin.target.os.tag == .windows) std.mem.replaceScalar(u8, path, '\\', '/');
    const arg = try gpa.print("--log={s}", .{path});
    defer gpa.free(arg);
    return helperCommand(gpa, arg);
}

/// The requests each helper process that ran was sent, one string per
/// process.
fn helperLogs(gpa: std.mem.Allocator, io: Io, dir: Io.Dir) !std.ArrayList([]u8) {
    var logs: std.ArrayList([]u8) = .empty;
    errdefer {
        for (logs.items) |l| gpa.free(l);
        logs.deinit(gpa);
    }
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        try logs.append(gpa, try dir.readFileAlloc(io, entry.name, gpa, .limited(1 << 20)));
    }
    return logs;
}

fn freeLogs(gpa: std.mem.Allocator, logs: *std.ArrayList([]u8)) void {
    for (logs.items) |l| gpa.free(l);
    logs.deinit(gpa);
}

test "a process filter stores what git stores, one process for the whole add" {
    try processFilterAdd(false);
}

test "a process filter's add log excludes write-tree's racy-index recheck" {
    try processFilterAdd(true);
}

fn processFilterAdd(racy: bool) !void {
    const gpa = testing.allocator;
    const io = testing.io;
    var env = try environ(gpa);
    defer env.deinit();
    var git_logs_tmp = testing.tmpDir(.{ .iterate = true });
    defer git_logs_tmp.cleanup();
    var relic_logs_tmp = testing.tmpDir(.{ .iterate = true });
    defer relic_logs_tmp.cleanup();
    const command = try loggedHelperCommand(gpa, io, git_logs_tmp.dir);
    defer gpa.free(command);
    const relic_command = try loggedHelperCommand(gpa, io, relic_logs_tmp.dir);
    defer gpa.free(relic_command);
    const fail = try testgit.fixtureCommand(gpa, suite.path(.process_fixture), "fail");
    defer gpa.free(fail);

    var twin = try Twin.init(gpa, io, &.{
        .{ "filter.rot.process", command },
        // The process is used where both are configured.
        .{ "filter.rot.clean", fail },
        .{ "filter.rot.required", "true" },
    }, &.{
        .{ ".gitattributes", "*.r filter=rot\n" },
        .{ "a.r", "Hello\n" },
        .{ "sub/b.r", "second file\n" },
        .{ "c.r", "" },
    });
    defer twin.deinit();
    try twin.ours.setConfig(io, "filter.rot.process", relic_command);

    if (racy) {
        // Only a.r is newer than the index, so write-tree rechecks just it
        // through a fresh filter process when it saves its cache-tree.
        for ([_][]const u8{ ".gitattributes", "sub/b.r", "c.r" }) |path| {
            try fs.setTimestamps(io, twin.theirs.dir, path, .{
                .modify_timestamp = .{ .new = .{ .nanoseconds = 1_000_000_000 * std.time.ns_per_s } },
            });
        }
        const later: i96 = (Io.Clock.real.now(io).toSeconds() + 60) * std.time.ns_per_s;
        try fs.setTimestamps(io, twin.theirs.dir, "a.r", .{
            .modify_timestamp = .{ .new = .{ .nanoseconds = later } },
        });
    }

    try twin.theirs.exec(io, &.{ "add", "-A" });
    // Snapshot only the add's requests. write-tree can start another
    // process to check racily clean entries before it writes the index.
    var git_logs = try helperLogs(gpa, io, git_logs_tmp.dir);
    defer freeLogs(gpa, &git_logs);
    try expect.equal(@as(usize, 1), git_logs.items.len);
    try expect.equal(@as(usize, 3), std.mem.count(u8, git_logs.items[0], "clean "));
    const theirs_tree = try treeOf(gpa, io, &twin.theirs);
    const blob = try twin.theirs.run(io, &.{ "cat-file", "blob", ":a.r" });
    defer gpa.free(blob);
    try testing.expectEqualStrings("Uryyb\n", blob);

    if (racy) {
        var after = try helperLogs(gpa, io, git_logs_tmp.dir);
        defer freeLogs(gpa, &after);
        try expect.equal(@as(usize, 2), after.items.len);
        var requests: usize = 0;
        for (after.items) |l| requests += std.mem.count(u8, l, "clean ");
        try expect.equal(@as(usize, 4), requests);
    }

    const ours_tree = try relicAdd(gpa, io, twin.ours.dir, .{ .programs = .{ .environ = &env } });
    try testing.expect(ours_tree.eql(theirs_tree));

    var logs = try helperLogs(gpa, io, relic_logs_tmp.dir);
    defer freeLogs(gpa, &logs);
    try expect.equal(@as(usize, 1), logs.items.len);
    for (logs.items) |l| try expect.equal(@as(usize, 3), std.mem.count(u8, l, "clean "));
}

test "a delayed smudge is written after the rest, as git writes it" {
    const gpa = testing.allocator;
    const io = testing.io;
    var env = try environ(gpa);
    defer env.deinit();
    var log_tmp = testing.tmpDir(.{ .iterate = true });
    defer log_tmp.cleanup();
    const log_path = try log_tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(log_path);
    if (builtin.target.os.tag == .windows) std.mem.replaceScalar(u8, log_path, '\\', '/');
    const args = try gpa.print("--delay --log={s}", .{log_path});
    defer gpa.free(args);
    const command = try helperCommand(gpa, args);
    defer gpa.free(command);

    var twin = try Twin.init(gpa, io, &.{
        .{ "filter.rot.process", command },
    }, &.{
        .{ ".gitattributes", "*.r filter=rot\n" },
        .{ "a.r", "Hello\n" },
        .{ "sub/b.r", "second file\n" },
        .{ "c.r", "third\n" },
        .{ "plain.txt", "not filtered\n" },
    });
    defer twin.deinit();

    try twin.theirs.exec(io, &.{ "add", "-A" });
    try emptyWorktree(io, twin.theirs.dir);
    try twin.theirs.exec(io, &.{ "checkout", "--", "." });

    const ours_tree = try relicAdd(gpa, io, twin.ours.dir, .{ .programs = .{ .environ = &env } });
    try emptyWorktree(io, twin.ours.dir);
    var existing = try helperLogs(gpa, io, log_tmp.dir);
    const processes_before = existing.items.len;
    freeLogs(gpa, &existing);

    const outcome = try relicCheckout(gpa, io, twin.ours.dir, ours_tree, .{ .programs = .{ .environ = &env } });
    try expect.equal(@as(u32, 5), outcome.written);
    for ([_][]const u8{ "a.r", "sub/b.r", "c.r", "plain.txt" }) |path| {
        try expectSameFile(gpa, io, &twin.ours, &twin.theirs, path);
    }
    const a = try twin.ours.readFile(io, "a.r");
    defer gpa.free(a);
    try testing.expectEqualStrings("Hello\n", a);

    // Each file was delayed, then asked for one at a time.
    var logs = try helperLogs(gpa, io, log_tmp.dir);
    defer freeLogs(gpa, &logs);
    try expect.equal(processes_before + 1, logs.items.len);
    // Two checkouts ran the filter, git's and relic's, and each asked the
    // same way.
    var checkouts: usize = 0;
    for (logs.items) |l| {
        if (std.mem.count(u8, l, "smudge a.r can-delay") != 1) continue;
        if (std.mem.find(u8, l, "clean ") != null) continue;
        checkouts += 1;
        try testing.expect(std.mem.count(u8, l, "list_available_blobs") >= 4);
        try expect.equal(@as(usize, 3), std.mem.count(u8, l, " can-delay"));
    }
    try expect.equal(@as(usize, 2), checkouts);

    // The index relic wrote describes files git calls unmodified.
    const status = try twin.ours.run(io, &.{ "diff", "--stat" });
    defer gpa.free(status);
    try testing.expectEqualStrings("", status);
}

test "a failing required filter stops the add by name, as it stops git" {
    const gpa = testing.allocator;
    const io = testing.io;
    var env = try environ(gpa);
    defer env.deinit();
    const reject = try testgit.fixtureCommand(gpa, suite.path(.process_fixture), "reject-filter");
    defer gpa.free(reject);
    const copy = try testgit.fixtureCommand(gpa, suite.path(.process_fixture), "copy");
    defer gpa.free(copy);
    var twin = try Twin.init(gpa, io, &.{
        .{ "filter.must.clean", reject },
        .{ "filter.must.required", "true" },
    }, &.{
        .{ ".gitattributes", "*.m filter=must\n" },
        .{ "a.m", "content\n" },
    });
    defer twin.deinit();

    twin.theirs.report_failures = false;
    try expect.failure(error.GitFailed, twin.theirs.exec(io, &.{ "add", "-A" }));

    var report: filter.Report = .init(gpa);
    defer report.deinit();
    try expect.failure(error.FilterFailed, relicAdd(gpa, io, twin.ours.dir, .{
        .programs = .{ .environ = &env },
        .report = &report,
    }));
    const failure = report.failure.?;
    try testing.expectEqualStrings("a.m", failure.path);
    try testing.expectEqualStrings("must", failure.driver);
    try expect.equal(filter.Reason.exited, failure.reason);
    try testing.expectEqualStrings("nope\n", failure.detail);

    // A required driver with nothing to run for the direction fails too.
    try twin.ours.exec(io, &.{ "config", "--unset", "filter.must.clean" });
    try twin.ours.setConfig(io, "filter.must.smudge", copy);
    try expect.failure(error.FilterFailed, relicAdd(gpa, io, twin.ours.dir, .{ .programs = .{ .environ = &env } }));
}

test "without programs a required filter is refused by name and any other is passed over" {
    const gpa = testing.allocator;
    const io = testing.io;
    var twin = try Twin.init(gpa, io, &.{
        .{ "filter.must.clean", "tr a-z A-Z" },
        .{ "filter.must.required", "true" },
        .{ "filter.may.clean", "tr a-z A-Z" },
    }, &.{
        .{ ".gitattributes", "*.may filter=may\n" },
        .{ "a.may", "content\n" },
    });
    defer twin.deinit();

    var report: filter.Report = .init(gpa);
    defer report.deinit();
    const tree = try relicAdd(gpa, io, twin.ours.dir, .{ .report = &report });
    try expect.equal(@as(u32, 1), report.passed_over);
    try expect.equal(filter.Reason.needs_program, report.failure.?.reason);
    // Stored as it is on the disk, the filter not run.
    try twin.theirs.exec(io, &.{ "-c", "filter.may.clean=", "add", "-A" });
    try testing.expect(tree.eql(try treeOf(gpa, io, &twin.theirs)));

    try twin.ours.writeFile(io, ".gitattributes", "*.may filter=must\n");
    try twin.ours.writeFile(io, "a.may", "changed content\n");
    try expect.failure(error.UnsupportedAttribute, relicAdd(gpa, io, twin.ours.dir, .{ .report = &report }));
    try testing.expectEqualStrings("must", report.failure.?.driver);
}

test "a process filter's error passes one file over and its abort stops the command, as in git" {
    const gpa = testing.allocator;
    const io = testing.io;
    var env = try environ(gpa);
    defer env.deinit();

    const erring = try helperCommand(gpa, "--error=b.r");
    defer gpa.free(erring);
    var twin = try Twin.init(gpa, io, &.{.{ "filter.rot.process", erring }}, &.{
        .{ ".gitattributes", "*.r filter=rot\n" },
        .{ "a.r", "Hello\n" },
        .{ "b.r", "World\n" },
    });
    defer twin.deinit();
    try twin.theirs.exec(io, &.{ "add", "-A" });
    var report: filter.Report = .init(gpa);
    defer report.deinit();
    try testing.expect((try relicAdd(gpa, io, twin.ours.dir, .{ .programs = .{ .environ = &env }, .report = &report }))
        .eql(try treeOf(gpa, io, &twin.theirs)));
    try expect.equal(filter.Reason.status_error, report.failure.?.reason);
    try testing.expectEqualStrings("b.r", report.failure.?.path);

    const aborting = try helperCommand(gpa, "--abort");
    defer gpa.free(aborting);
    for ([_]*testgit.Repo{ &twin.ours, &twin.theirs }) |r| {
        try r.setConfig(io, "filter.rot.process", aborting);
        try r.writeFile(io, "a.r", "changed\n");
        try r.writeFile(io, "b.r", "changed too\n");
    }
    try twin.theirs.exec(io, &.{ "add", "-A" });
    try testing.expect((try relicAdd(gpa, io, twin.ours.dir, .{ .programs = .{ .environ = &env } }))
        .eql(try treeOf(gpa, io, &twin.theirs)));
}

test "a process filter that does not speak pkt-line is a named error, as it is fatal to git" {
    const gpa = testing.allocator;
    const io = testing.io;
    var env = try environ(gpa);
    defer env.deinit();
    const garbage = try helperCommand(gpa, "--garbage");
    defer gpa.free(garbage);
    var twin = try Twin.init(gpa, io, &.{.{ "filter.rot.process", garbage }}, &.{
        .{ ".gitattributes", "*.r filter=rot\n" },
        .{ "a.r", "Hello\n" },
    });
    defer twin.deinit();
    twin.theirs.report_failures = false;
    try expect.failure(error.GitFailed, twin.theirs.exec(io, &.{ "add", "-A" }));
    try expect.failure(error.FilterReply, relicAdd(gpa, io, twin.ours.dir, .{ .programs = .{ .environ = &env } }));

    // One still writing what is no answer is stopped, not waited for, and
    // one that let a text slip before a good answer is not asked again,
    // where it would answer for the file before. No file's error, neither
    // is passed over.
    for ([_][]const u8{ "--flood", "--stray" }) |arg| {
        const command = try helperCommand(gpa, arg);
        defer gpa.free(command);
        for ([_]*testgit.Repo{ &twin.ours, &twin.theirs }) |r| {
            try r.setConfig(io, "filter.rot.process", command);
            for ([_][]const u8{ "b.r", "c.r" }) |path| try r.writeFile(io, path, path);
        }
        try expect.failure(error.GitFailed, twin.theirs.exec(io, &.{ "add", "-A", "--ignore-errors" }));
        for ([_]bool{ false, true }) |ignore_errors| {
            try expect.failure(error.FilterReply, relicAdd(gpa, io, twin.ours.dir, .{ .programs = .{ .environ = &env }, .ignore_errors = ignore_errors }));
        }
    }

    // A filter that will not start is passed over, which is what git does
    // when the greeting never comes.
    const silent = try testgit.fixtureCommand(gpa, suite.path(.process_fixture), "silent");
    defer gpa.free(silent);
    try twin.ours.setConfig(io, "filter.rot.process", silent);
    var report: filter.Report = .init(gpa);
    defer report.deinit();
    _ = try relicAdd(gpa, io, twin.ours.dir, .{ .programs = .{ .environ = &env }, .report = &report });
    try expect.equal(filter.Reason.not_started, report.failure.?.reason);
}

test "status compares a filtered file through what it would be stored as" {
    const gpa = testing.allocator;
    const io = testing.io;
    var env = try environ(gpa);
    defer env.deinit();
    const command = try helperCommand(gpa, "");
    defer gpa.free(command);
    var twin = try Twin.init(gpa, io, &.{.{ "filter.rot.process", command }}, &.{
        .{ ".gitattributes", "*.r filter=rot\n" },
        .{ "same.r", "Hello\n" },
        .{ "changed.r", "before\n" },
    });
    defer twin.deinit();
    const r = &twin.ours;
    _ = try relicAdd(gpa, io, r.dir, .{ .programs = .{ .environ = &env } });
    try r.exec(io, &.{ "commit", "-q", "-m", "one" });

    // Rewritten with the same bytes, so the stat no longer matches and the
    // content has to be asked; and changed.
    try r.dir.deleteFile(io, "same.r");
    try r.writeFile(io, "same.r", "Hello\n");
    try r.writeFile(io, "changed.r", "after\n");

    var repo = try repo_mod.Repository.open(gpa, io, r.dir, .{});
    defer repo.deinit(io);
    var drivers = try repo.loadFilters(io, .{});
    defer drivers.deinit(io);
    var state = try repo.loadWorktree(io, .{ .filters = .{ .drivers = &drivers } });
    defer state.deinit(io);
    const rules = state.rules();
    var index = try repo.openIndex(io);
    defer index.deinit();
    var result = try worktree.status(gpa, io, r.dir, .{ .index = &index, .db = repo.objectDatabase() }, .{
        .rules = rules,
        .head_tree = try repo.headTree(io),
        .programs = .{ .environ = &env },
    });
    defer result.deinit();
    try testing.expect(result.find("same.r") == null);
    try expect.equal(worktree.Change.modified, result.find("changed.r").?.unstaged);

    const porcelain = try r.run(io, &.{ "status", "--porcelain" });
    defer gpa.free(porcelain);
    try testing.expectEqualStrings(" M changed.r\n", porcelain);
}

test "a file only touched does not stop a checkout that changes it: it is compared through its filter, as in git" {
    const gpa = testing.allocator;
    const io = testing.io;
    var env = try environ(gpa);
    defer env.deinit();
    const command = try helperCommand(gpa, "");
    defer gpa.free(command);
    var twin = try Twin.init(gpa, io, &.{
        .{ "filter.rot.process", command },
        .{ "filter.rot.required", "true" },
    }, &.{
        .{ ".gitattributes", "*.r filter=rot\n" },
        .{ "a.r", "Hello\n" },
    });
    defer twin.deinit();
    const long_ago: Io.File.SetTimestampsOptions = .{ .modify_timestamp = .{ .new = .{ .nanoseconds = 1_000_000_000 * std.time.ns_per_s } } };
    for ([_]*testgit.Repo{ &twin.ours, &twin.theirs }) |r| {
        try r.exec(io, &.{ "add", "-A" });
        try r.exec(io, &.{ "commit", "-q", "-m", "one" });
        try r.exec(io, &.{ "branch", "one" });
        try r.writeFile(io, "a.r", "Other\n");
        try r.exec(io, &.{ "commit", "-q", "-a", "-m", "two" });
        try r.exec(io, &.{ "tag", "two" });
        try r.exec(io, &.{ "checkout", "-q", "one" });
        try fs.setTimestamps(io, r.dir, "a.r", long_ago);
    }
    try twin.theirs.exec(io, &.{ "checkout", "-q", "two" });

    var repo = try repo_mod.Repository.open(gpa, io, twin.ours.dir, .{});
    defer repo.deinit(io);
    var drivers = try repo.loadFilters(io, .{});
    defer drivers.deinit(io);
    var state = try repo.loadWorktree(io, .{ .filters = .{ .drivers = &drivers } });
    defer state.deinit(io);
    const rules = state.rules();
    var index = try repo.openIndex(io);
    defer index.deinit();
    const tree_text = try twin.ours.line(io, &.{ "rev-parse", "two^{tree}" });
    defer gpa.free(tree_text);
    var report: filter.Report = .init(gpa);
    defer report.deinit();
    _ = try worktree.checkout(gpa, io, twin.ours.dir, .{
        .index = &index,
        .db = repo.objectDatabase(),
        .tree = try Oid.parse(.sha1, tree_text),
        .mode = .replace_staged,
    }, .{ .rules = rules, .programs = .{ .environ = &env }, .filter_report = &report });
    try testing.expect(report.failure == null);
    try expectSameFile(gpa, io, &twin.ours, &twin.theirs, "a.r");
}

test "a cancel that stops a read or write of a process filter's pipes is Canceled, not the filter gone" {
    const gpa = testing.allocator;
    const io = testing.io;
    var env = try environ(gpa);
    defer env.deinit();
    const command = try helperCommand(gpa, "--delay");
    defer gpa.free(command);
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const Talk = struct {
        programs: program.Programs,
        command: []const u8,
        cwd: Io.Dir,
        // The handshake, a request, one the filter delays, its list and the
        // delayed file asked for. The reaping is cancel-protected cleanup,
        // done through the test's own Io, where no cancel is planned.
        pub fn run(t: *const @This(), run_io: Io) !void {
            const p = try filter.Process.open(gpa, run_io, t.programs, t.command, t.cwd);
            defer p.deinit(io);
            errdefer p.kill(io);
            const clean = try p.protocol.request(gpa, .{ .command = .clean, .path = "a.r", .content = "Hello\n" });
            try testing.expect(clean == .content);
            gpa.free(clean.content);
            try expect.equal(filter.Protocol.Reply.delayed, try p.protocol.request(gpa, .{ .command = .smudge, .path = "b.r", .content = "Uryyb\n", .can_delay = true }));
            const available = try p.protocol.listAvailable(gpa);
            defer {
                for (available.paths) |path| gpa.free(path);
                gpa.free(available.paths);
            }
            const smudged = try p.protocol.request(gpa, .{ .command = .smudge, .path = "b.r", .content = "" });
            try testing.expect(smudged == .content);
            gpa.free(smudged.content);
        }
    };
    const talk: Talk = .{ .programs = .{ .environ = &env }, .command = command, .cwd = tmp.dir };
    try testing_io.eachCallCanceled(gpa, io, &talk, .file_read_streaming);
    try testing_io.eachCallCanceled(gpa, io, &talk, .file_write_streaming);
}

test "a filter command set to nothing runs nothing, and a process set to nothing hides the others, as in git" {
    const gpa = testing.allocator;
    const io = testing.io;
    var env = try environ(gpa);
    defer env.deinit();
    const upper = try testgit.fixtureCommand(gpa, suite.path(.process_fixture), "upper");
    defer gpa.free(upper);
    var twin = try Twin.init(gpa, io, &.{
        .{ "filter.hidden.process", "" },
        .{ "filter.hidden.clean", upper },
        .{ "filter.hidden.smudge", upper },
        .{ "filter.nothing.clean", "" },
        .{ "filter.nothing.smudge", "" },
        .{ "filter.again.clean", upper },
    }, &.{
        .{ ".gitattributes", "*.h filter=hidden\n*.n filter=nothing\n*.a filter=again\n" },
        .{ "a.h", "Hello\n" },
        .{ "a.n", "Hello\n" },
        .{ "a.a", "Hello\n" },
    });
    defer twin.deinit();
    try twin.theirs.exec(io, &.{ "add", "-A" });
    const tree = try relicAdd(gpa, io, twin.ours.dir, .{ .programs = .{ .environ = &env } });
    try testing.expect(tree.eql(try treeOf(gpa, io, &twin.theirs)));
    const blob = try twin.ours.run(io, &.{ "cat-file", "blob", ":a.h" });
    defer gpa.free(blob);
    try testing.expectEqualStrings("Hello\n", blob);
    try emptyWorktree(io, twin.ours.dir);
    try emptyWorktree(io, twin.theirs.dir);
    _ = try relicCheckout(gpa, io, twin.ours.dir, tree, .{ .programs = .{ .environ = &env } });
    try twin.theirs.exec(io, &.{ "checkout", "--", "." });
    for ([_][]const u8{ "a.h", "a.n", "a.a" }) |path| try expectSameFile(gpa, io, &twin.ours, &twin.theirs, path);

    // A required one with nothing to run fails, there as here.
    for ([_]*testgit.Repo{ &twin.ours, &twin.theirs }) |r| {
        try r.setConfig(io, "filter.hidden.required", "true");
        try r.writeFile(io, "b.h", "more\n");
    }
    twin.theirs.report_failures = false;
    try expect.failure(error.GitFailed, twin.theirs.exec(io, &.{ "add", "-A" }));
    try expect.failure(error.FilterFailed, relicAdd(gpa, io, twin.ours.dir, .{ .programs = .{ .environ = &env } }));
}
