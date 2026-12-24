//! `rebase` with the apply backend against git 2.55's `git rebase
//! --apply`: `format-patch` into `am --rebasing`. A clean rebase leaves
//! git's commits, refs, logs and notes; one that stops leaves git's
//! `rebase-apply`, which either side then continues, skips or aborts; and
//! the backend is chosen as git chooses it.
//!
//! The mails `rebase-apply` keeps (`0001`, ...) end in the signature of
//! whoever wrote them, git's version or none, and are not compared: only
//! their `From <commit>` lines are read back.

const std = @import("std");
const expect = @import("shakedown").expect;
const Io = std.Io;

const testgit = @import("git.zig");
const history = @import("history.zig");
const suite = @import("helpers.zig");
const rebase = @import("../rebase/rebase.zig");
const hash = @import("../hash/hash.zig");

const Pair = history.Pair;
const who = history.who;

const apply_state = [_][]const u8{
    "rebase-apply/next",              "rebase-apply/last",
    "rebase-apply/threeway",          "rebase-apply/quiet",
    "rebase-apply/sign",              "rebase-apply/utf8",
    "rebase-apply/keep",              "rebase-apply/messageid",
    "rebase-apply/scissors",          "rebase-apply/quoted-cr",
    "rebase-apply/apply-opt",         "rebase-apply/rebasing",
    "rebase-apply/applying",          "rebase-apply/abort-safety",
    "rebase-apply/original-commit",   "rebase-apply/author-script",
    "rebase-apply/final-commit",      "rebase-apply/patch",
    "rebase-apply/head-name",         "rebase-apply/onto",
    "rebase-apply/orig-head",         "rebase-apply/rewritten",
    "rebase-apply/dirtyindex",        "rebase-apply/signoff",
    "rebase-apply/gpg_sign_opt",      "rebase-apply/allow_rerere_autoupdate",
    "rebase-apply/rerere-autoupdate", "REBASE_HEAD",
    "ORIG_HEAD",                      "AUTO_MERGE",
};

fn commitFile(io: Io, repo: *testgit.Repo, name: []const u8, text: []const u8, subject: []const u8) !void {
    try repo.writeFile(io, name, text);
    try repo.exec(io, &.{ "add", name });
    try repo.exec(io, &.{ "commit", "-q", "-m", subject });
}

/// `side`: a change to `shared` that `main` changes too, a rename, a
/// binary file and a commit `main` has as well; two of them noted.
fn script(io: Io, repo: *testgit.Repo) anyerror!void {
    try repo.writeFile(io, "shared", "1\n2\n3\n4\n5\n6\n7\n8\n9\n");
    try repo.writeFile(io, "old-name", "a file that moves\nwith a few lines\nin it\n");
    try repo.exec(io, &.{ "add", "-A" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "base" });
    try repo.exec(io, &.{ "checkout", "-q", "-b", "side" });
    try commitFile(io, repo, "shared", "1\n2\nside\n4\n5\n6\n7\n8\n9\n", "side changes shared");
    try repo.exec(io, &.{ "notes", "add", "-m", "the first note" });
    try repo.exec(io, &.{ "mv", "old-name", "new-name" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "side renames" });
    try commitFile(io, repo, "bin", "\x00\x01binary\x00", "side adds a binary");
    try repo.exec(io, &.{ "notes", "add", "-m", "a note" });
    try commitFile(io, repo, "dup", "same\n", "side and main both");
    try repo.exec(io, &.{ "checkout", "-q", "main" });
    try commitFile(io, repo, "dup", "same\n", "main has it too");
    try commitFile(io, repo, "m", "m\n", "main moves");
    try repo.setConfig(io, "notes.rewriteRef", "refs/notes/commits");
    try repo.exec(io, &.{ "checkout", "-q", "side" });
}

/// `script` with `main` changing the line `side` changes: the first pick
/// stops.
fn conflictScript(io: Io, repo: *testgit.Repo) anyerror!void {
    try script(io, repo);
    try repo.exec(io, &.{ "checkout", "-q", "main" });
    try commitFile(io, repo, "shared", "1\n2\nmain\n4\n5\n6\n7\n8\n9\n", "main changes shared");
    try repo.exec(io, &.{ "checkout", "-q", "side" });
}

fn expectSame(pair: *Pair, io: Io) !void {
    try history.expectSameState(pair, io, &apply_state, &.{ "HEAD", "refs/heads/side" });
    for ([_][]const []const u8{
        &.{ "for-each-ref", "--format=%(refname) %(objectname)" },
        &.{ "log", "--all", "--topo-order", "--format=%H %P%n%an <%ae> %ad%n%cn <%ce> %cd%n%B", "--date=raw" },
        &.{ "reflog", "show", "--format=%H %gs", "HEAD", "--" },
        &.{ "reflog", "show", "--format=%H %gs", "refs/heads/side", "--" },
        &.{ "notes", "list" },
    }) |args| {
        const left = try pair.git.run(io, args);
        defer pair.gpa.free(left);
        const right = try pair.ours.run(io, args);
        defer pair.gpa.free(right);
        std.testing.expectEqualStrings(left, right) catch |err| {
            std.debug.print("git {s} differs\n", .{args[0]});
            return err;
        };
    }
}

fn main(pair: *Pair, io: Io) !hash.Oid {
    return history.oidOf(pair.gpa, io, &pair.ours, "main");
}

test "the apply backend rebases as git's does: patches, renames and binaries applied, a commit upstream has left out, notes carried" {
    try testgit.eachRefFormat(struct {
        fn f(format: testgit.RefFormat) !void {
            const gpa = std.testing.allocator;
            const io = std.testing.io;
            var pair: Pair = undefined;
            try Pair.init(gpa, io, &pair, format, script);
            defer pair.deinit();
            try pair.git.exec(io, &.{ "rebase", "--apply", "main" });
            var repo = try pair.open(io);
            defer repo.deinit(io);
            var outcome = try rebase.start(gpa, io, &repo, try main(&pair, io), .{ .who = who, .onto_name = "main", .backend = .apply, .grants = .none });
            defer outcome.deinit();
            try expect.equal(rebase.Outcome.Result.done, outcome.result);
            try expect.equal(@as(usize, 3), outcome.rewritten.len);
            try expectSame(&pair, io);
        }
    }.f);
}

/// `side` holds a commit whose author has a name and no address.
fn addresslessScript(io: Io, repo: *testgit.Repo) anyerror!void {
    try commitFile(io, repo, "base", "base\n", "base");
    try repo.exec(io, &.{ "checkout", "-q", "-b", "side" });
    try repo.writeFile(io, "s", "s\n");
    try repo.exec(io, &.{ "add", "s" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "side", "--author=alice <>" });
    try repo.exec(io, &.{ "checkout", "-q", "main" });
    try commitFile(io, repo, "m", "m\n", "main moves");
    try repo.exec(io, &.{ "checkout", "-q", "side" });
}

test "the apply backend keeps an author who has no address, as git's does" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var pair: Pair = undefined;
    try Pair.init(gpa, io, &pair, .files, addresslessScript);
    defer pair.deinit();
    try pair.git.exec(io, &.{ "rebase", "--apply", "main" });
    var repo = try pair.open(io);
    defer repo.deinit(io);
    var outcome = try rebase.start(gpa, io, &repo, try main(&pair, io), .{ .who = who, .onto_name = "main", .backend = .apply, .grants = .none });
    defer outcome.deinit();
    try expect.equal(rebase.Outcome.Result.done, outcome.result);
    try expectSame(&pair, io);
}

/// `side`: two commits of its own, the first at a shallow repository's
/// boundary with what came before it gone, and `main` a history apart.
fn boundaryScript(io: Io, repo: *testgit.Repo) anyerror!void {
    try repo.exec(io, &.{ "checkout", "-q", "-b", "side" });
    for ([_][]const u8{ "1\n", "2\n", "3\n" }) |text| try commitFile(io, repo, "line", text, text[0..1]);
    try repo.exec(io, &.{ "checkout", "-q", "--orphan", "main" });
    try repo.exec(io, &.{ "rm", "-rfq", "." });
    try commitFile(io, repo, "m", "m\n", "main apart");
    try repo.exec(io, &.{ "checkout", "-q", "side" });
    const boundary = try repo.run(io, &.{ "rev-parse", "side~1" });
    defer repo.gpa.free(boundary);
    try repo.writeFile(io, ".git/shallow", boundary);
    try repo.exec(io, &.{ "reflog", "expire", "--expire=now", "--all" });
    try repo.exec(io, &.{ "gc", "-q", "--prune=now" });
}

test "a commit at a shallow repository's boundary is replayed and amended as one without parents, as git's rebase does" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    for ([_]rebase.Backend{ .merge, .apply }) |backend| {
        var pair: Pair = undefined;
        try Pair.init(gpa, io, &pair, .files, boundaryScript);
        defer pair.deinit();
        try pair.git.exec(io, &.{ "rebase", if (backend == .apply) "--apply" else "--merge", "main" });
        var repo = try pair.open(io);
        defer repo.deinit(io);
        var outcome = try rebase.start(gpa, io, &repo, try main(&pair, io), .{ .who = who, .onto_name = "main", .backend = backend, .grants = .none });
        defer outcome.deinit();
        try expect.equal(rebase.Outcome.Result.done, outcome.result);
        try expect.equal(@as(usize, 2), outcome.rewritten.len);
        try expectSame(&pair, io);
    }

    var pair: Pair = undefined;
    try Pair.init(gpa, io, &pair, .files, boundaryScript);
    defer pair.deinit();
    const first = try pair.git.line(io, &.{ "rev-parse", "side~1" });
    defer gpa.free(first);
    const second = try pair.git.line(io, &.{ "rev-parse", "side" });
    defer gpa.free(second);
    const sheet = try gpa.print("reset {s}\nfixup {s}\n", .{ first, second });
    defer gpa.free(sheet);
    try history.gitRebaseInteractive(io, &pair.git, sheet, &.{"main"});
    var repo = try pair.open(io);
    defer repo.deinit(io);
    var outcome = try rebase.start(gpa, io, &repo, try main(&pair, io), .{ .who = who, .onto_name = "main", .todo = sheet, .grants = .none });
    defer outcome.deinit();
    try expect.equal(rebase.Outcome.Result.done, outcome.result);
    try expectSame(&pair, io);
}

test "an apply rebase that stops leaves git's rebase-apply, and each side continues, skips or aborts the other's" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const Then = enum { proceed, skip, abort };
    for ([_]Then{ .proceed, .skip, .abort }) |then| {
        for ([_]bool{ false, true }) |git_starts| {
            var pair: Pair = undefined;
            try Pair.init(gpa, io, &pair, .files, conflictScript);
            defer pair.deinit();
            try history.gitMayFail(io, &pair.git, &.{ "rebase", "--apply", "main" });
            if (git_starts) {
                try history.gitMayFail(io, &pair.ours, &.{ "rebase", "--apply", "main" });
            } else {
                var repo = try pair.open(io);
                defer repo.deinit(io);
                var outcome = try rebase.start(gpa, io, &repo, try main(&pair, io), .{ .who = who, .onto_name = "main", .backend = .apply, .grants = .none });
                defer outcome.deinit();
                try expect.equal(rebase.Stop.conflict, outcome.stopped.?);
            }
            try expectSame(&pair, io);

            for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| {
                try r.writeFile(io, "shared", "1\n2\nboth\n4\n5\n6\n7\n8\n9\n");
                try r.exec(io, &.{ "add", "shared" });
            }
            switch (then) {
                .proceed => try pair.git.exec(io, &.{ "rebase", "--continue" }),
                .skip => try pair.git.exec(io, &.{ "rebase", "--skip" }),
                .abort => try pair.git.exec(io, &.{ "rebase", "--abort" }),
            }
            if (git_starts) {
                var repo = try pair.open(io);
                defer repo.deinit(io);
                switch (then) {
                    .proceed, .skip => {
                        var outcome = try (if (then == .proceed) rebase.proceed(gpa, io, &repo, .{ .who = who, .grants = .none }) else rebase.skip(gpa, io, &repo, .{ .who = who, .grants = .none }));
                        defer outcome.deinit();
                        try expect.equal(rebase.Outcome.Result.done, outcome.result);
                    },
                    .abort => _ = try rebase.abort(gpa, io, &repo, .{ .who = who, .grants = .none }),
                }
            } else {
                try pair.ours.exec(io, &.{ "rebase", switch (then) {
                    .proceed => "--continue",
                    .skip => "--skip",
                    .abort => "--abort",
                } });
            }
            expectSame(&pair, io) catch |err| {
                std.debug.print("{t} after {s} stopped\n", .{ then, if (git_starts) "git" else "relic" });
                return err;
            };
        }
    }
}

test "an apply rebase stages what rerere resolves as its caller says, and as rerere.autoUpdate says only where nobody did, as git's does" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const Case = struct { arg: []const u8, given: ?bool, config: []const u8 };
    for ([_]Case{
        .{ .arg = "--rerere-autoupdate", .given = true, .config = "false" },
        .{ .arg = "--no-rerere-autoupdate", .given = false, .config = "true" },
        .{ .arg = "--apply", .given = null, .config = "true" },
    }) |case| {
        errdefer std.debug.print("{s}\n", .{case.arg});
        var pair: Pair = undefined;
        try Pair.init(gpa, io, &pair, .files, conflictScript);
        defer pair.deinit();
        for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| {
            try r.setConfig(io, "rerere.enabled", "true");
            try r.setConfig(io, "rerere.autoUpdate", case.config);
            // The resolution, recorded once.
            try history.gitMayFail(io, r, &.{ "rebase", "--apply", "main" });
            try r.writeFile(io, "shared", "1\n2\nboth\n4\n5\n6\n7\n8\n9\n");
            try r.exec(io, &.{ "add", "shared" });
            try r.exec(io, &.{ "rebase", "--continue" });
            try r.exec(io, &.{ "reset", "-q", "--hard", "ORIG_HEAD" });
        }
        try history.gitMayFail(io, &pair.git, &.{ "rebase", "--apply", case.arg, "main" });
        var repo = try pair.open(io);
        defer repo.deinit(io);
        {
            var outcome = try rebase.start(gpa, io, &repo, try main(&pair, io), .{ .who = who, .onto_name = "main", .backend = .apply, .rerere_autoupdate = case.given, .grants = .none });
            defer outcome.deinit();
            try expect.equal(rebase.Stop.conflict, outcome.stopped.?);
        }
        try expectSame(&pair, io);
        const left = try pair.git.run(io, &.{ "ls-files", "-s" });
        defer gpa.free(left);
        const right = try pair.ours.run(io, &.{ "ls-files", "-s" });
        defer gpa.free(right);
        try std.testing.expectEqualStrings(left, right);
        if (case.given == false) continue;
        // Staged, it goes on as it is.
        try pair.git.exec(io, &.{ "rebase", "--continue" });
        var outcome = try rebase.proceed(gpa, io, &repo, .{ .who = who, .grants = .none });
        defer outcome.deinit();
        try expect.equal(rebase.Outcome.Result.done, outcome.result);
        try expectSame(&pair, io);
    }
}

/// `side`: a commit that conflicts with `main` in `f` and changes, takes
/// away and adds files with a filter, and one that adds another. Every blob
/// is as the filter cleans it.
fn filteredScript(io: Io, repo: *testgit.Repo) anyerror!void {
    try repo.writeFile(io, ".gitattributes", "*.up filter=up\n");
    try repo.writeFile(io, "a.up", "HELLO\n");
    try repo.writeFile(io, "gone.up", "GONE\n");
    try repo.writeFile(io, "f", "a\nb\nc\n");
    try repo.exec(io, &.{ "add", "-A" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "base" });
    try repo.exec(io, &.{ "checkout", "-q", "-b", "side" });
    try repo.exec(io, &.{ "rm", "-q", "gone.up" });
    try repo.writeFile(io, "a.up", "SIDE\n");
    try repo.writeFile(io, "new.up", "NEW\n");
    try repo.writeFile(io, "f", "a\nS\nc\n");
    try repo.exec(io, &.{ "add", "-A" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "side" });
    try commitFile(io, repo, "last.up", "LAST\n", "side adds another");
    try repo.exec(io, &.{ "checkout", "-q", "main" });
    try commitFile(io, repo, "f", "a\nM\nc\n", "main");
    try repo.exec(io, &.{ "checkout", "-q", "side" });
}

test "an apply rebase applies, merges, skips and aborts through a required filter, as git's does" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const clean = try testgit.fixtureCommand(gpa, suite.path(.process_fixture), "upper");
    defer gpa.free(clean);
    const smudge = try testgit.fixtureCommand(gpa, suite.path(.process_fixture), "lower");
    defer gpa.free(smudge);
    for ([_]bool{ true, false }) |skips| {
        var pair: Pair = undefined;
        try Pair.init(gpa, io, &pair, .files, filteredScript);
        defer pair.deinit();
        for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| {
            try r.setConfig(io, "filter.up.clean", clean);
            try r.setConfig(io, "filter.up.smudge", smudge);
            try r.setConfig(io, "filter.up.required", "true");
        }
        try history.gitMayFail(io, &pair.git, &.{ "rebase", "--apply", "main" });

        var repo = try pair.open(io);
        defer repo.deinit(io);
        var drivers = try repo.loadFilters(io, .{});
        defer drivers.deinit(io);
        const options: rebase.Options = .{ .who = who, .onto_name = "main", .backend = .apply, .grants = .{ .programs = .{ .environ = &pair.env }, .hooks = null, .filters = .{ .drivers = &drivers } } };
        {
            var outcome = try rebase.start(gpa, io, &repo, try main(&pair, io), options);
            defer outcome.deinit();
            try expect.equal(rebase.Stop.conflict, outcome.stopped.?);
        }
        try expectSame(&pair, io);
        const merged = try pair.ours.readFile(io, "a.up");
        defer gpa.free(merged);
        try std.testing.expectEqualStrings("side\n", merged);

        if (skips) {
            try pair.git.exec(io, &.{ "rebase", "--skip" });
            var outcome = try rebase.skip(gpa, io, &repo, options);
            defer outcome.deinit();
            try expect.equal(rebase.Outcome.Result.done, outcome.result);
        } else {
            try pair.git.exec(io, &.{ "rebase", "--abort" });
            _ = try rebase.abort(gpa, io, &repo, options);
        }
        try expectSame(&pair, io);
        const last = try pair.ours.readFile(io, "last.up");
        defer gpa.free(last);
        try std.testing.expectEqualStrings("last\n", last);
    }
}

test "the backend is git's choice: rebase.backend, the options only merge has, and what --apply refuses" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    // `rebase.backend=apply`, and a branch with nothing of its own, which
    // is fast-forwarded.
    for ([_][]const u8{ "side", "main~2" }) |start_at| {
        var pair: Pair = undefined;
        try Pair.init(gpa, io, &pair, .files, script);
        defer pair.deinit();
        for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| {
            try r.setConfig(io, "rebase.backend", "apply");
            try r.exec(io, &.{ "checkout", "-q", "-B", "side", start_at });
        }
        try pair.git.exec(io, &.{ "rebase", "main" });
        var repo = try pair.open(io);
        defer repo.deinit(io);
        var outcome = try rebase.start(gpa, io, &repo, try main(&pair, io), .{ .who = who, .onto_name = "main", .grants = .none });
        defer outcome.deinit();
        try expectSame(&pair, io);
    }

    var pair: Pair = undefined;
    try Pair.init(gpa, io, &pair, .files, script);
    defer pair.deinit();
    const upstream = try main(&pair, io);
    pair.git.report_failures = false;
    const refusals = [_]struct { config: []const []const u8, args: []const []const u8, options: rebase.Options, err: anyerror }{
        .{ .config = &.{}, .args = &.{ "rebase", "--apply", "--autosquash", "main" }, .options = .{ .who = who, .backend = .apply, .autosquash = true, .grants = .none }, .err = error.RequiresMergeBackend },
        .{ .config = &.{ "rebase.rebaseMerges", "true" }, .args = &.{ "rebase", "--apply", "main" }, .options = .{ .who = who, .backend = .apply, .grants = .none }, .err = error.ApplyWithRebaseMerges },
        .{ .config = &.{ "rebase.backend", "patch" }, .args = &.{ "rebase", "main" }, .options = .{ .who = who, .grants = .none }, .err = error.UnknownRebaseBackend },
    };
    for (refusals) |case| {
        if (case.config.len != 0) for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| try r.setConfig(io, case.config[0], case.config[1]);
        try expect.failure(error.GitFailed, pair.git.exec(io, case.args));
        var repo = try pair.open(io);
        defer repo.deinit(io);
        try expect.failure(case.err, rebase.start(gpa, io, &repo, upstream, case.options));
        if (case.config.len != 0) for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| try r.exec(io, &.{ "config", "--unset", case.config[0] });
    }
    try expectSame(&pair, io);
}

test "an apply rebase a hook refuses halfway stays in progress, with the branch and the autostash on record, as git's does" {
    try testgit.eachRefFormat(struct {
        fn f(format: testgit.RefFormat) !void {
            const gpa = std.testing.allocator;
            const io = std.testing.io;
            var pair: Pair = undefined;
            try Pair.init(gpa, io, &pair, format, script);
            defer pair.deinit();
            for ([_]*testgit.Repo{ &pair.git, &pair.ours }) |r| {
                try testgit.fixtureHook(gpa, io, r.dir, ".git/hooks/pre-applypatch", "status", "1\n");
                try r.writeFile(io, "new-name", "not committed\n");
            }
            try history.gitMayFail(io, &pair.git, &.{ "-c", "core.hooksPath=.git/hooks", "rebase", "--apply", "--autostash", "main" });
            var repo = try pair.open(io);
            defer repo.deinit(io);
            var runner = try repo.hookRunner(io, .{ .environ = &pair.env }, .{ .output = .ignore });
            defer runner.deinit();
            try expect.failure(error.HookRejected, rebase.start(gpa, io, &repo, try main(&pair, io), .{ .who = who, .onto_name = "main", .backend = .apply, .autostash = true, .grants = .{ .programs = null, .hooks = &runner, .filters = .none } }));
            try std.testing.expect(try rebase.inProgress(io, &repo));
            try expectSame(&pair, io);

            try pair.git.exec(io, &.{ "rebase", "--abort" });
            _ = try rebase.abort(gpa, io, &repo, .{ .who = who, .grants = .none });
            try std.testing.expect(!try rebase.inProgress(io, &repo));
            try expectSame(&pair, io);
        }
    }.f);
}
