//! `odb.tree_editor` against `git fast-import`, which changes a commit's
//! tree by paths as this does: the same steps to both, and the same tree.

const std = @import("std");
const expect = @import("shakedown").expect;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const testing = std.testing;

const testgit = @import("git.zig");
const hash = @import("../hash/hash.zig");
const object = @import("../object/object.zig");
const tree_editor = @import("../odb/tree_editor.zig");
const safe_path = @import("../names.zig").path;
const Repository = @import("../repo/repo.zig").Repository;

const Oid = hash.Oid;
const Editor = tree_editor.Editor;

const Step = union(enum) {
    put: struct { []const u8, object.Mode },
    remove: []const u8,
};

/// What `git fast-import` makes of `steps`, over `base` where there is one.
fn theirs(gpa: Allocator, io: Io, git: *testgit.Repo, base: ?[]const u8, blob: Oid, steps: []const Step) !Oid {
    var stream: std.ArrayList(u8) = .empty;
    defer stream.deinit(gpa);
    try stream.appendSlice(gpa, "reset refs/heads/edited\ncommit refs/heads/edited\ncommitter C <c@example.com> 1700000000 +0000\ndata 0\n");
    if (base) |tree| try stream.print(gpa, "M 040000 {s} \n", .{tree});
    for (steps) |step| switch (step) {
        .put => |put| try stream.print(gpa, "M {o:0>6} {f} {s}\n", .{ put[1].raw(), blob, put[0] }),
        .remove => |path| try stream.print(gpa, "D {s}\n", .{path}),
    };
    try stream.appendSlice(gpa, "\n");
    gpa.free(try git.runInput(io, &.{ "fast-import", "--quiet", "--force" }, stream.items));
    const text = try git.line(io, &.{ "rev-parse", "edited^{tree}" });
    defer gpa.free(text);
    return Oid.parse(blob.kind, text);
}

fn take(editor: *Editor, io: Io, blob: Oid, step: Step) !void {
    switch (step) {
        .put => |put| try editor.put(io, put[0], .{ .mode = put[1], .oid = blob }),
        .remove => |path| try editor.remove(io, path),
    }
}

const Fixture = struct {
    git: testgit.Repo,
    repo: Repository,
    blob: Oid,
    /// A tree with files beside directories whose names sort around them.
    base: []u8,

    fn init(f: *Fixture, gpa: Allocator, io: Io, args: []const []const u8) !void {
        f.git = try testgit.Repo.init(gpa, io, args);
        errdefer f.git.deinit();
        for ([_][]const u8{ "a", "a.txt", "a-b/c", "d/e/f/g", "d/e/h", "d/i", "z" }) |path| try f.git.writeFile(io, path, path);
        try f.git.exec(io, &.{ "add", "." });
        f.base = try f.git.line(io, &.{"write-tree"});
        errdefer gpa.free(f.base);
        f.repo = try Repository.open(gpa, io, f.git.dir, .{});
        errdefer f.repo.deinit(io);
        f.blob = try f.repo.objectDatabase().write(io, .blob, "new\n");
    }

    fn deinit(f: *Fixture, gpa: Allocator, io: Io) void {
        f.repo.deinit(io);
        gpa.free(f.base);
        f.git.deinit();
    }
};

test "a tree changed by paths is the one git fast-import makes of the same steps" {
    const gpa = testing.allocator;
    const io = testing.io;
    const cases = [_][]const Step{
        &.{},
        &.{.{ .put = .{ "d/e/f/new", .file } }},
        &.{.{ .put = .{ "n/o/p", .exec } }},
        &.{ .{ .put = .{ "a.b", .file } }, .{ .put = .{ "a/b", .symlink } } },
        // A directory in a file's place, and a file in a directory's.
        &.{.{ .put = .{ "z/y/x", .file } }},
        &.{.{ .put = .{ "d", .file } }},
        &.{ .{ .put = .{ "d", .file } }, .{ .put = .{ "d/e/h", .file } } },
        // A directory goes with its last file, and those above it too.
        &.{.{ .remove = "d/e/f/g" }},
        &.{ .{ .remove = "d/e/f/g" }, .{ .remove = "d/e/h" }, .{ .remove = "d/i" } },
        &.{ .{ .remove = "d/e" }, .{ .put = .{ "d/e/h", .exec } } },
        &.{ .{ .remove = "nothing" }, .{ .remove = "a/b" }, .{ .remove = "d/x/y" } },
        &.{ .{ .remove = "a" }, .{ .remove = "a.txt" }, .{ .remove = "a-b" }, .{ .remove = "d" }, .{ .remove = "z" } },
        &.{ .{ .put = .{ "q/r", .file } }, .{ .remove = "q/r" } },
    };
    for ([_][]const []const u8{ &.{}, &.{"--object-format=sha256"} }) |args| {
        var f: Fixture = undefined;
        try f.init(gpa, io, args);
        defer f.deinit(gpa, io);
        const db = f.repo.objectDatabase();
        for ([_]?[]const u8{ f.base, null }) |base| for (cases, 0..) |steps, i| {
            errdefer std.debug.print("case {d}, base {?s}\n", .{ i, base });
            const want = try theirs(gpa, io, &f.git, base, f.blob, steps);
            const from: ?Oid = if (base) |text| try Oid.parse(f.blob.kind, text) else null;
            var whole: Editor = .init(gpa, db, from, .{});
            defer whole.deinit();
            for (steps) |step| try take(&whole, io, f.blob, step);
            try testing.expectEqual(want, try whole.write(io));
            // Again with nothing changed, and written after each step.
            try testing.expectEqual(want, try whole.write(io));
            var stepped: Editor = .init(gpa, db, from, .{});
            defer stepped.deinit();
            for (steps) |step| {
                try take(&stepped, io, f.blob, step);
                _ = try stepped.write(io);
            }
            try testing.expectEqual(want, try stepped.write(io));
        };
    }
}

test "an entry no path named keeps the mode as the tree spells it, as in git fast-import" {
    const gpa = testing.allocator;
    const io = testing.io;
    var f: Fixture = undefined;
    try f.init(gpa, io, &.{});
    defer f.deinit(gpa, io);
    const db = f.repo.objectDatabase();
    // `100664`, as git once wrote it, and a directory with a leading zero.
    var old: std.ArrayList(u8) = .empty;
    defer old.deinit(gpa);
    try old.print(gpa, "100664 a\x00{s}", .{f.blob.raw()});
    const below = try db.write(io, .tree, old.items);
    try old.print(gpa, "040000 d\x00{s}", .{below.raw()});
    const base = try db.write(io, .tree, old.items);
    var hex: [@import("../hash/hash.zig").max_hex_len]u8 = undefined;
    for ([_][]const Step{ &.{.{ .put = .{ "b", .file } }}, &.{.{ .put = .{ "d/b", .file } }}, &.{ .{ .put = .{ "b", .file } }, .{ .put = .{ "a", .file } } } }) |steps| {
        const want = try theirs(gpa, io, &f.git, base.hex(&hex), f.blob, steps);
        var editor: Editor = .init(gpa, db, base, .{});
        defer editor.deinit();
        for (steps) |step| try take(&editor, io, f.blob, step);
        try testing.expectEqual(want, try editor.write(io));
    }
}

test "random steps to a tree end where git fast-import ends" {
    const gpa = testing.allocator;
    const io = testing.io;
    var f: Fixture = undefined;
    try f.init(gpa, io, &.{});
    defer f.deinit(gpa, io);
    var prng: std.Random.DefaultPrng = .init(0x7eed);
    const random = prng.random();
    const paths = [_][]const u8{ "a", "a/b", "a/b/c", "a-b", "a-b/c", "a.txt", "d", "d/e", "d/e/f", "d/e/f/g", "d/e/h/i", "z", "z/a" };
    for (0..testgit.corpusCases(40)) |_| {
        var steps: std.ArrayList(Step) = .empty;
        defer steps.deinit(gpa);
        for (0..random.intRangeAtMost(usize, 1, 12)) |_| {
            const path = paths[random.uintLessThan(usize, paths.len)];
            try steps.append(gpa, if (random.boolean()) .{ .remove = path } else .{ .put = .{ path, if (random.boolean()) .file else .exec } });
        }
        errdefer std.debug.print("steps {any}\n", .{steps.items});
        var editor: Editor = .init(gpa, f.repo.objectDatabase(), try Oid.parse(.sha1, f.base), .{});
        defer editor.deinit();
        for (steps.items) |step| {
            try take(&editor, io, f.blob, step);
            if (random.uintLessThan(u8, 4) == 0) _ = try editor.write(io);
        }
        try testing.expectEqual(try theirs(gpa, io, &f.git, f.base, f.blob, steps.items), try editor.write(io));
    }
}

test "a whole tree is put at a path, and what is no path or no tree is refused with nothing changed" {
    const gpa = testing.allocator;
    const io = testing.io;
    var f: Fixture = undefined;
    try f.init(gpa, io, &.{});
    defer f.deinit(gpa, io);
    const db = f.repo.objectDatabase();
    const base = try Oid.parse(.sha1, f.base);
    var refusal: safe_path.Refusal = undefined;
    var editor: Editor = .init(gpa, db, base, .{ .refusal = &refusal });
    defer editor.deinit();
    for ([_][]const u8{ "", "/a", "a//b", "a/", "../x", "d/./x", "d/.git/config", "d/.GIT", "git~1/x" }) |path| {
        errdefer std.debug.print("{s}\n", .{path});
        try expect.failure(error.UnsafePath, editor.put(io, path, .{ .mode = .file, .oid = f.blob }));
        try expect.failure(error.UnsafePath, editor.remove(io, path));
    }
    try expect.failure(error.UnsafePath, editor.put(io, "d/.gitmodules", .{ .mode = .symlink, .oid = f.blob }));
    try expect.equal(.symlinked_gitmodules, refusal.reason);
    try expect.failure(error.ObjectFormatMismatch, editor.put(io, "x", .{ .mode = .file, .oid = Oid.zero(.sha256) }));
    try testing.expectEqual(base, try editor.write(io));

    const e = (try db.treeEntry(io, base, "d/e")).?;
    try editor.put(io, "copied/here", e);
    const with = try editor.write(io);
    try testing.expectEqual(e, (try db.treeEntry(io, with, "copied/here")).?);
    // The tree put is one like another: a path goes through it.
    try editor.remove(io, "copied/here/f");
    try editor.remove(io, "copied/here/h");
    try testing.expectEqual(base, try editor.write(io));
    try editor.put(io, "d", .{ .mode = .tree, .oid = hash.Kind.sha1.emptyTree() });
    try testing.expectEqual(null, try db.treeEntry(io, try editor.write(io), "d"));

    var no_tree: Editor = .init(gpa, db, f.blob, .{});
    defer no_tree.deinit();
    try expect.failure(error.NotATree, no_tree.remove(io, "a"));
}

test "a tree changed with no memory at any moment is left whole, and goes on when there is some" {
    const gpa = testing.allocator;
    const io = testing.io;
    var f: Fixture = undefined;
    try f.init(gpa, io, &.{});
    defer f.deinit(gpa, io);
    const steps = [_]Step{ .{ .put = .{ "d/e/new/er", .file } }, .{ .put = .{ "z/y/x", .file } }, .{ .remove = "d/e/f/g" }, .{ .put = .{ "a", .exec } } };
    const want = try theirs(gpa, io, &f.git, f.base, f.blob, &steps);
    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        var failing: std.testing.FailingAllocator = .init(gpa, .{ .fail_index = fail_index });
        var editor: Editor = .init(failing.allocator(), f.repo.objectDatabase(), try Oid.parse(.sha1, f.base), .{});
        defer editor.deinit();
        for (steps) |step| take(&editor, io, f.blob, step) catch |err| {
            try expect.equal(error.OutOfMemory, err);
            failing.fail_index = std.math.maxInt(usize);
            try take(&editor, io, f.blob, step);
        };
        const got = editor.write(io) catch |err| again: {
            try expect.equal(error.OutOfMemory, err);
            failing.fail_index = std.math.maxInt(usize);
            break :again try editor.write(io);
        };
        try testing.expectEqual(want, got);
        if (!failing.has_induced_failure) break;
    }
}
