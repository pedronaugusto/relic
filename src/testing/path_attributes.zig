//! `:(attr:…)` beside git: which spellings are read and what each asks for,
//! and what the commands take by it, each from the files git reads the
//! attributes of: the working tree's, the index's behind it, or the tree's
//! that is archived.

const std = @import("std");
const builtin = @import("builtin");
const expect = @import("shakedown").expect;
const Io = std.Io;
const Allocator = std.mem.Allocator;
const testing = std.testing;

const testgit = @import("git.zig");
const Oid = @import("../hash/hash.zig").Oid;
const object = @import("../object/object.zig");
const Repository = @import("../repo/repo.zig").Repository;
const rev_parse = @import("../repo/rev_parse.zig");
const pathspec = @import("../patterns/pathspec.zig");
const worktree = @import("../checkout/checkout.zig");
const remove = @import("../stage/remove.zig");
const clean = @import("../clean.zig");
const grep = @import("../grep.zig");
const diff = @import("../diff/diff.zig");
const rev_walk = @import("../walk/walk.zig");
const stash = @import("../commit/stash.zig");
const archive = @import("../archive/archive.zig");
const order = @import("../text.zig").order;

const who: object.Signature = .{ .name = "T", .email = "t@example.com", .when_secs = 1_700_000_000, .offset_minutes = 0 };

/// Two commits. In the first `*.c` has `foo` and in the second, which is
/// checked out, `*.h` has it too, `kept/` as a directory and `low/`'s own
/// file says more. Every file is in both, changed between them.
fn fixture(gpa: Allocator, io: Io) !testgit.Repo {
    var git = try testgit.Repo.init(gpa, io, &.{});
    errdefer git.deinit();
    const files = [_][]const u8{ "a.c", "a.h", "b.txt", "low/c.c", "low/d.txt", "low/deep/e.h", "other/f.c", "other/g.txt" };
    try git.writeFile(io, ".gitattributes", "*.c foo\n");
    for (files) |path| try git.writeFile(io, path, "one\n");
    try git.exec(io, &.{ "add", "-A" });
    try git.exec(io, &.{ "commit", "-q", "-m", "one" });
    try git.writeFile(io, ".gitattributes", "*.c foo bar=x\n*.h foo -baz\nkept foo\nkept/** foo\nb.txt bar=a,b\n");
    try git.writeFile(io, "low/.gitattributes", "*.txt foo bar=y-1\nc.c !foo baz\n");
    for (files) |path| try git.writeFile(io, path, "one\ntwo\n");
    try git.exec(io, &.{ "add", "-A" });
    try git.exec(io, &.{ "commit", "-q", "-m", "two" });
    return git;
}

const Files = enum {
    /// As they were checked out.
    standing,
    /// The working tree's are gone, and the index has them.
    gone,
};

fn arrange(io: Io, git: *testgit.Repo, files: Files) !void {
    if (files == .gone) for ([_][]const u8{ ".gitattributes", "low/.gitattributes" }) |path| try git.dir.deleteFile(io, path);
}

const spellings = [_][]const u8{
    // What one item may say.
    ":(attr:foo)",                       ":(attr:-foo)",                      ":(attr:!foo)",                ":(attr:bar=x)",
    ":(attr:bar=)",                      ":(attr:bar= )",                     ":(attr:baz)",                 ":(attr:-baz)",
    ":(attr:!baz foo)",                  ":(attr:foo  bar=x)",                ":(attr: foo -baz )",          ":(attr:bar=y-1)",
    ":(attr:bar=y\\-1)",                 ":(attr:bar=a\\,b)",                 ":(attr: )",                   ":(attr: )low",
    ":(attr)low",                        ":(attr,attr:foo)low",               ":(attr:foo,attr)low",         ":(exclude,attr)low",
    ":(attr,attr)",                      ":(attr:nowhere)",                   ":(attr:!nowhere)a.c",
    // With a pattern, and with the other words.
            ":(attr:foo)low",
    ":(attr:foo)low/",                   ":(attr:foo)*.h",                    ":(attr:foo,icase)LOW",        ":(icase,attr:foo)*.H",
    ":(attr:foo,glob)low/*",             ":(glob,attr:foo)**/*",              ":(attr:foo,literal)a.c",      ":(top,attr:foo)other",
    ":(attr:foo,exclude)",               ":(exclude,attr:foo)a",              ":(attr:foo,exclude)*.c",      ":(attr:-baz)low/deep",
    // The mode git gives a path no file gives one.
    ":(attr:builtin_objectmode=100644)", ":(attr:builtin_objectmode=100755)", ":(attr:!builtin_objectmode)", ":(attr:builtin_objectmode=100644 foo)low",
    ":(attr:builtin_other)",             ":(attr:!builtin_other)a.c",
    // What git refuses.
            ":(attr:)",                    ":(attr:)a.c",
    ":(attr:foo,attr:bar)",              ":(attr:f+o)",                       ":(attr:-foo=x)",              ":(attr:!)",
    ":(attr:-)",                         ":(attr:foo\\,x)",                   ":(attr:bar=a,b)",             ":(attr:bar=x\\)",
    ":(attr:bar=x\\ )",                  ":(attr:bar=x+y)",                   ":(attr:foo",                  ":(attr:!foo=x)",
    ":(attr:bar=x=y)",                   ":(attrib:foo)",
};

/// A pathspec that names nothing here. git's `ls-files` keeps of its index
/// only what is under the directory its pathspecs share, and a
/// `.gitattributes` above that one goes with the rest, where no other
/// command loses it. Beside one with nothing in common none does.
const apart = ":(literal)none of these";

test "an attr: pathspec is read and refused as git ls-files does, and names what it names" {
    const io = testing.io;
    const gpa = testing.allocator;
    for ([_]Files{ .standing, .gone }) |files| {
        var git = try testgit.Repo.copyOfKept(gpa, io, fixture, .{io});
        defer git.deinit();
        try arrange(io, &git, files);
        var repo = try Repository.open(gpa, io, git.dir, .{ .discover = false });
        defer repo.deinit(io);
        var index = try repo.openIndex(io);
        defer index.deinit();
        for (spellings) |spec| {
            errdefer std.debug.print("pathspec [{s}], the files {t}\n", .{ spec, files });
            // One that only excludes names every other path, and shares no
            // directory.
            const excludes = std.mem.find(u8, spec, "exclude") != null;
            var told = try git.capture(io, if (excludes) &.{ "ls-files", "--", spec } else &.{ "ls-files", "--", spec, apart });
            defer told.deinit(gpa);
            try told.expectEnd(&.{ 0, 128 });
            var parsed = repo.parsePathspec(gpa, io, &.{spec}, .{ .index = &index }) catch |err| {
                try testing.expectEqual(128, told.code);
                try testing.expect(err == error.InvalidPathspecAttribute or err == error.InvalidPathspecMagic);
                continue;
            };
            defer parsed.deinit();
            var ours: std.ArrayList(u8) = .empty;
            defer ours.deinit(gpa);
            const missing = for (index.entries.items) |entry| {
                const is_named = parsed.matchesEntry(io, entry.path, entry.mode == .gitlink) catch |err| switch (err) {
                    // The mode of a file that is gone is asked, and git ends there.
                    error.PathspecFileMissing => break true,
                    else => return err,
                };
                if (is_named) try ours.print(gpa, "{s}\n", .{entry.path});
            } else false;
            try testing.expectEqual(@as(u8, if (missing) 128 else 0), told.code);
            if (!missing) try testing.expectEqualStrings(told.stdout, ours.items);
        }
    }
}

test "the mode an attr: item asks for is the working tree's: a file's, a program's, a link's, a submodule's" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest; // no mode and no link to ask for without a right of its own
    const io = testing.io;
    const gpa = testing.allocator;
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    try git.writeFile(io, "file", "one\n");
    try git.writeFile(io, "program", "one\n");
    try git.dir.setFilePermissions(io, "program", @fromBackingInt(@intCast(@as(std.posix.mode_t, 0o755))), .{});
    try git.dir.symLink(io, "file", "link", .{});
    try git.exec(io, &.{ "add", "-A" });
    try git.exec(io, &.{ "commit", "-q", "-m", "one" });
    const head = try git.line(io, &.{ "rev-parse", "HEAD" });
    defer gpa.free(head);
    const entry = try gpa.print("160000,{s},sub", .{head});
    defer gpa.free(entry);
    try git.exec(io, &.{ "update-index", "--add", "--cacheinfo", entry });
    try git.dir.createDirPath(io, "sub");
    var repo = try Repository.open(gpa, io, git.dir, .{ .discover = false });
    defer repo.deinit(io);
    var index = try repo.openIndex(io);
    defer index.deinit();
    for ([_][]const u8{ "100644", "100755", "120000", "160000", "040000" }) |mode| {
        errdefer std.debug.print("mode {s}\n", .{mode});
        const spec = try gpa.print(":(attr:builtin_objectmode={s})", .{mode});
        defer gpa.free(spec);
        const told = try git.run(io, &.{ "ls-files", "--", spec });
        defer gpa.free(told);
        var parsed = try repo.parsePathspec(gpa, io, &.{spec}, .{ .index = &index });
        defer parsed.deinit();
        var ours: std.ArrayList(u8) = .empty;
        defer ours.deinit(gpa);
        for (index.entries.items) |e| if (try parsed.matchesEntry(io, e.path, e.mode == .gitlink)) try ours.print(gpa, "{s}\n", .{e.path});
        try testing.expectEqualStrings(told, ours.items);
    }
    // git dies where the file is not there to ask.
    try git.dir.deleteFile(io, "file");
    var died = try git.capture(io, &.{ "ls-files", "--", ":(attr:builtin_objectmode=100644)" });
    defer died.deinit(gpa);
    try died.expectEnd(&.{128});
    var parsed = try repo.parsePathspec(gpa, io, &.{":(attr:builtin_objectmode=100644)"}, .{ .index = &index });
    defer parsed.deinit();
    try expect.failure(error.PathspecFileMissing, parsed.matches(io, "file"));
    // It dies for a file the pattern does not name too, which is not asked
    // here.
    var died_of_another = try git.capture(io, &.{ "ls-files", "--", ":(attr:builtin_objectmode=100755)program" });
    defer died_of_another.deinit(gpa);
    try died_of_another.expectEnd(&.{128});
    var program = try repo.parsePathspec(gpa, io, &.{":(attr:builtin_objectmode=100755)program"}, .{ .index = &index });
    defer program.deinit();
    try testing.expect(!try program.matches(io, "file"));
    try testing.expect(try program.matches(io, "program"));
}

const asked = [_][]const []const u8{
    &.{":(attr:foo)"},
    &.{":(attr:!foo)"},
    &.{":(attr:foo)low"},
    &.{":(attr:foo)*.c"},
    &.{":(exclude,attr:foo)"},
    &.{ "low", ":(exclude,attr:foo)low" },
    &.{ ":(attr:bar=x)", "b.txt" },
    &.{mode_of_one},
};

/// `a.c` has the mode it asks for, so it names what `a.c` names.
const mode_of_one = ":(attr:builtin_objectmode=100644)a.c";

/// What git is asked where relic is asked `specs`. With a file gone from the
/// working tree git dies of `mode_of_one`, for it asks the mode of the files
/// the pattern does not name as well; relic answers, and as git answers for
/// `a.c`.
fn askedOfGit(specs: []const []const u8, files: Files) []const []const u8 {
    return if (files == .gone and std.mem.eql(u8, specs[0], mode_of_one)) &.{"a.c"} else specs;
}

/// The commands that read and change nothing.
const Reading = enum {
    /// `git grep -l two`, of the files, the index and a commit.
    grep,
    grep_cached,
    grep_tree,
    /// `git diff --name-only HEAD~1 HEAD`.
    diff,
    /// `git diff --cached --name-only HEAD~1`.
    diff_cached,
    /// `git log --format=%H`.
    log,
    /// `git archive HEAD~1`, and with `--worktree-attributes`.
    archive,
    archive_worktree,

    fn typed(c: Reading) []const []const u8 {
        return switch (c) {
            .grep => &.{ "grep", "-l", "two", "--" },
            .grep_cached => &.{ "grep", "--cached", "-l", "two", "--" },
            .grep_tree => &.{ "grep", "-l", "two", "HEAD", "--" },
            .diff => &.{ "diff", "--name-only", "HEAD~1", "HEAD", "--" },
            .diff_cached => &.{ "diff", "--cached", "--name-only", "HEAD~1", "--" },
            .log => &.{ "log", "--format=%H", "--" },
            .archive => &.{ "archive", "HEAD~1", "--" },
            .archive_worktree => &.{ "archive", "--worktree-attributes", "HEAD~1", "--" },
        };
    }

    /// `null` where relic says the pathspec names nothing.
    fn run(c: Reading, arena: Allocator, io: Io, git: *testgit.Repo, specs: []const []const u8) !?[]const u8 {
        const gpa = testing.allocator;
        var repo = try Repository.open(gpa, io, git.dir, .{ .discover = false });
        defer repo.deinit(io);
        const db = repo.objectDatabase();
        var out: Io.Writer.Allocating = .init(arena);
        const w = &out.writer;
        switch (c) {
            .grep, .grep_cached, .grep_tree => _ = try grep.grep(gpa, io, w, &repo, .{ .patterns = &.{"two"}, .show = .files_with_matches, .pathspecs = specs, .source = switch (c) {
                .grep => .worktree,
                .grep_cached => .index,
                else => .{ .tree = .{ .oid = try named(io, &repo, "HEAD"), .name = "HEAD" } },
            } }),
            .diff, .diff_cached => {
                var index = try repo.openIndex(io);
                defer index.deinit();
                var paths = try repo.parsePathspec(gpa, io, specs, if (c == .diff) .history else .{ .index = &index });
                defer paths.deinit();
                const old = try named(io, &repo, "HEAD~1^{tree}");
                var changes = if (c == .diff)
                    try diff.tree(gpa, io, db, .{ .old = old, .new = try named(io, &repo, "HEAD^{tree}") }, .{ .paths = &paths })
                else
                    try diff.index(gpa, io, db, .{ .tree = old, .index = &index }, .{ .paths = &paths });
                defer changes.deinit();
                for (changes.items) |change| try w.print("{s}\n", .{(change.new orelse change.old.?).path});
            },
            .log => {
                var paths = try repo.parsePathspec(gpa, io, specs, .history);
                defer paths.deinit();
                var walk: rev_walk.Walk = .init(gpa, db);
                defer walk.deinit();
                walk.paths = &paths;
                try walk.push(try named(io, &repo, "HEAD"));
                // The walk marks a commit that changes nothing named, which
                // `git log` leaves out.
                while (try walk.next(io)) |commit| if (!commit.treesame) try w.print("{f}\n", .{commit.oid});
            },
            .archive, .archive_worktree => archive.archive(gpa, io, w, .{ .repo = &repo, .treeish = try named(io, &repo, "HEAD~1") }, .{
                .pathspecs = specs,
                .worktree_attributes = c == .archive_worktree,
                .grants = .{ .programs = null, .hooks = null, .filters = .configured },
            }) catch |err| switch (err) {
                error.PathspecNoMatch => return null,
                else => return err,
            },
        }
        return out.written();
    }
};

test "grep, diff, log and archive take by an attr: pathspec what git's take" {
    const io = testing.io;
    const gpa = testing.allocator;
    for ([_]Files{ .standing, .gone }) |files| {
        var git = try testgit.Repo.copyOfKept(gpa, io, fixture, .{io});
        defer git.deinit();
        try arrange(io, &git, files);
        for (std.enums.values(Reading)) |command| for (asked) |specs| {
            errdefer std.debug.print("{t} {f}, the files {t}\n", .{ command, std.json.fmt(specs, .{}), files });
            var arena_state: std.heap.ArenaAllocator = .init(gpa);
            defer arena_state.deinit();
            const arena = arena_state.allocator();
            var told = try git.capture(io, try std.mem.concat(arena, []const u8, &.{ command.typed(), askedOfGit(specs, files) }));
            defer told.deinit(gpa);
            // 1 is a grep that found nothing, 128 an archive of nothing.
            try told.expectEnd(&.{ 0, 1, 128 });
            const ours = try command.run(arena, io, &git, specs);
            try testing.expectEqual(told.code == 128, ours == null);
            if (ours) |text| try testing.expectEqualStrings(told.stdout, text);
        };
    }
}

/// The commands that change something, each in a copy of its own.
const Changing = enum {
    add,
    clean,
    remove,
    stash,
    stash_untracked,
    stash_all,
    stash_keep_index,

    fn typed(c: Changing) []const []const u8 {
        return switch (c) {
            .add => &.{ "add", "--" },
            .clean => &.{ "clean", "-f", "-d", "-q", "--" },
            .remove => &.{ "rm", "-r", "-f", "-q", "--" },
            .stash => &.{ "stash", "push", "-q", "--" },
            .stash_untracked => &.{ "stash", "push", "-q", "-u", "--" },
            .stash_all => &.{ "stash", "push", "-q", "-a", "--" },
            .stash_keep_index => &.{ "stash", "push", "-q", "-k", "--" },
        };
    }

    /// What git is asked in place of `specs` once the files of attributes
    /// are gone. `git stash push` runs one command of git's after another,
    /// each of which reads the attributes anew, and the first takes the files
    /// that are gone out of the index: the next names other paths than it
    /// did, and git ends there with the stash made and the working tree as it
    /// was. relic names the paths once, so git is given the same by name.
    fn askedByName(c: Changing, arena: Allocator, io: Io, git: *testgit.Repo, specs: []const []const u8) ![]const []const u8 {
        const listings: []const []const []const u8 = switch (c) {
            .add, .clean, .remove => return specs,
            .stash, .stash_keep_index => &.{&.{"--cached"}},
            .stash_untracked => &.{ &.{"--cached"}, &.{ "--others", "--exclude-standard" } },
            .stash_all => &.{ &.{"--cached"}, &.{"--others"} },
        };
        var names: std.ArrayList([]const u8) = .empty;
        for (listings) |listing| {
            const told = try git.run(io, try std.mem.concat(arena, []const u8, &.{ &.{"ls-files"}, listing, &.{"--"}, specs }));
            defer testing.allocator.free(told);
            var lines = std.mem.tokenizeScalar(u8, told, '\n');
            while (lines.next()) |line| try names.append(arena, try arena.dupe(u8, line));
        }
        // With none named git would take everything.
        try testing.expect(names.items.len != 0);
        return names.items;
    }

    fn run(c: Changing, io: Io, git: *testgit.Repo, specs: []const []const u8) !void {
        const gpa = testing.allocator;
        var repo = try Repository.open(gpa, io, git.dir, .{ .discover = false });
        defer repo.deinit(io);
        switch (c) {
            .add => {
                var locked = try repo.lockIndex(io);
                defer locked.deinit(io);
                var state = try repo.loadWorktree(io, .{ .filters = .none });
                defer state.deinit(io);
                var paths = try repo.parsePathspec(gpa, io, specs, .{ .index = &locked.index });
                defer paths.deinit();
                _ = try worktree.addAll(gpa, io, repo.workDirectory().?, .{ .index = &locked.index, .db = repo.objectDatabase() }, .{ .rules = state.rules(), .programs = null, .paths = &paths });
                try locked.commit(io);
            },
            .clean => {
                var outcome = try clean.clean(gpa, io, &repo, .{ .force = .yes, .directories = true, .pathspecs = specs });
                defer outcome.deinit();
            },
            .remove => {
                var outcome = try remove.remove(gpa, io, &repo, .{ .pathspecs = specs, .recursive = true, .force = true, .grants = .none });
                defer outcome.deinit();
            },
            .stash, .stash_untracked, .stash_all, .stash_keep_index => _ = try stash.push(io, &repo, .{
                .who = who,
                .paths = specs,
                .keep_index = c == .stash_keep_index,
                .untracked = switch (c) {
                    .stash_untracked => .include,
                    .stash_all => .all,
                    else => .none,
                },
                .grants = .none,
            }),
        }
    }
};

test "add, clean, rm and stash take by an attr: pathspec what git's take" {
    const io = testing.io;
    const gpa = testing.allocator;
    for (std.enums.values(Changing)) |command| for (asked) |specs| for ([_]Files{ .standing, .gone }) |files| {
        errdefer std.debug.print("{t} {f}, the files {t}\n", .{ command, std.json.fmt(specs, .{}), files });
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var theirs = try testgit.Repo.copyOfKept(gpa, io, fixture, .{io});
        defer theirs.deinit();
        var ours = try testgit.Repo.copyOfKept(gpa, io, fixture, .{io});
        defer ours.deinit();
        for ([_]*testgit.Repo{ &theirs, &ours }) |git| {
            try git.writeFile(io, ".git/info/exclude", "*.log\nbuilt/\n");
            try git.writeFile(io, "a.c", "staged\n");
            try git.writeFile(io, "low/d.txt", "staged\n");
            try git.exec(io, &.{ "add", "a.c", "low/d.txt" });
            for ([_][]const u8{ "a.h", "low/d.txt", "other/f.c", "b.txt" }) |path| try git.writeFile(io, path, "changed\n");
            // Untracked: loose, in a directory the index has, in one it has
            // not, in one of those with the attribute, and ignored.
            for ([_][]const u8{ "loose.c", "loose.txt", "low/new.c", "low/new.h", "new/u.c", "new/u.h", "new/u.txt", "kept/u.c", "kept/u.txt", "a.log", "built/u.c" }) |path| try git.writeFile(io, path, "new\n");
            try arrange(io, git, files);
        }
        const of_git = askedOfGit(specs, files);
        var told = try theirs.capture(io, try std.mem.concat(arena, []const u8, &.{ command.typed(), if (files == .gone) try command.askedByName(arena, io, &theirs, of_git) else of_git }));
        defer told.deinit(gpa);
        const answered = command.run(io, &ours, specs);
        if ((told.code != 0) != std.meta.isError(answered)) {
            std.debug.print("git ended in {d}: {s}relic: {any}\n", .{ told.code, told.stderr, answered });
            return error.TestUnexpectedResult;
        }
        try testing.expectEqualStrings(try everything(arena, io, &theirs), try everything(arena, io, &ours));
    };
}

test "a pathspec with an attr: item and nobody to ask says so, and one without asks nobody" {
    const io = testing.io;
    const gpa = testing.allocator;
    var alone = try pathspec.parse(gpa, &.{":(attr:foo)*.c"});
    defer alone.deinit();
    try testing.expect(alone.asksAttributes());
    try expect.failure(error.PathspecWithoutAttributes, alone.matches(io, "a.c"));
    try testing.expect(!try alone.matches(io, "a.h"));

    var git = try testgit.Repo.copyOfKept(gpa, io, fixture, .{io});
    defer git.deinit();
    var repo = try Repository.open(gpa, io, git.dir, .{ .discover = false });
    defer repo.deinit(io);
    var plain = try repo.parsePathspec(gpa, io, &.{ "*.c", ":(exclude)low" }, .working_tree);
    defer plain.deinit();
    try testing.expect(!plain.asksAttributes());
    try testing.expect(plain.reader == null);
}

test "an allocation that fails as an attr: pathspec is parsed or asked leaves nothing behind" {
    const io = testing.io;
    const gpa = testing.allocator;
    var git = try testgit.Repo.copyOfKept(gpa, io, fixture, .{io});
    defer git.deinit();
    var repo = try Repository.open(gpa, io, git.dir, .{ .discover = false });
    defer repo.deinit(io);
    try testing.checkAllAllocationFailures(gpa, struct {
        fn one(failing: Allocator, at: Io, of: *Repository) !void {
            var parsed = try of.parsePathspec(failing, at, &.{ ":(attr:foo bar=x)", ":(exclude,attr:baz)low" }, .working_tree);
            defer parsed.deinit();
            try testing.expect(try parsed.matches(at, "other/f.c"));
            try testing.expect(!try parsed.matches(at, "low/d.txt"));
        }
    }.one, .{ io, &repo });
}

fn named(io: Io, repo: *Repository, name: []const u8) !Oid {
    return rev_parse.resolve(testing.allocator, io, repo.revisionSource(), name, .{});
}

/// The files with their bytes, the index, and the trees of a stash.
fn everything(arena: Allocator, io: Io, git: *testgit.Repo) ![]const u8 {
    var files: std.ArrayList([]const u8) = .empty;
    var walker = try git.dir.walkSelectively(arena);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (std.mem.eql(u8, entry.path, ".git")) continue;
        const path = try arena.dupe(u8, entry.path);
        std.mem.replaceScalar(u8, path, '\\', '/');
        if (entry.kind == .directory) {
            try walker.enter(io, entry);
            try files.append(arena, try arena.print("{s}/\n", .{path}));
        } else try files.append(arena, try arena.print("{s}: {s}", .{ path, try git.dir.readFileAlloc(io, path, arena, .unlimited) }));
    }
    order.bytes([]const u8, files.items);
    var out: std.ArrayList(u8) = .empty;
    for (files.items) |line| try out.appendSlice(arena, line);
    for ([_][]const []const u8{
        &.{ "ls-files", "--stage" },
        &.{ "ls-tree", "-r", "stash@{0}" },
        &.{ "ls-tree", "-r", "stash@{0}^2" },
        &.{ "ls-tree", "-r", "stash@{0}^3" },
    }) |args| {
        var told = try git.capture(io, args);
        defer told.deinit(testing.allocator);
        try told.expectEnd(&.{ 0, 128 });
        try out.print(arena, "{s}\n{s}", .{ args[args.len - 1], told.stdout });
    }
    return out.items;
}
