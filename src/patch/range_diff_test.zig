//! `range_diff` against `git range-diff`: the same ranges, the same options,
//! the same bytes.

const std = @import("std");
const expect = @import("../testing/expect.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const range_diff = @import("range_diff.zig");
const hash = @import("../hash/hash.zig");
const repo_mod = @import("../repo/repo.zig");
const testgit = @import("../testing/git.zig");
const repeat = @import("shakedown").corpus.repeat;

const Repository = repo_mod.Repository;
const Oid = hash.Oid;

fn oidOf(gpa: Allocator, io: Io, git: *testgit.Repo, rev: []const u8) !Oid {
    const text = try git.line(io, &.{ "rev-parse", rev });
    defer gpa.free(text);
    return Oid.parse(.sha1, text);
}

fn range(gpa: Allocator, io: Io, git: *testgit.Repo, base: []const u8, tip: []const u8) !range_diff.Range {
    return .{ .base = try oidOf(gpa, io, git, base), .tip = try oidOf(gpa, io, git, tip) };
}

/// `git range-diff <args>` and `write` with `options`, byte for byte.
fn compare(gpa: Allocator, io: Io, git: *testgit.Repo, args: []const []const u8, old: range_diff.Range, new: range_diff.Range, options: range_diff.Options) !void {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(gpa);
    try argv.appendSlice(gpa, &.{ "range-diff", if (options.colors == null) "--no-color" else "--color=always" });
    try argv.appendSlice(gpa, args);
    const theirs = try git.run(io, argv.items);
    defer gpa.free(theirs);
    var repo = try Repository.open(gpa, io, git.dir, .{});
    defer repo.deinit(io);
    var ours: Io.Writer.Allocating = .init(gpa);
    defer ours.deinit();
    try range_diff.write(gpa, io, &ours.writer, .{ .repo = &repo, .old = old, .new = new }, options);
    std.testing.expectEqualStrings(theirs, ours.written()) catch |err| {
        for (args) |arg| std.debug.print("{s} ", .{arg});
        std.debug.print(": range-diff differs\n", .{});
        return err;
    };
}

/// Linear series for one `git fast-import`: each commit writes one file
/// over its parent's tree, as the fixture's identity at the fixture's date,
/// its message as `git commit -m` stores it. The commits `commitAll` would
/// make, a process of git's for all of them rather than two each.
const Series = struct {
    gpa: Allocator,
    stream: std.ArrayList(u8) = .empty,

    fn deinit(s: *Series) void {
        s.stream.deinit(s.gpa);
    }

    /// A commit on `ref`, from `from` when the branch starts there, writing
    /// `content` to `path`.
    fn commit(s: *Series, ref: []const u8, from: ?[]const u8, path: []const u8, content: []const u8, message: []const u8) !void {
        const who = "Fixture <fixture@example.com> 1700000000 +0000";
        try s.stream.print(s.gpa, "commit refs/heads/{s}\nauthor {s}\ncommitter {s}\ndata {d}\n{s}\n\n", .{ ref, who, who, message.len + 1, message });
        if (from) |base| try s.stream.print(s.gpa, "from {s}\n", .{base});
        try s.stream.print(s.gpa, "M 100644 inline {s}\ndata {d}\n{s}\n", .{ path, content.len, content });
    }

    /// A lightweight tag, as `git tag <name>` makes one, on `ref`'s tip.
    fn tag(s: *Series, name: []const u8, ref: []const u8) !void {
        try s.stream.print(s.gpa, "reset refs/tags/{s}\nfrom refs/heads/{s}\n\n", .{ name, ref });
    }

    fn import(s: *Series, io: Io, git: *testgit.Repo) !void {
        try s.stream.appendSlice(s.gpa, "done\n");
        const said = try git.runInput(io, &.{ "fast-import", "--quiet", "--done" }, s.stream.items);
        git.gpa.free(said);
    }
};

fn commitAll(io: Io, git: *testgit.Repo, message: []const u8) !void {
    try git.exec(io, &.{ "add", "-A" });
    try git.exec(io, &.{ "commit", "-q", "--allow-empty", "-m", message });
}

/// A base and two series grown from it: a commit kept as it was, one
/// changed, one dropped and one added, a rename, a mode change, a deletion,
/// a binary file, a message with tabs and trailing whitespace, a second
/// author the mailmap renames, and an empty commit.
fn buildSeries(io: Io, git: *testgit.Repo) !void {
    try git.writeFile(io, "a.c", "int main(void)\n{\n\treturn 0;\n}\n\nstatic int helper(int x)\n{\n\treturn x + 1;\n}\n");
    try git.writeFile(io, "old name.txt", "this file is renamed later\nwith enough lines\nto be found\nas a rename\n");
    try git.writeFile(io, "run.sh", "#!/bin/sh\necho run\n");
    try git.writeFile(io, "gone.txt", "to be deleted\n");
    try git.writeFile(io, ".mailmap", "Proper Name <proper@example.com> <other@example.com>\n");
    try commitAll(io, git, "base");
    try git.exec(io, &.{ "tag", "base" });

    try git.exec(io, &.{ "checkout", "-q", "-b", "old" });
    try git.writeFile(io, "a.c", "int main(void)\n{\n\treturn 1;\n}\n\nstatic int helper(int x)\n{\n\treturn x + 1;\n}\n");
    try git.exec(io, &.{ "add", "-A" });
    try git.exec(io, &.{ "commit", "-q", "--cleanup=verbatim", "-m", "\n\nReturn one\n\nBecause\tzero was\twrong.   \n\n\n" });
    try git.writeFile(io, "b.txt", "x\ty\n");
    try commitAll(io, git, "Add b");
    try git.exec(io, &.{ "mv", "old name.txt", "new name.txt" });
    try git.exec(io, &.{ "update-index", "--chmod=+x", "run.sh" });
    try git.dir.deleteFile(io, "gone.txt");
    try commitAll(io, git, "Rename, chmod and delete");
    try git.writeFile(io, "blob.bin", "\x00\x01\x02binary\n");
    try commitAll(io, git, "Add a binary file");
    try git.exec(io, &.{ "-c", "user.name=Other", "-c", "user.email=other@example.com", "commit", "-q", "--allow-empty", "-m", "Empty, from someone the mailmap renames" });
    try git.writeFile(io, "a.c", "int main(void)\n{\n\treturn 1;\n}\n\nstatic int helper(int x)\n{\n\treturn x + 2;\n}\n");
    try commitAll(io, git, "Dropped later");

    try git.exec(io, &.{ "checkout", "-q", "-b", "new", "base" });
    try git.writeFile(io, "a.c", "int main(void)\n{\n\treturn 1;\n}\n\nstatic int helper(int x)\n{\n\treturn x + 1;\n}\n");
    try commitAll(io, git, "Return one\n\nBecause\tzero was\twrong.\n\tAn indented line, caf\xc3\xa9\tand a tab after it.\n");
    try git.writeFile(io, "b.txt", "x\tz\nsecond line\n");
    try commitAll(io, git, "Add b, with a second line");
    try git.exec(io, &.{ "mv", "old name.txt", "new name.txt" });
    try git.exec(io, &.{ "update-index", "--chmod=+x", "run.sh" });
    try git.dir.deleteFile(io, "gone.txt");
    try commitAll(io, git, "Rename, chmod and delete");
    try git.writeFile(io, "blob.bin", "\x00\x01\x02binary, changed\n");
    try commitAll(io, git, "Add a binary file");
    try git.exec(io, &.{ "-c", "user.name=Other", "-c", "user.email=other@example.com", "commit", "-q", "--allow-empty", "-m", "Empty, from someone the mailmap renames" });
    try git.writeFile(io, "c.txt", "a new commit\n");
    try commitAll(io, git, "Added later");
}

test "two series are paired and their differences written as git range-diff writes them" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    try buildSeries(io, &git);
    const old = try range(gpa, io, &git, "base", "old");
    const new = try range(gpa, io, &git, "base", "new");

    try compare(gpa, io, &git, &.{ "base", "old", "new" }, old, new, .{});
    try compare(gpa, io, &git, &.{ "base..old", "base..new" }, old, new, .{});
    try compare(gpa, io, &git, &.{"old...new"}, try range(gpa, io, &git, "new", "old"), try range(gpa, io, &git, "old", "new"), .{});
    try compare(gpa, io, &git, &.{ "--creation-factor=200", "base", "old", "new" }, old, new, .{ .creation_factor = 200 });
    try compare(gpa, io, &git, &.{ "--creation-factor=0", "base", "old", "new" }, old, new, .{ .creation_factor = 0 });
    try compare(gpa, io, &git, &.{ "--left-only", "base", "old", "new" }, old, new, .{ .left_only = true });
    try compare(gpa, io, &git, &.{ "--right-only", "base", "old", "new" }, old, new, .{ .right_only = true });
    try compare(gpa, io, &git, &.{ "-s", "base", "old", "new" }, old, new, .{ .patch = false });
    try compare(gpa, io, &git, &.{ "-U1", "base", "old", "new" }, old, new, .{ .diff = .{ .context = 1 } });
    try compare(gpa, io, &git, &.{ "base", "new", "old" }, new, old, .{});
    try compare(gpa, io, &git, &.{ "base", "old", "old" }, old, old, .{});

    // notes are part of a patch unless asked otherwise
    try git.exec(io, &.{ "notes", "add", "-m", "A note on the old one.\n\nWith a second paragraph.", "old~5" });
    try git.exec(io, &.{ "notes", "add", "-m", "A note on the new one.", "new~5" });
    try compare(gpa, io, &git, &.{ "base", "old", "new" }, old, new, .{});
    try compare(gpa, io, &git, &.{ "--no-notes", "base", "old", "new" }, old, new, .{ .notes = false });

    // diff.context reaches both the patches and their diff
    try git.setConfig(io, "diff.context", "1");
    try compare(gpa, io, &git, &.{ "base", "old", "new" }, old, new, .{});
}

test "patches alike are paired as git's hash map pairs them, and a large series as its solver does" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    var series: Series = .{ .gpa = gpa };
    defer series.deinit();
    try series.commit("main", null, "f.txt", "one\n", "base");
    try series.tag("base", "main");
    // the same diff three times on each side, with different messages
    for ([_][]const u8{ "old", "new" }) |side| {
        for (0..3) |k| {
            const add = try gpa.print("{s}: add {d}", .{ side, k });
            defer gpa.free(add);
            try series.commit(side, if (k == 0) "refs/tags/base" else null, "f.txt", "one\ntwo\n", add);
            const remove = try gpa.print("{s}: remove {d}", .{ side, k });
            defer gpa.free(remove);
            try series.commit(side, null, "f.txt", "one\n", remove);
        }
    }
    // past the hash map's first size, and through its resizes back down
    for ([_]struct { []const u8, usize }{ .{ "long", 60 }, .{ "long2", 58 } }) |branch| {
        for (0..branch[1]) |k| {
            const message = try gpa.print("{s} {d}", .{ branch[0], k });
            defer gpa.free(message);
            try series.commit(branch[0], if (k == 0) "refs/tags/base" else null, "f.txt", if (k % 2 == 0) "one\ntwo\n" else "one\n", message);
        }
    }
    try series.import(io, &git);
    try compare(gpa, io, &git, &.{ "base", "old", "new" }, try range(gpa, io, &git, "base", "old"), try range(gpa, io, &git, "base", "new"), .{});
    try compare(gpa, io, &git, &.{ "-s", "base", "long", "long2" }, try range(gpa, io, &git, "base", "long"), try range(gpa, io, &git, "base", "long2"), .{ .patch = false });
}

test "the commit a shallow repository ends at is paired by its whole tree, as git range-diff shows a root commit" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    for ([_][]const u8{ "one", "two", "three" }) |name| {
        try git.writeFile(io, name, name);
        try commitAll(io, &git, name);
    }
    try git.exec(io, &.{ "branch", "series" });
    try git.exec(io, &.{ "checkout", "-q", "--orphan", "other" });
    try commitAll(io, &git, "another history");
    const boundary = try git.run(io, &.{ "rev-parse", "series~1" });
    defer gpa.free(boundary);
    try git.writeFile(io, ".git/shallow", boundary);
    const whole = try range(gpa, io, &git, "other", "series");
    const last = try range(gpa, io, &git, "series~1", "series");
    try compare(gpa, io, &git, &.{ "other..series", "series~1..series" }, whole, last, .{});
    try compare(gpa, io, &git, &.{ "--creation-factor=200", "other..series", "series..other" }, whole, try range(gpa, io, &git, "series", "other"), .{ .creation_factor = 200 });
}

/// Two random series from one base: each commit of the old one writes a
/// file of its own, and the new one keeps it, changes a line of it or of
/// its message, drops it, or moves it, with commits of its own between.
fn randomSeries(gpa: Allocator, io: Io, git: *testgit.Repo, random: std.Random) !void {
    var series: Series = .{ .gpa = gpa };
    defer series.deinit();
    try series.commit("main", null, "base.txt", "base\n", "base");
    try series.tag("base", "main");
    const count = 3 + random.uintLessThan(usize, 10);
    const Plan = struct { file: usize, lines: [12]u8, edit: u8, keep: bool };
    var plans: std.ArrayList(Plan) = .empty;
    defer plans.deinit(gpa);
    for (0..count) |k| {
        var p: Plan = .{ .file = k, .lines = undefined, .edit = random.uintLessThan(u8, 6), .keep = random.uintLessThan(u8, 5) != 0 };
        for (&p.lines) |*l| l.* = 'a' + random.uintLessThan(u8, 26);
        try plans.append(gpa, p);
    }
    for (plans.items, 0..) |p, k| try writePlanned(gpa, &series, "old", k == 0, p.file, &p.lines, null, "change");
    random.shuffle(Plan, plans.items[0 .. plans.items.len / 2]);
    var started = false;
    for (plans.items, 0..) |p, k| {
        if (random.uintLessThan(u8, 4) == 0) {
            var lines: [12]u8 = undefined;
            for (&lines) |*l| l.* = 'a' + random.uintLessThan(u8, 26);
            try writePlanned(gpa, &series, "new", !started, 100 + k, &lines, null, "inserted");
            started = true;
        }
        if (!p.keep) continue;
        switch (p.edit) {
            0 => try writePlanned(gpa, &series, "new", !started, p.file, &p.lines, random.uintLessThan(usize, 12), "change"),
            1 => try writePlanned(gpa, &series, "new", !started, p.file, &p.lines, null, "reworded"),
            else => try writePlanned(gpa, &series, "new", !started, p.file, &p.lines, null, "change"),
        }
        started = true;
    }
    // A series that kept nothing is its base, as the branch `checkout -b`
    // made there was.
    if (!started) try series.stream.appendSlice(gpa, "reset refs/heads/new\nfrom refs/tags/base\n\n");
    try series.import(io, git);
}

/// The commit of a series' file `file` on `ref`, from the base when it is
/// the branch's first.
fn writePlanned(gpa: Allocator, series: *Series, ref: []const u8, first: bool, file: usize, lines: []const u8, changed: ?usize, word: []const u8) !void {
    var content: std.ArrayList(u8) = .empty;
    defer content.deinit(gpa);
    for (lines, 0..) |l, k| {
        try content.appendNTimes(gpa, l, 3);
        if (changed == k) try content.appendSlice(gpa, " changed");
        try content.append(gpa, '\n');
    }
    const name = try gpa.print("f{d}.txt", .{file});
    defer gpa.free(name);
    const message = try gpa.print("{s} {d}", .{ word, file });
    defer gpa.free(message);
    try series.commit(ref, if (first) "refs/tags/base" else null, name, content.items, message);
}

const random_seeds = testgit.corpusCases(12);

test "random series are paired as git pairs them" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    for (0..random_seeds) |seed| {
        var git = try testgit.Repo.init(gpa, io, &.{});
        defer git.deinit();
        var prng: std.Random.DefaultPrng = .init(seed);
        try randomSeries(gpa, io, &git, prng.random());
        const old = try range(gpa, io, &git, "base", "old");
        const new = try range(gpa, io, &git, "base", "new");
        try compare(gpa, io, &git, &.{ "base", "old", "new" }, old, new, .{});
        try compare(gpa, io, &git, &.{ "--creation-factor=100", "-s", "base", "old", "new" }, old, new, .{ .creation_factor = 100, .patch = false });
    }
}

test "a creation factor of any size pairs patches that share nothing" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    var series: Series = .{ .gpa = gpa };
    defer series.deinit();
    try series.commit("base", null, "a", "a\n", "base");
    try series.commit("old", "refs/heads/base", "a", repeat("one\n", 60), "old");
    try series.commit("new", "refs/heads/base", "a", repeat("two\n", 60), "new");
    try series.import(io, &git);
    const old = try range(gpa, io, &git, "base", "old");
    const new = try range(gpa, io, &git, "base", "new");
    // git's `int` holds this one, and pairs them.
    try compare(gpa, io, &git, &.{ "--creation-factor=99999", "base..old", "base..new" }, old, new, .{ .creation_factor = 99999 });

    const most = try written(gpa, io, &git, old, new, .{ .creation_factor = 99999 });
    defer gpa.free(most);
    const any = try written(gpa, io, &git, old, new, .{ .creation_factor = std.math.maxInt(u32) });
    defer gpa.free(any);
    try std.testing.expectEqualStrings(most, any);
}

/// What `write` writes; the caller's.
fn written(gpa: Allocator, io: Io, git: *testgit.Repo, old: range_diff.Range, new: range_diff.Range, options: range_diff.Options) ![]u8 {
    var repo = try Repository.open(gpa, io, git.dir, .{});
    defer repo.deinit(io);
    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try range_diff.write(gpa, io, &out.writer, .{ .repo = &repo, .old = old, .new = new }, options);
    return out.toOwnedSlice();
}

test "a cost matrix past the limit is refused, as git refuses it" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    try buildSeries(io, &git);
    var repo = try Repository.open(gpa, io, git.dir, .{});
    defer repo.deinit(io);
    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    const old = try range(gpa, io, &git, "base", "old");
    const new = try range(gpa, io, &git, "base", "new");
    try expect.failure(error.RangeDiffTooLarge, range_diff.write(gpa, io, &out.writer, .{ .repo = &repo, .old = old, .new = new }, .{ .max_memory = .fromRaw(100) }));
    try expect.failure(error.LeftAndRightOnly, range_diff.write(gpa, io, &out.writer, .{ .repo = &repo, .old = old, .new = new }, .{ .left_only = true, .right_only = true }));
}

test "a malformed log.showroot or log.mailmap is refused, as git dies on it, where the default was taken" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    try buildSeries(io, &git);
    const old = try range(gpa, io, &git, "base", "old");
    const new = try range(gpa, io, &git, "base", "new");
    for ([_][]const u8{ "log.showroot", "log.mailmap" }) |key| {
        try git.setConfig(io, key, "maybe");
        var c = try git.capture(io, &.{ "range-diff", "--no-color", "base..old", "base..new" });
        defer c.deinit(gpa);
        try std.testing.expect(c.code != 0);
        var repo = try Repository.open(gpa, io, git.dir, .{});
        defer repo.deinit(io);
        var out: Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        expect.failure(error.NotABoolean, range_diff.write(gpa, io, &out.writer, .{ .repo = &repo, .old = old, .new = new }, .{})) catch |err| {
            std.debug.print("{s} = maybe\n", .{key});
            return err;
        };
        try git.exec(io, &.{ "config", "--unset", key });
    }
}

test "a range-diff in colour is git's, in dual colour and without, under color.diff.<slot>" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    try buildSeries(io, &git);
    // whitespace errors in the patches and in the diff between them
    try git.exec(io, &.{ "checkout", "-q", "old" });
    try git.writeFile(io, "ws.txt", "trailing   \n\tmixed \tindent\n");
    try commitAll(io, &git, "Whitespace");
    try git.exec(io, &.{ "checkout", "-q", "new" });
    try git.writeFile(io, "ws.txt", "trailing \n    \tmixed\n\n");
    try commitAll(io, &git, "Whitespace");
    const old = try range(gpa, io, &git, "base", "old");
    const new = try range(gpa, io, &git, "base", "new");
    const diff = @import("../diff/diff.zig");
    const color = @import("../config/color.zig");
    const settings = [_][]const []const u8{
        &.{},
        &.{ "color.diff.oldBold=blue", "color.diff.newBold=#00ff00 ul", "color.diff.contextBold=italic", "color.diff.oldDimmed=dim red", "color.diff.newDimmed=normal", "color.diff.contextDimmed=strike", "color.diff.frag=magenta", "color.diff.commit=cyan bold", "color.diff.func=yellow", "color.diff.context=dim" },
        &.{ "color.diff.whitespace=blue reverse", "diff.wsErrorHighlight=all", "color.diff.old=normal" },
    };
    for (settings) |set| {
        for (set) |text| {
            const eq = std.mem.findScalar(u8, text, '=').?;
            try git.setConfig(io, text[0..eq], text[eq + 1 ..]);
        }
        var repo = try Repository.open(gpa, io, git.dir, .{});
        defer repo.deinit(io);
        const colors = (try diff.Colors.configured(repo.configuration(), color.Output.always)).?;
        const diff_options = try diff.configured(repo.configuration(), .{});
        try compare(gpa, io, &git, &.{ "base", "old", "new" }, old, new, .{ .colors = &colors, .diff = diff_options });
        try compare(gpa, io, &git, &.{ "--no-dual-color", "base", "old", "new" }, old, new, .{ .colors = &colors, .dual_color = false, .diff = diff_options });
        try compare(gpa, io, &git, &.{ "--left-only", "base", "old", "new" }, old, new, .{ .colors = &colors, .left_only = true, .diff = diff_options });
        for (set) |text| try git.exec(io, &.{ "config", "--unset", text[0..std.mem.findScalar(u8, text, '=').?] });
    }
}
