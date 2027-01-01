//! The suite's custom transfer agent: git-lfs's protocol over its standard
//! input and output, the objects kept as files named by their SHA-256 in a
//! directory, and every line it was sent written to a log of its own, one
//! per process, so git-lfs and relic can be handed the same agent and what
//! each said to it compared.
//!
//! `relic-lfs-agent <objects-dir> <log-dir> [refuse-init | --pieces=<n> | --into=<dir> | --linked | --linger=<ms>]`:
//! `--pieces` says a download's progress in that many lines, a byte each;
//! `--into` writes a download where a store whose objects are in `<dir>` has
//! it, and names that file; `--linked` names a link to what it wrote;
//! `--linger` takes that long to end once told to
//! `terminate`, and logs `{"event":"ended"}` when it does.

const std = @import("std");
const Io = std.Io;

const strand = @import("strand");

const Message = struct {
    event: []const u8 = "",
    oid: []const u8 = "",
    size: u64 = 0,
    path: []const u8 = "",
};

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len < 3) return error.MissingArguments;
    const objects = args[1];
    const pieces: u32 = if (args.len > 3 and std.mem.startsWith(u8, args[3], "--pieces=")) try std.fmt.parseInt(u32, args[3]["--pieces=".len..], 10) else 0;
    const into: ?[]const u8 = if (args.len > 3 and std.mem.startsWith(u8, args[3], "--into=")) args[3]["--into=".len..] else null;
    const linked = args.len > 3 and std.mem.eql(u8, args[3], "--linked");
    const linger: ?i64 = if (args.len > 3 and std.mem.startsWith(u8, args[3], "--linger=")) try std.fmt.parseInt(i64, args[3]["--linger=".len..], 10) else null;
    const refuse_init = args.len > 3 and std.mem.eql(u8, args[3], "refuse-init");

    var raw: [12]u8 = undefined;
    io.random(&raw);
    const log_path = try arena.print("{s}/{x}.log", .{ args[2], &raw });
    const log = try Io.Dir.cwd().createFile(io, log_path, .{});
    defer log.close(io);
    var log_buf: [4096]u8 = undefined;
    var log_writer = log.writer(io, &log_buf);

    var in_buf: [64 * 1024]u8 = undefined;
    var in = Io.File.stdin().readerStreaming(io, &in_buf);
    var out_buf: [4096]u8 = undefined;
    var out = Io.File.stdout().writerStreaming(io, &out_buf);
    const w = &out.interface;

    var line: Io.Writer.Allocating = .init(arena);
    while (true) {
        line.clearRetainingCapacity();
        _ = try in.interface.streamDelimiterEnding(&line.writer, '\n');
        if (in.interface.bufferedLen() == 0) return;
        in.interface.toss(1);
        try log_writer.interface.print("{s}\n", .{line.written()});
        try log_writer.interface.flush();
        const msg = try strand.json.parseLeakyOwned(Message, arena, line.written(), .{ .ignore_unknown_fields = true });
        if (std.mem.eql(u8, msg.event, "init")) {
            try w.writeAll(if (refuse_init) "{\"error\":{\"code\":32,\"message\":\"refused by the agent\"}}\n" else "{}\n");
        } else if (std.mem.eql(u8, msg.event, "upload")) {
            const to = try arena.print("{s}/{s}", .{ objects, msg.oid });
            try Io.Dir.cwd().copyFile(msg.path, Io.Dir.cwd(), to, io, .{});
            try w.print("{{\"event\":\"progress\",\"oid\":\"{s}\",\"bytesSoFar\":{d},\"bytesSinceLast\":{d}}}\n", .{ msg.oid, msg.size, msg.size });
            try w.print("{{\"event\":\"complete\",\"oid\":\"{s}\"}}\n", .{msg.oid});
        } else if (std.mem.eql(u8, msg.event, "download")) {
            const from = try arena.print("{s}/{s}", .{ objects, msg.oid });
            const tmp = if (into) |dir|
                try arena.print("{s}/{s}/{s}/{s}", .{ dir, msg.oid[0..2], msg.oid[2..4], msg.oid })
            else
                try arena.print("{s}/{s}-{s}-{x}", .{ objects, if (linked) "held" else "tmp", msg.oid, &raw });
            if (Io.Dir.cwd().copyFile(from, Io.Dir.cwd(), tmp, io, .{ .make_path = into != null })) |_| {
                for (0..pieces) |i| try w.print("{{\"event\":\"progress\",\"oid\":\"{s}\",\"bytesSoFar\":{d},\"bytesSinceLast\":1}}\n", .{ msg.oid, i + 1 });
                if (pieces == 0)
                    try w.print("{{\"event\":\"progress\",\"oid\":\"{s}\",\"bytesSoFar\":{d},\"bytesSinceLast\":{d}}}\n", .{ msg.oid, msg.size, msg.size });
                const named = if (linked) try arena.print("{s}/tmp-{s}-{x}", .{ objects, msg.oid, &raw }) else tmp;
                if (linked) try Io.Dir.cwd().symLink(io, tmp, named, .{});
                try w.print("{{\"event\":\"complete\",\"oid\":\"{s}\",\"path\":", .{msg.oid});
                try strand.json.writeString(w, named, .replace);
                try w.writeAll("}\n");
            } else |_| {
                try w.print("{{\"event\":\"complete\",\"oid\":\"{s}\",\"error\":{{\"code\":404,\"message\":\"no such object\"}}}}\n", .{msg.oid});
            }
        } else if (std.mem.eql(u8, msg.event, "terminate")) {
            if (linger) |ms| {
                try io.sleep(.fromMilliseconds(ms), .awake);
                try log_writer.interface.writeAll("{\"event\":\"ended\"}\n");
                try log_writer.interface.flush();
            }
            return;
        } else return error.UnknownEvent;
        try w.flush();
    }
}
