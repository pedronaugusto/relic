//! `describe`'s `dirty` and `broken` over a submodule, against `git describe`.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const testgit = @import("../testing/git.zig");
const expect = @import("../testing/expect.zig");
const describe = @import("describe.zig");
const submodule = @import("../submodule/submodule.zig");
const Repository = @import("../repo/repo.zig").Repository;

/// `super`, tagged `v1`, with `a` before the submodule `sub` and `z` after
/// it by name.
const Fixture = struct {
    library: testgit.Repo,
    super: testgit.Repo,

    fn init(gpa: Allocator, io: Io) !Fixture {
        var library = try testgit.Repo.init(gpa, io, &.{});
        errdefer library.deinit();
        try library.writeFile(io, "l.txt", "library\n");
        try library.exec(io, &.{ "add", "-A" });
        try library.exec(io, &.{ "commit", "-q", "-m", "library" });

        var super = try testgit.Repo.init(gpa, io, &.{});
        errdefer super.deinit();
        try super.writeFile(io, "a", "a\n");
        try super.writeFile(io, "z", "z\n");
        try super.exec(io, &.{ "add", "-A" });
        const url = try gpa.print("../{s}", .{&library.tmp.sub_path});
        defer gpa.free(url);
        try super.exec(io, &.{ "submodule", "add", "-q", url, "sub" });
        try super.exec(io, &.{ "commit", "-q", "-m", "super" });
        try super.exec(io, &.{ "tag", "-a", "-m", "one", "v1" });
        return .{ .library = library, .super = super };
    }

    fn deinit(f: *Fixture) void {
        f.super.deinit();
        f.library.deinit();
        f.* = undefined;
    }

    /// What git prints for `flag`, or `<failed>`.
    fn theirs(f: *Fixture, io: Io, flag: []const u8) ![]u8 {
        f.super.report_failures = false;
        defer f.super.report_failures = true;
        return f.super.line(io, &.{ "describe", flag }) catch |err| switch (err) {
            error.GitFailed => f.super.gpa.dupe(u8, "<failed>"),
            else => |e| e,
        };
    }
};

/// `HEAD` described under `options`, with the probe that answers as git.
fn probed(gpa: Allocator, io: Io, dir: Io.Dir, options: describe.Options) ![]u8 {
    var repo = try Repository.open(gpa, io, dir, .{ .discover = false });
    defer repo.deinit(io);
    var index = try repo.openIndex(io);
    defer index.deinit();
    var probe = try submodule.StatusProbe.init(gpa, io, &repo, &index, .{ .unset = .untracked, .unreadable = .refused, .programs = null });
    defer probe.deinit();
    var with = options;
    with.submodules = probe.probe();
    return describe.head(gpa, io, &repo, with);
}

/// `HEAD` described under `options`, with no probe.
fn plain(gpa: Allocator, io: Io, dir: Io.Dir, options: describe.Options) ![]u8 {
    var repo = try Repository.open(gpa, io, dir, .{ .discover = false });
    defer repo.deinit(io);
    return describe.head(gpa, io, &repo, options);
}

fn expectAgrees(gpa: Allocator, io: Io, f: *Fixture) !void {
    for ([_][]const u8{ "--dirty", "--broken" }, [_]describe.Options{ .{ .dirty = "-dirty", .filters = null, .programs = null }, .{ .broken = "-broken", .filters = null, .programs = null } }) |flag, options| {
        const expected = try f.theirs(io, flag);
        defer gpa.free(expected);
        const got = probed(gpa, io, f.super.dir, options) catch |err| switch (err) {
            error.SubmoduleUnreadable => try gpa.dupe(u8, "<failed>"),
            else => |e| return e,
        };
        defer gpa.free(got);
        try std.testing.expectEqualStrings(expected, got);
    }
}

test "describe --dirty and --broken look inside a submodule as git's do" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var f = try Fixture.init(gpa, io);
    defer f.deinit();
    try expectAgrees(gpa, io, &f);

    // Untracked files are nothing to `diff-index`, unless the submodule's
    // own setting says so; `diff.ignoreSubmodules` is not read.
    try f.super.writeFile(io, "sub/new", "new\n");
    try expectAgrees(gpa, io, &f);
    try f.super.writeFile(io, "sub/l.txt", "changed\n");
    const modified = try probed(gpa, io, f.super.dir, .{ .dirty = "-dirty", .filters = null, .programs = null });
    defer gpa.free(modified);
    try std.testing.expectEqualStrings("v1-dirty", modified);
    try expectAgrees(gpa, io, &f);
    try f.super.setConfig(io, "diff.ignoreSubmodules", "all");
    try expectAgrees(gpa, io, &f);
    for ([_][]const u8{ "all", "dirty", "untracked", "none" }) |ignore| {
        try f.super.setConfig(io, "submodule.sub.ignore", ignore);
        try expectAgrees(gpa, io, &f);
    }
    try f.super.writeFile(io, "sub/l.txt", "library\n");
    try expectAgrees(gpa, io, &f);
}

test "describe --broken marks a submodule whose .git names no repository, and --dirty fails, unless a path before it differs" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var f = try Fixture.init(gpa, io);
    defer f.deinit();
    for ([_][]const u8{ "gitdir: ../nowhere\n", "junk\n", "" }) |text| {
        // git for Windows hides the `.git` it makes, and Windows writes over
        // no hidden file.
        try f.super.dir.deleteFile(io, "sub/.git");
        try f.super.writeFile(io, "sub/.git", text);
        try expectAgrees(gpa, io, &f);
        const broken = try plain(gpa, io, f.super.dir, .{ .broken = "-broken", .filters = null, .programs = null });
        defer gpa.free(broken);
        try std.testing.expectEqualStrings("v1-broken", broken);
        try expect.failure(error.SubmoduleUnreadable, plain(gpa, io, f.super.dir, .{ .dirty = "-dirty", .filters = null, .programs = null }));
    }
    for ([_][]const u8{ "all", "dirty" }) |ignore| {
        try f.super.setConfig(io, "submodule.sub.ignore", ignore);
        try expectAgrees(gpa, io, &f);
    }
    try f.super.setConfig(io, "submodule.sub.ignore", "untracked");
    try f.super.writeFile(io, "z", "changed\n");
    try expectAgrees(gpa, io, &f);
    try f.super.writeFile(io, "a", "changed\n");
    try expectAgrees(gpa, io, &f);
    const dirty = try plain(gpa, io, f.super.dir, .{ .broken = "-broken", .filters = null, .programs = null });
    defer gpa.free(dirty);
    try std.testing.expectEqualStrings("v1-dirty", dirty);
}
