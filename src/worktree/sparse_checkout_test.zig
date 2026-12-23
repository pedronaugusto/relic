//! `sparse_checkout` where a filter stands between a blob and its file:
//! git runs the command in one repository and relic in its twin, and the
//! files and the index each leaves are compared.
const std = @import("std");
const expect = @import("shakedown").expect;
const suite = @import("../testing/helpers.zig");
const testgit = @import("../testing/git.zig");
const ft = @import("../testing/filters.zig");
const repo_mod = @import("../repo/repo.zig");
const filter = @import("../checkout/filter.zig");
const fs = @import("../fs/fs.zig");
const sparse_checkout = @import("sparse_checkout.zig");

const Io = std.Io;
const testing = std.testing;

const files = [_][2][]const u8{
    .{ "A/a.txt", "a\n" },
    .{ "D/d.txt", "d\n" },
    .{ "E/e.x", "hello, world\n" },
};

/// `git ls-files -t` and the pattern file, which a refused operation leaves
/// as they were.
fn stateOf(gpa: std.mem.Allocator, io: Io, r: *testgit.Repo) ![]u8 {
    const entries = try r.run(io, &.{ "ls-files", "-t" });
    defer gpa.free(entries);
    const patterns = try r.readFile(io, ".git/info/sparse-checkout");
    defer gpa.free(patterns);
    return gpa.print("{s}\n{s}", .{ entries, patterns });
}

fn expectAbsent(io: Io, r: *testgit.Repo, path: []const u8) !void {
    try testing.expect(try fs.statAt(io, r.dir, path) == null);
}

test "a file that leaves and comes back goes through its filter, under the index's attributes, as git's does" {
    const gpa = testing.allocator;
    const io = testing.io;
    var env = try ft.environ(gpa);
    defer env.deinit();
    const upper = try testgit.fixtureCommand(gpa, suite.path(.process_fixture), "upper");
    defer gpa.free(upper);
    const lower = try testgit.fixtureCommand(gpa, suite.path(.process_fixture), "lower");
    defer gpa.free(lower);
    const process = try testgit.fixtureCommand(gpa, suite.path(.filter_helper), "--delay");
    defer gpa.free(process);

    const lines: []const [2][]const u8 = &.{ .{ "filter.f.clean", upper }, .{ "filter.f.smudge", lower }, .{ "filter.f.required", "true" } };
    const delaying: []const [2][]const u8 = &.{ .{ "filter.f.process", process }, .{ "filter.f.required", "true" } };
    const Case = struct { config: []const [2][]const u8, attributes: []const u8, mode: []const u8, narrow: []const u8, wide: []const u8 };
    for ([_]Case{
        .{ .config = lines, .attributes = ".gitattributes", .mode = "--cone", .narrow = "A", .wide = "E" },
        .{ .config = delaying, .attributes = ".gitattributes", .mode = "--cone", .narrow = "A", .wide = "E" },
        // The attributes come back with the file they name.
        .{ .config = lines, .attributes = "E/.gitattributes", .mode = "--cone", .narrow = "A", .wide = "E" },
        // The attributes are in the index alone.
        .{ .config = lines, .attributes = ".gitattributes", .mode = "--no-cone", .narrow = "/A/", .wide = "/E/" },
    }) |case| {
        var twin = try ft.Twin.init(gpa, io, case.config, &files);
        defer twin.deinit();
        for ([_]*testgit.Repo{ &twin.ours, &twin.theirs }) |r| {
            try r.writeFile(io, case.attributes, "*.x filter=f\n");
            // Newer than the index: only the content says it is unchanged.
            try fs.setTimestamps(io, r.dir, "E/e.x", .{ .modify_timestamp = .{ .new = .{ .nanoseconds = 2_000_000_000 * std.time.ns_per_s } } });
            try r.exec(io, &.{ "add", "-A" });
            try r.exec(io, &.{ "commit", "-q", "-m", "one" });
        }
        try twin.theirs.exec(io, &.{ "sparse-checkout", "set", case.mode, case.narrow });
        try twin.theirs.exec(io, &.{ "sparse-checkout", "add", case.wide });

        var repo = try repo_mod.Repository.open(gpa, io, twin.ours.dir, .{});
        defer repo.deinit(io);
        var drivers = try repo.loadFilters(io, .{});
        defer drivers.deinit(io);
        const options: sparse_checkout.Options = .{
            .cone = std.mem.eql(u8, case.mode, "--cone"),
            .grants = .{ .programs = .{ .environ = &env }, .hooks = null, .filters = .{ .drivers = &drivers } },
        };
        const narrowed = try sparse_checkout.set(io, &repo, &.{case.narrow}, options);
        try expect.equal(@as(u32, 0), narrowed.update.kept_dirty);
        try expectAbsent(io, &twin.ours, "E/e.x");
        _ = try sparse_checkout.add(io, &repo, &.{case.wide}, options);

        const back = try twin.ours.readFile(io, "E/e.x");
        defer gpa.free(back);
        try testing.expectEqualStrings("hello, world\n", back);
        try ft.expectSameFile(gpa, io, &twin.ours, &twin.theirs, "E/e.x");
        const theirs = try stateOf(gpa, io, &twin.theirs);
        defer gpa.free(theirs);
        const ours = try stateOf(gpa, io, &twin.ours);
        defer gpa.free(ours);
        try testing.expectEqualStrings(theirs, ours);
        const status = try twin.ours.run(io, &.{ "status", "--porcelain" });
        defer gpa.free(status);
        try testing.expectEqualStrings("", status);

        // Out once more, and back with everything else.
        try twin.theirs.exec(io, &.{ "sparse-checkout", "set", case.mode, case.narrow });
        try twin.theirs.exec(io, &.{ "sparse-checkout", "disable" });
        _ = try sparse_checkout.set(io, &repo, &.{case.narrow}, options);
        try expectAbsent(io, &twin.ours, "E/e.x");
        _ = try sparse_checkout.disable(io, &repo, .{ .grants = .{ .programs = .{ .environ = &env }, .hooks = null, .filters = .{ .drivers = &drivers } } });
        try testing.expect(!(try sparse_checkout.settings(io, &repo)).enabled);
        try ft.expectSameFile(gpa, io, &twin.ours, &twin.theirs, "E/e.x");
        const theirs_full = try stateOf(gpa, io, &twin.theirs);
        defer gpa.free(theirs_full);
        const ours_full = try stateOf(gpa, io, &twin.ours);
        defer gpa.free(ours_full);
        try testing.expectEqualStrings(theirs_full, ours_full);
    }
}

test "a required filter that cannot run stops the operation with every file where it was" {
    const gpa = testing.allocator;
    const io = testing.io;
    var env = try ft.environ(gpa);
    defer env.deinit();
    const upper = try testgit.fixtureCommand(gpa, suite.path(.process_fixture), "upper");
    defer gpa.free(upper);
    const fail = try testgit.fixtureCommand(gpa, suite.path(.process_fixture), "fail");
    defer gpa.free(fail);

    const Given = enum { nothing, drivers, everything };
    const Case = struct { smudge: []const u8, given: Given, failure: anyerror, reason: filter.Reason };
    for ([_]Case{
        .{ .smudge = upper, .given = .nothing, .failure = error.UnsupportedAttribute, .reason = .needs_program },
        .{ .smudge = upper, .given = .drivers, .failure = error.UnsupportedAttribute, .reason = .needs_program },
        .{ .smudge = "", .given = .everything, .failure = error.FilterFailed, .reason = .no_command },
        .{ .smudge = fail, .given = .everything, .failure = error.FilterFailed, .reason = .exited },
    }) |case| {
        var twin = try ft.Twin.init(gpa, io, &.{ .{ "filter.f.clean", upper }, .{ "filter.f.smudge", case.smudge }, .{ "filter.f.required", "true" } }, &files);
        defer twin.deinit();
        const r = &twin.ours;
        try r.writeFile(io, ".gitattributes", "*.x filter=f\n");
        try r.exec(io, &.{ "add", "-A" });
        try r.exec(io, &.{ "commit", "-q", "-m", "one" });
        try r.exec(io, &.{ "sparse-checkout", "set", "A" });
        const before = try stateOf(gpa, io, r);
        defer gpa.free(before);

        var repo = try repo_mod.Repository.open(gpa, io, r.dir, .{});
        defer repo.deinit(io);
        var drivers = try repo.loadFilters(io, .{});
        defer drivers.deinit(io);
        var report: filter.Report = .init(gpa);
        defer report.deinit();
        // `A` leaves, and `D` and `E` come back.
        try expect.failure(case.failure, sparse_checkout.set(io, &repo, &.{ "D", "E" }, .{
            .grants = .{ .programs = if (case.given == .everything) .{ .environ = &env } else null, .hooks = null, .filters = if (case.given == .nothing) .none else .{ .drivers = &drivers } },
            .filter_report = &report,
        }));
        try testing.expectEqualStrings("E/e.x", report.failure.?.path);
        try testing.expectEqualStrings("f", report.failure.?.driver);
        try expect.equal(case.reason, report.failure.?.reason);
        try testing.expect(try fs.statAt(io, r.dir, "A/a.txt") != null);
        try expectAbsent(io, r, "E/e.x");
        // A filter known to be missing is refused before anything is written.
        if (case.reason != .exited) {
            try expectAbsent(io, r, "D");
            const after = try stateOf(gpa, io, r);
            defer gpa.free(after);
            try testing.expectEqualStrings(before, after);
        }
        const status = try r.run(io, &.{ "status", "--porcelain" });
        defer gpa.free(status);
        try testing.expectEqualStrings("", status);

        // `disable` brings the same file back, and the worktree stays sparse.
        try expect.failure(case.failure, sparse_checkout.disable(io, &repo, .{
            .grants = .{ .programs = if (case.given == .everything) .{ .environ = &env } else null, .hooks = null, .filters = if (case.given == .nothing) .none else .{ .drivers = &drivers } },
        }));
        try testing.expect((try sparse_checkout.settings(io, &repo)).enabled);
        try expectAbsent(io, r, "E/e.x");
    }
}

test "a file made or changed while the others come back stays as it is and shows as changed" {
    const gpa = testing.allocator;
    const io = testing.io;
    var env = try ft.environ(gpa);
    defer env.deinit();
    // Two smudge filters do what someone at work in the directory might:
    // one makes a file before its turn comes, one changes a file that is
    // back already.
    const makes = try testgit.fixtureCommand(gpa, suite.path(.process_fixture), "copy-file .git/mine E/z.txt");
    defer gpa.free(makes);
    const changes = try testgit.fixtureCommand(gpa, suite.path(.process_fixture), "copy-file .git/mine E/a.txt");
    defer gpa.free(changes);
    var r = try testgit.Repo.init(gpa, io, &.{});
    defer r.deinit();
    try r.setConfig(io, "filter.m.smudge", makes);
    try r.setConfig(io, "filter.n.smudge", changes);
    for ([_][2][]const u8{
        .{ ".gitattributes", "*.x filter=m\n*.y filter=n\n" },
        .{ "A/a.txt", "a\n" },
        .{ "E/a.txt", "a\n" },
        .{ "E/m.x", "m\n" },
        .{ "E/n.y", "n\n" },
        .{ "E/z.txt", "z\n" },
    }) |file| try r.writeFile(io, file[0], file[1]);
    try r.exec(io, &.{ "add", "-A" });
    try r.exec(io, &.{ "commit", "-q", "-m", "one" });
    try r.exec(io, &.{ "sparse-checkout", "set", "A" });
    try r.writeFile(io, ".git/mine", "written meanwhile\n");
    {
        var repo = try repo_mod.Repository.open(gpa, io, r.dir, .{});
        defer repo.deinit(io);
        var drivers = try repo.loadFilters(io, .{});
        defer drivers.deinit(io);
        const back = try sparse_checkout.add(io, &repo, &.{"E"}, .{ .grants = .{ .programs = .{ .environ = &env }, .hooks = null, .filters = .{ .drivers = &drivers } } });
        try expect.equal(@as(u32, 3), back.update.restored);
        try expect.equal(@as(u32, 1), back.update.already_present);
    }
    for ([_][]const u8{ "E/a.txt", "E/z.txt" }) |path| {
        const bytes = try r.readFile(io, path);
        defer gpa.free(bytes);
        try testing.expectEqualStrings("written meanwhile\n", bytes);
    }
    const status = try r.run(io, &.{ "status", "--porcelain", "--", "E/a.txt", "E/z.txt" });
    defer gpa.free(status);
    try testing.expectEqualStrings(" M E/a.txt\n M E/z.txt\n", status);
}
