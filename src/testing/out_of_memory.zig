//! What reads an object, a ref or a file with each of its allocations
//! refused in turn, alone and with all that follow: it says that memory ran
//! out, or answers as it does with enough, and never that what it could not
//! read is not there.

const std = @import("std");
const expect = @import("shakedown").expect;
const Allocator = std.mem.Allocator;
const Io = std.Io;

const testgit = @import("git.zig");
const fs = @import("../fs/fs.zig");
const archive = @import("../archive/archive.zig");
const config = @import("../config/config.zig");
const describe = @import("../rev_walk/describe.zig");
const diff = @import("../diff/diff.zig");
const formatpatch = @import("../patch/format.zig");
const object = @import("../object/object.zig");
const safe = @import("../repo/safe.zig");
const submodule_diff = @import("../submodule/diff.zig");
const move_test = @import("../submodule/move_test.zig");
const Repository = @import("../repo/repo.zig").Repository;
const Oid = @import("../hash/hash.zig").Oid;

const gpa = std.testing.allocator;
const io = std.testing.io;
const who: object.Signature = .{ .name = "Fixture", .email = "fixture@example.com", .when_secs = testgit.fixture_date, .offset_minutes = 0 };

/// `asked.run` with one allocation more let through each time, until none is
/// refused. It says from where on they count, by `begin`.
fn refusedInTurn(asked: anytype) !void {
    // Where all that follow are refused too, the next one says what was
    // passed over at the first.
    for ([_]bool{ true, false }) |alone| {
        var at: usize = 0;
        while (true) : (at += 1) {
            errdefer std.debug.print("at allocation {d}, {s}\n", .{ at, if (alone) "alone" else "and all that follow" });
            var turn: Turn = .{ .failing = .init(gpa, .{}), .at = at, .alone = alone };
            asked.run(&turn) catch |err| {
                if (err != error.OutOfMemory) return err;
                try std.testing.expect(turn.failing.has_induced_failure);
                continue;
            };
            if (!turn.failing.has_induced_failure) break;
        }
        try std.testing.expect(at != 0);
    }
}

const Turn = struct {
    failing: std.testing.FailingAllocator,
    at: usize,
    alone: bool,

    fn allocator(t: *Turn) Allocator {
        return .{ .ptr = t, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    fn of(context: *anyopaque) *Turn {
        return @ptrCast(@alignCast(context));
    }

    fn alloc(context: *anyopaque, len: usize, alignment: std.mem.Alignment, from: usize) ?[*]u8 {
        const t = of(context);
        return t.failing.allocator().rawAlloc(len, alignment, from) orelse {
            if (t.alone) t.failing.fail_index = std.math.maxInt(usize);
            return null;
        };
    }

    fn resize(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, len: usize, from: usize) bool {
        return of(context).failing.allocator().rawResize(memory, alignment, len, from);
    }

    fn remap(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, len: usize, from: usize) ?[*]u8 {
        return of(context).failing.allocator().rawRemap(memory, alignment, len, from);
    }

    fn free(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, from: usize) void {
        of(context).failing.allocator().rawFree(memory, alignment, from);
    }

    fn begin(t: *Turn) void {
        t.failing.fail_index = t.failing.alloc_index + t.at;
    }
};

/// Two commits, the second named by the annotated tag `v1`.
fn tagged() !testgit.Repo {
    var git = try testgit.Repo.init(gpa, io, &.{});
    errdefer git.deinit();
    for ([_][]const u8{ "one", "two" }) |text| {
        try git.writeFile(io, "f", text);
        try git.exec(io, &.{ "add", "f" });
        try git.exec(io, &.{ "commit", "-q", "-m", text });
    }
    try git.exec(io, &.{ "tag", "-a", "-m", "first", "v1" });
    return git;
}

fn oidOf(git: *testgit.Repo, rev: []const u8) !Oid {
    const text = try git.line(io, &.{ "rev-parse", rev });
    defer gpa.free(text);
    return Oid.parse(.sha1, text);
}

test "a commit is named after an annotated tag, or memory ran out" {
    var git = try tagged();
    defer git.deinit();
    const Asked = struct {
        git: *testgit.Repo,

        fn run(asked: @This(), turn: *Turn) !void {
            var repo = try Repository.open(turn.allocator(), io, asked.git.dir, .{});
            defer repo.deinit(io);
            turn.begin();
            const name = try describe.describe(turn.allocator(), io, &repo, "HEAD", .{ .contains = true, .grants = .none });
            defer turn.allocator().free(name);
            try std.testing.expectEqualStrings("v1^0", name);
        }
    };
    try refusedInTurn(Asked{ .git = &git });
}

test "a tag's tree is archived, or memory ran out" {
    var git = try tagged();
    defer git.deinit();
    const Asked = struct {
        git: *testgit.Repo,
        tag: Oid,

        fn run(asked: @This(), turn: *Turn) !void {
            var repo = try Repository.open(turn.allocator(), io, asked.git.dir, .{});
            defer repo.deinit(io);
            var buf: [1024]u8 = undefined;
            var nowhere: Io.Writer.Discarding = .init(&buf);
            turn.begin();
            try archive.archive(turn.allocator(), io, &nowhere.writer, .{ .repo = &repo, .treeish = asked.tag }, .{ .grants = .none });
        }
    };
    // A header that is not one of the tag's own is kept in memory.
    const commit = try oidOf(&git, "HEAD");
    const text = try gpa.print("object {f}\ntype commit\ntag kept\ntagger A <a@b> 1700000000 +0000\nother header\n\nfirst\n", .{commit});
    defer gpa.free(text);
    const name = try git.runInput(io, &.{ "hash-object", "-t", "tag", "-w", "--literally", "--stdin" }, text);
    defer gpa.free(name);
    try refusedInTurn(Asked{ .git = &git, .tag = try Oid.parse(.sha1, std.mem.trimEnd(u8, name, "\n")) });
}

test "a submodule's log is written, or memory ran out" {
    var git = try move_test.fixture(true);
    defer git.deinit();
    var super = try Repository.open(gpa, io, git.dir, .{});
    defer super.deinit(io);
    var changes = try diff.tree(gpa, io, super.objectDatabase(), .{
        .old = try super.commitTree(io, try oidOf(&git, "one^{commit}")),
        .new = try super.commitTree(io, try oidOf(&git, "two^{commit}")),
    }, .{});
    defer changes.deinit();
    const Asked = struct {
        git: *testgit.Repo,
        changes: []const diff.Change,
        theirs: []const u8,

        fn run(asked: @This(), turn: *Turn) !void {
            var repo = try Repository.open(turn.allocator(), io, asked.git.dir, .{});
            defer repo.deinit(io);
            var writer = try submodule_diff.DiffWriter.init(turn.allocator(), &repo, null);
            var out: Io.Writer.Allocating = .init(gpa);
            defer out.deinit();
            turn.begin();
            try diff.unified(turn.allocator(), io, &out.writer, .{ .db = repo.objectDatabase(), .changes = asked.changes, .submodules = writer.writer() }, .{ .submodule = .log });
            try std.testing.expectEqualStrings(asked.theirs, out.written());
        }
    };
    const theirs = try git.run(io, &.{ "diff", "--submodule=log", "one", "two" });
    defer gpa.free(theirs);
    try refusedInTurn(Asked{ .git = &git, .changes = changes.items, .theirs = theirs });
}

test "a patch is signed from the file a setting names, or memory ran out" {
    var git = try tagged();
    defer git.deinit();
    try git.writeFile(io, "sig.txt", "from a file\n");
    const top = try git.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(top);
    // A path longer than what an arena has left over from smaller ones.
    const here: [200][2]u8 = @splat("/.".*);
    const path = try gpa.print("{s}{s}/sig.txt", .{ top, @as([]const u8, @ptrCast(&here)) });
    defer gpa.free(path);
    try git.setConfig(io, "format.signatureFile", path);
    const Asked = struct {
        git: *testgit.Repo,
        range: formatpatch.Range,

        fn run(asked: @This(), turn: *Turn) !void {
            var repo = try Repository.open(turn.allocator(), io, asked.git.dir, .{});
            defer repo.deinit(io);
            turn.begin();
            var series = try formatpatch.format(turn.allocator(), io, &repo, asked.range, .{ .who = who });
            defer series.deinit();
            try expect.equal(1, series.mails.len);
        }
    };
    try refusedInTurn(Asked{ .git = &git, .range = .{ .upstream = try oidOf(&git, "HEAD^"), .tip = try oidOf(&git, "HEAD") } });
}

test "a template's configuration is read, or memory ran out" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "config", .data = "[core]\n\trepositoryformatversion = 1\n[some]\n\tthing = other\n" });
    const Asked = struct {
        template: Io.Dir,

        fn run(asked: @This(), turn: *Turn) !void {
            turn.begin();
            try std.testing.expect(try Repository.templateUsable(turn.allocator(), io, asked.template));
        }
    };
    try refusedInTurn(Asked{ .template = tmp.dir });
}

test "a directory safe.directory names is safe, or memory ran out" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "there");
    const top = try fs.realPathAlloc(gpa, io, tmp.dir, ".");
    defer gpa.free(top);
    // One that is there, and one whose last component is not.
    for ([_][]const u8{ "there", "gone" }) |name| {
        const path = try gpa.print("{s}/{s}", .{ top, name });
        defer gpa.free(path);
        const text = try gpa.print("[safe]\n\tdirectory = {s}\n", .{path});
        defer gpa.free(text);
        var protected = try config.Config.parseText(gpa, text, .global);
        defer protected.deinit();
        const Asked = struct {
            protected: *const config.Config,
            path: []const u8,

            fn run(asked: @This(), turn: *Turn) !void {
                turn.begin();
                try std.testing.expect(try safe.directoryIsSafe(turn.allocator(), io, asked.protected, asked.path, null));
            }
        };
        try refusedInTurn(Asked{ .protected = &protected, .path = path });
    }
}
