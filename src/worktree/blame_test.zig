//! The working file blamed as `git blame <path>` blames it: as it stands,
//! read through the repository's rules, beside `HEAD` and what is merged.

const std = @import("std");
const expect = @import("shakedown").expect;
const Allocator = std.mem.Allocator;
const Io = std.Io;

const testgit = @import("../testing/git.zig");
const blame_lines = @import("../testing/blame_lines.zig");
const repo_mod = @import("../repo/repo.zig");
const blame = @import("blame.zig");

fn expectSameAsGit(gpa: Allocator, io: Io, git: *testgit.Repo, path: []const u8, options: blame.Options) !void {
    const porcelain = try git.run(io, &.{ "blame", "--root", "--line-porcelain", "--", path });
    defer gpa.free(porcelain);
    const wanted = try blame_lines.ofPorcelain(gpa, porcelain);
    defer gpa.free(wanted);
    var repo = try repo_mod.Repository.open(gpa, io, git.dir, .{});
    defer repo.deinit(io);
    var found = try blame.file(gpa, io, &repo, path, options);
    defer found.deinit();
    const got = try blame_lines.ofBlame(gpa, &found);
    defer gpa.free(got);
    try std.testing.expectEqualStrings(wanted, got);
}

/// How many of `path`'s lines no commit has.
fn uncommitted(gpa: Allocator, io: Io, git: *testgit.Repo, path: []const u8) !usize {
    var repo = try repo_mod.Repository.open(gpa, io, git.dir, .{});
    defer repo.deinit(io);
    var found = try blame.file(gpa, io, &repo, path, .{ .grants = .none });
    defer found.deinit();
    var count: usize = 0;
    for (found.hunks) |h| if (h.commit == null) {
        count += h.count;
    };
    return count;
}

test "a working file's lines are blamed as they are stored, whatever its line endings are on disk" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    try git.writeFile(io, ".gitattributes", "*.txt text eol=crlf\n");
    try git.writeFile(io, "a.txt", "one\r\ntwo\r\nthree\r\n");
    try git.exec(io, &.{ "add", "." });
    try git.exec(io, &.{ "commit", "-q", "-m", "first" });
    try git.writeFile(io, "a.txt", "one\r\nTWO\r\nthree\r\n");
    try git.exec(io, &.{ "commit", "-q", "-a", "-m", "second" });
    try expectSameAsGit(gpa, io, &git, "a.txt", .{ .grants = .none });
    try expect.equal(0, try uncommitted(gpa, io, &git, "a.txt"));
    try git.writeFile(io, "a.txt", "zero\r\none\r\nTWO\r\nthree\r\n");
    try expectSameAsGit(gpa, io, &git, "a.txt", .{ .grants = .none });
    try expect.equal(1, try uncommitted(gpa, io, &git, "a.txt"));
}

test "a file moved in the index and not committed is followed to its old path, and one git does not track is all new" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    try git.writeFile(io, "old", "one\ntwo\nthree\nfour\n");
    try git.writeFile(io, "other", "something\nelse\n");
    try git.exec(io, &.{ "add", "." });
    try git.exec(io, &.{ "commit", "-q", "-m", "first" });
    try git.exec(io, &.{ "mv", "old", "new" });
    try git.writeFile(io, "new", "one\ntwo\nthree\nfour\nfive\n");
    try expectSameAsGit(gpa, io, &git, "new", .{ .grants = .none });
    try expect.equal(1, try uncommitted(gpa, io, &git, "new"));
    try git.writeFile(io, "untracked", "one\ntwo\n");
    try expect.equal(2, try uncommitted(gpa, io, &git, "untracked"));
}

test "while a merge is in progress the lines it brought are the merged commit's" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    try git.writeFile(io, "f", "one\ntwo\nthree\nfour\nfive\nsix\nseven\n");
    try git.exec(io, &.{ "add", "." });
    try git.exec(io, &.{ "commit", "-q", "-m", "first" });
    try git.exec(io, &.{ "branch", "side" });
    try git.writeFile(io, "f", "ours\ntwo\nthree\nfour\nfive\nsix\nseven\n");
    try git.exec(io, &.{ "commit", "-q", "-a", "-m", "ours" });
    try git.exec(io, &.{ "checkout", "-q", "side" });
    try git.writeFile(io, "f", "one\ntwo\nthree\nfour\nfive\nsix\ntheirs\n");
    try git.exec(io, &.{ "commit", "-q", "-a", "-m", "theirs" });
    try git.exec(io, &.{ "checkout", "-q", "-" });
    try git.exec(io, &.{ "merge", "-q", "--no-commit", "side" });
    try expectSameAsGit(gpa, io, &git, "f", .{ .grants = .none });
    try expect.equal(0, try uncommitted(gpa, io, &git, "f"));
    // What settles the merge by hand is nobody's yet.
    try git.writeFile(io, "f", "ours\ntwo\nthree\nby hand\nfive\nsix\ntheirs\n");
    try expectSameAsGit(gpa, io, &git, "f", .{ .grants = .none });
    try expect.equal(1, try uncommitted(gpa, io, &git, "f"));
}

test "what cannot be blamed says why" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    try git.writeFile(io, "dir/f", "one\n");
    {
        var repo = try repo_mod.Repository.open(gpa, io, git.dir, .{});
        defer repo.deinit(io);
        try expect.failure(error.UnbornBranch, blame.file(gpa, io, &repo, "dir/f", .{ .grants = .none }));
    }
    try git.exec(io, &.{ "add", "." });
    try git.exec(io, &.{ "commit", "-q", "-m", "first" });
    try git.writeFile(io, ".git/MERGE_HEAD", "not a name\n");
    var repo = try repo_mod.Repository.open(gpa, io, git.dir, .{});
    defer repo.deinit(io);
    try expect.failure(error.MalformedRef, blame.file(gpa, io, &repo, "dir/f", .{ .grants = .none }));
    try expect.failure(error.PathNotFound, blame.file(gpa, io, &repo, "dir", .{ .grants = .none }));
    try expect.failure(error.PathNotFound, blame.file(gpa, io, &repo, "missing", .{ .grants = .none }));
    try expect.failure(error.UnsafePath, blame.file(gpa, io, &repo, "../f", .{ .grants = .none }));
}
