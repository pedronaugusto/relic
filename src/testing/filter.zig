//! A long-running filter process, for the suite: the server side of git's
//! filter protocol, version 2, so the same program can be configured as
//! `filter.<driver>.process` for relic and for git and the two compared.
//!
//! Clean and smudge are both ROT13, which is its own inverse, so what goes
//! in comes back out and a blob is plainly not the file it came from. The
//! arguments change what it does:
//!
//! - `--delay`: every smudge that may be delayed is, and the files are
//!   handed over one per `list_available_blobs`, so a caller has to ask
//!   more than once.
//! - `--error=<path>`: answer `status=error` for that path.
//! - `--abort`: answer `status=abort` to every clean.
//! - `--garbage`: answer the first request with bytes that are not a
//!   pkt-line, and go.
//! - `--flood`: answer the first request with more of them than any pipe
//!   holds.
//! - `--stray`: write `debug:ok`, in no pkt-line, before the first answer.
//! - `--no-smudge`: claim only the clean capability.
//! - `--log=<dir>`: write one file into the directory on the way out, named
//!   at random, holding a line per request, so a test can count how many
//!   processes ran and what each was asked.
//!
//! `zig build test` builds this and hands the tests its path when they run
//! (`testing/helpers.zig`).

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const pkt_line = @import("relic").transport.pkt_line;

const Mode = struct {
    delay: bool = false,
    error_path: ?[]const u8 = null,
    abort: bool = false,
    garbage: bool = false,
    flood: bool = false,
    stray: bool = false,
    smudge: bool = true,
    log_dir: ?[]const u8 = null,

    fn of(args: []const [:0]const u8) Mode {
        var mode: Mode = .{};
        for (args) |arg| {
            if (std.mem.eql(u8, arg, "--delay")) mode.delay = true;
            if (std.mem.eql(u8, arg, "--abort")) mode.abort = true;
            if (std.mem.eql(u8, arg, "--garbage")) mode.garbage = true;
            if (std.mem.eql(u8, arg, "--flood")) mode.flood = true;
            if (std.mem.eql(u8, arg, "--stray")) mode.stray = true;
            if (std.mem.eql(u8, arg, "--no-smudge")) mode.smudge = false;
            if (std.mem.startsWith(u8, arg, "--error=")) mode.error_path = arg["--error=".len..];
            if (std.mem.startsWith(u8, arg, "--log=")) mode.log_dir = arg["--log=".len..];
        }
        return mode;
    }
};

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const gpa = init.arena.allocator();
    const args = try init.minimal.args.toSlice(gpa);
    const mode: Mode = .of(args[1..]);

    const in_buffer = try gpa.alloc(u8, pkt_line.max_line);
    var in = Io.File.stdin().readerStreaming(io, in_buffer);
    const out_buffer = try gpa.alloc(u8, pkt_line.max_line);
    var out = Io.File.stdout().writerStreaming(io, out_buffer);
    const r = &in.interface;
    const w = &out.interface;

    var log: std.ArrayList(u8) = .empty;
    defer if (mode.log_dir) |dir| writeLog(io, dir, log.items);

    // The welcome and the version, then the capabilities offered.
    try expectLine(r, "git-filter-client");
    try expectLine(r, "version=2");
    try expectEnd(r);
    try pkt_line.write(w, "git-filter-server\n");
    try pkt_line.write(w, "version=2\n");
    try pkt_line.flush(w);
    try w.flush();
    while (try readLine(r)) |_| {}
    try pkt_line.write(w, "capability=clean\n");
    if (mode.smudge) try pkt_line.write(w, "capability=smudge\n");
    if (mode.delay) try pkt_line.write(w, "capability=delay\n");
    try pkt_line.flush(w);
    try w.flush();

    var delayed: std.array_hash_map.String([]u8) = .empty;
    var ready: std.ArrayList([]const u8) = .empty;
    var first = true;
    while (true) {
        var command: []const u8 = "";
        var path: []const u8 = "";
        var can_delay = false;
        var any = false;
        while (true) {
            const maybe = readLine(r) catch |err| switch (err) {
                error.EndOfStream => return,
                else => |e| return e,
            };
            const text = maybe orelse break;
            any = true;
            if (std.mem.startsWith(u8, text, "command=")) command = try gpa.dupe(u8, text["command=".len..]);
            if (std.mem.startsWith(u8, text, "pathname=")) path = try gpa.dupe(u8, text["pathname=".len..]);
            if (std.mem.eql(u8, text, "can-delay=1")) can_delay = true;
        }
        if (!any) continue;
        try log.print(gpa, "{s} {s}{s}\n", .{ command, path, if (can_delay) " can-delay" else "" });

        // Only a filter that offered delay keeps blobs back.
        std.debug.assert(mode.delay or delayed.count() == 0);
        if (std.mem.eql(u8, command, "list_available_blobs")) {
            try listAvailable(gpa, w, &ready, &delayed);
            continue;
        }

        var content: std.ArrayList(u8) = .empty;
        while (try readPacket(r)) |data| try content.appendSlice(gpa, data);

        if (mode.garbage and first) {
            try w.writeAll("this is not a packet");
            try w.flush();
            return;
        }
        if (mode.flood and first) {
            try w.splatByteAll('x', 1 << 20);
            try w.flush();
        }
        if (mode.stray and first) try w.writeAll("debug:ok");
        first = false;
        if (mode.error_path) |bad| if (std.mem.eql(u8, bad, path)) {
            try status(w, "error");
            continue;
        };
        if (mode.abort and std.mem.eql(u8, command, "clean")) {
            try status(w, "abort");
            continue;
        }

        var result = content.items;
        if (std.mem.eql(u8, command, "smudge")) {
            if (delayed.fetchSwapRemove(path)) |kept| {
                result = kept.value;
            } else {
                rot13(result);
                if (mode.delay and can_delay) {
                    try delayed.put(gpa, path, result);
                    try status(w, "delayed");
                    continue;
                }
            }
        } else rot13(result);

        try pkt_line.write(w, "status=success\n");
        try pkt_line.flush(w);
        var rest = result;
        while (rest.len > 0) {
            const n = @min(rest.len, pkt_line.max_data);
            try pkt_line.write(w, rest[0..n]);
            rest = rest[n..];
        }
        try pkt_line.flush(w);
        // An empty list: the status before the content stands.
        try pkt_line.flush(w);
        try w.flush();
    }
}

fn status(w: *Io.Writer, value: []const u8) !void {
    try pkt_line.print(w, "status={s}\n", .{value});
    try pkt_line.flush(w);
    try w.flush();
}

fn rot13(bytes: []u8) void {
    for (bytes) |*c| {
        c.* = switch (c.*) {
            'a'...'m', 'A'...'M' => c.* + 13,
            'n'...'z', 'N'...'Z' => c.* - 13,
            else => c.*,
        };
    }
}

fn readPacket(r: *Io.Reader) !?[]const u8 {
    return switch (try pkt_line.read(r)) {
        .data => |data| {
            const bytes = data.readForParse();
            return if (bytes.len == 0) null else bytes;
        },
        else => null,
    };
}

fn readLine(r: *Io.Reader) !?[]const u8 {
    const data = (try readPacket(r)) orelse return null;
    return std.mem.trimEnd(u8, data, "\n");
}

fn expectLine(r: *Io.Reader, want: []const u8) !void {
    const got = (try readLine(r)) orelse return error.UnexpectedFlush;
    if (!std.mem.eql(u8, got, want)) return error.UnexpectedLine;
}

fn expectEnd(r: *Io.Reader) !void {
    if (try readLine(r) != null) return error.ExpectedFlush;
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

/// Answer `list_available_blobs` with one delayed path at a time, so the
/// caller asks again; the list of ready paths is refilled from the delayed
/// ones when it runs out.
fn listAvailable(gpa: Allocator, w: *Io.Writer, ready: *std.ArrayList([]const u8), delayed: *const std.array_hash_map.String([]u8)) !void {
    // Only paths still kept back are offered as ready.
    for (ready.items) |key| std.debug.assert(delayed.contains(key));
    if (ready.items.len == 0) {
        for (delayed.keys()) |key| try ready.append(gpa, key);
    }
    if (ready.pop()) |next| try pkt_line.print(w, "pathname={s}\n", .{next});
    try pkt_line.flush(w);
    try pkt_line.write(w, "status=success\n");
    try pkt_line.flush(w);
    try w.flush();
}
