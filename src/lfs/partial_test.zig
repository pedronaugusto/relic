//! A file LFS keeps, staged by `worktree.partial`: its content goes into the
//! store with the pointer to it, or neither does.

const std = @import("std");
const expect = @import("shakedown").expect;
const testing = std.testing;
const core = @import("relic_core");
const partial = core.worktree.partial;
const filter_mod = @import("filter.zig");
const lfs = @import("lfs.zig");
const testgit = @import("../testing/git.zig");

test "a file LFS keeps is staged with its content, and only while it is what was read" {
    const gpa = testing.allocator;
    const io = testing.io;
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    try git.setConfig(io, "filter.lfs.clean", "git-lfs clean -- %f");
    try git.setConfig(io, "filter.lfs.smudge", "git-lfs smudge -- %f");
    try git.setConfig(io, "filter.lfs.required", "true");
    try git.writeFile(io, ".gitattributes", "*.bin filter=lfs\n");
    try git.writeFile(io, "large.bin", "the LFS content\n");
    var repo = try core.repo.Repository.open(gpa, io, git.dir, .{});
    defer repo.deinit(io);
    var drivers = try filter_mod.load(gpa, io, &repo, .{});
    defer drivers.deinit(io);
    const grants: core.repo.Grants = .{ .programs = null, .hooks = null, .filters = .{ .drivers = &drivers } };
    const store: lfs.Store = .{ .base = .of(git.dir), .root = ".git/lfs" };

    var p = try partial.read(gpa, io, &repo, .{ .path = "large.bin", .which = .unstaged }, .{ .grants = grants });
    defer p.deinit();
    const pointer = lfs.Pointer.recognize(p.diff.new) orelse return error.TestUnexpectedResult;
    // Looking at it stores nothing.
    try testing.expect(!try store.contains(io, &pointer));

    try git.writeFile(io, "large.bin", "other content\n");
    try expect.failure(error.Changed, partial.stage(&p, io, &repo, .whole, .{ .grants = grants }));
    try git.writeFile(io, "large.bin", "the LFS content\n");
    try partial.stage(&p, io, &repo, .whole, .{ .grants = grants });
    try testing.expect(try store.contains(io, &pointer));
    const staged = try git.run(io, &.{ "cat-file", "blob", ":large.bin" });
    defer gpa.free(staged);
    try testing.expectEqualStrings(p.diff.new, staged);
}

test "a pointer is taken whole, and discarded whole its content comes back" {
    const gpa = testing.allocator;
    const io = testing.io;
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    try git.setConfig(io, "filter.lfs.clean", "git-lfs clean -- %f");
    try git.setConfig(io, "filter.lfs.smudge", "git-lfs smudge -- %f");
    try git.setConfig(io, "filter.lfs.required", "true");
    try git.writeFile(io, ".gitattributes", "*.bin filter=lfs diff=lfs merge=lfs -text\n");
    try git.writeFile(io, "a.bin", "the first content\n");
    var repo = try core.repo.Repository.open(gpa, io, git.dir, .{});
    defer repo.deinit(io);
    var drivers = try filter_mod.load(gpa, io, &repo, .{});
    defer drivers.deinit(io);
    const grants: core.repo.Grants = .{ .programs = null, .hooks = null, .filters = .{ .drivers = &drivers } };
    {
        var p = try partial.read(gpa, io, &repo, .{ .path = "a.bin", .which = .unstaged }, .{ .grants = grants });
        defer p.deinit();
        try testing.expect(!p.isByLines());
        try partial.stage(&p, io, &repo, .whole, .{ .grants = grants });
    }
    try git.writeFile(io, "a.bin", "edited, and longer than it was\n");
    var p = try partial.read(gpa, io, &repo, .{ .path = "a.bin", .which = .unstaged }, .{ .grants = grants });
    defer p.deinit();
    try testing.expect(!p.isByLines());
    var size: core.diff.hunks.Chosen = try .none(gpa, p.diff.lines);
    defer size.deinit(gpa);
    size.addLines(@intCast(p.diff.lines.len - 1), 1);
    const some: partial.Choice = .{ .part = .{ .lines = &size } };
    try expect.failure(error.NotByLines, partial.stage(&p, io, &repo, some, .{ .grants = grants }));
    try expect.failure(error.NotByLines, partial.discard(&p, io, &repo, some, .{ .grants = grants }));
    const kept = try git.readFile(io, "a.bin");
    defer gpa.free(kept);
    try testing.expectEqualStrings("edited, and longer than it was\n", kept);
    try partial.discard(&p, io, &repo, .whole, .{ .grants = grants });
    const back = try git.readFile(io, "a.bin");
    defer gpa.free(back);
    try testing.expectEqualStrings("the first content\n", back);

    // Against `HEAD`, where no filter is asked, it is one by its text.
    var staged = try partial.read(gpa, io, &repo, .{ .path = "a.bin", .which = .staged }, .{ .grants = .none });
    defer staged.deinit();
    try testing.expect(!staged.isByLines());
}

test "a file LFS kept when it was read is not staged once its attributes are gone" {
    const gpa = testing.allocator;
    const io = testing.io;
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    try git.setConfig(io, "filter.lfs.clean", "git-lfs clean -- %f");
    try git.setConfig(io, "filter.lfs.smudge", "git-lfs smudge -- %f");
    try git.setConfig(io, "core.bigFileThreshold", "16");
    try git.writeFile(io, ".gitattributes", "*.bin filter=lfs -text\n");
    try git.writeFile(io, "a.bin", "more than sixteen bytes of content\n");
    var repo = try core.repo.Repository.open(gpa, io, git.dir, .{});
    defer repo.deinit(io);
    var drivers = try filter_mod.load(gpa, io, &repo, .{});
    defer drivers.deinit(io);
    const grants: core.repo.Grants = .{ .programs = null, .hooks = null, .filters = .{ .drivers = &drivers } };
    var p = try partial.read(gpa, io, &repo, .{ .path = "a.bin", .which = .unstaged }, .{ .grants = grants });
    defer p.deinit();
    try git.writeFile(io, ".gitattributes", "*.bin -text\n");
    try expect.failure(error.Changed, partial.stage(&p, io, &repo, .whole, .{ .grants = grants }));
}
