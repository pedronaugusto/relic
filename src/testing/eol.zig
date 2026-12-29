//! Line endings against the real git: the attributes and settings that
//! decide them, in twin repositories, git staging and checking out one and
//! relic the other.

const std = @import("std");
const expect = @import("shakedown").expect;
const Io = std.Io;

const testgit = @import("git.zig");
const ft = @import("filters.zig");
const repo_mod = @import("../repo/repo.zig");
const worktree = @import("../checkout/checkout.zig");

const testing = std.testing;

/// Stage `files` in both, compare the trees, then empty both working trees,
/// check out, and compare every file.
fn expectSameAsGit(gpa: std.mem.Allocator, io: Io, autocrlf: []const u8, files: []const [2][]const u8) !void {
    var twin = try ft.Twin.init(gpa, io, &.{.{ "core.autocrlf", autocrlf }}, files);
    defer twin.deinit();
    twin.ours.defaults = &testgit.settings_without_autocrlf;
    twin.theirs.defaults = &testgit.settings_without_autocrlf;

    try twin.theirs.exec(io, &.{ "add", "-A" });
    const theirs_tree = try ft.treeOf(gpa, io, &twin.theirs);
    const ours_tree = try ft.relicAdd(gpa, io, twin.ours.dir, .{});
    if (!ours_tree.eql(theirs_tree)) {
        const listing = try twin.theirs.run(io, &.{ "ls-files", "--eol", "-s" });
        defer gpa.free(listing);
        const ours = try twin.ours.run(io, &.{ "ls-files", "-s" });
        defer gpa.free(ours);
        std.debug.print("core.autocrlf={s}: relic's tree is not git's\ngit:\n{s}relic:\n{s}", .{ autocrlf, listing, ours });
        return error.TestUnexpectedResult;
    }

    try ft.emptyWorktree(io, twin.theirs.dir);
    try twin.theirs.exec(io, &.{ "checkout", "--", "." });
    try ft.emptyWorktree(io, twin.ours.dir);
    _ = try ft.relicCheckout(gpa, io, twin.ours.dir, ours_tree, .{});
    for (files) |file| try ft.expectSameFile(gpa, io, &twin.ours, &twin.theirs, file[0]);
}

test "a file whose line endings alone changed is modified to status and passed over by a diff, its stat left, as in git" {
    const gpa = testing.allocator;
    const io = testing.io;
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    git.defaults = &testgit.settings_without_autocrlf;
    try git.setConfig(io, "core.autocrlf", "true");
    try git.writeFile(io, "a", "a\r\nb\r\n");
    try git.exec(io, &.{ "add", "a" });
    try git.exec(io, &.{ "commit", "-q", "-m", "crlf" });
    try git.writeFile(io, "a", "a\nb\n");

    var repo = try repo_mod.Repository.open(gpa, io, git.dir, .{});
    defer repo.deinit(io);
    var state = try repo.loadWorktree(io, .{ .filters = .none });
    defer state.deinit(io);
    var index = try repo.openIndex(io);
    defer index.deinit();
    // The diff first: it must leave the entry as it is for the status.
    for ([_]bool{ true, false }) |diff| {
        var found = try worktree.status(gpa, io, git.dir, .{ .index = &index, .db = repo.objectDatabase() }, .{
            .rules = state.rules(),
            .head_tree = try repo.headTree(io),
            .changed_content = diff,
            .programs = null,
        });
        defer found.deinit();
        const theirs = try git.run(io, if (diff) &.{ "diff", "--name-only" } else &.{ "status", "--porcelain" });
        defer gpa.free(theirs);
        try testing.expectEqualStrings(if (diff) "" else " M a\n", theirs);
        try expect.equal(!diff, found.find("a") != null);
        if (found.find("a")) |entry| try expect.equal(worktree.Change.modified, entry.unstaged);
    }
    try testing.expect(!index.stat_refreshed);
}

test "the crlf attribute and every text value are read as git reads them" {
    const gpa = testing.allocator;
    const io = testing.io;
    const files = [_][2][]const u8{
        .{
            ".gitattributes",
            \\*.a crlf
            \\*.b -crlf
            \\*.c crlf=input
            \\*.d text=bogus
            \\*.k text=bogus crlf
            \\*.i crlf=input eol=crlf
            \\*.t text
            \\*.u text=input
            \\*.e eol=lf
            \\*.n !text crlf
            \\
        },
        .{ "f.a", "x\r\ny\r\nz\n" },
        .{ "f.b", "x\r\ny\r\n" },
        .{ "f.c", "x\r\ny\r\n" },
        .{ "f.d", "x\r\ny\r\n" },
        .{ "f.k", "x\r\ny\r\n" },
        .{ "f.i", "x\r\ny\n" },
        .{ "f.t", "x\r\ny\n" },
        .{ "f.u", "x\r\ny\n" },
        .{ "f.e", "x\r\ny\n" },
        .{ "f.n", "x\r\ny\n" },
        .{ "plain", "x\r\ny\n" },
    };
    for ([_][]const u8{ "false", "true", "input" }) |autocrlf| {
        try expectSameAsGit(gpa, io, autocrlf, &files);
    }
}

test "a file whose indexed version has CRLF endings keeps them where the content decides, as in git" {
    const gpa = testing.allocator;
    const io = testing.io;
    const cases = [_][2][]const u8{
        .{ "false", "* text=auto\n" },
        .{ "false", "* text=auto eol=crlf\n" },
        .{ "true", "" },
        .{ "input", "" },
        // `text` is not the content deciding, and normalises regardless.
        .{ "false", "* text\n" },
    };
    for (cases) |case| {
        var twin = try ft.Twin.init(gpa, io, &.{.{ "core.autocrlf", case[0] }}, &.{
            .{ "kept.txt", "one\r\ntwo\r\n" },
            .{ "touched.txt", "same\r\n" },
        });
        defer twin.deinit();
        twin.ours.defaults = &testgit.settings_without_autocrlf;
        twin.theirs.defaults = &testgit.settings_without_autocrlf;
        for ([_]*testgit.Repo{ &twin.ours, &twin.theirs }) |r| {
            // Committed with its carriage returns, before any rule said
            // otherwise.
            try r.exec(io, &.{ "-c", "core.autocrlf=false", "add", "-A" });
            try r.exec(io, &.{ "commit", "-q", "-m", "crlf" });
            if (case[1].len > 0) try r.writeFile(io, ".gitattributes", case[1]);
            try r.writeFile(io, "kept.txt", "one\r\ntwo\r\nthree\r\n");
            try r.dir.deleteFile(io, "touched.txt");
            try r.writeFile(io, "touched.txt", "same\r\n");
            try r.writeFile(io, "new.txt", "x\r\ny\r\n");
        }

        // Status first: a file rewritten with the same bytes is unmodified
        // only if it is not normalised against the index.
        var result = try ft.relicStatus(gpa, io, twin.ours.dir, .{});
        defer result.deinit();
        const porcelain = try twin.ours.run(io, &.{ "status", "--porcelain", "--untracked-files=no" });
        defer gpa.free(porcelain);
        const git_says_touched = std.mem.find(u8, porcelain, "touched.txt") != null;
        try expect.equal(git_says_touched, result.find("touched.txt") != null);

        try twin.theirs.exec(io, &.{ "add", "-A" });
        const ours_tree = try ft.relicAdd(gpa, io, twin.ours.dir, .{});
        if (!ours_tree.eql(try ft.treeOf(gpa, io, &twin.theirs))) {
            std.debug.print("core.autocrlf={s} attributes {s}: relic's tree is not git's\n", .{ case[0], case[1] });
            return error.TestUnexpectedResult;
        }
    }
}

test "the text rule counts the whole file, and a checkout leaves a file with a carriage return alone" {
    const gpa = testing.allocator;
    const io = testing.io;
    const past_window: [9000]u8 = @splat('a');
    const nul_late = "x\r\n" ++ past_window ++ "\x00\r\n";
    const cr_late = "x\r\n" ++ past_window ++ "q\rz\r\n";
    const files = [_][2][]const u8{
        .{ ".gitattributes", "* text=auto eol=crlf\n" },
        // Binary for a byte past the first 8000.
        .{ "zero.txt", nul_late },
        .{ "cr.txt", cr_late },
        // Text, the end-of-file mark not counted against it.
        .{ "eof.txt", "ab\r\n\x1a" },
        .{ "plain.txt", "one\r\ntwo\r\n" },
    };
    try expectSameAsGit(gpa, io, "false", &files);

    // Out of the repository: a blob with a CRLF and a bare LF is written
    // exactly as it is stored, and one with only bare LFs is converted.
    var twin = try ft.Twin.init(gpa, io, &.{}, &.{
        .{ "mixed.txt", "a\r\nb\n" },
        .{ "bare.txt", "a\nb\n" },
        .{ "eof.txt", "ab\n\x1a" },
    });
    defer twin.deinit();
    for ([_]*testgit.Repo{ &twin.ours, &twin.theirs }) |r| {
        try r.exec(io, &.{ "add", "-A" });
        try r.writeFile(io, ".gitattributes", "*.txt text=auto eol=crlf\n");
        try r.exec(io, &.{ "add", ".gitattributes" });
    }
    const tree = try ft.treeOf(gpa, io, &twin.ours);
    try ft.emptyWorktree(io, twin.theirs.dir);
    try twin.theirs.exec(io, &.{ "checkout", "--", "." });
    try ft.emptyWorktree(io, twin.ours.dir);
    _ = try ft.relicCheckout(gpa, io, twin.ours.dir, tree, .{});
    for ([_][]const u8{ "mixed.txt", "bare.txt", "eof.txt" }) |path| {
        try ft.expectSameFile(gpa, io, &twin.ours, &twin.theirs, path);
    }
}
