//! Blame against the real git: the same histories in, every line given to
//! the same commit, at the same line of the same path there, as
//! `git blame --line-porcelain` says.

const std = @import("std");
const expect = @import("shakedown").expect;
const Io = std.Io;
const Allocator = std.mem.Allocator;
const shakedown = @import("shakedown");

const testgit = @import("../testing/git.zig");
const hash = @import("../hash/hash.zig");
const object = @import("../object/object.zig");
const repo_mod = @import("../repo/repo.zig");
const blame = @import("blame.zig");
const textconv = @import("textconv.zig");
const driver = @import("driver.zig");
const attributes = @import("../patterns.zig").attributes;
const suite = @import("../testing/helpers.zig");
const like_ends = @import("../testing/like_ends.zig");
const blame_lines = @import("../testing/blame_lines.zig");

const Oid = hash.Oid;

/// Compare relic's blame of `path` at `commit` with git's, line by line.
fn expectSameAsGit(gpa: Allocator, io: Io, git: *testgit.Repo, repo: *repo_mod.Repository, commit: Oid, path: []const u8, options: blame.Options) !void {
    return expectSame(gpa, io, git, repo, .{ .commit = commit, .path = path }, options);
}

/// The same, of a buffer too, which git reads from a file.
fn expectSame(gpa: Allocator, io: Io, git: *testgit.Repo, repo: *repo_mod.Repository, inputs: blame.Inputs, options: blame.Options) !void {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var args: std.ArrayList([]const u8) = .empty;
    try args.appendSlice(arena, blame_lines.marked);
    try args.appendSlice(arena, &.{ "blame", "--root", "--line-porcelain" });
    try appendHow(arena, &args, options);
    for (options.ignore) |oid| try args.appendSlice(arena, &.{ "--ignore-rev", try hexOf(arena, oid) });
    for (options.lines) |range| {
        const spec = if (range.last) |last| try arena.print("{d},{d}", .{ range.first, last }) else try arena.print("{d}", .{range.first});
        try args.appendSlice(arena, &.{ "-L", spec });
    }
    if (inputs.buffer) |buffer| {
        try git.writeFile(io, "unsaved", buffer.bytes);
        try args.appendSlice(arena, &.{ "--contents", "unsaved" });
        var heads: std.ArrayList(u8) = .empty;
        for (buffer.merging) |oid| try heads.print(arena, "{s}\n", .{try hexOf(arena, oid)});
        if (heads.items.len != 0) try git.writeFile(io, ".git/MERGE_HEAD", heads.items);
    }
    try args.append(arena, try hexOf(arena, inputs.commit));
    for (options.oldest) |oid| try args.append(arena, try arena.print("^{s}", .{try hexOf(arena, oid)}));
    try args.appendSlice(arena, &.{ "--", inputs.path });
    const porcelain = try git.run(io, args.items);
    defer gpa.free(porcelain);
    // The next blame may have none.
    if (inputs.buffer) |buffer| if (buffer.merging.len != 0) try git.dir.deleteFile(io, ".git/MERGE_HEAD");

    var got = try blame.file(gpa, io, repo.objectDatabase(), inputs, options);
    defer got.deinit();
    std.testing.expectEqualStrings(try blame_lines.ofPorcelain(arena, porcelain), try blame_lines.ofBlame(arena, &got)) catch |err| {
        std.debug.print("git", .{});
        for (args.items) |arg| std.debug.print(" {s}", .{arg});
        std.debug.print("\n", .{});
        return err;
    };
}

/// The options a blame and a reverse one both take.
fn appendHow(arena: Allocator, args: *std.ArrayList([]const u8), options: blame.Options) !void {
    if (!options.follow_renames) try args.append(arena, "--no-follow");
    if (options.ignore_all_whitespace) try args.append(arena, "-w");
    if (options.first_parent) try args.append(arena, "--first-parent");
    if (options.moves) |moves| try args.append(arena, try arena.print("-M{d}", .{moves.letters}));
    if (options.copies) |copies| {
        const times: usize = switch (copies.from) {
            .changed => 0,
            .any_at_creation => 1,
            .any => 2,
        };
        for (0..times) |_| try args.append(arena, "-C");
        try args.append(arena, try arena.print("-C{d}", .{copies.letters}));
    }
}

/// A reverse blame and git's, which marks the first commit's lines with a
/// boundary where relic does not. Where one refuses the other does too.
fn expectSameReverse(gpa: Allocator, io: Io, git: *testgit.Repo, repo: *repo_mod.Repository, inputs: blame.ReverseInputs, options: blame.Options) !void {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var args: std.ArrayList([]const u8) = .empty;
    try args.appendSlice(arena, blame_lines.marked);
    try args.appendSlice(arena, &.{ "blame", "--root", "--line-porcelain" });
    try appendHow(arena, &args, options);
    try args.appendSlice(arena, &.{ "--reverse", try arena.print("{s}..{s}", .{ try hexOf(arena, inputs.commit), try hexOf(arena, inputs.until) }), "--", inputs.path });
    errdefer {
        std.debug.print("git", .{});
        for (args.items) |arg| std.debug.print(" {s}", .{arg});
        std.debug.print("\n", .{});
    }
    var got = blame.reverse(gpa, io, repo.objectDatabase(), inputs, options) catch |err| {
        if (err != error.NotOnFirstParentChain) return err;
        return expect.failure(error.GitFailed, git.run(io, args.items));
    };
    defer got.deinit();
    const porcelain = try git.run(io, args.items);
    defer gpa.free(porcelain);
    const wanted = try std.mem.replaceOwned(u8, arena, try blame_lines.ofPorcelain(arena, porcelain), " boundary\n", "\n");
    try std.testing.expectEqualStrings(wanted, try blame_lines.ofBlame(arena, &got));
}

fn hexOf(arena: Allocator, oid: Oid) ![]const u8 {
    var hex: [hash.max_hex_len]u8 = undefined;
    return arena.dupe(u8, oid.hex(&hex));
}

/// A history built straight into the object database: each commit's files
/// by path, its parents and its time.
const History = struct {
    gpa: Allocator,
    arena: std.heap.ArenaAllocator,
    repo: *repo_mod.Repository,
    io: Io,

    const Files = std.array_hash_map.String([]const u8);

    fn commit(h: *History, files: *const Files, parents: []const Oid, when: i64) !Oid {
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
};

fn text(a: Allocator, lines: []const []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (lines) |l| {
        try out.appendSlice(a, l);
        try out.append(a, '\n');
    }
    return out.items;
}

test "blame gives each line the commit git gives it, across edits, a rename and a merge" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    var repo = try repo_mod.Repository.open(gpa, io, git.dir, .{});
    defer repo.deinit(io);
    var h: History = .{ .gpa = gpa, .arena = .init(gpa), .repo = &repo, .io = io };
    defer h.arena.deinit();
    const a = h.arena.allocator();

    var files: History.Files = .empty;
    try files.put(a, "a.txt", try text(a, &.{ "one", "two", "three", "four", "five", "six" }));
    try files.put(a, "other", try text(a, &.{ "unrelated", "lines" }));
    const root = try h.commit(&files, &.{}, 1000);

    try files.put(a, "a.txt", try text(a, &.{ "one", "TWO", "three", "four", "five", "six", "seven" }));
    const edit = try h.commit(&files, &.{root}, 2000);

    // Renamed, with a line changed on the way.
    _ = files.orderedRemove("a.txt");
    try files.put(a, "dir/b.txt", try text(a, &.{ "zero", "one", "TWO", "three", "four", "five", "six", "seven" }));
    const moved = try h.commit(&files, &.{edit}, 3000);

    // A side branch from the edit that changes the end, merged back.
    var side_files: History.Files = .empty;
    try side_files.put(a, "a.txt", try text(a, &.{ "one", "TWO", "three", "four", "FIVE", "six", "seven" }));
    try side_files.put(a, "other", try text(a, &.{ "unrelated", "lines" }));
    const side = try h.commit(&side_files, &.{edit}, 2500);
    try files.put(a, "dir/b.txt", try text(a, &.{ "zero", "one", "TWO", "three", "four", "FIVE", "six", "seven", "eight" }));
    const merged = try h.commit(&files, &.{ moved, side }, 4000);

    try expectSameAsGit(gpa, io, &git, &repo, merged, "dir/b.txt", .{});
    try expectSameAsGit(gpa, io, &git, &repo, merged, "dir/b.txt", .{ .follow_renames = false });
    try expectSameAsGit(gpa, io, &git, &repo, merged, "other", .{});
    try expectSameAsGit(gpa, io, &git, &repo, edit, "a.txt", .{});
    try expect.failure(error.PathNotFound, blame.file(gpa, io, repo.objectDatabase(), .{ .commit = merged, .path = "a.txt" }, .{}));
}

test "blame of random histories with merges, renames and repeated lines agrees with git" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    var repo = try repo_mod.Repository.open(gpa, io, git.dir, .{});
    defer repo.deinit(io);
    var h: History = .{ .gpa = gpa, .arena = .init(gpa), .repo = &repo, .io = io };
    defer h.arena.deinit();
    const a = h.arena.allocator();

    // git takes every file of a parent for gone where the index is empty.
    var index = try repo.openIndex(io);
    defer index.deinit();

    // Few distinct lines, so that the diffs have choices to make.
    const vocabulary = [_][]const u8{ "{", "}", "", "x = 1;", "y = 2;", "return x;", "// note", "if (x) {", "    call();" };
    var prng: std.Random.DefaultPrng = .init(0xb1a3e);
    const random = prng.random();

    const State = struct { oid: Oid, files: History.Files };
    for (0..testgit.corpusCases(12)) |round| {
        var commits: std.ArrayList(State) = .empty;
        var files: History.Files = .empty;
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

        // The tip, and one commit along the way.
        const tip = commits.items[commits.items.len - 1];
        const middle = commits.items[commits.items.len / 2 + random.uintLessThan(usize, commits.items.len / 2)];
        for ([_]State{ tip, middle }) |at| {
            for (at.files.keys()) |path| {
                expectSameAsGit(gpa, io, &git, &repo, at.oid, path, .{}) catch |err| {
                    std.debug.print("round {d}\n", .{round});
                    return err;
                };
            }
        }
        // The tip's files in part, along first parents, and no further back
        // than some commits, alone and together.
        for (tip.files.keys(), tip.files.values()) |path, bytes| {
            const line_count: u32 = @intCast(std.mem.count(u8, bytes, "\n"));
            var ranges: [3]blame.LineRange = undefined;
            for (&ranges) |*range| {
                const first = 1 + random.uintLessThan(u32, @max(line_count, 1));
                range.* = .{ .first = first, .last = if (random.uintLessThan(u8, 4) == 0) null else first + random.uintLessThan(u32, 4) };
            }
            const lines: []const blame.LineRange = if (line_count == 0) &.{} else ranges[0 .. 1 + random.uintLessThan(usize, 3)];
            var oldest: [2]Oid = undefined;
            for (&oldest) |*oid| oid.* = commits.items[random.uintLessThan(usize, commits.items.len - 1)].oid;
            const until = oldest[0 .. 1 + random.uintLessThan(usize, 2)];
            // An editor's text over the tip, a merge under way now and then.
            var edited: std.ArrayList([]const u8) = .empty;
            try edited.appendSlice(a, try splitText(a, bytes));
            for (0..3) |_| {
                const at = random.uintLessThan(usize, edited.items.len + 1);
                if (at < edited.items.len and random.boolean()) {
                    _ = edited.orderedRemove(at);
                } else try edited.insert(a, at, vocabulary[random.uintLessThan(usize, vocabulary.len)]);
            }
            const merging: []const Oid = if (random.boolean()) &.{} else &.{middle.oid};
            const buffer: blame.Buffer = .{ .bytes = try text(a, edited.items), .merging = merging, .index = &index };
            for ([_]struct { blame.Inputs, blame.Options }{
                .{ .{ .commit = tip.oid, .path = path }, .{ .lines = lines } },
                .{ .{ .commit = tip.oid, .path = path }, .{ .first_parent = true } },
                .{ .{ .commit = tip.oid, .path = path }, .{ .oldest = until } },
                .{ .{ .commit = tip.oid, .path = path }, .{ .lines = lines, .first_parent = true, .oldest = until } },
                .{ .{ .commit = tip.oid, .path = path, .buffer = buffer }, .{} },
                .{ .{ .commit = tip.oid, .path = path, .buffer = buffer }, .{ .oldest = until } },
                .{ .{ .commit = tip.oid, .path = path, .buffer = buffer }, .{ .first_parent = true, .oldest = until } },
            }) |case| expectSame(gpa, io, &git, &repo, case[0], case[1]) catch |err| {
                std.debug.print("round {d}\n", .{round});
                return err;
            };
        }
        // Lines moved and copied, by runs short enough for these files, and
        // the last commit that has each line of an old version.
        for (tip.files.keys()) |path| for ([_]blame.Options{
            .{ .moves = .{ .letters = 3 } },
            .{ .copies = .{ .letters = 6 }, .moves = .{ .letters = 3 } },
            .{ .copies = .{ .letters = 3 }, .moves = .{ .letters = 6 }, .first_parent = true },
            .{ .copies = .{ .letters = 5, .from = .any_at_creation }, .moves = .{ .letters = 5 } },
            .{ .copies = .{ .letters = 4, .from = .any }, .moves = .{ .letters = 4 }, .follow_renames = false },
        }) |options| expectSameAsGit(gpa, io, &git, &repo, tip.oid, path, options) catch |err| {
            std.debug.print("round {d}\n", .{round});
            return err;
        };
        const old = commits.items[random.uintLessThan(usize, commits.items.len - 1)];
        for (old.files.keys()) |path| for ([_]blame.Options{
            .{},
            .{ .first_parent = true },
            .{ .moves = .{ .letters = 3 } },
            .{ .copies = .{ .letters = 4 }, .moves = .{ .letters = 4 }, .ignore_all_whitespace = true },
        }) |options| expectSameReverse(gpa, io, &git, &repo, .{ .commit = old.oid, .path = path, .until = tip.oid }, options) catch |err| {
            std.debug.print("round {d}\n", .{round});
            return err;
        };
        // The tip again with commits along the way ignored, the tip itself
        // and back-to-back ones among them now and then.
        for (0..3) |_| {
            var ignore: std.ArrayList(Oid) = .empty;
            for (0..1 + random.uintLessThan(usize, 4)) |_| try ignore.append(a, commits.items[random.uintLessThan(usize, commits.items.len)].oid);
            for (tip.files.keys()) |path| {
                expectSameAsGit(gpa, io, &git, &repo, tip.oid, path, .{ .ignore = ignore.items }) catch |err| {
                    std.debug.print("round {d}, ignoring {d}\n", .{ round, ignore.items.len });
                    return err;
                };
            }
        }
    }
}

fn splitText(a: Allocator, bytes: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, bytes, '\n');
    while (it.next()) |line| try out.append(a, line);
    // The text ends in a newline, which leaves one empty piece after it.
    if (out.items.len != 0 and out.items[out.items.len - 1].len == 0) _ = out.pop();
    return out.items;
}

test "an ignored commit's changed lines go where git's guess sends them, marked ignored, or stay unblamable" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    var repo = try repo_mod.Repository.open(gpa, io, git.dir, .{});
    defer repo.deinit(io);
    var h: History = .{ .gpa = gpa, .arena = .init(gpa), .repo = &repo, .io = io };
    defer h.arena.deinit();
    const a = h.arena.allocator();

    var files: History.Files = .empty;
    try files.put(a, "code.c", try text(a, &.{ "int main(void)", "{", "    int count = 0;", "    for (int i = 0; i < 10; i++)", "        count += i;", "    return count;", "}" }));
    const root = try h.commit(&files, &.{}, 1000);
    try files.put(a, "code.c", try text(a, &.{ "int main(void)", "{", "    int total = 0;", "    for (int i = 0; i < 10; i++)", "        total += i;", "    printf(\"%d\\n\", total);", "    return total;", "}" }));
    const rename = try h.commit(&files, &.{root}, 2000);
    // A reformat: the same words with other spacing and case, a brace
    // moved, and a line no parent has.
    try files.put(a, "code.c", try text(a, &.{ "int main(void) {", "\tint TOTAL = 0;", "\tfor (int i = 0; i < 10; i++) TOTAL += i;", "\t/* a brand new remark xyzzy */", "\tprintf(\"%d\\n\", TOTAL);", "\treturn TOTAL;", "}" }));
    const reformat = try h.commit(&files, &.{rename}, 3000);
    try files.put(a, "code.c", try text(a, &.{ "int main(void) {", "\tint TOTAL = 0;", "\tfor (int i = 0; i < 20; i++) TOTAL += i;", "\t/* a brand new remark xyzzy */", "\tprintf(\"%d\\n\", TOTAL);", "\treturn TOTAL;", "}" }));
    const tip = try h.commit(&files, &.{reformat}, 4000);

    try expectSameAsGit(gpa, io, &git, &repo, tip, "code.c", .{ .ignore = &.{reformat} });
    try expectSameAsGit(gpa, io, &git, &repo, tip, "code.c", .{ .ignore = &.{ reformat, rename } });
    try expectSameAsGit(gpa, io, &git, &repo, tip, "code.c", .{ .ignore = &.{ tip, root } });

    // The same commits named in files, as `--ignore-revs-file` and
    // `blame.ignoreRevsFile` name them: comments, blank lines, a name that
    // is no commit passed over, and an empty file name forgetting.
    var hex: [3][hash.max_hex_len]u8 = undefined;
    const listed = try a.print("# reformatting\n  {s}  # the big one\n\n{s}\n", .{ reformat.hex(&hex[0]), rename.hex(&hex[1]) });
    try git.writeFile(io, "ignore-a", listed);
    try git.writeFile(io, "ignore-b", try a.print("{s}\n", .{root.hex(&hex[2])}));
    try git.writeFile(io, "bad", "not-an-object-name\n");
    try git.setConfig(io, "blame.ignoreRevsFile", "ignore-b");
    try git.exec(io, &.{ "config", "--add", "blame.ignoreRevsFile", "ignore-a" });
    var config_repo = try repo_mod.Repository.open(gpa, io, git.dir, .{});
    defer config_repo.deinit(io);
    const both = try blame.ignoredRevisions(a, io, config_repo.objectDatabase(), .{ .config = config_repo.configuration(), .base = .of(git.dir) });
    try expect.equal(@as(usize, 3), both.len);
    const reset = try blame.ignoredRevisions(a, io, config_repo.objectDatabase(), .{ .config = config_repo.configuration(), .base = .of(git.dir), .files = &.{ "", "ignore-a" } });
    try expect.equal(@as(usize, 2), reset.len);
    try expect.failure(error.InvalidIgnoreRev, blame.ignoredRevisions(a, io, config_repo.objectDatabase(), .{ .config = config_repo.configuration(), .base = .of(git.dir), .files = &.{"bad"} }));
    try expect.failure(error.IgnoreRevsFileMissing, blame.ignoredRevisions(a, io, config_repo.objectDatabase(), .{ .config = config_repo.configuration(), .base = .of(git.dir), .files = &.{"missing"} }));
}

test "blame ignoring random reformats, lines changed a little and moved about, agrees with git" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    var repo = try repo_mod.Repository.open(gpa, io, git.dir, .{});
    defer repo.deinit(io);
    var h: History = .{ .gpa = gpa, .arena = .init(gpa), .repo = &repo, .io = io };
    defer h.arena.deinit();
    const a = h.arena.allocator();

    const words = [_][]const u8{ "alpha", "beta", "gamma", "delta", "count", "total", "index", "value", "parse", "print" };
    var prng: std.Random.DefaultPrng = .init(0xf1a9e7);
    const random = prng.random();
    for (0..testgit.corpusCases(64)) |round| {
        var lines: std.ArrayList([]const u8) = .empty;
        for (0..6 + random.uintLessThan(usize, 18)) |_| {
            try lines.append(a, try a.print("{s} = {s}({s});", .{ words[random.uintLessThan(usize, words.len)], words[random.uintLessThan(usize, words.len)], words[random.uintLessThan(usize, words.len)] }));
        }
        var files: History.Files = .empty;
        try files.put(a, "f", try text(a, lines.items));
        var commits: std.ArrayList(Oid) = .empty;
        try commits.append(a, try h.commit(&files, &.{}, 1_000_000));
        for (0..6) |n| {
            for (0..1 + random.uintLessThan(usize, 5)) |_| {
                const at = random.uintLessThan(usize, lines.items.len + 1);
                switch (random.uintLessThan(u8, 5)) {
                    // A line touched: its case, its spacing, a word.
                    0, 1 => if (at < lines.items.len) {
                        const old = lines.items[at];
                        lines.items[at] = switch (random.uintLessThan(u8, 3)) {
                            0 => try std.ascii.allocUpperString(a, old),
                            1 => try a.print("  {s} ", .{old}),
                            else => try a.print("{s} {s}", .{ old, words[random.uintLessThan(usize, words.len)] }),
                        };
                    },
                    // Two lines joined, or one split.
                    2 => if (at + 1 < lines.items.len) {
                        lines.items[at] = try a.print("{s} {s}", .{ lines.items[at], lines.items[at + 1] });
                        _ = lines.orderedRemove(at + 1);
                    },
                    3 => if (at < lines.items.len) {
                        const old = lines.items[at];
                        const cut = old.len / 2;
                        lines.items[at] = old[0..cut];
                        try lines.insert(a, at + 1, old[cut..]);
                    },
                    else => try lines.insert(a, at, try a.print("{s}();", .{words[random.uintLessThan(usize, words.len)]})),
                }
            }
            try files.put(a, "f", try text(a, lines.items));
            try commits.append(a, try h.commit(&files, &.{commits.items[commits.items.len - 1]}, 1_000_000 + @as(i64, @intCast(n + 1)) * 100));
        }
        const tip = commits.items[commits.items.len - 1];
        for (0..4) |_| {
            var ignore: std.ArrayList(Oid) = .empty;
            for (0..1 + random.uintLessThan(usize, 3)) |_| try ignore.append(a, commits.items[1 + random.uintLessThan(usize, commits.items.len - 1)]);
            for ([_]bool{ false, true }) |ignore_all_whitespace| {
                expectSameAsGit(gpa, io, &git, &repo, tip, "f", .{ .ignore = ignore.items, .ignore_all_whitespace = ignore_all_whitespace }) catch |err| {
                    std.debug.print("round {d}\n", .{round});
                    return err;
                };
            }
        }
    }
}

/// `blame.file`'s hunks as text.
fn linesOf(arena: Allocator, io: Io, repo: *repo_mod.Repository, inputs: blame.Inputs, options: blame.Options) ![]const u8 {
    var found = try blame.file(std.testing.allocator, io, repo.objectDatabase(), inputs, options);
    defer found.deinit();
    return blame_lines.ofBlame(arena, &found);
}

test "a block moved in its file or copied from another is blamed where it was written, if it says enough" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    var repo = try repo_mod.Repository.open(gpa, io, git.dir, .{});
    defer repo.deinit(io);
    var h: History = .{ .gpa = gpa, .arena = .init(gpa), .repo = &repo, .io = io };
    defer h.arena.deinit();
    const a = h.arena.allocator();

    const lines = [_][]const u8{ "the first line of a file", "the second line of it here", "the third one", "a fourth, longer than the third", "}", "the fifth line, and the last of them" };
    var files: History.Files = .empty;
    try files.put(a, "a", try text(a, &lines));
    const root = try h.commit(&files, &.{}, 1000);
    // The end moved to the front, and a brace with it.
    try files.put(a, "a", try text(a, &.{ lines[3], lines[4], lines[5], lines[0], lines[1], lines[2] }));
    const moved = try h.commit(&files, &.{root}, 2000);
    // A new file of old lines, the file they are from not touched.
    try files.put(a, "b", try text(a, &.{ "new here", lines[0], lines[1], "}", "new there" }));
    const copied = try h.commit(&files, &.{moved}, 3000);
    // And one beside a change of the file they are from.
    try files.put(a, "a", try text(a, &.{ lines[3], lines[4], lines[5], lines[0], lines[1], "the third one, again" }));
    try files.put(a, "c", try text(a, &.{ lines[1], lines[2] }));
    const tip = try h.commit(&files, &.{copied}, 4000);

    for ([_]blame.Options{
        .{},
        .{ .moves = .{} },
        .{ .moves = .{ .letters = 200 } },
        .{ .copies = .{} },
        .{ .copies = .{ .from = .any_at_creation } },
        .{ .copies = .{ .from = .any } },
        .{ .copies = .{ .from = .any, .letters = 1 } },
        .{ .copies = .{ .from = .any }, .lines = &.{.{ .first = 2, .last = 2 }} },
    }) |options| for ([_][]const u8{ "a", "b", "c" }) |path| {
        // git's `-C` has moves looked for by their own default.
        try expectSameAsGit(gpa, io, &git, &repo, tip, path, options);
    };
    // Said once in full, for what the marks mean.
    var got = try blame.file(gpa, io, repo.objectDatabase(), .{ .commit = tip, .path = "b" }, .{ .copies = .{ .from = .any_at_creation } });
    defer got.deinit();
    try expect.equal(3, got.hunks.len);
    try std.testing.expect(got.hunks[1].commit.?.eql(root));
    try std.testing.expectEqualStrings("a", got.hunks[1].path);
    try expect.equal(1, got.hunks[1].orig_start);
    try expect.equal(2, got.hunks[1].count);
}

test "in reverse each line is the last commit's that has it, and a line gone at once the first's" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    var repo = try repo_mod.Repository.open(gpa, io, git.dir, .{});
    defer repo.deinit(io);
    var h: History = .{ .gpa = gpa, .arena = .init(gpa), .repo = &repo, .io = io };
    defer h.arena.deinit();
    const a = h.arena.allocator();
    var files: History.Files = .empty;
    try files.put(a, "f", try text(a, &.{ "one", "two", "three" }));
    const first = try h.commit(&files, &.{}, 1000);
    try files.put(a, "f", try text(a, &.{ "two", "three" }));
    const second = try h.commit(&files, &.{first}, 2000);
    _ = files.orderedRemove("f");
    try files.put(a, "g", try text(a, &.{ "two", "3" }));
    const third = try h.commit(&files, &.{second}, 3000);
    const side = try h.commit(&files, &.{first}, 2500);
    const merged = try h.commit(&files, &.{ third, side }, 4000);

    var got = try blame.reverse(gpa, io, repo.objectDatabase(), .{ .commit = first, .path = "f", .until = second }, .{});
    defer got.deinit();
    try expect.equal(2, got.hunks.len);
    try std.testing.expect(got.hunks[0].commit.?.eql(first));
    try std.testing.expect(got.hunks[1].commit.?.eql(second));
    try expect.equal(1, got.hunks[1].orig_start);
    for ([_]Oid{ second, third, side, merged }) |until| for ([_]bool{ false, true }) |first_parent|
        try expectSameReverse(gpa, io, &git, &repo, .{ .commit = first, .path = "f", .until = until }, .{ .first_parent = first_parent });
    try expect.failure(error.NotOnFirstParentChain, blame.reverse(gpa, io, repo.objectDatabase(), .{ .commit = side, .path = "g", .until = merged }, .{ .first_parent = true }));
    try expect.failure(error.PathNotFound, blame.reverse(gpa, io, repo.objectDatabase(), .{ .commit = first, .path = "g", .until = merged }, .{}));
    // A buffer's own lines moved from what the commit has.
    const buffer: blame.Buffer = .{ .bytes = "and new\nthe old line three, moved up\nx\n" };
    try files.put(a, "g", "x\nthe old line three, moved up\n");
    const last = try h.commit(&files, &.{merged}, 5000);
    var unsaved = try blame.file(gpa, io, repo.objectDatabase(), .{ .commit = last, .path = "g", .buffer = buffer }, .{ .moves = .{} });
    defer unsaved.deinit();
    try std.testing.expect(unsaved.hunks[0].commit == null);
    try std.testing.expect(unsaved.hunks[1].commit != null);
}

test "ranges that overlap or touch, in any order, give each line once, and one past the end is refused" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    var repo = try repo_mod.Repository.open(gpa, io, git.dir, .{});
    defer repo.deinit(io);
    var h: History = .{ .gpa = gpa, .arena = .init(gpa), .repo = &repo, .io = io };
    defer h.arena.deinit();
    const a = h.arena.allocator();

    var files: History.Files = .empty;
    try files.put(a, "f", try text(a, &.{ "one", "two", "three", "four", "five", "six" }));
    try files.put(a, "empty", "");
    const root = try h.commit(&files, &.{}, 1000);
    try files.put(a, "f", try text(a, &.{ "one", "TWO", "three", "four", "FIVE", "six" }));
    const tip = try h.commit(&files, &.{root}, 2000);
    for ([_][]const blame.LineRange{
        &.{.{ .first = 2, .last = 2 }},
        &.{.{ .first = 5 }},
        &.{.{ .first = 6, .last = 600 }},
        &.{ .{ .first = 4, .last = 5 }, .{ .first = 1, .last = 2 } },
        &.{ .{ .first = 1, .last = 3 }, .{ .first = 2, .last = 5 }, .{ .first = 2, .last = 2 } },
        &.{ .{ .first = 1, .last = 3 }, .{ .first = 4, .last = 4 } },
    }) |lines| try expectSameAsGit(gpa, io, &git, &repo, tip, "f", .{ .lines = lines });

    const Refused = struct { path: []const u8, range: blame.LineRange, err: blame.Error };
    for ([_]Refused{
        .{ .path = "f", .range = .{ .first = 0 }, .err = error.LineRangeInvalid },
        .{ .path = "f", .range = .{ .first = 3, .last = 2 }, .err = error.LineRangeInvalid },
        .{ .path = "f", .range = .{ .first = 7 }, .err = error.LineRangePastEnd },
        .{ .path = "empty", .range = .{ .first = 1, .last = 1 }, .err = error.LineRangePastEnd },
    }) |case| try expect.failure(case.err, blame.file(gpa, io, repo.objectDatabase(), .{ .commit = tip, .path = case.path }, .{ .lines = &.{case.range} }));
    // Every line of a file that has none is none.
    try std.testing.expectEqualStrings("", try linesOf(a, io, &repo, .{ .commit = tip, .path = "empty" }, .{ .lines = &.{.{ .first = 1 }} }));
}

test "an unsaved buffer's own lines have no commit, and the others the one they came from" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    var repo = try repo_mod.Repository.open(gpa, io, git.dir, .{});
    defer repo.deinit(io);
    var h: History = .{ .gpa = gpa, .arena = .init(gpa), .repo = &repo, .io = io };
    defer h.arena.deinit();
    const a = h.arena.allocator();

    var files: History.Files = .empty;
    try files.put(a, "f", try text(a, &.{ "one", "two", "three", "four" }));
    const root = try h.commit(&files, &.{}, 1000);
    try files.put(a, "f", try text(a, &.{ "one", "TWO", "three", "four" }));
    const tip = try h.commit(&files, &.{root}, 2000);
    const bytes = try text(a, &.{ "one", "TWO", " three", "new", "four" });
    const inputs: blame.Inputs = .{ .commit = tip, .path = "f", .buffer = .{ .bytes = bytes } };
    for ([_]blame.Options{
        .{},
        .{ .ignore_all_whitespace = true },
        .{ .lines = &.{.{ .first = 2, .last = 4 }} },
        .{ .oldest = &.{root} },
    }) |options| try expectSame(gpa, io, &git, &repo, inputs, options);

    const root_hex = try hexOf(a, root);
    const tip_hex = try hexOf(a, tip);
    const none: [40]u8 = @splat('0');
    try std.testing.expectEqualStrings(
        try a.print("1 {s} 1 f\n2 {s} 2 f\n3 {s} 3 f\n4 {s} 4 f\n5 {s} 4 f\n", .{ root_hex, tip_hex, none, none, root_hex }),
        try linesOf(a, io, &repo, inputs, .{}),
    );
    // Mine, or older: the commit the buffer was made from ends the blame.
    // git takes `<commit> ^<commit>` for no commit given.
    try std.testing.expectEqualStrings(
        try a.print("1 {s} 1 f boundary\n2 {s} 2 f boundary\n3 {s} 3 f\n4 {s} 4 f\n5 {s} 4 f boundary\n", .{ tip_hex, tip_hex, none, none, tip_hex }),
        try linesOf(a, io, &repo, inputs, .{ .oldest = &.{tip} }),
    );
    // A path the commit does not have is the buffer's alone.
    try std.testing.expectEqualStrings(
        try a.print("1 {s} 1 g\n", .{none}),
        try linesOf(a, io, &repo, .{ .commit = tip, .path = "g", .buffer = .{ .bytes = "one\n" } }, .{}),
    );
    // A buffer nothing was changed in is the commit's own version.
    try std.testing.expectEqualStrings(
        try linesOf(a, io, &repo, .{ .commit = tip, .path = "f" }, .{}),
        try linesOf(a, io, &repo, .{ .commit = tip, .path = "f", .buffer = .{ .bytes = files.get("f").? } }, .{}),
    );
}

test "with a driver's textconv each line goes where git blame sends it, by the text the program writes" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    const command = try testgit.fixtureCommand(gpa, suite.path(.process_fixture), "upper-file");
    defer gpa.free(command);
    try git.setConfig(io, "diff.up.textconv", command);
    try git.writeFile(io, ".gitattributes", "*.txt diff=up\n");
    var repo = try repo_mod.Repository.open(gpa, io, git.dir, .{});
    defer repo.deinit(io);
    var h: History = .{ .gpa = gpa, .arena = .init(gpa), .repo = &repo, .io = io };
    defer h.arena.deinit();
    const a = h.arena.allocator();

    // Changes of case the program's text does not see, beside real ones.
    var files: History.Files = .empty;
    try files.put(a, "notes.txt", try text(a, &.{ "first", "second", "third" }));
    try files.put(a, "notes.dat", try text(a, &.{ "first", "second", "third" }));
    const root = try h.commit(&files, &.{}, 1000);
    try files.put(a, "notes.txt", try text(a, &.{ "FIRST", "second", "third", "fourth" }));
    try files.put(a, "notes.dat", try text(a, &.{ "FIRST", "second", "third", "fourth" }));
    const grow = try h.commit(&files, &.{root}, 2000);
    try files.put(a, "notes.txt", try text(a, &.{ "FIRST", "Second", "THIRD", "fourth", "fifth" }));
    try files.put(a, "notes.dat", try text(a, &.{ "FIRST", "Second", "THIRD", "fourth", "fifth" }));
    const tip = try h.commit(&files, &.{grow}, 3000);

    var env = try testgit.datedEnv(gpa, 0);
    defer env.deinit();
    var attrs = try attributes.Attrs.init(gpa, .{});
    defer attrs.deinit();
    const tc: textconv.Textconv = .{ .programs = .{ .environ = &env } };
    const drivers: driver.Drivers = .{ .attrs = &attrs, .work_dir = .of(git.dir), .config = repo.configuration() };
    try expectSameAsGit(gpa, io, &git, &repo, tip, "notes.txt", .{ .textconv = &tc, .drivers = drivers });
    try expectSameAsGit(gpa, io, &git, &repo, tip, "notes.dat", .{ .textconv = &tc, .drivers = drivers });
}

test "blame goes on through a file no path leads to, one named with a slash beside the directory of that name" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var repo = try repo_mod.Repository.create(gpa, io, tmp.dir, .{ .default_branch = "main", .bare = true });
    defer repo.deinit(io);
    const db = repo.objectDatabase();
    const Entry = struct { []const u8, Oid };
    const write = struct {
        fn tree(d: anytype, i: Io, entries: []const Entry) !Oid {
            var bytes: std.ArrayList(u8) = .empty;
            defer bytes.deinit(std.testing.allocator);
            for (entries) |e| {
                try bytes.print(std.testing.allocator, "{s}\x00", .{e[0]});
                try bytes.appendSlice(std.testing.allocator, e[1].raw());
            }
            return d.write(i, .tree, bytes.items);
        }
    }.tree;
    const moved = try db.write(io, .blob, "one\ntwo\n");
    const other = try db.write(io, .blob, "other\n");
    // `a/b` in the first commit is a file of the directory `a`; in the
    // second `a` holds `c`, and an entry of the top is named `a/b`.
    const trees = [_]Oid{
        try write(db, io, &.{.{ "40000 a", try write(db, io, &.{.{ "100644 b", other }}) }}),
        try write(db, io, &.{ .{ "40000 a", try write(db, io, &.{.{ "100644 c", other }}) }, .{ "100644 a/b", moved } }),
        try write(db, io, &.{.{ "100644 f", moved }}),
    };
    const who: object.Signature = .{ .name = "T", .email = "t@example.invalid", .when_secs = 1000, .offset_minutes = 0 };
    var commits: [3]Oid = undefined;
    for (trees, 0..) |tree, i| commits[i] = try repo.writeCommit(io, .{ .tree = tree, .parents = if (i == 0) &.{} else commits[i - 1 ..][0..1], .author = who, .committer = who, .message = "c\n" }, .{});
    var got = try blame.file(gpa, io, db, .{ .commit = commits[2], .path = "f" }, .{});
    defer got.deinit();
    try expect.equal(1, got.hunks.len);
    try expect.equal(2, got.hunks[0].count);
    try std.testing.expect(got.hunks[0].commit.?.eql(commits[1]));
    try std.testing.expectEqualStrings("a/b", got.hunks[0].path);
}

/// The most memory a blame of a `text_len` file held at once, its history
/// `commits` long and one line changed in each.
fn peakOfBlame(gpa: Allocator, io: Io, commits: usize, text_len: usize) !usize {
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    var repo = try repo_mod.Repository.open(gpa, io, git.dir, .{});
    defer repo.deinit(io);
    var h: History = .{ .gpa = gpa, .arena = .init(gpa), .repo = &repo, .io = io };
    defer h.arena.deinit();
    const a = h.arena.allocator();
    const line_len = 128;
    const bytes = try a.alloc(u8, text_len);
    for (bytes, 0..) |*b, i| b.* = if (i % line_len == line_len - 1) '\n' else 'a' + @as(u8, @intCast((i / line_len) % 26));
    var files: History.Files = .empty;
    try files.put(a, "f", bytes);
    var tip = try h.commit(&files, &.{}, 1000);
    for (1..commits) |n| {
        bytes[n * line_len] = '#';
        tip = try h.commit(&files, &.{tip}, 1000 + @as(i64, @intCast(n)));
    }

    var counting: shakedown.alloc.Counting = .init(gpa);
    var counted = try repo_mod.Repository.open(counting.allocator(), io, git.dir, .{});
    defer counted.deinit(io);
    counting.resetPeak();
    const before = counting.live_bytes;
    var got = try blame.file(counting.allocator(), io, counted.objectDatabase(), .{ .commit = tip, .path = "f" }, .{});
    defer got.deinit();
    // Every version is on the way to the lines the first commit wrote.
    try std.testing.expect(got.hunks.len >= commits);
    return counting.peak_bytes - before;
}

test "a blame holds the versions in play, not every one its history has" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const text_len = 64 << 10;
    const short = try peakOfBlame(gpa, io, 8, text_len);
    const long = try peakOfBlame(gpa, io, 40, text_len);
    // Thirty-two more versions, and room for two of them.
    if (long > short + 2 * text_len) {
        std.debug.print("8 commits: {d} bytes at most, 40 commits: {d}\n", .{ short, long });
        return error.TestUnexpectedResult;
    }
}

test "of many lines alike the one git blame gives to the newer commit goes to it here" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    var repo = try repo_mod.Repository.open(gpa, io, git.dir, .{});
    defer repo.deinit(io);
    var h: History = .{ .gpa = gpa, .arena = .init(gpa), .repo = &repo, .io = io };
    defer h.arena.deinit();
    const a = h.arena.allocator();
    const files = try like_ends.files(a);
    var tip: ?Oid = null;
    for (0..3) |n| {
        var held: History.Files = .empty;
        for (files) |file| try held.put(a, file.name, if (n == 0) file.old else if (n == 1) file.new else file.last);
        tip = try h.commit(&held, if (tip) |parent| &.{parent} else &.{}, 1_000_000 + @as(i64, @intCast(n)));
    }
    for (files) |file| try expectSameAsGit(gpa, io, &git, &repo, tip.?, file.name, .{});
}
