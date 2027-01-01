//! The `promisor-remote` capability against git's own upload-pack and
//! fetch, on repositories on this machine.

const local = @import("../transport/local.zig");
const clone_mod = @import("../transport/clone.zig");
const std = @import("std");
const expect = @import("shakedown").expect;
const Allocator = std.mem.Allocator;
const Io = std.Io;

const object = @import("../object/object.zig");
const repo_mod = @import("../repo/repo.zig");
const upload_pack = @import("../transport/upload_pack.zig");
const pkt_line = @import("../codec.zig").pkt_line;
const fetch_mod = @import("../transport/fetch.zig");
const warning = @import("../report.zig").warning;
const testgit = @import("../testing/git.zig");
const testremote = @import("../testing/remote.zig");
const program = @import("../process.zig").program;
const testnet = @import("../testing/net.zig");

const testing = std.testing;
const Repository = repo_mod.Repository;

const test_who: object.Signature = .{ .name = "F", .email = "f@example.com", .when_secs = 1_700_000_000, .offset_minutes = 0 };

/// The `promisor-remote=` line of a v2 advertisement, or `null`.
fn promisorLine(gpa: Allocator, advertisement: []const u8) !?[]u8 {
    var fixed: Io.Reader = .fixed(advertisement);
    var buffer: [pkt_line.max_line]u8 = undefined;
    var in = fixed.limited(.unlimited, &buffer);
    while (true) {
        const packet = pkt_line.read(&in.interface) catch return null;
        switch (packet) {
            .data => |unparsed| {
                const raw = unparsed.readForParse();
                const line = std.mem.trimEnd(u8, raw, "\n");
                if (std.mem.startsWith(u8, line, "promisor-remote=")) {
                    const copy = try gpa.dupe(u8, line);
                    return copy;
                }
            },
            .flush => return null,
            else => {},
        }
    }
}

/// A repository that borrows from a promisor remote and says so.
fn advertisingServer(gpa: Allocator, io: Io) !testgit.Repo {
    var server = try testremote.historyRepo(gpa, io, 2);
    errdefer server.deinit();
    for ([_][]const []const u8{
        &.{ "config", "promisor.advertise", "true" },
        &.{ "config", "promisor.sendFields", "partialCloneFilter, token" },
        &.{ "config", "remote.lop.url", "https://example.com/large;objects" },
        &.{ "config", "remote.lop.promisor", "true" },
        &.{ "config", "remote.lop.partialCloneFilter", "blob:limit=8k" },
        &.{ "config", "remote.lop.token", "a b,c" },
    }) |args| try server.exec(io, args);
    return server;
}

test "a served repository advertises its promisor remotes as git's upload-pack does" {
    const gpa = testing.allocator;
    const io = testing.io;
    // The fields came with 2.52.
    var server = try advertisingServer(gpa, io);
    defer server.deinit();
    const path = try testremote.absolutePath(gpa, io, server.dir);
    defer gpa.free(path);

    var env = try testremote.environ(gpa);
    defer env.deinit();
    try env.put("GIT_PROTOCOL", "version=2");
    const result = try testgit.run(gpa, io, .{
        .argv = &.{ testgit.program(), "upload-pack", "--advertise-refs", path },
        .cwd = .{ .dir = server.dir },
        .environ_map = &env,
    });
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);
    try testgit.expectEnd(result.term, result.stderr, &.{0});
    const theirs = (try promisorLine(gpa, result.stdout)).?;
    defer gpa.free(theirs);

    var remote = try local.Remote.open(gpa, io, path, .{});
    defer remote.deinit(io);
    var s: upload_pack.Server = try .init(gpa, io, &remote, .v2, .{ .programs = null });
    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try s.advertise(&out.writer);
    const ours = (try promisorLine(gpa, out.written())).?;
    defer gpa.free(ours);
    try testing.expectEqualStrings(theirs, ours);

    // A client that names one in its request is taken to have it.
    var request: Io.Writer.Allocating = .init(gpa);
    defer request.deinit();
    try pkt_line.write(&request.writer, "command=ls-refs\n");
    try pkt_line.write(&request.writer, "promisor-remote=lop\n");
    try pkt_line.delim(&request.writer);
    try pkt_line.flush(&request.writer);
    var fixed: Io.Reader = .fixed(request.written());
    var buffer: [pkt_line.max_line]u8 = undefined;
    var in = fixed.limited(.unlimited, &buffer);
    var answer: Io.Writer.Allocating = .init(gpa);
    defer answer.deinit();
    try s.serveRequest(&answer.writer, &in.interface);
    try testing.expect(s.promisor_taken);
}

test "a fetch takes and stores what a server advertises as git fetch does" {
    const gpa = testing.allocator;
    const io = testing.io;
    // `promisor.storeFields` came with 2.55.
    var server = try advertisingServer(gpa, io);
    defer server.deinit();
    const path = try testremote.absolutePath(gpa, io, server.dir);
    defer gpa.free(path);

    var by_git = try testgit.Repo.init(gpa, io, &.{});
    defer by_git.deinit();
    var by_relic = try testgit.Repo.init(gpa, io, &.{});
    defer by_relic.deinit();
    for ([_]*testgit.Repo{ &by_git, &by_relic }) |twin| {
        for ([_][]const []const u8{
            &.{ "remote", "add", "origin", path },
            &.{ "config", "protocol.version", "2" },
            &.{ "config", "promisor.acceptFromServer", "KnownUrl" },
            &.{ "config", "promisor.storeFields", "partialCloneFilter,token" },
            &.{ "config", "remote.lop.url", "https://example.com/large;objects" },
            &.{ "config", "remote.lop.promisor", "true" },
            &.{ "config", "remote.lop.partialCloneFilter", "blob:none" },
        }) |args| try twin.exec(io, args);
    }
    try by_git.exec(io, &.{ "fetch", "-q", "origin" });
    var warnings: warning.Warnings = .init(gpa);
    defer warnings.deinit();
    {
        var repo = try Repository.open(gpa, io, by_relic.dir, .{});
        defer repo.deinit(io);
        var outcome = try fetch_mod.fetch(gpa, io, &repo, "origin", .{ .means = testnet.means(null), .hooks = null, .who = test_who, .warnings = &warnings });
        outcome.deinit();
    }
    for ([_][]const u8{ "remote.lop.partialclonefilter", "remote.lop.token" }) |key| {
        const theirs = try by_git.line(io, &.{ "config", key });
        defer gpa.free(theirs);
        const ours = try by_relic.line(io, &.{ "config", key });
        defer gpa.free(ours);
        try testing.expectEqualStrings(theirs, ours);
    }
    var stored: usize = 0;
    for (warnings.items.items) |w| {
        if (w != .promisor_stored) continue;
        stored += 1;
        // The new filter is told, and of a token only that it is stored.
        const is_token = std.mem.eql(u8, w.promisor_stored.field, "token");
        try expect.equal(is_token, w.promisor_stored.new.len == 0);
        try expect.equal(is_token, w.promisor_stored.old.len == 0);
    }
    try expect.equal(@as(usize, 2), stored);
}

test "a clone with the filter auto takes it from the promisor remotes taken, as git clone does" {
    const gpa = testing.allocator;
    const io = testing.io;
    // The filter `auto` came with 2.54.
    var server = try testremote.historyRepo(gpa, io, 3);
    defer server.deinit();
    const path = try testremote.absolutePath(gpa, io, server.dir);
    defer gpa.free(path);
    const url = try gpa.print("file://{s}", .{path});
    defer gpa.free(url);
    // The promisor remote is the served repository itself, so that what
    // the checkout lacks is fetched from it and not from the network. An
    // advertised `blob:none` makes git 2.55 stop on a BUG; a limit does not.
    for ([_][]const []const u8{
        &.{ "config", "uploadpack.allowFilter", "true" },
        &.{ "config", "promisor.advertise", "true" },
        &.{ "config", "promisor.sendFields", "partialCloneFilter" },
        &.{ "config", "remote.lop.url", url },
        &.{ "config", "remote.lop.promisor", "true" },
        &.{ "config", "remote.lop.partialCloneFilter", "blob:limit=1" },
    }) |args| try server.exec(io, args);

    var ws = try testgit.Repo.init(gpa, io, &.{});
    defer ws.deinit();
    const lop_url = try gpa.print("remote.lop.url={s}", .{url});
    defer gpa.free(lop_url);
    try ws.exec(io, &.{ "-c", "protocol.version=2", "-c", "promisor.acceptFromServer=All", "-c", lop_url, "-c", "remote.lop.promisor=true", "clone", "-q", "--filter=auto", url, "by-git" });

    try ws.dir.createDirPath(io, "by-relic");
    var b = try ws.dir.openDir(io, "by-relic", .{ .iterate = true });
    defer b.close(io);
    var env = try testremote.environ(gpa);
    defer env.deinit();
    var repo = try clone_mod.clone(gpa, io, url, b, .{ .hooks = null, .who = test_who, .filter = "auto", .user_config = .{ .command = &.{ "protocol.version=2", "promisor.acceptFromServer=All", lop_url, "remote.lop.promisor=true" } }, .means = .{ .programs = .{ .environ = &env }, .network = &testnet.network } });
    repo.deinit(io);

    for ([_][]const []const u8{
        &.{ "config", "remote.origin.promisor" },
        &.{ "config", "remote.origin.partialclonefilter" },
        &.{ "config", "remote.lop.partialclonefilter" },
        &.{ "rev-list", "--objects", "--all", "--missing=print" },
    }) |args| {
        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(gpa);
        try argv.appendSlice(gpa, &.{ "-C", "by-git" });
        try argv.appendSlice(gpa, args);
        const theirs = try ws.run(io, argv.items);
        defer gpa.free(theirs);
        argv.items[1] = "by-relic";
        const ours = try ws.run(io, argv.items);
        defer gpa.free(ours);
        try testing.expectEqualStrings(theirs, ours);
    }
}

test "git 2.56, a request naming promisor-remote with no value ends the conversation, as git's upload-pack dies on it" {
    const gpa = testing.allocator;
    const io = testing.io;
    var server = try advertisingServer(gpa, io);
    defer server.deinit();
    const path = try testremote.absolutePath(gpa, io, server.dir);
    defer gpa.free(path);
    var request: Io.Writer.Allocating = .init(gpa);
    defer request.deinit();
    try pkt_line.write(&request.writer, "command=ls-refs\n");
    try pkt_line.write(&request.writer, "promisor-remote\n");
    try pkt_line.delim(&request.writer);
    try pkt_line.flush(&request.writer);

    var env = try testremote.environ(gpa);
    defer env.deinit();
    try env.put("GIT_PROTOCOL", "version=2");
    var theirs = try program.run(gpa, io, .{ .environ = &env }, .{
        .argv = &.{ "git", "upload-pack", "--stateless-rpc", path },
        .cwd = .{ .dir = .of(server.dir) },
    }, .{ .input = request.written() });
    defer theirs.deinit(gpa);
    try testgit.expectRefusal(theirs.term, theirs.stderr);
    try testing.expectEqualStrings("", theirs.stdout);
    const complaint = theirs.stderr;
    try testing.expect(std.mem.find(u8, complaint, "promisor-remote capability requires an argument") != null);

    var remote = try local.Remote.open(gpa, io, path, .{});
    defer remote.deinit(io);
    var s: upload_pack.Server = try .init(gpa, io, &remote, .v2, .{ .stateless = true, .programs = null });
    var fixed: Io.Reader = .fixed(request.written());
    var buffer: [pkt_line.max_line]u8 = undefined;
    var in = fixed.limited(.unlimited, &buffer);
    var answer: Io.Writer.Allocating = .init(gpa);
    defer answer.deinit();
    try expect.failure(error.ProtocolError, s.serveRequest(&answer.writer, &in.interface));
    try testing.expectEqualStrings("", answer.written());
}

test "git 2.56, promisor.acceptFromServerUrl configures and takes the advertised remotes a pattern allows, as git fetch does" {
    const gpa = testing.allocator;
    const io = testing.io;
    var server = try advertisingServer(gpa, io);
    defer server.deinit();
    const path = try testremote.absolutePath(gpa, io, server.dir);
    defer gpa.free(path);

    const Case = struct {
        settings: []const []const u8,
        created: ?[]const u8 = null,
    };
    const cases = [_]Case{
        .{ .settings = &.{"promisor.acceptFromServerUrl=https://example.com/*"}, .created = "promisor-auto-example-com-large-objects" },
        .{ .settings = &.{"promisor.acceptFromServerUrl=mine=https://EXAMPLE.com/large*"}, .created = "mine" },
        .{ .settings = &.{"promisor.acceptFromServerUrl=https://other.example.com/*"} },
        .{ .settings = &.{"promisor.acceptFromServerUrl=http://example.com/*"} },
        .{ .settings = &.{"promisor.acceptFromServerUrl=https://*.com/*"}, .created = "promisor-auto-example-com-large-objects" },
        .{ .settings = &.{ "promisor.acceptFromServerUrl=https://example.com/*", "remote.promisor-auto-example-com-large-objects.url=https://elsewhere.example/" }, .created = "promisor-auto-example-com-large-objects-1" },
        .{ .settings = &.{ "promisor.acceptFromServerUrl=https://example.com/*", "remote.promisor-auto-example-com-large-objects.url=https://example.com/large;objects" } },
        .{ .settings = &.{"promisor.acceptFromServerUrl=bad name=https://example.com/*"} },
        // Known by name and URL and allowed: taken, its filter stored,
        // whatever acceptFromServer says.
        .{ .settings = &.{ "promisor.acceptFromServerUrl=https://example.com/*", "promisor.storeFields=partialCloneFilter", "remote.lop.url=https://example.com/large;objects", "remote.lop.promisor=true" } },
        .{ .settings = &.{ "promisor.acceptFromServerUrl=https://example.com/*", "promisor.storeFields=partialCloneFilter", "promisor.acceptFromServer=None", "remote.lop.url=https://example.com/elsewhere", "remote.lop.promisor=true" } },
    };
    for (cases) |case| {
        errdefer std.debug.print("case: {s}\n", .{case.settings[case.settings.len - 1]});
        var by_git = try testgit.Repo.init(gpa, io, &.{});
        defer by_git.deinit();
        var by_relic = try testgit.Repo.init(gpa, io, &.{});
        defer by_relic.deinit();
        for ([_]*testgit.Repo{ &by_git, &by_relic }) |twin| {
            try twin.addRemote(io, "origin", path);
            try twin.setConfig(io, "protocol.version", "2");
            for (case.settings) |setting| {
                const eq = std.mem.findScalar(u8, setting, '=').?;
                try twin.exec(io, &.{ "config", "--add", setting[0..eq], setting[eq + 1 ..] });
            }
        }
        try by_git.exec(io, &.{ "fetch", "-q", "origin" });
        var warnings: warning.Warnings = .init(gpa);
        defer warnings.deinit();
        {
            var repo = try Repository.open(gpa, io, by_relic.dir, .{});
            defer repo.deinit(io);
            var outcome = try fetch_mod.fetch(gpa, io, &repo, "origin", .{ .means = testnet.means(null), .hooks = null, .who = test_who, .warnings = &warnings });
            outcome.deinit();
        }
        const theirs = try by_git.run(io, &.{ "config", "--get-regexp", "^remote\\." });
        defer gpa.free(theirs);
        const ours = try by_relic.run(io, &.{ "config", "--get-regexp", "^remote\\." });
        defer gpa.free(ours);
        try testing.expectEqualStrings(theirs, ours);
        var said: ?[]const u8 = null;
        for (warnings.items.items) |w| if (w == .promisor_auto_created) {
            said = w.promisor_auto_created.name;
        };
        try testing.expectEqualDeep(case.created, said);
    }
}
