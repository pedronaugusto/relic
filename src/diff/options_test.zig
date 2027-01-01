//! `--ignore-blank-lines`, `-I`, `-W` and `--check` against `git diff`: the
//! patches, the counts and the report, byte for byte.

const std = @import("std");
const expect = @import("shakedown").expect;
const Allocator = std.mem.Allocator;
const Io = std.Io;

const attributes = @import("../patterns.zig").attributes;
const check = @import("check.zig");
const combined = @import("combined.zig");
const diff = @import("diff.zig");
const hash = @import("../hash/hash.zig");
const hunks = @import("hunks.zig");
const repo_mod = @import("../repo/repo.zig");
const testgit = @import("../testing/git.zig");

const testing = std.testing;
const Oid = hash.Oid;

fn commit(io: Io, r: *testgit.Repo, message: []const u8) !void {
    try r.exec(io, &.{ "add", "-A" });
    try r.exec(io, &.{ "commit", "-q", "-m", message });
}

fn treeOf(gpa: Allocator, io: Io, r: *testgit.Repo, rev: []const u8) !Oid {
    const name = try gpa.print("{s}^{{tree}}", .{rev});
    defer gpa.free(name);
    const text = try r.line(io, &.{ "rev-parse", name });
    defer gpa.free(text);
    return Oid.parse(.sha1, text);
}

/// The functions of a file with what the options look at spread over them.
const before =
    \\int first(void)
    \\{
    \\    one();
    \\    two();
    \\    three();
    \\    four();
    \\    five();
    \\    six();
    \\    seven();
    \\    eight();
    \\    return 0;
    \\}
    \\
    \\# generated 1
    \\int second(void)
    \\{
    \\    return 1;
    \\}
    \\
    \\/* the third */
    \\int third(void)
    \\{
    \\    a();
    \\    b();
    \\    c();
    \\    d();
    \\    e();
    \\    f();
    \\    return 2;
    \\}
    \\
;

const after =
    \\int first(void)
    \\{
    \\    one();
    \\
    \\    two();
    \\    three();
    \\    four();
    \\    five();
    \\    six();
    \\    seven();
    \\    eight();
    \\    return -1;
    \\}
    \\
    \\# generated 2
    \\int second(void)
    \\{
    \\    return 1;
    \\}
    \\
    \\/* the third */
    \\int third(void)
    \\{
    \\    a();
    \\    b();
    \\    c();
    \\    d();
    \\    E();
    \\    f();
    \\
    \\    return 2;
    \\}
    \\int fourth(void) { return 3; }
    \\
;

test "blank lines and matched lines start no hunk, and -W shows whole functions, as git diff writes and counts them" {
    const gpa = testing.allocator;
    const io = testing.io;
    var r = try testgit.Repo.init(gpa, io, &.{});
    defer r.deinit();
    try r.writeFile(io, "f.c", before);
    try r.writeFile(io, "blank", "a\nb\nc\nd\ne\nf\ng\nh\n");
    try r.writeFile(io, "script.py", "class A:\n    def one(self):\n        x = 1\n        return x\n\n    def two(self):\n        return 2\n");
    try r.writeFile(io, ".gitattributes", "*.py diff=python\n");
    try commit(io, &r, "before");
    try r.writeFile(io, "f.c", after);
    try r.writeFile(io, "blank", "a\n\nb\nc\nd\ne\nf\ng\n\n\nh\n");
    try r.writeFile(io, "script.py", "class A:\n    def one(self):\n        x = 1\n        return x\n\n    def two(self):\n        return 3\n");
    try commit(io, &r, "after");

    var repo = try repo_mod.Repository.open(gpa, io, r.dir, .{});
    defer repo.deinit(io);
    const db = repo.objectDatabase();
    var changes = try diff.tree(gpa, io, db, .{ .old = try treeOf(gpa, io, &r, "HEAD~1"), .new = try treeOf(gpa, io, &r, "HEAD") }, .{});
    defer changes.deinit();
    var attrs = try attributes.Attrs.init(gpa, .{});
    defer attrs.deinit();
    var generated: diff.IgnoredLines = try .init(gpa, &.{"^# generated"});
    defer generated.deinit();
    var either: diff.IgnoredLines = try .init(gpa, &.{ "^$", "return|[ab]\\(" });
    defer either.deinit();
    var two: diff.IgnoredLines = try .init(gpa, &.{ "^# generated", "return|[ab]\\(" });
    defer two.deinit();

    const Case = struct { args: []const []const u8, options: diff.Options };
    for ([_]Case{
        .{ .args = &.{"--ignore-blank-lines"}, .options = .{ .ignore_blank_lines = true } },
        .{ .args = &.{ "--ignore-blank-lines", "-U0" }, .options = .{ .ignore_blank_lines = true, .context = 0 } },
        .{ .args = &.{ "--ignore-blank-lines", "-U20" }, .options = .{ .ignore_blank_lines = true, .context = 20 } },
        .{ .args = &.{ "--ignore-blank-lines", "-w" }, .options = .{ .ignore_blank_lines = true, .ignore_all_whitespace = true } },
        .{ .args = &.{"-I^# generated"}, .options = .{ .ignored_lines = &generated } },
        .{ .args = &.{ "-I^$", "-Ireturn|[ab]\\(" }, .options = .{ .ignored_lines = &either } },
        .{ .args = &.{ "-I^# generated", "-Ireturn|[ab]\\(" }, .options = .{ .ignored_lines = &two } },
        .{ .args = &.{"-W"}, .options = .{ .function_context = true } },
        .{ .args = &.{ "-W", "-U1", "--inter-hunk-context=2" }, .options = .{ .function_context = true, .context = 1, .inter_hunk_context = 2 } },
        .{ .args = &.{ "-W", "--ignore-blank-lines", "-I^# generated" }, .options = .{ .function_context = true, .ignore_blank_lines = true, .ignored_lines = &generated } },
        .{ .args = &.{ "--word-diff", "--ignore-blank-lines", "-W" }, .options = .{ .word_diff = .plain, .ignore_blank_lines = true, .function_context = true } },
    }) |case| {
        errdefer for (case.args) |arg| std.debug.print("{s} ", .{arg});
        const inputs: diff.UnifiedInputs = .{ .db = db, .changes = changes.items, .drivers = .{ .attrs = &attrs, .work_dir = .of(r.dir), .config = repo.configuration() } };
        const patch_args = try std.mem.concat(gpa, []const u8, &.{ &.{"diff"}, case.args, &.{ "HEAD~1", "HEAD" } });
        defer gpa.free(patch_args);
        const wanted = try r.run(io, patch_args);
        defer gpa.free(wanted);
        var out: Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        try diff.unified(gpa, io, &out.writer, inputs, case.options);
        try testing.expectEqualStrings(std.mem.trimEnd(u8, wanted, "\n"), std.mem.trimEnd(u8, out.written(), "\n"));

        const count_args = try std.mem.concat(gpa, []const u8, &.{ &.{ "diff", "--numstat" }, case.args, &.{ "HEAD~1", "HEAD" } });
        defer gpa.free(count_args);
        const said = try r.run(io, count_args);
        defer gpa.free(said);
        // `-U` asks git for the patch too, an empty line before it.
        const counted, _ = std.mem.cut(u8, said, "\n\n") orelse .{ said, "" };
        const counts = try diff.numstat(gpa, io, .{ .db = db, .changes = changes.items, .drivers = inputs.drivers }, case.options);
        defer gpa.free(counts);
        out.clearRetainingCapacity();
        for (changes.items, counts) |change, n| {
            if (n.plus + n.minus != 0) try out.writer.print("{d}\t{d}\t{s}\n", .{ n.plus, n.minus, change.path() });
        }
        try testing.expectEqualStrings(std.mem.trimEnd(u8, counted, "\n"), std.mem.trimEnd(u8, out.written(), "\n"));
    }
}

test "the lines as values are the ones the patch has, and what no hunk shows stays as it was" {
    const gpa = testing.allocator;
    const io = testing.io;
    const old = "a\nb\nc\nd\ne\nf\ng\nh\n";
    const new = "a\n\nb\nc\nd\ne\nf\ng\nH\n";
    var d = try hunks.FileDiff.of(gpa, io, .{ .old = old, .new = new }, .{ .ignore_blank_lines = true });
    defer d.deinit();
    try expect.equal(1, d.hunks.len);
    try expect.equal(5, d.hunks[0].old_start);
    try expect.equal(5, d.lines.len);
    var none = try hunks.FileDiff.of(gpa, io, .{ .old = "a\nb\n", .new = "a\n\nb\n" }, .{ .ignore_blank_lines = true });
    defer none.deinit();
    try expect.equal(0, none.hunks.len);
}

test "an expression is looked for in a line and its newline, as git diff -I looks" {
    const gpa = testing.allocator;
    const io = testing.io;
    var r = try testgit.Repo.init(gpa, io, &.{});
    defer r.deinit();
    const old = "one\ntwo\n";
    for ([_][]const u8{ "one\nTWO\n", "one\nTWO", "one\n\ntwo\n" }) |new| {
        try r.writeFile(io, "old", old);
        try r.writeFile(io, "new", new);
        for ([_][]const u8{ "^$", "^", "$", "^t", "o$", "O$|o$", "^.$", "^[^a]", "[^a-zA-Z]", "x*$", "^.*$", "[[:space:]]", "^x|^$" }) |pattern| {
            errdefer std.debug.print("-I'{s}' with '{s}'\n", .{ pattern, new });
            const arg = try gpa.print("-I{s}", .{pattern});
            defer gpa.free(arg);
            // Exit 1 is git's for files that differ.
            var said = try r.capture(io, &.{ "diff", "--no-index", arg, "old", "new" });
            defer said.deinit(gpa);
            try testing.expect(said.code <= 1);
            var ignored: diff.IgnoredLines = try .init(gpa, &.{pattern});
            defer ignored.deinit();
            const counts = try diff.blobNumStat(gpa, io, old, new, .{ .ignored_lines = &ignored });
            try expect.equal(std.mem.find(u8, said.stdout, "\n@@") != null, counts.plus + counts.minus != 0);
        }
    }
}

test "an expression git refuses is refused, and a search past its budget ends the diff" {
    const gpa = testing.allocator;
    try expect.failure(error.InvalidIgnorePattern, diff.IgnoredLines.init(gpa, &.{ "ok", "(" }));
    try testing.checkAllAllocationFailures(gpa, struct {
        fn exercise(a: Allocator) !void {
            var ignored: diff.IgnoredLines = try .init(a, &.{ "^$", "(a|b)+c" });
            ignored.deinit();
        }
    }.exercise, .{});
    // One line of a kind that sends a search back over itself for ever.
    var endless: diff.IgnoredLines = try .init(gpa, &.{"(a*)*\\1b"});
    defer endless.deinit();
    const line: [1024]u8 = @splat('a');
    const options: diff.Options = .{ .ignored_lines = &endless };
    try expect.failure(error.PatternTooComplex, diff.blobNumStat(gpa, testing.io, "", &line, options));
    // It is said once: the next diff is its own.
    try expect.equal(1, (try diff.blobNumStat(gpa, testing.io, "", "c\n", options)).plus);
    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try expect.failure(error.PatternTooComplex, diff.unifiedBody(gpa, testing.io, &out.writer, .{ .old = "", .new = &line }, options));
    try expect.failure(error.PatternTooComplex, hunks.FileDiff.of(gpa, testing.io, .{ .old = "", .new = &line }, options));
}

test "a merge's combined diff overlooks blank lines where asked, as git show --cc does" {
    const gpa = testing.allocator;
    const io = testing.io;
    var r = try testgit.Repo.init(gpa, io, &.{});
    defer r.deinit();
    try r.writeFile(io, "f", "a\nb\nc\nd\ne\nf\ng\nh\n");
    try commit(io, &r, "base");
    try r.exec(io, &.{ "checkout", "-q", "-b", "side" });
    try r.writeFile(io, "f", "a\nb\nc\nd\ne\nf\ng\nH\n");
    try commit(io, &r, "side");
    try r.exec(io, &.{ "checkout", "-q", "-" });
    try r.writeFile(io, "f", "A\nb\nc\nd\ne\nf\ng\nh\n");
    try commit(io, &r, "ours");
    try r.exec(io, &.{ "merge", "-q", "--no-commit", "side" });
    try r.writeFile(io, "f", "A\nb\n\nc\nd\nE\nf\ng\nH\n");
    try commit(io, &r, "merge");
    var repo = try repo_mod.Repository.open(gpa, io, r.dir, .{});
    defer repo.deinit(io);
    const db = repo.objectDatabase();
    const parents = [_]Oid{ try treeOf(gpa, io, &r, "HEAD^1"), try treeOf(gpa, io, &r, "HEAD^2") };
    var paths = try combined.paths(gpa, io, db, .{ .result = try treeOf(gpa, io, &r, "HEAD"), .parents = &parents }, .{});
    defer paths.deinit();
    for ([_]bool{ false, true }) |ignore_blank_lines| {
        const flag = if (ignore_blank_lines) "--ignore-blank-lines" else "--no-color";
        const wanted = try r.run(io, &.{ "show", "--format=", "--cc", flag, "HEAD" });
        defer gpa.free(wanted);
        var out: Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        try combined.write(gpa, io, &out.writer, .{ .db = db, .paths = paths.items }, .{ .diff = .{ .ignore_blank_lines = ignore_blank_lines } });
        try testing.expectEqualStrings(std.mem.trim(u8, wanted, "\n"), std.mem.trim(u8, out.written(), "\n"));
    }
}

test "what a change should not bring in is found and written as git diff --check writes it" {
    const gpa = testing.allocator;
    const io = testing.io;
    var r = try testgit.Repo.init(gpa, io, &.{});
    defer r.deinit();
    try r.writeFile(io, "f", "a \nb\nc\nd\ne\n");
    try r.writeFile(io, "gone", "a \n");
    try r.writeFile(io, "end", "a\n\n");
    try r.writeFile(io, "last", "a");
    try commit(io, &r, "before");
    try r.writeFile(io, "f", "a \nb \n \tc\n<<<<<<< x\n=======\n>>>>>>> \nd\ne\n\n\n");
    try r.exec(io, &.{ "rm", "-q", "gone" });
    try r.writeFile(io, "end", "a\n\nb\n\n");
    try r.writeFile(io, "last", "a \nb ");
    try r.writeFile(io, "binary", "a \x00 \n");
    try r.writeFile(io, "dir/new", "        x\n\ty\n");
    try r.writeFile(io, "off.dat", "a \n");
    try r.writeFile(io, "short", "===\n====\n=======\n");
    try r.writeFile(io, ".gitattributes", "*.dat -whitespace\ndir/* whitespace=indent-with-non-tab,incomplete-line\nlast whitespace=blank-at-eol,incomplete-line\nshort conflict-marker-size=3\n");
    try commit(io, &r, "after");

    var repo = try repo_mod.Repository.open(gpa, io, r.dir, .{});
    defer repo.deinit(io);
    const db = repo.objectDatabase();
    var changes = try diff.tree(gpa, io, db, .{ .old = try treeOf(gpa, io, &r, "HEAD~1"), .new = try treeOf(gpa, io, &r, "HEAD") }, .{});
    defer changes.deinit();
    var attrs = try attributes.Attrs.init(gpa, .{});
    defer attrs.deinit();
    var report = try check.files(gpa, io, .{ .db = db, .changes = changes.items }, .{ .whitespace = .{ .attrs = &attrs, .work_dir = .of(r.dir) } });
    defer report.deinit();

    const default_colors: diff.Colors = .{};
    for ([_]?*const diff.Colors{ null, &default_colors }) |colors| {
        // The command ends in 2 where there is something to say.
        const said = try testgit.run(gpa, io, .{
            .argv = &.{ testgit.program(), "diff", "--check", if (colors == null) "--color=never" else "--color=always", "HEAD~1", "HEAD" },
            .cwd = .{ .dir = r.dir },
            .environ_map = &r.isolated.?,
        });
        defer gpa.free(said.stdout);
        defer gpa.free(said.stderr);
        try testgit.expectEnd(said.term, said.stderr, &.{2});
        var out: Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        try report.write(gpa, &out.writer, .{ .colors = colors });
        try testing.expectEqualStrings(said.stdout, out.written());
    }
    const first = report.problems[0];
    try testing.expectEqualStrings("dir/new", first.path);
    try testing.expect(first.kind.whitespace.indent_with_non_tab and !first.kind.whitespace.blank_at_eol);

    // Files the database does not hold are read from memory.
    var contents: std.AutoHashMapUnmanaged(Oid, []const u8) = .empty;
    defer contents.deinit(gpa);
    const bytes = "clean\ndirty \n";
    const oid = hash.Hasher.object(.sha1, "blob", bytes);
    try contents.put(gpa, oid, bytes);
    var held = try check.files(gpa, io, .{
        .db = db,
        .changes = &.{.{ .status = .added, .old = null, .new = .{ .path = "dir/x", .mode = .file, .oid = oid } }},
        .contents = &contents,
    }, .{});
    defer held.deinit();
    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try held.write(gpa, &out.writer, .{ .relative_to = "dir/" });
    try testing.expectEqualStrings("x:2: trailing whitespace.\n+dirty \n", out.written());
}
