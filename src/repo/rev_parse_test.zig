//! `rev_parse` against `git rev-parse`: the same expressions, the same
//! objects or the same refusal.

const std = @import("std");
const expect = @import("shakedown").expect;
const shakedown = @import("shakedown");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const hash = @import("../hash/hash.zig");
const gitdate = @import("../text.zig").date;
const rev_parse = @import("rev_parse.zig");
const Repository = @import("repo.zig").Repository;
const rev_walk = @import("../walk/walk.zig");

const Oid = hash.Oid;
const testing = std.testing;
const testgit = @import("../testing/git.zig");

test "every expression reads as git rev-parse reads it" {
    const gpa = testing.allocator;
    const io = testing.io;
    var r = try testgit.Repo.init(gpa, io, &.{});
    defer r.deinit();
    // Each commit a minute after the last, so the date order has no ties.
    var clock: u64 = 1_700_000_000;
    for (0..4) |i| {
        clock += 60;
        var date: [32]u8 = undefined;
        try r.isolated.?.put("GIT_COMMITTER_DATE", try std.mem.print(&date, "{d} +0000", .{clock}));
        var name: [16]u8 = undefined;
        const file = try std.mem.print(&name, "f{d}", .{i});
        try r.writeFile(io, file, file);
        try r.writeFile(io, "dir/deep", file);
        try r.exec(io, &.{ "add", "-A" });
        var msg: [32]u8 = undefined;
        try r.exec(io, &.{ "commit", "-q", "-m", try std.mem.print(&msg, "change number {d}", .{i}) });
    }
    try r.exec(io, &.{ "tag", "light", "HEAD~2" });
    try r.exec(io, &.{ "tag", "-a", "-m", "annotated", "v1", "HEAD~1" });
    clock += 60;
    var side_date: [32]u8 = undefined;
    try r.isolated.?.put("GIT_COMMITTER_DATE", try std.mem.print(&side_date, "{d} +0000", .{clock}));
    try r.exec(io, &.{ "checkout", "-q", "-b", "side", "HEAD~2" });
    try r.writeFile(io, "side", "side");
    try r.exec(io, &.{ "add", "side" });
    try r.exec(io, &.{ "commit", "-q", "-m", "side work" });
    try r.exec(io, &.{ "checkout", "-q", "main" });
    clock += 60;
    var merge_date: [32]u8 = undefined;
    try r.isolated.?.put("GIT_COMMITTER_DATE", try std.mem.print(&merge_date, "{d} +0000", .{clock}));
    try r.exec(io, &.{ "merge", "-q", "--no-edit", "side" });
    try r.exec(io, &.{ "checkout", "-q", "side" });
    try r.exec(io, &.{ "checkout", "-q", "main" });
    try r.addRemote(io, "origin", "https://example.invalid/r.git");
    try r.exec(io, &.{ "update-ref", "refs/remotes/origin/main", "HEAD~1" });
    try r.exec(io, &.{ "symbolic-ref", "refs/remotes/origin/HEAD", "refs/remotes/origin/main" });
    try r.setConfig(io, "branch.main.remote", "origin");
    try r.setConfig(io, "branch.main.merge", "refs/heads/main");
    const short = try r.line(io, &.{ "rev-parse", "--short=7", "HEAD~2" });
    defer gpa.free(short);
    const described = try r.line(io, &.{ "describe", "--tags", "--long", "HEAD" });
    defer gpa.free(described);

    var repo = try Repository.open(gpa, io, r.dir, .{});
    defer repo.deinit(io);
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cases = [_][]const u8{
        "HEAD",                "@",             "main",            "side",            "refs/heads/side",
        "light",               "v1",            "v1^{}",           "v1^{commit}",     "v1^{tree}",
        "v1^{tag}",            "HEAD^",         "HEAD^1",          "HEAD^2",          "HEAD^0",
        "HEAD~",               "HEAD~3",        "HEAD^2~1",        "HEAD^{tree}",     "HEAD:f0",
        "HEAD:dir",            "HEAD:dir/deep", "HEAD~1:dir/deep", "v1:f1",           ":f0",
        ":0:dir/deep",         "HEAD@{0}",      "HEAD@{1}",        "main@{1}",        "@{1}",
        "@{-1}",               "@{-2}",         "@{u}",            "main@{upstream}", "@{push}",
        "origin/main",         "origin",        ":/number 2",      ":/^side",         ":/!-number",
        "HEAD^{/number [01]}", short,           described,         "HEAD:",           "light~1",
        "HEAD:dir/",
    };
    for (cases) |expr| {
        const theirs = r.line(io, &.{ "rev-parse", "--verify", "--quiet", expr }) catch |err| {
            std.debug.print("git refuses {s}: {}\n", .{ expr, err });
            return err;
        };
        defer gpa.free(theirs);
        const ours = rev_parse.resolve(gpa, io, repo.revisionSource(), expr, .{}) catch |err| {
            std.debug.print("relic refuses {s}: {}\n", .{ expr, err });
            return err;
        };
        var hex: [hash.max_hex_len]u8 = undefined;
        testing.expectEqualStrings(theirs, ours.hex(&hex)) catch |err| {
            std.debug.print("for {s}\n", .{expr});
            return err;
        };
    }
    // What git refuses is refused.
    for ([_][]const u8{ "nowhere", "HEAD~99", "HEAD^3", "HEAD:missing", "v1^{blob}", ":/no such message", "HEAD:f0/deep", "HEAD:/f0", "HEAD:dir//deep" }) |expr| {
        _ = try arena.alloc(u8, 1);
        const refused = if (rev_parse.resolve(gpa, io, repo.revisionSource(), expr, .{})) |_| false else |_| true;
        try testing.expect(refused);
    }
}

/// Expect `expr` to name here what `git rev-parse --verify` in `r` says it
/// names, or both to refuse it.
fn expectAsGit(r: *testgit.Repo, repo: *Repository, expr: []const u8) !void {
    const gpa = testing.allocator;
    const io = testing.io;
    errdefer std.debug.print("for {s}\n", .{expr});
    const reported = r.report_failures;
    r.report_failures = false;
    defer r.report_failures = reported;
    const theirs: ?[]u8 = r.line(io, &.{ "rev-parse", "--verify", "--quiet", expr }) catch |err| switch (err) {
        error.GitFailed => null,
        else => return err,
    };
    defer if (theirs) |t| gpa.free(t);
    const ours: ?Oid = rev_parse.resolve(gpa, io, repo.revisionSource(), expr, .{}) catch |err| switch (err) {
        error.BadRevision, error.AmbiguousRevision => null,
        else => return err,
    };
    var hex: [hash.max_hex_len]u8 = undefined;
    try testing.expectEqualStrings(theirs orelse "(refused)", if (ours) |oid| oid.hex(&hex) else "(refused)");
}

test "^{object} names an object that is here, as git has it: a whole name alone is none's to check" {
    const gpa = testing.allocator;
    const io = testing.io;
    var r = try testgit.Repo.init(gpa, io, &.{});
    defer r.deinit();
    try r.exec(io, &.{ "commit", "-q", "--allow-empty", "-m", "one" });
    try r.exec(io, &.{ "tag", "-a", "-m", "annotated", "v1" });
    var repo = try Repository.open(gpa, io, r.dir, .{});
    defer repo.deinit(io);
    const absent = "1234567890123456789012345678901234567890";
    for ([_][]const u8{ absent, absent ++ "^{object}", absent ++ "^{object}^{}", "v1^{object}", "HEAD^{object}", "HEAD^{tree}^{object}" }) |expr| {
        try expectAsGit(&r, &repo, expr);
    }
}

test "a reflog's count ends where the ref was made: past it nothing is named, as git refuses it" {
    const gpa = testing.allocator;
    const io = testing.io;
    var r = try testgit.Repo.init(gpa, io, &.{});
    defer r.deinit();
    for ([_][]const u8{ "one", "two" }) |message| {
        try r.exec(io, &.{ "commit", "-q", "--allow-empty", "-m", message });
        var repo = try Repository.open(gpa, io, r.dir, .{});
        defer repo.deinit(io);
        for ([_][]const u8{ "main@{0}", "main@{1}", "HEAD@{1}", "@{1}", "main@{2}", "HEAD@{2}", "@{2}", "main@{3}" }) |expr| try expectAsGit(&r, &repo, expr);
    }
    // A log whose first entries were expired says what its oldest replaced.
    try r.exec(io, &.{ "reflog", "delete", "main@{1}" });
    var repo = try Repository.open(gpa, io, r.dir, .{});
    defer repo.deinit(io);
    for ([_][]const u8{ "main@{0}", "main@{1}", "main@{2}" }) |expr| try expectAsGit(&r, &repo, expr);
    // An orphan branch's first commit replaced nothing in `HEAD`'s log
    // either, and the count goes on past it. Its own place is refused, where
    // git warns and gives what `HEAD` holds now.
    try r.exec(io, &.{ "checkout", "-q", "--orphan", "apart" });
    try r.exec(io, &.{ "commit", "-q", "--allow-empty", "-m", "three" });
    for ([_][]const u8{ "HEAD@{0}", "HEAD@{2}", "HEAD@{3}", "HEAD@{4}" }) |expr| try expectAsGit(&r, &repo, expr);
    try expect.failure(error.BadRevision, rev_parse.resolve(gpa, io, repo.revisionSource(), "HEAD@{1}", .{}));
}

test "a ref's log is the first there is among the refs of its name, HEAD's own for @{n} when detached, and @{0} needs no entry, in both ref formats as git has it" {
    try testgit.eachRefFormat(struct {
        fn run(format: testgit.RefFormat) anyerror!void {
            const gpa = testing.allocator;
            const io = testing.io;
            var r = try testgit.Repo.init(gpa, io, format.initArgs());
            defer r.deinit();
            for (0..4) |_| try r.exec(io, &.{ "commit", "-q", "--allow-empty", "-m", "on main" });
            // A tag is found before a branch, and has no log.
            try r.exec(io, &.{ "tag", "v1", "HEAD~3" });
            try r.exec(io, &.{ "branch", "v1", "HEAD~2" });
            try r.exec(io, &.{ "update-ref", "refs/heads/v1", "HEAD~1" });
            // One ref with a log of its own through another, one without.
            try r.exec(io, &.{ "symbolic-ref", "refs/heads/logged", "refs/heads/v1" });
            try r.exec(io, &.{ "-c", "core.logAllRefUpdates=false", "symbolic-ref", "refs/heads/alias", "refs/heads/v1" });
            try r.exec(io, &.{ "-c", "core.logAllRefUpdates=false", "branch", "unlogged" });
            // Two of the numbers are seconds. None is past an `int`, which git
            // reads them into: what one comes to is the compiler's to say.
            const exprs = [_][]const u8{
                "v1@{0}",       "v1@{1}",       "v1@{2}",        "tags/v1@{0}",   "heads/v1@{1}",
                "logged@{0}",   "logged@{1}",   "alias@{0}",     "alias@{1}",     "alias@{2}",
                "unlogged@{0}", "unlogged@{1}", "nowhere@{0}",   "@{0}",          "@{1}",
                "@{3}",         "@{9}",         "HEAD@{0}",      "HEAD@{1}",      "main@{0}",
                "main@{1}",     "@{u}",         "@{2000000000}", "@{1000000000}", "v1@{2000000000}",
            };
            try expectEachAsGit(&r, &exprs);
            try r.exec(io, &.{ "checkout", "-q", "--detach" });
            try r.exec(io, &.{ "commit", "-q", "--allow-empty", "-m", "on none" });
            try expectEachAsGit(&r, &exprs);
            try r.exec(io, &.{ "reflog", "expire", "--expire=now", "--all" });
            try expectEachAsGit(&r, &exprs);
            try r.exec(io, &.{ "-c", "core.logAllRefUpdates=false", "checkout", "-q", "unlogged" });
            try expectEachAsGit(&r, &exprs);
            try r.exec(io, &.{ "symbolic-ref", "HEAD", "refs/heads/unborn" });
            try expectEachAsGit(&r, &exprs);
        }
    }.run);
}

/// `expectAsGit` for each of `exprs`, in the repository as it is now.
fn expectEachAsGit(r: *testgit.Repo, exprs: []const []const u8) !void {
    const io = testing.io;
    var repo = try Repository.open(testing.allocator, io, r.dir, .{});
    defer repo.deinit(io);
    for (exprs) |expr| try expectAsGit(r, &repo, expr);
}

test "a commit at a shallow repository's boundary has no parents to name, as in git" {
    const gpa = testing.allocator;
    const io = testing.io;
    var r = try testgit.Repo.init(gpa, io, &.{});
    defer r.deinit();
    for ([_][]const u8{ "one", "two", "three" }) |message| try r.exec(io, &.{ "commit", "-q", "--allow-empty", "-m", message });
    // The boundary at HEAD~1, whose parent is still in the repository.
    const boundary = try r.line(io, &.{ "rev-parse", "HEAD~1" });
    defer gpa.free(boundary);
    const text = try gpa.print("{s}\n", .{boundary});
    defer gpa.free(text);
    try r.writeFile(io, ".git/shallow", text);
    var repo = try Repository.open(gpa, io, r.dir, .{});
    defer repo.deinit(io);
    for ([_][]const u8{ "HEAD^", "HEAD~1", "HEAD~2", "HEAD~1^", "HEAD^^1", "HEAD~1^0", "HEAD~1~0", "HEAD~1^2" }) |expr| try expectAsGit(&r, &repo, expr);
}

test "a suffix after another @{...} reads the ref the first one stands for, as git reads it" {
    const gpa = testing.allocator;
    const io = testing.io;
    var r = try testgit.Repo.init(gpa, io, &.{});
    defer r.deinit();
    for ([_][]const u8{ "one", "two" }) |message| try r.exec(io, &.{ "commit", "-q", "--allow-empty", "-m", message });
    try r.addRemote(io, "origin", "https://example.invalid/r.git");
    try r.setConfig(io, "branch.main.remote", "origin");
    try r.setConfig(io, "branch.main.merge", "refs/heads/main");
    try r.exec(io, &.{ "update-ref", "refs/remotes/origin/main", "HEAD~1" });
    try r.exec(io, &.{ "update-ref", "refs/remotes/origin/main", "HEAD" });
    try r.exec(io, &.{ "checkout", "-q", "-b", "side" });
    try r.exec(io, &.{ "commit", "-q", "--allow-empty", "-m", "three" });
    const cases = [_][]const u8{
        "@{-1}@{u}",
        "@{-1}@{upstream}",
        "@{-1}@{push}",
        "@{-1}@{0}",
        "@{-1}@{1}",
        "@{-1}@{2}",
        "main@{u}@{0}",
        "main@{u}@{1}",
        "main@{u}@{2}",
        "main@{push}@{1}",
        "@@{0}",
        "@@{1}",
        "@@{u}",
        "@{u}@{0}",
        "@{-1}@{-1}",
        "@{-9}@{u}",
        "@{-9}@{1}",
        "main@{u}@{u}",
        "@{-1}@{u}^",
    };
    {
        var repo = try Repository.open(gpa, io, r.dir, .{});
        defer repo.deinit(io);
        for (cases) |expr| try expectAsGit(&r, &repo, expr);
        // `dwimRef` takes the name the same way.
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const upstream = (try rev_parse.dwimRef(arena.allocator(), io, repo.revisionSource(), "@{-1}@{u}")).?;
        try testing.expectEqualStrings("refs/remotes/origin/main", upstream.ref);
    }
    try r.exec(io, &.{ "checkout", "-q", "main" });
    var repo = try Repository.open(gpa, io, r.dir, .{});
    defer repo.deinit(io);
    for (cases) |expr| try expectAsGit(&r, &repo, expr);
}

test ":/ searches from every ref and a detached HEAD, and from no other root ref, in both ref formats as git does" {
    try testgit.eachRefFormat(struct {
        fn run(format: testgit.RefFormat) anyerror!void {
            const gpa = testing.allocator;
            const io = testing.io;
            var r = try testgit.Repo.init(gpa, io, format.initArgs());
            defer r.deinit();
            const env = &r.isolated.?;
            // The commits a minute apart, so that the youngest is one.
            try env.put("GIT_COMMITTER_DATE", "1700000000 +0000");
            try r.exec(io, &.{ "commit", "-q", "--allow-empty", "-m", "fix the parser" });
            try env.put("GIT_COMMITTER_DATE", "1700000060 +0000");
            try r.exec(io, &.{ "checkout", "-q", "--detach" });
            try r.exec(io, &.{ "commit", "-q", "--allow-empty", "-m", "abandoned" });
            const abandoned = try r.line(io, &.{ "rev-parse", "HEAD" });
            defer gpa.free(abandoned);
            try r.exec(io, &.{ "checkout", "-q", "--detach", "main" });
            try r.exec(io, &.{ "update-ref", "ORIG_HEAD", abandoned });
            try env.put("GIT_COMMITTER_DATE", "1700000120 +0000");
            try r.exec(io, &.{ "commit", "-q", "--allow-empty", "-m", "fix the parser again" });
            var repo = try Repository.open(gpa, io, r.dir, .{});
            defer repo.deinit(io);
            for ([_][]const u8{ ":/again", ":/fix the parser", ":/abandoned" }) |expr| try expectAsGit(&r, &repo, expr);
        }
    }.run);
}

test ":<path> names a file under a directory a sparse index holds as one entry, as in git" {
    const gpa = testing.allocator;
    const io = testing.io;
    var r = try testgit.Repo.init(gpa, io, &.{});
    defer r.deinit();
    for ([_][]const u8{ "top", "in/x", "out/x", "out/deep/y" }) |path| try r.writeFile(io, path, path);
    try r.exec(io, &.{ "add", "-A" });
    try r.exec(io, &.{ "commit", "-q", "-m", "one" });
    try r.exec(io, &.{ "sparse-checkout", "set", "--cone", "--sparse-index", "in" });
    const listed_whole = try r.run(io, &.{ "ls-files", "--sparse" });
    defer gpa.free(listed_whole);
    try testing.expect(std.mem.find(u8, listed_whole, "out/\n") != null);
    var repo = try Repository.open(gpa, io, r.dir, .{});
    defer repo.deinit(io);
    for ([_][]const u8{ ":top", ":in/x", ":out/x", ":0:out/x", ":out/deep/y", ":out", ":out/", ":out/deep", ":out/deep/", ":out/x/", ":out/none", ":out/x/under", ":1:out/x", ":" }) |expr| {
        try expectAsGit(&r, &repo, expr);
    }
}

test "an abbreviation several objects begin with is the one its place asks for, as git picks it" {
    const gpa = testing.allocator;
    const io = testing.io;
    var r = try testgit.Repo.init(gpa, io, &.{});
    defer r.deinit();
    try r.writeFile(io, "f", "one\n");
    try r.exec(io, &.{ "add", "f" });
    try r.exec(io, &.{ "commit", "-q", "-m", "one" });
    const commit_text = try r.line(io, &.{ "rev-parse", "HEAD" });
    defer gpa.free(commit_text);
    const tree_text = try r.line(io, &.{ "rev-parse", "HEAD^{tree}" });
    defer gpa.free(tree_text);
    // A blob beginning with the tree's four digits, in one pack with it,
    // and one beginning with the commit's, loose.
    for ([_][]const u8{ tree_text, commit_text }, 0..) |text, i| {
        var buffer: [32]u8 = undefined;
        try r.writeFile(io, "twin", try testgit.textNamed(&buffer, "", text[0..4]));
        const twin = try r.line(io, &.{ "hash-object", "-w", "twin" });
        defer gpa.free(twin);
        try testing.expectEqualStrings(text[0..4], twin[0..4]);
        if (i == 0) {
            try r.exec(io, &.{ "update-ref", "refs/keep/twin", twin });
            try r.exec(io, &.{ "repack", "-adq" });
        }
    }
    var repo = try Repository.open(gpa, io, r.dir, .{});
    defer repo.deinit(io);
    for ([_][]const u8{ commit_text[0..4], tree_text[0..4] }) |digits| {
        for ([_][]const u8{ "", "^{commit}", "^{tree}", "^{blob}", "^{}", "^{object}", "^{/one}", "~0", "^0", "~1", ":f", ":" }) |suffix| {
            const expr = try std.mem.concat(gpa, u8, &.{ digits, suffix });
            defer gpa.free(expr);
            try expectAsGit(&r, &repo, expr);
        }
        const described = try gpa.print("v1-3-g{s}", .{digits});
        defer gpa.free(described);
        try expectAsGit(&r, &repo, described);
    }
}

test "git 2.56, @{push} is what git rev-parse makes of it: push.default, push refspecs, a mirror, and a push remote given as a URL" {
    const gpa = testing.allocator;
    const io = testing.io;
    const a = "https://example.invalid/a.git";
    const b = "https://example.invalid/b.git";
    const Case = struct { config: []const []const u8 };
    const cases = [_]Case{
        .{ .config = &.{} },
        .{ .config = &.{"remote.pushDefault=other"} },
        .{ .config = &.{ "remote.pushDefault=other", "push.default=current" } },
        .{ .config = &.{ "remote.pushDefault=other", "push.default=upstream" } },
        .{ .config = &.{"push.default=nothing"} },
        .{ .config = &.{"push.default=matching"} },
        .{ .config = &.{"push.default=sideways"} },
        .{ .config = &.{ "remote.pushDefault=other", "remote.other.push=refs/heads/main:refs/heads/feature" } },
        .{ .config = &.{ "remote.pushDefault=other", "remote.other.push=refs/heads/side:refs/heads/feature" } },
        .{ .config = &.{ "remote.pushDefault=other", "remote.other.mirror=true" } },
        // A URL: the one remote pushing there tracks it (git 2.56).
        .{ .config = &.{ "branch.main.pushRemote=" ++ b, "push.default=current" } },
        .{ .config = &.{ "branch.main.pushRemote=" ++ a, "push.default=current" } },
        // Two remotes push there: none does.
        .{ .config = &.{ "branch.main.pushRemote=" ++ a, "push.default=current", "remote.other.pushurl=" ++ a } },
        // The remote's push URL is what is matched.
        .{ .config = &.{ "branch.main.pushRemote=https://example.invalid/c.git", "push.default=current", "remote.other.pushurl=https://example.invalid/c.git" } },
    };
    for (cases) |case| {
        var r = try testgit.Repo.init(gpa, io, &.{});
        defer r.deinit();
        for ([_][]const u8{ "one", "two", "three" }) |message| try r.exec(io, &.{ "commit", "-q", "--allow-empty", "-m", message });
        try r.addRemote(io, "origin", a);
        try r.addRemote(io, "other", b);
        try r.exec(io, &.{ "update-ref", "refs/remotes/origin/main", "HEAD~1" });
        try r.exec(io, &.{ "update-ref", "refs/remotes/other/main", "HEAD~2" });
        try r.exec(io, &.{ "update-ref", "refs/remotes/other/feature", "HEAD" });
        try r.setConfig(io, "branch.main.remote", "origin");
        try r.setConfig(io, "branch.main.merge", "refs/heads/main");
        for (case.config) |setting| {
            const eq = std.mem.findScalar(u8, setting, '=').?;
            try r.setConfig(io, setting[0..eq], setting[eq + 1 ..]);
        }
        errdefer std.debug.print("case: {s}\n", .{if (case.config.len == 0) "simple" else case.config[case.config.len - 1]});
        r.report_failures = false;
        const theirs: ?[]u8 = r.line(io, &.{ "rev-parse", "--verify", "--quiet", "@{push}" }) catch null;
        defer if (theirs) |t| gpa.free(t);
        var repo = try Repository.open(gpa, io, r.dir, .{});
        defer repo.deinit(io);
        const ours: ?Oid = rev_parse.resolve(gpa, io, repo.revisionSource(), "@{push}", .{}) catch |err| switch (err) {
            error.BadRevision => null,
            else => return err,
        };
        var hex: [hash.max_hex_len]u8 = undefined;
        try testing.expectEqualStrings(theirs orelse "(refused)", if (ours) |oid| oid.hex(&hex) else "(refused)");
    }
}

test "@{-N} reads the branch a checkout left as a name or an object name, never as an expression" {
    const gpa = testing.allocator;
    const io = testing.io;
    var r = try testgit.Repo.init(gpa, io, &.{});
    defer r.deinit();
    try r.exec(io, &.{ "commit", "-q", "--allow-empty", "-m", "one" });
    try r.exec(io, &.{ "branch", "other" });
    // Left detached, then left a branch: git names an object, then a ref.
    try r.exec(io, &.{ "checkout", "-q", "--detach" });
    try r.exec(io, &.{ "checkout", "-q", "other" });
    try r.exec(io, &.{ "checkout", "-q", "main" });
    var repo = try Repository.open(gpa, io, r.dir, .{});
    defer repo.deinit(io);
    // The count as `strtol` reads it: spaces and a sign before it, zeros.
    for ([_][]const u8{ "@{-1}", "@{-2}", "@{-3}", "@{-01}", "@{- 2}", "@{-+3}" }) |expr| {
        const theirs = try r.line(io, &.{ "rev-parse", expr });
        defer gpa.free(theirs);
        var hex: [hash.max_hex_len]u8 = undefined;
        try testing.expectEqualStrings(theirs, (try rev_parse.resolve(gpa, io, repo.revisionSource(), expr, .{})).hex(&hex));
    }

    // A log line naming `@{-1}` as where it came from is no name at all.
    const head_text = try r.line(io, &.{ "rev-parse", "HEAD" });
    defer gpa.free(head_text);
    const line = try gpa.print("{s} {s} A <a@b> 1 +0000\tcheckout: moving from @{{-1}} to main\n", .{ head_text, head_text });
    defer gpa.free(line);
    const log = try r.readFile(io, ".git/logs/HEAD");
    defer gpa.free(log);
    const looped = try std.mem.concat(gpa, u8, &.{ log, line });
    defer gpa.free(looped);
    try r.writeFile(io, ".git/logs/HEAD", looped);
    r.report_failures = false;
    try expect.failure(error.GitFailed, r.run(io, &.{ "rev-parse", "--verify", "-q", "@{-1}" }));
    try expect.failure(error.BadRevision, rev_parse.resolve(gpa, io, repo.revisionSource(), "@{-1}", .{}));
}

test "a dated revision without a clock is refused, and with one is git's answer" {
    const gpa = testing.allocator;
    const io = testing.io;
    var r = try testgit.Repo.init(gpa, io, &.{});
    defer r.deinit();
    // Two days of history an hour apart, read on the third day at 12:00.
    const start: i64 = 1_700_000_000;
    const now = start + 2 * 24 * 60 * 60;
    var now_text: [32]u8 = undefined;
    try r.isolated.?.put("GIT_TEST_DATE_NOW", try std.mem.print(&now_text, "{d}", .{now}));
    try r.isolated.?.put("TZ", "UTC");
    for (0..6) |i| {
        var date: [32]u8 = undefined;
        try r.isolated.?.put("GIT_COMMITTER_DATE", try std.mem.print(&date, "{d} +0000", .{start + @as(i64, @intCast(i)) * 3 * 60 * 60})); // i is below 6
        var name: [16]u8 = undefined;
        const file = try std.mem.print(&name, "f{d}", .{i});
        try r.writeFile(io, file, file);
        try r.exec(io, &.{ "add", "-A" });
        try r.exec(io, &.{ "commit", "-q", "-m", file });
        if (i == 2) try r.exec(io, &.{ "branch", "side" });
    }

    var repo = try Repository.open(gpa, io, r.dir, .{});
    defer repo.deinit(io);
    var exact: [48]u8 = undefined;
    var stamp: [48]u8 = undefined;
    var iso: [48]u8 = undefined;
    const cases = [_][]const u8{
        "main@{now}",
        "main@{yesterday}",
        "@{2.days.ago}",
        "HEAD@{1.day.ago}",
        "main@{40 hours ago}",
        "main@{1.year.ago}",
        "side@{1.week.ago}",
        "side@{now}",
        try std.mem.print(&exact, "main@{{{d}}}", .{start + 3 * 60 * 60}),
        try std.mem.print(&stamp, "main@{{{d}}}", .{start + 4 * 60 * 60}),
        try std.mem.print(&iso, "main@{{2023-11-14 23:30:00 +0000}}", .{}),
        "main@{last tuesday}",
    };
    for (cases) |expr| {
        const theirs = r.line(io, &.{ "rev-parse", "--verify", "--quiet", expr }) catch |err| {
            std.debug.print("git refuses {s}: {}\n", .{ expr, err });
            return err;
        };
        defer gpa.free(theirs);
        const ours = rev_parse.resolve(gpa, io, repo.revisionSource(), expr, .{ .clock = .{ .now = gitdate.timestamp(now) } }) catch |err| {
            std.debug.print("relic refuses {s}: {}\n", .{ expr, err });
            return err;
        };
        var hex: [hash.max_hex_len]u8 = undefined;
        testing.expectEqualStrings(theirs, ours.hex(&hex)) catch |err| {
            std.debug.print("for {s}\n", .{expr});
            return err;
        };
    }
    // Words that mean nothing are no date, for git and here.
    r.report_failures = false;
    try expect.failure(error.GitFailed, r.run(io, &.{ "rev-parse", "--verify", "--quiet", "main@{whenever}" }));
    try expect.failure(error.BadRevision, rev_parse.resolve(gpa, io, repo.revisionSource(), "main@{whenever}", .{ .clock = .{ .now = gitdate.timestamp(now) } }));
    try expect.failure(error.BadRevision, rev_parse.resolve(gpa, io, repo.revisionSource(), "main@{whenever}", .{}));
    // Without a clock a date is refused, in a range too; seconds need none.
    for ([_][]const u8{ "main@{yesterday}", "@{2.days.ago}", "HEAD@{now}~1" }) |expr| {
        try expect.failure(error.DateNeedsClock, rev_parse.resolve(gpa, io, repo.revisionSource(), expr, .{}));
    }
    try expect.failure(error.DateNeedsClock, rev_parse.range(gpa, io, repo.revisionSource(), &.{"main@{yesterday}..main"}, .{}));
    const by_seconds = try rev_parse.resolve(gpa, io, repo.revisionSource(), cases[8], .{});
    const with_clock = try rev_parse.resolve(gpa, io, repo.revisionSource(), cases[8], .{ .clock = .{ .now = gitdate.timestamp(now) } });
    try testing.expect(by_seconds.eql(with_clock));
}

/// The names of the commits `args` gives, a line each, as `git rev-list`
/// writes them.
fn listed(repo: *Repository, args: []const []const u8) ![]u8 {
    const gpa = testing.allocator;
    const io = testing.io;
    var walk: rev_walk.Walk = .init(gpa, repo.objectDatabase());
    defer walk.deinit();
    {
        // Gone before the walk is: `add` copies it.
        var given = try rev_parse.range(gpa, io, repo.revisionSource(), args, .{});
        defer given.deinit();
        try walk.add(given);
    }
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    while (try walk.next(io)) |commit| {
        var hex: [hash.max_hex_len]u8 = undefined;
        try out.print(gpa, "{s}\n", .{commit.oid.hex(&hex)});
    }
    return out.toOwnedSlice(gpa);
}

test "every range form gives rev-list's commits in rev-list's order" {
    const gpa = testing.allocator;
    const io = testing.io;
    var r = try testgit.Repo.init(gpa, io, &.{});
    defer r.deinit();
    // `one` and `two` have two merge bases, and the commits side by side
    // have the same date, so that the order they are given in shows.
    // `octo` has three parents; `main` holds a gitlink at `a..b`.
    const History = struct { branch: []const u8, minute: u32, message: []const u8, links: []const u8 = "" };
    const history = [_]History{
        .{ .branch = "root", .minute = 0, .message = "root" },
        .{ .branch = "one", .minute = 1, .message = "one base", .links = "from :1\n" },
        .{ .branch = "two", .minute = 1, .message = "two base", .links = "from :1\n" },
        .{ .branch = "one", .minute = 2, .message = "one merge", .links = "from :2\nmerge :3\n" },
        .{ .branch = "two", .minute = 2, .message = "two merge", .links = "from :3\nmerge :2\n" },
        .{ .branch = "one", .minute = 3, .message = "left..right", .links = "from :4\n" },
        .{ .branch = "two", .minute = 3, .message = "two tip", .links = "from :5\n" },
        .{ .branch = "three", .minute = 3, .message = "three tip", .links = "from :1\n" },
        .{ .branch = "octo", .minute = 4, .message = "octopus", .links = "from :6\nmerge :7\nmerge :8\n" },
        .{ .branch = "main", .minute = 4, .message = "main tip", .links = "from :9\nM 160000 :6 a..b\n" },
    };
    var stream: std.ArrayList(u8) = .empty;
    defer stream.deinit(gpa);
    for (history, 1..) |commit, number| {
        try stream.print(gpa, "commit refs/heads/{s}\nmark :{d}\ncommitter A <a@example.com> {d} +0000\ndata {d}\n{s}\n{s}\n", .{
            commit.branch, number, 1_700_000_000 + commit.minute * 60, commit.message.len, commit.message, commit.links,
        });
    }
    try stream.appendSlice(gpa, "tag v1\nfrom :2\ntagger A <a@example.com> 1700000000 +0000\ndata 0\n\ndone\n");
    gpa.free(try r.runInput(io, &.{ "fast-import", "--quiet", "--done" }, stream.items));

    var repo = try Repository.open(gpa, io, r.dir, .{});
    defer repo.deinit(io);
    const cases = [_][]const []const u8{
        &.{"main"},                 &.{ "one", "two" }, &.{ "two", "one" },      &.{ "^one", "two" },
        &.{ "two", "^one" },        &.{"one..two"},     &.{"two..one"},          &.{"one...two"},
        &.{"two...one"},            &.{"one.."},        &.{"..one"},             &.{"one..."},
        &.{"...one"},               &.{"..."},          &.{"v1..main"},          &.{"v1...three"},
        &.{"octo^@"},               &.{"octo^!"},       &.{"octo^-"},            &.{"octo^-1"},
        &.{"octo^-2"},              &.{"octo^-3"},      &.{ "main", "^octo^@" }, &.{ "main", "^v1^@" },
        &.{"^octo^!"},              &.{"root^!"},       &.{"main~1..main"},      &.{ "one..two", "octo^-" },
        &.{ "three", "one...two" },
        // Two dots that part nothing: in a path and in what is searched for.
        &.{"main:a..b"},    &.{":/left..right"},     &.{"main^{/left..right}"},
        &.{ "two", "^main:a..b" },
    };
    for (cases) |args| {
        errdefer std.log.err("rev-list {any} differs", .{args});
        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(gpa);
        try argv.append(gpa, "rev-list");
        try argv.appendSlice(gpa, args);
        // Nothing is a file's name: Windows takes `...` for the directory.
        try argv.append(gpa, "--");
        const theirs = try r.run(io, argv.items);
        defer gpa.free(theirs);
        const ours = try listed(&repo, args);
        defer gpa.free(ours);
        try testing.expectEqualStrings(theirs, ours);
    }
    // What git refuses is refused.
    r.report_failures = false;
    for ([_][]const u8{
        "..",      "nowhere..one", "one..nowhere", "^one..two", "octo^-4", "octo^-0",
        "octo^-x", "octo^-1x",     "root^-",       "one^@^@",   "one^!^!", "main:x..y",
    }) |arg| {
        errdefer std.log.err("rev-list {s} is not refused by both", .{arg});
        try expect.failure(error.GitFailed, r.run(io, &.{ "rev-list", arg }));
        try expect.failure(error.BadRevision, rev_parse.range(gpa, io, repo.revisionSource(), &.{arg}, .{}));
    }
    // A range is of commits.
    try expect.failure(error.NotACommit, rev_parse.range(gpa, io, repo.revisionSource(), &.{"main^{tree}"}, .{}));
    try expect.failure(error.NotACommit, rev_parse.range(gpa, io, repo.revisionSource(), &.{"one..main^{tree}"}, .{}));
}

test "revision parsing preserves allocation resource failures" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var repo = try Repository.create(gpa, io, tmp.dir, .{ .default_branch = "main" });
    defer repo.deinit(io);
    const commit = try repo.objectDatabase().write(io, .commit, "tree " ++ @as([40]u8, @splat('0')) ++ "\nparent " ++ @as([40]u8, @splat('1')) ++ "\nauthor A <a@b> 0 +0000\ncommitter A <a@b> 0 +0000\n\nsubject\n");
    var hex: [hash.max_hex_len]u8 = undefined;
    const text = commit.hex(&hex);
    try repo.gitDirectory().writeFile(io, .{ .sub_path = "refs/heads/main", .data = text });
    const Check = struct {
        fn run(allocator: Allocator, repository: *Repository, expr: []const u8, expected: Oid) !void {
            const got = try rev_parse.resolve(allocator, std.testing.io, repository.revisionSource(), expr, .{});
            try std.testing.expect(got.eql(expected));
        }

        fn ranged(allocator: Allocator, repository: *Repository, arg: []const u8, starts: usize) !void {
            var given = try rev_parse.range(allocator, std.testing.io, repository.revisionSource(), &.{arg}, .{});
            defer given.deinit();
            try expect.equal(starts, given.starts.len);
        }
    };
    {
        var no_resize = shakedown.alloc.NoResize.init(std.testing.allocator);
        try std.testing.checkAllAllocationFailures(no_resize.allocator(), Check.run, .{ &repo, "HEAD", commit });
    }
    const parent_expr = try gpa.print("{s}^", .{text});
    defer gpa.free(parent_expr);
    {
        var no_resize = shakedown.alloc.NoResize.init(std.testing.allocator);
        try std.testing.checkAllAllocationFailures(no_resize.allocator(), Check.run, .{ &repo, parent_expr, try Oid.parse(.sha1, &@as([40]u8, @splat('1'))) });
    }
    {
        var no_resize = shakedown.alloc.NoResize.init(std.testing.allocator);
        try std.testing.checkAllAllocationFailures(no_resize.allocator(), Check.ranged, .{ &repo, "HEAD^!", @as(usize, 2) });
    }
}

test "revision parsing preserves I/O and cancellation resource failures" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var repo = try Repository.create(gpa, io, tmp.dir, .{ .default_branch = "main" });
    defer repo.deinit(io);
    const faults = try shakedown.FaultIo.init(gpa, io, .{});
    defer faults.deinit();
    const failing_io = faults.io();
    for ([_]Io.File.ReadPositionalError{ error.InputOutput, error.Canceled }) |failure| {
        const plan = [_]shakedown.IoPlan.Entry{.{ .at = .{ .nth = .{ .call = .fileReadPositional, .n = 1 } }, .fault = .{ .fail = failure }, .times = 0 }};
        try faults.setPlan(&plan);
        try expect.failure(failure, rev_parse.resolve(gpa, failing_io, repo.revisionSource(), "HEAD", .{}));
        try expect.failure(failure, rev_parse.resolve(gpa, failing_io, repo.revisionSource(), "@{0}", .{}));
        // A side that cannot be read is not one that names nothing.
        try expect.failure(failure, rev_parse.range(gpa, failing_io, repo.revisionSource(), &.{"HEAD.."}, .{}));
    }
}

test "a walk back from a commit reads each commit once per repository handle" {
    const gpa = testing.allocator;
    const io = testing.io;
    var r = try testgit.Repo.init(gpa, io, &.{});
    defer r.deinit();
    for (0..30) |i| {
        var name: [16]u8 = undefined;
        try r.writeFile(io, "f", try std.mem.print(&name, "{d}\n", .{i}));
        try r.exec(io, &.{ "commit", "-q", "-am", "c", "--allow-empty" });
        if (i == 0) try r.exec(io, &.{ "add", "f" });
    }
    try r.exec(io, &.{ "repack", "-adq" });
    const expected = try r.line(io, &.{ "rev-parse", "main~25" });
    defer gpa.free(expected);
    var repo = try Repository.open(gpa, io, r.dir, .{});
    defer repo.deinit(io);
    var hex: [hash.max_hex_len]u8 = undefined;
    try testing.expectEqualStrings(expected, (try rev_parse.resolve(gpa, io, repo.revisionSource(), "main~25", .{})).hex(&hex));
    // Every object here is in the one pack, and every read of one asks it.
    const before = repo.objectDatabase().stats.pack_scans;
    try testing.expectEqualStrings(expected, (try rev_parse.resolve(gpa, io, repo.revisionSource(), "main~25", .{})).hex(&hex));
    try testing.expectEqualStrings(expected, (try rev_parse.resolve(gpa, io, repo.revisionSource(), "main~24^", .{})).hex(&hex));
    // Each expression asks the object it starts from, and `^` the one it
    // starts from, for its type; no commit is read again.
    try testing.expect(repo.objectDatabase().stats.pack_scans - before <= 3);
}
