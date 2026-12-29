//! `diff.hunks` and `patch.choose` against git: the hunks and lines of a
//! diff are those `git diff` prints, and the text a choice of them makes is
//! what `git apply` makes of the same choice as a patch.

const std = @import("std");
const expect = @import("shakedown").expect;
const Allocator = std.mem.Allocator;
const Io = std.Io;

const like_ends = @import("like_ends.zig");
const testgit = @import("git.zig");
const diff = @import("../diff/diff.zig");
const hunks = @import("../diff/hunks.zig");
const patch = @import("../patch/patch.zig");
const choosing = @import("../patch/choose.zig");
const Repository = @import("../repo/repo.zig").Repository;

const Chosen = hunks.Chosen;
const FileDiff = hunks.FileDiff;
const gpa = std.testing.allocator;
const io = std.testing.io;

/// Few enough different lines that the same one comes again and again, some
/// of which start a function and some of which are indented.
const words = [_][]const u8{ "", "a", "b", "}", "int main(void)", "  a", "\tb", "  return a;", "struct s {", "c c c", "-- d", "++ e" };

fn someLine(random: std.Random, out: *std.ArrayList(u8), arena: Allocator, ending: []const u8) !void {
    try out.appendSlice(arena, words[random.uintLessThan(usize, words.len)]);
    try out.appendSlice(arena, ending);
}

/// A text and what an edit made of it. Either may be without a newline at its
/// end.
fn someTexts(random: std.Random, arena: Allocator) !diff.Texts {
    const ending = if (random.uintLessThan(u32, 8) == 0) "\r\n" else "\n";
    var old: std.ArrayList(u8) = .empty;
    var new: std.ArrayList(u8) = .empty;
    const count = random.uintLessThan(usize, 60);
    // Some texts change in many places and some in one or two.
    const rate = random.intRangeAtMost(u32, 3, 40);
    for (0..count) |_| {
        const from = old.items.len;
        try someLine(random, &old, arena, ending);
        if (random.uintLessThan(u32, rate) == 0) {
            for (0..random.uintLessThan(usize, 4)) |_| try someLine(random, &new, arena, ending);
            if (random.boolean()) continue;
        }
        try new.appendSlice(arena, old.items[from..]);
    }
    if (random.uintLessThan(u32, 6) == 0) try someLine(random, &new, arena, ending);
    for ([_]*std.ArrayList(u8){ &old, &new }) |text| {
        if (text.items.len > 2 and random.uintLessThan(u32, 3) == 0) text.items.len -= ending.len;
    }
    return .{ .old = old.items, .new = new.items };
}

fn expectSameLines(want: []const hunks.Line, want_hunks: []const hunks.Hunk, got: []const hunks.Line, got_hunks: []const hunks.Hunk) !void {
    try expect.equal(want_hunks.len, got_hunks.len);
    for (want_hunks, got_hunks) |a, b| try std.testing.expectEqualDeep(a, b);
    try expect.equal(want.len, got.len);
    for (want, got) |a, b| try std.testing.expectEqualDeep(a, b);
}

/// Each pair's texts in a repository of its own files, the old committed and
/// the new in the working tree.
const Files = struct {
    git: testgit.Repo,
    names: []const []const u8,
    texts: []const diff.Texts,

    fn init(arena: Allocator, texts: []const diff.Texts) !Files {
        var git = try testgit.Repo.init(gpa, io, &.{});
        errdefer git.deinit();
        const names = try arena.alloc([]const u8, texts.len);
        for (names, texts, 0..) |*name, text, i| {
            name.* = try arena.print("f{d:0>3}.c", .{i});
            try git.writeFile(io, name.*, text.old);
        }
        try git.exec(io, &.{ "add", "-A" });
        try git.exec(io, &.{ "commit", "-q", "-m", "old" });
        for (names, texts) |name, text| try git.writeFile(io, name, text.new);
        return .{ .git = git, .names = names, .texts = texts };
    }

    /// The files are `want` once git has applied `text` to the old ones.
    fn expectApplied(f: *Files, text: []const u8, want: []const []const u8) !void {
        try f.git.exec(io, &.{ "reset", "-q", "--hard" });
        gpa.free(try f.git.runInput(io, &.{ "apply", "--whitespace=nowarn", "-" }, text));
        for (f.names, want) |name, bytes| {
            const got = try f.git.readFile(io, name);
            defer gpa.free(got);
            std.testing.expectEqualStrings(bytes, got) catch |err| {
                std.debug.print("{s}, of the patch\n{s}", .{ name, text });
                return err;
            };
        }
    }
};

test "the lines of a diff are git's, and what a choice of them makes is what git apply makes of it" {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var prng: std.Random.DefaultPrng = .init(0x5eed);
    const random = prng.random();
    const texts = try arena.alloc(diff.Texts, 150);
    for (texts) |*pair| pair.* = try someTexts(random, arena);
    var files: Files = try .init(arena, texts);
    defer files.git.deinit();
    const theirs = try files.git.run(io, &.{ "diff", "--no-ext-diff" });
    defer gpa.free(theirs);
    var parsed = try patch.parse(gpa, theirs, .{});
    defer parsed.deinit();

    var chosen_patches: std.ArrayList(u8) = .empty;
    var bodies: std.ArrayList(u8) = .empty;
    const want = try arena.alloc([]const u8, texts.len);
    var at: usize = 0;
    var changed: usize = 0;
    for (files.names, texts, want) |name, pair, *made| {
        errdefer std.debug.print("{s}: from\n{s}\nto\n{s}\n", .{ name, pair.old, pair.new });
        made.* = pair.old;
        var d: FileDiff = try .of(gpa, io, pair, .{});
        defer d.deinit();
        if (std.mem.eql(u8, pair.old, pair.new)) {
            try expect.equal(@as(usize, 0), d.hunks.len);
            continue;
        }
        const file = &parsed.files[at];
        at += 1;
        try std.testing.expectEqualStrings(name, file.name());
        var listed = try choosing.lines(gpa, file);
        defer listed.deinit();
        try expectSameLines(listed.lines, listed.hunks, d.lines, d.hunks);

        var none: Chosen = try .none(gpa, d.lines);
        defer none.deinit(gpa);
        var all: Chosen = try .all(gpa, d.lines);
        defer all.deinit(gpa);
        try expectText(pair.old, try d.apply(gpa, &none));
        try expectText(pair.new, try d.apply(gpa, &all));
        try expectText(pair.new, try d.revert(gpa, &none));
        try expectText(pair.old, try d.revert(gpa, &all));
        try expectText("", try choosing.choose(gpa, file, &none));

        var some: Chosen = try .none(gpa, d.lines);
        defer some.deinit(gpa);
        for (0..d.lines.len) |i| if (random.boolean()) some.toggle(@intCast(i));
        made.* = try d.apply(arena, &some);
        // Every other change.
        for (0..d.lines.len) |i| if (some.contains(i)) all.toggle(@intCast(i));
        try expectText(made.*, try d.revert(gpa, &all));

        const own = try choosing.choose(arena, file, &some);
        try chosen_patches.appendSlice(arena, own);
        var body: Io.Writer.Allocating = .init(arena);
        try diff.unifiedBody(gpa, io, &body.writer, .{ .old = pair.old, .new = made.* }, .{});
        if (body.written().len != 0) try bodies.print(arena, "--- a/{s}\n+++ b/{s}\n{s}", .{ name, name, body.written() });
        changed += 1;
    }
    try expect.equal(parsed.files.len, at);
    // The texts differ often enough for this to have tried what it says.
    try std.testing.expect(changed > texts.len / 2);
    try files.expectApplied(chosen_patches.items, want);
    try files.expectApplied(bodies.items, want);
}

fn expectText(want: []const u8, got: []u8) !void {
    defer gpa.free(got);
    try std.testing.expectEqualStrings(want, got);
}

test "of many lines alike the hunks have as new the one git diff has, with context and with none" {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const alike = try like_ends.files(arena);
    const texts = try arena.alloc(diff.Texts, alike.len);
    for (texts, alike) |*pair, file| pair.* = .{ .old = file.old, .new = file.new };
    var files: Files = try .init(arena, texts);
    defer files.git.deinit();
    for ([_]u32{ 0, 3 }) |context| {
        const theirs = try files.git.run(io, &.{ "diff", "--no-ext-diff", try arena.print("-U{d}", .{context}) });
        defer gpa.free(theirs);
        var parsed = try patch.parse(gpa, theirs, .{});
        defer parsed.deinit();
        var at: usize = 0;
        for (files.names, alike) |name, file| {
            errdefer std.debug.print("{s} ({s}), context {d}\n", .{ name, file.name, context });
            // A change can put back what stood there.
            if (std.mem.eql(u8, file.old, file.new)) continue;
            var d: FileDiff = try .of(gpa, io, .{ .old = file.old, .new = file.new }, .{ .context = context });
            defer d.deinit();
            try std.testing.expect(at < parsed.files.len);
            try std.testing.expectEqualStrings(name, parsed.files[at].name());
            var listed = try choosing.lines(gpa, &parsed.files[at]);
            defer listed.deinit();
            at += 1;
            try expectSameLines(listed.lines, listed.hunks, d.lines, d.hunks);
            // What is chosen is made in the whole text, its end too.
            var all: Chosen = try .all(gpa, d.lines);
            defer all.deinit(gpa);
            try expectText(file.new, try d.apply(gpa, &all));
            try expectText(file.old, try d.revert(gpa, &all));
        }
        try expect.equal(parsed.files.len, at);
    }
}

test "a line chosen after a last line without a newline gives it one" {
    const cases = [_]struct { diff.Texts, []const u32, []const u8 }{
        // -a, +a, +b: the added b alone.
        .{ .{ .old = "a", .new = "a\nb\n" }, &.{2}, "a\nb\n" },
        .{ .{ .old = "a", .new = "a\nb" }, &.{2}, "a\nb" },
        .{ .{ .old = "x\r\na", .new = "x\r\na\r\nb\r\n" }, &.{3}, "x\r\na\r\nb\r\n" },
        .{ .{ .old = "a", .new = "a\r\nb" }, &.{2}, "a\r\nb" },
        .{ .{ .old = "a", .new = "b" }, &.{1}, "a\nb" },
        .{ .{ .old = "a", .new = "b" }, &.{0}, "" },
        .{ .{ .old = "", .new = "a\nb" }, &.{1}, "b" },
    };
    for (cases) |case| {
        const texts, const lines, const want = case;
        var d: FileDiff = try .of(gpa, io, texts, .{});
        defer d.deinit();
        var chosen: Chosen = try .none(gpa, d.lines);
        defer chosen.deinit(gpa);
        for (lines) |i| chosen.toggle(i);
        try expectText(want, try d.apply(gpa, &chosen));
    }
}

test "lines that differ in what is ignored stay as the side they are taken from has them" {
    var d: FileDiff = try .of(gpa, io, .{ .old = "a  b\nc\nd\n", .new = "a b\nC\nd \n" }, .{ .ignore_all_whitespace = true });
    defer d.deinit();
    try expect.equal(@as(usize, 1), d.hunks.len);
    // git shows the new side's context.
    try std.testing.expectEqualStrings("a b\n", d.lines[0].text);
    var all: Chosen = try .all(gpa, d.lines);
    defer all.deinit(gpa);
    var none: Chosen = try .none(gpa, d.lines);
    defer none.deinit(gpa);
    try expectText("a  b\nC\nd\n", try d.apply(gpa, &all));
    try expectText("a  b\nc\nd\n", try d.apply(gpa, &none));
    try expectText("a b\nc\nd \n", try d.revert(gpa, &all));
    try expectText("a b\nC\nd \n", try d.revert(gpa, &none));
}

test "a commit's change has the hunks git show gives it, by its driver" {
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    try git.writeFile(io, ".gitattributes", "*.py diff=python\n*.dat -diff\n");
    const python = "class A:\n    x = 1\n\n    def f(self):\n        a = 1\n        b = 2\n        c = 3\n        d = 4\n        return a\n";
    try git.writeFile(io, "m.py", python);
    try git.writeFile(io, "t.dat", "one\n");
    try git.writeFile(io, "gone", "one\ntwo\n");
    try git.exec(io, &.{ "add", "-A" });
    try git.exec(io, &.{ "commit", "-q", "-m", "old" });
    try git.writeFile(io, "m.py", python[0 .. python.len - "a\n".len] ++ "b\n");
    try git.writeFile(io, "t.dat", "two\n");
    try git.writeFile(io, "made", "three\n");
    try git.exec(io, &.{ "rm", "-q", "gone" });
    try git.exec(io, &.{ "add", "-A" });
    try git.exec(io, &.{ "commit", "-q", "-m", "new" });
    const theirs = try git.run(io, &.{ "diff", "--no-ext-diff", "--no-renames", "HEAD~1", "HEAD" });
    defer gpa.free(theirs);
    var parsed = try patch.parse(gpa, theirs, .{});
    defer parsed.deinit();

    var repo: Repository = try .open(gpa, io, git.dir, .{});
    defer repo.deinit(io);
    const db = repo.objectDatabase();
    const trees = [_][]u8{ try git.line(io, &.{ "rev-parse", "HEAD~1^{tree}" }), try git.line(io, &.{ "rev-parse", "HEAD^{tree}" }) };
    defer for (trees) |text| gpa.free(text);
    var changes = try diff.tree(gpa, io, db, .{ .old = try .parse(repo.objectFormat(), trees[0]), .new = try .parse(repo.objectFormat(), trees[1]) }, .{});
    defer changes.deinit();
    var attrs = try repo.loadAttrs(io);
    defer attrs.deinit();
    try expect.equal(parsed.files.len, changes.items.len);
    for (parsed.files, changes.items) |*file, change| {
        try std.testing.expectEqualStrings(file.name(), change.path());
        var d: FileDiff = try .ofChange(gpa, io, .{ .db = db, .drivers = .{ .attrs = &attrs, .work_dir = .of(git.dir), .config = repo.configuration() } }, change, .{});
        defer d.deinit();
        try expect.equal(file.is_binary, d.binary);
        try std.testing.expect(!d.converted);
        if (d.binary) {
            try expect.failure(error.NotByLines, choosing.lines(gpa, file));
            continue;
        }
        var listed = try choosing.lines(gpa, file);
        defer listed.deinit();
        try expectSameLines(listed.lines, listed.hunks, d.lines, d.hunks);
    }
}

/// A file of a patch, a choice of its lines, and what git has staged once it
/// has applied that: the path, its mode and its text.
const Taken = struct {
    path: []const u8,
    /// Indexes into the file's lines, `null` for every one.
    lines: ?[]const u32,
    /// `null` where the file is gone.
    want: ?struct { []const u8, []const u8 },
    /// A path that is gone with it.
    gone: ?[]const u8 = null,
};

test "a chosen part of a patch makes, renames, deletes and changes the mode of a file as the patch does" {
    const ten = "1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n";
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    try git.setConfig(io, "core.fileMode", "false");
    for ([_][]const u8{ "from", "run", "just mode", "sp ace \xc3\xa9" }) |path| try git.writeFile(io, path, ten);
    // Nothing the renamed file could have come from.
    try git.writeFile(io, "del", "x\ny\nz\n");
    try git.writeFile(io, "part", "p\nq\nr\ns\nt\n");
    try git.exec(io, &.{ "add", "-A" });
    try git.exec(io, &.{ "commit", "-q", "-m", "old" });
    try git.exec(io, &.{ "rm", "-q", "del", "part" });
    try git.exec(io, &.{ "mv", "from", "to" });
    try git.writeFile(io, "to", "0\n" ++ ten ++ "11\n");
    try git.writeFile(io, "run", "0\n" ++ ten);
    try git.writeFile(io, "sp ace \xc3\xa9", ten ++ "11\n");
    try git.writeFile(io, "new", "a\nb\n");
    try git.writeFile(io, "empty", "");
    try git.exec(io, &.{ "add", "-A" });
    try git.exec(io, &.{ "update-index", "--chmod=+x", "run", "just mode" });
    const theirs = try git.run(io, &.{ "diff", "--cached", "--no-ext-diff", "-M", "HEAD" });
    defer gpa.free(theirs);
    var parsed = try patch.parse(gpa, theirs, .{});
    defer parsed.deinit();

    const cases = [_]Taken{
        .{ .path = "new", .lines = &.{1}, .want = .{ "100644", "b\n" } },
        .{ .path = "new", .lines = null, .want = .{ "100644", "a\nb\n" } },
        .{ .path = "empty", .lines = null, .want = .{ "100644", "" } },
        .{ .path = "del", .lines = null, .want = null },
        .{ .path = "part", .lines = &.{ 0, 1, 2 }, .want = .{ "100644", "s\nt\n" } },
        // The first hunk of two, and the name with it.
        .{ .path = "to", .lines = &.{0}, .want = .{ "100644", "0\n" ++ ten }, .gone = "from" },
        .{ .path = "to", .lines = null, .want = .{ "100644", "0\n" ++ ten ++ "11\n" }, .gone = "from" },
        .{ .path = "run", .lines = null, .want = .{ "100755", "0\n" ++ ten } },
        .{ .path = "just mode", .lines = null, .want = .{ "100755", ten } },
        .{ .path = "sp ace \xc3\xa9", .lines = null, .want = .{ "100644", ten ++ "11\n" } },
    };
    for (cases) |case| {
        errdefer std.debug.print("{s}\n", .{case.path});
        const file = for (parsed.files) |*file| {
            if (std.mem.eql(u8, file.new_name orelse file.old_name.?, case.path)) break file;
        } else return error.TestUnexpectedResult;
        var listed = try choosing.lines(gpa, file);
        defer listed.deinit();
        var chosen: Chosen = if (case.lines == null) try .all(gpa, listed.lines) else try .none(gpa, listed.lines);
        defer chosen.deinit(gpa);
        if (case.lines) |lines| for (lines) |i| chosen.toggle(i);
        const text = try choosing.choose(gpa, file, &chosen);
        defer gpa.free(text);
        errdefer std.debug.print("{s}", .{text});
        try git.exec(io, &.{ "reset", "-q", "--hard", "HEAD" });
        gpa.free(try git.runInput(io, &.{ "apply", "--index", "-" }, text));
        const staged = try git.run(io, &.{ "ls-files", "-s", "--", case.path });
        defer gpa.free(staged);
        if (case.want) |want| {
            try std.testing.expectEqualStrings(want[0], staged[0..6]);
            const held = try git.readFile(io, case.path);
            defer gpa.free(held);
            try std.testing.expectEqualStrings(want[1], held);
        } else try std.testing.expectEqualStrings("", staged);
        if (case.gone) |path| try expect.failure(error.FileNotFound, git.dir.access(io, path, .{}));
    }
}

test "a plain diff is taken in part as one with git's headers is" {
    const text = "--- a/f\n+++ b/f\n@@ -1,2 +0,0 @@\n-a\n-b\n";
    var parsed = try patch.parse(gpa, text, .{});
    defer parsed.deinit();
    var listed = try choosing.lines(gpa, &parsed.files[0]);
    defer listed.deinit();
    var chosen: Chosen = try .all(gpa, listed.lines);
    defer chosen.deinit(gpa);
    // Whether this deletes the file is left as open as it was.
    try expectText(text, try choosing.choose(gpa, &parsed.files[0], &chosen));
    chosen.toggle(0);
    try expectText("--- a/f\n+++ b/f\n@@ -1,2 +1,1 @@\n a\n-b\n", try choosing.choose(gpa, &parsed.files[0], &chosen));
}

test "a symbolic link's change and a submodule's is taken whole or not at all" {
    const ones: [40]u8 = @splat('1');
    const twos: [40]u8 = @splat('2');
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    // By the index alone, for a system that makes no links.
    try git.writeFile(io, "old", "old");
    try git.writeFile(io, "new", "new");
    const old = try git.line(io, &.{ "hash-object", "-w", "old" });
    defer gpa.free(old);
    const new = try git.line(io, &.{ "hash-object", "-w", "new" });
    defer gpa.free(new);
    for ([_][2][]const u8{ .{ old, &ones }, .{ new, &twos } }, 0..) |side, i| {
        const link = try gpa.print("120000,{s},link", .{side[0]});
        defer gpa.free(link);
        const sub = try gpa.print("160000,{s},sub", .{side[1]});
        defer gpa.free(sub);
        try git.exec(io, &.{ "update-index", "--add", "--cacheinfo", link, "--cacheinfo", sub });
        if (i == 0) try git.exec(io, &.{ "commit", "-q", "-m", "old" });
    }
    const staged = try git.run(io, &.{ "ls-files", "-s" });
    defer gpa.free(staged);
    const theirs = try git.run(io, &.{ "diff", "--cached", "--no-ext-diff", "--submodule=short", "HEAD" });
    defer gpa.free(theirs);
    var parsed = try patch.parse(gpa, theirs, .{});
    defer parsed.deinit();
    try expect.equal(2, parsed.files.len);
    try git.exec(io, &.{ "reset", "-q" });
    for (parsed.files) |*file| {
        errdefer std.debug.print("{s}\n", .{file.name()});
        var listed = try choosing.lines(gpa, file);
        defer listed.deinit();
        try expect.equal(2, listed.lines.len);
        for ([_]u32{ 0, 1 }) |i| {
            var one: Chosen = try .none(gpa, listed.lines);
            defer one.deinit(gpa);
            one.toggle(i);
            try expect.failure(error.NotByLines, choosing.choose(gpa, file, &one));
        }
        var none: Chosen = try .none(gpa, listed.lines);
        defer none.deinit(gpa);
        try expectText("", try choosing.choose(gpa, file, &none));
        var all: Chosen = try .all(gpa, listed.lines);
        defer all.deinit(gpa);
        const whole = try choosing.choose(gpa, file, &all);
        defer gpa.free(whole);
        gpa.free(try git.runInput(io, &.{ "apply", "--cached", "-" }, whole));
    }
    const applied = try git.run(io, &.{ "ls-files", "-s" });
    defer gpa.free(applied);
    try std.testing.expectEqualStrings(staged, applied);
}
