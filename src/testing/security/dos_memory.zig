//! Memory the other side spends here: a fetch that says the same `have`
//! again and again, which upload-pack kept once per line until git 2.51.1,
//! and words that only their sender ends. The owners are
//! `transport/upload_pack.zig` and `transport/receive_pack.zig`, where relic
//! serves: what a client says again is kept once, and what it says before a
//! pack has a limit. `wire/connection.zig` holds a server to one.

const std = @import("std");
const shakedown = @import("shakedown");
const expect = shakedown.expect;
const Io = std.Io;

const local = @import("../../transport/local.zig");
const upload_pack = @import("../../transport/upload_pack.zig");
const receive_pack = @import("../../transport/receive_pack.zig");
const pkt_line = @import("../../codec.zig").pkt_line;
const protocol = @import("../../wire.zig").protocol;
const testgit = @import("../git.zig");

/// How many `ACK <tree>` lines relic's upload-pack answers a request that
/// wants the commit and says it has its tree `repeat` times.
fn acks(gpa: std.mem.Allocator, io: Io, version: protocol.Version, repeat: usize) !usize {
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    try git.writeFile(io, "f", "x\n");
    try git.exec(io, &.{ "add", "f" });
    try git.exec(io, &.{ "commit", "-q", "-m", "one" });
    const commit = try git.line(io, &.{ "rev-parse", "HEAD" });
    defer gpa.free(commit);
    const tree = try git.line(io, &.{ "rev-parse", "HEAD^{tree}" });
    defer gpa.free(tree);
    const path = try git.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(path);

    var request: Io.Writer.Allocating = .init(gpa);
    defer request.deinit();
    const w = &request.writer;
    if (version == .v2) {
        try pkt_line.write(w, "command=fetch\n");
        try pkt_line.write(w, "object-format=sha1\n");
        try pkt_line.delim(w);
    }
    try pkt_line.print(w, "want {s}\n", .{commit});
    if (version != .v2) try pkt_line.flush(w);
    for (0..repeat) |_| try pkt_line.print(w, "have {s}\n", .{tree});
    try pkt_line.flush(w);

    var remote = try local.Remote.open(gpa, io, path, .{});
    defer remote.deinit(io);
    var server = try upload_pack.Server.init(gpa, io, &remote, version, .{ .stateless = true, .programs = null });
    var in_buffer: [pkt_line.max_line]u8 = undefined;
    var request_reader: Io.Reader = .fixed(request.written());
    var in = request_reader.limited(.unlimited, &in_buffer);
    var answer: Io.Writer.Allocating = .init(gpa);
    defer answer.deinit();
    try server.serveRequest(&answer.writer, &in.interface);

    var count: usize = 0;
    var buffer: [pkt_line.max_line]u8 = undefined;
    var fixed: Io.Reader = .fixed(answer.written());
    var reader = fixed.limited(.unlimited, &buffer);
    while (pkt_line.read(&reader.interface)) |packet| switch (packet) {
        .data => |unparsed| {
            const line = unparsed.readForParse();
            if (std.mem.startsWith(u8, line, "ACK ") and std.mem.find(u8, line, tree) != null) count += 1;
        },
        else => {},
    } else |_| {}
    return count;
}

test "git 2.51.1, t5530-upload-pack-error 'upload-pack ACKs repeated non-commit objects repeatedly (protocol v0)': a repeated have is kept once and acknowledged each time" {
    try expect.equal(@as(usize, 2), try acks(std.testing.allocator, std.testing.io, .v0, 2));
    try expect.equal(@as(usize, 500), try acks(std.testing.allocator, std.testing.io, .v0, 500));
}

test "git 2.51.1, t5530-upload-pack-error 'upload-pack ACKs repeated non-commit objects once only (protocol v2)': a repeated have is kept and acknowledged once" {
    try expect.equal(@as(usize, 1), try acks(std.testing.allocator, std.testing.io, .v2, 2));
    try expect.equal(@as(usize, 1), try acks(std.testing.allocator, std.testing.io, .v2, 500));
}

/// A repository of two commits on `main`, whose second commit's name is
/// `tip` and whose first's is `first`.
const Two = struct {
    git: testgit.Repo,
    path: [:0]u8,
    tip: []u8,
    first: []u8,

    fn init(gpa: std.mem.Allocator, io: Io) !Two {
        var git = try testgit.Repo.init(gpa, io, &.{});
        errdefer git.deinit();
        for ([_][]const u8{ "one\n", "two\n" }) |text| {
            try git.writeFile(io, "f", text);
            try git.exec(io, &.{ "add", "f" });
            try git.exec(io, &.{ "commit", "-q", "-m", "m" });
        }
        const path = try git.dir.realPathFileAlloc(io, ".", gpa);
        errdefer gpa.free(path);
        const tip = try git.line(io, &.{ "rev-parse", "HEAD" });
        errdefer gpa.free(tip);
        return .{ .git = git, .path = path, .tip = tip, .first = try git.line(io, &.{ "rev-parse", "HEAD~1" }) };
    }

    fn deinit(t: *Two, gpa: std.mem.Allocator) void {
        gpa.free(t.first);
        gpa.free(t.tip);
        gpa.free(t.path);
        t.git.deinit();
    }
};

/// A fetch's words, served by relic's upload-pack allocating with `serving`
/// and taking at most `most` of them.
const Fetch = struct {
    path: []const u8,
    version: protocol.Version,
    text: []const u8,
    most: u64 = 256 << 20,

    fn serve(f: Fetch, serving: std.mem.Allocator, io: Io, out: *Io.Writer) !void {
        const gpa = std.testing.allocator;
        var remote = try local.Remote.open(gpa, io, f.path, .{});
        defer remote.deinit(io);
        var server: upload_pack.Server = try .init(serving, io, &remote, f.version, .{ .stateless = true, .programs = null, .max_message_bytes = .fromRaw(f.most) });
        var fixed: Io.Reader = .fixed(f.text);
        var buffer: [pkt_line.max_line]u8 = undefined;
        var in = fixed.limited(.unlimited, &buffer);
        try server.serveRequest(out, &in.interface);
    }
};

test "a fetch that says more than max_message_bytes is refused and told the limit, and one that says as much is answered, in v2 and v0" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var two = try Two.init(gpa, io);
    defer two.deinit(gpa);
    for ([_]struct { protocol.Version, []const u8 }{ .{ .v2, "ls-refs" }, .{ .v2, "fetch" }, .{ .v0, "fetch" } }) |asked| {
        var request: Io.Writer.Allocating = .init(gpa);
        defer request.deinit();
        const w = &request.writer;
        if (asked[0] == .v2) {
            try pkt_line.print(w, "command={s}\n", .{asked[1]});
            try pkt_line.delim(w);
        }
        if (std.mem.eql(u8, asked[1], "ls-refs")) {
            for (0..100) |i| try pkt_line.print(w, "ref-prefix refs/heads/{d}\n", .{i});
        } else {
            try pkt_line.print(w, "want {s}\n", .{two.tip});
            if (asked[0] != .v2) try pkt_line.flush(w);
            for (0..100) |i| try pkt_line.print(w, "have {d:0>40}\n", .{i});
        }
        try pkt_line.flush(w);
        const len = request.written().len;
        for ([_]u64{ len, len - 1 }) |most| {
            var answer: Io.Writer.Allocating = .init(gpa);
            defer answer.deinit();
            const fetch: Fetch = .{ .path = two.path, .version = asked[0], .text = request.written(), .most = most };
            const served = fetch.serve(gpa, io, &answer.writer);
            var said: [64]u8 = undefined;
            const refusal = try std.mem.print(&said, "ERR upload-pack: the request is larger than {d} bytes", .{most});
            if (most == len) {
                try served;
                try std.testing.expect(std.mem.find(u8, answer.written(), "ERR ") == null);
            } else {
                try expect.failure(error.MessageTooLarge, served);
                try std.testing.expect(std.mem.find(u8, answer.written(), refusal) != null);
            }
        }
    }
}

test "what a fetch says again adds nothing to what is held: a prefix, an exclusion, a v0 want of what no ref names" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var two = try Two.init(gpa, io);
    defer two.deinit(gpa);
    try two.git.setConfig(io, "uploadpack.allowReachableSHA1InWant", "true");
    const Again = enum { prefix, exclusion, want };
    var grew = false;
    for (std.enums.values(Again)) |again| {
        var held: [2]usize = undefined;
        for ([_]usize{ 1, 20_000 }, &held) |times, *most_held| {
            var request: Io.Writer.Allocating = .init(gpa);
            defer request.deinit();
            const w = &request.writer;
            if (again != .want) {
                try pkt_line.print(w, "command={s}\n", .{if (again == .prefix) "ls-refs" else "fetch"});
                try pkt_line.delim(w);
            }
            if (again == .exclusion) try pkt_line.print(w, "want {s}\n", .{two.tip});
            for (0..times) |_| switch (again) {
                .prefix => try pkt_line.write(w, "ref-prefix refs/heads/main\n"),
                .exclusion => try pkt_line.write(w, "deepen-not refs/heads/main\n"),
                .want => try pkt_line.print(w, "want {s}\n", .{two.first}),
            };
            try pkt_line.flush(w);
            // A v0 request the client hangs up in, its wants all heard; the
            // exclusion leaves nothing to send. Neither is this test's.
            // The server's arena lengthens its last block where the heap has
            // the room beside it and takes a larger one where it has not, so
            // one request holds more bytes in one run than in the next. With
            // no block lengthened, what is held is what was asked for.
            var no_resize = shakedown.alloc.NoResize.init(gpa);
            var counting = shakedown.alloc.Counting.init(no_resize.allocator());
            var answer: Io.Writer.Allocating = .init(gpa);
            defer answer.deinit();
            const fetch: Fetch = .{ .path = two.path, .version = if (again == .want) .v0 else .v2, .text = request.written() };
            fetch.serve(counting.allocator(), io, &answer.writer) catch |err| if (err == error.OutOfMemory or err == error.MessageTooLarge) return err;
            most_held.* = counting.peak_bytes;
        }
        if (held[1] == held[0]) continue;
        std.debug.print("{t}: {d} bytes held, {d} for one\n", .{ again, held[1], held[0] });
        grew = true;
    }
    try std.testing.expect(!grew);
}

/// A push's words before its pack.
const Said = enum { commands, shallow, certificate, push_options };

/// The words of a push that says `what` a hundred times, deleting refs that
/// are not there; `caps` are what its first command asks for.
fn pushWords(w: *Io.Writer, what: Said, caps: []const u8) !void {
    const zero: [40]u8 = @splat('0');
    const one: [40]u8 = @splat('1');
    if (what == .shallow) for (0..100) |_| try pkt_line.print(w, "shallow {s}\n", .{&one});
    if (what == .certificate) {
        try pkt_line.print(w, "push-cert\x00{s}\n", .{caps});
        try pkt_line.write(w, "certificate version 0.1\n");
        try pkt_line.write(w, "\n");
        for (0..100) |i| try pkt_line.print(w, "{s} {s} refs/heads/gone{d}\n", .{ &one, &zero, i });
        try pkt_line.write(w, "push-cert-end\n");
    } else {
        try pkt_line.print(w, "{s} {s} refs/heads/gone\x00{s}\n", .{ &one, &zero, caps });
        if (what == .commands) for (0..99) |i| try pkt_line.print(w, "{s} {s} refs/heads/gone{d}\n", .{ &one, &zero, i });
    }
    try pkt_line.flush(w);
    if (what == .push_options) {
        for (0..100) |i| try pkt_line.print(w, "option {d}\n", .{i});
        try pkt_line.flush(w);
    }
}

/// A push's words, served by relic's receive-pack allocating with `serving`
/// and taking at most `most` of them.
fn servePush(serving: std.mem.Allocator, io: Io, path: []const u8, words: []const u8, most: u64, out: *Io.Writer) !void {
    var remote = try local.Remote.open(std.testing.allocator, io, path, .{});
    defer remote.deinit(io);
    var server: receive_pack.Server = try .init(serving, io, &remote, .v0, .{
        .stateless = true,
        .who = .{ .name = "t", .email = "t@example.com", .when_secs = 1, .offset_minutes = 0 },
        .programs = null,
        .max_message_bytes = .fromRaw(most),
    });
    defer server.deinit();
    var fixed: Io.Reader = .fixed(words);
    var buffer: [pkt_line.max_line]u8 = undefined;
    var in = fixed.limited(.unlimited, &buffer);
    try server.serveRequest(out, &in.interface);
}

test "a push that says more before its pack than max_message_bytes is refused and told the limit, and one that says as much is reported on" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var two = try Two.init(gpa, io);
    defer two.deinit(gpa);
    try two.git.setConfig(io, "receive.advertisePushOptions", "true");
    for (std.enums.values(Said)) |what| for ([_][]const u8{ "report-status", "report-status side-band-64k" }) |asked| {
        const caps = try gpa.print("{s}{s}", .{ asked, if (what == .push_options) " push-options" else "" });
        defer gpa.free(caps);
        var request: Io.Writer.Allocating = .init(gpa);
        defer request.deinit();
        try pushWords(&request.writer, what, caps);
        const len = request.written().len;
        for ([_]u64{ len, len - 1 }) |most| {
            var answer: Io.Writer.Allocating = .init(gpa);
            defer answer.deinit();
            const served = servePush(gpa, io, two.path, request.written(), most, &answer.writer);
            var said: [96]u8 = undefined;
            const banded = std.mem.find(u8, asked, "side-band") != null;
            const refusal = try std.mem.print(&said, "{s}the push says more than {d} bytes before its pack\n", .{ if (banded) "\x02error: " else "ERR ", most });
            if (most == len) {
                try served;
                try std.testing.expect(std.mem.find(u8, answer.written(), "unpack ok\n") != null);
            } else {
                try expect.failure(error.MessageTooLarge, served);
                try std.testing.expect(std.mem.find(u8, answer.written(), refusal) != null);
            }
        }
    };
}

test "a certificate sent in many parts is held once" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var two = try Two.init(gpa, io);
    defer two.deinit(gpa);
    var request: Io.Writer.Allocating = .init(gpa);
    defer request.deinit();
    const w = &request.writer;
    const zero: [40]u8 = @splat('0');
    const one: [40]u8 = @splat('1');
    // A header of about 60 kB, then the command, in a thousand parts more.
    const long: [60_000]u8 = @splat('x');
    try pkt_line.write(w, "push-cert\x00report-status\n");
    try pkt_line.print(w, "certificate version 0.1\npushee {s}\n\n{s} {s} refs/heads/gone\n", .{ &long, &one, &zero });
    try pkt_line.write(w, "push-cert-end\n");
    for (0..1000) |_| {
        try pkt_line.write(w, "push-cert\n");
        try pkt_line.write(w, "push-cert-end\n");
    }
    try pkt_line.flush(w);
    var counting = shakedown.alloc.Counting.init(gpa);
    var answer: Io.Writer.Allocating = .init(gpa);
    defer answer.deinit();
    try servePush(counting.allocator(), io, two.path, request.written(), 1 << 20, &answer.writer);
    try std.testing.expect(std.mem.find(u8, answer.written(), "unpack ok\n") != null);
    // One part's copy comes to 60 MB for them all.
    std.testing.expect(counting.peak_bytes < 2 << 20) catch |err| {
        std.debug.print("{d} bytes held\n", .{counting.peak_bytes});
        return err;
    };
}
