//! A working tree that has not the `.gitattributes` or `.gitignore` its
//! index has, beside git: gone, left out by `skip-worktree`, a link, or
//! closed to this process. git then reads the index's copy, some commands
//! always, some never, and an ignore file's only under `skip-worktree`.
//! Each command runs in two copies of one repository, git's in one and
//! relic's in the other, and the files, the index and what was said must be
//! the same.

const std = @import("std");
const builtin = @import("builtin");
const expect = @import("shakedown").expect;
const Io = std.Io;
const Allocator = std.mem.Allocator;
const testing = std.testing;

const testgit = @import("git.zig");
const fs = @import("../fs/fs.zig");
const Oid = @import("../hash/hash.zig").Oid;
const object = @import("../object/object.zig");
const Repository = @import("../repo/repo.zig").Repository;
const worktree = @import("../checkout/checkout.zig");
const attributes = @import("../patterns.zig").attributes;
const pathspec = @import("../patterns/pathspec.zig");
const driver = @import("../diff/driver.zig");
const diff = @import("../diff/diff.zig");
const rev_parse = @import("../repo/rev_parse.zig");
const stash = @import("../commit/stash.zig");
const merging = @import("../commit/merging.zig");
const sequencer = @import("../commit/sequencer.zig");
const reset = @import("../worktree/reset.zig");
const clean = @import("../clean.zig");
const grep = @import("../grep.zig");
const apply = @import("../patch/apply.zig");
const order = @import("../text.zig").order;
const rule_files = @import("../index/rule_files.zig");

const who: object.Signature = .{ .name = "T", .email = "t@example.com", .when_secs = 1_700_000_000, .offset_minutes = 0 };

/// How the files that say something are not there.
const Way = struct {
    stands: enum { nothing, link, closed },
    skipped: bool,

    const gone: Way = .{ .stands = .nothing, .skipped = false };
    const left_out: Way = .{ .stands = .nothing, .skipped = true };
    const all = [_]Way{
        gone,
        left_out,
        .{ .stands = .link, .skipped = false },
        .{ .stands = .link, .skipped = true },
        .{ .stands = .closed, .skipped = false },
        .{ .stands = .closed, .skipped = true },
    };

    /// Whether this system can make it so: no Windows permission closes a
    /// file as a mode does, and a link there wants a right of its own.
    fn possible(way: Way) bool {
        return way.stands == .nothing or builtin.target.os.tag != .windows;
    }

    fn make(way: Way, io: Io, git: *testgit.Repo) !void {
        for (sayers) |path| {
            if (way.skipped) try git.exec(io, &.{ "update-index", "--skip-worktree", path });
            switch (way.stands) {
                .nothing => try git.dir.deleteFile(io, path),
                .link => {
                    try git.dir.deleteFile(io, path);
                    try git.dir.symLink(io, "s.txt", path, .{});
                },
                .closed => {
                    try git.writeFile(io, path, "");
                    try git.dir.setFilePermissions(io, path, @fromBackingInt(@intCast(@as(std.posix.mode_t, 0))), .{});
                    // Root reads it all the same.
                    if (git.dir.openFile(io, path, .{})) |file| {
                        file.close(io);
                        return error.SkipZigTest;
                    } else |_| {}
                },
            }
        }
    }
};

const sayers = [_][]const u8{ ".gitattributes", ".gitignore", "sub/.gitattributes", "sub/.gitignore" };
const taken_in = [_][]const u8{ "x.txt", "sub/x.txt" };
const written = [_][]const u8{ "e.txt", "sub/e.txt" };

const said_of_files =
    \\x.txt text
    \\e.txt text eol=crlf
    \\k.txt conflict-marker-size=9
    \\b.txt binary
    \\w.txt whitespace=-trailing-space
    \\
;

/// `main` and `side` from one commit, apart in `e.txt` and, on both, in
/// `k.txt`; `other` has another `.gitattributes`.
fn fixture(gpa: Allocator, io: Io) !testgit.Repo {
    var git = try testgit.Repo.init(gpa, io, &.{});
    errdefer git.deinit();
    for ([_][]const u8{ "", "sub/" }) |under| {
        try write(io, &git, under, ".gitattributes", said_of_files);
        try write(io, &git, under, ".gitignore", "*.log\nbuilt/\n");
        for ([_][]const u8{ "s.txt", "x.txt", "e.txt", "k.txt", "b.txt", "w.txt" }) |name| try write(io, &git, under, name, "one\n");
    }
    try git.exec(io, &.{ "add", "-A" });
    try git.exec(io, &.{ "commit", "-q", "-m", "one" });
    try git.exec(io, &.{ "checkout", "-q", "-b", "other" });
    for ([_][]const u8{ "", "sub/" }) |under| {
        try write(io, &git, under, ".gitattributes", "e.txt text eol=lf\ns.txt text eol=crlf\n");
        try write(io, &git, under, "s.txt", "other\n");
        try write(io, &git, under, "e.txt", "other\n");
    }
    try git.exec(io, &.{ "commit", "-q", "-am", "other" });
    try git.exec(io, &.{ "checkout", "-q", "main" });
    try git.exec(io, &.{ "checkout", "-q", "-b", "side" });
    for ([_][]const u8{ "", "sub/" }) |under| {
        try write(io, &git, under, "e.txt", "side\r\n");
        try write(io, &git, under, "k.txt", "side\n");
    }
    try git.exec(io, &.{ "commit", "-q", "-am", "side" });
    try git.exec(io, &.{ "checkout", "-q", "main" });
    for ([_][]const u8{ "", "sub/" }) |under| try write(io, &git, under, "k.txt", "main\n");
    try git.exec(io, &.{ "commit", "-q", "-am", "main" });
    return git;
}

fn write(io: Io, git: *testgit.Repo, under: []const u8, name: []const u8, bytes: []const u8) !void {
    var buffer: [64]u8 = undefined;
    try git.writeFile(io, try std.mem.print(&buffer, "{s}{s}", .{ under, name }), bytes);
}

const Command = enum {
    /// `git add x.txt sub/x.txt`.
    add_paths,
    /// `git add -A`, which has the files that are gone out of the index
    /// before it takes the others in.
    add_all,
    status,
    /// `git diff --name-only`: what differs but for its line endings, which
    /// git's status goes by the size for.
    changes,
    /// `git ls-files --cached --others --exclude-standard`.
    list,
    clean,
    stash,
    stash_untracked,
    /// `git checkout -- e.txt`.
    checkout_paths,
    /// `git checkout side -- e.txt`.
    checkout_paths_of,
    /// `git checkout other -- .`, whose `.gitattributes` comes with it.
    checkout_all_of,
    /// `git checkout side`, to files its own `.gitattributes` say how to
    /// write.
    checkout_branch,
    reset_hard,
    /// `git apply`, and with `--index`.
    apply,
    apply_index,
    merge,
    pick,
    grep,
    grep_cached,
    /// `git grep one main`, which reads no index.
    grep_tree,

    /// What it is asked with, beyond the files that are not there.
    fn prepare(c: Command, io: Io, git: *testgit.Repo) !void {
        switch (c) {
            .add_paths, .add_all, .stash => for (taken_in) |path| try git.writeFile(io, path, "a\r\nb\r\n"),
            // As the index has it, but for the line endings.
            .changes => for (taken_in) |path| try git.writeFile(io, path, "one\r\n"),
            .checkout_paths, .checkout_paths_of => for (written) |path| try git.dir.deleteFile(io, path),
            // As no `.gitattributes` would have it.
            .apply => for (written) |path| try git.writeFile(io, path, "one\n"),
            else => {},
        }
        // Written anew, so that both read it.
        if (c == .add_all) for (written) |path| try git.writeFile(io, path, "one\r\n");
        switch (c) {
            .add_all, .status, .list, .clean, .stash_untracked => for ([_][]const u8{ "", "sub/" }) |under| {
                try write(io, git, under, "a.log", "log\n");
                try write(io, git, under, "new", "new\n");
                try write(io, git, under, "built/new", "built\n");
            },
            else => {},
        }
    }

    fn typed(c: Command) []const []const u8 {
        return switch (c) {
            .add_paths => &.{ "add", "--", "x.txt", "sub/x.txt" },
            .add_all => &.{ "add", "-A" },
            .status => &.{ "status", "--porcelain=v1", "--no-renames", "--untracked-files=all" },
            .changes => &.{ "diff", "--name-only" },
            .list => &.{ "ls-files", "--cached", "--others", "--exclude-standard", "--deduplicate" },
            .clean => &.{ "clean", "-f", "-d", "-q" },
            .stash => &.{ "stash", "push", "-q" },
            .stash_untracked => &.{ "stash", "push", "-q", "-u" },
            .checkout_paths => &.{ "checkout", "-q", "--", "e.txt", "sub/e.txt" },
            .checkout_paths_of => &.{ "checkout", "-q", "side", "--", "e.txt", "sub/e.txt" },
            .checkout_all_of => &.{ "checkout", "-q", "other", "--", "." },
            .checkout_branch => &.{ "checkout", "-q", "side" },
            .reset_hard => &.{ "reset", "-q", "--hard", "side" },
            .apply => &.{ "apply", ".git/p" },
            .apply_index => &.{ "apply", "--index", ".git/p" },
            .merge => &.{ "merge", "-q", "side" },
            .pick => &.{ "cherry-pick", "side" },
            .grep => &.{ "grep", "one" },
            .grep_cached => &.{ "grep", "--cached", "one" },
            .grep_tree => &.{ "grep", "one", "main" },
        };
    }

    /// relic's, with what it says in git's words where the command is one
    /// that says something.
    fn run(c: Command, arena: Allocator, io: Io, git: *testgit.Repo) ![]const u8 {
        const gpa = testing.allocator;
        var repo = try Repository.open(gpa, io, git.dir, .{ .discover = false });
        defer repo.deinit(io);
        const db = repo.objectDatabase();
        const wt = repo.workDirectory().?;
        var state = try repo.loadWorktree(io, .{ .filters = .none });
        defer state.deinit(io);
        var out: Io.Writer.Allocating = .init(arena);
        const w = &out.writer;
        switch (c) {
            .add_paths, .add_all, .checkout_paths, .checkout_paths_of, .checkout_all_of, .checkout_branch, .reset_hard => {
                var locked = try repo.lockIndex(io);
                defer locked.deinit(io);
                const index = &locked.index;
                switch (c) {
                    .add_all => _ = try worktree.addAll(gpa, io, wt, .{ .index = index, .db = db }, .{ .rules = state.rules(), .programs = null }),
                    .add_paths => {
                        var spec = try pathspec.parse(gpa, &taken_in);
                        defer spec.deinit();
                        _ = try worktree.addAll(gpa, io, wt, .{ .index = index, .db = db }, .{ .rules = state.rules(), .programs = null, .paths = &spec });
                    },
                    .checkout_branch => _ = try worktree.checkout(gpa, io, wt, .{ .index = index, .db = db, .tree = try named(io, &repo, "side^{tree}"), .mode = .{ .switch_from = try repo.headTree(io) } }, .{ .rules = state.rules(), .programs = null }),
                    .reset_hard => try reset.toTree(gpa, io, &repo, .{ .index = index, .tree = try named(io, &repo, "side^{tree}"), .mode = .hard, .grants = .none }),
                    else => {
                        var writes: std.ArrayList(worktree.PathWrite) = .empty;
                        if (c == .checkout_paths) {
                            for (written) |path| {
                                const entry = index.find(path).?;
                                try writes.append(arena, .{ .path = path, .blob = .{ .mode = entry.mode, .oid = entry.oid } });
                            }
                        } else {
                            var of_tree = try worktree.flatten(arena, io, db, try named(io, &repo, if (c == .checkout_all_of) "other^{tree}" else "side^{tree}"));
                            var it = of_tree.iterator();
                            while (it.next()) |entry| {
                                const one = c == .checkout_all_of or for (written) |path| {
                                    if (std.mem.eql(u8, path, entry.key_ptr.*)) break true;
                                } else false;
                                // git leaves an entry that is the tree's as it is, its
                                // mark too, and with it no file to write.
                                const kept = if (index.find(entry.key_ptr.*)) |now| now.skip_worktree and now.oid.eql(entry.value_ptr.oid) else false;
                                if (one and !kept) try writes.append(arena, .{ .path = entry.key_ptr.*, .blob = .{ .mode = entry.value_ptr.mode, .oid = entry.value_ptr.oid } });
                            }
                            std.mem.sortUnstable(worktree.PathWrite, writes.items, {}, struct {
                                fn before(_: void, a: worktree.PathWrite, b: worktree.PathWrite) bool {
                                    return std.mem.lessThan(u8, a.path, b.path);
                                }
                            }.before);
                        }
                        _ = try worktree.writePaths(gpa, io, wt, .{ .index = index, .db = db, .writes = writes.items, .force = true, .replace_directories = true }, .{ .rules = state.rules(), .programs = null });
                    },
                }
                try locked.commit(io);
            },
            .status, .changes, .list => {
                var index = try repo.openIndex(io);
                defer index.deinit();
                if (c != .list) {
                    var status = try worktree.status(gpa, io, wt, .{ .index = &index, .db = db }, .{ .rules = state.rules(), .head_tree = try repo.headTree(io), .untracked = if (c == .status) .all else .no, .changed_content = c == .changes, .programs = null });
                    defer status.deinit();
                    for (status.entries) |entry| try w.print("{s}\n", .{entry.path});
                } else {
                    var listing = try worktree.list(gpa, io, wt, .{ .index = &index, .db = db }, state.rules());
                    defer listing.deinit();
                    for (listing.paths) |path| try w.print("{s}\n", .{path});
                }
            },
            .clean => {
                var outcome = try clean.clean(gpa, io, &repo, .{ .force = .yes, .directories = true });
                defer outcome.deinit();
            },
            .stash, .stash_untracked => _ = (try stash.push(io, &repo, .{ .who = who, .untracked = if (c == .stash) .none else .include, .grants = .none })).?,
            .apply, .apply_index => {
                const patch = try git.readFile(io, ".git/p");
                defer gpa.free(patch);
                var outcome = try apply.apply(gpa, io, &repo, patch, .{ .target = if (c == .apply) .worktree else .index, .grants = .none });
                defer outcome.deinit();
                try testing.expect(outcome.clean());
            },
            .merge => {
                var outcome = try merging.start(gpa, io, &repo, try merging.resolve(gpa, io, &repo, "side"), .{ .who = who, .grants = .none });
                defer outcome.deinit();
            },
            .pick => {
                var outcome = try sequencer.pick(gpa, io, &repo, &.{try named(io, &repo, "side^{commit}")}, .{ .who = who, .grants = .none });
                defer outcome.deinit();
            },
            .grep, .grep_cached, .grep_tree => _ = try grep.grep(gpa, io, w, &repo, .{ .patterns = &.{"one"}, .source = switch (c) {
                .grep => .worktree,
                .grep_cached => .index,
                else => .{ .tree = .{ .oid = try named(io, &repo, "main^{commit}"), .name = "main" } },
            } }),
        }
        return out.written();
    }

    /// What git said that relic's answer is to have: of its status the
    /// paths, and nothing of what it tells of its progress.
    fn said(c: Command, arena: Allocator, text: []const u8) ![]const u8 {
        switch (c) {
            .status => {},
            .changes, .list, .grep, .grep_cached, .grep_tree => return text,
            else => return "",
        }
        var out: std.ArrayList(u8) = .empty;
        var lines = std.mem.tokenizeScalar(u8, text, '\n');
        while (lines.next()) |line| try out.print(arena, "{s}\n", .{line[3..]});
        return out.items;
    }
};

fn named(io: Io, repo: *Repository, name: []const u8) !Oid {
    return rev_parse.resolve(testing.allocator, io, repo.revisionSource(), name, .{});
}

/// Everything a command may have changed: each file with its bytes, the
/// index, and the trees of a stash.
fn everything(arena: Allocator, io: Io, git: *testgit.Repo) ![]const u8 {
    var files: std.ArrayList([]const u8) = .empty;
    var walker = try git.dir.walkSelectively(arena);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (std.mem.eql(u8, entry.path, ".git")) continue;
        const path = try arena.dupe(u8, entry.path);
        std.mem.replaceScalar(u8, path, '\\', '/');
        switch (entry.kind) {
            .directory => {
                try walker.enter(io, entry);
                try files.append(arena, try arena.print("{s}/", .{path}));
            },
            .file => try files.append(arena, try arena.print("{s} {f}", .{ path, std.zig.fmtString(git.dir.readFileAlloc(io, path, arena, .unlimited) catch |err| @errorName(err)) })),
            else => try files.append(arena, try arena.print("{s} {t}", .{ path, entry.kind })),
        }
    }
    order.bytes([]const u8, files.items);
    var out: std.ArrayList(u8) = .empty;
    for (files.items) |line| try out.print(arena, "{s}\n", .{line});
    try out.appendSlice(arena, try asked(arena, io, git, &.{ "ls-files", "--stage", "-t" }));
    for ([_][]const u8{ "stash@{0}", "stash@{0}^2", "stash@{0}^3" }) |of| {
        try out.print(arena, "{s}\n{s}", .{ of, try ended(arena, io, git, &.{ "ls-tree", "-r", of }, &.{ 0, 128 }) });
    }
    return out.items;
}

/// What git says.
fn asked(arena: Allocator, io: Io, git: *testgit.Repo, args: []const []const u8) ![]const u8 {
    return ended(arena, io, git, args, &.{0});
}

/// What git says where it may end in any of `codes`: 128, and nothing said,
/// where there is no stash.
fn ended(arena: Allocator, io: Io, git: *testgit.Repo, args: []const []const u8, codes: []const u8) ![]const u8 {
    var told = try git.capture(io, args);
    defer told.deinit(testing.allocator);
    try told.expectEnd(codes);
    return arena.dupe(u8, told.stdout);
}

fn same(comptime commands: []const Command, ways: []const Way) !void {
    const io = testing.io;
    const gpa = testing.allocator;
    var apart: usize = 0;
    for (commands) |command| for (ways) |way| {
        if (!way.possible()) continue;
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var theirs = try testgit.Repo.copyOfKept(gpa, io, fixture, .{io});
        defer theirs.deinit();
        var ours = try testgit.Repo.copyOfKept(gpa, io, fixture, .{io});
        defer ours.deinit();
        for ([_]*testgit.Repo{ &theirs, &ours }) |git| {
            if (command == .apply or command == .apply_index) {
                try git.writeFile(io, ".git/p", try asked(arena, io, git, &.{ "diff", "main", "side", "--", "e.txt", "sub/e.txt" }));
            }
            try way.make(io, git);
            try command.prepare(io, git);
        }
        var told = try theirs.capture(io, command.typed());
        defer told.deinit(gpa);
        const git_said = try command.said(arena, told.stdout);
        // What git stops at with the index and the files as they were, relic
        // does too. A merge and a pick stop in a conflict, and say so.
        const stopped = told.code != 0 and command != .merge and command != .pick;
        const answered = command.run(arena, io, &ours);
        if (stopped != std.meta.isError(answered)) {
            std.debug.print("apart: {t} {t} skipped {}: git {d} {s} relic {any}\n", .{ command, way.stands, way.skipped, told.code, told.stderr, answered });
            apart += 1;
            continue;
        }
        const relic_said = answered catch "";
        for ([_][2][]const u8{
            .{ try sorted(arena, git_said), try sorted(arena, relic_said) },
            .{ try everything(arena, io, &theirs), try everything(arena, io, &ours) },
        }) |both| {
            if (std.mem.eql(u8, both[0], both[1])) continue;
            apart += 1;
            std.debug.print("apart: {t} {t} skipped {}\n", .{ command, way.stands, way.skipped });
            var git_lines = std.mem.splitScalar(u8, both[0], '\n');
            while (git_lines.next()) |line| if (std.mem.find(u8, both[1], line) == null) std.debug.print("  git   {s}\n", .{line});
            var relic_lines = std.mem.splitScalar(u8, both[1], '\n');
            while (relic_lines.next()) |line| if (std.mem.find(u8, both[0], line) == null) std.debug.print("  relic {s}\n", .{line});
        }
    };
    try expect.equal(0, apart);
}

fn sorted(arena: Allocator, text: []const u8) ![]const u8 {
    var lines: std.ArrayList([]const u8) = .empty;
    var it = std.mem.tokenizeScalar(u8, text, '\n');
    while (it.next()) |line| try lines.append(arena, line);
    order.bytes([]const u8, lines.items);
    // A path out of the index and in the working tree is two lines of git's
    // status.
    var once: std.ArrayList([]const u8) = .empty;
    for (lines.items, 0..) |line, i| if (i == 0 or !std.mem.eql(u8, line, lines.items[i - 1])) try once.append(arena, line);
    return std.mem.join(arena, "\n", once.items);
}

test "files are taken in and listed by the .gitattributes and .gitignore the index has" {
    try same(&.{ .add_paths, .add_all, .list, .clean }, &Way.all);
    // A file of the index's closed to this process is no question of what
    // another is taken by.
    try same(&.{ .status, .changes }, Way.all[0..4] ++ Way.all[5..6]);
}

test "a stash takes files in by the .gitattributes and .gitignore the index has" {
    try same(&.{ .stash, .stash_untracked }, &.{ .gone, .left_out });
}

test "files are written by the .gitattributes the index has" {
    try same(&.{ .checkout_paths, .checkout_paths_of, .checkout_all_of, .checkout_branch, .reset_hard }, &.{ .gone, .left_out });
}

test "a patch is applied by the .gitattributes of the index it is applied to, and by none without one" {
    try same(&.{ .apply, .apply_index }, &.{ .gone, .left_out });
}

test "a merge and a pick write by the .gitattributes the index has and merge by none" {
    try same(&.{ .merge, .pick }, &.{ .gone, .left_out });
}

test "a grep reads the .gitattributes of the index it greps and none under a tree" {
    try same(&.{ .grep, .grep_cached, .grep_tree }, &.{ .gone, .left_out });
}

/// What became of the index's own `.gitattributes`.
const Copy = enum { too_large, unmerged, missing, damaged };

test "an index's .gitattributes that is too large on the disk, unmerged, missing or damaged answers as git does" {
    const io = testing.io;
    const gpa = testing.allocator;
    for (std.enums.values(Copy)) |copy| {
        errdefer std.debug.print("{t}\n", .{copy});
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var git = try testgit.Repo.copyOfKept(gpa, io, fixture, .{io});
        defer git.deinit();
        const hex = std.mem.trim(u8, try asked(arena, io, &git, &.{ "rev-parse", ":.gitattributes" }), "\r\n");
        const loose = try arena.print(".git/objects/{s}/{s}", .{ hex[0..2], hex[2..] });
        try git.dir.deleteFile(io, ".gitattributes");
        switch (copy) {
            .too_large => {
                const file = try git.dir.createFile(io, ".gitattributes", .{});
                defer file.close(io);
                try file.setLength(io, 101 * 1024 * 1024);
            },
            .unmerged => {
                try git.writeFile(io, ".git/theirs", "x.txt -text\n");
                const other = std.mem.trim(u8, try asked(arena, io, &git, &.{ "hash-object", "-w", ".git/theirs" }), "\r\n");
                const stages = try git.runInput(io, &.{ "update-index", "--index-info" }, try arena.print("0 {s}\t.gitattributes\n100644 {s} 1\t.gitattributes\n100644 {s} 2\t.gitattributes\n100644 {s} 3\t.gitattributes\n", .{ hex, other, hex, other }));
                gpa.free(stages);
            },
            // `sub/.gitattributes` is the same blob.
            .missing, .damaged => {
                // git leaves an object read-only, which Windows does not
                // delete as it is.
                try fs.deleteFile(io, git.dir, loose);
                if (copy == .damaged) try git.writeFile(io, loose, "bad\n");
            },
        }
        try git.writeFile(io, "x.txt", "a\r\nb\r\n");
        var repo = try Repository.open(gpa, io, git.dir, .{ .discover = false });
        defer repo.deinit(io);
        var index = try repo.openIndex(io);
        defer index.deinit();
        var state = try repo.loadWorktree(io, .{ .filters = .none });
        defer state.deinit(io);
        var spec = try pathspec.parse(gpa, &.{"x.txt"});
        defer spec.deinit();
        const taken = worktree.addAll(gpa, io, git.dir, .{ .index = &index, .db = repo.objectDatabase() }, .{ .rules = state.rules(), .programs = null, .paths = &spec });
        var told = try git.capture(io, &.{ "add", "--", "x.txt" });
        defer told.deinit(gpa);
        if (told.code != 0) {
            try expect.equal(.damaged, copy);
            try testing.expectError(error.CorruptLooseObject, taken);
            continue;
        }
        _ = try taken;
        const theirs = std.mem.trim(u8, try asked(arena, io, &git, &.{ "rev-parse", ":x.txt" }), "\r\n");
        try testing.expectEqualStrings(theirs, try arena.print("{f}", .{index.find("x.txt").?.oid}));
    }
}

test "a .gitattributes in a directory the index has as one entry is read from its tree" {
    const io = testing.io;
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    var git = try testgit.Repo.copyOfKept(gpa, io, fixture, .{io});
    defer git.deinit();
    try git.exec(io, &.{ "sparse-checkout", "set", "--cone", "--sparse-index", "none" });
    var repo = try Repository.open(gpa, io, git.dir, .{ .discover = false });
    defer repo.deinit(io);
    var index = try repo.openIndex(io);
    defer index.deinit();
    try testing.expect(index.find("sub/").?.isSparseDirectory());
    const behind = rule_files.behind(&index, repo.objectDatabase());
    const copy = (try behind.find(io, "sub/.gitattributes")).?;
    const bytes = (try behind.read(gpa, io, copy)).?;
    defer gpa.free(bytes);
    try testing.expectEqualStrings(said_of_files, bytes);
    try testing.expect(try behind.find(io, "sub/.gitmodules") == null);
}

test "a diff's drivers and whitespace rule are the index's where it is given" {
    const io = testing.io;
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var git = try testgit.Repo.copyOfKept(gpa, io, fixture, .{io});
    defer git.deinit();
    try Way.gone.make(io, &git);
    for ([_][]const u8{ "sub/b.txt", "sub/w.txt" }) |path| try git.writeFile(io, path, "two \n");
    try testing.expect(std.mem.find(u8, try asked(arena, io, &git, &.{ "diff", "--", "sub/b.txt" }), "Binary files") != null);
    try testing.expectEqualStrings("", try asked(arena, io, &git, &.{ "diff", "--check", "--", "sub/w.txt" }));
    var repo = try Repository.open(gpa, io, git.dir, .{ .discover = false });
    defer repo.deinit(io);
    var index = try repo.openIndex(io);
    defer index.deinit();
    for ([_]?attributes.Behind{ rule_files.behind(&index, repo.objectDatabase()), null }) |behind| {
        var attrs = try repo.loadAttrs(io);
        defer attrs.deinit();
        const drivers: driver.Drivers = .{ .attrs = &attrs, .work_dir = .of(git.dir), .behind = behind, .config = repo.configuration() };
        try expect.equal(behind != null, try drivers.isBinary(arena, io, .{ .path = "sub/b.txt", .mode = .file }, "two \n"));
        const rule: diff.WhitespaceRule = .{ .attrs = &attrs, .work_dir = .of(git.dir), .behind = behind };
        const plain: diff.WhitespaceRule = .{};
        try expect.equal(behind == null, try rule.of(arena, io, "sub/w.txt") == plain.configured);
    }
}
