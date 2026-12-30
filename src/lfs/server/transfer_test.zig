//! The pure-ssh transfer server against what the protocol answers: a whole
//! connection, and a cancel inside an object coming up.

const std = @import("std");
const testing = std.testing;
const Io = std.Io;
const core = @import("relic_core");
const repo_mod = core.repo;
const pkt_line = core.codec.pkt_line;
const server = @import("store.zig");
const transfer = @import("transfer.zig");
const locks = @import("../locks.zig");
const serve = transfer.serve;
const Caller = transfer.Caller;
const Verdict = transfer.Verdict;
const testing_io = @import("../../testing/io.zig");

test "a connection is served whole: an object up, checked and down, a lock taken, listed and given back, as the protocol answers them" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "repo.git");
    var repo_dir = try tmp.dir.openDir(io, "repo.git", .{});
    var made = try repo_mod.Repository.create(gpa, io, repo_dir, .{ .default_branch = "main", .bare = true });
    made.deinit(io);
    repo_dir.close(io);
    try tmp.dir.createDirPath(io, "objects");
    var objects = try tmp.dir.openDir(io, "objects", .{});
    defer objects.close(io);
    var directory: server.Directory = .{ .dir = .of(objects) };
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    const content = "an object\n";
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(content, &digest, .{});
    var oid: [64]u8 = undefined;
    _ = std.mem.print(&oid, "{x}", .{&digest}) catch unreachable;

    // What a client asks, one request after another.
    var asked: Io.Writer.Allocating = .init(gpa);
    defer asked.deinit();
    const w = &asked.writer;
    try pkt_line.write(w, "version 1\n");
    try pkt_line.flush(w);
    try pkt_line.write(w, "batch\n");
    try pkt_line.delim(w);
    try pkt_line.print(w, "{s} {d}\n", .{ &oid, content.len });
    try pkt_line.flush(w);
    try pkt_line.print(w, "put-object {s}\n", .{&oid});
    try pkt_line.print(w, "size={d}\n", .{content.len});
    try pkt_line.delim(w);
    try pkt_line.write(w, content);
    try pkt_line.flush(w);
    try pkt_line.print(w, "verify-object {s}\n", .{&oid});
    try pkt_line.print(w, "size={d}\n", .{content.len});
    try pkt_line.flush(w);
    try pkt_line.print(w, "get-object {s}\n", .{&oid});
    try pkt_line.flush(w);
    try pkt_line.write(w, "lock\n");
    try pkt_line.write(w, "path=a.bin\n");
    try pkt_line.flush(w);
    try pkt_line.write(w, "lock\n");
    try pkt_line.write(w, "path=a.bin\n");
    try pkt_line.flush(w);
    try pkt_line.write(w, "list-lock\n");
    try pkt_line.flush(w);
    try pkt_line.write(w, "quit\n");
    try pkt_line.flush(w);

    const Who = struct {
        fn authorize(_: *Caller, _: []const u8, _: server.Access) Verdict {
            return .{ .allow = "ada" };
        }
        fn now(_: *Caller) i64 {
            return 1790244000;
        }
    };
    var caller: Caller = .{ .vtable = &.{ .authorize = Who.authorize, .now = Who.now } };
    var in: Io.Reader = .fixed(asked.written());
    var in_buffer: [pkt_line.max_line]u8 = undefined;
    var limited = in.limited(.unlimited, &in_buffer);
    var answered: Io.Writer.Allocating = .init(gpa);
    defer answered.deinit();
    try testing.expect(try serve(gpa, io, .{ .root = root, .path = "/repo.git", .operation = .upload, .in = &limited.interface, .out = &answered.writer }, .{
        .store = directory.store(),
        .caller = &caller,
    }));

    // Every answer, its status lines in order and what it carried.
    var out: Io.Reader = .fixed(answered.written());
    var out_buffer: [pkt_line.max_line]u8 = undefined;
    var out_limited = out.limited(.unlimited, &out_buffer);
    var said: std.ArrayList(u8) = .empty;
    defer said.deinit(gpa);
    while (true) {
        const packet = pkt_line.read(&out_limited.interface) catch break;
        switch (packet) {
            .data => |unparsed| {
                const d = unparsed.readForParse();
                try said.print(gpa, "{s}{s}", .{ d, if (d.len != 0 and d[d.len - 1] == '\n') "" else "\n" });
            },
            .delim => try said.appendSlice(gpa, "--\n"),
            .flush => try said.appendSlice(gpa, "==\n"),
            .response_end => break,
        }
    }
    const text = said.items;
    const expected_batch = try gpa.print("status 200\nhash-algo=sha256\n--\n{s} {d} upload\n==\n", .{ &oid, content.len });
    defer gpa.free(expected_batch);
    try testing.expect(std.mem.startsWith(u8, text, "version=1\nlocking\n==\nstatus 200\n==\n"));
    try testing.expect(std.mem.find(u8, text, expected_batch) != null);
    // The object went up, was found, and came down whole.
    try testing.expect(std.mem.find(u8, text, "status 200\nsize=10\n--\nan object\n==\n") != null);
    // A lock taken, refused twice, and listed as ours.
    try testing.expect(std.mem.find(u8, text, "status 201\n") != null);
    try testing.expect(std.mem.find(u8, text, "status 409\n") != null);
    try testing.expect(std.mem.find(u8, text, "path=a.bin\nlocked-at=2026-09-24T10:00:00Z\nownername=ada\n") != null);
    try testing.expect(std.mem.find(u8, text, " ours\n") != null);
    try testing.expect(std.mem.endsWith(u8, text, "status 200\n==\n"));
}

test "a request that says more than max_message_bytes is answered 413 with the limit, and one that says as much is served" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var directory: server.Directory = .{ .dir = .of(tmp.dir) };
    const Who = struct {
        fn authorize(_: *Caller, _: []const u8, _: server.Access) Verdict {
            return .{ .allow = "ada" };
        }
        fn now(_: *Caller) i64 {
            return 1790244000;
        }
    };
    var caller: Caller = .{ .vtable = &.{ .authorize = Who.authorize, .now = Who.now } };
    // The arguments past it, and then the lines.
    for ([_]bool{ false, true }) |in_lines| {
        var asked: Io.Writer.Allocating = .init(gpa);
        defer asked.deinit();
        try pkt_line.write(&asked.writer, "batch\n");
        if (in_lines) try pkt_line.delim(&asked.writer);
        for (0..100) |i| try pkt_line.print(&asked.writer, "{d:0>64} 1\n", .{i});
        try pkt_line.flush(&asked.writer);
        const len = asked.written().len;
        for ([_]u64{ len, len - 1 }) |most| {
            var arena_state: std.heap.ArenaAllocator = .init(gpa);
            defer arena_state.deinit();
            var in: Io.Reader = .fixed(asked.written());
            var buffer: [pkt_line.max_line]u8 = undefined;
            var limited = in.limited(.unlimited, &buffer);
            var answered: Io.Writer.Allocating = .init(gpa);
            defer answered.deinit();
            var session: transfer.Session = .{
                .gpa = gpa,
                .io = io,
                .git_dir = .of(tmp.dir),
                .shared = .umask,
                .repository = "repo.git",
                .operation = .upload,
                .options = .{ .store = directory.store(), .caller = &caller, .max_message_bytes = .fromRaw(most) },
                .in = &limited.interface,
                .out = &answered.writer,
            };
            const next = session.next(arena_state.allocator());
            if (most == len) {
                const request = (try next).?;
                try testing.expectEqual(100, if (in_lines) request.lines.len else request.args.len);
                continue;
            }
            try testing.expectError(error.MessageTooLarge, next);
            var said: [64]u8 = undefined;
            try testing.expect(std.mem.find(u8, answered.written(), "status 413\n") != null);
            try testing.expect(std.mem.find(u8, answered.written(), try std.mem.print(&said, "the request is larger than {d} bytes", .{most})) != null);
        }
    }
}

test "a cancel that stops a read of an object coming up is its reader's to say, not a protocol error" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "repo.git");
    var repo_dir = try tmp.dir.openDir(io, "repo.git", .{});
    var made = try repo_mod.Repository.create(gpa, io, repo_dir, .{ .default_branch = "main", .bare = true });
    made.deinit(io);
    repo_dir.close(io);
    try tmp.dir.createDirPath(io, "objects");
    var objects = try tmp.dir.openDir(io, "objects", .{});
    defer objects.close(io);
    var directory: server.Directory = .{ .dir = .of(objects) };
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    // An object of several packets, so its data takes reads of its own.
    const content = try gpa.alloc(u8, 3 * pkt_line.max_data);
    defer gpa.free(content);
    @memset(content, 'o');
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(content, &digest, .{});
    var oid: [64]u8 = undefined;
    _ = std.mem.print(&oid, "{x}", .{&digest}) catch unreachable;
    var asked: Io.Writer.Allocating = .init(gpa);
    defer asked.deinit();
    const w = &asked.writer;
    try pkt_line.write(w, "version 1\n");
    try pkt_line.flush(w);
    try pkt_line.print(w, "put-object {s}\n", .{&oid});
    try pkt_line.print(w, "size={d}\n", .{content.len});
    try pkt_line.delim(w);
    var rest: []const u8 = content;
    while (rest.len != 0) {
        const n = @min(rest.len, pkt_line.max_data);
        try pkt_line.write(w, rest[0..n]);
        rest = rest[n..];
    }
    try pkt_line.flush(w);
    try pkt_line.write(w, "quit\n");
    try pkt_line.flush(w);
    try tmp.dir.writeFile(io, .{ .sub_path = "asked", .data = asked.written() });

    const Up = struct {
        dir: Io.Dir,
        root: []const u8,
        store: server.Store,
        fn authorize(_: *Caller, _: []const u8, _: server.Access) Verdict {
            return .{ .allow = "ada" };
        }
        fn now(_: *Caller) i64 {
            return 1790244000;
        }
        // The caller owns the reader, and says why it failed.
        pub fn run(u: *const @This(), run_io: Io) !void {
            const file = try u.dir.openFile(run_io, "asked", .{});
            defer file.close(run_io);
            var in_buffer: [pkt_line.max_line]u8 = undefined;
            var in = file.readerStreaming(run_io, &in_buffer);
            var answered: Io.Writer.Allocating = .init(gpa);
            defer answered.deinit();
            var caller: Caller = .{ .vtable = &.{ .authorize = authorize, .now = now } };
            _ = serve(gpa, run_io, .{ .root = u.root, .path = "/repo.git", .operation = .upload, .in = &in.interface, .out = &answered.writer }, .{
                .store = u.store,
                .caller = &caller,
            }) catch |err| return if (err == error.ReadFailed) in.err.? else err;
        }
    };
    const up: Up = .{ .dir = tmp.dir, .root = root, .store = directory.store() };
    try testing_io.eachCallCanceled(gpa, io, &up, .file_read_streaming);
}

test "a cancel that stops a write of an object going down is its writer's to say, not the store's failure" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "repo.git");
    var repo_dir = try tmp.dir.openDir(io, "repo.git", .{});
    var made = try repo_mod.Repository.create(gpa, io, repo_dir, .{ .default_branch = "main", .bare = true });
    made.deinit(io);
    repo_dir.close(io);
    try tmp.dir.createDirPath(io, "objects");
    var objects = try tmp.dir.openDir(io, "objects", .{});
    defer objects.close(io);
    var directory: server.Directory = .{ .dir = .of(objects) };
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    // An object of several packets in the store, so its data takes writes
    // of its own on the way down.
    const content = try gpa.alloc(u8, 3 * pkt_line.max_data);
    defer gpa.free(content);
    @memset(content, 'd');
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(content, &digest, .{});
    var oid: [64]u8 = undefined;
    _ = std.mem.print(&oid, "{x}", .{&digest}) catch unreachable;
    const store = directory.store();
    var source: Io.Reader = .fixed(content);
    try store.vtable.write.?(store.context, io, "repo.git", &.{ .oid = oid, .size = content.len }, &source);

    var asked: Io.Writer.Allocating = .init(gpa);
    defer asked.deinit();
    const w = &asked.writer;
    try pkt_line.write(w, "version 1\n");
    try pkt_line.flush(w);
    try pkt_line.print(w, "get-object {s}\n", .{&oid});
    try pkt_line.flush(w);
    try pkt_line.write(w, "quit\n");
    try pkt_line.flush(w);

    const Down = struct {
        dir: Io.Dir,
        root: []const u8,
        store: server.Store,
        asked: []const u8,
        fn authorize(_: *Caller, _: []const u8, _: server.Access) Verdict {
            return .{ .allow = "ada" };
        }
        fn now(_: *Caller) i64 {
            return 1790244000;
        }
        // The caller owns the writer, and says why it failed.
        pub fn run(d: *const @This(), run_io: Io) !void {
            var in: Io.Reader = .fixed(d.asked);
            var in_buffer: [pkt_line.max_line]u8 = undefined;
            var limited = in.limited(.unlimited, &in_buffer);
            const file = try d.dir.createFile(run_io, "answered", .{});
            defer file.close(run_io);
            var out_buffer: [4096]u8 = undefined;
            var out = file.writerStreaming(run_io, &out_buffer);
            var caller: Caller = .{ .vtable = &.{ .authorize = authorize, .now = now } };
            _ = serve(gpa, run_io, .{ .root = d.root, .path = "/repo.git", .operation = .download, .in = &limited.interface, .out = &out.interface }, .{
                .store = d.store,
                .caller = &caller,
            }) catch |err| return if (err == error.WriteFailed) out.err.? else err;
        }
    };
    const down: Down = .{ .dir = tmp.dir, .root = root, .store = store, .asked = asked.written() };
    try testing_io.eachCallCanceled(gpa, io, &down, .file_write_streaming);
}

/// One connection asked `requests`, each its lines, to the repository
/// `repo.git` under `root`: everything it answered, a line to a line, `==`
/// for a flush and `--` for a delimiter. The caller's.
fn ask(gpa: std.mem.Allocator, io: Io, root: []const u8, options: transfer.Options, requests: []const []const []const u8) ![]u8 {
    var asked: Io.Writer.Allocating = .init(gpa);
    defer asked.deinit();
    for (requests) |lines| {
        for (lines) |line| try pkt_line.print(&asked.writer, "{s}\n", .{line});
        try pkt_line.flush(&asked.writer);
    }
    return answerTo(gpa, io, root, options, asked.written());
}

/// `ask`, of a connection that sends `asked` as it is.
fn answerTo(gpa: std.mem.Allocator, io: Io, root: []const u8, options: transfer.Options, asked: []const u8) ![]u8 {
    var in: Io.Reader = .fixed(asked);
    var in_buffer: [pkt_line.max_line]u8 = undefined;
    var limited = in.limited(.unlimited, &in_buffer);
    var answered: Io.Writer.Allocating = .init(gpa);
    defer answered.deinit();
    try testing.expect(try serve(gpa, io, .{ .root = root, .path = "/repo.git", .operation = .upload, .in = &limited.interface, .out = &answered.writer }, options));
    var out: Io.Reader = .fixed(answered.written());
    var out_buffer: [pkt_line.max_line]u8 = undefined;
    var out_limited = out.limited(.unlimited, &out_buffer);
    var said: std.ArrayList(u8) = .empty;
    errdefer said.deinit(gpa);
    while (true) {
        const packet = pkt_line.read(&out_limited.interface) catch break;
        switch (packet) {
            .data => |unparsed| try said.appendSlice(gpa, unparsed.readForParse()),
            .delim => try said.appendSlice(gpa, "--\n"),
            .flush => try said.appendSlice(gpa, "==\n"),
            .response_end => break,
        }
    }
    return said.toOwnedSlice(gpa);
}

test "a lock on a path that is not UTF-8 is kept, found again, and given back" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "repo.git");
    var repo_dir = try tmp.dir.openDir(io, "repo.git", .{});
    var made = try repo_mod.Repository.create(gpa, io, repo_dir, .{ .default_branch = "main", .bare = true });
    made.deinit(io);
    repo_dir.close(io);
    try tmp.dir.createDirPath(io, "objects");
    var objects = try tmp.dir.openDir(io, "objects", .{});
    defer objects.close(io);
    var directory: server.Directory = .{ .dir = .of(objects) };
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    const Who = struct {
        fn authorize(_: *Caller, _: []const u8, _: server.Access) Verdict {
            return .{ .allow = "ad\xe9" };
        }
        fn now(_: *Caller) i64 {
            return 1790244000;
        }
    };
    var caller: Caller = .{ .vtable = &.{ .authorize = Who.authorize, .now = Who.now } };
    const options: transfer.Options = .{ .store = directory.store(), .caller = &caller };

    const taken = try ask(gpa, io, root, options, &.{
        &.{"version 1"},
        &.{ "lock", "path=a\xff.bin" },
        &.{ "lock", "path=a\xff.bin" },
        &.{ "lock", "path=b.bin" },
        &.{ "list-lock", "path=a\xff.bin" },
        &.{"quit"},
    });
    defer gpa.free(taken);
    // Taken, held already, the other taken, and the one asked for listed as
    // the person's own.
    try testing.expectEqual(@as(usize, 2), std.mem.count(u8, taken, "status 201\n"));
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, taken, "status 409\n"));
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, taken, "\nlock "));
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, taken, " a\u{fffd}.bin\n"));
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, taken, " ours\n"));

    const listed = std.mem.find(u8, taken, "\nlock ").? + "\nlock ".len;
    const id = taken[listed..][0..32];
    const unlock = try gpa.print("unlock {s}", .{id});
    defer gpa.free(unlock);
    const given = try ask(gpa, io, root, options, &.{ &.{"version 1"}, &.{unlock}, &.{"list-lock"}, &.{"quit"} });
    defer gpa.free(given);
    try testing.expect(std.mem.find(u8, given, "status 4") == null);
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, given, "\nlock "));
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, given, " b.bin\n"));
}

/// A bare repository `repo.git` and a store beside it, served to everyone
/// alike: `authorize` names no one.
const Open = struct {
    tmp: testing.TmpDir,
    root: [:0]u8,
    objects: Io.Dir,
    directory: server.Directory,
    caller: Caller = .{ .vtable = &.{ .authorize = authorize, .now = now } },

    fn authorize(_: *Caller, _: []const u8, _: server.Access) Verdict {
        return .{ .allow = null };
    }

    fn now(_: *Caller) i64 {
        return 1790244000;
    }

    fn init(o: *Open, gpa: std.mem.Allocator, io: Io, config: []const u8) !void {
        var tmp = testing.tmpDir(.{ .iterate = true });
        errdefer tmp.cleanup();
        try tmp.dir.createDirPath(io, "repo.git");
        {
            var repo_dir = try tmp.dir.openDir(io, "repo.git", .{});
            defer repo_dir.close(io);
            var made = try repo_mod.Repository.create(gpa, io, repo_dir, .{ .default_branch = "main", .bare = true });
            made.deinit(io);
            const written = try repo_dir.readFileAlloc(io, "config", gpa, .limited(1 << 16));
            defer gpa.free(written);
            const whole = try gpa.print("{s}{s}", .{ written, config });
            defer gpa.free(whole);
            try repo_dir.writeFile(io, .{ .sub_path = "config", .data = whole });
        }
        try tmp.dir.createDirPath(io, "objects");
        const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
        errdefer gpa.free(root);
        const objects = try tmp.dir.openDir(io, "objects", .{});
        o.* = .{ .tmp = tmp, .root = root, .objects = objects, .directory = .{ .dir = .of(objects) } };
    }

    fn deinit(o: *Open, gpa: std.mem.Allocator, io: Io) void {
        o.objects.close(io);
        gpa.free(o.root);
        o.tmp.cleanup();
    }

    /// What one connection asking `requests` is answered, as `ask` gives it.
    fn answers(o: *Open, gpa: std.mem.Allocator, io: Io, requests: []const []const []const u8) ![]u8 {
        return ask(gpa, io, o.root, .{ .store = o.directory.store(), .caller = &o.caller }, requests);
    }

    /// What a batch of the one object `line` names is answered.
    fn batched(o: *Open, gpa: std.mem.Allocator, io: Io, line: []const u8) ![]u8 {
        var asked: Io.Writer.Allocating = .init(gpa);
        defer asked.deinit();
        try pkt_line.write(&asked.writer, "batch\n");
        try pkt_line.delim(&asked.writer);
        try pkt_line.print(&asked.writer, "{s}\n", .{line});
        try pkt_line.flush(&asked.writer);
        return answerTo(gpa, io, o.root, .{ .store = o.directory.store(), .caller = &o.caller }, asked.written());
    }
};

test "a lock taken by no one in particular is listed so that a client reads it, and given back by another such" {
    const gpa = testing.allocator;
    const io = testing.io;
    var open: Open = undefined;
    try open.init(gpa, io, "");
    defer open.deinit(gpa, io);

    const taken = try open.answers(gpa, io, &.{ &.{"version 1"}, &.{ "lock", "path=a.bin" }, &.{"list-lock"}, &.{"quit"} });
    defer gpa.free(taken);
    try testing.expect(std.mem.find(u8, taken, "status 201\n") != null);
    try testing.expect(std.mem.find(u8, taken, "\nownername=\n") != null);

    // The listing's lines, read as a client reads them.
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const from = std.mem.find(u8, taken, "--\nlock ").? + "--\n".len;
    const to = std.mem.findPos(u8, taken, from, "==\n").?;
    var lines: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, taken[from .. to - 1], '\n');
    while (it.next()) |line| try lines.append(arena, line);
    const listed = try locks.parseSshLocks(arena, .init(lines.items));
    try testing.expectEqual(@as(usize, 1), listed.len);
    try testing.expectEqualStrings("a.bin", listed[0].lock.path);
    try testing.expect(listed[0].who == .ours);

    const unlock = try arena.print("unlock {s}", .{listed[0].lock.id});
    const given = try open.answers(gpa, io, &.{ &.{"version 1"}, &.{unlock}, &.{"list-lock"}, &.{"quit"} });
    defer gpa.free(given);
    try testing.expect(std.mem.find(u8, given, "status 4") == null);
    try testing.expect(std.mem.find(u8, given, "\nlock ") == null);
}

test "the locks of a repository a group shares are the group's to read and to change" {
    if (!Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var open: Open = undefined;
    // Exactly these bits, whatever umask the suite runs under.
    try open.init(gpa, io, "[core]\n\tsharedRepository = 0660\n");
    defer open.deinit(gpa, io);
    const taken = try open.answers(gpa, io, &.{ &.{"version 1"}, &.{ "lock", "path=a.bin" }, &.{"quit"} });
    defer gpa.free(taken);
    try testing.expect(std.mem.find(u8, taken, "status 201\n") != null);
    const directory = try open.tmp.dir.statFile(io, "repo.git/lfs", .{});
    try testing.expectEqual(@as(std.posix.mode_t, 0o770), directory.permissions.toMode() & 0o777);
    const list = try open.tmp.dir.statFile(io, "repo.git/lfs/locks.json", .{});
    try testing.expectEqual(@as(std.posix.mode_t, 0o660), list.permissions.toMode() & 0o777);
}

test "an object the store holds cut short is asked for again, and replaced" {
    const gpa = testing.allocator;
    const io = testing.io;
    var open: Open = undefined;
    try open.init(gpa, io, "");
    defer open.deinit(gpa, io);
    const content = "an object\n";
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(content, &digest, .{});
    const oid = std.fmt.bytesToHex(digest, .lower);
    const store = open.directory.store();
    var whole: Io.Reader = .fixed(content);
    try store.vtable.write.?(store.context, io, "repo.git", &.{ .oid = oid, .size = content.len }, &whole);

    const batch = try gpa.print("{s} {d}", .{ &oid, content.len });
    defer gpa.free(batch);
    const held = try open.batched(gpa, io, batch);
    defer gpa.free(held);
    try testing.expect(std.mem.find(u8, held, " noop\n") != null);

    // The file cut short, as a crash may leave it.
    const path = try gpa.print("repo.git/objects/{s}/{s}/{s}", .{ oid[0..2], oid[2..4], &oid });
    defer gpa.free(path);
    try open.objects.deleteFile(io, path);
    try open.objects.writeFile(io, .{ .sub_path = path, .data = "an " });
    const short = try open.batched(gpa, io, batch);
    defer gpa.free(short);
    try testing.expect(std.mem.find(u8, short, " upload\n") != null);
    var again: Io.Reader = .fixed(content);
    try store.vtable.write.?(store.context, io, "repo.git", &.{ .oid = oid, .size = content.len }, &again);
    try testing.expectEqual(@as(?u64, content.len), try store.size(io, "repo.git", &oid));
}

test "a lock's path that no listing could carry is refused, and the listing goes on" {
    const gpa = testing.allocator;
    const io = testing.io;
    var open: Open = undefined;
    try open.init(gpa, io, "");
    defer open.deinit(gpa, io);
    // As long as a request's packet takes it, and too long for a listing's
    // line, which has the lock's id beside it.
    const long = try gpa.alloc(u8, pkt_line.max_data - 1);
    defer gpa.free(long);
    @memset(long, 'p');
    @memcpy(long[0.."path=".len], "path=");
    const said = try open.answers(gpa, io, &.{ &.{"version 1"}, &.{ "lock", long }, &.{ "lock", "path=a.bin" }, &.{"list-lock"}, &.{"quit"} });
    defer gpa.free(said);
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, said, "status 400\n"));
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, said, "\nlock "));
    try testing.expect(std.mem.endsWith(u8, said, "status 200\n==\n"));
}

test "a repository with a name too long for a file has no object the store can tell of" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var layer: testing_io.LongNames = .init(testing.io, .{});
    var directory: server.Directory = .{ .dir = .of(tmp.dir) };
    const oid: [64]u8 = @splat('a');
    if (directory.store().size(layer.io(), testing_io.long_component, &oid)) |size| {
        // Windows takes such a name for one that is not there.
        try testing.expectEqual(@as(?u64, null), size);
    } else |err| try testing.expectEqual(error.LfsStoreFailed, err);
    try testing.expectEqual(@as(usize, 0), layer.state.met);
}
