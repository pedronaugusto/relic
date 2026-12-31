//! Histories made straight in the object database, by hand or at random, for
//! the tests that compare a walk through a file's past with git's.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const hash = @import("../hash/hash.zig");
const object = @import("../object/object.zig");
const repo_mod = @import("../repo/repo.zig");

const Oid = hash.Oid;

/// Few distinct lines, so that the diffs have choices to make.
pub const vocabulary = [_][]const u8{ "{", "}", "", "x = 1;", "y = 2;", "return x;", "// note", "if (x) {", "    call();" };

/// A history built straight into the object database: each commit's files
/// by path, its parents and its time.
pub const History = struct {
    gpa: Allocator,
    arena: std.heap.ArenaAllocator,
    repo: *repo_mod.Repository,
    io: Io,

    pub const Files = std.array_hash_map.String([]const u8);
    pub const State = struct { oid: Oid, files: Files };

    pub fn commit(h: *History, files: *const Files, parents: []const Oid, when: i64) !Oid {
        // `dir/name` one level down at most.
        var top: object.Tree.Builder = .init(h.gpa, .sha1);
        defer top.deinit();
        var sub: object.Tree.Builder = .init(h.gpa, .sha1);
        defer sub.deinit();
        for (files.keys(), files.values()) |path, bytes| {
            const blob = try h.repo.objectDatabase().write(h.io, .blob, bytes);
            if (std.mem.findScalar(u8, path, '/')) |slash| {
                try sub.add(.file, path[slash + 1 ..], blob);
            } else try top.add(.file, path, blob);
        }
        if (sub.count() != 0) {
            const bytes = try sub.build();
            defer h.gpa.free(bytes);
            try top.add(.tree, "dir", try h.repo.objectDatabase().write(h.io, .tree, bytes));
        }
        const tree_bytes = try top.build();
        defer h.gpa.free(tree_bytes);
        const tree = try h.repo.objectDatabase().write(h.io, .tree, tree_bytes);
        const who: object.Signature = .{ .name = "T", .email = "t@example.invalid", .when_secs = when, .offset_minutes = 0 };
        return h.repo.writeCommit(h.io, .{ .tree = tree, .parents = parents, .author = who, .committer = who, .message = "c\n" }, .{});
    }

    /// Fifteen commits of three files and more, the first made of nothing: lines
    /// that are often alike added, changed and removed, merges that mix both
    /// sides, renames, and dates out of order. The last is the tip.
    pub fn grow(h: *History, random: std.Random) ![]const State {
        const a = h.arena.allocator();
        var commits: std.ArrayList(State) = .empty;
        var files: Files = .empty;
        for ([_][]const u8{ "f0", "f1", "dir/f2" }) |path| {
            var lines: std.ArrayList([]const u8) = .empty;
            for (0..4 + random.uintLessThan(usize, 12)) |_| try lines.append(a, vocabulary[random.uintLessThan(usize, vocabulary.len)]);
            try files.put(a, path, try text(a, lines.items));
        }
        try commits.append(a, .{ .oid = try h.commit(&files, &.{}, 1_000_000), .files = files });

        for (0..14) |n| {
            const first = commits.items[commits.items.len - 1 - random.uintLessThan(usize, @min(3, commits.items.len))];
            var next = try first.files.clone(a);
            var parents: std.ArrayList(Oid) = .empty;
            try parents.append(a, first.oid);
            if (commits.items.len > 2 and random.uintLessThan(u8, 4) == 0) {
                // A merge: some of the other parent's lines come in.
                const second = commits.items[random.uintLessThan(usize, commits.items.len)];
                if (!second.oid.eql(first.oid)) {
                    try parents.append(a, second.oid);
                    for (next.keys(), next.values()) |path, *bytes| {
                        const theirs = second.files.get(path) orelse continue;
                        if (random.boolean()) bytes.* = theirs else {
                            const ours_lines = try splitText(a, bytes.*);
                            const their_lines = try splitText(a, theirs);
                            const cut = random.uintLessThan(usize, ours_lines.len + 1);
                            const from = random.uintLessThan(usize, their_lines.len + 1);
                            var mixed: std.ArrayList([]const u8) = .empty;
                            try mixed.appendSlice(a, ours_lines[0..cut]);
                            try mixed.appendSlice(a, their_lines[from..]);
                            bytes.* = try text(a, mixed.items);
                        }
                    }
                }
            }
            // Edits to a file or two.
            for (0..1 + random.uintLessThan(usize, 2)) |_| {
                const which = random.uintLessThan(usize, next.count());
                var lines: std.ArrayList([]const u8) = .empty;
                try lines.appendSlice(a, try splitText(a, next.values()[which]));
                for (0..1 + random.uintLessThan(usize, 3)) |_| {
                    const at = random.uintLessThan(usize, lines.items.len + 1);
                    switch (random.uintLessThan(u8, 3)) {
                        0 => try lines.insert(a, at, vocabulary[random.uintLessThan(usize, vocabulary.len)]),
                        1 => if (at < lines.items.len) {
                            _ = lines.orderedRemove(at);
                        },
                        else => if (at < lines.items.len) {
                            lines.items[at] = vocabulary[random.uintLessThan(usize, vocabulary.len)];
                        },
                    }
                }
                next.values()[which] = try text(a, lines.items);
            }
            // Now and then a file moves, under a name of its own.
            if (random.uintLessThan(u8, 5) == 0) {
                const which = random.uintLessThan(usize, next.count());
                const bytes = next.values()[which];
                next.orderedRemoveAt(which);
                const name = try a.print("{s}m{d}", .{ if (random.boolean()) "dir/" else "", n });
                try next.put(a, name, bytes);
            }
            // Committer dates out of order now and then, as clocks are.
            const when: i64 = 1_000_000 + @as(i64, @intCast(n)) * 100 - @as(i64, random.uintLessThan(u8, 3)) * 250;
            try commits.append(a, .{ .oid = try h.commit(&next, parents.items, when), .files = next });
        }
        return commits.items;
    }
};

pub fn text(a: Allocator, lines: []const []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (lines) |l| {
        try out.appendSlice(a, l);
        try out.append(a, '\n');
    }
    return out.items;
}

pub fn splitText(a: Allocator, bytes: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, bytes, '\n');
    while (it.next()) |line| try out.append(a, line);
    // The text ends in a newline, which leaves one empty piece after it.
    if (out.items.len != 0 and out.items[out.items.len - 1].len == 0) _ = out.pop();
    return out.items;
}
