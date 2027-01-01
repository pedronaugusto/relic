//! `worktree.partial` against `git add -p`, `git reset -p` and `git checkout
//! -p`: git asked in one copy of a repository, its questions answered, and
//! the same hunks taken here in the other.

const std = @import("std");
const builtin = @import("builtin");
const expect = @import("shakedown").expect;
const airlock_testing = @import("airlock.testing");
const Io = std.Io;

const testgit = @import("git.zig");
const history = @import("history.zig");
const partial = @import("../worktree/partial.zig");
const hunks = @import("../diff/hunks.zig");
const Repository = @import("../repo/repo.zig").Repository;
const Grants = @import("../repo/grants.zig").Grants;
const suite = @import("helpers.zig");

const Chosen = hunks.Chosen;
const Pair = history.Pair;
const gpa = std.testing.allocator;
const io = std.testing.io;

fn lines(comptime changed: []const u32, comptime ending: []const u8) []const u8 {
    return comptime text: {
        @setEvalBranchQuota(100_000);
        var out: []const u8 = "";
        for (1..31) |i| {
            const mark = if (std.mem.findScalar(u32, changed, i) != null) " changed" else "";
            out = out ++ std.fmt.comptimePrint("line {d}{s}{s}", .{ i, mark, ending });
        }
        break :text out;
    };
}

const before = lines(&.{}, "\n");
/// Two hunks from `before`.
const after = lines(&.{ 3, 25 }, "\n");

fn script(_: Io, repo: *testgit.Repo) anyerror!void {
    try repo.writeFile(io, "f", before);
    try repo.writeFile(io, "d/g", before);
    try repo.exec(io, &.{ "add", "-A" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "one" });
}

/// What a case does to both copies first.
const Setup = enum {
    changed,
    staged,
    intent,
    intent_empty,
    deleted,
    added,
    removed,
    runnable,
    crlf,
    /// `crlf`, by a `.gitattributes` only the index has.
    crlf_by_index,

    fn run(setup: Setup, repo: *testgit.Repo) !void {
        switch (setup) {
            .changed => try repo.writeFile(io, "f", after),
            .staged => {
                try repo.writeFile(io, "f", after);
                try repo.exec(io, &.{ "add", "f" });
            },
            .intent => {
                try repo.writeFile(io, "f", "a\nb\n");
                try repo.exec(io, &.{ "rm", "-q", "--cached", "f" });
                try repo.exec(io, &.{ "commit", "-q", "-m", "without" });
                try repo.exec(io, &.{ "add", "-N", "f" });
            },
            .intent_empty => {
                try repo.exec(io, &.{ "rm", "-q", "f" });
                try repo.exec(io, &.{ "commit", "-q", "-m", "without" });
                try repo.writeFile(io, "f", "");
                try repo.exec(io, &.{ "add", "-N", "f" });
            },
            .deleted => try repo.dir.deleteFile(io, "f"),
            .added => {
                try repo.exec(io, &.{ "rm", "-q", "f" });
                try repo.exec(io, &.{ "commit", "-q", "-m", "without" });
                try repo.writeFile(io, "f", "a\nb\n");
                try repo.exec(io, &.{ "add", "f" });
            },
            .removed => try repo.exec(io, &.{ "rm", "-q", "--cached", "f" }),
            .runnable => {
                try repo.writeFile(io, "f", after);
                if (Io.File.Permissions.has_executable_bit) try repo.dir.setFilePermissions(io, "f", .fromMode(0o755), .{});
            },
            .crlf, .crlf_by_index => {
                try repo.writeFile(io, ".gitattributes", "f text eol=crlf\n");
                if (setup == .crlf_by_index) {
                    try repo.exec(io, &.{ "add", ".gitattributes" });
                    try repo.dir.deleteFile(io, ".gitattributes");
                }
                try repo.writeFile(io, "f", lines(&.{ 3, 25 }, "\r\n"));
            },
        }
    }
};

const Verb = enum { stage, unstage, discard };

const Case = struct {
    setup: Setup,
    verb: Verb,
    /// What git is told, a line for each question.
    answers: []const u8,
    /// The hunks that takes, `null` for the whole change.
    takes: ?[]const usize,
    mode: bool = false,
    file: bool = false,
};

fn take(p: *partial.Partial, repo: *Repository, verb: Verb, choice: partial.Choice) !void {
    return switch (verb) {
        .stage => partial.stage(p, io, repo, choice, .{ .grants = .none }),
        .unstage => partial.unstage(p, io, repo, choice),
        .discard => partial.discard(p, io, repo, choice, .{ .grants = .none }),
    };
}

fn read(repo: *Repository, path: []const u8, which: partial.Which) !partial.Partial {
    return partial.read(gpa, io, repo, .{ .path = path, .which = which }, .{ .grants = .none });
}

fn expectSame(pair: *Pair) !void {
    for ([_][]const []const u8{ &.{ "ls-files", "-s", "-t" }, &.{ "status", "--porcelain=v2" }, &.{"diff"} }) |args| {
        const theirs = try pair.git.run(io, args);
        defer gpa.free(theirs);
        const ours = try pair.ours.run(io, args);
        defer gpa.free(ours);
        try std.testing.expectEqualStrings(theirs, ours);
    }
    const theirs = try pair.git.readOptional(io, "f");
    defer if (theirs) |bytes| gpa.free(bytes);
    const ours = try pair.ours.readOptional(io, "f");
    defer if (ours) |bytes| gpa.free(bytes);
    try std.testing.expectEqual(theirs == null, ours == null);
    if (theirs) |bytes| try std.testing.expectEqualStrings(bytes, ours.?);
}

test "hunks staged, unstaged and discarded as git add, reset and checkout do with -p" {
    const cases = [_]Case{
        .{ .setup = .changed, .verb = .stage, .answers = "y\nn\n", .takes = &.{0} },
        .{ .setup = .changed, .verb = .stage, .answers = "n\ny\n", .takes = &.{1} },
        .{ .setup = .changed, .verb = .stage, .answers = "y\ny\n", .takes = &.{ 0, 1 } },
        .{ .setup = .changed, .verb = .stage, .answers = "y\ny\n", .takes = null },
        .{ .setup = .changed, .verb = .stage, .answers = "n\nn\n", .takes = &.{} },
        .{ .setup = .changed, .verb = .discard, .answers = "n\ny\n", .takes = &.{1} },
        .{ .setup = .changed, .verb = .discard, .answers = "y\ny\n", .takes = null },
        .{ .setup = .staged, .verb = .unstage, .answers = "y\nn\n", .takes = &.{0} },
        .{ .setup = .staged, .verb = .unstage, .answers = "y\ny\n", .takes = null },
        .{ .setup = .intent, .verb = .stage, .answers = "y\n", .takes = &.{0} },
        .{ .setup = .intent_empty, .verb = .stage, .answers = "y\n", .takes = &.{}, .file = true },
        .{ .setup = .deleted, .verb = .stage, .answers = "y\n", .takes = &.{0}, .file = true },
        .{ .setup = .deleted, .verb = .discard, .answers = "y\n", .takes = &.{0} },
        .{ .setup = .added, .verb = .unstage, .answers = "y\n", .takes = &.{0}, .file = true },
        .{ .setup = .removed, .verb = .unstage, .answers = "y\n", .takes = null },
        .{ .setup = .crlf, .verb = .stage, .answers = "y\nn\n", .takes = &.{0} },
        // Not discarded: git's `checkout -p` applies its patch with no index
        // at hand, and stops.
        .{ .setup = .crlf_by_index, .verb = .stage, .answers = "y\nn\n", .takes = &.{0} },
        .{ .setup = .crlf, .verb = .discard, .answers = "y\nn\n", .takes = &.{0} },
        // git asks after the mode first.
        .{ .setup = .runnable, .verb = .stage, .answers = "y\nn\nn\n", .takes = &.{}, .mode = true },
        .{ .setup = .runnable, .verb = .stage, .answers = "n\ny\nn\n", .takes = &.{0} },
        .{ .setup = .runnable, .verb = .discard, .answers = "y\nn\nn\n", .takes = &.{}, .mode = true },
        .{ .setup = .runnable, .verb = .discard, .answers = "n\nn\ny\n", .takes = &.{1} },
    };
    for (cases, 0..) |case, i| {
        if (case.setup == .runnable and !Io.File.Permissions.has_executable_bit) continue;
        errdefer std.debug.print("case {d}: {t} {t}\n", .{ i, case.verb, case.setup });
        var pair: Pair = undefined;
        try Pair.init(gpa, io, &pair, .files, script);
        defer pair.deinit();
        try case.setup.run(&pair.git);
        try case.setup.run(&pair.ours);
        const command = switch (case.verb) {
            .stage => "add",
            .unstage => "reset",
            .discard => "checkout",
        };
        gpa.free(try pair.git.runInput(io, &.{ command, "-p", "--", "f" }, case.answers));

        var repo = try pair.open(io);
        defer repo.deinit(io);
        var p = try read(&repo, "f", if (case.verb == .unstage) .staged else .unstaged);
        defer p.deinit();
        var chosen: Chosen = try .none(gpa, p.diff.lines);
        defer chosen.deinit(gpa);
        const choice: partial.Choice = if (case.takes) |takes| choice: {
            for (takes) |at| chosen.addHunk(p.diff.hunks[at]);
            break :choice .{ .part = .{ .lines = &chosen, .mode = case.mode, .file = case.file } };
        } else .whole;
        try take(&p, &repo, case.verb, choice);
        try expectSame(&pair);
    }
}

/// The text staged for `f`.
fn stagedText(repo: *testgit.Repo) ![]u8 {
    return repo.run(io, &.{ "cat-file", "blob", ":f" });
}

test "single lines are staged and unstaged, and the rest stays where it was" {
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    try script(io, &git);
    try git.writeFile(io, "f", after);
    var repo: Repository = try .open(gpa, io, git.dir, .{});
    defer repo.deinit(io);
    {
        var p = try read(&repo, "f", .unstaged);
        defer p.deinit();
        var chosen: Chosen = try .none(gpa, p.diff.lines);
        defer chosen.deinit(gpa);
        for (p.diff.lines, 0..) |line, i| if (line.kind == .added and line.new == 3) chosen.toggle(@intCast(i));
        try partial.stage(&p, io, &repo, .{ .part = .{ .lines = &chosen } }, .{ .grants = .none });
        // What was read is old now.
        try expect.failure(error.Changed, partial.stage(&p, io, &repo, .whole, .{ .grants = .none }));
        try expect.failure(error.Changed, partial.discard(&p, io, &repo, .whole, .{ .grants = .none }));
    }
    const staged = try stagedText(&git);
    defer gpa.free(staged);
    // The line it replaces was not chosen, and stays before it.
    try std.testing.expect(std.mem.find(u8, staged, "line 2\nline 3\nline 3 changed\nline 4\n") != null);
    try std.testing.expect(std.mem.find(u8, staged, "line 25 changed") == null);
    const held = try git.readFile(io, "f");
    defer gpa.free(held);
    try std.testing.expectEqualStrings(after, held);

    var p = try read(&repo, "f", .staged);
    defer p.deinit();
    var all: Chosen = try .all(gpa, p.diff.lines);
    defer all.deinit(gpa);
    try partial.unstage(&p, io, &repo, .{ .part = .{ .lines = &all } });
    try git.exec(io, &.{ "diff", "--cached", "--exit-code", "--quiet" });
}

test "a new file is added in part, and one that is gone stays with the lines not chosen" {
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    try script(io, &git);
    try git.dir.deleteFile(io, "f");
    try git.writeFile(io, "new", "a\nb\nc\n");
    var repo: Repository = try .open(gpa, io, git.dir, .{});
    defer repo.deinit(io);
    {
        var p = try read(&repo, "new", .unstaged);
        defer p.deinit();
        try std.testing.expectEqual(null, p.old_mode);
        var chosen: Chosen = try .none(gpa, p.diff.lines);
        defer chosen.deinit(gpa);
        // Nothing of it, and it is not added.
        try partial.stage(&p, io, &repo, .{ .part = .{ .lines = &chosen } }, .{ .grants = .none });
        chosen.addLines(1, 1);
        try partial.stage(&p, io, &repo, .{ .part = .{ .lines = &chosen } }, .{ .grants = .none });
        const text = try git.run(io, &.{ "cat-file", "blob", ":new" });
        defer gpa.free(text);
        try std.testing.expectEqualStrings("b\n", text);
    }
    var p = try read(&repo, "f", .unstaged);
    defer p.deinit();
    try std.testing.expectEqual(null, p.new_mode);
    var chosen: Chosen = try .all(gpa, p.diff.lines);
    defer chosen.deinit(gpa);
    chosen.toggle(0);
    try partial.stage(&p, io, &repo, .{ .part = .{ .lines = &chosen, .file = true } }, .{ .grants = .none });
    const text = try stagedText(&git);
    defer gpa.free(text);
    try std.testing.expectEqualStrings("line 1\n", text);

    // A file the index has nothing for is deleted only where that is asked.
    try git.writeFile(io, "stray", "a\n");
    var stray = try read(&repo, "stray", .unstaged);
    defer stray.deinit();
    var all: Chosen = try .all(gpa, stray.diff.lines);
    defer all.deinit(gpa);
    try partial.discard(&stray, io, &repo, .{ .part = .{ .lines = &all } }, .{ .grants = .none });
    try git.dir.access(io, "stray", .{});
    var again = try read(&repo, "stray", .unstaged);
    defer again.deinit();
    // It is empty by now.
    var nothing: Chosen = try .all(gpa, again.diff.lines);
    defer nothing.deinit(gpa);
    try partial.discard(&again, io, &repo, .{ .part = .{ .lines = &nothing, .file = true } }, .{ .grants = .none });
    try expect.failure(error.FileNotFound, git.dir.access(io, "stray", .{}));
}

test "nothing is written over what was not read" {
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    try script(io, &git);
    try git.writeFile(io, "f", after);
    var repo: Repository = try .open(gpa, io, git.dir, .{});
    defer repo.deinit(io);
    var p = try read(&repo, "f", .unstaged);
    defer p.deinit();

    // The file changes: it is not discarded, and what was read is staged.
    try git.writeFile(io, "f", after ++ "more\n");
    try expect.failure(error.Changed, partial.discard(&p, io, &repo, .whole, .{ .grants = .none }));
    const held = try git.readFile(io, "f");
    defer gpa.free(held);
    try std.testing.expectEqualStrings(after ++ "more\n", held);

    // The index changes: nothing is staged over it.
    try git.exec(io, &.{ "add", "f" });
    try expect.failure(error.Changed, partial.stage(&p, io, &repo, .whole, .{ .grants = .none }));
    try git.exec(io, &.{ "rm", "-q", "--cached", "f" });
    try expect.failure(error.Changed, partial.stage(&p, io, &repo, .whole, .{ .grants = .none }));
    try git.exec(io, &.{ "reset", "-q" });
    try partial.stage(&p, io, &repo, .whole, .{ .grants = .none });
    const staged = try stagedText(&git);
    defer gpa.free(staged);
    try std.testing.expectEqualStrings(after, staged);

    // A file made where one was gone is not replaced.
    try git.dir.deleteFile(io, "d/g");
    var gone = try read(&repo, "d/g", .unstaged);
    defer gone.deinit();
    try git.writeFile(io, "d/g", "mine\n");
    try expect.failure(error.Changed, partial.discard(&gone, io, &repo, .whole, .{ .grants = .none }));
}

test "what has no lines is taken whole or not at all" {
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    try script(io, &git);
    try git.setConfig(io, "core.bigFileThreshold", "1k");
    const large: [2200]u8 = @splat('x');
    try git.writeFile(io, "f", "a\x00b");
    try git.writeFile(io, "d/g", &large);
    var repo: Repository = try .open(gpa, io, git.dir, .{});
    defer repo.deinit(io);
    for ([_][]const u8{ "f", "d/g" }) |path| {
        errdefer std.debug.print("{s}\n", .{path});
        var p = try read(&repo, path, .unstaged);
        defer p.deinit();
        try std.testing.expect(p.diff.binary);
        var none: Chosen = try .none(gpa, p.diff.lines);
        defer none.deinit(gpa);
        try expect.failure(error.NotByLines, partial.stage(&p, io, &repo, .{ .part = .{ .lines = &none } }, .{ .grants = .none }));
        try partial.stage(&p, io, &repo, .whole, .{ .grants = .none });
    }
    try git.exec(io, &.{ "diff", "--exit-code", "--quiet" });
    var p = try read(&repo, "f", .staged);
    defer p.deinit();
    try partial.unstage(&p, io, &repo, .whole);
    var back = try read(&repo, "f", .unstaged);
    defer back.deinit();
    try partial.discard(&back, io, &repo, .whole, .{ .grants = .none });
    const held = try git.readFile(io, "f");
    defer gpa.free(held);
    try std.testing.expectEqualStrings(before, held);
}

test "a symbolic link is taken whole" {
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    try script(io, &git);
    try git.dir.deleteFile(io, "f");
    try git.dir.symLink(io, "d/g", "f", .{});
    var repo: Repository = try .open(gpa, io, git.dir, .{});
    defer repo.deinit(io);
    // Without links a symbolic link is a file, and no case of this one.
    if (!repo.settings().symlinks) return;
    var p = try read(&repo, "f", .unstaged);
    defer p.deinit();
    try std.testing.expectEqual(.symlink, p.new_mode.?);
    var all: Chosen = try .all(gpa, p.diff.lines);
    defer all.deinit(gpa);
    try expect.failure(error.NotByLines, partial.stage(&p, io, &repo, .{ .part = .{ .lines = &all } }, .{ .grants = .none }));
    try partial.stage(&p, io, &repo, .whole, .{ .grants = .none });
    try git.exec(io, &.{ "diff", "--exit-code", "--quiet" });
    var back = try read(&repo, "f", .staged);
    defer back.deinit();
    try partial.unstage(&back, io, &repo, .whole);
    var again = try read(&repo, "f", .unstaged);
    defer again.deinit();
    try partial.discard(&again, io, &repo, .whole, .{ .grants = .none });
    const status = try git.run(io, &.{ "status", "--porcelain" });
    defer gpa.free(status);
    try std.testing.expectEqualStrings("", status);
}

test "paths that are not one file's change are refused by name" {
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    try script(io, &git);
    try git.exec(io, &.{ "checkout", "-q", "-b", "side" });
    try git.writeFile(io, "f", "side\n");
    try git.exec(io, &.{ "commit", "-q", "-am", "side" });
    try git.exec(io, &.{ "checkout", "-q", "-" });
    try git.writeFile(io, "f", "main\n");
    try git.exec(io, &.{ "commit", "-q", "-am", "main" });
    var merge = try git.capture(io, &.{ "merge", "-q", "side" });
    defer merge.deinit(gpa);
    try merge.expectEnd(&.{1});
    const head = try git.line(io, &.{ "rev-parse", "HEAD" });
    defer gpa.free(head);
    const link = try gpa.print("160000,{s},sub", .{head});
    defer gpa.free(link);
    try git.exec(io, &.{ "update-index", "--add", "--cacheinfo", link });
    var repo: Repository = try .open(gpa, io, git.dir, .{});
    defer repo.deinit(io);
    for ([_]partial.Which{ .staged, .unstaged }) |which| {
        try expect.failure(error.UnmergedPath, read(&repo, "f", which));
        try expect.failure(error.Submodule, read(&repo, "sub", which));
        try expect.failure(error.NoSuchPath, read(&repo, "nothing", which));
        try expect.failure(error.NoSuchPath, read(&repo, "d", which));
    }
}

test "a side that moved since it was read is not put back" {
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    try script(io, &git);
    try git.writeFile(io, "f", after);
    try git.exec(io, &.{ "add", "f" });
    var repo: Repository = try .open(gpa, io, git.dir, .{});
    defer repo.deinit(io);
    // Committed since: what was staged is `HEAD`'s, and nothing is to undo.
    var staged = try read(&repo, "f", .staged);
    defer staged.deinit();
    try git.exec(io, &.{ "commit", "-q", "-m", "two" });
    try expect.failure(error.Changed, partial.unstage(&staged, io, &repo, .whole));
    try git.exec(io, &.{ "diff", "--cached", "--exit-code", "--quiet" });

    // Added since: the file is the index's, and the old one is not.
    try git.writeFile(io, "f", before);
    var unstaged = try read(&repo, "f", .unstaged);
    defer unstaged.deinit();
    try git.exec(io, &.{ "add", "f" });
    try expect.failure(error.Changed, partial.discard(&unstaged, io, &repo, .whole, .{ .grants = .none }));
    const held = try git.readFile(io, "f");
    defer gpa.free(held);
    try std.testing.expectEqualStrings(before, held);

    // A file `HEAD` has nothing for, committed since.
    try git.writeFile(io, "new", "n\n");
    try git.exec(io, &.{ "add", "new" });
    var added = try read(&repo, "new", .staged);
    defer added.deinit();
    try git.exec(io, &.{ "commit", "-q", "-m", "three" });
    try expect.failure(error.Changed, partial.unstage(&added, io, &repo, .whole));
}

test "a file away for a moment is staged as it was read" {
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    try script(io, &git);
    try git.writeFile(io, "f", after);
    // Not there at the first look, and there again at the next.
    const absent: airlock_testing.Code = if (builtin.target.os.tag == .windows) .OBJECT_NAME_NOT_FOUND else .NOENT;
    const plan = [_]airlock_testing.Plan.Entry{.{ .at = .{ .nth = .{ .call = .stat, .n = 1, .path = .{ .exact = "f" } } }, .fault = .{ .code = absent } }};
    const seam = try airlock_testing.Seam.create(gpa, io, .{ .plan = &plan });
    defer seam.destroy();
    var repo: Repository = try .open(gpa, io, git.dir, .{});
    defer repo.deinit(io);
    var p = try read(&repo, "f", .unstaged);
    defer p.deinit();
    try partial.stage(&p, seam.io(), &repo, .whole, .{ .grants = .none });
    const staged = try git.run(io, &.{ "cat-file", "blob", ":f" });
    defer gpa.free(staged);
    try std.testing.expectEqualStrings(after, staged);
}

test "a file is put back where an empty directory stands, and not where one holds something" {
    for ([_]bool{ true, false }) |whole| for ([_]bool{ true, false }) |empty| {
        errdefer std.debug.print("whole {}, empty {}\n", .{ whole, empty });
        var git = try testgit.Repo.init(gpa, io, &.{});
        defer git.deinit();
        try script(io, &git);
        try git.dir.deleteFile(io, "f");
        try git.dir.createDirPath(io, "f/deep");
        if (!empty) try git.writeFile(io, "f/deep/mine", "mine\n");
        var repo: Repository = try .open(gpa, io, git.dir, .{});
        defer repo.deinit(io);
        var p = try read(&repo, "f", .unstaged);
        defer p.deinit();
        var chosen: Chosen = try .none(gpa, p.diff.lines);
        defer chosen.deinit(gpa);
        chosen.addLines(0, 1);
        const choice: partial.Choice = if (whole) .whole else .{ .part = .{ .lines = &chosen } };
        if (empty) {
            try partial.discard(&p, io, &repo, choice, .{ .grants = .none });
            const held = try git.readFile(io, "f");
            defer gpa.free(held);
            try std.testing.expectEqualStrings(if (whole) before else "line 1\n", held);
        } else {
            try expect.failure(error.UntrackedWouldBeOverwritten, partial.discard(&p, io, &repo, choice, .{ .grants = .none }));
            const held = try git.readFile(io, "f/deep/mine");
            defer gpa.free(held);
            try std.testing.expectEqualStrings("mine\n", held);
        }
    };
}

test "a link above the path is not written through" {
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    try script(io, &git);
    try git.dir.deleteTree(io, "d");
    try git.dir.createDirPath(io, "elsewhere");
    try git.dir.symLink(io, "elsewhere", "d", .{ .is_directory = true });
    var repo: Repository = try .open(gpa, io, git.dir, .{});
    defer repo.deinit(io);
    var p = try read(&repo, "d/g", .unstaged);
    defer p.deinit();
    try std.testing.expect(std.meta.isError(partial.discard(&p, io, &repo, .whole, .{ .grants = .none })));
    try std.testing.expect(try git.readOptional(io, "elsewhere/g") == null);
}

test "a file taken whole is refused where git add refuses it, and its lines are not" {
    const Refused = struct { attributes: []const u8 = "", settings: []const [2][]const u8 = &.{}, bytes: []const u8, err: anyerror };
    for ([_]Refused{
        .{ .attributes = "f text working-tree-encoding=UTF-16\n", .bytes = "no order mark\n", .err = error.WorkingTreeEncodingFailed },
        .{ .settings = &.{ .{ "core.autocrlf", "input" }, .{ "core.safecrlf", "true" } }, .bytes = "one\r\ntwo\n", .err = error.IrreversibleConversion },
    }) |case| {
        errdefer std.debug.print("{t}\n", .{case.err});
        var git = try testgit.Repo.init(gpa, io, &.{});
        defer git.deinit();
        try script(io, &git);
        for (case.settings) |setting| try git.setConfig(io, setting[0], setting[1]);
        if (case.attributes.len != 0) try git.writeFile(io, ".gitattributes", case.attributes);
        try git.writeFile(io, "f", case.bytes);
        var repo: Repository = try .open(gpa, io, git.dir, .{});
        defer repo.deinit(io);
        var p = try read(&repo, "f", .unstaged);
        defer p.deinit();
        git.report_failures = false;
        {
            // The harness's own `core.autocrlf` and `core.safecrlf` would
            // stand before the repository's.
            const defaults = git.defaults;
            git.defaults = &.{};
            defer git.defaults = defaults;
            try expect.failure(error.GitFailed, git.exec(io, &.{ "add", "f" }));
        }
        try expect.failure(case.err, partial.stage(&p, io, &repo, .whole, .{ .grants = .none }));
        try git.exec(io, &.{ "diff", "--cached", "--exit-code", "--quiet" });
        if (p.diff.lines.len == 0) continue;
        var all: Chosen = try .all(gpa, p.diff.lines);
        defer all.deinit(gpa);
        try partial.stage(&p, io, &repo, .{ .part = .{ .lines = &all } }, .{ .grants = .none });
    }
}

test "lines are discarded through the filter program that gives the others theirs, or not at all" {
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    const upper = try testgit.fixtureCommand(gpa, suite.path(.process_fixture), "upper");
    defer gpa.free(upper);
    const lower = try testgit.fixtureCommand(gpa, suite.path(.process_fixture), "lower");
    defer gpa.free(lower);
    try git.setConfig(io, "filter.up.clean", upper);
    try git.setConfig(io, "filter.up.smudge", lower);
    try git.writeFile(io, ".gitattributes", "f filter=up\n");
    try script(io, &git);
    try git.writeFile(io, "f", after);
    var env = try testgit.programEnviron(gpa);
    defer env.deinit();
    const grants: Grants = .{ .programs = .{ .environ = &env }, .hooks = null, .filters = .configured };
    var repo: Repository = try .open(gpa, io, git.dir, .{});
    defer repo.deinit(io);
    var p = try partial.read(gpa, io, &repo, .{ .path = "f", .which = .unstaged }, .{ .grants = grants });
    defer p.deinit();
    var first: Chosen = try .none(gpa, p.diff.lines);
    defer first.deinit(gpa);
    first.addHunk(p.diff.hunks[0]);
    const choice: partial.Choice = .{ .part = .{ .lines = &first } };
    try expect.failure(error.FilterNotGranted, partial.discard(&p, io, &repo, choice, .{ .grants = .none }));
    try partial.discard(&p, io, &repo, choice, .{ .grants = grants });
    const held = try git.readFile(io, "f");
    defer gpa.free(held);
    try std.testing.expectEqualStrings(lines(&.{25}, "\n"), held);
}

test "the lines not chosen stay byte for byte, or nothing is written" {
    const Kind = enum { plain, stripped, stripped_whole, mixed, unread, unwritten, both };
    for (std.enums.values(Kind)) |kind| {
        errdefer std.debug.print("{t}\n", .{kind});
        var git = try testgit.Repo.init(gpa, io, &.{});
        defer git.deinit();
        // `strip` loses the blanks that end a line. `mark` puts a line before
        // the text and takes the first one away, so twice is once too often.
        for ([_][2][]const u8{ .{ "filter.strip.clean", "trim" }, .{ "filter.mark.clean", "drop-first-line" }, .{ "filter.mark.smudge", "tag f" } }) |setting| {
            const command = try testgit.fixtureCommand(gpa, suite.path(.process_fixture), setting[1]);
            defer gpa.free(command);
            try git.setConfig(io, setting[0], command);
        }
        const attributes: []const u8 = switch (kind) {
            .plain => "",
            .stripped, .stripped_whole => "f filter=strip\n",
            .mixed => "f text=auto eol=lf\n",
            .unread, .unwritten, .both => "f filter=mark\n",
        };
        const marked = attributes.len != 0 and kind != .stripped and kind != .stripped_whole and kind != .mixed;
        try git.writeFile(io, ".gitattributes", attributes);
        try git.writeFile(io, "f", if (marked) "path=f\n" ++ before else before);
        try git.exec(io, &.{ "add", "-A" });
        try git.exec(io, &.{ "commit", "-q", "-m", "one" });
        // Two hunks, or one, and between them what a careless write changes.
        const both_hunks: []const u8 = switch (kind) {
            .plain => after,
            .stripped => comptime replaced(after, "line 14\n", "line 14  \n"),
            .stripped_whole => comptime replaced(lines(&.{3}, "\n"), "line 14\n", "line 14  \n"),
            .mixed => comptime replaced(after, "line 14\n", "line 14\r\n"),
            .unread, .unwritten, .both => "path=f\n" ++ after,
        };
        try git.writeFile(io, "f", both_hunks);
        var env = try testgit.programEnviron(gpa);
        defer env.deinit();
        const running: Grants = .{ .programs = .{ .environ = &env }, .hooks = null, .filters = .configured };
        const reading: Grants = if (kind == .unread) .none else running;
        const writing: Grants = if (kind == .unwritten) .none else running;
        var repo: Repository = try .open(gpa, io, git.dir, .{});
        defer repo.deinit(io);
        var p = try partial.read(gpa, io, &repo, .{ .path = "f", .which = .unstaged }, .{ .grants = reading });
        defer p.deinit();
        var chosen: Chosen = try .none(gpa, p.diff.lines);
        defer chosen.deinit(gpa);
        chosen.addHunk(p.diff.hunks[0]);
        const choice: partial.Choice = .{ .part = .{ .lines = &chosen } };
        try expect.equal(kind == .stripped_whole, p.diff.hunks.len == 1);
        const refused: ?partial.Error = switch (kind) {
            .plain, .both => null,
            .stripped, .stripped_whole, .mixed => error.OtherLinesChange,
            .unread, .unwritten => error.FilterNotGranted,
        };
        if (refused) |err| {
            try expect.failure(err, partial.discard(&p, io, &repo, choice, .{ .grants = writing }));
            const held = try git.readFile(io, "f");
            defer gpa.free(held);
            try std.testing.expectEqualStrings(both_hunks, held);
        }
        // Asked for git's way it goes on, but never through another filter.
        if (refused) |err| if (err == error.FilterNotGranted) {
            try expect.failure(err, partial.discard(&p, io, &repo, choice, .{ .grants = writing, .others = .as_stored }));
            continue;
        };
        try partial.discard(&p, io, &repo, choice, .{ .grants = writing, .others = if (refused == null) .kept else .as_stored });
        const held = try git.readFile(io, "f");
        defer gpa.free(held);
        const left = comptime lines(&.{25}, "\n");
        try std.testing.expectEqualStrings(switch (kind) {
            .stripped_whole => before,
            .both => "path=f\n" ++ left,
            else => left,
        }, held);
    }
}

fn replaced(comptime text: []const u8, comptime old: []const u8, comptime new: []const u8) []const u8 {
    @setEvalBranchQuota(100_000);
    const at = std.mem.find(u8, text, old).?;
    return text[0..at] ++ new ++ text[at + old.len ..];
}

test "lines of a file in another encoding are discarded in that encoding" {
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    try git.writeFile(io, ".gitattributes", "f text eol=lf working-tree-encoding=UTF-16LE\n");
    try git.exec(io, &.{ "add", "-A" });
    const wide = struct {
        fn of(comptime text: []const u8) []const u8 {
            return std.mem.sliceAsBytes(comptime std.unicode.utf8ToUtf16LeStringLiteral(text));
        }
    }.of;
    try git.writeFile(io, "f", wide("one\ntwo\n"));
    try git.exec(io, &.{ "add", "-A" });
    try git.exec(io, &.{ "commit", "-q", "-m", "one" });
    try git.writeFile(io, "f", wide("one\ntwo\nthree\nfour\n"));
    var repo: Repository = try .open(gpa, io, git.dir, .{});
    defer repo.deinit(io);
    var p = try read(&repo, "f", .unstaged);
    defer p.deinit();
    var last: Chosen = try .none(gpa, p.diff.lines);
    defer last.deinit(gpa);
    last.addLines(@intCast(p.diff.lines.len - 1), 1);
    try partial.discard(&p, io, &repo, .{ .part = .{ .lines = &last } }, .{ .grants = .none });
    const held = try git.readFile(io, "f");
    defer gpa.free(held);
    try std.testing.expectEqualSlices(u8, wide("one\ntwo\nthree\n"), held);
}

test "lines are not discarded where the others would get another line ending or encoding" {
    const Kept = struct { committed: []const u8, attributes: []const u8, file: []const u8, as_stored: []const u8 };
    const wide = std.mem.sliceAsBytes(std.unicode.utf8ToUtf16LeStringLiteral("one\ncaf\u{e9}\n"));
    for ([_]Kept{
        // With a lone CR it is no text to `core.autocrlf`, and without one it
        // is written with CRLF.
        .{ .committed = "one\ntwo\n", .attributes = "", .file = "one\ntwo\n10%\r20%\n", .as_stored = "one\r\ntwo\r\n" },
        // What is not UTF-8 is written as it is stored.
        .{ .committed = "one\ncaf\xe9\n", .attributes = "f text eol=lf working-tree-encoding=UTF-16LE\n", .file = wide, .as_stored = "one\ncaf\xe9\n" },
    }) |case| {
        errdefer std.debug.print("{s}\n", .{case.attributes});
        var git = try testgit.Repo.init(gpa, io, &.{});
        defer git.deinit();
        try git.writeFile(io, "f", case.committed);
        try git.exec(io, &.{ "add", "-A" });
        try git.exec(io, &.{ "commit", "-q", "-m", "one" });
        try git.setConfig(io, "core.autocrlf", "true");
        try git.writeFile(io, ".gitattributes", case.attributes);
        try git.writeFile(io, "f", case.file);
        var repo: Repository = try .open(gpa, io, git.dir, .{});
        defer repo.deinit(io);
        var p = try read(&repo, "f", .unstaged);
        defer p.deinit();
        try expect.equal(1, p.diff.hunks.len);
        var chosen: Chosen = try .none(gpa, p.diff.lines);
        defer chosen.deinit(gpa);
        chosen.addHunk(p.diff.hunks[0]);
        const choice: partial.Choice = .{ .part = .{ .lines = &chosen } };
        try expect.failure(error.OtherLinesChange, partial.discard(&p, io, &repo, choice, .{ .grants = .none }));
        const untouched = try git.readFile(io, "f");
        defer gpa.free(untouched);
        try std.testing.expectEqualSlices(u8, case.file, untouched);
        try partial.discard(&p, io, &repo, choice, .{ .grants = .none, .others = .as_stored });
        const held = try git.readFile(io, "f");
        defer gpa.free(held);
        try std.testing.expectEqualSlices(u8, case.as_stored, held);
    }
}

test "a file that is there outside a sparse checkout is staged and discarded in part" {
    var pair: Pair = undefined;
    try Pair.init(gpa, io, &pair, .files, script);
    defer pair.deinit();
    for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |git| {
        try git.exec(io, &.{ "sparse-checkout", "set", "--no-cone", "/*", "!/d/" });
        try expect.failure(error.FileNotFound, git.dir.access(io, "d/g", .{}));
        try git.writeFile(io, "d/g", after);
    }
    gpa.free(try pair.git.runInput(io, &.{ "add", "-p", "--sparse", "--", "d/g" }, "y\nn\n"));
    var repo = try pair.open(io);
    defer repo.deinit(io);
    {
        var p = try read(&repo, "d/g", .unstaged);
        defer p.deinit();
        try expect.equal(2, p.diff.hunks.len);
        var chosen: Chosen = try .none(gpa, p.diff.lines);
        defer chosen.deinit(gpa);
        chosen.addHunk(p.diff.hunks[0]);
        try partial.stage(&p, io, &repo, .{ .part = .{ .lines = &chosen } }, .{ .grants = .none });
        try expectSame(&pair);
    }
    var rest = try read(&repo, "d/g", .unstaged);
    defer rest.deinit();
    var all: Chosen = try .all(gpa, rest.diff.lines);
    defer all.deinit(gpa);
    try partial.discard(&rest, io, &repo, .{ .part = .{ .lines = &all } }, .{ .grants = .none });
    const held = try pair.ours.readFile(io, "d/g");
    defer gpa.free(held);
    try std.testing.expectEqualStrings(lines(&.{3}, "\n"), held);
}

test "a file that is meant to be there outside a sparse checkout has no unstaged change" {
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    try script(io, &git);
    try git.exec(io, &.{ "sparse-checkout", "set", "--no-cone", "/*", "!/d/" });
    try git.setConfig(io, "sparse.expectFilesOutsideOfPatterns", "true");
    try git.writeFile(io, "d/g", after);
    var repo: Repository = try .open(gpa, io, git.dir, .{});
    defer repo.deinit(io);
    var p = try read(&repo, "d/g", .unstaged);
    defer p.deinit();
    try std.testing.expect(p.isEmpty());
}

test "a file unstaged outside a sparse checkout is left out of the working tree, as git reset leaves it" {
    for ([_]bool{ false, true }) |by_lines| {
        errdefer std.debug.print("by lines: {}\n", .{by_lines});
        var pair: Pair = undefined;
        try Pair.init(gpa, io, &pair, .files, script);
        defer pair.deinit();
        for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |git| {
            try git.exec(io, &.{ "sparse-checkout", "set", "--no-cone", "/*", "!/d/" });
            try git.exec(io, &.{ "rm", "-q", "--cached", "--sparse", "d/g" });
        }
        try pair.git.exec(io, &.{ "reset", "-q", "--", "d/g" });
        var repo = try pair.open(io);
        defer repo.deinit(io);
        var p = try read(&repo, "d/g", .staged);
        defer p.deinit();
        var all: Chosen = try .all(gpa, p.diff.lines);
        defer all.deinit(gpa);
        try partial.unstage(&p, io, &repo, if (by_lines) .{ .part = .{ .lines = &all } } else .whole);
        try expectSame(&pair);
        const status = try pair.ours.run(io, &.{ "status", "--porcelain" });
        defer gpa.free(status);
        try std.testing.expectEqualStrings("", status);
    }
}
