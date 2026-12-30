//! The serving side of a push: git's `receive-pack`.
//!
//! A repository advertises its refs and what it can do, reads the client's
//! commands — `<old> <new> <ref>`, the capabilities after the first one's
//! NUL — its push options when both sides take them and its shallow
//! boundary, and then the pack, which is received into a quarantine
//! (`odb/quarantine.zig`) and checked there: indexed, every object by
//! `receive.fsckObjects`'s rules, every new tip connected. The hooks then
//! decide, as git's do: `pre-receive` sees every command with the
//! quarantine as its object directory and may refuse them all; the
//! objects are moved into the repository; each command is held to
//! `receive.denyCurrentBranch`, `denyDeletes`, `denyDeleteCurrent`,
//! `denyNonFastForwards` and its `update` hook, and the refs are written,
//! each alone or, for an atomic push, all together. A ref under
//! `receive.procReceiveRefs` is the `proc-receive` hook's instead: it is
//! handed the commands in a pkt-line conversation and answers for each,
//! with what it made of them in report-status-v2's options, which the
//! report and `post-receive` carry. Under `receive.certNonceSeed` a push
//! may come signed: a certificate holding the commands, checked and handed
//! to `pre-receive` and `post-receive` as git's `GIT_PUSH_CERT*`. The
//! report follows —
//! `report-status` or `report-status-v2`, on the side-band when the client
//! asked for one, the hooks' output beside it on channel two — and then
//! `post-receive` and `post-update`.
//!
//! receive-pack speaks v0, and v1 with its version line; a client asking
//! for v2 is answered in v0, as git's receive-pack answers it. Over a pipe
//! the conversation is the advertisement and one push (`serve`); over HTTP
//! each request stands alone (`serveRequest`, git's `--stateless-rpc`).
//! relic pushes to a repository on this machine through it in process
//! (`connect`), as git runs its own receive-pack for one.

const Self = @This();

const std = @import("std");
const expect = @import("shakedown").expect;
const aegis = @import("aegis");
const builtin = @import("builtin");
const shakedown = @import("shakedown");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const hash = @import("../hash/hash.zig");
const object = @import("../object/object.zig");
const odb_mod = @import("../odb/odb.zig");
const pack = @import("../odb/pack.zig");
const keep = @import("../odb/keep.zig");
const warning = @import("../report.zig").warning;
const index_pack = @import("../odb/index_pack.zig");
const quarantine_mod = @import("../odb/quarantine.zig");
const rev_index = @import("../odb/rev_index.zig");
const fsck = @import("../object/fsck.zig");
const claimed = @import("../codec.zig").claimed;
const pkt_line = @import("../codec.zig").pkt_line;
const protocol = @import("../wire.zig").protocol;
const side_band = @import("../wire.zig").side_band;
const connection = @import("../wire.zig").connection;
const object_walk = @import("../walk/object/walk.zig");
const rev_walk = @import("../walk/walk.zig");
const ref_names = @import("../names.zig").ref;
const config_mod = @import("../config/config.zig");
const hooks = @import("../hooks.zig");
const program = @import("../process.zig").program;
const refs_mod = @import("../refs/refs.zig");
const repo_mod = @import("../repo/repo.zig");
const decimal = @import("../text.zig").decimal;
const abbrev = @import("../odb/abbrev.zig");
const progress_mod = @import("../report.zig").progress;
const server_info = @import("../maintenance/server_info.zig");
const maintenance = @import("../maintenance/run.zig");
const checkout = @import("../checkout/checkout.zig");
const three_way = @import("../merge/three_way.zig");
const submodule = @import("../submodule/submodule.zig");
const Filters = @import("../repo/grants.zig").Filters;
const signing = @import("../object/signing.zig");
const local = @import("local.zig");
const input = @import("input.zig");
const in_process = @import("in_process.zig");
const alternate_refs = @import("alternate_refs.zig");
const connected = @import("connected.zig");
const promisors = @import("../wire.zig").promisors;
const fs = @import("../fs/fs.zig");
const disk_names = @import("../fs.zig").disk_names;
const head_mod = @import("../repo/head.zig");

const Oid = hash.Oid;
const Connection = connection.Connection;
const Quarantine = quarantine_mod.Quarantine;

/// Errors from serving.
pub const Error = error{
    /// The client sent something that is not the protocol. The
    /// conversation ends there, as git's receive-pack dies.
    ProtocolError,
    /// The client named an object format this repository is not in.
    ObjectFormatMismatch,
    /// The client said more before its pack than `Options.max_message_bytes`.
    /// It was told.
    MessageTooLarge,
    /// Writing to the client failed.
    WriteFailed,
} || Io.Reader.Error || local.Error || rev_walk.Error || quarantine_mod.Error || hooks.Error || hooks.InitError || config_mod.ValueError || Allocator.Error || Io.Cancelable;

/// How the server runs.
pub const Options = struct {
    /// Every request stands alone, as over HTTP.
    stateless: bool = false,
    /// Who the ref updates are logged as, and when.
    who: object.Signature,
    /// Permission to run the repository's hooks, and the filters of a
    /// checked-out branch a push moves. Without it a repository that has a
    /// hook a push runs refuses the push (`checkHooks`), as applying it
    /// without them would skip whatever they check, a file with a required
    /// filter refuses the update, and any other filter is passed over.
    programs: ?program.Programs,
    /// The filters the files of a checked-out branch are compared and
    /// written through when a push moves it
    /// (`receive.denyCurrentBranch=updateInstead`): by default the drivers
    /// the repository's configuration names, as git does.
    filters: submodule.FilterSource = .configured,
    /// The largest object, or delta, of a push held in memory: a push with
    /// one longer that must be held is refused.
    max_object_bytes: aegis.units.Bytes(u64) = .literal("2GiB"),
    /// The most taken of a push before its pack, its framing counted: its
    /// shallow lines, its commands, its certificate and its push options.
    /// One that says more is refused with `error.MessageTooLarge`. A push of
    /// a million refs says about 130 MB. The pack is held to
    /// `receive.maxInputSize` alone.
    max_message_bytes: aegis.units.Bytes(u64) = .literal("256MiB"),
    /// `GIT_ALTERNATE_OBJECT_DIRECTORIES` as the server was started with
    /// it, which a hook reading the quarantine is handed after the
    /// repository's own.
    inherited_alternates: ?[]const u8 = null,
    /// The repository's path as the server was asked to serve it, git's
    /// `service_dir`, which a push certificate's nonce is made from: two
    /// servers of one repository over HTTP take each other's nonces only
    /// when they name it alike, and git's http-backend names it `.`.
    service_dir: []const u8 = ".",
};

/// How a `receive.deny*` setting answers, in `Settings`.
pub const Deny = enum { unconfigured, ignore, warn, refuse, update_instead };

/// git's `parse_deny_action`: one of its four words, else a boolean, which
/// git dies on when it is neither.
fn denyAction(config: *const config_mod.Config, key: []const u8) config_mod.ValueError!Deny {
    const entry = config.find(key) orelse return .unconfigured;
    // A name with no `=` is true.
    const raw = entry.value orelse return .refuse;
    if (std.ascii.eqlIgnoreCase(raw, "ignore")) return .ignore;
    if (std.ascii.eqlIgnoreCase(raw, "warn")) return .warn;
    if (std.ascii.eqlIgnoreCase(raw, "refuse")) return .refuse;
    if (std.ascii.eqlIgnoreCase(raw, "updateinstead")) return .update_instead;
    return if (try config_mod.parseBool(raw)) .refuse else .ignore;
}

/// The `receive.*` settings, read once from the repository's configuration by
/// `Server.init`: a caller only reads them.
pub const Settings = struct {
    deny_deletes: bool,
    deny_non_fast_forwards: bool,
    deny_current_branch: Deny,
    deny_delete_current: Deny,
    advertise_atomic: bool,
    advertise_push_options: bool,
    ofs_delta: bool,
    shallow_update: bool,
    max_input_size: ?aegis.units.Bytes(u64),
    /// `receive.certNonceSeed`: the secret a push certificate's nonce is
    /// made with; with none, no certificate is asked for.
    cert_nonce_seed: ?[]const u8,
    /// `receive.certNonceSlop`: how far apart another server's nonce may
    /// be and still count as this one's.
    cert_nonce_slop: aegis.units.Duration(.second, u64),
    /// `receive.keepAlive`: the quiet after which a keepalive is sent on
    /// the side band; zero or less sends none.
    keepalive: aegis.units.Duration(.second, i64),
    /// `receive.updateServerInfo`: the dumb HTTP files written again after
    /// every push.
    update_server_info: bool,
    /// `receive.autogc`: git's `maintenance run --auto --quiet` after
    /// every push.
    auto_gc: bool,
    /// `transfer.advertiseSID`: a `session-id` among the capabilities.
    advertise_sid: bool,
    /// `receive.unpackLimit`, else `transfer.unpackLimit`, else git's 100:
    /// a pack of fewer objects is stored loose.
    unpack_limit: u64,

    /// Each setting read as git's receive-pack reads it: a malformed one
    /// refuses the push, as git dies on it ("bad boolean config value",
    /// "bad numeric config value"), where taking the default would let
    /// through what `receive.denyDeletes` or `denyNonFastForwards` refuse.
    fn read(config: *const config_mod.Config) config_mod.ValueError!Settings {
        const max = try config.getInt(i64, "receive.maxinputsize", 0);
        return .{
            .deny_deletes = try config.getBool("receive.denydeletes", false),
            .deny_non_fast_forwards = try config.getBool("receive.denynonfastforwards", false),
            .deny_current_branch = try denyAction(config, "receive.denycurrentbranch"),
            .deny_delete_current = try denyAction(config, "receive.denydeletecurrent"),
            .advertise_atomic = try config.getBool("receive.advertiseatomic", true),
            .advertise_push_options = try config.getBool("receive.advertisepushoptions", false),
            .ofs_delta = try config.getBool("repack.usedeltabaseoffset", true),
            .shallow_update = try config.getBool("receive.shallowupdate", false),
            .max_input_size = if (max > 0) .fromRaw(@intCast(max)) else null,
            .cert_nonce_seed = config.get("receive.certnonceseed"),
            .cert_nonce_slop = .fromRaw(try config.getInt(c_ulong, "receive.certnonceslop", 0)),
            .keepalive = .fromRaw(try config.getInt(c_int, "receive.keepalive", 5)),
            .update_server_info = try config.getBool("receive.updateserverinfo", false),
            .auto_gc = try config.getBool("receive.autogc", true),
            .advertise_sid = try config.getBool("transfer.advertisesid", false),
            // git's `odb_transaction_files_unpack_limit`: `transfer.unpackLimit`,
            // then `receive.unpackLimit` over it, both unsigned.
            .unpack_limit = try config.getInt(c_uint, "receive.unpacklimit", try config.getInt(c_uint, "transfer.unpacklimit", 100)),
        };
    }
};

/// One command, and what became of it.
const Command = struct {
    old: Oid,
    new: Oid,
    name: []const u8,
    /// Why it was refused: the `ng` reason. `null` while it stands.
    error_string: ?[]const u8 = null,
    /// A deletion of a ref that was not there.
    did_not_exist: bool = false,
    /// The boundary commits its history ends at, taken into this
    /// repository's boundary before its ref is.
    roots: []const Oid = &.{},
    /// Under a `receive.procReceiveRefs` prefix: the `proc-receive` hook's
    /// to update, not the ref transaction's. A hook's `fall-through` hands
    /// it back.
    proc_receive: bool = false,
    /// The `proc-receive` hook reported on it: git's
    /// `RUN_PROC_RECEIVE_RETURNED`.
    returned: bool = false,
    /// What the `proc-receive` hook said its `ok` became, one for each
    /// `ok` it followed with options.
    reports: std.ArrayList(Report) = .empty,

    /// Left out of the ref updates and the `proc-receive` hook while it
    /// stands: a symbolic ref whose target another command updates,
    /// git's `skip_update`.
    skip_update: bool = false,

    fn standing(c: *const Command) bool {
        return c.error_string == null;
    }

    /// git's `should_process_cmd`.
    fn processed(c: *const Command) bool {
        return c.standing() and !c.skip_update;
    }
};

/// One update a `proc-receive` hook made for a command: report-status-v2's
/// `option refname`, `old-oid`, `new-oid` and `forced-update`, each `null`
/// where the command's own stands.
const Report = struct {
    name: ?[]const u8 = null,
    old: ?Oid = null,
    new: ?Oid = null,
    forced: bool = false,
};

/// The client's end of a push under way: what the push writes to, and
/// when the client last heard anything, which the keepalive measures.
const Channel = struct {
    out: ?*Io.Writer = null,
    band: side_band.Band = .none,
    /// When anything was last sent, on the awake clock.
    last: Io.Timestamp = .zero,
    /// Keepalives are due when nothing is sent for `receive.keepAlive`:
    /// from the pack's end on, as git's muxers send them once index-pack
    /// has read it.
    keepalive: bool = false,
    /// A write to the client failed (the push's own, a keepalive's or a
    /// hook's words relayed beside it): the client stopped taking what is
    /// written, and every write after fails as that one did.
    failed: bool = false,

    /// The write that failed, kept for the writes after it.
    fn fail(channel: *Channel) error{WriteFailed} {
        channel.failed = true;
        return error.WriteFailed;
    }
};

/// The capabilities the client asked for, which the server records as it
/// reads them: a caller only reads them.
pub const Asked = struct {
    report_status: bool = false,
    report_status_v2: bool = false,
    band: side_band.Band = .none,
    quiet: bool = false,
    atomic: bool = false,
    push_options: bool = false,
};

/// A repository, receiving.
pub const Server = struct {
    pub const Error = Self.Error;

    gpa: Allocator,
    io: Io,
    remote: *local.Remote,
    version: protocol.Version,
    options: Options,
    settings: Settings,
    /// The hooks, when the caller allows them to run.
    runner: ?hooks.Runner = null,
    /// What the client asked for, once it has.
    asked: Asked = .{},
    /// Hears the indexer's progress for `endOfInput`.
    end_of_input: progress_mod.Reporter = .{ .vtable = &.{ .report = endOfInput } },
    /// Where the report and the messages go, written by the push and by
    /// the tasks beside it one at a time.
    channel: aegis.BlockingGuarded(Channel) = .init(.{}),
    /// The boundary commits a shallow push's commands end at, each written
    /// before the ref that needs it.
    new_shallow: Oid.Set = .empty,
    /// The nonce this server asks a push certificate to carry, made when it
    /// starts, as git's is.
    nonce: ?[]u8 = null,
    /// This push's certificate, in the request's arena.
    certificate: ?[]const u8 = null,
    /// What the receive hooks are told of it, made at the first hook that
    /// runs, as git makes it.
    certificate_vars: ?[]const program.Var = null,

    /// Serve `remote` in `version` — v2 is answered in v0, as git's is.
    /// The repository's refs are shown as `receive.hideRefs` leaves them.
    pub fn init(gpa: Allocator, io: Io, remote: *local.Remote, version: protocol.Version, options: Options) Self.Error!Server {
        try remote.serve(.receive_pack);
        var s: Server = .{
            .gpa = gpa,
            .io = io,
            .remote = remote,
            .version = if (version == .v2) .v0 else version,
            .options = options,
            .settings = try .read(remote.repo.configuration()),
        };
        if (s.settings.cert_nonce_seed) |seed| s.nonce = try certNonce(gpa, s.kind(), options.service_dir, seed, options.who.when_secs);
        errdefer if (s.nonce) |n| gpa.free(n);
        if (options.programs) |programs| {
            s.runner = try hooks.Runner.init(gpa, io, hooksPlace(&remote.repo), programs, .{ .output = .capture });
        } else try checkHooks(gpa, io, &remote.repo);
        return s;
    }

    /// Release the hooks' runner.
    pub fn deinit(s: *Server) void {
        if (s.runner) |*r| r.deinit();
        s.new_shallow.deinit(s.gpa);
        if (s.nonce) |n| s.gpa.free(n);
        s.* = undefined;
    }

    fn db(s: *Server) *odb_mod.Odb {
        return s.remote.repo.objectDatabase();
    }

    fn kind(s: *Server) hash.Kind {
        return s.remote.repo.objectFormat();
    }

    /// The server's first message: `version 1` when the client asked for
    /// it, then every ref the client may see with the capabilities after
    /// the first, and the repository's shallow boundary.
    pub fn advertise(s: *Server, w: *Io.Writer) Self.Error!void {
        s.writeAdvertisement(w) catch |err| return writeError(err);
    }

    fn writeAdvertisement(s: *Server, w: *Io.Writer) (pkt_line.WriteError || Self.Error)!void {
        if (s.version == .v1) try pkt_line.write(w, "version 1\n");
        var caps: std.ArrayList(u8) = .empty;
        defer caps.deinit(s.gpa);
        try caps.appendSlice(s.gpa, "report-status report-status-v2 delete-refs side-band-64k quiet");
        if (s.settings.advertise_atomic) try caps.appendSlice(s.gpa, " atomic");
        if (s.settings.ofs_delta) try caps.appendSlice(s.gpa, " ofs-delta");
        if (s.nonce) |nonce| try caps.print(s.gpa, " push-cert={s}", .{nonce});
        if (s.settings.advertise_push_options) try caps.appendSlice(s.gpa, " push-options");
        if (s.settings.advertise_sid) {
            var sid: [protocol.session_id_len]u8 = undefined;
            try caps.print(s.gpa, " session-id={s}", .{protocol.sessionId(s.io, &sid)});
        }
        try caps.print(s.gpa, " object-format={s} agent={s}", .{ s.kind().name(), protocol.agent });

        var listing = try s.remote.repo.refStore().list(s.gpa, s.io, "refs/");
        defer listing.deinit();
        var first = true;
        var seen: Oid.Set = .empty;
        defer seen.deinit(s.gpa);
        for (listing.entries) |entry| {
            if (s.remote.isHidden(entry.name)) continue;
            const oid = switch (entry.target) {
                .direct => |oid| oid,
                .symbolic => blk: {
                    // A dangling or circular one is left out, as git
                    // leaves a broken ref out.
                    const resolved = (s.remote.repo.refStore().resolve(s.gpa, s.io, entry.name) catch |err| switch (err) {
                        error.SymbolicRefLoop => continue,
                        else => |e| return e,
                    }) orelse continue;
                    defer s.gpa.free(resolved.name);
                    break :blk resolved.oid;
                },
            };
            try seen.put(s.gpa, oid, {});
            try s.showRef(w, &first, entry.name, oid, caps.items);
        }
        // What the alternates' refs name, for the client to leave out.
        var alternates = try s.alternateTips();
        defer alternates.deinit(s.gpa);
        for (alternates.items) |oid| {
            if ((try seen.getOrPut(s.gpa, oid)).found_existing) continue;
            try s.showRef(w, &first, ".have", oid, caps.items);
        }
        if (first) try s.showRef(w, &first, "capabilities^{}", .zero(s.kind()), caps.items);
        const boundary = try sortedShallow(s.gpa, s.db());
        defer s.gpa.free(boundary);
        for (boundary) |oid| try pkt_line.print(w, "shallow {f}\n", .{oid});
        try pkt_line.flush(w);
    }

    fn showRef(_: *Server, w: *Io.Writer, first: *bool, name: []const u8, oid: Oid, caps: []const u8) pkt_line.WriteError!void {
        if (first.*) {
            first.* = false;
            try pkt_line.print(w, "{f} {s}\x00{s}\n", .{ oid, name, caps });
        } else try pkt_line.print(w, "{f} {s}\n", .{ oid, name });
    }

    /// The tips of the repositories this one borrows objects from, as
    /// `alternate_refs` reads them.
    fn alternateTips(s: *Server) Self.Error!std.ArrayList(Oid) {
        const tips = alternate_refs.read(s.gpa, s.io, &s.remote.repo, s.options.programs, null) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Canceled => return error.Canceled,
            // What cannot be read is not shown, as git shows nothing of an
            // alternate it cannot read.
            else => return .empty,
        };
        return .fromOwnedSlice(tips);
    }

    /// A whole conversation over a pipe: the advertisement, then one push.
    pub fn serve(s: *Server, out: *Io.Writer, in: *Io.Reader) Self.Error!void {
        try s.advertise(out);
        out.flush() catch return error.WriteFailed;
        try s.serveRequest(out, in);
    }

    /// One push, its commands to its report and its last hooks.
    pub fn serveRequest(s: *Server, out: *Io.Writer, in: *Io.Reader) Self.Error!void {
        var arena_state: std.heap.ArenaAllocator = .init(s.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        s.asked = .{};
        s.setChannel(.{ .out = out, .last = Io.Clock.awake.now(s.io) });
        defer s.setChannel(.{});
        s.new_shallow.clearRetainingCapacity();
        s.certificate = null;
        s.certificate_vars = null;
        defer {
            s.certificate = null;
            s.certificate_vars = null;
        }

        var shallow: std.ArrayList(Oid) = .empty;
        var words: Words = .{ .in = in, .budget = .{ .most = s.options.max_message_bytes } };
        const commands = try s.readCommands(arena, &words, &shallow);
        if (commands.len == 0) {
            out.flush() catch return error.WriteFailed;
            return;
        }
        {
            var guard = s.channel.acquireUncancelable(s.io);
            defer guard.deinit(s.io);
            guard.value().band = s.asked.band;
        }
        // Keepalives beside the push, on the side band, where a second
        // task can run.
        var keeper: ?Io.Future(void) = null;
        defer if (keeper) |*task| task.cancel(s.io);
        if (s.asked.band != .none and s.settings.keepalive.compare(.fromRaw(0)) == .gt and canRunBeside(s.io)) {
            keeper = s.io.concurrent(keepAlive, .{s}) catch null;
        }
        var push_options: std.ArrayList([]const u8) = .empty;
        if (s.asked.push_options) try s.readPushOptions(arena, &words, &push_options);
        if (s.certificate) |cert| if (!certificateOptionsMatch(cert, push_options.items)) {
            for (commands) |*cmd| cmd.error_string = "inconsistent push options";
        };

        var unpack_status: ?[]const u8 = null;
        var q: ?Quarantine = null;
        defer if (q) |*held| held.deinit(s.io);
        var keeps: std.ArrayList(keep.Token) = .empty;
        defer {
            for (keeps.items) |*token| token.deinit(s.io);
            keeps.deinit(s.gpa);
        }
        var received: ?Received = null;
        defer if (received) |*r| r.deinit(s.io);
        if (!deleteOnly(commands)) unpacking: {
            const count = switch (try packHeader(in)) {
                .count => |n| n,
                .refused => |why| {
                    unpack_status = why;
                    break :unpacking;
                },
            };
            // git's `unpack-objects` below the limit, its `index-pack`
            // at it and above.
            const loose = count < s.settings.unpack_limit;
            q = try Quarantine.begin(s.gpa, s.io, s.db(), .incoming);
            var diagnostic: index_pack.Diagnostic = .{};
            received = s.unpack(in, &q.?, &diagnostic, .{ .reporter = &s.end_of_input }) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Canceled => return error.Canceled,
                // As for the pack's header: why is the reader's to say, a
                // cancel or a lost connection, and nobody hears a report.
                error.ReadFailed => return error.ReadFailed,
                else => blk: {
                    // What git's fsck found, as its unpacker says it.
                    if (diagnostic.problem) |problem| if (diagnostic.oid) |oid| {
                        const finding: fsck.Finding = .{ .oid = oid, .problem = problem, .level = .@"error" };
                        const text = try finding.message(arena);
                        try s.rpErrorPlain("object {f}: {s}", .{ oid, text });
                        try s.rpLine("fatal: fsck error in packed object", .{});
                    };
                    unpack_status = if (loose) "unpack-objects abnormal exit" else "index-pack abnormal exit";
                    break :blk null;
                },
            };
            if (received) |*r| r.loose = loose;
            if (received != null) try s.checkShallow(arena, commands, shallow.items, &q.?, &received.?);
        }
        // Whatever came of the pack, the rest of the push is kept alive.
        s.startKeepalive();

        try s.execute(arena, commands, unpack_status, &q, &received, &keeps, push_options.items);
        // The pack's `.keep` goes once the refs hold its objects, as git's
        // `delete_tempfile(&pack_lockfile)` removes it: before the hooks
        // and the maintenance after them, which would leave it alone. One
        // that cannot be released is git's `unlink_or_warn`: a warning to
        // the pusher, the push done.
        var left: warning.Warnings = .init(s.gpa);
        defer left.deinit();
        if (received) |*r| try s.settleLoose(r, keeps.items, &left);
        for (keeps.items) |*token| try token.finish(s.io, &left);
        for (keeps.items) |*token| token.deinit(s.io);
        keeps.clearRetainingCapacity();
        for (left.items.items) |w| try s.rpWarning("unable to unlink '{s}': {s}", .{ w.keep_left.path, w.keep_left.reason });
        try s.report(commands, unpack_status);
        _ = try s.runReceiveHook(arena, "post-receive", commands, true, push_options.items, null);
        try s.runPostUpdate(arena, commands);
        // `receive.autogc`, as git's `prepare_auto_maintenance` decides it.
        // A setting that is no boolean leaves it unrun, where git dies.
        const auto = if (s.settings.auto_gc) maintenance.autoMaintenance(&s.remote.repo) catch null else null;
        if (auto) |a| if (!a.detach) try s.autoMaintain();
        if (s.settings.update_server_info) try s.updateServerInfo();
        if (keeper) |*task| {
            task.cancel(s.io);
            keeper = null;
        }
        if (s.asked.band != .none) try s.send(.raw, "0000");
        out.flush() catch return error.WriteFailed;
        // git detaches it and the client hears the end of the push at
        // once; here it runs once the client has heard all of it.
        if (auto) |a| if (a.detach) try s.autoMaintain();
    }

    /// `receive.updateServerInfo`: the dumb transports' files rewritten,
    /// as git's: what it comes to is not the push's to answer for, short
    /// of memory or a cancel.
    fn updateServerInfo(s: *Server) Self.Error!void {
        server_info.updateServerInfo(s.gpa, s.io, &s.remote.repo) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Canceled => return error.Canceled,
            // git ignores what update_server_info returns after a push
            else => {},
        };
    }

    /// `maintenance run --auto --quiet`, whose failures are not the
    /// push's: git does not look at how it ends.
    fn autoMaintain(s: *Server) Self.Error!void {
        _ = maintenance.run(s.gpa, s.io, &s.remote.repo, .{
            .clock = .{ .now = Io.Clock.real.now(s.io), .local_offset_minutes = s.options.who.offset_minutes },
            .auto = true,
            .hooks = if (s.runner) |*r| r else null,
            .programs = s.options.programs,
        }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Canceled => return error.Canceled,
            else => {},
        };
    }

    fn setChannel(s: *Server, channel: Channel) void {
        var guard = s.channel.acquireUncancelable(s.io);
        defer guard.deinit(s.io);
        guard.value().* = channel;
    }

    /// The indexer's last object read is the pack's end: keepalives are
    /// due from there, as git's index-pack tells its muxer with a NUL.
    fn endOfInput(reporter: *progress_mod.Reporter, event: progress_mod.Event) void {
        const s: *Server = @alignCast(@fieldParentPtr("end_of_input", reporter)); // this function is installed only on a Server's end_of_input
        switch (event) {
            .indexed => |count| if (count.done == count.total) s.startKeepalive(),
            else => {},
        }
    }

    fn startKeepalive(s: *Server) void {
        var guard = s.channel.acquireUncancelable(s.io);
        defer guard.deinit(s.io);
        guard.value().keepalive = true;
    }

    /// What a task beside the push does: a keepalive -- an empty packet on
    /// channel one, `0005\x01` -- whenever the client has heard nothing for
    /// `receive.keepAlive` seconds, as git's `copy_to_sideband` sends it.
    fn keepAlive(s: *Server) void {
        const period: Io.Duration = s.settings.keepalive.toIoDuration();
        const due = s.settings.keepalive.convert(.nanosecond, i96, .exact);
        var wait = period;
        while (s.pause(wait)) {
            var guard = s.channel.acquireUncancelable(s.io);
            defer guard.deinit(s.io);
            const channel = guard.value();
            const now = Io.Clock.awake.now(s.io);
            const quiet = Nanoseconds.fromIoDuration(channel.last.durationTo(now), .exact);
            if (!channel.keepalive or quiet.compare(due) == .lt) {
                wait = if (channel.keepalive) now.durationTo(channel.last.addDuration(period)) else period;
                continue;
            }
            wait = period;
            // A packet is written whole, whatever asks this task to stop.
            const protection = s.io.swapCancelProtection(.blocked);
            defer _ = s.io.swapCancelProtection(protection);
            const out = channel.out orelse return;
            if (channel.failed) return;
            out.writeAll("0005\x01") catch {
                channel.failed = true;
                return;
            };
            out.flush() catch {
                channel.failed = true;
                return;
            };
            channel.last = now;
        }
    }

    /// A span of the awake clock, to the nanosecond, as `Io.Duration` holds it.
    const Nanoseconds = aegis.units.Duration(.nanosecond, i96);

    /// Waits `wait`: false once the end of the push cancels the keepalive's
    /// task, which is how that task is stopped.
    fn pause(s: *Server, wait: Io.Duration) bool {
        s.io.sleep(wait, .awake) catch return false;
        return true;
    }

    /// What goes to the client: the report on channel one, a message on
    /// channel two, or packets as they are. Sent at once, and noted for
    /// the keepalive.
    const Sent = enum { report, message, raw };

    fn send(s: *Server, what: Sent, bytes: []const u8) Self.Error!void {
        var guard = s.channel.acquireUncancelable(s.io);
        defer guard.deinit(s.io);
        const channel = guard.value();
        const out = channel.out orelse return;
        if (channel.failed) return error.WriteFailed;
        switch (what) {
            .raw => out.writeAll(bytes) catch return channel.fail(),
            .report, .message => if (channel.band != .none) {
                side_band.send(out, channel.band, if (what == .report) 1 else 2, bytes) catch return channel.fail();
            } else out.writeAll(bytes) catch return channel.fail(),
        }
        out.flush() catch return channel.fail();
        channel.last = Io.Clock.awake.now(s.io);
    }

    /// What the client says before its pack, read up to
    /// `Options.max_message_bytes`.
    const Words = struct { in: *Io.Reader, budget: pkt_line.Budget };

    /// The client's next line. One past the limit ends the push, the client
    /// told of it.
    fn hear(s: *Server, words: *Words) Self.Error!pkt_line.Packet {
        return words.budget.read(words.in) catch |err| switch (err) {
            error.ReadFailed => error.ReadFailed,
            error.BadPacket, error.EndOfStream => error.ProtocolError,
            error.MessageTooLarge => s.tooLarge(words.budget.most),
        };
    }

    /// Say that the push went past `most`: on the side band where the client
    /// asked for one, as git's servers say an error elsewhere.
    fn tooLarge(s: *Server, most: aegis.units.Bytes(u64)) Self.Error {
        const words = "the push says more than {d} bytes before its pack";
        if (s.asked.band != .none) {
            {
                var guard = s.channel.acquireUncancelable(s.io);
                defer guard.deinit(s.io);
                guard.value().band = s.asked.band;
            }
            try s.rpErrorPlain(words, .{most.raw()});
            try s.send(.raw, "0000");
        } else {
            var buf: [128]u8 = undefined;
            var line: Io.Writer = .fixed(&buf);
            pkt_line.print(&line, "ERR " ++ words ++ "\n", .{most.raw()}) catch aegis.assert.never("a sentence and twenty digits fit");
            try s.send(.raw, line.buffered());
        }
        return error.MessageTooLarge;
    }

    /// git's `read_head_info`: shallow lines and commands to a flush, the
    /// capabilities after a NUL. A client that pushes nothing hangs up
    /// after the advertisement, or sends a flush; an end anywhere before
    /// the flush is a request cut short, and none of it is carried out.
    fn readCommands(s: *Server, arena: Allocator, words: *Words, shallow: *std.ArrayList(Oid)) Self.Error![]Command {
        var commands: std.ArrayList(Command) = .empty;
        // Every `push-cert` adds to one certificate.
        var cert: std.ArrayList(u8) = .empty;
        _ = words.in.peekByte() catch |err| switch (err) {
            error.EndOfStream => return commands.items,
            error.ReadFailed => return error.ReadFailed,
        };
        while (true) {
            const packet = try s.hear(words);
            const raw = switch (packet) {
                .data => |d| d.readForParse(),
                else => break,
            };
            const chomped = if (raw.len != 0 and raw[raw.len - 1] == '\n') raw[0 .. raw.len - 1] else raw;
            if (chomped.len > 8 and std.mem.startsWith(u8, chomped, "shallow ")) {
                const oid = Oid.parse(s.kind(), chomped["shallow ".len..]) catch return error.ProtocolError;
                try shallow.append(arena, oid);
                continue;
            }
            const nul = std.mem.findScalar(u8, chomped, 0);
            const line = chomped[0 .. nul orelse chomped.len];
            if (nul) |at| try s.takeCapabilities(chomped[at + 1 ..]);
            if (std.mem.eql(u8, line, "push-cert")) {
                // A signed push: the certificate's lines, newlines kept, to
                // `push-cert-end`, or to a flush that ends the commands too.
                const ended = while (true) {
                    const part = try s.hear(words);
                    const text = switch (part) {
                        .data => |d| d.readForParse(),
                        .flush => break true,
                        else => return error.ProtocolError,
                    };
                    if (std.mem.eql(u8, text, "push-cert-end\n")) break false;
                    // As git's `strbuf_addstr`, to a NUL.
                    try cert.appendSlice(arena, text[0 .. std.mem.findScalar(u8, text, 0) orelse text.len]);
                };
                s.certificate = cert.items;
                if (ended) break;
                continue;
            }
            try commands.append(arena, try s.parseCommand(arena, line));
        }
        // git's `queue_commands_from_cert`: the lines after the header's
        // blank line, up to the signature.
        if (cert.items.len != 0) {
            if (commands.items.len != 0) return error.ProtocolError;
            const body = (std.mem.find(u8, cert.items, "\n\n") orelse return error.ProtocolError) + 2;
            const end = signing.signedOffset(cert.items);
            var at = body;
            while (at < end) {
                const eol = std.mem.findScalarPos(u8, cert.items[0..end], at, '\n');
                try commands.append(arena, try s.parseCommand(arena, cert.items[at .. eol orelse end]));
                at = if (eol) |e| e + 1 else end;
            }
        }
        return commands.items;
    }

    /// git's `read_push_options`: lines to a flush.
    fn readPushOptions(s: *Server, arena: Allocator, words: *Words, out: *std.ArrayList([]const u8)) Self.Error!void {
        while (true) {
            const raw = switch (try s.hear(words)) {
                .data => |d| d.readForParse(),
                else => return,
            };
            const line = if (raw.len != 0 and raw[raw.len - 1] == '\n') raw[0 .. raw.len - 1] else raw;
            try out.append(arena, try arena.dupe(u8, line));
        }
    }

    fn takeCapabilities(s: *Server, list: []const u8) Self.Error!void {
        var format: []const u8 = "sha1";
        var it = std.mem.tokenizeScalar(u8, list, ' ');
        while (it.next()) |cap| {
            if (std.mem.eql(u8, cap, "report-status")) s.asked.report_status = true;
            if (std.mem.eql(u8, cap, "report-status-v2")) s.asked.report_status_v2 = true;
            if (std.mem.eql(u8, cap, "side-band-64k")) s.asked.band = .large;
            if (std.mem.eql(u8, cap, "quiet")) s.asked.quiet = true;
            if (std.mem.eql(u8, cap, "atomic") and s.settings.advertise_atomic) s.asked.atomic = true;
            if (std.mem.eql(u8, cap, "push-options") and s.settings.advertise_push_options) s.asked.push_options = true;
            if (std.mem.startsWith(u8, cap, "object-format=")) format = cap["object-format=".len..];
        }
        if (!std.mem.eql(u8, format, s.kind().name())) return error.ObjectFormatMismatch;
    }

    /// git's `queue_command`: `<old> SP <new> SP <ref>`.
    fn parseCommand(s: *Server, arena: Allocator, line: []const u8) Self.Error!Command {
        const hex = s.kind().hexLen();
        if (line.len < 2 * hex + 2 or line[hex] != ' ' or line[2 * hex + 1] != ' ') return error.ProtocolError;
        return .{
            .old = Oid.parse(s.kind(), line[0..hex]) catch return error.ProtocolError,
            .new = Oid.parse(s.kind(), line[hex + 1 .. 2 * hex + 1]) catch return error.ProtocolError,
            .name = try arena.dupe(u8, line[2 * hex + 2 ..]),
        };
    }

    // ------------------------------------------------------------------
    // The pack
    // ------------------------------------------------------------------

    const Received = struct {
        result: index_pack.Result,
        links: index_pack.Links,
        /// The pack's index, in the quarantine, while it is there.
        index: ?pack.Index = null,
        /// Fewer objects than `receive.unpackLimit`: they go in loose.
        loose: bool = false,
        /// It was moved out of the quarantine into the repository.
        migrated: bool = false,
        gpa: Allocator,

        fn deinit(r: *Received, io: Io) void {
            if (r.index) |*i| i.deinit();
            r.links.deinit();
            r.result.deinit(io);
        }
    };

    /// git's `unpack`: the pack indexed into the quarantine and checked by
    /// `receive.fsckObjects`'s rules.
    fn unpack(s: *Server, in: *Io.Reader, q: *Quarantine, diagnostic: *index_pack.Diagnostic, progress: progress_mod.Progress) !Received {
        const config = s.remote.repo.configuration();
        var rules = try fsck.forTransfer(s.gpa, s.io, config, .{ .kind = s.kind(), .scope = .receive, .base = .of(s.remote.repo.gitDirectory()) }, .{});
        defer if (rules) |*r| r.deinit(s.gpa);
        var received: Received = .{ .result = undefined, .links = .init(s.gpa), .gpa = s.gpa };
        errdefer received.links.deinit();
        try q.db.objectsDirectory().createDirPath(s.io, "pack");
        var pack_dir = try q.db.objectsDirectory().openDir(s.io, "pack", .{ .iterate = true });
        defer pack_dir.close(s.io);
        received.result = try index_pack.receive(s.gpa, s.io, &q.db, .{ .pack_dir = .of(pack_dir), .in = in }, .{
            // Over a pipe the client may hold its end open for the report.
            .stream = if (s.options.stateless) .whole else .leading,
            .fsck = if (rules) |*r| r else null,
            .max_pack_bytes = s.settings.max_input_size,
            .max_object_bytes = s.options.max_object_bytes,
            .reverse_index = try rev_index.wanted(config),
            .links = &received.links,
            .threads = index_pack.configuredThreads(config),
            .diagnostics = diagnostic,
            .progress = progress,
        });
        errdefer received.result.deinit(s.io);
        if (received.result.name) |name| {
            var hex: [hash.max_hex_len]u8 = undefined;
            var idx_buf: [96]u8 = undefined;
            const idx_name = std.mem.print(&idx_buf, "pack-{s}.idx", .{name.hex(&hex)}) catch aegis.assert.never("the longest hex name is 64 digits, 73 bytes with the words around it");
            received.index = try pack.Index.open(s.gpa, s.io, pack_dir, idx_name, .{ .kind = s.kind() });
        }
        return received;
    }

    /// The received pack made ready to move out of the quarantine: its
    /// index let go.
    fn placeReceived(_: *Server, r: *Received) !void {
        var index = r.index orelse return;
        r.index = null;
        index.deinit();
    }

    /// Below `receive.unpackLimit`, the pack stored as git's
    /// `unpack-objects` stores it (`Odb.unpackPack`): its new objects
    /// loose, the pack gone. Done once the refs are written, so that until
    /// then the pack and its `.keep` hold the objects against a collection
    /// running beside the push, as for any pack received. `keeps` stand
    /// until its objects are stored, so nobody counts on a pack about to go.
    /// A failure here leaves the pack as it is, every object still in it.
    fn settleLoose(s: *Server, r: *Received, keeps: []keep.Token, warnings: *warning.Warnings) Self.Error!void {
        if (!r.loose or !r.migrated) return;
        const name = r.result.name orelse return;
        s.db().unpackPack(s.io, name, .{ .held = keeps, .warnings = warnings }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Canceled => return error.Canceled,
            // the pack still holds every object
            else => {},
        };
    }

    /// A shallow client's boundary, as git's `update_shallow_info` takes it:
    /// where a command's new history ends at one of its commits here too,
    /// taking the command moves this repository's boundary, which only
    /// `receive.shallowUpdate` allows. A commit this repository's refs reach
    /// already ends nothing: the history below it is here.
    fn checkShallow(s: *Server, arena: Allocator, commands: []Command, theirs: []const Oid, q: *Quarantine, received: *const Received) Self.Error!void {
        if (theirs.len == 0) return;
        // A commit packed since the repository was opened is here all the
        // same: `exists` does not look again by itself.
        try s.db().refresh(s.io);
        var ends: Oid.Set = .empty;
        // Those that were here before the push, which a ref may reach.
        var held: std.ArrayList(Oid) = .empty;
        for (theirs) |oid| {
            if (s.db().isShallow(oid) or !try q.db.exists(s.io, oid)) continue;
            if ((try q.db.readHeader(s.io, oid)).type != .commit) continue;
            if (try s.db().exists(s.io, oid)) try held.append(arena, oid) else try ends.put(arena, oid, {});
        }
        var into_held = false;
        if (held.items.len != 0) {
            for (held.items, try s.reachedByRefs(arena, held.items)) |oid, is_reached| {
                if (is_reached) continue;
                into_held = true;
                try ends.put(arena, oid, {});
            }
        }
        if (ends.count() == 0) return;
        const fresh: ?*const pack.Index = if (received.index) |*index| index else null;
        for (commands) |*cmd| {
            if (!cmd.standing() or cmd.new.isZero()) continue;
            const roots = try shallowRoots(arena, s.io, &q.db, cmd.new, &ends, .{ .fresh = fresh, .into_held = into_held });
            if (roots.len == 0) continue;
            if (!s.settings.shallow_update) {
                cmd.error_string = "shallow update not allowed";
                continue;
            }
            cmd.roots = roots;
            for (roots) |root| try s.new_shallow.put(s.gpa, root, {});
        }
    }

    /// git's `update_shallow_ref`: `roots` taken into this repository's
    /// boundary, before the ref whose history ends at them is written, so
    /// that no reader follows it past what is here. A root the refs reach
    /// by now, through a push beside this one or a hook, is no end: its
    /// history is here, and a boundary there would hide it. Whether the
    /// others could be written; the boundary is as it was when not.
    fn takeRoots(s: *Server, arena: Allocator, roots: []const Oid) Self.Error!bool {
        const repo = &s.remote.repo;
        const boundary = &s.db().shallow;
        var asked: std.ArrayList(Oid) = .empty;
        for (roots) |root| if (!boundary.contains(root)) try asked.append(arena, root);
        if (asked.items.len == 0) return true;
        var added: std.ArrayList(Oid) = .empty;
        for (asked.items, try s.reachedByRefs(arena, asked.items)) |root, is_reached| {
            if (!is_reached) try added.append(arena, root);
        }
        if (added.items.len == 0) return true;
        errdefer for (added.items) |root| {
            _ = boundary.remove(root);
        };
        for (added.items) |root| try boundary.put(repo.allocator(), root, {});
        repo.writeShallow(s.io) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Canceled => return error.Canceled,
            else => {
                for (added.items) |root| _ = boundary.remove(root);
                return false;
            },
        };
        return true;
    }

    /// For each of `commits`, by position, whether this repository's `HEAD`
    /// or refs, as they are now, reach it. In `arena`.
    fn reachedByRefs(s: *Server, arena: Allocator, commits: []const Oid) Self.Error![]const bool {
        const reached = rev_walk.reachableSubset(s.gpa, s.io, s.db(), .{ .from = try s.ownTips(arena), .to = commits }, .{}) catch |err| switch (err) {
            // A commit here names a parent that is none.
            error.NotACommit, error.WalkTooLong => return error.UnexpectedObjectType,
            else => |e| return e,
        };
        defer s.gpa.free(reached);
        return arena.dupe(bool, reached);
    }

    /// What this repository's `HEAD` and refs name, hidden ones too, each
    /// tag beside what it peels to, in `arena`: git's `--all`. One that
    /// leads to nothing here is left out, as is a `HEAD` that cannot be
    /// resolved.
    fn ownTips(s: *Server, arena: Allocator) Self.Error![]const Oid {
        const repo = &s.remote.repo;
        var named: std.ArrayList(Oid) = .empty;
        if (repo.refStore().head(s.gpa, s.io)) |found| {
            if (found) |head| {
                defer s.gpa.free(head.name);
                try named.append(arena, head.oid);
            }
        } else |err| switch (err) {
            error.MalformedRef, error.SymbolicRefLoop, error.InvalidRefName => {},
            else => |e| return e,
        }
        var listing = try repo.refStore().list(s.gpa, s.io, "refs/");
        defer listing.deinit();
        for (listing.entries) |entry| switch (entry.target) {
            .direct => |oid| try named.append(arena, oid),
            // What it names is listed itself.
            .symbolic => {},
        };
        var tips: std.ArrayList(Oid) = .empty;
        for (named.items) |oid| {
            const peeled = repo.objectDatabase().peelTo(s.io, oid, .any) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Canceled => return error.Canceled,
                else => continue,
            };
            try tips.append(arena, oid);
            if (!peeled.?.eql(oid)) try tips.append(arena, peeled.?);
        }
        return tips.items;
    }

    // ------------------------------------------------------------------
    // The commands
    // ------------------------------------------------------------------

    /// git's `execute_commands`.
    fn execute(
        s: *Server,
        arena: Allocator,
        commands: []Command,
        unpack_status: ?[]const u8,
        q: *?Quarantine,
        received: *?Received,
        keeps: *std.ArrayList(keep.Token),
        push_options: []const []const u8,
    ) Self.Error!void {
        if (unpack_status != null) {
            for (commands) |*cmd| cmd.error_string = "unpacker error";
            return;
        }
        if (received.*) |*r| try s.checkConnected(commands, &q.*.?, r);
        for (commands) |*cmd| {
            if (!cmd.standing() or !s.remote.isHidden(cmd.name)) continue;
            cmd.error_string = if (cmd.new.isZero()) "deny deleting a hidden ref" else "deny updating a hidden ref";
        }
        // `receive.procReceiveRefs` hands its refs to the `proc-receive`
        // hook once `pre-receive` has seen them.
        var any_proc_receive = false;
        for (commands) |*cmd| {
            if (cmd.standing() and s.procReceiveRef(cmd)) {
                cmd.proc_receive = true;
                any_proc_receive = true;
            }
        }
        if (!try s.runReceiveHook(arena, "pre-receive", commands, false, push_options, if (q.*) |*held| held else null)) {
            for (commands) |*cmd| {
                if (cmd.standing()) cmd.error_string = "pre-receive hook declined";
            }
            return;
        }
        for (commands) |cmd| {
            if (cmd.standing()) break;
        } else return;

        // The refs are about to name the objects: they go where every
        // reader finds them.
        if (q.*) |*held| {
            const placed = if (received.*) |*r| s.placeReceived(r) else {};
            placed catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Canceled => return error.Canceled,
                else => {
                    for (commands) |*cmd| {
                        if (cmd.standing()) cmd.error_string = "unable to migrate objects to permanent storage";
                    }
                    return;
                },
            };
            held.migrate(s.io, s.db(), keeps) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Canceled => return error.Canceled,
                else => {
                    for (commands) |*cmd| {
                        if (cmd.standing()) cmd.error_string = "unable to migrate objects to permanent storage";
                    }
                    return;
                },
            };
            if (received.*) |*r| r.migrated = true;
        }

        try s.checkAliasedUpdates(arena, commands);
        const head = try s.remote.repo.refStore().currentBranch(arena, s.io);
        const head_ref: ?[]const u8 = if (head) |h| try arena.print("refs/heads/{s}", .{h}) else null;
        if (any_proc_receive and !try s.runProcReceive(arena, commands, push_options)) {
            // An atomic push fails whole with it.
            for (commands) |*cmd| {
                if (cmd.standing() and !cmd.returned and (cmd.proc_receive or s.asked.atomic)) cmd.error_string = "fail to run proc-receive hook";
            }
        }
        if (s.asked.atomic) try s.executeAtomic(arena, commands, head_ref) else try s.executeEach(arena, commands, head_ref);
    }

    /// Every new tip connected, as git's `check_connected` checks the
    /// whole push -- `rev-list --objects <tips> --not --all` -- and, when
    /// that fails, each command alone. The history of each ends at this
    /// repository's boundary and at the commits the push adds to it.
    ///
    /// The pack that came is looked over by the names it holds. Where the
    /// history leaves it, at a tip or a commit's parent that did not come,
    /// only what this repository's refs reach, and those of the
    /// repositories it borrows from, is taken to be whole: an object that is
    /// here from a push that was refused, or half pruned, says nothing of
    /// what is below it, and is walked.
    fn checkConnected(s: *Server, commands: []Command, q: *Quarantine, received: *Received) Self.Error!void {
        var arena_state: std.heap.ArenaAllocator = .init(s.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var tips: std.ArrayList(Oid) = .empty;
        for (commands) |cmd| {
            if (cmd.standing() and !cmd.new.isZero()) try tips.append(arena, cmd.new);
        }
        if (tips.items.len == 0) return;
        var roots = s.new_shallow.keyIterator();
        while (roots.next()) |root| try q.db.shallow.put(q.gpa, root.*, {});
        var check: Connected = .{
            .db = &q.db,
            .index = if (received.index) |*came| came else null,
            .partial = promisors.first(s.remote.repo.configuration()) != null,
        };
        if (try s.stands(arena, &check, tips.items, &received.links)) return;
        for (commands) |*cmd| {
            if (!cmd.standing() or cmd.new.isZero()) continue;
            if (!try s.stands(arena, &check, &.{cmd.new}, null)) cmd.error_string = "missing necessary objects";
        }
    }

    /// What `checkConnected` asks its tips against.
    const Connected = struct {
        /// The repository with what the push brought.
        db: *odb_mod.Odb,
        /// The pack that came, if one did.
        index: ?*const pack.Index,
        /// The repository is a partial clone: what it lacks may be its
        /// remote's to send, and only what the pack itself names is asked
        /// for.
        partial: bool,
        /// Read when it is first asked for.
        known: ?Known = null,

        const Known = struct {
            /// What this repository's refs name, then its alternates'.
            oids: []const Oid,
            /// This repository's alone.
            own: Oid.Set,
        };
    };

    /// Whether everything `tips` reach is there. `links` are the names the
    /// pack holds, given where `tips` are all the push brings: they spare
    /// walking it.
    fn stands(s: *Server, arena: Allocator, check: *Connected, tips: []const Oid, links: ?*const index_pack.Links) Self.Error!bool {
        return s.reachesWhole(arena, check, tips, links) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Canceled => return error.Canceled,
            else => false,
        };
    }

    fn reachesWhole(s: *Server, arena: Allocator, check: *Connected, tips: []const Oid, links: ?*const index_pack.Links) !bool {
        var start = tips;
        if (check.index) |index| {
            if (links) |l| {
                try object_walk.checkReceived(s.gpa, s.io, check.db, tips, .{ .fresh = index, .links = l });
                // Where an object did not read as its type says, the names
                // are not all there, and the walk goes through the pack.
                if (!l.unreadable) start = try outsidePack(arena, check.db, index, tips, l);
            } else if (check.partial) try object_walk.checkConnected(s.gpa, s.io, check.db, tips, .{ .fresh = index });
        }
        if (check.partial) {
            for (tips) |tip| if (!try check.db.exists(s.io, tip)) return false;
            return true;
        }
        if (start.len == 0) return true;
        if (check.known == null) {
            const own = try s.ownTips(arena);
            var named: Oid.Set = .empty;
            for (own) |oid| try named.put(arena, oid, {});
            var lent = try s.alternateTips();
            defer lent.deinit(s.gpa);
            check.known = .{ .oids = try std.mem.concat(arena, Oid, &.{ own, lent.items }), .own = named };
        }
        const known = &check.known.?;
        var beyond: std.ArrayList(Oid) = .empty;
        for (start) |oid| if (!known.own.contains(oid)) try beyond.append(arena, oid);
        if (beyond.items.len == 0) return true;
        return connected.whole(s.gpa, s.io, check.db, beyond.items, known.oids);
    }

    /// Where the history of `tips` leaves the pack `index`, whose names are
    /// `links`: a tip that did not come in it, and a parent, above the
    /// boundary, of a commit that did. In `arena`.
    fn outsidePack(arena: Allocator, held: *odb_mod.Odb, index: *const pack.Index, tips: []const Oid, links: *const index_pack.Links) ![]const Oid {
        var out: std.ArrayList(Oid) = .empty;
        for (tips) |tip| if ((try index.find(tip)) == null) try out.append(arena, tip);
        for (links.parents.items) |pair| {
            const child, const parent = pair;
            if (held.isShallow(child) or (try index.find(parent)) != null) continue;
            try out.append(arena, parent);
        }
        return out.items;
    }

    /// git's `execute_commands_non_atomic`: the deletions in one
    /// transaction, then the rest in another, each allowing failure. A
    /// ref refused for what it asks -- its old value gone, its name in
    /// conflict -- is refused alone, with git's words for why; a failure
    /// of the transaction's own refuses every command, as git's does.
    fn executeEach(s: *Server, arena: Allocator, commands: []Command, head_ref: ?[]const u8) Self.Error!void {
        // Deletions first, so a ref deleted and one created in its place
        // as a directory do not meet.
        for ([_]bool{ true, false }) |deletions| {
            var tx = s.remote.repo.beginRefs(if (s.runner) |*r| r else null);
            defer tx.deinit(s.io);
            tx.allow_failure = true;
            var any = false;
            for (commands) |*cmd| {
                if (!cmd.processed() or cmd.proc_receive or cmd.new.isZero() != deletions) continue;
                any = true;
                cmd.error_string = try s.update(arena, cmd, &tx, head_ref);
            }
            if (!any) continue;
            const moved: ?Moved = s.commitRefs(&tx) catch |err| switch (err) {
                error.Canceled, error.OutOfMemory => |e| return e,
                else => null,
            };
            try s.sendHookOutput();
            if (moved == .not_durable) try s.warnNotDurable();
            if (moved == null) {
                for (commands) |*cmd| cmd.error_string = "failed to update refs";
                return;
            }
            for (tx.rejected.items) |r| try s.rpErrorPlain("{s}", .{r.detail});
            for (commands) |*cmd| {
                for (tx.rejected.items) |r| {
                    if (std.mem.eql(u8, r.name, cmd.name)) cmd.error_string = r.reason.message();
                }
            }
        }
    }

    /// git's `execute_commands_atomic`: every ref in one transaction, and
    /// the first refusal refuses them all.
    fn executeAtomic(s: *Server, arena: Allocator, commands: []Command, head_ref: ?[]const u8) Self.Error!void {
        var tx = s.remote.repo.beginRefs(if (s.runner) |*r| r else null);
        defer tx.deinit(s.io);
        var reported: []const u8 = "atomic push failure";
        var moved: Moved = .durable;
        const failed = for (commands) |*cmd| {
            if (!cmd.processed() or cmd.proc_receive) continue;
            cmd.error_string = try s.update(arena, cmd, &tx, head_ref);
            if (!cmd.standing()) break true;
        } else blk: {
            moved = s.commitRefs(&tx) catch |err| {
                if (err == error.Canceled) return error.Canceled;
                reported = "atomic transaction failed";
                break :blk true;
            };
            break :blk false;
        };
        try s.sendHookOutput();
        if (moved == .not_durable) try s.warnNotDurable();
        if (!failed) return;
        for (commands) |*cmd| {
            if (cmd.standing()) cmd.error_string = reported;
        }
    }

    /// How refs that have moved are kept.
    const Moved = enum { durable, not_durable };

    /// `error.PublishedNotDurable` is a move all the same: the push goes on,
    /// and the pusher is told with `warnNotDurable`.
    fn commitRefs(s: *Server, tx: *refs_mod.Transaction) refs_mod.TransactionError!Moved {
        tx.commit(s.io, .{ .who = s.options.who, .message = "push", .policy = s.remote.repo.reflogPolicy() }) catch |err| switch (err) {
            error.PublishedNotDurable => return .not_durable,
            else => |e| return e,
        };
        return .durable;
    }

    fn warnNotDurable(s: *Server) Self.Error!void {
        try s.rpWarning("the refs have moved, and may not outlast a power cut", .{});
    }

    /// git's `update`: one command held to the rules and its hook, and
    /// staged in `tx`. The reason it was refused, or `null`.
    fn update(s: *Server, arena: Allocator, cmd: *Command, tx: *refs_mod.Transaction, head_ref: ?[]const u8) Self.Error!?[]const u8 {
        const name = cmd.name;
        const deletion = cmd.new.isZero();
        if (!std.mem.startsWith(u8, name, "refs/") or !ref_names.checkFormat(name["refs/".len..], .{ .allow_onelevel = deletion })) {
            try s.rpError("refusing to update funny ref '{s}' remotely", .{name});
            return "funny refname";
        }
        const checked_out = s.checkedOut(arena, name) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Canceled => return error.Canceled,
            // Not known to be free of a working tree is not moved.
            else => |e| {
                try s.rpError("cannot tell whether {s} is checked out: {s}", .{ name, @errorName(e) });
                return "cannot read the worktrees";
            },
        };
        // `updateInstead` waits for every other check to pass first.
        var update_worktree: ?CheckedOut = null;
        if (checked_out) |wt| switch (s.settings.deny_current_branch) {
            .ignore => {},
            .warn => try s.rpWarning("updating the current branch", .{}),
            .update_instead => update_worktree = wt,
            .refuse, .unconfigured => {
                try s.rpError("refusing to update checked out branch: {s}", .{name});
                if (s.settings.deny_current_branch == .unconfigured) try s.rpError("{s}", .{refuse_unconfigured_deny});
                return "branch is currently checked out";
            },
        };
        if (!deletion and !try s.db().exists(s.io, cmd.new)) {
            try s.rpErrorPlain("unpack should have generated {f}, but I can't find it!", .{cmd.new});
            return "bad pack";
        }
        if (!cmd.old.isZero() and deletion) {
            if (s.settings.deny_deletes and std.mem.startsWith(u8, name, "refs/heads/")) {
                try s.rpError("denying ref deletion for {s}", .{name});
                return "deletion prohibited";
            }
            const is_head = if (head_ref) |h| std.mem.eql(u8, h, name) else false;
            if (checked_out != null or is_head) switch (s.settings.deny_delete_current) {
                .ignore => {},
                .warn => try s.rpWarning("deleting the current branch", .{}),
                .refuse, .unconfigured, .update_instead => {
                    // The explanation first here, as git has it.
                    if (s.settings.deny_delete_current == .unconfigured) try s.rpError("{s}", .{refuse_unconfigured_deny_delete_current});
                    try s.rpError("refusing to delete the current branch: {s}", .{name});
                    return "deletion of the current branch prohibited";
                },
            };
        }
        if (s.settings.deny_non_fast_forwards and !deletion and !cmd.old.isZero() and std.mem.startsWith(u8, name, "refs/heads/")) {
            if (!try s.isCommit(cmd.old) or !try s.isCommit(cmd.new)) {
                try s.rpErrorPlain("bad sha1 objects for {s}", .{name});
                return "bad ref";
            }
            const ok = rev_walk.isAncestor(s.gpa, s.io, s.db(), .{ .ancestor = cmd.old, .descendant = cmd.new }, .{}) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Canceled => return error.Canceled,
                else => false,
            };
            if (!ok) {
                try s.rpError("denying non-fast-forward {s} (you should pull first)", .{name});
                return "non-fast-forward";
            }
        }
        if (!try s.runUpdateHook(cmd)) {
            try s.rpError("hook declined to update {s}", .{name});
            return "hook declined";
        }
        if (update_worktree) |wt| if (try s.updateWorktree(cmd.new, wt)) |why| return why;
        if (deletion) {
            var expected: refs_mod.Expected = .{ .matches = cmd.old };
            if (cmd.old.isZero() or !try s.db().exists(s.io, cmd.old)) {
                expected = .any;
                const there = if (s.remote.repo.refStore().read(s.gpa, s.io, name)) |read| there: {
                    switch (read orelse break :there false) {
                        .symbolic => |target| s.gpa.free(target),
                        .direct => {},
                    }
                    break :there true;
                } else |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.Canceled => return error.Canceled,
                    // There, and no ref.
                    else => true,
                };
                if (there) {
                    try s.rpWarning("allowing deletion of corrupt ref", .{});
                } else {
                    // Still staged, as git stages it: the transaction and
                    // its hook see it.
                    try s.rpWarning("deleting a non-existent ref", .{});
                    cmd.did_not_exist = true;
                }
            }
            tx.delete(name, expected) catch |err| return stageError(err);
        } else {
            if (!try s.takeRoots(arena, cmd.roots)) return "shallow error";
            const expected: refs_mod.Expected = if (cmd.old.isZero()) .must_not_exist else .{ .matches = cmd.old };
            tx.update(name, .{ .direct = cmd.new }, expected) catch |err| return stageError(err);
        }
        return null;
    }

    /// git's `run_proc_receive_hook`: the commands under
    /// `receive.procReceiveRefs` handed to the `proc-receive` hook, which
    /// updates what it will and answers for each in report-status-v2's
    /// words. What it writes on its standard error reaches the client as
    /// it is written, as git's muxer sends it. Whether it ran and answered
    /// without a fault.
    fn runProcReceive(s: *Server, arena: Allocator, commands: []Command, push_options: []const []const u8) Self.Error!bool {
        // Its standard error is read beside the conversation; where no
        // second task can run, it is this process's own.
        const beside = canRunBeside(s.io);
        const started = if (s.runner) |*r| r.start(s.io, "proc-receive", .{}, if (beside) .pipe else .inherit) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Canceled => return error.Canceled,
            // A hook that cannot be started fails as git's does, saying
            // nothing more.
            else => return false,
        } else null;
        var running = started orelse {
            try s.rpError("cannot find hook 'proc-receive'", .{});
            return false;
        };
        defer running.deinit(s.io);
        var relay: ?Io.Future(void) = null;
        defer if (relay) |*task| task.cancel(s.io);
        if (running.child.takeStderr()) |taken| {
            // The relay owns the read end from here, and closes it.
            var owned = taken;
            var file: Io.File = undefined;
            owned.take(&file);
            relay = s.io.concurrent(relayStderr, .{ s, file }) catch blk: {
                file.close(s.io);
                break :blk null;
            };
        }

        var errmsg: std.ArrayList(u8) = .empty;
        const in_buffer = try arena.alloc(u8, pkt_line.max_line);
        var out_buffer: [4096]u8 = undefined;
        var reader = input.pipe(running.child.stdoutFile().?, s.io, in_buffer);
        var writer = running.child.stdinFile().?.writerStreaming(s.io, &out_buffer);
        const heard: aegis.io.ReadEnd = .fromFile(&reader);
        const told: aegis.io.WriteEnd = .fromFile(&writer);
        var answered = try s.converse(arena, heard.reader(), told.writer(), commands, push_options, &errmsg);
        if (heard.settle(error.ReadFailed) == error.Canceled) return error.Canceled;
        if (told.settle(error.WriteFailed) == error.Canceled) return error.Canceled;

        // Its output is no longer heard, and its input ends.
        if (running.child.takeStdout()) |taken| {
            var owned = taken;
            owned.deinit(s.io);
        }
        const term = running.wait(s.io) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => null,
        };
        if (term == null or !program.Child.succeeded(term.?)) answered = false;
        if (relay) |*task| {
            task.await(s.io);
            relay = null;
        }
        if (errmsg.items.len != 0) {
            const text = if (errmsg.items[errmsg.items.len - 1] == '\n') errmsg.items[0 .. errmsg.items.len - 1] else errmsg.items;
            try s.rpError("{s}", .{text});
        }
        return answered;
    }

    /// What a task beside the `proc-receive` conversation does: the hook's
    /// standard error to the client, to its end.
    fn relayStderr(s: *Server, file: Io.File) void {
        defer file.close(s.io);
        var chunk: [1024]u8 = undefined;
        while (input.said(file, s.io, &chunk)) |n| {
            if (!s.relayed(chunk[0..n])) return;
        }
    }

    /// `text`, a hook's words, to the client for a task beside the push:
    /// false once they cannot reach it. A client that stopped taking what
    /// is written is kept in the channel, where the push's next write
    /// finds it; a cancel stops the task, as it is meant to.
    fn relayed(s: *Server, text: []const u8) bool {
        s.message(text) catch return false;
        return true;
    }

    /// The conversation with `proc-receive`: the version and what each
    /// side can do, the commands, the push options when the hook takes
    /// them, then its report. Whether every step went through; what went
    /// wrong is added to `errmsg` in git's words.
    fn converse(s: *Server, arena: Allocator, r: *Io.Reader, w: *Io.Writer, commands: []Command, push_options: []const []const u8, errmsg: *std.ArrayList(u8)) Self.Error!bool {
        var version: i128 = 0;
        var hook_push_options = false;
        const negotiated = negotiate: {
            const caps: []const u8 = if (s.asked.atomic and s.asked.push_options)
                "\x00atomic push-options"
            else if (s.asked.atomic)
                "\x00atomic"
            else if (s.asked.push_options)
                "\x00push-options"
            else
                "";
            pkt_line.print(w, "version=1{s}\n", .{caps}) catch break :negotiate false;
            pkt_line.flush(w) catch break :negotiate false;
            w.flush() catch break :negotiate false;
            while (true) {
                const packet = pkt_line.read(r) catch break :negotiate false;
                const raw = switch (packet) {
                    .data => |d| d.readForParse(),
                    else => break :negotiate true,
                };
                const line = chompLine(raw);
                if (line.len <= "version=".len or !std.mem.startsWith(u8, line, "version=")) continue;
                const nul = std.mem.findScalar(u8, line, 0) orelse line.len;
                version = decimal.strtol(line["version=".len..nul], 10, 32).value;
                if (nul < line.len and hasFeature(line[nul + 1 ..], "push-options")) hook_push_options = true;
            }
        };
        if (!negotiated) {
            try errmsg.appendSlice(arena, "fail to negotiate version with proc-receive hook");
            return false;
        }
        if (version != 0 and version != 1) {
            try errmsg.print(arena, "proc-receive version '{d}' is not supported", .{version});
            return false;
        }

        const sent = send: {
            for (commands) |cmd| {
                if (!cmd.proc_receive or !cmd.processed()) continue;
                pkt_line.print(w, "{f} {f} {s}", .{ cmd.old, cmd.new, cmd.name }) catch break :send false;
            }
            pkt_line.flush(w) catch break :send false;
            w.flush() catch break :send false;
            break :send true;
        };
        if (!sent) {
            try errmsg.appendSlice(arena, "fail to write commands to proc-receive hook");
            return false;
        }
        if (hook_push_options) {
            const sent_options = send: {
                for (push_options) |option| pkt_line.write(w, option) catch break :send false;
                pkt_line.flush(w) catch break :send false;
                w.flush() catch break :send false;
                break :send true;
            };
            if (!sent_options) {
                try errmsg.appendSlice(arena, "fail to write push-options to proc-receive hook");
                return false;
            }
        }
        return s.readProcReceiveReport(arena, r, commands, errmsg);
    }

    /// git's `read_proc_receive_report`: `ok <ref>` and its `option`
    /// lines, or `ng <ref> [<reason>]`, to a flush. A command the hook was
    /// handed and said nothing about fails.
    fn readProcReceiveReport(s: *Server, arena: Allocator, r: *Io.Reader, commands: []Command, errmsg: *std.ArrayList(u8)) Self.Error!bool {
        var ok = true;
        var hint: ?usize = null;
        // The report an `option` goes to: the hinted command's last, or a
        // new one at the first option after an `ok`.
        var last: ?usize = null;
        var new_report = false;
        var once = false;
        var responses: usize = 0;
        while (true) {
            const packet = pkt_line.read(r) catch {
                if (responses == 0) {
                    try errmsg.appendSlice(arena, "proc-receive exited abnormally");
                    return false;
                }
                break;
            };
            const line = switch (packet) {
                .data => |d| chompLine(d.readForParse()),
                else => break,
            };
            responses += 1;
            const space = std.mem.findScalar(u8, line, ' ') orelse {
                try errmsg.print(arena, "proc-receive reported incomplete status line: '{s}'\n", .{line});
                ok = false;
                continue;
            };
            const head = line[0..space];
            const rest = line[space + 1 ..];
            if (std.mem.eql(u8, head, "option")) {
                if (hint == null or (last == null and !new_report)) {
                    if (!once) try errmsg.appendSlice(arena, "proc-receive reported 'option' without a matching 'ok/ng' directive\n");
                    once = true;
                    ok = false;
                    continue;
                }
                const cmd = &commands[hint.?];
                if (new_report) {
                    try cmd.reports.append(arena, .{});
                    last = cmd.reports.items.len - 1;
                    new_report = false;
                }
                const into = &cmd.reports.items[last.?];
                const key_end = std.mem.findScalar(u8, rest, ' ');
                const key = rest[0 .. key_end orelse rest.len];
                const value: ?[]const u8 = if (key_end) |at| rest[at + 1 ..] else null;
                if (std.mem.eql(u8, key, "refname")) {
                    into.name = if (value) |v| try arena.dupe(u8, v) else null;
                } else if (std.mem.eql(u8, key, "old-oid")) {
                    if (s.oidPrefix(value)) |oid| into.old = oid;
                } else if (std.mem.eql(u8, key, "new-oid")) {
                    if (s.oidPrefix(value)) |oid| into.new = oid;
                } else if (std.mem.eql(u8, key, "forced-update")) {
                    into.forced = true;
                } else if (std.mem.eql(u8, key, "fall-through")) {
                    // receive-pack updates it after all.
                    cmd.proc_receive = false;
                    cmd.returned = false;
                }
                continue;
            }

            last = null;
            new_report = false;
            const name_end = std.mem.findScalar(u8, rest, ' ');
            const name = rest[0 .. name_end orelse rest.len];
            if (!std.mem.eql(u8, head, "ok") and !std.mem.eql(u8, head, "ng")) {
                try errmsg.print(arena, "proc-receive reported bad status '{s}' on ref '{s}'\n", .{ head, name });
                ok = false;
                continue;
            }
            // From the last command reported on, then from the first.
            if (hint) |from| hint = findCommand(commands, from, name);
            if (hint == null) hint = findCommand(commands, 0, name);
            const at = hint orelse {
                try errmsg.print(arena, "proc-receive reported status on unknown ref: {s}\n", .{name});
                ok = false;
                continue;
            };
            const cmd = &commands[at];
            if (!cmd.proc_receive) {
                try errmsg.print(arena, "proc-receive reported status on unexpected ref: {s}\n", .{name});
                ok = false;
                continue;
            }
            cmd.returned = true;
            if (std.mem.eql(u8, head, "ng")) {
                cmd.error_string = if (name_end) |at_reason| try arena.dupe(u8, rest[at_reason + 1 ..]) else "failed";
                ok = false;
                continue;
            }
            new_report = true;
        }
        for (commands) |*cmd| {
            if (cmd.proc_receive and cmd.standing() and !cmd.returned) {
                cmd.error_string = "proc-receive failed to report status";
                ok = false;
            }
        }
        return ok;
    }

    /// git's `parse_oid_hex`: an object name at the start of `text`.
    fn oidPrefix(s: *Server, text: ?[]const u8) ?Oid {
        const t = text orelse return null;
        const len = s.kind().hexLen();
        if (t.len < len) return null;
        return Oid.parse(s.kind(), t[0..len]) catch null;
    }

    /// git's `proc_receive_ref_matches`: whether a `receive.procReceiveRefs`
    /// value takes `cmd`. A value is a ref prefix, matched whole at a `/`,
    /// after optional `<modifiers>:` -- `a` creations, `d` deletions, `m`
    /// other updates, all three when none is named, and `!` taking every
    /// ref the prefix does not match.
    fn procReceiveRef(s: *Server, cmd: *const Command) bool {
        var it = s.remote.repo.configuration().iterate(&.{"receive.procreceiverefs"});
        while (it.next()) |entry| {
            const value = entry.value orelse continue;
            var add = true;
            var delete = true;
            var modify = true;
            var negative = false;
            var prefix = value;
            if (std.mem.findScalar(u8, value, ':')) |colon| {
                add = false;
                delete = false;
                modify = false;
                for (value[0..colon]) |c| switch (c) {
                    'a' => add = true,
                    'd' => delete = true,
                    'm' => modify = true,
                    '!' => negative = true,
                    else => {},
                };
                prefix = value[colon + 1 ..];
            }
            prefix = std.mem.trimEnd(u8, prefix, "/");
            if (!add and cmd.old.isZero()) continue;
            if (!delete and cmd.new.isZero()) continue;
            if (!modify and !cmd.old.isZero() and !cmd.new.isZero()) continue;
            const under = std.mem.startsWith(u8, cmd.name, prefix) and
                (cmd.name.len == prefix.len or cmd.name[prefix.len] == '/');
            if (under != negative) return true;
        }
        return false;
    }

    fn isCommit(s: *Server, oid: Oid) Self.Error!bool {
        if (!try s.db().exists(s.io, oid)) return false;
        return (try s.db().readHeader(s.io, oid)).type == .commit;
    }

    /// Whether `name` is the branch a working tree of this repository has
    /// checked out: git's `find_shared_symref` over its worktrees.
    /// git's `check_aliased_updates`: a command on a symbolic ref whose
    /// target another command updates is left to that one when the two
    /// agree, and both are refused when they do not; a symbolic ref that
    /// leads nowhere a ref can be is refused.
    fn checkAliasedUpdates(s: *Server, arena: Allocator, commands: []Command) Self.Error!void {
        for (commands) |*cmd| {
            if (!cmd.standing()) continue;
            const target = switch (try s.aliasOf(arena, cmd.name)) {
                .direct => continue,
                .broken => {
                    try s.rpError("refusing update to broken symref '{s}'", .{cmd.name});
                    cmd.skip_update = true;
                    cmd.error_string = "broken symref";
                    continue;
                },
                .target => |name| name,
            };
            const at = findCommand(commands, 0, target) orelse continue;
            const dst = &commands[at];
            cmd.skip_update = true;
            if (cmd.old.eql(dst.old) and cmd.new.eql(dst.new)) continue;
            dst.skip_update = true;
            const len = abbrev.defaultLength(s.remote.repo.configuration(), s.db());
            var bufs: [4][hash.max_hex_len]u8 = undefined;
            try s.rpError("refusing inconsistent update between symref '{s}' ({s}..{s}) and its target '{s}' ({s}..{s})", .{
                cmd.name,
                try abbrev.unique(s.io, s.db(), cmd.old, len, &bufs[0]),
                try abbrev.unique(s.io, s.db(), cmd.new, len, &bufs[1]),
                dst.name,
                try abbrev.unique(s.io, s.db(), dst.old, len, &bufs[2]),
                try abbrev.unique(s.io, s.db(), dst.new, len, &bufs[3]),
            });
            cmd.error_string = "inconsistent aliased update";
            dst.error_string = "inconsistent aliased update";
        }
    }

    const Alias = union(enum) { direct, broken, target: []const u8 };

    /// What `name` is as git's `refs_resolve_ref_unsafe` reads it without
    /// asking the ref to be there: not symbolic, the name at the end of its
    /// chain of symbolic refs (which need not exist), or broken -- deeper
    /// than git's five, or naming what no ref can be.
    fn aliasOf(s: *Server, arena: Allocator, name: []const u8) Self.Error!Alias {
        var current = name;
        for (0..5) |depth| {
            const read = s.remote.repo.refStore().read(s.gpa, s.io, current) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Canceled => return error.Canceled,
                // A name no ref can have, or a file that is damaged: the
                // update of that ref alone is refused, where it is made.
                else => return if (depth == 0) .direct else .broken,
            };
            const found = read orelse return if (depth == 0) .direct else .{ .target = current };
            switch (found) {
                .direct => return if (depth == 0) .direct else .{ .target = current },
                .symbolic => |next| {
                    defer s.gpa.free(next);
                    if (!ref_names.checkFormat(next, .{ .allow_onelevel = true })) return .broken;
                    current = try arena.dupe(u8, next);
                },
            }
        }
        return .broken;
    }

    /// A working tree that holds a branch: its path and its git directory,
    /// absolute.
    const CheckedOut = struct { path: []const u8, git_dir: []const u8 };

    /// The working tree of this repository that holds the branch `name`:
    /// git's `find_shared_symref` over its worktrees, the main one first,
    /// whichever of them -- or the `.git` itself -- this server was opened
    /// at. One holds the branch its `HEAD` names, and with `HEAD` detached
    /// the branch a rebase or a bisection there will come back to.
    fn checkedOut(s: *Server, arena: Allocator, name: []const u8) !?CheckedOut {
        if (!std.mem.startsWith(u8, name, "refs/heads/")) return null;
        const repo = &s.remote.repo;
        const common = try fs.realPathAlloc(arena, s.io, repo.commonDirectory(), ".");
        if (try s.mainWorktree(arena)) |path| {
            if (try s.holds(arena, repo.commonDirectory(), "main-worktree/HEAD", name)) return .{ .path = path, .git_dir = common };
        }
        var listing = try repo.listWorktrees(s.io);
        defer listing.deinit();
        for (listing.entries) |entry| {
            const sub = try arena.print("worktrees/{s}", .{entry.name});
            var admin = repo.commonDirectory().openDir(s.io, sub, .{}) catch |err| switch (err) {
                // Pruned since it was listed.
                error.FileNotFound => continue,
                else => |e| return e,
            };
            defer admin.close(s.io);
            if (!try s.holds(arena, admin, try arena.print("{s}/HEAD", .{sub}), name)) continue;
            return .{
                .path = try arena.dupe(u8, entry.path),
                .git_dir = try arena.print("{s}/{s}", .{ common, sub }),
            };
        }
        return null;
    }

    /// Where the main working tree is, or `null` in a bare repository: a
    /// server opened at the `.git` directory has no working tree of its own.
    fn mainWorktree(s: *Server, arena: Allocator) !?[]const u8 {
        const repo = &s.remote.repo;
        if (repo.isMainBare()) return null;
        if (!repo.isLinkedWorktree()) if (repo.workDirectory()) |dir| return try fs.realPathAlloc(arena, s.io, dir, ".");
        return head_mod.mainWorktreePath(arena, s.io, repo);
    }

    /// Whether the worktree whose `HEAD` is the ref `head`, and whose
    /// administrative directory is `dir`, holds the branch `name`.
    fn holds(s: *Server, arena: Allocator, dir: Io.Dir, head: []const u8, name: []const u8) !bool {
        const repo = &s.remote.repo;
        const value = repo.refStore().read(arena, s.io, head) catch |err| switch (err) {
            // A `HEAD` that is no ref: nothing is checked out there.
            error.MalformedRef, error.InvalidRefName => null,
            else => |e| return e,
        };
        switch (value orelse return false) {
            .symbolic => |target| return std.mem.eql(u8, target, name),
            .direct => {
                const busy = try head_mod.busyIn(arena, s.io, repo, dir);
                for ([_]?[]const u8{ busy.rebasing, busy.bisecting }) |branch| {
                    if (branch) |held| if (std.mem.eql(u8, held, name)) return true;
                }
                return false;
            },
        }
    }

    /// The repository opened at the working tree `wt`: this server's own
    /// where it was opened there, else one opened into `opened`, under the
    /// configuration this server was opened with. `null` when there is none
    /// to be had: no working tree there, or one not to be trusted.
    fn openedAt(s: *Server, arena: Allocator, wt: CheckedOut, opened: *?repo_mod.Repository) Self.Error!?*repo_mod.Repository {
        const own = &s.remote.repo;
        if (own.workDirectory() != null and std.mem.eql(u8, wt.git_dir, try realPath(arena, s.io, own.gitDirectory()))) return own;
        var dir = disk_names.openDir(s.io, .cwd(), wt.path, .{}) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => return null,
        };
        defer dir.close(s.io);
        opened.* = repo_mod.Repository.open(s.gpa, s.io, dir, .{ .user_config = own.configuration().sources, .discover = false }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Canceled => return error.Canceled,
            else => return null,
        };
        return if (opened.*.?.workDirectory() != null) &opened.*.? else null;
    }

    /// git's `update_worktree`, for `receive.denyCurrentBranch=updateInstead`:
    /// the working tree that has the branch checked out brought to `new`
    /// before the branch moves, by the `push-to-checkout` hook when there is
    /// one (`GIT_DIR` and `GIT_WORK_TREE` set, the commit its argument),
    /// and otherwise as git's `push_to_deploy` brings it. The refusal, or
    /// `null`.
    fn updateWorktree(s: *Server, new: Oid, wt: CheckedOut) Self.Error!?[]const u8 {
        var arena_state: std.heap.ArenaAllocator = .init(s.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var opened: ?repo_mod.Repository = null;
        defer if (opened) |*r| r.deinit(s.io);
        const repo = (try s.openedAt(arena, wt, &opened)) orelse return "Up-to-date check failed";
        if (s.runner) |*runner| if (runner.exists(s.io, "push-to-checkout")) {
            var hex: [hash.max_hex_len]u8 = undefined;
            const set = [_]program.Var{ .{ .name = "GIT_DIR", .value = wt.git_dir }, .{ .name = "GIT_WORK_TREE", .value = try realPath(arena, s.io, repo.topDirectory()) } };
            const ran = try runner.run(s.io, "push-to-checkout", .{ .args = &.{new.hex(&hex)}, .set = &set, .jobs = 1 });
            // Not on the side band: git runs this hook without it.
            defer runner.captured.clearRetainingCapacity();
            try s.diagnostics(runner.captured.items);
            return if (ran.succeeded()) null else "push-to-checkout hook declined";
        };
        return s.pushToDeploy(arena, repo, new);
    }

    /// git's `push_to_deploy`: the working tree updated to `new` only when
    /// nothing in it differs from `HEAD`, untracked files and submodules
    /// aside, and nothing untracked is in the way; each step refused in
    /// git's words.
    fn pushToDeploy(s: *Server, arena: Allocator, repo: *repo_mod.Repository, new: Oid) Self.Error!?[]const u8 {
        // What is there is compared and what comes is written through the
        // filters of the repository checked out here.
        var filters = submodule.loadFilters(arena, s.gpa, s.io, repo, s.options.filters) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Canceled => return error.Canceled,
            else => return "Up-to-date check failed",
        };
        defer if (filters) |*f| f.deinit(s.io);
        const through: Filters = if (filters) |*f| .{ .drivers = &f.drivers } else .none;

        // `update-index -q --refresh`: the index's lock, and no conflict.
        var locked = repo.lockIndex(s.io) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Canceled => return error.Canceled,
            else => return "Up-to-date check failed",
        };
        defer locked.deinit(s.io);
        const index = &locked.index;
        for (index.entries.items) |entry| {
            if (entry.stage != 0) return "Up-to-date check failed";
        }
        const head_tree = repo.headTree(s.io) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Canceled => return error.Canceled,
            else => return "Up-to-date check failed",
        };

        // `diff-files --quiet --ignore-submodules`, then
        // `diff-index --quiet --cached --ignore-submodules HEAD`.
        const changes = deploy: {
            const wt_dir = repo.workDirectory() orelse break :deploy error.BareRepository;
            var state = repo.loadWorktree(s.io, .{ .filters = through }) catch |err| break :deploy err;
            defer state.deinit(s.io);
            var rules = state.rules();
            // Only tracked files are looked at.
            rules.ignore = null;
            break :deploy checkout.status(s.gpa, s.io, wt_dir, .{ .index = index, .db = repo.objectDatabase() }, .{
                .rules = rules,
                .head_tree = head_tree,
                .untracked = .no,
                .programs = s.options.programs,
            });
        };
        var status = changes catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Canceled => return error.Canceled,
            else => return "Up-to-date check failed",
        };
        defer status.deinit();
        for (status.entries) |entry| {
            if (entry.submodule != null) continue;
            switch (entry.unstaged) {
                .unmodified, .untracked, .ignored => {},
                else => return "Working directory has unstaged changes",
            }
        }
        for (status.entries) |entry| {
            if (entry.submodule == null and entry.staged != .unmodified) return "Working directory has staged changes";
        }

        // `read-tree -u -m <new>`: what is checked out moved to `new`, an
        // untracked file in its way refusing it.
        const moved = move: {
            const new_tree = repo.commitTree(s.io, new) catch |err| break :move err;
            var outcome = three_way.fastForward(s.gpa, s.io, repo, .{ .index = index, .old = head_tree, .new = new_tree }, .{
                .grants = .{ .programs = s.options.programs, .hooks = null, .filters = through },
            }) catch |err| break :move err;
            outcome.deinit();
            locked.commit(s.io) catch |err| break :move err;
        };
        moved catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Canceled => return error.Canceled,
            else => return "Could not update working tree to new HEAD",
        };
        return null;
    }

    // ------------------------------------------------------------------
    // Hooks
    // ------------------------------------------------------------------

    /// `pre-receive` or `post-receive`: every command on standard input,
    /// `<old> SP <new> SP <ref>`, the push options in `GIT_PUSH_OPTION_*`,
    /// and the quarantine for `pre-receive`. With `skip_broken`, a refused
    /// command or a deletion of nothing is left out, and with none left
    /// the hook does not run. Whether it succeeded.
    fn runReceiveHook(s: *Server, request_arena: Allocator, event: []const u8, commands: []const Command, skip_broken: bool, push_options: []const []const u8, q: ?*const Quarantine) Self.Error!bool {
        const runner = if (s.runner) |*r| r else return true;
        if (!runner.exists(s.io, event)) return true;
        var arena_state: std.heap.ArenaAllocator = .init(s.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var shown: std.ArrayList(u8) = .empty;
        for (commands) |cmd| {
            if (skip_broken and (!cmd.standing() or cmd.did_not_exist)) continue;
            // A proc-receive hook's updates in place of the command's own.
            for (cmd.reports.items) |r| {
                try shown.print(arena, "{f} {f} {s}\n", .{ r.old orelse cmd.old, r.new orelse cmd.new, r.name orelse cmd.name });
            }
            if (cmd.reports.items.len == 0) try shown.print(arena, "{f} {f} {s}\n", .{ cmd.old, cmd.new, cmd.name });
        }
        if (shown.items.len == 0) return true;
        var set: std.ArrayList(program.Var) = .empty;
        for (push_options, 0..) |option, i| try set.append(arena, .{ .name = try arena.print("GIT_PUSH_OPTION_{d}", .{i}), .value = option });
        try set.append(arena, .{ .name = "GIT_PUSH_OPTION_COUNT", .value = try arena.print("{d}", .{push_options.len}) });
        if (q) |held| {
            for (try held.environment(arena, s.options.inherited_alternates)) |v| try set.append(arena, .{ .name = v.name, .value = v.value });
        }
        try set.appendSlice(arena, try s.certificateVars(request_arena));
        const ran = try runner.run(s.io, event, .{ .input = shown.items, .set = set.items });
        try s.sendHookOutput();
        return ran.succeeded();
    }

    /// git's `prepare_push_cert_sha1`: a signed push's certificate kept as a
    /// blob, its signature checked and its nonce held to the one asked
    /// for, told to the receive hooks as `GIT_PUSH_CERT` and the rest. Done
    /// once, at the first hook that runs; nothing without a certificate.
    fn certificateVars(s: *Server, arena: Allocator) Self.Error![]const program.Var {
        if (s.certificate_vars) |done| return done;
        const cert = s.certificate orelse return &.{};
        if (cert.len == 0) return &.{};
        var vars: std.ArrayList(program.Var) = .empty;
        // In the repository itself, quarantine or not, as git writes it.
        const oid: ?Oid = s.db().write(s.io, .blob, cert) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Canceled => return error.Canceled,
            else => null,
        };
        const at = signing.signedOffset(cert);
        const payload = cert[0..at];
        // git dies on a certificate whose signature it cannot name.
        if (signing.Format.of(cert[at..]) == null) return error.ProtocolError;
        var result: signing.Result = .none;
        var signer_name: []const u8 = "";
        var key: []const u8 = "";
        verify: {
            var signer = signing.Signer.init(s.gpa, s.io, s.remote.repo.configuration(), s.remote.repo.gitDirectory(), s.options.programs.?) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Canceled => return error.Canceled,
                else => break :verify,
            };
            defer signer.deinit();
            var verdict = signer.verify(s.io, payload, cert[at..], null) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Canceled => return error.Canceled,
                else => break :verify,
            };
            defer verdict.deinit();
            result = verdict.result;
            if (verdict.signer) |name| signer_name = try arena.dupe(u8, name);
            if (verdict.key) |k| key = try arena.dupe(u8, k);
        }
        const nonce = try s.checkNonce(arena, payload);
        if (oid) |o| {
            try vars.append(arena, .{ .name = "GIT_PUSH_CERT", .value = try arena.print("{f}", .{o}) });
            try vars.append(arena, .{ .name = "GIT_PUSH_CERT_SIGNER", .value = signer_name });
            try vars.append(arena, .{ .name = "GIT_PUSH_CERT_KEY", .value = key });
            try vars.append(arena, .{ .name = "GIT_PUSH_CERT_STATUS", .value = try arena.dupe(u8, &.{result.checkLetter()}) });
            if (s.nonce != null) {
                try vars.append(arena, .{ .name = "GIT_PUSH_CERT_NONCE", .value = nonce.reported });
                try vars.append(arena, .{ .name = "GIT_PUSH_CERT_NONCE_STATUS", .value = @tagName(nonce.status) });
                if (nonce.status == .SLOP) try vars.append(arena, .{ .name = "GIT_PUSH_CERT_NONCE_SLOP", .value = try arena.print("{d}", .{nonce.slop}) });
            }
        }
        const certificate_vars = try vars.toOwnedSlice(arena);
        s.certificate_vars = certificate_vars;
        return certificate_vars;
    }

    const NonceStatus = enum { MISSING, UNSOLICITED, OK, BAD, SLOP };
    const NonceCheck = struct {
        status: NonceStatus,
        /// The nonce the hooks are told was asked for: this server's, or
        /// another's it takes as its own within `receive.certNonceSlop`.
        reported: []const u8 = "",
        /// How many seconds older the certificate's nonce is than this
        /// server's.
        slop: i64 = 0,
    };

    /// git's `check_nonce`: the certificate's `nonce` header against the
    /// one this server asked for. Over HTTP, where each request is a
    /// server of its own, another's nonce for this repository and seed is
    /// recognised by its HMAC and judged by how far apart the two were
    /// made.
    fn checkNonce(s: *Server, arena: Allocator, payload: []const u8) Allocator.Error!NonceCheck {
        const ours = s.nonce orelse "";
        const span = object.findHeader(payload, 0, "nonce") orelse return .{ .status = .MISSING, .reported = ours };
        const theirs = payload[span.start..span.end];
        if (s.nonce == null) return .{ .status = .UNSOLICITED };
        if (std.mem.eql(u8, ours, theirs)) return .{ .status = .OK, .reported = ours };
        const bad: NonceCheck = .{ .status = .BAD, .reported = ours };
        if (!s.options.stateless) return bad;
        // `<seconds>-<hmac>`
        if (theirs.len == 0 or theirs[0] <= '0' or theirs[0] > '9') return bad;
        const stamp = decimal.strtoul(theirs, 10, 64);
        if (stamp.end == 0 or stamp.end >= theirs.len or theirs[stamp.end] != '-') return bad;
        if (stamp.value > std.math.maxInt(i64)) return bad;
        const issued_nonce = try certNonce(arena, s.kind(), s.options.service_dir, s.settings.cert_nonce_seed.?, @intCast(stamp.value));
        if (issued_nonce.len != theirs.len) return bad;
        var differ: u8 = 0;
        for (issued_nonce, theirs) |a, b| differ |= a ^ b;
        if (differ != 0) return bad;
        const issued = decimal.strtoul(ours, 10, 64).value;
        const slop: i64 = @as(i64, @intCast(issued)) - @as(i64, @intCast(stamp.value));
        const limit = s.settings.cert_nonce_slop;
        if (!limit.eql(.fromRaw(0)) and aegis.units.Duration(.second, u64).fromRaw(@abs(slop)).compare(limit) != .gt) return .{ .status = .OK, .reported = theirs, .slop = slop };
        return .{ .status = .SLOP, .reported = ours, .slop = slop };
    }

    /// `update <ref> <old> <new>`. Whether it let the command through.
    fn runUpdateHook(s: *Server, cmd: *const Command) Self.Error!bool {
        const runner = if (s.runner) |*r| r else return true;
        if (!runner.exists(s.io, "update")) return true;
        var old_hex: [hash.max_hex_len]u8 = undefined;
        var new_hex: [hash.max_hex_len]u8 = undefined;
        const ran = try runner.run(s.io, "update", .{ .args = &.{ cmd.name, cmd.old.hex(&old_hex), cmd.new.hex(&new_hex) } });
        try s.sendHookOutput();
        return ran.succeeded();
    }

    /// `post-update <ref>...`: every ref the push changed.
    fn runPostUpdate(s: *Server, arena: Allocator, commands: []const Command) Self.Error!void {
        const runner = if (s.runner) |*r| r else return;
        if (!runner.exists(s.io, "post-update")) return;
        var args: std.ArrayList([]const u8) = .empty;
        for (commands) |cmd| {
            if (!cmd.standing() or cmd.did_not_exist) continue;
            try args.append(arena, cmd.name);
        }
        if (args.items.len == 0) return;
        _ = try runner.run(s.io, "post-update", .{ .args = args.items });
        try s.sendHookOutput();
    }

    /// What the hooks printed, to the client on channel two, or to this
    /// process's standard error with no side-band, as git sends it.
    fn sendHookOutput(s: *Server) Self.Error!void {
        const runner = if (s.runner) |*r| r else return;
        defer runner.captured.clearRetainingCapacity();
        if (runner.captured.items.len == 0) return;
        try s.message(runner.captured.items);
    }

    fn message(s: *Server, text: []const u8) Self.Error!void {
        if (s.asked.band != .none) return s.send(.message, text);
        if (builtin.is_test) return;
        var buffer: [256]u8 = undefined;
        var stderr = Io.File.stderr().writerStreaming(s.io, &buffer);
        const said: aegis.io.WriteEnd = .fromFile(&stderr);
        // A message to a closed standard error has nowhere else to go, as
        // git's has not; a cancel is returned.
        said.writer().writeAll(text) catch |err| return canceledOr(said, err);
        said.writer().flush() catch |err| return canceledOr(said, err);
    }

    /// What git writes on its own standard error rather than the side band:
    /// this process's, as git's is.
    fn diagnostics(s: *Server, text: []const u8) Self.Error!void {
        if (text.len == 0 or builtin.is_test) return;
        var buffer: [256]u8 = undefined;
        var stderr = Io.File.stderr().writerStreaming(s.io, &buffer);
        const said: aegis.io.WriteEnd = .fromFile(&stderr);
        // A message to a closed standard error has nowhere else to go, as
        // git's has not; a cancel is returned.
        said.writer().writeAll(text) catch |err| return canceledOr(said, err);
        said.writer().flush() catch |err| return canceledOr(said, err);
    }

    /// `error.Canceled` where a write to standard error was canceled;
    /// nothing for any other failure.
    fn canceledOr(said: aegis.io.WriteEnd, failed: error{WriteFailed}) Io.Cancelable!void {
        if (said.settle(failed) == error.Canceled) return error.Canceled;
    }

    fn rpError(s: *Server, comptime fmt: []const u8, args: anytype) Self.Error!void {
        try s.rpLine("error: " ++ fmt, args);
    }

    fn rpErrorPlain(s: *Server, comptime fmt: []const u8, args: anytype) Self.Error!void {
        try s.rpLine("error: " ++ fmt, args);
    }

    fn rpWarning(s: *Server, comptime fmt: []const u8, args: anytype) Self.Error!void {
        try s.rpLine("warning: " ++ fmt, args);
    }

    /// git's `report_message`: the line cut to its 4096-byte buffer, the
    /// newline kept after the cut.
    fn rpLine(s: *Server, comptime fmt: []const u8, args: anytype) Self.Error!void {
        var buffer: [4096]u8 = undefined;
        var line: Io.Writer = .fixed(buffer[0 .. buffer.len - 1]);
        const said = printCut(&line, fmt, args);
        buffer[said.len] = '\n';
        try s.message(buffer[0 .. said.len + 1]);
    }

    /// `fmt` with `args` into `w`'s fixed buffer, cut where it is full, as
    /// C's `vsnprintf` cuts it: the text that went in.
    fn printCut(w: *Io.Writer, comptime fmt: []const u8, args: anytype) []u8 {
        // A fixed writer fails only when it is full, having filled it.
        w.print(fmt, args) catch return w.buffered();
        return w.buffered();
    }

    // ------------------------------------------------------------------
    // The report
    // ------------------------------------------------------------------

    /// git's `report` and `report_v2`, on the side-band when there is one.
    fn report(s: *Server, commands: []const Command, unpack_status: ?[]const u8) Self.Error!void {
        if (!s.asked.report_status and !s.asked.report_status_v2) return;
        var buf: Io.Writer.Allocating = .init(s.gpa);
        defer buf.deinit();
        const w = &buf.writer;
        (write: {
            pkt_line.print(w, "unpack {s}\n", .{unpack_status orelse "ok"}) catch |e| break :write e;
            for (commands) |cmd| {
                if (cmd.error_string) |why| {
                    pkt_line.print(w, "ng {s} {s}\n", .{ cmd.name, why }) catch |e| break :write e;
                    continue;
                }
                pkt_line.print(w, "ok {s}\n", .{cmd.name}) catch |e| break :write e;
                // What a proc-receive hook made of it, in v2 alone.
                if (!s.asked.report_status_v2) continue;
                for (cmd.reports.items, 0..) |r, i| {
                    if (i > 0) pkt_line.print(w, "ok {s}\n", .{cmd.name}) catch |e| break :write e;
                    if (r.name) |name| pkt_line.print(w, "option refname {s}\n", .{name}) catch |e| break :write e;
                    if (r.old) |oid| pkt_line.print(w, "option old-oid {f}\n", .{oid}) catch |e| break :write e;
                    if (r.new) |oid| pkt_line.print(w, "option new-oid {f}\n", .{oid}) catch |e| break :write e;
                    if (r.forced) pkt_line.write(w, "option forced-update\n") catch |e| break :write e;
                }
            }
            pkt_line.flush(w) catch |e| break :write e;
        }) catch return error.OutOfMemory;
        try s.send(.report, buf.written());
    }
};

/// Which commits `shallowRoots` walks through.
const RootWalk = struct {
    /// The pushed pack's index: the commits that came.
    fresh: ?*const pack.Index,
    /// The commits that were here before too, for an end among them.
    into_held: bool,
};

/// The commits of `ends` that the history of `tip` comes to, read from `db`
/// and in `arena`.
fn shallowRoots(arena: Allocator, io: Io, db: *odb_mod.Odb, tip: Oid, ends: *const Oid.Set, through: RootWalk) Self.Error![]const Oid {
    var out: std.ArrayList(Oid) = .empty;
    var seen: Oid.Set = .empty;
    var stack: std.ArrayList(Oid) = .empty;
    try stack.append(arena, tip);
    while (stack.pop()) |oid| {
        try io.checkCancel();
        if ((try seen.getOrPut(arena, oid)).found_existing) continue;
        if (ends.contains(oid)) {
            try out.append(arena, oid);
            continue;
        }
        const came = if (through.fresh) |index| (index.find(oid) catch null) != null else false;
        if (!came and !through.into_held) continue;
        const found = db.read(io, oid) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Canceled => return error.Canceled,
            else => continue,
        };
        defer db.allocator().free(found.bytes);
        switch (found.type) {
            .commit => {
                var commit = object.Commit.parse(arena, db.objectFormat(), found.bytes) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    // A commit that does not parse names no parents to walk to.
                    else => continue,
                };
                defer commit.deinit();
                try stack.appendSlice(arena, rev_walk.parentsOf(db, oid, commit.parents));
            },
            .tag => {
                var tag = object.Tag.parse(arena, db.objectFormat(), found.bytes) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    // Nor does a tag that does not parse name its target.
                    else => continue,
                };
                defer tag.deinit();
                try stack.append(arena, tag.target);
            },
            .tree, .blob => {},
        }
    }
    return out.items;
}

/// The absolute path of `dir`, as git writes one, in `arena`.
fn realPath(arena: Allocator, io: Io, dir: Io.Dir) Self.Error![]const u8 {
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const path = fs.realPath(io, dir, &buf) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => return error.ProtocolError,
    };
    return arena.dupe(u8, path);
}

/// git's `prepare_push_cert_nonce`: `<stamp>-<hmac>`, the HMAC in the
/// repository's hash keyed with `<dir>:<stamp>` over the seed, as git
/// keys it.
fn certNonce(gpa: Allocator, kind: hash.Kind, dir: []const u8, seed: []const u8, stamp: i64) Allocator.Error![]u8 {
    const key = try gpa.print("{s}:{d}", .{ dir, stamp });
    defer gpa.free(key);
    var mac: [32]u8 = undefined;
    const len: usize = switch (kind) {
        .sha1 => blk: {
            std.crypto.auth.hmac.HmacSha1.create(mac[0..20], seed, key);
            break :blk 20;
        },
        .sha256 => blk: {
            std.crypto.auth.hmac.sha2.HmacSha256.create(mac[0..32], seed, key);
            break :blk 32;
        },
    };
    return gpa.print("{d}-{x}", .{ stamp, mac[0..len] });
}

/// git's `check_cert_push_options`: the certificate's `push-option`
/// headers are the push options sent, in order.
fn certificateOptionsMatch(cert: []const u8, options: []const []const u8) bool {
    if (cert.len == 0) return true;
    var from: usize = 0;
    var seen: usize = 0;
    while (object.findHeader(cert, from, "push-option")) |span| {
        if (seen >= options.len or !std.mem.eql(u8, options[seen], cert[span.start..span.end])) return false;
        seen += 1;
        from = span.end + 1;
    }
    return seen == options.len;
}

/// git's `parse_pack_header`, looking at the pack without taking it: how
/// many objects it says it holds, or git's words for why it is no pack.
fn packHeader(in: *Io.Reader) error{ReadFailed}!union(enum) { count: u32, refused: []const u8 } {
    const head = in.peek(12) catch |err| switch (err) {
        // The cause stays in the reader's owner, who asks it: a cancel is
        // not a short pack.
        error.ReadFailed => return error.ReadFailed,
        error.EndOfStream => return .{ .refused = "eof before pack header was fully read" },
    };
    if (!std.mem.eql(u8, head[0..4], "PACK")) return .{ .refused = "protocol error (pack signature mismatch detected)" };
    const version = std.mem.readInt(u32, head[4..8], .big);
    if (version != 2 and version != 3) return .{ .refused = "protocol error (pack version unsupported)" };
    return .{ .count = std.mem.readInt(u32, head[8..12], .big) };
}

/// A packet's text without its one trailing newline, as git's reader
/// chomps it.
fn chompLine(raw: []const u8) []const u8 {
    return if (raw.len != 0 and raw[raw.len - 1] == '\n') raw[0 .. raw.len - 1] else raw;
}

/// git's `parse_feature_request`: whether `list`, words apart, names
/// `feature`, alone or with a value.
fn hasFeature(list: []const u8, feature: []const u8) bool {
    var it = std.mem.tokenizeScalar(u8, list, ' ');
    while (it.next()) |word| {
        const name = word[0 .. std.mem.findScalar(u8, word, '=') orelse word.len];
        if (std.mem.eql(u8, name, feature)) return true;
    }
    return false;
}

/// git's `find_command_by_refname`: the first command from `from` on
/// that names `name`.
fn findCommand(commands: []const Command, from: usize, name: []const u8) ?usize {
    for (commands[from..], from..) |cmd, i| {
        if (std.mem.eql(u8, cmd.name, name)) return i;
    }
    return null;
}

/// Whether `io` runs a second task beside this one, asked by running an
/// empty one.
fn canRunBeside(io: Io) bool {
    var probe = io.concurrent(nothing, .{}) catch return false;
    probe.await(io);
    return true;
}

fn nothing() void {}

fn deleteOnly(commands: []const Command) bool {
    for (commands) |cmd| if (!cmd.new.isZero()) return false;
    return true;
}

fn sortedShallow(gpa: Allocator, db: *odb_mod.Odb) Allocator.Error![]Oid {
    const boundary = try gpa.alloc(Oid, db.shallow.count());
    var it = db.shallow.keyIterator();
    var i: usize = 0;
    while (it.next()) |oid| : (i += 1) boundary[i] = oid.*;
    Oid.sort(boundary);
    return boundary;
}

/// What git says when a push to the checked-out branch is refused with
/// `receive.denyCurrentBranch` unset.
const refuse_unconfigured_deny =
    \\By default, updating the current branch in a non-bare repository
    \\is denied, because it will make the index and work tree inconsistent
    \\with what you pushed, and will require 'git reset --hard' to match
    \\the work tree to HEAD.
    \\
    \\You can set the 'receive.denyCurrentBranch' configuration variable
    \\to 'ignore' or 'warn' in the remote repository to allow pushing into
    \\its current branch; however, this is not recommended unless you
    \\arranged to update its work tree to match what you pushed in some
    \\other way.
    \\
    \\To squelch this message and still keep the default behaviour, set
    \\'receive.denyCurrentBranch' configuration variable to 'refuse'.
;

/// What git says when a deletion of the current branch is refused with
/// `receive.denyDeleteCurrent` unset.
const refuse_unconfigured_deny_delete_current =
    \\By default, deleting the current branch is denied, because the next
    \\'git clone' won't result in any file checked out, causing confusion.
    \\
    \\You can set 'receive.denyDeleteCurrent' configuration variable to
    \\'warn' or 'ignore' in the remote repository to allow deleting the
    \\current branch, with or without a warning message.
    \\
    \\To squelch this message, you can set it to 'refuse'.
;

/// git's `update` when a ref cannot be staged at all.
fn stageError(err: refs_mod.TransactionError) Self.Error!?[]const u8 {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.Canceled => error.Canceled,
        else => "failed to update ref",
    };
}

fn writeError(err: (pkt_line.WriteError || Self.Error)) Error {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.Canceled => error.Canceled,
        error.PacketTooLong, error.WriteFailed => error.WriteFailed,
        else => |e| @errorCast(e),
    };
}

/// Refuse a repository that has a hook a push would run, when the caller
/// gave no permission to run it: a file where `core.hooksPath` or the
/// repository keeps its hooks, or one `hook.<name>.event` declares, found
/// as a server that may run them finds them.
pub fn checkHooks(gpa: Allocator, io: Io, repo: *repo_mod.Repository) Self.Error!void {
    if (try hooks.anyOf(gpa, io, hooksPlace(repo), &.{
        "pre-receive",  "update",           "post-receive",          "post-update",
        "proc-receive", "push-to-checkout", "reference-transaction",
    }) != null) return error.RemoteHooksNotRun;
}

/// The receive hooks run in the git directory, bare or not, as git runs
/// them.
fn hooksPlace(repo: *repo_mod.Repository) hooks.Place {
    return .{
        .config = repo.configuration(),
        .git_dir = .of(repo.gitDirectory()),
        .common_dir = .of(repo.commonDirectory()),
        .work_dir = null,
    };
}

/// A push to `remote`'s own receive-pack, in this process: the request
/// answered whole as it is sent, as over HTTP. The result is the caller's;
/// closing it closes `remote` too.
pub fn connect(gpa: Allocator, io: Io, remote: *local.Remote, options: Options) Self.Error!*Connection {
    var serving = options;
    serving.stateless = true;
    var server: Server = try .init(gpa, io, remote, .v0, serving);
    errdefer server.deinit();
    return in_process.InProcess(Server, toldNothing).create(gpa, io, remote, server);
}

/// receive-pack answers every refusal in its report, so an error of its
/// own is the connection's.
fn toldNothing(_: Self.Error) bool {
    return false;
}

const testremote = @import("../testing/remote.zig");

test "a certificate's nonce is judged as git's check_nonce judges it: by its HMAC and age over HTTP, by itself otherwise" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var repo = try repo_mod.Repository.create(gpa, io, tmp.dir, .{ .default_branch = "main", .bare = true });
    repo.deinit(io);
    const config = try tmp.dir.readFileAlloc(io, "config", gpa, .unlimited);
    defer gpa.free(config);
    const with_seed = try std.mem.concat(gpa, u8, &.{ config, "[receive]\n\tcertNonceSeed = a seed\n\tcertNonceSlop = 10\n" });
    defer gpa.free(with_seed);
    try tmp.dir.writeFile(io, .{ .sub_path = "config", .data = with_seed });
    const path = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(path);
    var remote = try local.Remote.open(gpa, io, path, .{});
    defer remote.deinit(io);
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const who: object.Signature = .{ .name = "t", .email = "t@example.com", .when_secs = 1_700_000_000, .offset_minutes = 0 };
    for ([_]bool{ true, false }) |stateless| {
        var server: Server = try .init(gpa, io, &remote, .v0, .{ .stateless = stateless, .who = who, .programs = null });
        defer server.deinit();
        const ours = server.nonce.?;
        try std.testing.expect(std.mem.startsWith(u8, ours, "1700000000-"));
        const Case = struct { payload: []const u8, status: Server.NonceStatus, slop: i64 = 0, reported: []const u8 };
        const near = try certNonce(arena, .sha1, ".", "a seed", 1_699_999_995);
        const far = try certNonce(arena, .sha1, ".", "a seed", 1_699_999_000);
        const forged = try certNonce(arena, .sha1, ".", "another seed", 1_699_999_995);
        const cases = [_]Case{
            .{ .payload = try arena.print("pusher k 1 +0000\nnonce {s}\n\n", .{ours}), .status = .OK, .reported = ours },
            .{ .payload = "pusher k 1 +0000\n\nnonce 1-2\n", .status = .MISSING, .reported = ours },
            .{ .payload = try arena.print("nonce {s}\n\n", .{near}), .status = if (stateless) .OK else .BAD, .slop = if (stateless) 5 else 0, .reported = if (stateless) near else ours },
            .{ .payload = try arena.print("nonce {s}\n\n", .{far}), .status = if (stateless) .SLOP else .BAD, .slop = if (stateless) 1000 else 0, .reported = ours },
            .{ .payload = try arena.print("nonce {s}\n\n", .{forged}), .status = .BAD, .reported = ours },
            .{ .payload = "nonce 0170-abc\n\n", .status = .BAD, .reported = ours },
            .{ .payload = "nonce 99999999999999999999-abc\n\n", .status = .BAD, .reported = ours },
        };
        for (cases) |case| {
            const got = try server.checkNonce(arena, case.payload);
            try expect.equal(case.status, got.status);
            try expect.equal(case.slop, got.slop);
            try std.testing.expectEqualStrings(case.reported, got.reported);
        }
    }
    // The certificate's push options are the ones sent, in order; an empty
    // certificate says nothing of them.
    try std.testing.expect(certificateOptionsMatch("pusher k\npush-option x\npush-option y\n\npush-option z\n", &.{ "x", "y" }));
    try std.testing.expect(!certificateOptionsMatch("push-option x\n\n", &.{ "x", "y" }));
    try std.testing.expect(!certificateOptionsMatch("push-option y\npush-option x\n\n", &.{ "x", "y" }));
    try std.testing.expect(!certificateOptionsMatch("push-option x\n\n", &.{}));
    try std.testing.expect(certificateOptionsMatch("", &.{"x"}));
}

test "a push certificate's nonce is made as git 2.55's receive-pack makes it, in either object format" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    for ([_][]const u8{ "sha1", "sha256" }) |format| {
        var root = std.testing.tmpDir(.{});
        defer root.cleanup();
        var env = try testremote.environ(gpa);
        defer env.deinit();
        const format_arg = try gpa.print("--object-format={s}", .{format});
        defer gpa.free(format_arg);
        const out = try testremote.gitInputEnv(gpa, io, root.dir, &env, &.{ "init", "-q", "--bare", format_arg, "repo.git" }, "", true);
        gpa.free(out);
        var repo_dir = try root.dir.openDir(io, "repo.git", .{});
        defer repo_dir.close(io);
        const set = try testremote.gitInputEnv(gpa, io, repo_dir, &env, &.{ "config", "receive.certNonceSeed", "a seed" }, "", true);
        gpa.free(set);
        // git keys the nonce with the path it was started on.
        const advertised = try testremote.gitInputEnv(gpa, io, root.dir, &env, &.{ "receive-pack", "--advertise-refs", "repo.git" }, "", true);
        defer gpa.free(advertised);
        const start = (std.mem.find(u8, advertised, "push-cert=") orelse return error.TestUnexpectedResult) + "push-cert=".len;
        const end = std.mem.findAnyPos(u8, advertised, start, " \n").?;
        const theirs = advertised[start..end];
        const dash = std.mem.findScalar(u8, theirs, '-').?;
        const stamp: i64 = @intCast(decimal.strtol(theirs[0..dash], 10, 64).value);
        const ours = try certNonce(gpa, if (std.mem.eql(u8, format, "sha1")) .sha1 else .sha256, "repo.git", "a seed", stamp);
        defer gpa.free(ours);
        try std.testing.expectEqualStrings(theirs, ours);
    }
}

test "a pack's header is read as git's parse_pack_header reads it, and left for the indexer" {
    const Case = struct { bytes: []const u8, refused: ?[]const u8, count: u32 = 0 };
    const cases = [_]Case{
        .{ .bytes = "PACK\x00\x00\x00\x02\x00\x00\x01\x2cmore", .refused = null, .count = 300 },
        .{ .bytes = "PACK\x00\x00\x00\x03\x00\x00\x00\x01", .refused = null, .count = 1 },
        .{ .bytes = "PACK\x00\x00\x00", .refused = "eof before pack header was fully read" },
        .{ .bytes = "KCAP\x00\x00\x00\x02\x00\x00\x00\x01", .refused = "protocol error (pack signature mismatch detected)" },
        .{ .bytes = "PACK\x00\x00\x00\x04\x00\x00\x00\x01", .refused = "protocol error (pack version unsupported)" },
    };
    for (cases) |case| {
        var in: Io.Reader = .fixed(case.bytes);
        switch (try packHeader(&in)) {
            .count => |n| {
                try std.testing.expect(case.refused == null);
                try expect.equal(case.count, n);
                try expect.equal(@as(usize, 0), in.seek);
            },
            .refused => |why| try std.testing.expectEqualStrings(case.refused.?, why),
        }
    }
}

test "fuzz: whatever a client sends is answered or refused" {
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
    var server: Server = try .init(std.testing.allocator, std.testing.io, remote, .v0, .{ .stateless = true, .who = .{ .name = "t", .email = "t@example.com", .when_secs = 0, .offset_minutes = 0 }, .programs = null });
    defer server.deinit();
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

const testgit = @import("../testing/git.zig");
const testing_io = @import("../testing/io.zig");

test "a cancel that lands in looking for a remote's hooks is returned, not taken for no hooks" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    const Look = struct {
        git: *testgit.Repo,
        repo: repo_mod.Repository = undefined,
        pub fn setUp(l: *@This(), _: *shakedown.FaultIo) !void {
            l.repo = try .open(std.testing.allocator, std.testing.io, l.git.dir, .{});
        }
        pub fn run(l: *@This(), task_io: Io) !void {
            try checkHooks(std.testing.allocator, task_io, &l.repo);
        }
        pub fn check(_: *@This(), task_io: Io, result: anyerror!void, injected: ?shakedown.Injected) !void {
            try testing_io.cancelKept(task_io, result, injected);
        }
        pub fn tearDown(l: *@This()) void {
            l.repo.deinit(std.testing.io);
        }
    };
    var look: Look = .{ .git = &git };
    try testing_io.everyCancel(gpa, io, &look);
}

test "a push over a pipe is answered once its pack is in, the client's end still open" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    try git.writeFile(io, "a", "one\n");
    try git.exec(io, &.{ "add", "-A" });
    try git.exec(io, &.{ "commit", "-q", "-m", "one" });
    const head = try git.line(io, &.{ "rev-parse", "HEAD" });
    defer gpa.free(head);
    const sent = try testremote.gitInput(gpa, io, git.dir, &.{ "pack-objects", "--revs", "--stdout", "-q" }, "HEAD\n");
    defer gpa.free(sent);

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var created = try repo_mod.Repository.create(gpa, io, tmp.dir, .{ .default_branch = "main", .bare = true });
    created.deinit(io);
    const path = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(path);
    {
        var remote = try local.Remote.open(gpa, io, path, .{});
        defer remote.deinit(io);
        var server: Server = try .init(gpa, io, &remote, .v0, .{ .who = .{ .name = "t", .email = "t@example.com", .when_secs = 0, .offset_minutes = 0 }, .programs = null });
        defer server.deinit();
        // What the client sent, and then nothing: a read of more would wait
        // for a client that waits for the report, and here it fails.
        const Then = struct {
            rest: []const u8,
            interface: Io.Reader,
            fn stream(r: *Io.Reader, w: *Io.Writer, limit: Io.Limit) Io.Reader.StreamError!usize {
                const t: *@This() = @alignCast(@fieldParentPtr("interface", r)); // installed only on this reader
                if (t.rest.len == 0) return error.ReadFailed;
                const n = try w.write(t.rest[0..limit.minInt(t.rest.len)]);
                t.rest = t.rest[n..];
                return n;
            }
        };
        var request: Io.Writer.Allocating = .init(gpa);
        defer request.deinit();
        try pkt_line.print(&request.writer, "{f} {s} refs/heads/main\x00report-status\n", .{ Oid.zero(.sha1), head });
        try pkt_line.flush(&request.writer);
        try request.writer.writeAll(sent);
        var buffer: [pkt_line.max_line]u8 = undefined;
        var in: Then = .{ .rest = request.written(), .interface = .{ .vtable = &.{ .stream = Then.stream }, .buffer = &buffer, .seek = 0, .end = 0 } };
        var out: Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        try server.serve(&out.writer, &in.interface);
        try std.testing.expect(std.mem.find(u8, out.written(), "unpack ok\n") != null);
        try std.testing.expect(std.mem.find(u8, out.written(), "ok refs/heads/main\n") != null);
    }
    var repo = try repo_mod.Repository.open(gpa, io, tmp.dir, .{});
    defer repo.deinit(io);
    try std.testing.expect(try repo.objectDatabase().exists(io, try Oid.parse(.sha1, head)));
}

/// What a server with `most` for its `max_object_bytes`, allocating with
/// `serving`, answers a push of one object of `bytes`, whose entry
/// begins `head`. The caller frees it.
fn answerToOne(serving: Allocator, head: []const u8, bytes: []const u8, most: aegis.units.Bytes(u64)) ![]u8 {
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
    var request: Io.Writer.Allocating = .init(gpa);
    defer request.deinit();
    try pkt_line.print(&request.writer, "{f} {f} refs/heads/main\x00report-status\n", .{ Oid.zero(.sha1), try Oid.parse(.sha1, "1111111111111111111111111111111111111111") });
    try pkt_line.flush(&request.writer);
    const at = request.written().len;
    try request.writer.writeAll("PACK\x00\x00\x00\x02\x00\x00\x00\x01");
    try request.writer.writeAll(head);
    var deflater = try pack.Deflater.init(gpa);
    defer deflater.deinit(gpa);
    try deflater.deflate(&request.writer, bytes, .fast);
    var hasher: hash.Hasher = .init(.sha1);
    hasher.update(request.written()[at..]);
    try request.writer.writeAll(hasher.final().raw());

    var server: Server = try .init(serving, io, &remote, .v0, .{ .stateless = true, .who = .{ .name = "t", .email = "t@example.com", .when_secs = 0, .offset_minutes = 0 }, .programs = null, .max_object_bytes = most });
    defer server.deinit();
    var fixed: Io.Reader = .fixed(request.written());
    var buffer: [pkt_line.max_line]u8 = undefined;
    var in = fixed.limited(.unlimited, &buffer);
    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try server.serveRequest(&out.writer, &in.interface);
    return out.toOwnedSlice();
}

test "a pushed object takes memory as its bytes arrive, not by the size it states" {
    const gpa = std.testing.allocator;
    var counted: std.testing.FailingAllocator = .init(gpa, .{});
    // A commit that states 1 GiB, and the five bytes it has.
    const answer = try answerToOne(counted.allocator(), "\x90\x80\x80\x80\x20", "short", .literal("2GiB"));
    defer gpa.free(answer);
    try std.testing.expect(std.mem.find(u8, answer, "unpack unpack-objects abnormal exit\n") != null);
    try std.testing.expect(std.mem.find(u8, answer, "ng refs/heads/main unpacker error\n") != null);
    try std.testing.expect(counted.allocated_bytes < 3 * claimed.first_room);
}

test "a push with an object longer than the server holds in memory is refused, and one as long is taken" {
    const gpa = std.testing.allocator;
    // A tree of one file.
    const tree = "100644 a\x00" ++ @as([20]u8, @splat(0x11));
    for ([_]u64{ tree.len, tree.len - 1 }, [_][]const u8{ "unpack ok\n", "unpack unpack-objects abnormal exit\n" }) |most, unpacked| {
        const answer = try answerToOne(gpa, "\xad\x01", tree, .fromRaw(most));
        defer gpa.free(answer);
        try std.testing.expect(std.mem.find(u8, answer, unpacked) != null);
    }
}

test "a read that fails where the pack is is returned for its reader's owner, not refused as a short pack" {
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
    var server: Server = try .init(gpa, io, &remote, .v0, .{ .stateless = true, .who = .{ .name = "t", .email = "t@example.com", .when_secs = 0, .offset_minutes = 0 }, .programs = null });
    defer server.deinit();
    // A command that needs a pack, then a read that fails: a cancel, say,
    // whose cause the reader's owner keeps.
    const Then = struct {
        rest: []const u8,
        interface: Io.Reader,
        fn stream(r: *Io.Reader, w: *Io.Writer, limit: Io.Limit) Io.Reader.StreamError!usize {
            const t: *@This() = @alignCast(@fieldParentPtr("interface", r)); // installed only on this reader
            if (t.rest.len == 0) return error.ReadFailed;
            const n = try w.write(t.rest[0..limit.minInt(t.rest.len)]);
            t.rest = t.rest[n..];
            return n;
        }
    };
    var commands: Io.Writer.Allocating = .init(gpa);
    defer commands.deinit();
    try pkt_line.print(&commands.writer, "{f} {f} refs/heads/main\x00report-status\n", .{ Oid.zero(.sha1), try Oid.parse(.sha1, "1111111111111111111111111111111111111111") });
    try pkt_line.flush(&commands.writer);
    const before_pack = commands.written().len;
    // One blob of three bytes, whose deflated bytes begin.
    try commands.writer.writeAll("PACK\x00\x00\x00\x02\x00\x00\x00\x01" ++ "\x33\x78\x9c");
    // Before the header, in it, after it and in the first object.
    for ([_]usize{ 0, 4, 12, 13, 15 }) |came| {
        var buffer: [pkt_line.max_line]u8 = undefined;
        var in: Then = .{ .rest = commands.written()[0 .. before_pack + came], .interface = .{ .vtable = &.{ .stream = Then.stream }, .buffer = &buffer, .seek = 0, .end = 0 } };
        var out: Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        try expect.failure(error.ReadFailed, server.serveRequest(&out.writer, &in.interface));
        try std.testing.expectEqualStrings("", out.written());
    }
}
