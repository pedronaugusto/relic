//! The serving side of a fetch: git's `upload-pack`.
//!
//! A repository answers the protocol a fetching client speaks: its refs
//! advertised, the client's `want`s checked against them, its `have`s
//! acknowledged the way `multi_ack_detailed` acknowledges them until the
//! server is ready, a shallow boundary drawn by depth, by date or by ref
//! when one is asked for, and a pack of what the client lacks, filtered as
//! a partial clone asks, sent on the side-band. Protocol v2's `ls-refs`,
//! `fetch` and, under `uploadpack.advertiseBundleURIs`, `bundle-uri` are
//! answered, and v0's single conversation, over a pipe where the server
//! remembers the conversation (`serve`) and over HTTP where every request
//! carries all of it again (`serveRequest`, git's `--stateless-rpc`).
//!
//! relic uses it in process for a `file://` remote, as git runs its own
//! `upload-pack` for one — which is how a shallow or partial clone of a
//! repository on the same machine is had — and a program of one's own can
//! serve a repository with it over whatever carries bytes.

const Self = @This();

const std = @import("std");
const expect = @import("shakedown").expect;
const decimal = @import("../text.zig").decimal;
const shakedown = @import("shakedown");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const assert = aegis.assert;

const hash = @import("../hash/hash.zig");
const object = @import("../object/object.zig");
const odb_mod = @import("../odb/odb.zig");
const pkt_line = @import("../codec.zig").pkt_line;
const protocol = @import("../wire.zig").protocol;
const object_walk = @import("../walk/object/walk.zig");
const rev_parse = @import("../repo/rev_parse.zig");
const filter_spec = @import("../wire.zig").filter_spec;
const ignore = @import("../patterns.zig").ignore;
const rev_walk = @import("../walk/walk.zig");
const local = @import("local.zig");
const input = @import("input.zig");
const in_process = @import("in_process.zig");
const connection = @import("../wire.zig").connection;
const promisors = @import("../wire.zig").promisors;
const side_band = @import("../wire.zig").side_band;
const repo_mod = @import("../repo/repo.zig");
const config_mod = @import("../config/config.zig");
const program = @import("../process.zig").program;
const aegis = @import("aegis");
const warning = @import("../report.zig").warning;

const Oid = hash.Oid;
const Connection = connection.Connection;

/// Errors from serving.
pub const Error = error{
    /// The client asked for something malformed, or out of order.
    ProtocolError,
    /// The client wanted an object this server does not offer. The client
    /// was told with an `ERR` line.
    NotOurRef,
    /// A filter this server does not apply, or filtering while it is not
    /// allowed. The client was told.
    FilterRefused,
    /// The client said more than `Options.max_message_bytes`. It was told.
    MessageTooLarge,
    /// Writing to the client failed.
    WriteFailed,
    /// `uploadpack.packObjectsHook` is set and no `Options.programs` was
    /// given to run it with.
    PackObjectsHookNotRun,
    /// `uploadpack.packObjectsHook` is set with no value, which git dies
    /// on.
    InvalidPackObjectsHook,
    /// The program making the pack failed: the client was told on channel
    /// three, as git's "git-pack-objects died with error" tells it.
    PackObjectsFailed,
} || program.Error || Io.Reader.Error || odb_mod.Error || object_walk.Error || local.Error || config_mod.ValueError || Allocator.Error || Io.Cancelable;

/// What the server allows, as git's `upload_pack.*` settings say; `null`
/// takes the served repository's own setting.
pub const Options = struct {
    stateless: bool = false,
    /// `uploadpack.allowFilter`.
    allow_filter: ?bool = null,
    /// `uploadpack.allowTipSHA1InWant`: any ref's tip, advertised or not.
    allow_tip: ?bool = null,
    /// `uploadpack.allowReachableSHA1InWant`: anything a ref reaches.
    allow_reachable: ?bool = null,
    /// `uploadpack.allowAnySHA1InWant`: anything at all.
    allow_any: ?bool = null,
    /// `uploadpack.advertiseBundleURIs`: protocol v2's `bundle-uri`
    /// command, answered with every `bundle.*` setting.
    advertise_bundle_uris: ?bool = null,
    /// `uploadpack.allowRefInWant`: protocol v2's `want-ref`, a ref asked
    /// for by name and answered in `wanted-refs`.
    allow_ref_in_want: ?bool = null,
    /// `uploadpack.allowSidebandAll`: protocol v2's `sideband-all`, every
    /// line of a fetch's response on the side band.
    allow_sideband_all: ?bool = null,
    /// For `uploadpack.packObjectsHook`, which makes the pack in place of
    /// this process when the configuration the repository cannot write
    /// names one.
    programs: ?program.Programs,
    /// Where what git's upload-pack says on its standard error goes: a
    /// `bundle.*` setting with no value, left out of `bundle-uri`.
    warnings: ?*warning.Warnings = null,
    /// The most taken of one request, its framing counted: a v2 command
    /// with its arguments, or a v0 client's wants and all its haves. One
    /// that says more is refused with `error.MessageTooLarge`. A clone of a
    /// million refs says about 50 MB.
    max_message_bytes: aegis.units.Bytes(u64) = .literal("256MiB"),
};

/// Which filters a client may ask for: `uploadpackfilter.allow`, the
/// fallback, `uploadpackfilter.<filter>.allow` for one, and
/// `uploadpackfilter.tree.maxDepth`, which allows `tree` up to that depth.
/// Read from the configuration when the server is made: a caller only reads them.
pub const FilterRules = struct {
    fallback: bool = true,
    /// Each named filter's word, the last one said winning.
    named: [6]?bool = @splat(null),
    tree_max_depth: ?u64 = null,

    /// git's `list_object_filter_config_name`, in the order of `named`.
    const names = [_][]const u8{ "blob:none", "blob:limit", "tree", "sparse:oid", "object:type", "combine" };

    /// Every value in order, a malformed one refused wherever it stands, as
    /// git's `parse_object_filter_config` dies on it: a rule misread as its
    /// default would serve what it was written to refuse.
    fn read(config: *const config_mod.Config) config_mod.ValueError!FilterRules {
        var rules: FilterRules = .{};
        for (config.entries.items) |entry| {
            if (!std.mem.eql(u8, entry.section, "uploadpackfilter")) continue;
            const value = entry.value;
            if (!entry.has_subsection) {
                if (std.mem.eql(u8, entry.name, "allow")) rules.fallback = try config_mod.parseBool(value orelse "true");
                continue;
            }
            const at = for (names, 0..) |name, i| {
                if (std.mem.eql(u8, name, entry.subsection)) break i;
            } else null;
            if (std.mem.eql(u8, entry.name, "allow")) {
                // Read for a filter git does not know too.
                const allow = try config_mod.parseBool(value orelse "true");
                if (at) |i| rules.named[i] = allow;
            } else if (at == 2 and std.mem.eql(u8, entry.name, "maxdepth")) {
                // As git's: a depth allows `tree` too.
                rules.named[2] = true;
                rules.tree_max_depth = try config_mod.parseInteger(u64, value orelse return error.NotAnInteger);
            }
        }
        return rules;
    }

    fn index(spec: filter_spec.Spec) usize {
        return switch (spec) {
            .blob_none => 0,
            .blob_limit => 1,
            .tree_depth => 2,
            .sparse_oid => 3,
            .object_type => 4,
            .combine => 5,
        };
    }
};

/// A repository, serving.
pub const Server = struct {
    gpa: Allocator,
    io: Io,
    remote: *local.Remote,
    version: protocol.Version,
    stateless: bool,
    /// Whether a ref may have moved since the client read it, as over HTTP,
    /// so that a v0 want a ref reaches is taken for one of the refs sent.
    refs_may_move: bool,
    allow_filter: bool,
    allow_tip: bool,
    allow_reachable: bool,
    allow_any: bool,
    advertise_bundle_uris: bool,
    allow_ref_in_want: bool,
    allow_sideband_all: bool,
    /// `uploadpack.blobPackfileUri` has a value: protocol v2's
    /// `packfile-uris`, the objects it names sent as packs to download.
    allow_packfile_uris: bool,
    filters: FilterRules,
    /// `transfer.advertiseObjectInfo`: protocol v2's `object-info`.
    advertise_object_info: bool,
    /// `transfer.advertiseSID`: the id this server names itself by, its
    /// length in `session_id_buf`; zero for none.
    session_id_buf: [protocol.session_id_len]u8 = undefined,
    session_id_len: usize = 0,
    /// `uploadpack.keepAlive`: the quiet while a pack is made after which
    /// the client is sent an empty packet on the side band; none when zero
    /// or less.
    keepalive: aegis.units.Duration(.second, i64),
    /// `uploadpack.packObjectsHook`, read only where the repository cannot
    /// write it: the command run in place of `git pack-objects`, with that
    /// command line after it. The inner `null` is the name set bare.
    pack_objects_hook: ??[]const u8,
    programs: ?program.Programs,
    warnings: ?*warning.Warnings,
    /// `Options.max_message_bytes`.
    max_message_bytes: aegis.units.Bytes(u64),
    /// A client answered `promisor-remote` taking one of this repository's
    /// promisor remotes, so what that remote promises and this repository
    /// lacks is left out of a pack: git's `--missing=allow-promisor`.
    promisor_taken: bool = false,

    /// Serve `remote` in `version`; `stateless` for HTTP, where every
    /// request stands alone. A malformed setting is refused, as git's
    /// upload-pack dies on it (`git_config_bool`, `git_config_int`).
    pub fn init(gpa: Allocator, io: Io, remote: *local.Remote, version: protocol.Version, options: Options) config_mod.ValueError!Server {
        const config = remote.repo.configuration();
        const any = options.allow_any orelse (try config.getBool("uploadpack.allowanysha1inwant", false));
        var s: Server = .{
            .gpa = gpa,
            .io = io,
            .remote = remote,
            .version = version,
            .stateless = options.stateless,
            .refs_may_move = options.stateless,
            .allow_filter = options.allow_filter orelse (try config.getBool("uploadpack.allowfilter", false)),
            .allow_tip = any or (options.allow_tip orelse (try config.getBool("uploadpack.allowtipsha1inwant", false))),
            .allow_reachable = any or (options.allow_reachable orelse (try config.getBool("uploadpack.allowreachablesha1inwant", false))),
            .allow_any = any,
            .advertise_bundle_uris = options.advertise_bundle_uris orelse advertisesBundleUris(config),
            .allow_ref_in_want = options.allow_ref_in_want orelse (try config.getBool("uploadpack.allowrefinwant", false)),
            .allow_sideband_all = options.allow_sideband_all orelse (try config.getBool("uploadpack.allowsidebandall", false)),
            .allow_packfile_uris = namesPackfileUris(config),
            .filters = try .read(config),
            .advertise_object_info = try config.getBool("transfer.advertiseobjectinfo", false),
            .keepalive = .fromRaw(try config.getInt(c_int, "uploadpack.keepalive", 5)),
            .pack_objects_hook = if (config.findProtected("uploadpack.packobjectshook")) |entry| entry.value else null,
            .programs = options.programs,
            .warnings = options.warnings,
            .max_message_bytes = options.max_message_bytes,
        };
        if (try config.getBool("transfer.advertisesid", false)) s.session_id_len = protocol.sessionId(io, &s.session_id_buf).len;
        return s;
    }

    fn db(s: *Server) *odb_mod.Odb {
        return s.remote.repo.objectDatabase();
    }

    /// Every `uploadpack.blobPackfileUri`, read as git's pack-objects
    /// reads them: `<object-hash> <pack-hash> <uri>`, an object named
    /// once.
    fn packfileUris(s: *Server, arena: Allocator) Allocator.Error!Exclusions {
        var exclusions: Exclusions = .{};
        const hex_len = s.kind().hexLen();
        var it = s.remote.repo.configuration().iterate(&.{"uploadpack.blobpackfileuri"});
        while (it.next()) |entry| {
            const value = entry.value orelse {
                exclusions.refused = "error: missing value for 'uploadpack.blobpackfileuri'\n";
                return exclusions;
            };
            const well_formed = value.len > 2 * hex_len + 2 and value[hex_len] == ' ' and value[2 * hex_len + 1] == ' ';
            const oid = if (well_formed) s.parseOid(value[0..hex_len]) else null;
            if (oid == null or s.parseOid(value[hex_len + 1 .. 2 * hex_len + 1]) == null) {
                exclusions.refused = try arena.print("fatal: value of uploadpack.blobpackfileuri must be of the form '<object-hash> <pack-hash> <uri>' (got '{s}')\n", .{value});
                return exclusions;
            }
            const slot = try exclusions.by_oid.getOrPut(arena, oid.?);
            if (slot.found_existing) {
                exclusions.refused = try arena.print("fatal: object already configured in another uploadpack.blobpackfileuri (got '{s}')\n", .{value});
                return exclusions;
            }
            slot.value_ptr.* = .{ .pack_hash = value[hex_len + 1 .. 2 * hex_len + 1], .uri = value[2 * hex_len + 2 ..] };
        }
        return exclusions;
    }

    fn kind(s: *Server) hash.Kind {
        return s.remote.repo.objectFormat();
    }

    /// The server's first message: its refs and capabilities in v0, its
    /// capabilities in v2.
    pub fn advertise(s: *Server, w: *Io.Writer) Self.Error!void {
        (switch (s.version) {
            .v2 => s.advertiseV2(w),
            .v0, .v1 => s.advertiseV0(w),
        }) catch |err| switch (err) {
            error.PacketTooLong => return error.WriteFailed,
            else => |e| return e,
        };
    }

    fn advertiseV2(s: *Server, w: *Io.Writer) (pkt_line.WriteError || config_mod.ValueError)!void {
        try pkt_line.write(w, "version 2\n");
        try pkt_line.print(w, "agent={s}\n", .{protocol.agent});
        try pkt_line.write(w, "ls-refs=unborn\n");
        try pkt_line.print(w, "fetch=shallow wait-for-done{s}{s}{s}{s}\n", .{
            if (s.allow_filter) " filter" else "",
            if (s.allow_ref_in_want) " ref-in-want" else "",
            if (s.allow_sideband_all) " sideband-all" else "",
            if (s.allow_packfile_uris) " packfile-uris" else "",
        });
        try pkt_line.write(w, "server-option\n");
        try pkt_line.print(w, "object-format={s}\n", .{s.kind().name()});
        if (s.sessionId()) |sid| try pkt_line.print(w, "session-id={s}\n", .{sid});
        // git 2.56 names the attributes it answers.
        if (s.advertise_object_info) try pkt_line.write(w, "object-info=size type\n");
        if (s.advertise_bundle_uris) try pkt_line.write(w, "bundle-uri\n");
        // `promisor.advertise`: the promisor remotes this one borrows from.
        var arena_state: std.heap.ArenaAllocator = .init(s.gpa);
        defer arena_state.deinit();
        if (try promisors.advertisement(arena_state.allocator(), s.remote.repo.configuration(), null)) |info| {
            try pkt_line.print(w, "promisor-remote={s}\n", .{info});
        }
        try pkt_line.flush(w);
    }

    fn capabilitiesV0(s: *Server, out: *std.ArrayList(u8), head_target: ?[]const u8) Allocator.Error!void {
        const gpa = s.gpa;
        try out.appendSlice(gpa, "multi_ack thin-pack side-band side-band-64k ofs-delta shallow deepen-since deepen-not deepen-relative no-progress include-tag multi_ack_detailed");
        if (s.allow_tip) try out.appendSlice(gpa, " allow-tip-sha1-in-want");
        if (s.allow_reachable) try out.appendSlice(gpa, " allow-reachable-sha1-in-want");
        if (s.stateless) try out.appendSlice(gpa, " no-done");
        if (head_target) |t| try out.print(gpa, " symref=HEAD:{s}", .{t});
        if (s.allow_filter) try out.appendSlice(gpa, " filter");
        if (s.sessionId()) |sid| try out.print(gpa, " session-id={s}", .{sid});
        try out.print(gpa, " object-format={s} agent={s}", .{ s.kind().name(), protocol.agent });
    }

    fn advertiseV0(s: *Server, w: *Io.Writer) (pkt_line.WriteError || Error)!void {
        var refs = try s.remote.listRefs(s.gpa, s.io, &.{});
        defer refs.deinit();
        var caps: std.ArrayList(u8) = .empty;
        defer caps.deinit(s.gpa);
        var head_target: ?[]const u8 = null;
        for (refs.refs) |ref| {
            if (std.mem.eql(u8, ref.name, "HEAD")) head_target = ref.symref_target;
        }
        try s.capabilitiesV0(&caps, head_target);
        var first = true;
        for (refs.refs) |ref| {
            if (ref.unborn) continue;
            if (first) {
                try pkt_line.print(w, "{f} {s}\x00{s}\n", .{ ref.oid, ref.name, caps.items });
                first = false;
            } else try pkt_line.print(w, "{f} {s}\n", .{ ref.oid, ref.name });
            if (ref.peeled) |p| try pkt_line.print(w, "{f} {s}^{{}}\n", .{ p, ref.name });
        }
        if (first) try pkt_line.print(w, "{f} capabilities^{{}}\x00{s}\n", .{ Oid.zero(s.kind()), caps.items });
        // A shallow server says where its history ends, as git's does.
        const boundary = try s.gpa.alloc(Oid, s.db().shallow.count());
        defer s.gpa.free(boundary);
        var it = s.db().shallow.keyIterator();
        var i: usize = 0;
        while (it.next()) |oid| : (i += 1) boundary[i] = oid.*;
        Oid.sort(boundary);
        for (boundary) |oid| try pkt_line.print(w, "shallow {f}\n", .{oid});
        try pkt_line.flush(w);
    }

    /// A whole conversation over a pipe: the advertisement, then every
    /// request until the client ends it.
    pub fn serve(s: *Server, out: *Io.Writer, in: *Io.Reader) Self.Error!void {
        // git's upload-pack runs with replace refs off.
        const followed = s.db().pauseReplacements();
        defer s.db().resumeReplacements(followed);
        try s.advertise(out);
        out.flush() catch return error.WriteFailed;
        switch (s.version) {
            .v2 => while (try s.commandV2(in, out)) {},
            .v0, .v1 => try s.conversationV0(in, out),
        }
        out.flush() catch return error.WriteFailed;
    }

    /// One request of a stateless conversation: a v2 command, or a v0
    /// round of wants and haves.
    pub fn serveRequest(s: *Server, out: *Io.Writer, in: *Io.Reader) Self.Error!void {
        // git's upload-pack runs with replace refs off.
        const followed = s.db().pauseReplacements();
        defer s.db().resumeReplacements(followed);
        switch (s.version) {
            .v2 => _ = try s.commandV2(in, out),
            .v0, .v1 => try s.conversationV0(in, out),
        }
        out.flush() catch return error.WriteFailed;
    }

    /// What the client says, read up to `max_message_bytes`.
    const Words = struct { in: *Io.Reader, budget: pkt_line.Budget };

    fn wordsOf(s: *const Server, in: *Io.Reader) Words {
        return .{ .in = in, .budget = .{ .most = s.max_message_bytes } };
    }

    /// The client's next line, or `error.EndOfStream` where it hung up. One
    /// past the limit ends the request, the client told of it.
    fn hear(s: *Server, words: *Words, lines: *const side_band.Lines) Error!pkt_line.Packet {
        return words.budget.read(words.in) catch |err| switch (err) {
            error.BadPacket => error.ProtocolError,
            error.EndOfStream, error.ReadFailed => |e| e,
            error.MessageTooLarge => s.refusePlain(lines, "upload-pack: the request is larger than {d} bytes", .{words.budget.most.raw()}, error.MessageTooLarge),
        };
    }

    // ------------------------------------------------------------------
    // Protocol v2
    // ------------------------------------------------------------------

    /// A command's arguments, each read when it is asked for and good until
    /// the next is.
    const Arguments = struct {
        server: *Server,
        words: *Words,
        lines: *const side_band.Lines,
        ended: bool,

        fn next(a: *Arguments) Error!?[]const u8 {
            if (a.ended) return null;
            const packet = a.server.hear(a.words, a.lines) catch |err| switch (err) {
                error.EndOfStream => return error.ProtocolError,
                else => |e| return e,
            };
            switch (packet) {
                .flush => {
                    a.ended = true;
                    return null;
                },
                .data => |raw| return std.mem.trimEnd(u8, raw.readForParse(), "\n"),
                else => return error.ProtocolError,
            }
        }
    };

    /// An argument its command does not have, refused in git's words, a
    /// long one cut.
    fn unexpected(s: *Server, lines: *const side_band.Lines, arg: []const u8) Error {
        return s.refusePlain(lines, "upload-pack: unexpected line: '{s}'", .{arg[0..@min(arg.len, 256)]}, error.ProtocolError);
    }

    /// Read and answer one command. `false` at the end of the input.
    fn commandV2(s: *Server, in: *Io.Reader, out: *Io.Writer) Error!bool {
        // Banded only once a fetch asks for `sideband-all`.
        var lines: side_band.Lines = .{ .out = out };
        var arena_state: std.heap.ArenaAllocator = .init(s.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var words = s.wordsOf(in);
        var command: ?[]const u8 = null;
        // The command and its capabilities, to the delimiter its arguments
        // come after, or to the end of a request that has none.
        const has_args = while (true) {
            const packet = s.hear(&words, &lines) catch |err| switch (err) {
                error.EndOfStream => return false,
                else => |e| return e,
            };
            switch (packet) {
                .flush => if (command == null) continue else break false,
                .delim => break true,
                .response_end => return false,
                .data => |unparsed| {
                    const raw = unparsed.readForParse();
                    const line = std.mem.trimEnd(u8, raw, "\n");
                    if (std.mem.startsWith(u8, line, "command=")) {
                        // git's "requested after already requesting command".
                        if (command != null) return error.ProtocolError;
                        command = try arena.dupe(u8, line["command=".len..]);
                    }
                    // git 2.56 dies on it: "promisor-remote capability
                    // requires an argument".
                    if (std.mem.eql(u8, line, "promisor-remote")) return error.ProtocolError;
                    if (std.mem.startsWith(u8, line, "promisor-remote=")) {
                        var scratch: std.heap.ArenaAllocator = .init(s.gpa);
                        defer scratch.deinit();
                        const taken = try promisors.acceptedByClient(scratch.allocator(), s.remote.repo.configuration(), line["promisor-remote=".len..], null);
                        if (taken.len != 0) s.promisor_taken = true;
                    }
                },
            }
        };
        var args: Arguments = .{ .server = s, .words = &words, .lines = &lines, .ended = !has_args };
        const name = command orelse return error.ProtocolError;
        if (std.mem.eql(u8, name, "ls-refs")) {
            try s.lsRefs(arena, &args, &lines);
        } else if (std.mem.eql(u8, name, "fetch")) {
            try s.fetchV2(arena, &args, &lines);
        } else if (std.mem.eql(u8, name, "bundle-uri") and s.advertise_bundle_uris) {
            try s.bundleUri(arena, &args, &lines);
        } else if (std.mem.eql(u8, name, "object-info") and s.advertise_object_info) {
            try s.objectInfo(arena, &args, &lines);
        } else {
            try s.sendError(&lines, "unknown command");
            return error.ProtocolError;
        }
        lines.out.flush() catch return error.WriteFailed;
        return true;
    }

    /// git 2.56's `cap_object_info`: the attributes asked for, `size` and
    /// `type`, named in that order, then each object with its values in
    /// that order, or with a space alone when this repository does not have
    /// it; a line that is not an object's name, or not asked for at all,
    /// refused in git's words and passed over.
    fn objectInfo(s: *Server, arena: Allocator, args: *Arguments, lines: *const side_band.Lines) Error!void {
        var size = false;
        var object_type = false;
        var oids: std.ArrayList([]const u8) = .empty;
        (write: {
            while (try args.next()) |arg| {
                if (std.mem.eql(u8, arg, "size")) {
                    size = true;
                } else if (std.mem.eql(u8, arg, "type")) {
                    object_type = true;
                } else if (std.mem.startsWith(u8, arg, "oid ")) {
                    try oids.append(arena, try arena.dupe(u8, arg["oid ".len..]));
                } else lines.err("object-info: unexpected line: '{s}'", .{arg}) catch |e| break :write e;
            }
            if (oids.items.len != 0) {
                if (size) lines.write("size") catch |e| break :write e;
                if (object_type) lines.write("type") catch |e| break :write e;
                var line: std.ArrayList(u8) = .empty;
                for (oids.items) |text| {
                    const oid = s.parseOid(text) orelse {
                        lines.err("object-info: protocol error, expected to get oid, not '{s}'", .{text}) catch |e| break :write e;
                        continue;
                    };
                    line.clearRetainingCapacity();
                    try line.appendSlice(arena, text);
                    if (try s.db().exists(s.io, oid)) {
                        const header = try s.db().readHeader(s.io, oid);
                        if (size) try line.print(arena, " {d}", .{header.size});
                        if (object_type) try line.print(arena, " {s}", .{header.type.name()});
                    } else try line.append(arena, ' ');
                    lines.write(line.items) catch |e| break :write e;
                }
            }
            lines.flush() catch |e| break :write e;
        }) catch |err| return writeError(err);
    }

    fn sessionId(s: *const Server) ?[]const u8 {
        return if (s.session_id_len == 0) null else s.session_id_buf[0..s.session_id_len];
    }

    /// git's `TOO_MANY_PREFIXES`: a client that names as many is sent every
    /// ref.
    const too_many_prefixes = 65536;

    fn lsRefs(s: *Server, arena: Allocator, args: *Arguments, lines: *const side_band.Lines) Error!void {
        var peel = false;
        var symrefs = false;
        var unborn = false;
        // Each prefix once, in the order named.
        var prefixes: std.array_hash_map.String(void) = .empty;
        while (try args.next()) |arg| {
            if (std.mem.eql(u8, arg, "peel")) {
                peel = true;
            } else if (std.mem.eql(u8, arg, "symrefs")) {
                symrefs = true;
            } else if (std.mem.eql(u8, arg, "unborn")) {
                unborn = true;
            } else if (std.mem.startsWith(u8, arg, "ref-prefix ")) {
                const prefix = arg["ref-prefix ".len..];
                if (prefixes.count() == too_many_prefixes or prefixes.contains(prefix)) continue;
                try prefixes.put(arena, try arena.dupe(u8, prefix), {});
            } else return s.unexpected(lines, arg);
        }
        if (prefixes.count() == too_many_prefixes) prefixes.clearRetainingCapacity();
        var refs = try s.remote.listRefs(s.gpa, s.io, prefixes.keys());
        defer refs.deinit();
        var line: std.ArrayList(u8) = .empty;
        defer line.deinit(s.gpa);
        for (refs.refs) |ref| {
            line.clearRetainingCapacity();
            if (ref.unborn) {
                if (!unborn) continue;
                try line.print(s.gpa, "unborn {s}", .{ref.name});
            } else try line.print(s.gpa, "{f} {s}", .{ ref.oid, ref.name });
            if (symrefs) if (ref.symref_target) |t| try line.print(s.gpa, " symref-target:{s}", .{t});
            if (peel) if (ref.peeled) |p| try line.print(s.gpa, " peeled:{f}", .{p});
            try line.append(s.gpa, '\n');
            lines.write(line.items) catch |err| return writeError(err);
        }
        lines.flush() catch |err| return writeError(err);
    }

    /// git's `bundle_uri_command`: no arguments, and the served
    /// repository's `bundle.*` settings with a value as `key=value` lines.
    fn bundleUri(s: *Server, arena: Allocator, args: *Arguments, lines: *const side_band.Lines) Error!void {
        if (try args.next()) |arg| return s.refusePlain(lines, "upload-pack: bundle-uri: unexpected argument: '{s}'", .{arg[0..@min(arg.len, 256)]}, error.ProtocolError);
        for (try bundleSettings(arena, s.remote.repo.configuration(), s.warnings)) |line| lines.write(line) catch |err| return writeError(err);
        lines.flush() catch |err| return writeError(err);
    }

    fn fetchV2(s: *Server, arena: Allocator, args: *Arguments, lines: *side_band.Lines) Error!void {
        var n: Negotiation = .{ .server = s, .arena = arena };
        var seen_haves = false;
        var done = false;
        var wait_for_done = false;
        while (try args.next()) |arg| {
            if (std.mem.startsWith(u8, arg, "want ")) {
                const oid = s.parseOid(arg["want ".len..]) orelse return s.refuse(lines, "protocol error: bad want");
                if (!try s.db().exists(s.io, oid)) return s.notOurRef(lines, oid);
                if (!n.wanted.contains(oid)) {
                    try n.wanted.put(arena, oid, {});
                    try n.wants.append(arena, oid);
                }
            } else if (std.mem.startsWith(u8, arg, "have ")) {
                const oid = s.parseOid(arg["have ".len..]) orelse return s.refuse(lines, "protocol error: bad have");
                seen_haves = true;
                if (try s.db().exists(s.io, oid)) _ = try n.gotHave(oid);
            } else if (std.mem.eql(u8, arg, "done")) {
                done = true;
            } else if (std.mem.eql(u8, arg, "wait-for-done")) {
                wait_for_done = true;
            } else if (std.mem.eql(u8, arg, "ofs-delta")) {
                n.ofs_delta = true;
            } else if (std.mem.eql(u8, arg, "include-tag")) {
                n.include_tag = true;
            } else if (std.mem.eql(u8, arg, "thin-pack")) {
                n.thin = true;
            } else if (std.mem.eql(u8, arg, "no-progress")) {
                n.no_progress = true;
            } else if (s.allow_sideband_all and std.mem.eql(u8, arg, "sideband-all")) {
                lines.banded = true;
            } else if (s.allow_packfile_uris and std.mem.startsWith(u8, arg, "packfile-uris ")) {
                if (n.uri_protocols.len != 0) return s.refusePlain(lines, "multiple packfile-uris lines forbidden", .{}, error.ProtocolError);
                var protocols: std.ArrayList([]const u8) = .empty;
                var it = std.mem.splitScalar(u8, arg["packfile-uris ".len..], ',');
                while (it.next()) |protocol_name| try protocols.append(arena, protocol_name);
                n.uri_protocols = try protocols.toOwnedSlice(arena);
            } else if (try n.takeShallowArg(arg)) {
                // Recorded.
            } else if (std.mem.startsWith(u8, arg, "filter ")) {
                if (!s.allow_filter) return s.refuse(lines, "unexpected line: 'filter'");
                n.filter = try n.readFilter(lines, arg["filter ".len..]);
            } else if (s.allow_ref_in_want and std.mem.startsWith(u8, arg, "want-ref ")) {
                try n.wantRef(lines, arg["want-ref ".len..]);
            } else return s.unexpected(lines, arg);
        }
        // Packs to download are named on the side band only.
        if (!lines.banded) n.uri_protocols = &.{};
        if (n.wants.items.len == 0 and !wait_for_done) return;

        var send_pack = !seen_haves;
        if (seen_haves) {
            if (done) {
                send_pack = true;
            } else {
                (write: {
                    lines.write("acknowledgments\n") catch |e| break :write e;
                    if (n.have_obj.items.len == 0) lines.write("NAK\n") catch |e| break :write e;
                    for (n.have_obj.items) |oid| lines.print("ACK {f}\n", .{oid}) catch |e| break :write e;
                }) catch |err| return writeError(err);
                if (!wait_for_done and try n.okToGiveUp()) {
                    lines.write("ready\n") catch |err| return writeError(err);
                    lines.delim() catch |err| return writeError(err);
                    send_pack = true;
                } else {
                    lines.flush() catch |err| return writeError(err);
                }
            }
        }
        if (!send_pack) return;

        // git's `send_wanted_ref_info`.
        if (n.wanted_refs.items.len != 0) {
            lines.write("wanted-refs\n") catch |err| return writeError(err);
            for (n.wanted_refs.items) |ref| lines.print("{f} {s}\n", .{ ref.oid, ref.name }) catch |err| return writeError(err);
            lines.delim() catch |err| return writeError(err);
        }
        if (n.depth != 0 or n.deepen_since != null or n.deepen_not.count() != 0 or n.client_shallows.items.len != 0 or s.db().shallow.count() != 0) {
            lines.write("shallow-info\n") catch |err| return writeError(err);
            if (!try n.sendShallowList(lines) and s.db().shallow.count() != 0) try n.deepen(lines, infinite_depth);
            lines.delim() catch |err| return writeError(err);
        }
        // With `packfile-uris` the section is opened once the objects to
        // name are known, as git's `relay_pack_data` opens it.
        if (n.uri_protocols.len == 0) lines.write("packfile\n") catch |err| return writeError(err);
        try n.sendPack(lines, .large);
    }

    fn conversationV0(s: *Server, in: *Io.Reader, out: *Io.Writer) Error!void {
        const lines: side_band.Lines = .{ .out = out };
        var arena_state: std.heap.ArenaAllocator = .init(s.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var n: Negotiation = .{ .server = s, .arena = arena };
        var words = s.wordsOf(in);

        // The client's needs, to a flush.
        var caps: []const u8 = "";
        var offered: ?Oid.Set = null;
        // The wants no ref's value is.
        var others: std.ArrayList(Oid) = .empty;
        var any = false;
        while (true) {
            const packet = s.hear(&words, &lines) catch |err| switch (err) {
                // Asked nothing: `ls-remote`, or a client that has all of it.
                error.EndOfStream => if (!any) return else return error.ProtocolError,
                else => |e| return e,
            };
            any = true;
            const raw = switch (packet) {
                .flush => break,
                .data => |d| d.readForParse(),
                else => return error.ProtocolError,
            };
            const line = std.mem.trimEnd(u8, raw, "\n");
            if (std.mem.startsWith(u8, line, "want ")) {
                const rest = line["want ".len..];
                const hex_len = s.kind().hexLen();
                if (rest.len < hex_len) return s.refuse(&lines, "protocol error: bad want");
                const oid = s.parseOid(rest[0..hex_len]) orelse return s.refuse(&lines, "protocol error: bad want");
                if (n.wants.items.len == 0 and rest.len > hex_len) caps = try arena.dupe(u8, rest[hex_len..]);
                if (offered == null and !s.allow_any) offered = try s.offeredValues(arena);
                const is_offered = if (offered) |values| values.contains(oid) else false;
                if (!is_offered and !try s.db().exists(s.io, oid)) return s.notOurRef(&lines, oid);
                if (!n.wanted.contains(oid)) {
                    if (!is_offered and !s.allow_any) try others.append(arena, oid);
                    try n.wanted.put(arena, oid, {});
                    try n.wants.append(arena, oid);
                }
            } else if (try n.takeShallowArg(line)) {
                // Recorded.
            } else if (std.mem.startsWith(u8, line, "filter ")) {
                if (!s.allow_filter) return s.refuse(&lines, "filtering not allowed");
                n.filter = try n.readFilter(&lines, line["filter ".len..]);
            } else return s.refuse(&lines, "protocol error: unexpected line");
        }
        if (n.wants.items.len == 0) return;
        if (others.items.len != 0) if (try n.unreached(others.items, &offered.?)) |oid| return s.notOurRef(&lines, oid);

        var multi_ack: u2 = 0;
        var no_done = false;
        var band: Band = .none;
        var it = std.mem.tokenizeScalar(u8, caps, ' ');
        while (it.next()) |cap| {
            if (std.mem.eql(u8, cap, "multi_ack_detailed")) multi_ack = 2;
            if (std.mem.eql(u8, cap, "multi_ack") and multi_ack == 0) multi_ack = 1;
            if (std.mem.eql(u8, cap, "no-done")) no_done = true;
            if (std.mem.eql(u8, cap, "side-band-64k")) band = .large;
            if (std.mem.eql(u8, cap, "side-band") and band == .none) band = .small;
            if (std.mem.eql(u8, cap, "ofs-delta")) n.ofs_delta = true;
            if (std.mem.eql(u8, cap, "include-tag")) n.include_tag = true;
            if (std.mem.eql(u8, cap, "deepen-relative")) n.deepen_relative = true;
            if (std.mem.eql(u8, cap, "thin-pack")) n.thin = true;
            if (std.mem.eql(u8, cap, "no-progress")) n.no_progress = true;
        }

        if (n.depth != 0 or n.deepen_since != null or n.deepen_not.count() != 0 or n.client_shallows.items.len != 0) {
            if (try n.sendShallowList(&lines)) lines.flush() catch |err| return writeError(err);
        }
        lines.out.flush() catch return error.WriteFailed;

        if (!try n.commonCommits(&words, &lines, multi_ack, no_done)) return;
        try n.sendPack(&lines, band);
    }

    /// What a v0 client may want whatever else is allowed: the values of the
    /// refs advertised, and what each peels to; a hidden ref's too where
    /// `uploadpack.allowTipSHA1InWant` or `allowReachableSHA1InWant` is set,
    /// as git's `is_our_ref` allows it. In `arena`.
    fn offeredValues(s: *Server, arena: Allocator) Error!Oid.Set {
        var refs = if (s.allow_tip or s.allow_reachable)
            try s.remote.listAllRefs(s.gpa, s.io, &.{})
        else
            try s.remote.listRefs(s.gpa, s.io, &.{});
        defer refs.deinit();
        var values: Oid.Set = .empty;
        for (refs.refs) |ref| {
            if (ref.unborn) continue;
            try values.put(arena, ref.oid, {});
            if (ref.peeled) |peeled| try values.put(arena, peeled, {});
        }
        return values;
    }

    fn parseOid(s: *Server, text: []const u8) ?Oid {
        return Oid.parse(s.kind(), std.mem.trim(u8, text, " ")) catch null;
    }

    fn sendError(_: *Server, lines: *const side_band.Lines, text: []const u8) Error!void {
        lines.err("upload-pack: {s}\n", .{text}) catch return error.WriteFailed;
        lines.out.flush() catch return error.WriteFailed;
    }

    fn refuse(s: *Server, lines: *const side_band.Lines, text: []const u8) Error {
        try s.sendError(lines, text);
        return if (std.mem.find(u8, text, "filter") != null) error.FilterRefused else error.ProtocolError;
    }

    /// An error in the server's own words, as git's `packet_writer_error`
    /// sends one with no `upload-pack:` before it, and the conversation
    /// ends.
    fn refusePlain(_: *Server, lines: *const side_band.Lines, comptime fmt: []const u8, args: anytype, err: Error) Error {
        lines.err(fmt ++ "\n", args) catch return error.WriteFailed;
        lines.out.flush() catch return error.WriteFailed;
        return err;
    }

    fn notOurRef(s: *Server, lines: *const side_band.Lines, oid: Oid) Error {
        var buf: [128]u8 = undefined;
        try s.sendError(lines, std.mem.print(&buf, "not our ref {f}", .{oid}) catch "not our ref");
        return error.NotOurRef;
    }
};

/// The objects `uploadpack.blobPackfileUri` names, each with the pack it
/// is in and the URI that pack is at.
const Exclusions = struct {
    by_oid: Oid.Map(struct { pack_hash: []const u8, uri: []const u8 }) = .empty,
    /// git's words for a value it dies on.
    refused: ?[]const u8 = null,
};

/// Whether an `uploadpack.blobPackfileUri` has a value, which has git's
/// upload-pack offer `packfile-uris`.
fn namesPackfileUris(config: *const config_mod.Config) bool {
    var it = config.iterate(&.{"uploadpack.blobpackfileuri"});
    while (it.next()) |entry| if (entry.value != null) return true;
    return false;
}

/// What goes before the pack under `packfile-uris`, as git's
/// `relay_pack_data` writes it on the side band: the `packfile-uris`
/// section when there are packs to name, then `packfile`.
fn openPack(arena: Allocator, paced: *Paced, named: []const []const u8) Error!void {
    var section: Io.Writer.Allocating = .init(arena);
    const lines: side_band.Lines = .{ .out = &section.writer, .banded = true };
    (write: {
        if (named.len != 0) {
            lines.write("packfile-uris\n") catch |e| break :write e;
            for (named) |line| lines.write(line) catch |e| break :write e;
            lines.delim() catch |e| break :write e;
        }
        lines.write("packfile\n") catch |e| break :write e;
    }) catch |err| return writeError(err);
    paced.send(section.written()) catch return error.WriteFailed;
}

/// Whether `uri` is of one of `protocols`: `<protocol>:` begins it, as
/// git's pack-objects matches `--uri-protocol`.
fn takenProtocol(uri: []const u8, protocols: []const []const u8) bool {
    for (protocols) |protocol_name| {
        if (uri.len > protocol_name.len and std.mem.startsWith(u8, uri, protocol_name) and uri[protocol_name.len] == ':') return true;
    }
    return false;
}

/// git's `INFINITE_DEPTH`: `--unshallow`.
const infinite_depth: u32 = 0x7fff_ffff;

const Band = side_band.Band;

/// One fetch's state on the server: what is wanted, what the client has,
/// and where its history is cut.
const Negotiation = struct {
    server: *Server,
    arena: Allocator,
    wants: std.ArrayList(Oid) = .empty,
    wanted: Oid.Set = .empty,
    /// The refs `want-ref` named, and their values.
    wanted_refs: std.ArrayList(struct { name: []const u8, oid: Oid }) = .empty,
    /// Commits the client has, and their parents: git's `THEY_HAVE`.
    they_have: Oid.Set = .empty,
    /// The client's objects this server has too, in the order met, each
    /// once: what v2 acknowledges.
    have_obj: std.ArrayList(Oid) = .empty,
    oldest_have: i64 = 0,
    /// The commits this request has read, each read once.
    commits: Oid.Map(Commit) = .empty,
    /// Commits, and wants, known to reach something the client has. What it
    /// has only grows, so what is here stays true.
    reaches_have: Oid.Set = .empty,
    /// What the client had when a want last reached none of it: until it has
    /// more, the answer is the same.
    not_ready: ?Had = null,
    ofs_delta: bool = false,
    include_tag: bool = false,
    /// `thin-pack` and `no-progress`: what a pack-objects hook is told. The
    /// pack made here is whole, and says nothing of its progress.
    thin: bool = false,
    no_progress: bool = false,
    filter: object_walk.Filter = .none,
    /// The filter as git hands it to pack-objects: as the client wrote
    /// it, a top-level `blob:limit` in bytes.
    filter_text: ?[]const u8 = null,
    // The boundary.
    client_shallows: std.ArrayList(Oid) = .empty,
    client_shallow_set: Oid.Set = .empty,
    depth: u32 = 0,
    deepen_relative: bool = false,
    deepen_since: ?i64 = null,
    /// Each ref named, once, in the order named.
    deepen_not: std.array_hash_map.String(void) = .empty,
    /// Commits within the depth asked for: git's `NOT_SHALLOW`.
    not_shallow: Oid.Set = .empty,
    /// The boundary the pack is walked with.
    boundary: Oid.Set = .empty,
    /// Commits the client turns out to have whole now: sent as
    /// `unshallow`, and walked as had.
    edges: std.ArrayList(Oid) = .empty,
    /// Parents of those, wanted.
    extra_wants: std.ArrayList(Oid) = .empty,
    /// `packfile-uris`: the protocols the client downloads packs over, on
    /// a side band; none, and every object goes in the pack.
    uri_protocols: []const []const u8 = &.{},

    /// What a walk asks of a commit.
    const Commit = struct { parents: []const Oid, when: i64 };

    /// How much the client is known to have: what `okToGiveUp` goes by.
    const Had = struct { count: u32, oldest: i64 };

    fn io(n: *Negotiation) Io {
        return n.server.io;
    }

    fn db(n: *Negotiation) *odb_mod.Odb {
        return n.server.db();
    }

    /// `shallow`, `deepen`, `deepen-since`, `deepen-not`, `deepen-relative`.
    fn takeShallowArg(n: *Negotiation, line: []const u8) Error!bool {
        const s = n.server;
        if (std.mem.startsWith(u8, line, "shallow ")) {
            const oid = s.parseOid(line["shallow ".len..]) orelse return error.ProtocolError;
            // One this server does not have is not a boundary it can move.
            if (try n.db().exists(n.io(), oid) and (try n.db().readHeader(n.io(), oid)).type == .commit) {
                if (!n.client_shallow_set.contains(oid)) {
                    try n.client_shallow_set.put(n.arena, oid, {});
                    try n.client_shallows.append(n.arena, oid);
                }
            }
            return true;
        }
        if (std.mem.startsWith(u8, line, "deepen-since ")) {
            // git's `parse_timestamp(arg, &end, 0)`, the whole argument.
            const since = decimal.whole(u64, line["deepen-since ".len..], 0) orelse return error.ProtocolError;
            n.deepen_since = std.math.cast(i64, since) orelse return error.ProtocolError;
            return true;
        }
        if (std.mem.startsWith(u8, line, "deepen-not ")) {
            const name = line["deepen-not ".len..];
            if (!n.deepen_not.contains(name)) try n.deepen_not.put(n.arena, try n.arena.dupe(u8, name), {});
            return true;
        }
        if (std.mem.eql(u8, line, "deepen-relative")) {
            n.deepen_relative = true;
            return true;
        }
        if (std.mem.startsWith(u8, line, "deepen ")) {
            // git's `strtol(arg, &end, 0)` kept in an `int`, the whole
            // argument, above zero.
            const depth = decimal.whole(i64, line["deepen ".len..], 0) orelse return error.ProtocolError;
            n.depth = std.math.cast(u31, depth) orelse return error.ProtocolError;
            if (n.depth == 0) return error.ProtocolError;
            return true;
        }
        return false;
    }

    /// The commit `oid`, or `null` when this server does not have it or it
    /// is another object.
    fn commit(n: *Negotiation, oid: Oid) Error!?Commit {
        if (n.commits.get(oid)) |known| return known;
        if (!try n.db().exists(n.io(), oid)) return null;
        const found = try n.db().read(n.io(), oid);
        defer n.db().allocator().free(found.bytes);
        if (found.type != .commit) return null;
        return try n.keepCommit(oid, found.bytes);
    }

    /// The commit `oid`, whose object `bytes` are, kept for the next to ask:
    /// with no parents at this server's own shallow boundary.
    fn keepCommit(n: *Negotiation, oid: Oid, bytes: []const u8) Error!Commit {
        var parsed = try object.Commit.parse(n.server.gpa, n.db().objectFormat(), bytes);
        defer parsed.deinit();
        const kept: Commit = .{ .parents = try n.arena.dupe(Oid, rev_walk.parentsOf(n.db(), oid, parsed.parents)), .when = parsed.committer.when_secs };
        try n.commits.put(n.arena, oid, kept);
        return kept;
    }

    /// git's `check_non_tip`: the first of `others`, wants that are no ref's
    /// value, that the client may not have, or `null` when it may have them
    /// all. It may have a commit `offered` reaches, or a tag of one, where
    /// `uploadpack.allowReachableSHA1InWant` says so, and where a
    /// ref may have moved since the client read it (`refs_may_move`). One walk
    /// answers for them all, and one that fails refuses them.
    fn unreached(n: *Negotiation, others: []const Oid, offered: *const Oid.Set) Error!?Oid {
        const s = n.server;
        if (!s.refs_may_move and !s.allow_reachable) return others[0];
        const commits = try n.arena.alloc(Oid, others.len);
        for (others, commits) |oid, *peeled| peeled.* = (try n.peelToCommit(oid)) orelse return oid;
        const tips = try n.arena.alloc(Oid, offered.count());
        var it = offered.keyIterator();
        for (tips) |*tip| tip.* = it.next().?.*;
        const reached = rev_walk.reachableSubset(s.gpa, s.io, s.db(), .{ .from = tips, .to = commits }, .{}) catch |err| switch (err) {
            // Neither says a want is not reached.
            error.OutOfMemory, error.Canceled => |e| return e,
            else => return others[0],
        };
        defer s.gpa.free(reached);
        for (others, reached) |oid, is_reached| if (!is_reached) return oid;
        return null;
    }

    fn peelToCommit(n: *Negotiation, start: Oid) Error!?Oid {
        var oid = start;
        var depth: u8 = 0;
        while (depth < 16) : (depth += 1) {
            if (n.commits.contains(oid)) return oid;
            if (!try n.db().exists(n.io(), oid)) return null;
            const found = try n.db().read(n.io(), oid);
            defer n.db().allocator().free(found.bytes);
            switch (found.type) {
                .commit => {
                    _ = try n.keepCommit(oid, found.bytes);
                    return oid;
                },
                .tag => {
                    var tag = try object.Tag.parse(n.arena, n.db().objectFormat(), found.bytes);
                    oid = tag.target;
                    tag.deinit();
                },
                else => return null,
            }
        }
        return null;
    }

    /// A have this server has: git's `do_got_oid`. Whether it was new. An
    /// object said twice, of any type, is kept once, so a client repeating
    /// one cannot grow the request without end.
    fn gotHave(n: *Negotiation, oid: Oid) Error!bool {
        if (try n.commit(oid)) |c| {
            if (n.oldest_have == 0 or c.when < n.oldest_have) n.oldest_have = c.when;
            for (c.parents) |p| try n.they_have.put(n.arena, p, {});
        }
        const seen = try n.they_have.getOrPut(n.arena, oid);
        if (seen.found_existing) return false;
        try n.have_obj.append(n.arena, oid);
        return true;
    }

    /// git's `ok_to_give_up`: every want reaches something the client has,
    /// looking no further back than its oldest have.
    fn okToGiveUp(n: *Negotiation) Error!bool {
        if (n.have_obj.items.len == 0) return false;
        const had: Had = .{ .count = n.they_have.count(), .oldest = n.oldest_have };
        if (n.not_ready) |then| if (then.count == had.count and then.oldest == had.oldest) return false;
        var seen: Oid.Set = .empty;
        defer seen.deinit(n.server.gpa);
        for (n.wants.items) |want| {
            if (n.reaches_have.contains(want)) continue;
            const start = (try n.peelToCommit(want)) orelse continue;
            if (!try n.reachesHave(start, &seen)) {
                n.not_ready = had;
                return false;
            }
            try n.reaches_have.put(n.arena, want, {});
        }
        return true;
    }

    /// Whether `start` reaches something the client has, looking no further
    /// back than its oldest have. Every commit on the way there goes into
    /// `reaches_have`. `seen` is what the walks for one answer have passed:
    /// a commit in it and not in `reaches_have` leads nowhere, and is not
    /// walked again.
    fn reachesHave(n: *Negotiation, start: Oid, seen: *Oid.Set) Error!bool {
        const gpa = n.server.gpa;
        // The commits from `start` down to `at`, each with the parents not
        // yet looked at.
        const Step = struct { oid: Oid, parents: []const Oid };
        var way: std.ArrayList(Step) = .empty;
        defer way.deinit(gpa);
        var at = start;
        while (true) {
            if (n.they_have.contains(at) or n.reaches_have.contains(at)) {
                for (way.items) |step| try n.reaches_have.put(n.arena, step.oid, {});
                return true;
            }
            if (!(try seen.getOrPut(gpa, at)).found_existing) {
                if (try n.commit(at)) |c| {
                    if (c.when >= n.oldest_have) try way.append(gpa, .{ .oid = at, .parents = c.parents });
                }
            }
            at = while (way.items.len != 0) {
                const last = &way.items[way.items.len - 1];
                if (last.parents.len != 0) {
                    const parent = last.parents[0];
                    last.parents = last.parents[1..];
                    break parent;
                }
                _ = way.pop();
            } else return false;
        }
    }

    /// git's `get_common_commits`, for v0. Whether a pack is to follow.
    fn commonCommits(n: *Negotiation, words: *Server.Words, lines: *const side_band.Lines, multi_ack_in: u2, no_done: bool) Error!bool {
        const s = n.server;
        var multi_ack = multi_ack_in;
        _ = &multi_ack;
        var last: ?Oid = null;
        var got_common = false;
        var got_other = false;
        var sent_ready = false;
        while (true) {
            const packet = s.hear(words, lines) catch |err| switch (err) {
                error.EndOfStream => return false,
                else => |e| return e,
            };
            const raw = switch (packet) {
                .data => |d| d.readForParse(),
                .flush => {
                    (write: {
                        if (multi_ack == 2 and got_common and !got_other and try n.okToGiveUp()) {
                            sent_ready = true;
                            lines.print("ACK {f} ready\n", .{last.?}) catch |e| break :write e;
                        }
                        if (n.have_obj.items.len == 0 or multi_ack != 0) lines.write("NAK\n") catch |e| break :write e;
                        if (no_done and sent_ready) {
                            lines.print("ACK {f}\n", .{last.?}) catch |e| break :write e;
                            lines.out.flush() catch |e| break :write e;
                            return true;
                        }
                        lines.out.flush() catch |e| break :write e;
                    }) catch |err| return writeError(err);
                    if (s.stateless) return false;
                    got_common = false;
                    got_other = false;
                    continue;
                },
                else => return error.ProtocolError,
            };
            const line = std.mem.trimEnd(u8, raw, "\n");
            if (std.mem.startsWith(u8, line, "have ")) {
                const oid = s.parseOid(line["have ".len..]) orelse return s.refuse(lines, "protocol error: expected SHA1 list");
                if (!try n.db().exists(n.io(), oid)) {
                    got_other = true;
                    if (multi_ack != 0 and try n.okToGiveUp()) {
                        if (multi_ack == 2) {
                            sent_ready = true;
                            lines.print("ACK {f} ready\n", .{oid}) catch |err| return writeError(err);
                        } else lines.print("ACK {f} continue\n", .{oid}) catch |err| return writeError(err);
                    }
                    continue;
                }
                _ = try n.gotHave(oid);
                got_common = true;
                last = oid;
                (if (multi_ack == 2)
                    lines.print("ACK {f} common\n", .{oid})
                else if (multi_ack == 1)
                    lines.print("ACK {f} continue\n", .{oid})
                else if (n.have_obj.items.len == 1)
                    lines.print("ACK {f}\n", .{oid})
                else {}) catch |err| return writeError(err);
                continue;
            }
            if (std.mem.eql(u8, line, "done")) {
                (write: {
                    if (n.have_obj.items.len > 0) {
                        if (multi_ack != 0) lines.print("ACK {f}\n", .{last.?}) catch |e| break :write e;
                    } else lines.write("NAK\n") catch |e| break :write e;
                }) catch |err| return writeError(err);
                return true;
            }
            return s.refuse(lines, "protocol error: expected SHA1 list");
        }
    }

    // --------------------------------------------------------------
    // The boundary
    // --------------------------------------------------------------

    /// git's `send_shallow_list`: the boundary moved as asked, the lines
    /// that say so written. Whether anything was asked.
    fn sendShallowList(n: *Negotiation, lines: *const side_band.Lines) Error!bool {
        if (n.depth != 0 and (n.deepen_since != null or n.deepen_not.count() != 0)) return n.server.refuse(lines, "--depth and --shallow-since (or --shallow-exclude) cannot be used together");
        if (n.depth != 0) {
            try n.deepen(lines, n.depth);
            return true;
        }
        if (n.deepen_since != null or n.deepen_not.count() != 0) {
            try n.deepenByRevList(lines);
            return true;
        }
        for (n.client_shallows.items) |oid| try n.boundary.put(n.arena, oid, {});
        return false;
    }

    fn deepen(n: *Negotiation, lines: *const side_band.Lines, depth: u32) Error!void {
        if (depth == infinite_depth and n.db().shallow.count() == 0) {
            for (n.client_shallows.items) |oid| try n.not_shallow.put(n.arena, oid, {});
        } else if (n.deepen_relative) {
            const result = try n.shallowByDepth(n.client_shallows.items, depth + 1);
            try n.sendShallow(lines, result);
        } else {
            const result = try n.shallowByDepth(n.wants.items, depth);
            try n.sendShallow(lines, result);
        }
        try n.sendUnshallow(lines);
    }

    /// git's `get_shallow_commits`: the commits `depth` from `heads`.
    fn shallowByDepth(n: *Negotiation, heads: []const Oid, depth: u32) Error![]const Oid {
        var result: std.ArrayList(Oid) = .empty;
        var depths: Oid.Map(u32) = .empty;
        const Item = struct { oid: Oid, depth: u32 };
        var stack: std.ArrayList(Item) = .empty;
        for (heads) |head| {
            const start = (try n.peelToCommit(head)) orelse continue;
            try depths.put(n.arena, start, 0);
            try stack.append(n.arena, .{ .oid = start, .depth = 0 });
            while (stack.pop()) |item| {
                const cur = item.depth + 1;
                // The server's own boundary is one for the client too.
                if ((depth != infinite_depth and cur >= depth) or n.db().shallow.contains(item.oid)) {
                    try result.append(n.arena, item.oid);
                    continue;
                }
                try n.not_shallow.put(n.arena, item.oid, {});
                const c = (try n.commit(item.oid)) orelse continue;
                // git follows the first parent at once and the others later.
                var i = c.parents.len;
                while (i > 0) {
                    i -= 1;
                    const p = c.parents[i];
                    const gop = try depths.getOrPut(n.arena, p);
                    if (gop.found_existing and cur >= gop.value_ptr.*) continue;
                    gop.value_ptr.* = cur;
                    try stack.append(n.arena, .{ .oid = p, .depth = cur });
                }
            }
        }
        return result.items;
    }

    /// git's `get_shallow_commits_by_rev_list`: the commits reachable from
    /// the wants, newer than `deepen-since` and not reachable from the
    /// `deepen-not` refs; those with a parent outside them are the boundary.
    /// When there are none the request is refused.
    fn deepenByRevList(n: *Negotiation, lines: *const side_band.Lines) Error!void {
        var excluded: Oid.Set = .empty;
        for (n.deepen_not.keys()) |name| {
            const tip = (try n.resolveRef(name)) orelse return n.server.refuse(lines, "git upload-pack: ambiguous deepen-not");
            const start = (try n.peelToCommit(tip)) orelse continue;
            var stack: std.ArrayList(Oid) = .empty;
            try stack.append(n.arena, start);
            while (stack.pop()) |oid| {
                if ((try excluded.getOrPut(n.arena, oid)).found_existing) continue;
                const c = (try n.commit(oid)) orelse continue;
                for (c.parents) |p| try stack.append(n.arena, p);
            }
        }
        var in_range: Oid.Set = .empty;
        var order: std.ArrayList(Oid) = .empty;
        var stack: std.ArrayList(Oid) = .empty;
        for (n.wants.items) |want| if (try n.peelToCommit(want)) |c| try stack.append(n.arena, c);
        while (stack.pop()) |oid| {
            if (in_range.contains(oid) or excluded.contains(oid)) continue;
            const c = (try n.commit(oid)) orelse continue;
            if (n.deepen_since) |since| if (c.when < since) continue;
            try in_range.put(n.arena, oid, {});
            try order.append(n.arena, oid);
            for (c.parents) |p| try stack.append(n.arena, p);
        }
        // No commit is no boundary, and the whole history would be sent.
        if (order.items.len == 0) return n.server.refuse(lines, "no commits selected for shallow requests");
        var result: std.ArrayList(Oid) = .empty;
        for (order.items) |oid| {
            try n.not_shallow.put(n.arena, oid, {});
            const c = (try n.commit(oid)).?;
            for (c.parents) |p| {
                if (!in_range.contains(p)) {
                    try result.append(n.arena, oid);
                    break;
                }
            }
        }
        // A commit on the boundary is not one within it.
        for (result.items) |oid| _ = n.not_shallow.remove(oid);
        try n.sendShallow(lines, result.items);
        try n.sendUnshallow(lines);
    }

    fn resolveRef(n: *Negotiation, name: []const u8) Error!?Oid {
        const store = n.server.remote.repo.refStore();
        for ([_][]const u8{ "", "refs/", "refs/tags/", "refs/heads/", "refs/remotes/" }) |prefix| {
            const full = try n.arena.print("{s}{s}", .{ prefix, name });
            if (try store.resolve(n.arena, n.io(), full)) |r| return r.oid;
        }
        return null;
    }

    /// git's `send_shallow`: each new boundary commit, once.
    fn sendShallow(n: *Negotiation, lines: *const side_band.Lines, result: []const Oid) Error!void {
        var i = result.len;
        while (i > 0) {
            i -= 1;
            const oid = result[i];
            if (n.client_shallow_set.contains(oid) or n.not_shallow.contains(oid)) continue;
            if (n.boundary.contains(oid)) continue;
            lines.print("shallow {f}\n", .{oid}) catch |err| return writeError(err);
            try n.boundary.put(n.arena, oid, {});
        }
    }

    /// git's `send_unshallow`: a client boundary commit now within the
    /// history sent is no longer one; its parents are wanted.
    fn sendUnshallow(n: *Negotiation, lines: *const side_band.Lines) Error!void {
        for (n.client_shallows.items) |oid| {
            if (n.not_shallow.contains(oid)) {
                lines.print("unshallow {f}\n", .{oid}) catch |err| return writeError(err);
                const c = (try n.commit(oid)) orelse continue;
                for (c.parents) |p| try n.extra_wants.append(n.arena, p);
                try n.edges.append(n.arena, oid);
            }
            try n.boundary.put(n.arena, oid, {});
        }
    }

    // --------------------------------------------------------------
    // The pack
    // --------------------------------------------------------------

    /// git's `parse_want_ref`: a ref the client may see, named once, and
    /// wanted at its value.
    fn wantRef(n: *Negotiation, lines: *const side_band.Lines, name: []const u8) Error!void {
        const s = n.server;
        const oid = (if (s.remote.isHidden(name)) null else try s.remote.repo.refStore().readOid(n.arena, s.io, name)) orelse
            return s.refusePlain(lines, "unknown ref {s}", .{name}, error.ProtocolError);
        for (n.wanted_refs.items) |ref| {
            if (std.mem.eql(u8, ref.name, name)) return s.refusePlain(lines, "duplicate want-ref {s}", .{name}, error.ProtocolError);
        }
        try n.wanted_refs.append(n.arena, .{ .name = try n.arena.dupe(u8, name), .oid = oid });
        if (!n.wanted.contains(oid)) {
            try n.wanted.put(n.arena, oid, {});
            try n.wants.append(n.arena, oid);
        }
    }

    /// git's `check_one_filter`, for the filter and each one it combines:
    /// `uploadpackfilter.*` allows it.
    fn checkFilter(n: *Negotiation, lines: *const side_band.Lines, spec: filter_spec.Spec) Error!void {
        const rules = n.server.filters;
        const at = FilterRules.index(spec);
        if (!(rules.named[at] orelse rules.fallback)) return n.server.refusePlain(lines, "filter '{s}' not supported", .{FilterRules.names[at]}, error.FilterRefused);
        switch (spec) {
            .tree_depth => |depth| if (rules.tree_max_depth) |max| if (depth > max) {
                return n.server.refusePlain(lines, "tree filter allows max depth {d}, but got {d}", .{ max, depth }, error.FilterRefused);
            },
            .combine => |parts| for (parts) |part| try n.checkFilter(lines, part),
            else => {},
        }
    }

    /// The filter a client asked for, read as git reads it
    /// (`filter_spec.zig`), or the request refused as git's upload-pack
    /// refuses it. A request names one.
    fn readFilter(n: *Negotiation, lines: *const side_band.Lines, text: []const u8) Error!object_walk.Filter {
        // git's `list_objects_filter_die_if_populated`.
        if (n.filter_text != null) return n.server.refuse(lines, "multiple filter-specs cannot be combined");
        const spec = filter_spec.parse(n.arena, text) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidFilter => return n.server.refuse(lines, "invalid filter-spec"),
        };
        try n.checkFilter(lines, spec);
        // As git hands it to pack-objects.
        n.filter_text = try filter_spec.written(n.arena, spec, text);
        var lookup: SparseLookup = .{ .n = n };
        return filter_spec.toWalk(n.arena, spec, &lookup) catch |err| switch (err) {
            // One set of patterns to a walk.
            error.TwoSparseFilters => n.server.refuse(lines, "invalid filter-spec"),
            error.SparseBlobMissing => {
                var buf: [512]u8 = undefined;
                const name = lookup.last orelse "";
                return n.server.refuse(lines, std.mem.print(&buf, "unable to access sparse blob in '{s}'", .{name}) catch "unable to access sparse blob");
            },
            else => |e| e,
        };
    }

    /// `filter_spec.toWalk`'s `sparse:oid=` lookup: the blob the server
    /// resolves the name to.
    const SparseLookup = struct {
        pub const Error = Self.Error;

        n: *Negotiation,
        last: ?[]const u8 = null,

        pub fn rules(l: *SparseLookup, name: []const u8) Self.Error!?*ignore.Stack {
            l.last = name;
            return l.n.sparseRules(name);
        }
    };

    /// The patterns in the blob `name` names, or `null` when there is no
    /// such blob.
    fn sparseRules(n: *Negotiation, name: []const u8) Error!?*ignore.Stack {
        const s = n.server;
        const repo = &s.remote.repo;
        const oid = (try n.resolveBlob(name)) orelse return null;
        const found = repo.objectDatabase().read(s.io, oid) catch |err| switch (err) {
            error.ObjectNotFound => return null,
            else => |e| return e,
        };
        defer repo.objectDatabase().allocator().free(found.bytes);
        if (found.type != .blob) return null;
        // On the arena: the patterns go when it does.
        const rules = try n.arena.create(ignore.Stack);
        rules.* = ignore.init(n.arena, .{});
        try rules.addText(found.bytes, .{ .group = .directory, .source = "sparse:oid" });
        return rules;
    }

    /// What a `sparse:oid=` names: any revision expression git's server
    /// resolves there (`rev_parse.zig`). A date in it names nothing: the
    /// clock is not read for a client's text.
    fn resolveBlob(n: *Negotiation, name: []const u8) Error!?Oid {
        const s = n.server;
        return rev_parse.resolve(s.gpa, s.io, s.remote.repo.revisionSource(), name, .{}) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.Canceled => error.Canceled,
            else => null,
        };
    }

    /// The pack, on the side band when there is one, made here or by
    /// `uploadpack.packObjectsHook`, with keepalives while it is made.
    fn sendPack(n: *Negotiation, lines: *const side_band.Lines, band: Band) Error!void {
        const s = n.server;
        // Whatever went before is out before the pack's packets.
        lines.out.flush() catch return error.WriteFailed;
        const buffer = try n.arena.alloc(u8, 2 * pkt_line.max_line);
        var paced: Paced = .init(s.io, lines.out, band, buffer);
        var keeper: ?Io.Future(void) = null;
        defer if (keeper) |*task| task.cancel(s.io);
        if (band != .none and s.keepalive.compare(.fromRaw(0)) == .gt) {
            keeper = s.io.concurrent(Paced.keepAlive, .{ &paced, s.keepalive.toIoDuration() }) catch null;
        }
        var framed: side_band.Mux = .init(&paced.interface, band);
        if (s.pack_objects_hook) |hook| {
            try n.packByHook(hook orelse return error.InvalidPackObjectsHook, &paced, framed.writer());
        } else try n.packHere(&paced, framed.writer());
        framed.end() catch return error.WriteFailed;
        paced.interface.flush() catch return error.WriteFailed;
    }

    /// The pack made in this process.
    fn packHere(n: *Negotiation, paced: *Paced, packed_writer: *Io.Writer) Error!void {
        const s = n.server;
        var include: std.ArrayList(Oid) = .empty;
        try include.appendSlice(n.arena, n.wants.items);
        try include.appendSlice(n.arena, n.extra_wants.items);
        var exclude: std.ArrayList(Oid) = .empty;
        try exclude.appendSlice(n.arena, n.have_obj.items);
        try exclude.appendSlice(n.arena, n.edges.items);
        var collected = try object_walk.missing(s.gpa, s.io, n.db(), include.items, .{ .exclude = exclude.items, .boundary = &n.boundary, .filter = n.filter });
        defer collected.deinit();
        var entries: std.ArrayList(odb_mod.PackEntry) = .empty;
        try entries.appendSlice(n.arena, collected.entries);
        if (s.promisor_taken) {
            // What a promisor remote the client took holds and this
            // repository does not is left to that remote.
            var kept: usize = 0;
            for (entries.items) |entry| {
                if (!try n.db().exists(s.io, entry.oid)) continue;
                entries.items[kept] = entry;
                kept += 1;
            }
            entries.shrinkRetainingCapacity(kept);
        }
        if (n.include_tag) try n.addTags(&entries);
        // git's pack-objects reads every `uploadpack.blobPackfileUri`, and
        // dies on one it cannot.
        const exclusions = try n.server.packfileUris(n.arena);
        if (exclusions.refused) |words| {
            if (paced.band != .none) paced.sendBand(2, words) catch return error.WriteFailed;
            return paced.died();
        }
        if (n.uri_protocols.len != 0) {
            const named = try n.excludeByUri(&entries, &exclusions);
            try openPack(n.arena, paced, named);
        }

        // The settings git's pack-objects reads, its delta form the client's.
        var pack_options = n.db().packOptions();
        pack_options.delta = if (n.ofs_delta) .offset else .reference;
        _ = n.db().writePackTo(s.io, packed_writer, entries.items, pack_options) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Canceled => return error.Canceled,
            else => return error.WriteFailed,
        };
    }

    /// git's pack-objects under `--uri-protocol`: an object that
    /// `uploadpack.blobPackfileUri` names at a URI of one of the client's
    /// protocols, and that no pack here holds, is left out of the pack and
    /// named by the pack it is in and where that is. A packed object is
    /// sent, as git's `want_object_in_pack_mtime` keeps it before it looks
    /// at the setting.
    fn excludeByUri(n: *Negotiation, entries: *std.ArrayList(odb_mod.PackEntry), exclusions: *const Exclusions) Error![]const []const u8 {
        var named: std.ArrayList([]const u8) = .empty;
        var kept: usize = 0;
        for (entries.items) |entry| {
            if (exclusions.by_oid.get(entry.oid)) |ex| {
                if (takenProtocol(ex.uri, n.uri_protocols) and !try n.db().isPacked(entry.oid)) {
                    try named.append(n.arena, try n.arena.print("{s} {s}\n", .{ ex.pack_hash, ex.uri }));
                    continue;
                }
            }
            entries.items[kept] = entry;
            kept += 1;
        }
        entries.shrinkRetainingCapacity(kept);
        return named.items;
    }

    /// git's `create_pack_file` with `uploadpack.packObjectsHook`: the
    /// hook run through the shell with git's `git pack-objects` command
    /// line after it, in the git directory, told what to pack on its
    /// input; what it prints is the pack, and what it says the progress on
    /// channel two. A hook that fails ends the pack with git's words on
    /// channel three.
    fn packByHook(n: *Negotiation, hook: []const u8, paced: *Paced, packed_writer: *Io.Writer) Error!void {
        const s = n.server;
        const programs = s.programs orelse return error.PackObjectsHookNotRun;
        var shallow: std.ArrayList(Oid) = .empty;
        if (n.boundary.count() != 0) {
            // Every boundary the walk knows, sorted as git's grafts are.
            var it = n.boundary.keyIterator();
            while (it.next()) |oid| try shallow.append(n.arena, oid.*);
            var own = n.db().shallow.keyIterator();
            while (own.next()) |oid| if (!n.boundary.contains(oid.*)) try shallow.append(n.arena, oid.*);
            Oid.sort(shallow.items);
        }
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.appendSlice(n.arena, &.{ hook, "git" });
        if (shallow.items.len != 0) try argv.appendSlice(n.arena, &.{ "--shallow-file", "" });
        // In git 2.56's order, `odb_source_files_generate_pack`'s.
        try argv.appendSlice(n.arena, &.{ "pack-objects", "--revs", "--stdout" });
        if (n.thin) try argv.append(n.arena, "--thin");
        if (shallow.items.len != 0) try argv.append(n.arena, "--shallow");
        if (n.ofs_delta) try argv.append(n.arena, "--delta-base-offset");
        if (n.include_tag) try argv.append(n.arena, "--include-tag");
        if (s.promisor_taken) try argv.append(n.arena, "--missing=allow-promisor");
        try argv.append(n.arena, if (n.no_progress) "--quiet" else "--progress");
        if (n.filter_text) |text| try argv.append(n.arena, try n.arena.print("--filter={s}", .{text}));
        for (n.uri_protocols) |protocol_name| try argv.append(n.arena, try n.arena.print("--uri-protocol={s}", .{protocol_name}));

        var running = try program.start(s.gpa, s.io, programs, .{
            .argv = argv.items,
            .shell = true,
            .cwd = .{ .dir = .of(s.remote.repo.gitDirectory()) },
            .set = &.{.{ .name = "GIT_DIR", .value = "." }},
            // Without a side band, its words are this process's, as git's
            // are its own standard error.
            .stderr = if (paced.band != .none) .capture else .inherit,
        });
        defer running.deinit(s.io);
        {
            var buf: [4096]u8 = undefined;
            var w = running.child.stdinFile().?.writerStreaming(s.io, &buf);
            const asked: aegis.io.WriteEnd = .fromFile(&w);
            (write: {
                for (shallow.items) |oid| w.interface.print("--shallow {f}\n", .{oid}) catch |e| break :write e;
                for (n.wants.items) |oid| w.interface.print("{f}\n", .{oid}) catch |e| break :write e;
                for (n.extra_wants.items) |oid| w.interface.print("{f}\n", .{oid}) catch |e| break :write e;
                w.interface.writeAll("--not\n") catch |e| break :write e;
                for (n.have_obj.items) |oid| w.interface.print("{f}\n", .{oid}) catch |e| break :write e;
                for (n.edges.items) |oid| w.interface.print("{f}\n", .{oid}) catch |e| break :write e;
                w.interface.writeAll("\n") catch |e| break :write e;
                w.interface.flush() catch |e| break :write e;
            }) catch return paced.failed(asked.failure());
            running.child.closeStdin(s.io);
        }
        // Its progress beside the pack, where a second task runs; else the
        // pipe is closed rather than left to fill.
        var relay: ?Io.Future(void) = null;
        defer if (relay) |*task| task.cancel(s.io);
        if (running.child.takeStderr()) |taken| {
            // The relay owns the read end from here, and closes it.
            var owned = taken;
            var file: Io.File = undefined;
            owned.take(&file);
            relay = s.io.concurrent(Paced.relayProgress, .{ paced, file }) catch blk: {
                file.close(s.io);
                break :blk null;
            };
        }
        var read_buffer: [pkt_line.max_data]u8 = undefined;
        var pack = input.pipe(running.child.stdoutFile().?, s.io, &read_buffer);
        const packed_end: aegis.io.ReadEnd = .fromFile(&pack);
        if (n.uri_protocols.len != 0) {
            // What it prints before the pack names the packs it left out,
            // a line each, as git's `relay_pack_data` takes them.
            var named: std.ArrayList([]const u8) = .empty;
            while (true) {
                const head = pack.interface.peek(4) catch return paced.failed(packed_end.failure());
                if (std.mem.eql(u8, head, "PACK")) break;
                const line = pack.interface.takeDelimiterInclusive('\n') catch return paced.failed(packed_end.failure());
                try named.append(n.arena, try n.arena.dupe(u8, line));
            }
            try openPack(n.arena, paced, named.items);
        }
        _ = pack.interface.streamRemaining(packed_writer) catch |err| switch (err) {
            error.WriteFailed => return error.WriteFailed,
            error.ReadFailed => return paced.failed(packed_end.failure()),
        };
        if (relay) |*task| {
            task.await(s.io);
            relay = null;
        }
        const term = running.wait(s.io) catch |err| return paced.failed(err);
        switch (term) {
            .exited => |code| if (code != 0) return paced.died(),
            else => return paced.died(),
        }
    }

    /// `include-tag`: an annotated tag whose object the pack carries comes
    /// with it.
    fn addTags(n: *Negotiation, entries: *std.ArrayList(odb_mod.PackEntry)) Error!void {
        var in_pack: Oid.Set = .empty;
        for (entries.items) |e| try in_pack.put(n.arena, e.oid, {});
        var listing = try n.server.remote.repo.refStore().list(n.server.gpa, n.io(), "refs/tags/");
        defer listing.deinit();
        for (listing.entries) |entry| {
            const tip = switch (entry.target) {
                .direct => |oid| oid,
                .symbolic => continue,
            };
            if (in_pack.contains(tip)) continue;
            // The chain of tags down to what is not a tag.
            var chain: std.ArrayList(Oid) = .empty;
            var current = tip;
            var depth: u8 = 0;
            while (depth < 16) : (depth += 1) {
                const header = n.db().readHeader(n.io(), current) catch |err| switch (err) {
                    error.Canceled, error.OutOfMemory => |e| return e,
                    else => break,
                };
                if (header.type != .tag) break;
                try chain.append(n.arena, current);
                const found = try n.db().read(n.io(), current);
                defer n.db().allocator().free(found.bytes);
                var tag = try object.Tag.parse(n.arena, n.db().objectFormat(), found.bytes);
                current = tag.target;
                tag.deinit();
            }
            if (chain.items.len == 0 or !in_pack.contains(current)) continue;
            for (chain.items) |t| {
                if ((try in_pack.getOrPut(n.arena, t)).found_existing) continue;
                try entries.append(n.arena, .{ .oid = t });
            }
        }
    }
};

/// A packet that could not be written, to the client: `WriteFailed`.
/// git's `bundle_uri_advertise`: `uploadpack.advertiseBundleURIs`. A value
/// that is no boolean advertises the command too, as git's maybe-bool getter
/// leaves -1 there and its caller takes that for true.
pub fn advertisesBundleUris(config: *const config_mod.Config) bool {
    return config.getBool("uploadpack.advertisebundleuris", false) catch true;
}

/// What `bundle-uri` answers, as git's `config_to_packet_line` writes it:
/// every `bundle.*` setting of `config` in its order, `<key>=<value>`, the
/// section and the variable in lower case and the subsection as written.
/// A setting with no value or an empty one is left out, with git's
/// "config '<key>' has no value" to `warnings`. The lines are `arena`'s.
pub fn bundleSettings(arena: Allocator, config: *const config_mod.Config, warnings: ?*warning.Warnings) Allocator.Error![]const []const u8 {
    var lines: std.ArrayList([]const u8) = .empty;
    for (config.entries.items) |e| {
        if (!std.mem.eql(u8, e.section, "bundle")) continue;
        const key = if (e.has_subsection)
            try arena.print("bundle.{s}.{s}", .{ e.subsection, e.name })
        else
            try arena.print("bundle.{s}", .{e.name});
        const value = e.value orelse "";
        if (value.len == 0) {
            try warning.note(warnings, .{ .bundle_uri = try arena.print("config '{s}' has no value", .{key}) });
            continue;
        }
        try lines.append(arena, try arena.print("{s}={s}", .{ key, value }));
    }
    return lines.items;
}

/// The client's end while a pack is made: on a side band only whole packets
/// reach it, written under a lock that a keepalive task and the hook's
/// progress share, so that what they send falls between two packets; and
/// the time the last one went.
const Paced = struct {
    io: Io,
    band: Band,
    line: aegis.BlockingGuarded(Line),
    interface: Io.Writer,

    const Line = struct {
        out: *Io.Writer,
        last: Io.Timestamp,
        /// A write to the client failed (the pack's own, a keepalive's or
        /// the hook's progress beside it): the client stopped taking what
        /// is written, and every write after fails as that one did.
        failed: bool = false,

        /// `bytes` to the client, now, or the write that failed kept for
        /// the writes after it.
        fn write(line: *Line, io: Io, bytes: []const u8) Io.Writer.Error!void {
            if (line.failed) return error.WriteFailed;
            errdefer line.failed = true;
            try line.out.writeAll(bytes);
            try line.out.flush();
            line.last = Io.Clock.awake.now(io);
        }

        /// `write`, for a task beside the pack: false once the client
        /// stopped taking what is written.
        fn wrote(line: *Line, io: Io, bytes: []const u8) bool {
            line.write(io, bytes) catch return false;
            return true;
        }
    };

    /// A span of the awake clock, to the nanosecond, as `Io.Duration` holds it.
    const Nanoseconds = aegis.units.Duration(.nanosecond, i96);

    /// `buffer` holds two of the longest packets.
    fn init(io: Io, out: *Io.Writer, band: Band, buffer: []u8) Paced {
        assert.invariant(buffer.len >= 2 * pkt_line.max_line, "the caller's buffer holds two of the longest packets");
        return .{
            .io = io,
            .band = band,
            .line = .init(.{ .out = out, .last = Io.Clock.awake.now(io) }),
            .interface = .{ .buffer = buffer, .vtable = &.{ .drain = drain, .flush = flush } },
        };
    }

    fn drain(w: *Io.Writer, data: []const []const u8, splat: usize) Io.Writer.Error!usize {
        const p: *Paced = @alignCast(@fieldParentPtr("interface", w)); // this function is installed only on a Paced's interface
        try p.forwardWhole();
        // Then what fits: what is not taken is offered again.
        var taken: usize = 0;
        for (data[0 .. data.len - 1]) |bytes| {
            const n = p.take(bytes);
            taken += n;
            if (n < bytes.len) return taken;
        }
        for (0..splat) |_| {
            const pattern = data[data.len - 1];
            const n = p.take(pattern);
            taken += n;
            if (n < pattern.len) return taken;
        }
        return taken;
    }

    fn take(p: *Paced, bytes: []const u8) usize {
        const n = @min(bytes.len, p.interface.buffer.len - p.interface.end);
        @memcpy(p.interface.buffer[p.interface.end..][0..n], bytes[0..n]);
        p.interface.end += n;
        return n;
    }

    /// Every whole packet buffered; a packet begun waits for its end. With
    /// no side band the pack is no packets, and all that is buffered goes.
    fn flush(w: *Io.Writer) Io.Writer.Error!void {
        const p: *Paced = @alignCast(@fieldParentPtr("interface", w)); // this function is installed only on a Paced's interface
        try p.forwardWhole();
    }

    fn forwardWhole(p: *Paced) Io.Writer.Error!void {
        const buffered = p.interface.buffered();
        var whole: usize = if (p.band == .none) buffered.len else 0;
        while (buffered.len - whole >= 4) {
            const len = pkt_line.parseLength(buffered[whole..][0..4]) orelse return error.WriteFailed;
            // A flush, a delimiter or an end is four bytes.
            const packet = @max(len, 4);
            if (buffered.len - whole < packet) break;
            whole += packet;
        }
        if (whole == 0) return;
        try p.send(buffered[0..whole]);
        const rest = buffered.len - whole;
        @memmove(p.interface.buffer[0..rest], buffered[whole..]);
        p.interface.end = rest;
    }

    /// Whole packets to the client, now.
    fn send(p: *Paced, packets: []const u8) Io.Writer.Error!void {
        var guard = p.line.acquireUncancelable(p.io);
        defer guard.deinit(p.io);
        try guard.value().write(p.io, packets);
    }

    /// `bytes` on `channel` of the side band, now.
    fn sendBand(p: *Paced, channel: u8, bytes: []const u8) Io.Writer.Error!void {
        var guard = p.line.acquireUncancelable(p.io);
        defer guard.deinit(p.io);
        const line = guard.value();
        if (line.failed) return error.WriteFailed;
        errdefer line.failed = true;
        try side_band.send(line.out, p.band, channel, bytes);
        try line.out.flush();
        line.last = Io.Clock.awake.now(p.io);
    }

    /// What a task beside the pack does: a keepalive -- an empty packet on
    /// channel one, `0005\x01` -- whenever the client has heard nothing
    /// for `secs` seconds, as git's `create_pack_file` sends it.
    fn keepAlive(p: *Paced, period: Io.Duration) void {
        const due = Nanoseconds.fromIoDuration(period, .exact);
        var wait = period;
        while (p.pause(wait)) {
            var guard = p.line.acquireUncancelable(p.io);
            defer guard.deinit(p.io);
            const line = guard.value();
            const now = Io.Clock.awake.now(p.io);
            const quiet = Nanoseconds.fromIoDuration(line.last.durationTo(now), .exact);
            if (quiet.compare(due) == .lt) {
                wait = now.durationTo(line.last.addDuration(period));
                continue;
            }
            wait = period;
            // A packet is written whole, whatever asks this task to stop.
            const protection = p.io.swapCancelProtection(.blocked);
            defer _ = p.io.swapCancelProtection(protection);
            if (!line.wrote(p.io, "0005\x01")) return;
        }
    }

    /// Waits `wait`: false once the end of the pack cancels the
    /// keepalive's task, which is how that task is stopped.
    fn pause(p: *Paced, wait: Io.Duration) bool {
        p.io.sleep(wait, .awake) catch return false;
        return true;
    }

    /// What a task beside a hook's pack does: what the hook says, on
    /// channel two as it comes, in git's 128-byte reads.
    fn relayProgress(p: *Paced, file: Io.File) void {
        defer file.close(p.io);
        var said: [128]u8 = undefined;
        // A read may give no bytes short of the end (std allows "including
        // 0"): only the end, a failure or a cancel ends the relay.
        while (input.said(file, p.io, &said)) |n| {
            if (n == 0) continue;
            if (!p.relayed(said[0..n])) return;
        }
    }

    /// `bytes`, the hook's progress, on channel two for a task beside the
    /// pack: false once they cannot reach the client. A client that stopped
    /// taking what is written is kept in the line, where the pack's next
    /// write finds it.
    fn relayed(p: *Paced, bytes: []const u8) bool {
        p.sendBand(2, bytes) catch return false;
        return true;
    }

    /// git's `fail` in `create_pack_file`: the client told on channel
    /// three, or on nothing without a side band.
    /// `died`, unless what failed was canceled: a cancel is the caller's,
    /// not the program's death, and is returned as it is.
    fn failed(p: *Paced, cause: ?anyerror) Error {
        if (cause) |err| if (err == error.Canceled) return error.Canceled;
        return p.died();
    }

    fn died(p: *Paced) Error {
        if (p.band != .none) p.sendBand(3, "aborting due to possible repository corruption on the remote side.") catch return error.WriteFailed;
        return error.PackObjectsFailed;
    }
};

fn writeError(err: pkt_line.WriteError) Error {
    return switch (err) {
        error.PacketTooLong, error.WriteFailed => error.WriteFailed,
    };
}

/// A conversation with `remote`'s own upload-pack, in this process: each
/// request answered whole as it is sent, as over HTTP. The result is the
/// caller's; closing it closes `remote` too.
pub fn connect(gpa: Allocator, io: Io, remote: *local.Remote, version: protocol.Version, options: Options) config_mod.ValueError!*Connection {
    var serving = options;
    serving.stateless = true;
    var server: Server = try .init(gpa, io, remote, version, serving);
    // git's upload-pack for a repository on this machine is one program from
    // the refs to the pack, and takes only what it sent.
    server.refs_may_move = false;
    return in_process.InProcess(Server, told).create(gpa, io, remote, server);
}

/// The refusals upload-pack answers the client with, which it reads.
fn told(err: Error) bool {
    return switch (err) {
        error.NotOurRef, error.FilterRefused, error.ProtocolError, error.MessageTooLarge => true,
        else => false,
    };
}

const testgit = @import("../testing/git.zig");

test "a malformed uploadpack.* or transfer.* setting is refused, as git's upload-pack dies on it, where the default was taken" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var git = try testgit.Repo.init(gpa, io, &.{"--bare"});
    defer git.deinit();
    const path = try git.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(path);
    const keys = [_][]const u8{
        "uploadpack.allowanysha1inwant",       "uploadpack.allowfilter",      "uploadpack.allowtipsha1inwant",
        "uploadpack.allowreachablesha1inwant", "uploadpack.allowrefinwant",   "uploadpack.allowsidebandall",
        "transfer.advertiseobjectinfo",        "transfer.advertisesid",       "uploadpack.keepalive",
        "uploadpackfilter.allow",              "uploadpackfilter.tree.allow", "uploadpackfilter.tree.maxdepth",
        "uploadpackfilter.unknown.allow",
    };
    for (keys) |key| {
        try git.setConfig(io, key, "maybe");
        var remote = try local.Remote.open(gpa, io, path, .{});
        defer remote.deinit(io);
        const refused = Server.init(gpa, io, &remote, .v2, .{ .programs = null });
        if (refused) |_| {
            std.debug.print("{s} = maybe was taken\n", .{key});
            return error.TestUnexpectedResult;
        } else |err| try std.testing.expect(err == error.NotABoolean or err == error.NotAnInteger);
        try git.exec(io, &.{ "config", "--unset", key });
    }
    // `promisor.advertise`, read as the capabilities are written.
    try git.setConfig(io, "promisor.advertise", "maybe");
    var remote = try local.Remote.open(gpa, io, path, .{});
    defer remote.deinit(io);
    var server: Server = try .init(gpa, io, &remote, .v2, .{ .programs = null });
    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try expect.failure(error.NotABoolean, server.advertise(&out.writer));
}

test "fuzz: whatever a client sends is answered or refused, in v2 and v0" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var repo = try repo_mod.Repository.create(gpa, io, tmp.dir, .{ .default_branch = "main", .bare = true });
    repo.deinit(io);
    const path = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(path);
    var remote = try local.Remote.open(gpa, io, path, .{});
    defer remote.deinit(io);
    try shakedown.check(std.testing.allocator, &remote, fuzzServe, .{});
}

fn fuzzServe(remote: *local.Remote, case: *shakedown.Case) anyerror!void {
    var scratch: [1024]u8 = undefined;
    const request = scratch[0..shakedown.gen.intRange(case.source, usize, 0, scratch.len)];
    case.source.bytes(request);
    for ([_]protocol.Version{ .v2, .v0 }) |version| {
        var server: Server = try .init(std.testing.allocator, std.testing.io, remote, version, .{ .stateless = true, .allow_filter = true, .programs = null });
        var fixed: Io.Reader = .fixed(request);
        var buffer: [pkt_line.max_line]u8 = undefined;
        var limited = fixed.limited(.unlimited, &buffer);
        var out: Io.Writer.Allocating = .init(std.testing.allocator);
        defer out.deinit();
        server.serveRequest(&out.writer, &limited.interface) catch |err| switch (err) {
            // No refusal: memory and a cancel are the run's, not the request's.
            error.OutOfMemory, error.Canceled => return err,
            // Any other error refuses the malformed request, the expected
            // outcome: only a crash, a leak or the two above fail the fuzzer.
            else => {},
        };
    }
}

test "upload-pack reads preserve transport resource failures" {
    const Broken = struct {
        fn stream(_: *Io.Reader, _: *Io.Writer, _: Io.Limit) Io.Reader.StreamError!usize {
            return error.ReadFailed;
        }
    };
    var server: Server = undefined;
    server.gpa = std.testing.allocator;
    server.max_message_bytes = .literal("64KiB");
    var writer: Io.Writer.Allocating = .init(std.testing.allocator);
    defer writer.deinit();
    // Fail in the command, and then in the arguments after its delimiter.
    for ([_][]const u8{ "", "0014command=ls-refs\n0001" }) |buffered| {
        var buf: [pkt_line.max_line]u8 = undefined;
        @memcpy(buf[0..buffered.len], buffered);
        var reader: Io.Reader = .{ .vtable = &.{ .stream = Broken.stream }, .buffer = &buf, .seek = 0, .end = buffered.len };
        try expect.failure(error.ReadFailed, server.commandV2(&reader, &writer.writer));
    }
}
