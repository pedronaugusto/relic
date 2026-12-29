//! A `git-lfs-transfer` server, for the suite: relic's own
//! (`lfs.server.Transfer`), so the same stand-in ssh can run it for
//! git-lfs and for relic and what each asked be compared.
//!
//! It is started as `<helper> --root=<dir> --log=<dir> [--user=<name>]
//! [--no-version] [--lock-cursors=<a,b,...>]
//! [--long-answer=<args|lines|version>] [--refuse-batch=<bytes>]
//! [--long-object=<bytes>] <path> <operation>`. The repository is `<root>/<path>`, made bare when there is none; its objects are kept in
//! `<root>/lfs-objects`, a `lfs.server.Directory`, and its locks where the
//! server keeps them. Every connection is `--user`, and takes locks at
//! 2026-09-24T10:00:00Z. Batch answers name each object's
//! action with an `id`, a `token` and an `expires-in`, and `get-object`,
//! `put-object` and `verify-object` are refused unless both come back.
//!
//! What a client must be held to and no server does is the helper's own:
//! `--no-version` offers no `version=1`, which a client has to refuse,
//! `--lock-cursors` answers each page of `list-lock` with the next of the
//! cursors given, `null` for none, whatever the locks are, and
//! `--long-answer` answers whatever is asked once the version is agreed with
//! eighty megabytes of arguments, or of lines; or, for `version`, answers
//! the version so. `--refuse-batch` answers a batch 403, its reason that
//! many bytes long, and `--long-object` a `get-object` with that many bytes
//! whatever the object's size, which it states as it is.
//!
//! Every request is written to a file in the `--log` directory on the way
//! out, one file per connection: the command, its arguments sorted, and its
//! lines sorted or the size of its data -- sorted because git-lfs writes
//! some of them from a map, in no order.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const relic = @import("relic");
const pkt_line = relic.transport.pkt_line;
const server = @import("relic_lfs").server;
const Transfer = server.Transfer;
const answer = @import("answer.zig");

const locked_at_unix = 1790244000; // 2026-09-24T10:00:00Z

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const gpa = init.arena.allocator();
    const args = try init.minimal.args.toSlice(gpa);
    const options = try Options.parse(gpa, args);
    const relative = std.mem.trim(u8, options.path, "/");
    var root = try Io.Dir.cwd().createDirPathOpen(io, options.root, .{});
    defer root.close(io);
    // A repository to keep the locks in, as a server's would be there.
    {
        var dir = try root.createDirPathOpen(io, relative, .{});
        defer dir.close(io);
        if (relic.repo.Repository.create(gpa, io, dir, .{ .default_branch = "main", .bare = true })) |made| {
            var repo = made;
            repo.deinit(io);
        } else |err| switch (err) {
            error.RepositoryExists => {},
            else => |e| return e,
        }
    }
    var objects = try root.createDirPathOpen(io, "lfs-objects", .{});
    defer objects.close(io);
    var directory: server.Directory = .{ .dir = .of(objects) };

    const in_buffer = try gpa.alloc(u8, pkt_line.max_line);
    var in = Io.File.stdin().readerStreaming(io, in_buffer);
    const out_buffer = try gpa.alloc(u8, pkt_line.max_line);
    var out = Io.File.stdout().writerStreaming(io, out_buffer);

    var log: std.ArrayList(u8) = .empty;
    defer if (options.log_dir) |dir| writeLog(io, dir, log.items);
    try log.print(gpa, "== {s} {s}\n", .{ options.path, options.operation });

    // The repository is bare, made above: its directory is its git directory.
    var git_dir = try root.openDir(io, relative, .{});
    defer git_dir.close(io);
    var who: Who = .{ .user = options.user };
    var tokens: Transfer.Tokens = .{ .vtable = &.{ .issue = issue, .check = check } };
    var session: Transfer.Session = .{
        .gpa = gpa,
        .io = io,
        .git_dir = .of(git_dir),
        .shared = .umask,
        .repository = relative,
        .operation = Transfer.Operation.named(options.operation) orelse return error.Usage,
        .options = .{
            .store = directory.store(),
            .caller = &who.interface,
            .tokens = &tokens,
        },
        .in = &in.interface,
        .out = &out.interface,
    };
    if (options.offer_version) {
        try session.greet();
    } else {
        try pkt_line.write(&out.interface, "locking\n");
        try pkt_line.flush(&out.interface);
        try out.interface.flush();
    }
    var lock_page: usize = 0;
    while (true) {
        const req = (try session.next(gpa)) orelse return;
        try note(gpa, &log, req);
        if (options.long_answer) |part| if (std.mem.eql(u8, part, "version") == std.mem.startsWith(u8, req.command, "version ")) {
            // A client that has had enough closes the pipe.
            longAnswer(&out.interface, part) catch return;
            continue;
        };
        if (options.lock_cursors) |script| if (std.mem.eql(u8, req.command, "list-lock")) {
            // The page's locks as the server lists them, its cursor the
            // script's.
            var cursors = std.mem.splitScalar(u8, script, ',');
            for (0..lock_page) |_| _ = cursors.next();
            lock_page += 1;
            const value = cursors.next() orelse {
                try session.status(400, &.{}, null);
                continue;
            };
            try scriptedPage(gpa, &session, req, value);
            continue;
        };
        if (options.refuse_batch) |length| if (std.mem.eql(u8, req.command, "batch")) {
            const reason = try gpa.alloc(u8, length);
            @memset(reason, 'r');
            try session.status(403, &.{}, &.{reason});
            continue;
        };
        if (options.long_object) |length| if (std.mem.startsWith(u8, req.command, "get-object ")) {
            const oid = req.command["get-object ".len..];
            const size = (try directory.store().size(io, relative, oid[0..64])) orelse return error.FileNotFound;
            // A client that has had enough closes the pipe.
            longObject(&out.interface, size, length) catch return;
            continue;
        };
        if (!try session.answer(gpa, req)) return;
    }
}

/// The connection's user, allowed everything.
const Who = struct {
    user: []const u8,
    interface: Transfer.Caller = .{ .vtable = &.{ .authorize = authorize, .now = now } },

    fn authorize(caller: *Transfer.Caller, _: []const u8, _: server.Access) Transfer.Verdict {
        const w: *Who = @fieldParentPtr("interface", caller);
        return .{ .allow = w.user };
    }

    fn now(_: *Transfer.Caller) i64 {
        return locked_at_unix;
    }
};

/// `id` the oid's first eight digits, `token` `tok-` and the same.
fn issue(_: *Transfer.Tokens, arena: Allocator, oid: []const u8) Allocator.Error!Transfer.Token {
    const short = oid[0..@min(oid.len, 8)];
    return .{ .id = try arena.dupe(u8, short), .token = try arena.print("tok-{s}", .{short}), .expires_in = 3600 };
}

fn check(_: *Transfer.Tokens, oid: []const u8, id: ?[]const u8, token: ?[]const u8) bool {
    const short = oid[0..@min(oid.len, 8)];
    const i = id orelse return false;
    const t = token orelse return false;
    return std.mem.eql(u8, i, short) and std.mem.startsWith(u8, t, "tok-") and std.mem.eql(u8, t["tok-".len..], short);
}

/// A `list-lock` page whose cursor is the script's `value`: the server's
/// answer, its `next-cursor` replaced.
fn scriptedPage(gpa: Allocator, session: *Transfer.Session, req: Transfer.Request, value: []const u8) !void {
    var captured: Io.Writer.Allocating = .init(gpa);
    _ = try answer.answerTo(session, &captured.writer, gpa, req);
    // Read the answer back and write it again with the cursor in place.
    var reader: Io.Reader = .fixed(captured.written());
    var buffer: [pkt_line.max_line]u8 = undefined;
    var limited = reader.limited(.unlimited, &buffer);
    const r = &limited.interface;
    var args: std.ArrayList([]const u8) = .empty;
    var lines: std.ArrayList([]const u8) = .empty;
    var code: u16 = 200;
    var in_lines = false;
    while (true) {
        switch (try pkt_line.read(r)) {
            .flush => break,
            .delim => in_lines = true,
            .data => |unparsed| {
                const d = unparsed.readForParse();
                const text = try gpa.dupe(u8, std.mem.trimEnd(u8, d, "\n"));
                if (std.mem.startsWith(u8, text, "status ")) {
                    code = std.fmt.parseInt(u16, text["status ".len..], 10) catch 500;
                } else if (in_lines) {
                    try lines.append(gpa, text);
                } else if (!std.mem.startsWith(u8, text, "next-cursor=")) try args.append(gpa, text);
            },
            else => return error.UnexpectedPacket,
        }
    }
    if (!std.mem.eql(u8, value, "null")) try args.append(gpa, try gpa.print("next-cursor={s}", .{value}));
    try session.status(code, args.items, lines.items);
}

/// An answer of eighty megabytes: of arguments, or of lines when `part`
/// says so.
fn longAnswer(out: *Io.Writer, part: []const u8) !void {
    const line: [64_000]u8 = @splat('x');
    try pkt_line.write(out, "status 200\n");
    const in_lines = std.mem.eql(u8, part, "lines");
    if (in_lines) try pkt_line.delim(out);
    for (0..(80 << 20) / line.len) |_| try pkt_line.write(out, &line);
    if (!in_lines) try pkt_line.delim(out);
    try pkt_line.flush(out);
    try out.flush();
}

/// A `get-object`'s answer that says `size` and sends `length` bytes.
fn longObject(out: *Io.Writer, size: u64, length: usize) !void {
    const piece: [32_000]u8 = @splat('x');
    var line: [32]u8 = undefined;
    try pkt_line.write(out, "status 200\n");
    try pkt_line.write(out, try std.mem.print(&line, "size={d}\n", .{size}));
    try pkt_line.delim(out);
    var left = length;
    while (left != 0) {
        const n = @min(left, piece.len);
        try pkt_line.write(out, piece[0..n]);
        left -= n;
    }
    try pkt_line.flush(out);
    try out.flush();
}

/// What the helper was started with: `--root=`, `--log=`, `--user=`,
/// `--lock-cursors=`, `--long-answer=`, `--refuse-batch=`,
/// `--long-object=` and `--no-version`, then the repository's path and the operation.
const Options = struct {
    root: []const u8 = ".",
    log_dir: ?[]const u8 = null,
    user: []const u8 = "ada",
    offer_version: bool = true,
    lock_cursors: ?[]const u8 = null,
    long_answer: ?[]const u8 = null,
    refuse_batch: ?usize = null,
    long_object: ?usize = null,
    path: []const u8 = "",
    operation: []const u8 = "",

    fn parse(gpa: Allocator, args: []const []const u8) !Options {
        var options: Options = .{};
        var rest: std.ArrayList([]const u8) = .empty;
        for (args[1..]) |arg| {
            if (std.mem.startsWith(u8, arg, "--root=")) {
                options.root = arg["--root=".len..];
            } else if (std.mem.startsWith(u8, arg, "--log=")) {
                options.log_dir = arg["--log=".len..];
            } else if (std.mem.startsWith(u8, arg, "--user=")) {
                options.user = arg["--user=".len..];
            } else if (std.mem.startsWith(u8, arg, "--lock-cursors=")) {
                options.lock_cursors = arg["--lock-cursors=".len..];
            } else if (std.mem.startsWith(u8, arg, "--long-answer=")) {
                options.long_answer = arg["--long-answer=".len..];
            } else if (std.mem.startsWith(u8, arg, "--refuse-batch=")) {
                options.refuse_batch = try std.fmt.parseInt(usize, arg["--refuse-batch=".len..], 10);
            } else if (std.mem.startsWith(u8, arg, "--long-object=")) {
                options.long_object = try std.fmt.parseInt(usize, arg["--long-object=".len..], 10);
            } else if (std.mem.eql(u8, arg, "--no-version")) {
                options.offer_version = false;
            } else try rest.append(gpa, arg);
        }
        if (rest.items.len != 2) return error.Usage;
        options.path = rest.items[0];
        options.operation = rest.items[1];
        return options;
    }
};

fn note(gpa: Allocator, log: *std.ArrayList(u8), req: Transfer.Request) !void {
    // A lock's id is the server's own, a random one each run.
    if (std.mem.startsWith(u8, req.command, "unlock ")) {
        try log.appendSlice(gpa, "> unlock <id>\n");
    } else try log.print(gpa, "> {s}\n", .{req.command});
    const args = try gpa.dupe([]const u8, req.args);
    sortStrings(args);
    for (args) |a| try log.print(gpa, "  {s}\n", .{a});
    if (req.data) try log.print(gpa, "  -- {s} bytes\n", .{req.arg("size") orelse "?"});
    const lines = try gpa.dupe([]const u8, req.lines);
    sortStrings(lines);
    for (lines) |l| try log.print(gpa, "  -- {s}\n", .{l});
}

fn sortStrings(items: [][]const u8) void {
    std.sort.insertion([]const u8, items, {}, struct {
        fn less(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.less);
}

fn writeLog(io: Io, dir_path: []const u8, text: []const u8) void {
    var raw: [8]u8 = undefined;
    io.random(&raw);
    var name_buf: [64]u8 = undefined;
    const name = std.mem.print(&name_buf, "{x}.log", .{&raw}) catch return;
    var dir = Io.Dir.cwd().openDir(io, dir_path, .{}) catch return;
    defer dir.close(io);
    dir.writeFile(io, .{ .sub_path = name, .data = text }) catch {};
}
