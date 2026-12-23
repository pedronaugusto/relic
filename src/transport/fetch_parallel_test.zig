//! Several remotes fetched at once (`fetch.parallel`, `fetchMany`'s tasks)
//! beside git's fetch of them: the suite of relic's concurrent fetch, which
//! ThreadSanitizer races (`concurrent_tests.zig`), apart from the rest of
//! the transport tests (`transport_test.zig`), which fetch one remote at a
//! time.

const std = @import("std");
const testing = std.testing;
const repo_mod = @import("../repo/repo.zig");
const fetch_mod = @import("fetch.zig");
const object = @import("../object/object.zig");
const testgit = @import("../testing/git.zig");
const testremote = @import("../testing/remote.zig");
const testnet = @import("../testing/net.zig");
const byte_order = @import("../text.zig").order;

const test_who: object.Signature = .{ .name = "F", .email = "f@example.com", .when_secs = 1, .offset_minutes = 0 };

test "several remotes are fetched as git fetches them: fetch.all and skipFetchAll, a group, several names, and fetch.parallel" {
    const gpa = testing.allocator;
    const io = testing.io;
    var env = try testremote.environ(gpa);
    defer env.deinit();
    var sources: [3]testgit.Repo = undefined;
    var urls: [3][]u8 = undefined;
    for (&sources, &urls, 0..) |*source, *url, i| {
        source.* = try testgit.Repo.init(gpa, io, &.{});
        try testremote.addCommits(gpa, io, source, i * 10, 2 + i);
        const path = try testremote.absolutePath(gpa, io, source.dir);
        defer gpa.free(path);
        url.* = try gpa.print("file://{s}", .{path});
    }
    defer for (&sources, urls) |*source, url| {
        source.deinit();
        gpa.free(url);
    };
    const Case = struct { git_args: []const []const u8, selection: fetch_mod.Selection, settings: []const [2][]const u8 = &.{} };
    const cases = [_]Case{
        .{ .git_args = &.{}, .selection = .{}, .settings = &.{.{ "fetch.all", "true" }} },
        .{ .git_args = &.{"--all"}, .selection = .{ .all = true }, .settings = &.{ .{ "remote.c.skipFetchAll", "false" }, .{ "remote.c.skipDefaultUpdate", "true" } } },
        .{ .git_args = &.{"two"}, .selection = .{ .names = &.{"two"} } },
        .{ .git_args = &.{ "--multiple", "a", "c" }, .selection = .{ .names = &.{ "a", "c" } } },
        .{ .git_args = &.{"two"}, .selection = .{ .names = &.{"two"} }, .settings = &.{.{ "fetch.parallel", "2" }} },
    };
    for (cases) |case| {
        var by_git = try testgit.Repo.init(gpa, io, &.{});
        defer by_git.deinit();
        var by_relic = try testgit.Repo.init(gpa, io, &.{});
        defer by_relic.deinit();
        for ([_]*testgit.Repo{ &by_git, &by_relic }) |twin| {
            for ([_][]const u8{ "a", "b", "c" }, urls) |name, url| try twin.addRemote(io, name, url);
            try twin.setConfig(io, "remote.c.skipFetchAll", "true");
            try twin.setConfig(io, "remotes.two", "a b");
            for (case.settings) |kv| try twin.setConfig(io, kv[0], kv[1]);
        }
        var args: std.ArrayList([]const u8) = .empty;
        defer args.deinit(gpa);
        try args.appendSlice(gpa, &.{ "fetch", "-q" });
        try args.appendSlice(gpa, case.git_args);
        const out = try by_git.run(io, args.items);
        gpa.free(out);
        {
            var repo = try repo_mod.Repository.open(gpa, io, by_relic.dir, .{});
            defer repo.deinit(io);
            var arena: std.heap.ArenaAllocator = .init(gpa);
            defer arena.deinit();
            const names = try fetch_mod.remotesToFetch(arena.allocator(), repo.configuration(), case.selection);
            var many = try fetch_mod.fetchMany(gpa, io, &repo, names, .{ .fetch = .{ .hooks = null, .who = test_who, .means = .{ .programs = .{ .environ = &env }, .network = &testnet.network } } });
            defer many.deinit();
            try testing.expect(!many.anyFailed());
        }
        const format = "--format=%(refname) %(objectname)";
        const theirs = try by_git.run(io, &.{ "for-each-ref", format });
        defer gpa.free(theirs);
        const ours = try by_relic.run(io, &.{ "for-each-ref", format });
        defer gpa.free(ours);
        try testing.expectEqualStrings(theirs, ours);
        // Fetched at once, the remotes' lines come in the order they end.
        var heads: [2][]u8 = undefined;
        for ([_]*testgit.Repo{ &by_git, &by_relic }, 0..) |twin, i| {
            const text = try twin.readFile(io, ".git/FETCH_HEAD");
            defer gpa.free(text);
            var lines: std.ArrayList([]const u8) = .empty;
            defer lines.deinit(gpa);
            var it = std.mem.tokenizeScalar(u8, text, '\n');
            while (it.next()) |line| try lines.append(gpa, line);
            byte_order.bytes([]const u8, lines.items);
            heads[i] = try std.mem.join(gpa, "\n", lines.items);
        }
        defer for (heads) |h| gpa.free(h);
        try testing.expectEqualStrings(heads[0], heads[1]);
    }
}

test "a depth fetch after several at once goes on from the shallow boundary they wrote" {
    const gpa = testing.allocator;
    const io = testing.io;
    var env = try testremote.environ(gpa);
    defer env.deinit();
    var source = try testremote.historyRepo(gpa, io, 4);
    defer source.deinit();
    const path = try testremote.absolutePath(gpa, io, source.dir);
    defer gpa.free(path);
    const url = try gpa.print("file://{s}", .{path});
    defer gpa.free(url);
    var here = try testgit.Repo.init(gpa, io, &.{});
    defer here.deinit();
    try here.addRemote(io, "a", url);
    // Nothing is there, so one fetch alone writes the boundary.
    const absent = try gpa.print("{s}-absent", .{url});
    defer gpa.free(absent);
    try here.addRemote(io, "b", absent);

    var repo = try repo_mod.Repository.open(gpa, io, here.dir, .{});
    defer repo.deinit(io);
    var options: fetch_mod.Options = .{ .hooks = null, .who = test_who, .depth = 1, .refspecs = &.{"main"}, .tags = .none, .means = .{ .programs = .{ .environ = &env }, .network = &testnet.network } };
    var many = try fetch_mod.fetchMany(gpa, io, &repo, &.{ "a", "b" }, .{ .fetch = options, .jobs = 2 });
    defer many.deinit();
    try testing.expect(many.results[0] == .fetched);
    try testing.expect(many.results[1] == .failed);
    try testing.expect(repo.objectDatabase().shallow.count() != 0);

    options.depth = 2;
    var deeper = try fetch_mod.fetch(gpa, io, &repo, "a", options);
    defer deeper.deinit();
    const commits = try here.line(io, &.{ "rev-list", "--count", "refs/remotes/a/main" });
    defer gpa.free(commits);
    try testing.expectEqualStrings("2", commits);
}
