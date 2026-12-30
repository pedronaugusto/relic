//! What a git server says first, and how its refs are asked for.
//!
//! A server speaks one of two dialects. Protocol v2 opens with
//! `version 2` and a list of capabilities, and nothing else until it is
//! asked; refs are a command, `ls-refs`, that can be narrowed to the
//! prefixes a fetch needs. Protocols v0 and v1 open by listing every ref at
//! once, the first line carrying the capabilities after a NUL, peeled tags
//! as `<name>^{}` lines and the symbolic refs as `symref=` capabilities.
//! relic asks for v2 and reads whichever it is given, which is how git falls
//! back to a server that predates v2 — and it is the only dialect
//! `git-receive-pack` has.

const ErrorNamespace = @This();
const Self = @This();

const std = @import("std");
const expect = @import("shakedown").expect;
const aegis = @import("aegis");
const shakedown = @import("shakedown");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const hash = @import("../hash/hash.zig");
const object = @import("../object/object.zig");
const decimal = @import("../text.zig").decimal;
const date = @import("../text.zig").date;
const pkt_line = @import("../codec.zig").pkt_line;
const connection = @import("connection.zig");

const Oid = hash.Oid;
const Connection = connection.Connection;

/// What relic calls itself in an `agent` capability.
pub const agent = "relic/0.3";

/// Room for a `sessionId`.
pub const session_id_len = 48;

/// A name for a conversation's side, as `session-id=` carries it, in the
/// role git's trace2 session id has: the time, in UTC to the microsecond,
/// as git writes its, then random bits where git names the host and the
/// process, which say as surely that two are not the same.
pub fn sessionId(io: Io, buf: *[session_id_len]u8) []const u8 {
    var random: [8]u8 = undefined;
    io.random(&random);
    return sessionIdAt(Io.Clock.real.now(io), random, buf);
}

/// The session id for the time `now` and the random bits `random`. The
/// date is relic's one calendar's, in UTC: a time with no calendar date is
/// written as the epoch, as git's `show_date` writes it, and a year before
/// the first as 0, as relic writes every date.
fn sessionIdAt(now: Io.Timestamp, random: [8]u8, buf: *[session_id_len]u8) []const u8 {
    // trace2's session id writes the time to the microsecond.
    const micro = Microseconds.fromTimestamp(now, .down);
    // The microseconds into its second: under a million, so never saturated, and
    // unsigned, as a signed count is written with its sign ("+123456").
    const into_second = micro.floor(.literal("1s")).saturatingDurationTo(micro).raw();
    const micros = std.math.cast(u20, into_second) orelse aegis.assert.never("the microseconds into a second are under a million");
    const cal = date.calendarUtc(date.seconds(now));
    const year: u64 = std.math.cast(u64, cal.year) orelse 0;
    const fields = .{ year, @as(u8, cal.month) + 1, cal.day, cal.hour, cal.minute, cal.second, micros, &random };
    // A calendar's year is at most ten digits (C's int of years from 1900).
    return std.mem.print(buf, "{d:0>4}{d:0>2}{d:0>2}T{d:0>2}{d:0>2}{d:0>2}.{d:0>6}Z-R{x}", fields) catch aegis.assert.never("29 bytes of time and 18 of the rest fit in 48");
}

const Microseconds = aegis.units.Instant(.real, .microsecond, i96);

/// Which dialect the server opened in.
pub const Version = enum { v0, v1, v2 };

/// Errors from the opening message and from listing refs.
pub const Error = error{
    /// `version <n>` for an `n` this release does not speak.
    UnsupportedProtocolVersion,
    /// The server's objects are named with a hash this repository does not
    /// use. git refuses the same mismatch.
    ObjectFormatMismatch,
    /// An `object-format` this release has no hash for.
    UnknownObjectFormat,
    /// Server options for a server that speaks v0 or v1: git's "server
    /// options require protocol version 2 or later".
    ServerOptionsNeedV2,
    /// Server options for a v2 server that does not advertise
    /// `server-option`: git's "server doesn't support 'server-option'".
    ServerOptionNotSupported,
    /// `object-info` of a server that speaks v0 or v1: git's "object-info
    /// requires protocol v2".
    ObjectInfoNeedsV2,
    /// `object-info` of a v2 server that does not advertise it: git's
    /// "object-info capability is not enabled on the server".
    ObjectInfoNotEnabled,
} || connection.Error;

/// One ref the server has.
pub const RemoteRef = struct {
    name: []const u8,
    /// The object it names; zero for an unborn ref.
    oid: Oid,
    /// The ref it points at, for a symbolic ref such as `HEAD`.
    symref_target: ?[]const u8 = null,
    /// The object an annotated tag peels to.
    peeled: ?Oid = null,
    /// A symbolic ref whose target does not exist yet: `HEAD` in an empty
    /// repository.
    unborn: bool = false,
};

/// The server's opening message.
pub const Advertisement = struct {
    pub const Error = ErrorNamespace.Error;

    arena: std.heap.ArenaAllocator,
    version: Version,
    /// Each capability as advertised: `name` or `name=value`.
    capabilities: []const []const u8,
    /// Every ref, in the order advertised. Only v0 and v1 list them here;
    /// v2 lists them on request.
    refs: []const RemoteRef,
    /// The hash the server's object names are written with.
    kind: hash.Kind,
    /// A shallow v0 server's boundary, from its advertisement.
    shallow: []const Oid = &.{},
    /// What this side answers a v2 server's `promisor-remote` with, sent
    /// with every command: the promisor remotes it took.
    promisor_reply: ?[]const u8 = null,

    /// Release everything.
    pub fn deinit(adv: *Advertisement) void {
        adv.arena.deinit();
        adv.* = undefined;
    }

    /// Whether the server advertised `name`, with or without a value.
    pub fn has(adv: *const Advertisement, name: []const u8) bool {
        return adv.value(name) != null;
    }

    /// The value of a `name=value` capability, empty for a bare `name`, or
    /// `null` when it is not advertised. The last one wins when a
    /// capability is advertised twice.
    pub fn value(adv: *const Advertisement, name: []const u8) ?[]const u8 {
        var found: ?[]const u8 = null;
        for (adv.capabilities) |cap| {
            if (std.mem.eql(u8, cap, name)) {
                found = "";
            } else if (cap.len > name.len and std.mem.startsWith(u8, cap, name) and cap[name.len] == '=') {
                found = cap[name.len + 1 ..];
            }
        }
        return found;
    }

    /// Whether a v2 command advertises `feature` among its values:
    /// `fetch=shallow wait-for-done` has `shallow`.
    pub fn commandHas(adv: *const Advertisement, command: []const u8, feature: []const u8) bool {
        const features = adv.value(command) orelse return false;
        var it = std.mem.tokenizeScalar(u8, features, ' ');
        while (it.next()) |f| {
            if (std.mem.eql(u8, f, feature)) return true;
        }
        return false;
    }

    /// Every `symref=<name>:<target>` a v0 server advertised, as pairs.
    fn symrefTarget(adv: *const Advertisement, name: []const u8) ?[]const u8 {
        for (adv.capabilities) |cap| {
            const rest = if (std.mem.startsWith(u8, cap, "symref=")) cap["symref=".len..] else continue;
            const colon = std.mem.findScalar(u8, rest, ':') orelse continue;
            if (std.mem.eql(u8, rest[0..colon], name)) return rest[colon + 1 ..];
        }
        return null;
    }
};

/// Read the server's opening message from `conn`.
///
/// `kind` is the hash of the repository on this side, or `null` for one
/// that does not exist yet — a clone takes whatever the server has.
pub fn readAdvertisement(gpa: Allocator, conn: *Connection, kind: ?hash.Kind) Self.Error!Advertisement {
    var adv: Advertisement = .{
        .arena = .init(gpa),
        .version = .v0,
        .capabilities = &.{},
        .refs = &.{},
        .kind = .sha1,
    };
    errdefer adv.arena.deinit();
    const arena = adv.arena.allocator();
    const in = try conn.advertisement();

    var capabilities: std.ArrayList([]const u8) = .empty;
    var refs: std.ArrayList(RemoteRef) = .empty;
    var shallow: std.ArrayList(Oid) = .empty;
    var first = true;
    var saw_format = false;
    while (true) {
        const packet = try conn.readPacket(in);
        const data = switch (packet) {
            .flush => break,
            .delim, .response_end => return error.ProtocolError,
            .data => |d| std.mem.trimEnd(u8, d.readForParse(), "\n"),
        };
        if (std.mem.startsWith(u8, data, "ERR ")) {
            conn.setMessage(data[4..]);
            return error.RemoteError;
        }
        if (first and std.mem.startsWith(u8, data, "version ")) {
            first = false;
            const number = data["version ".len..];
            if (std.mem.eql(u8, number, "2")) {
                adv.version = .v2;
            } else if (std.mem.eql(u8, number, "1")) {
                adv.version = .v1;
            } else return error.UnsupportedProtocolVersion;
            continue;
        }
        if (adv.version == .v2) {
            try capabilities.append(arena, try arena.dupe(u8, data));
            continue;
        }
        // v0 and v1: `<oid> <name>`, the first with its capabilities after
        // a NUL.
        var line = data;
        if (first or (refs.items.len == 0 and capabilities.items.len == 0)) {
            if (std.mem.findScalar(u8, line, 0)) |nul| {
                var it = std.mem.tokenizeScalar(u8, line[nul + 1 ..], ' ');
                while (it.next()) |cap| try capabilities.append(arena, try arena.dupe(u8, cap));
                line = line[0..nul];
                for (capabilities.items) |cap| {
                    if (std.mem.startsWith(u8, cap, "object-format=")) {
                        adv.kind = hash.Kind.parse(cap["object-format=".len..]) catch return error.UnknownObjectFormat;
                        saw_format = true;
                    }
                }
            }
        }
        first = false;
        // A shallow server says where its history ends, after its refs.
        if (std.mem.startsWith(u8, line, "shallow ")) {
            try shallow.append(arena, Oid.parse(adv.kind, line["shallow ".len..]) catch return error.ProtocolError);
            continue;
        }
        const space = std.mem.findScalar(u8, line, ' ') orelse return error.ProtocolError;
        const oid = Oid.parse(adv.kind, line[0..space]) catch return error.ProtocolError;
        const name = line[space + 1 ..];
        if (std.mem.eql(u8, name, "capabilities^{}")) continue;
        if (std.mem.endsWith(u8, name, "^{}")) {
            if (refs.items.len == 0) return error.ProtocolError;
            const last = &refs.items[refs.items.len - 1];
            if (!std.mem.eql(u8, last.name, name[0 .. name.len - 3])) return error.ProtocolError;
            last.peeled = oid;
            continue;
        }
        try refs.append(arena, .{ .name = try arena.dupe(u8, name), .oid = oid });
    }
    adv.capabilities = try capabilities.toOwnedSlice(arena);
    if (adv.version == .v2) {
        if (adv.value("object-format")) |format| {
            adv.kind = hash.Kind.parse(format) catch return error.UnknownObjectFormat;
            saw_format = true;
        }
    }
    // Without `object-format` the server is SHA-1, which is what it was
    // before the capability existed.
    if (!saw_format) adv.kind = .sha1;
    if (kind) |local| {
        if (local != adv.kind) return error.ObjectFormatMismatch;
    }
    for (refs.items) |*ref| {
        if (adv.symrefTarget(ref.name)) |target| ref.symref_target = target;
    }
    adv.refs = try refs.toOwnedSlice(arena);
    adv.shallow = try shallow.toOwnedSlice(arena);
    return adv;
}

/// A server's refs, as `listRefs` returns them.
pub const RefList = struct {
    pub const Error = ErrorNamespace.Error;

    arena: std.heap.ArenaAllocator,
    refs: []const RemoteRef,

    /// Release everything.
    pub fn deinit(list: *RefList) void {
        list.arena.deinit();
        list.* = undefined;
    }

    /// The ref named exactly `name`, or `null`.
    pub fn find(list: *const RefList, name: []const u8) ?RemoteRef {
        for (list.refs) |ref| {
            if (std.mem.eql(u8, ref.name, name)) return ref;
        }
        return null;
    }
};

/// What `listRefs` asks for.
pub const ListOptions = struct {
    /// Only refs beginning with one of these; empty asks for every ref.
    prefixes: []const []const u8 = &.{},
    /// `--server-option`s, which only a v2 server takes.
    server_options: []const []const u8 = &.{},
};

/// Whether `server_options` can go to the server: none, or a v2 one that
/// takes them, as git's `die_if_server_options` and
/// `ensure_server_supports_v2` decide.
pub fn checkServerOptions(adv: *const Advertisement, server_options: []const []const u8) Self.Error!void {
    if (server_options.len == 0) return;
    if (adv.version != .v2) return error.ServerOptionsNeedV2;
    if (!adv.has("server-option")) return error.ServerOptionNotSupported;
}

/// The refs the server has, asking with `ls-refs` under v2 and taking them
/// from the advertisement under v0 and v1.
pub fn listRefs(gpa: Allocator, conn: *Connection, adv: *const Advertisement, options: ListOptions) Self.Error!RefList {
    var list: RefList = .{ .arena = .init(gpa), .refs = &.{} };
    errdefer list.arena.deinit();
    const arena = list.arena.allocator();
    try checkServerOptions(adv, options.server_options);
    var refs: std.ArrayList(RemoteRef) = .empty;

    if (adv.version != .v2) {
        for (adv.refs) |ref| {
            if (!matchesPrefix(ref.name, options.prefixes)) continue;
            try refs.append(arena, .{
                .name = try arena.dupe(u8, ref.name),
                .oid = ref.oid,
                .symref_target = if (ref.symref_target) |t| try arena.dupe(u8, t) else null,
                .peeled = ref.peeled,
            });
        }
        // A v0 server lists no unborn `HEAD`, but says where it points.
        if (adv.symrefTarget("HEAD")) |target| {
            var listed = false;
            for (refs.items) |ref| {
                if (std.mem.eql(u8, ref.name, "HEAD")) listed = true;
            }
            if (!listed and matchesPrefix("HEAD", options.prefixes)) {
                try refs.append(arena, .{ .name = "HEAD", .oid = .zero(adv.kind), .symref_target = try arena.dupe(u8, target), .unborn = true });
            }
        }
        list.refs = try refs.toOwnedSlice(arena);
        return list;
    }

    const w = try conn.request();
    writeCommand(w, adv, "ls-refs", .{ .server_options = options.server_options }) catch |err| return conn.writeFailed(err);
    const unborn = adv.commandHas("ls-refs", "unborn");
    (struct {
        fn args(out: *Io.Writer, prefixes: []const []const u8, want_unborn: bool) !void {
            try pkt_line.write(out, "peel\n");
            try pkt_line.write(out, "symrefs\n");
            if (want_unborn) try pkt_line.write(out, "unborn\n");
            for (prefixes) |prefix| try pkt_line.print(out, "ref-prefix {s}\n", .{prefix});
            try pkt_line.flush(out);
        }
    }).args(w, options.prefixes, unborn) catch |err| return conn.writeFailed(err);

    const in = try conn.response();
    while (true) {
        const packet = try conn.readPacket(in);
        const data = switch (packet) {
            .flush, .response_end => break,
            .delim => return error.ProtocolError,
            .data => |d| std.mem.trimEnd(u8, d.readForParse(), "\n"),
        };
        if (std.mem.startsWith(u8, data, "ERR ")) {
            conn.setMessage(data[4..]);
            return error.RemoteError;
        }
        try refs.append(arena, try parseLsRefsLine(arena, adv.kind, data));
    }
    list.refs = try refs.toOwnedSlice(arena);
    return list;
}

/// Errors from `parseLsRefsLine`.
pub const ParseLsRefsLineError = Allocator.Error || error{ProtocolError};

/// One line of an `ls-refs` response:
/// `<oid> <name>[ symref-target:<target>][ peeled:<oid>]`, or
/// `unborn <name>[ symref-target:<target>]`.
pub fn parseLsRefsLine(arena: Allocator, kind: hash.Kind, line: []const u8) ParseLsRefsLineError!RemoteRef {
    var it = std.mem.splitScalar(u8, line, ' ');
    const first = it.next() orelse return error.ProtocolError;
    const name = it.next() orelse return error.ProtocolError;
    if (name.len == 0) return error.ProtocolError;
    var ref: RemoteRef = .{ .name = try arena.dupe(u8, name), .oid = .zero(kind) };
    if (std.mem.eql(u8, first, "unborn")) {
        ref.unborn = true;
    } else {
        ref.oid = Oid.parse(kind, first) catch return error.ProtocolError;
    }
    while (it.next()) |attribute| {
        if (std.mem.startsWith(u8, attribute, "symref-target:")) {
            ref.symref_target = try arena.dupe(u8, attribute["symref-target:".len..]);
        } else if (std.mem.startsWith(u8, attribute, "peeled:")) {
            ref.peeled = Oid.parse(kind, attribute["peeled:".len..]) catch return error.ProtocolError;
        }
    }
    return ref;
}

fn matchesPrefix(name: []const u8, prefixes: []const []const u8) bool {
    if (prefixes.len == 0) return true;
    for (prefixes) |prefix| {
        if (std.mem.startsWith(u8, name, prefix)) return true;
    }
    return false;
}

/// The head of a v2 command: `command=<name>`, the capabilities this side
/// sends back, and the delimiter before the arguments.
/// What a v2 command's capabilities carry beside the server's own.
pub const CommandExtras = struct {
    /// `session-id`, to a server that advertises it.
    session_id: ?[]const u8 = null,
    /// `server-option` lines, checked first with `checkServerOptions`.
    server_options: []const []const u8 = &.{},
};

pub fn writeCommand(w: *Io.Writer, adv: *const Advertisement, command: []const u8, extras: CommandExtras) pkt_line.WriteError!void {
    // As git writes them: `ls-refs` and `bundle-uri` with a newline,
    // `fetch` without (they are separate functions in git), the
    // capabilities without, the arguments with; `bundle-uri` after the
    // capabilities, which git's `get_remote_bundle_uri` sends first. A
    // fetch's server options come before its object format, as git's
    // `write_fetch_command_and_capabilities` writes them, and the others'
    // after every capability, as `get_remote_refs` does.
    const bundle_uri = std.mem.eql(u8, command, "bundle-uri");
    const fetch = std.mem.eql(u8, command, "fetch");
    const object_info = std.mem.eql(u8, command, "object-info");
    if (std.mem.eql(u8, command, "ls-refs")) {
        try pkt_line.print(w, "command={s}\n", .{command});
    } else if (!bundle_uri) try pkt_line.print(w, "command={s}", .{command});
    if (adv.has("agent")) try pkt_line.print(w, "agent={s}", .{agent});
    if (extras.session_id) |sid| if (adv.has("session-id")) try pkt_line.print(w, "session-id={s}", .{sid});
    if (fetch or object_info) for (extras.server_options) |option| try pkt_line.print(w, "server-option={s}", .{option});
    if (adv.has("object-format")) try pkt_line.print(w, "object-format={s}", .{adv.kind.name()});
    // git's `send_capabilities`, which `ls-refs` and `bundle-uri` send;
    // `fetch` and `object-info` go through `write_command_and_capabilities`,
    // which has none.
    if (!fetch and !object_info) if (adv.promisor_reply) |names| try pkt_line.print(w, "promisor-remote={s}", .{names});
    if (!fetch and !object_info) for (extras.server_options) |option| try pkt_line.print(w, "server-option={s}", .{option});
    if (bundle_uri) try pkt_line.write(w, "command=bundle-uri\n");
    try pkt_line.delim(w);
}

/// What a v2 server's `bundle-uri` command lists: its `key=value` lines as
/// sent, read by `transport/bundle/uri.zig`'s `List.parseLine`. None from
/// a server that does not advertise the command, v0 and v1 included, as
/// git asks only one that does. The lines are `arena`'s.
pub fn bundleUri(arena: Allocator, conn: *Connection, adv: *const Advertisement) Self.Error![]const []const u8 {
    if (adv.version != .v2 or !adv.has("bundle-uri")) return &.{};
    const w = try conn.request();
    (struct {
        fn send(out: *Io.Writer, a: *const Advertisement) !void {
            try writeCommand(out, a, "bundle-uri", .{});
            try pkt_line.flush(out);
        }
    }).send(w, adv) catch |err| return conn.writeFailed(err);
    const in = try conn.response();
    var lines: std.ArrayList([]const u8) = .empty;
    while (true) {
        switch (try conn.readPacket(in)) {
            .flush, .response_end => break,
            .delim => return error.ProtocolError,
            .data => |d| try lines.append(arena, try arena.dupe(u8, std.mem.trimEnd(u8, d.readForParse(), "\n"))),
        }
    }
    return lines.items;
}

/// What an `object-info` request asks of each object.
pub const ObjectInfoRequest = struct {
    oids: []const Oid,
    size: bool = false,
    type: bool = false,
    extras: CommandExtras = .{},
};

/// What a v2 server's `object-info` answers, one entry per object asked:
/// git 2.56's `fetch_object_info_results`. An attribute the server does
/// not advertise in `object-info=` is not asked, and its list is `null`.
pub const ObjectInfo = struct {
    sizes: ?[]const u64 = null,
    types: ?[]const object.Type = null,
    /// The objects the server does not have.
    unrecognized: []const bool,
};

/// Ask a v2 server `object-info` of `request.oids`: git 2.56's
/// `fetch_object_info`, which cat-file's `remote-object-info` asks. The
/// attributes asked are those wanted that the server names in its
/// `object-info=`; with none, the request is an existence check. An answer
/// out of git's shape is `error.ProtocolError`. The lists are `arena`'s.
pub fn objectInfo(arena: Allocator, conn: *Connection, adv: *const Advertisement, request: ObjectInfoRequest) Self.Error!ObjectInfo {
    if (adv.version != .v2) return error.ObjectInfoNeedsV2;
    const offered = adv.value("object-info") orelse return error.ObjectInfoNotEnabled;
    const ask_size = request.size and hasFeature(offered, "size");
    const ask_type = request.type and hasFeature(offered, "type");
    const w = try conn.request();
    (struct {
        fn send(out: *Io.Writer, a: *const Advertisement, r: ObjectInfoRequest, size: bool, kind: bool) !void {
            try writeCommand(out, a, "object-info", r.extras);
            if (size) try pkt_line.write(out, "size");
            if (kind) try pkt_line.write(out, "type");
            for (r.oids) |oid| try pkt_line.print(out, "oid {f}", .{oid});
            try pkt_line.flush(out);
        }
    }).send(w, adv, request, ask_size, ask_type) catch |err| return conn.writeFailed(err);
    const in = try conn.response();

    // The attributes, in the order the server answers them.
    const wanted = @as(usize, @intFromBool(ask_size)) + @intFromBool(ask_type);
    var size_at: ?usize = null;
    var type_at: ?usize = null;
    for (0..wanted) |i| {
        const line = switch (try conn.readPacket(in)) {
            .data => |d| std.mem.trimEnd(u8, d.readForParse(), "\n"),
            else => return error.ProtocolError,
        };
        if (std.mem.eql(u8, line, "size") and ask_size and size_at == null) {
            size_at = i;
        } else if (std.mem.eql(u8, line, "type") and ask_type and type_at == null) {
            type_at = i;
        } else return error.ProtocolError;
    }
    const sizes: ?[]u64 = if (size_at != null) try arena.alloc(u64, request.oids.len) else null;
    const types: ?[]object.Type = if (type_at != null) try arena.alloc(object.Type, request.oids.len) else null;
    const unrecognized = try arena.alloc(bool, request.oids.len);
    @memset(unrecognized, false);
    var hex_buf: [hash.max_hex_len]u8 = undefined;
    for (request.oids, 0..) |oid, i| {
        const line = switch (try conn.readPacket(in)) {
            .data => |d| std.mem.trimEnd(u8, d.readForParse(), "\n"),
            else => return error.ProtocolError,
        };
        var values: std.ArrayList([]const u8) = .empty;
        var it = std.mem.splitScalar(u8, line, ' ');
        while (it.next()) |v| try values.append(arena, v);
        if (!std.mem.eql(u8, values.items[0], oid.hex(&hex_buf))) return error.ProtocolError;
        // `<oid> ` alone: the server does not have it.
        if (values.items.len >= 2 and values.items[1].len == 0) {
            unrecognized[i] = true;
            continue;
        }
        if (values.items.len != wanted + 1) return error.ProtocolError;
        if (size_at) |at| {
            const text = values.items[at + 1];
            sizes.?[i] = decimal.digits(u64, text) orelse return error.ProtocolError;
        }
        if (type_at) |at| types.?[i] = object.Type.parse(values.items[at + 1]) catch return error.ProtocolError;
    }
    switch (try conn.readPacket(in)) {
        .flush => {},
        else => return error.ProtocolError,
    }
    return .{ .sizes = sizes, .types = types, .unrecognized = unrecognized };
}

/// Whether a capability's value, its features separated by spaces, names
/// `feature`: git's `server_supports_feature`.
fn hasFeature(value: []const u8, feature: []const u8) bool {
    var it = std.mem.tokenizeScalar(u8, value, ' ');
    while (it.next()) |f| if (std.mem.eql(u8, f, feature)) return true;
    return false;
}

const testing = std.testing;

test "a session id is its time in UTC to the microsecond, unsigned, the epoch where the time has no calendar date, then its random bits" {
    const random: [8]u8 = .{ 0x01, 0x23, 0x45, 0x67, 0x89, 0xab, 0xcd, 0xef };
    var buf: [session_id_len]u8 = undefined;
    for ([_]struct { i96, []const u8 }{
        .{ 1_700_000_000_123_456_789, "20231114T221320.123456Z-R0123456789abcdef" },
        .{ 253_402_300_799_999_999_000, "99991231T235959.999999Z-R0123456789abcdef" },
        .{ 10_000_000_000_000_000_000_000_000_000, "19700101T000000.000000Z-R0123456789abcdef" },
        .{ -1_000, "19691231T235959.999999Z-R0123456789abcdef" },
    }) |case| {
        try testing.expectEqualStrings(case[1], sessionIdAt(.{ .nanoseconds = case[0] }, random, &buf));
    }
}

test "a v0 advertisement reads its refs, peels and symbolic refs" {
    const gpa = testing.allocator;
    var wire: Io.Writer.Allocating = .init(gpa);
    defer wire.deinit();
    const a = "1111111111111111111111111111111111111111";
    const b = "2222222222222222222222222222222222222222";
    try pkt_line.print(&wire.writer, "{s} HEAD\x00multi_ack thin-pack side-band-64k symref=HEAD:refs/heads/main agent=git/2\n", .{a});
    try pkt_line.print(&wire.writer, "{s} refs/heads/main\n", .{a});
    try pkt_line.print(&wire.writer, "{s} refs/tags/v1\n", .{b});
    try pkt_line.print(&wire.writer, "{s} refs/tags/v1^{{}}\n", .{a});
    try pkt_line.flush(&wire.writer);

    var fake: Fake = .init(wire.written());
    var adv = try readAdvertisement(gpa, &fake.connection, .sha1);
    defer adv.deinit();
    try expect.equal(Version.v0, adv.version);
    try testing.expect(adv.has("side-band-64k"));
    try testing.expectEqualStrings("git/2", adv.value("agent").?);
    try expect.equal(@as(usize, 3), adv.refs.len);
    try testing.expectEqualStrings("refs/heads/main", adv.refs[0].symref_target orelse adv.refs[0].name);
    try testing.expect(adv.refs[2].peeled.?.eql(try Oid.parse(.sha1, a)));

    var list = try listRefs(gpa, &fake.connection, &adv, .{ .prefixes = &.{"refs/tags/"} });
    defer list.deinit();
    try expect.equal(@as(usize, 1), list.refs.len);
}

test "an empty v0 repository advertises capabilities and no refs" {
    const gpa = testing.allocator;
    var wire: Io.Writer.Allocating = .init(gpa);
    defer wire.deinit();
    try pkt_line.print(&wire.writer, "{s} capabilities^{{}}\x00report-status delete-refs object-format=sha1\n", .{&@as([40]u8, @splat('0'))});
    try pkt_line.flush(&wire.writer);
    var fake: Fake = .init(wire.written());
    var adv = try readAdvertisement(gpa, &fake.connection, .sha1);
    defer adv.deinit();
    try expect.equal(@as(usize, 0), adv.refs.len);
    try testing.expect(adv.has("delete-refs"));
}

test "each message is held to the connection's limit by itself, and one past it is refused with the limit named" {
    const gpa = testing.allocator;
    var wire: Io.Writer.Allocating = .init(gpa);
    defer wire.deinit();
    for (0..2) |message| {
        for (0..20) |i| try pkt_line.print(&wire.writer, "{f} refs/heads/{d:0>2}{s}\n", .{ Oid.zero(.sha1), i, if (i == 0 and message == 0) "\x00ofs-delta" else "" });
        try pkt_line.flush(&wire.writer);
    }
    const len = wire.written().len;
    const first = (len + "\x00ofs-delta".len) / 2;
    for ([_]u64{ first, first - 1 }) |most| {
        var fake: Fake = .init(wire.written());
        var said: connection.Message = .{};
        fake.connection.message_to = &said;
        fake.connection.limitMessages(.fromRaw(most));
        var adv = readAdvertisement(gpa, &fake.connection, .sha1) catch |err| {
            try testing.expect(most < first);
            try testing.expectEqual(error.MessageTooLarge, err);
            var buf: [80]u8 = undefined;
            try testing.expectEqualStrings(try std.mem.print(&buf, "the server said more than {d} bytes in one message", .{most}), said.text());
            continue;
        };
        defer adv.deinit();
        try testing.expect(most == first);
        try testing.expectEqual(20, adv.refs.len);
        // The next is counted from nothing.
        const in = try fake.connection.response();
        while (try fake.connection.readPacket(in) != .flush) {}
    }
}

test "a server's error and a mismatched hash are refused by name" {
    const gpa = testing.allocator;
    {
        var wire: Io.Writer.Allocating = .init(gpa);
        defer wire.deinit();
        try pkt_line.write(&wire.writer, "ERR access denied\n");
        var fake: Fake = .init(wire.written());
        try expect.failure(error.RemoteError, readAdvertisement(gpa, &fake.connection, .sha1));
        try testing.expectEqualStrings("access denied", fake.connection.message());
    }
    {
        var wire: Io.Writer.Allocating = .init(gpa);
        defer wire.deinit();
        try pkt_line.write(&wire.writer, "version 2\n");
        try pkt_line.write(&wire.writer, "object-format=sha256\n");
        try pkt_line.flush(&wire.writer);
        var fake: Fake = .init(wire.written());
        try expect.failure(error.ObjectFormatMismatch, readAdvertisement(gpa, &fake.connection, .sha1));
    }
}

test "an ls-refs line carries its symbolic target, its peel, or its unborn state" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const a = "1111111111111111111111111111111111111111";
    const head = try parseLsRefsLine(arena, .sha1, a ++ " HEAD symref-target:refs/heads/main");
    try testing.expectEqualStrings("refs/heads/main", head.symref_target.?);
    const tag = try parseLsRefsLine(arena, .sha1, a ++ " refs/tags/v1 peeled:" ++ a);
    try testing.expect(tag.peeled != null);
    const unborn = try parseLsRefsLine(arena, .sha1, "unborn HEAD symref-target:refs/heads/main");
    try testing.expect(unborn.unborn);
    try expect.failure(error.ProtocolError, parseLsRefsLine(arena, .sha1, "xyz refs/heads/a"));
}

test "fuzz: any advertisement is refs or a named error" {
    try shakedown.check(testing.allocator, {}, fuzzAdvertisement, .{});
}

fn fuzzAdvertisement(_: void, case: *shakedown.Case) anyerror!void {
    var scratch: [2048]u8 = undefined;
    const input = scratch[0..shakedown.gen.intRange(case.source, usize, 0, scratch.len)];
    case.source.bytes(input);
    var fake: Fake = .init(input);
    var adv = readAdvertisement(testing.allocator, &fake.connection, null) catch |err| return refused(err);
    defer adv.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var lines = std.mem.splitScalar(u8, input, '\n');
    while (lines.next()) |line| {
        if (parseLsRefsLine(arena_state.allocator(), adv.kind, line)) |ref| {
            try testing.expect(ref.name.len != 0);
        } else |err| try refused(err);
    }
}

/// A named refusal is one of the two outcomes the fuzzer allows (refs are
/// the other); running out of memory, which the testing allocator never
/// does here, is neither, and fails the case.
fn refused(err: anyerror) anyerror!void {
    if (err == error.OutOfMemory) return err;
}

/// A connection whose server said `bytes` and hears nothing, for the tests
/// of what is read.
pub const Fake = struct {
    buffer: [pkt_line.max_line]u8 = undefined,
    fixed: Io.Reader,
    limited: Io.Reader.Limited = undefined,
    sink: Io.Writer.Discarding,
    connection: Connection,

    const vtable: Connection.VTable = .{
        .advertisement = advertisement,
        .request = request,
        .response = response,
        .failure = failure,
        .deinit = deinit,
    };

    /// A connection whose server says `bytes`.
    pub fn init(bytes: []const u8) Fake {
        return .{
            .fixed = .fixed(bytes),
            .sink = .init(&.{}),
            .connection = .{ .context = undefined, .vtable = &vtable, .stateless = false },
        };
    }

    fn self(context: *anyopaque, c: *Connection) *Fake {
        _ = context;
        return @alignCast(@fieldParentPtr("connection", c)); // this vtable is installed only on a Fake's own connection
    }

    fn advertisement(context: *anyopaque, c: *Connection) connection.Error!*Io.Reader {
        const f = self(context, c);
        f.limited = f.fixed.limited(.unlimited, &f.buffer);
        return &f.limited.interface;
    }

    fn request(context: *anyopaque, c: *Connection) connection.Error!*Io.Writer {
        return &self(context, c).sink.writer;
    }

    fn response(context: *anyopaque, c: *Connection) connection.Error!*Io.Reader {
        return &self(context, c).limited.interface;
    }

    fn failure(_: *anyopaque, _: *Connection) connection.Error {
        return error.ConnectionFailed;
    }

    fn deinit(_: Io, _: *anyopaque) void {}
};
