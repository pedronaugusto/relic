//! Remote helpers: `git-remote-<name>`, found on `PATH` and run as git runs
//! one, for a remote relic does not reach itself.
//!
//! A URL names a helper as git's `transport_get` decides it — a
//! `<helper>::<address>`, a `<scheme>://` URL whose scheme relic does not
//! speak, or `remote.<name>.vcs` — and `protocol.<name>.allow` says whether
//! it may run (`policy.zig`; `ext` never does by default). The helper is started with the
//! remote and the address, `GIT_DIR` set to the repository's, and asked its
//! capabilities; its options are set as git sets them. Then:
//!
//! - `connect` hands the helper's standard input and output to the git
//!   protocol, and from there it is a conversation like an ssh one;
//! - `list` (or `list for-push`) gives the refs, `@<target>` for a symbolic
//!   one, `?` for a value the helper cannot know, `:object-format`;
//! - `fetch` has the helper write the objects into the repository itself,
//!   and `import` has it write a fast-import stream, read here as git's
//!   `fast-import` reads it (`fast_import`), with `bidi-import` answered on
//!   its input; what the refs came to is read from the helper's private
//!   refs, by its `refspec` capability;
//! - `push` sends `push <src>:<dst>` lines, and `export` writes a
//!   fast-export stream (`fast_export`) with the helper's marks; the helper's
//!   `ok` and `error` lines are the report, and the private refs follow
//!   what was pushed unless `no-private-update` says not to.
//!
//! `stateless-connect` and `get` are not used: a helper offering nothing
//! else cannot fetch here, `error.HelperCannotFetch`.

const ErrorNamespace = @This();
const Self = @This();

const std = @import("std");
const aegis = @import("aegis");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const fs = @import("../fs/fs.zig");
const hash = @import("../hash/hash.zig");
const object = @import("../object/object.zig");
const repo_mod = @import("../repo/repo.zig");
const hooks_mod = @import("../hooks.zig");
const program = @import("../process.zig").program;
const c_quote = @import("../text.zig").c_quote;
const percent = @import("../text.zig").percent;
const fast_import = @import("../fast/importer.zig");
const fast_export = @import("../fast/exporter.zig");
const connection = @import("../wire.zig").connection;
const protocol = @import("../wire.zig").protocol;
const refspec_mod = @import("../wire.zig").refspec;
const send_pack = @import("../wire.zig").send_pack;
const fetch_pack = @import("../wire.zig").fetch_pack;
const url_mod = @import("../wire.zig").url;
const warning = @import("../report.zig").warning;

const Oid = hash.Oid;
const Repository = repo_mod.Repository;
const Connection = connection.Connection;
const Refspec = refspec_mod.Refspec;

/// Errors from a conversation with a remote helper.
pub const Error = error{
    /// No `git-remote-<name>` on `PATH`: git's "unable to find remote
    /// helper".
    HelperNotFound,
    /// The helper ended the conversation before its answer was over: git's
    /// "remote helper aborted session". `Connection.message` holds the last
    /// of what it wrote on its standard error.
    HelperAborted,
    /// A line the protocol does not allow where it came: a ref list line
    /// with no name, a push answer that is neither `ok` nor `error`, a
    /// `connect` answer that is neither empty nor `fallback`.
    HelperProtocolError,
    /// A capability marked `*`, mandatory, that this does not know.
    UnknownMandatoryCapability,
    /// The helper has no way to fetch: no `connect`, `fetch` or `import`.
    HelperCannotFetch,
    /// The helper has no way to push: no `connect`, `push` or `export`.
    HelperCannotPush,
    /// An `export` helper with no `refspec` capability: git's "remote-helper
    /// doesn't support push; refspec needed".
    RefspecNeeded,
    /// An option the operation cannot go without, refused by the helper:
    /// `atomic`, `push-option`, a depth or a filter.
    HelperOptionUnsupported,
    /// `:object-format` names a hash this does not have.
    UnsupportedObjectFormat,
    /// `list` marked a ref `unchanged` that this repository does not have:
    /// git's "could not read ref".
    UnchangedRefMissing,
    /// A ref an import should have written is not there: git's "could not
    /// read ref".
    ImportedRefMissing,
    /// The import left a ref as it was, as git's fast-import does when the
    /// new value would lose commits: git's "error while running
    /// fast-import".
    ImportRejected,
    /// `fetch`, `import`, `push` and `export` work on a repository, and
    /// none was given.
    RepositoryNeeded,
} || connection.Error || program.Error || fast_import.Error || fast_export.Error;

/// Which helper a remote is reached through, and what it is handed.
pub const Spec = struct {
    /// `git-remote-<name>` is the program.
    name: []const u8,
    /// The first argument: the configured remote's name, or the URL as
    /// given.
    remote: []const u8,
    /// The second argument: the address.
    address: ?[]const u8,

    /// The helper git runs for `url`: `remote.<name>.vcs` when `vcs` is
    /// given, else the one the URL names; `null` for a URL relic reaches
    /// itself.
    pub fn of(url: []const u8, remote_name: ?[]const u8, vcs: ?[]const u8) ?Spec {
        if (vcs) |name| return .{ .name = name, .remote = remote_name orelse url, .address = if (url.len == 0) null else url };
        const named = url_mod.helperOf(url) orelse return null;
        return .{ .name = named.name, .remote = remote_name orelse url, .address = named.address };
    }
};

/// What a helper said it can do.
pub const Capabilities = struct {
    fetch: bool = false,
    import: bool = false,
    bidi_import: bool = false,
    @"export": bool = false,
    option: bool = false,
    push: bool = false,
    connect: bool = false,
    stateless_connect: bool = false,
    signed_tags: bool = false,
    check_connectivity: bool = false,
    no_private_update: bool = false,
    object_format: bool = false,
};

/// How a helper is started.
pub const OpenOptions = struct {
    programs: program.Programs,
    /// The repository's git directory, the helper's `GIT_DIR`.
    git_dir: ?[]const u8 = null,
    /// `option progress`.
    progress: bool = false,
    /// `option verbosity`: git's `-v` count and one.
    verbosity: u8 = 1,
    /// The repository's object format, SHA-1 outside one: what the
    /// helper's `refspec` capabilities' object names are read for.
    object_format: hash.Kind = .sha1,
    /// Where what git warns of in the helper's answers goes.
    warnings: ?*warning.Warnings = null,
    /// Where what the helper says of a failure is kept past its end, one
    /// met while it starts included.
    message: ?*connection.Message = null,
};

/// One ref to fetch, by the name the helper listed it under.
pub const Want = struct {
    name: []const u8,
    oid: Oid,
};

/// How a fetch through a helper runs.
pub const FetchOptions = struct {
    repo: ?*Repository = null,
    /// Who the import's ref logs name.
    who: ?object.Signature = null,
    /// `fast.importer.Options.hooks`, for an import.
    hooks: ?*hooks_mod.Runner,
    /// `option cloning`: the repository is new.
    cloning: bool = false,
    /// `option followtags`.
    follow_tags: bool = false,
    deepen: ?fetch_pack.Deepen = null,
    /// `option filter`.
    filter: ?[]const u8 = null,
};

/// One ref to push.
pub const PushCommand = struct {
    /// The local ref pushed, or `null` for an object name or a deletion.
    src: ?[]const u8,
    /// The remote ref.
    dst: []const u8,
    /// Its value on the remote before, zero where it had none.
    old: Oid,
    /// The value pushed, zero to delete it.
    new: Oid,
    /// `+`: update it whether or not the new value descends from the old.
    force: bool = false,
    /// What a lease expects the remote to hold when the helper gets there,
    /// zero for no ref: `option cas`, for a helper that knows it.
    expected: ?Oid = null,
};

/// How a push through a helper runs.
pub const PushOptions = struct {
    repo: ?*Repository = null,
    who: ?object.Signature = null,
    /// Told by `reference-transaction` of each private ref moved, in a
    /// transaction of its own, or `null` for no hook.
    hooks: ?*hooks_mod.Runner,
    atomic: bool = false,
    push_options: []const []const u8 = &.{},
    /// Whether the helper signs the push: `option pushcert`.
    push_cert: send_pack.PushCert = .never,
};

/// A helper, running.
pub const Helper = struct {
    pub const Error = ErrorNamespace.Error;

    gpa: Allocator,
    io: Io,
    arena_state: std.heap.ArenaAllocator,
    name: []const u8,
    /// The helper's standard input and output, and its process; `null`
    /// once a `connect` has handed them on.
    conn: ?*Connection,
    caps: Capabilities = .{},
    /// The object format the helper's refspecs are read for.
    object_format: hash.Kind,
    refspecs: std.ArrayList(Refspec) = .empty,
    import_marks: ?[]const u8 = null,
    export_marks: ?[]const u8 = null,
    /// The hash the helper's object names are written with.
    kind: hash.Kind = .sha1,
    /// The refs `list` gave last, the helper's own copy.
    listed: []const protocol.RemoteRef = &.{},
    /// Where each name is in `listed`.
    listed_at: Names,
    /// How many names the look-ups by name have compared.
    compared: usize = 0,
    /// Refs `list` marked `unchanged`, which are not fetched again.
    unchanged: std.StringHashMapUnmanaged(void) = .empty,
    /// What an import brought each ref to.
    fetched: std.StringHashMapUnmanaged(Oid) = .empty,
    /// The `.keep` files a `fetch` named, removed at the end.
    locks: std.ArrayList([]const u8) = .empty,
    line: Io.Writer.Allocating,
    warnings: ?*warning.Warnings = null,

    /// Start the helper `spec` names and read its capabilities.
    pub fn open(gpa: Allocator, io: Io, spec: Spec, options: OpenOptions) Self.Error!*Helper {
        const h = try gpa.create(Helper);
        errdefer gpa.destroy(h);
        h.* = .{ .gpa = gpa, .io = io, .arena_state = .init(gpa), .name = "", .conn = null, .line = .init(gpa), .object_format = options.object_format, .warnings = options.warnings, .listed_at = .{ .compared = &h.compared } };
        errdefer {
            h.refspecs.deinit(gpa);
            h.line.deinit();
            h.arena_state.deinit();
        }
        const arena = h.arena_state.allocator();
        h.name = try arena.dupe(u8, spec.name);
        const program_name = try arena.print("git-remote-{s}", .{spec.name});
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.appendSlice(arena, &.{ program_name, spec.remote });
        if (spec.address) |a| try argv.append(arena, a);
        var set: std.ArrayList(program.Var) = .empty;
        if (options.git_dir) |dir| try set.append(arena, .{ .name = "GIT_DIR", .value = dir });
        h.conn = connection.Process.start(gpa, io, options.programs, .{
            .argv = argv.items,
            .set = set.items,
            .stderr = .capture,
        }) catch |err| switch (err) {
            error.FileNotFound => return error.HelperNotFound,
            else => |e| return e,
        };
        errdefer h.conn.?.deinit(io);
        h.conn.?.message_to = options.message;
        try h.capabilities();
        if (h.caps.option) {
            _ = try h.option("progress", if (options.progress) "true" else "false", .raw);
            var buf: [4]u8 = undefined;
            _ = try h.option("verbosity", std.mem.print(&buf, "{d}", .{options.verbosity}) catch aegis.assert.never("a u8 is at most three digits"), .raw);
        }
        return h;
    }

    /// The farewell line; a failed write is settled through the request's
    /// end, so a cancel comes back as `Canceled`.
    fn sayGoodbye(conn: *connection.Connection) !void {
        const end = try conn.requestEnd();
        const w = end.writer();
        w.writeByte('\n') catch |err| return end.settle(err);
        w.flush() catch |err| return end.settle(err);
    }

    /// End the conversation: a blank line, as git's disconnect writes it,
    /// and the helper waited for.
    pub fn deinit(h: *Helper, io: Io) void {
        if (h.conn) |conn| {
            // The blank line is a courtesy; the helper is waited for whether
            // or not it heard it. A cancel is put back for the caller.
            sayGoodbye(conn) catch |err| switch (err) {
                error.Canceled => io.recancel(),
                else => {},
            };
            conn.deinit(io);
        }
        // A lock file that cannot be removed is stale, and the next run that
        // needs it says so.
        for (h.locks.items) |path| fs.removeLeftover(io, Io.Dir.cwd(), path);
        h.locks.deinit(h.gpa);
        h.listed_at.deinit(h.gpa);
        h.unchanged.deinit(h.gpa);
        h.fetched.deinit(h.gpa);
        h.refspecs.deinit(h.gpa);
        h.line.deinit();
        h.arena_state.deinit();
        h.gpa.destroy(h);
    }

    /// Give the conversation to whoever speaks the git protocol over it
    /// after a `connect`, and release the rest.
    pub fn takeOver(h: *Helper, io: Io) *Connection {
        const conn = h.conn.?;
        h.conn = null;
        h.deinit(io);
        return conn;
    }

    //=================================================================
    // Lines
    //=================================================================

    fn send(h: *Helper, text: []const u8) ErrorNamespace.Error!void {
        const conn = h.conn.?;
        const w = try conn.request();
        w.writeAll(text) catch return conn.failure();
        w.flush() catch return conn.failure();
    }

    /// The helper's next line as git's `recvline` reads it: without its
    /// newline and one carriage return before it, a last line with no
    /// newline as it stands, and as a C string, to its first NUL. At the
    /// end of its output, `error.HelperAborted`, with what it said as the
    /// message.
    fn readLine(h: *Helper) ErrorNamespace.Error![]const u8 {
        const conn = h.conn.?;
        const r = try conn.advertisement();
        h.line.clearRetainingCapacity();
        _ = r.streamDelimiterEnding(&h.line.writer, '\n') catch |err| switch (err) {
            error.WriteFailed => return error.OutOfMemory,
            error.ReadFailed => return conn.failure(),
        };
        var line = h.line.written();
        if (r.bufferedLen() == 0) {
            if (line.len == 0) return h.aborted();
        } else {
            r.toss(1);
            if (line.len != 0 and line[line.len - 1] == '\r') line = line[0 .. line.len - 1];
        }
        return line[0 .. std.mem.findScalar(u8, line, 0) orelse line.len];
    }

    /// Keep what git would print as `warning:`.
    fn warn(h: *Helper, comptime format: []const u8, args: anytype) Allocator.Error!void {
        if (h.warnings == null) return;
        var buf: Io.Writer.Allocating = .init(h.gpa);
        defer buf.deinit();
        buf.writer.print(format, args) catch return error.OutOfMemory;
        try warning.note(h.warnings, .{ .remote_helper = buf.written() });
    }

    fn aborted(h: *Helper) ErrorNamespace.Error {
        const conn = h.conn.?;
        const ended = connection.Process.diagnose(conn, h.io) catch return error.Canceled;
        const said = std.mem.trim(u8, ended.stderr, " \t\r\n");
        if (said.len != 0) conn.setMessage(said[if (std.mem.findScalarLast(u8, said, '\n')) |nl| nl + 1 else 0..]);
        return error.HelperAborted;
    }

    fn capabilities(h: *Helper) ErrorNamespace.Error!void {
        const arena = h.arena_state.allocator();
        try h.send("capabilities\n");
        while (true) {
            const line = try h.readLine();
            if (line.len == 0) break;
            const mandatory = line[0] == '*';
            const cap = if (mandatory) line[1..] else line;
            if (std.mem.eql(u8, cap, "fetch")) {
                h.caps.fetch = true;
            } else if (std.mem.eql(u8, cap, "option")) {
                h.caps.option = true;
            } else if (std.mem.eql(u8, cap, "push")) {
                h.caps.push = true;
            } else if (std.mem.eql(u8, cap, "import")) {
                h.caps.import = true;
            } else if (std.mem.eql(u8, cap, "bidi-import")) {
                h.caps.bidi_import = true;
            } else if (std.mem.eql(u8, cap, "export")) {
                h.caps.@"export" = true;
            } else if (std.mem.eql(u8, cap, "check-connectivity")) {
                h.caps.check_connectivity = true;
            } else if (std.mem.startsWith(u8, cap, "refspec ")) {
                const text = try arena.dupe(u8, cap["refspec ".len..]);
                try h.refspecs.append(h.gpa, Refspec.parse(text, .fetch, h.object_format) catch return error.HelperProtocolError);
            } else if (std.mem.eql(u8, cap, "connect")) {
                h.caps.connect = true;
            } else if (std.mem.eql(u8, cap, "stateless-connect")) {
                h.caps.stateless_connect = true;
            } else if (std.mem.eql(u8, cap, "signed-tags")) {
                h.caps.signed_tags = true;
            } else if (std.mem.startsWith(u8, cap, "export-marks ")) {
                h.export_marks = try arena.dupe(u8, cap["export-marks ".len..]);
            } else if (std.mem.startsWith(u8, cap, "import-marks ")) {
                h.import_marks = try arena.dupe(u8, cap["import-marks ".len..]);
            } else if (std.mem.startsWith(u8, cap, "no-private-update")) {
                h.caps.no_private_update = true;
            } else if (std.mem.startsWith(u8, cap, "object-format")) {
                h.caps.object_format = true;
            } else if (mandatory) return error.UnknownMandatoryCapability;
        }
        if (h.refspecs.items.len == 0 and (h.caps.import or h.caps.bidi_import or h.caps.@"export")) {
            try h.warn("this remote helper should implement refspec capability", .{});
        }
    }

    /// How `option` writes its value: as given, or as a C-quoted string.
    pub const OptionValue = enum { raw, quoted };
    /// What the helper said to an `option`.
    pub const Answer = enum { ok, unsupported, refused };

    /// `option <name> <value>`, and the helper's answer. A helper without
    /// the `option` capability is not asked.
    pub fn option(h: *Helper, name: []const u8, value: []const u8, form: OptionValue) Self.Error!Answer {
        if (!h.caps.option) return .unsupported;
        var buf: Io.Writer.Allocating = .init(h.gpa);
        defer buf.deinit();
        buf.writer.print("option {s} ", .{name}) catch return error.OutOfMemory;
        switch (form) {
            .raw => buf.writer.writeAll(value) catch return error.OutOfMemory,
            .quoted => c_quote.write(&buf.writer, value, true) catch return error.OutOfMemory,
        }
        buf.writer.writeByte('\n') catch return error.OutOfMemory;
        try h.send(buf.written());
        const answer = try h.readLine();
        if (std.mem.eql(u8, answer, "ok")) return .ok;
        if (std.mem.startsWith(u8, answer, "error")) return .refused;
        if (!std.mem.eql(u8, answer, "unsupported")) try h.warn("{s} unexpectedly said: '{s}'", .{ h.name, answer });
        return .unsupported;
    }

    fn requireOption(h: *Helper, name: []const u8, value: []const u8, form: OptionValue) ErrorNamespace.Error!void {
        if (try h.option(name, value, form) != .ok) return error.HelperOptionUnsupported;
    }

    //=================================================================
    // The commands
    //=================================================================

    /// `connect git-upload-pack` or `git-receive-pack`, when the helper
    /// can: whether the conversation is now the service's. `servpath`
    /// carries a service program other than git's.
    pub fn connect(h: *Helper, service: connection.Service, service_program: ?[]const u8) Self.Error!bool {
        if (!h.caps.connect) return false;
        if (service_program) |p| if (!std.mem.eql(u8, p, service.name())) {
            // Fire and forget, as git sets it: a refusal is only a warning.
            switch (try h.option("servpath", p, .quoted)) {
                .ok => {},
                .unsupported => try h.warn("setting remote service path not supported by protocol", .{}),
                .refused => try h.warn("invalid remote service path", .{}),
            }
        };
        var buf: [64]u8 = undefined;
        try h.send(std.mem.print(&buf, "connect {s}\n", .{service.name()}) catch aegis.assert.never("the longer service name, git-receive-pack, makes 25 bytes"));
        const answer = try h.readLine();
        if (answer.len == 0) return true;
        if (std.mem.eql(u8, answer, "fallback")) return false;
        return error.HelperProtocolError;
    }

    /// `list`, or `list for-push` for a push to a helper that pushes: the
    /// refs, a symbolic one given its target's value. `repo` is read for
    /// a ref the helper says is `unchanged`. The list is the caller's.
    pub const ListOptions = struct { for_push: bool = false };

    pub fn list(h: *Helper, gpa: Allocator, repo: ?*Repository, options: ListOptions) Self.Error!protocol.RefList {
        if (h.caps.object_format) _ = try h.option("object-format", "true", .raw);
        try h.send(if (h.caps.push and options.for_push) "list for-push\n" else "list\n");
        var out: protocol.RefList = .{ .arena = .init(gpa), .refs = &.{} };
        errdefer out.arena.deinit();
        const a = out.arena.allocator();
        var refs: std.ArrayList(protocol.RemoteRef) = .empty;
        h.unchanged.clearRetainingCapacity();
        while (true) {
            const line = try h.readLine();
            if (line.len == 0) break;
            if (line[0] == ':') {
                if (std.mem.startsWith(u8, line, ":object-format ")) {
                    h.kind = hash.Kind.parse(line[":object-format ".len..]) catch return error.UnsupportedObjectFormat;
                }
                continue;
            }
            const eov = std.mem.findScalar(u8, line, ' ') orelse return error.HelperProtocolError;
            const rest = line[eov + 1 ..];
            const eon = std.mem.findScalar(u8, rest, ' ');
            const name = try a.dupe(u8, rest[0 .. eon orelse rest.len]);
            const value = line[0..eov];
            var ref: protocol.RemoteRef = .{ .name = name, .oid = Oid.zero(h.kind) };
            if (value.len > 0 and value[0] == '@') {
                ref.symref_target = try a.dupe(u8, value[1..]);
            } else if (value.len == 0 or value[0] != '?') {
                // git's `get_oid_hex_algop`, whose failure it passes over,
                // keeping the bytes it read before it.
                ref.oid = oidAsRead(h.kind, value);
            }
            if (eon) |e| if (hasAttribute(rest[e + 1 ..], "unchanged")) {
                try h.unchanged.put(h.gpa, try h.arena_state.allocator().dupe(u8, name), {});
                if (repo) |r| {
                    const resolved = try r.refStore().resolve(gpa, h.io, name) orelse return error.UnchangedRefMissing;
                    gpa.free(resolved.name);
                    ref.oid = resolved.oid;
                }
            };
            try refs.append(a, ref);
        }
        const given = try refs.toOwnedSlice(a);
        out.refs = given;
        const kept = try h.arena_state.allocator().alloc(protocol.RemoteRef, given.len);
        for (given, kept) |ref, *k| {
            k.* = ref;
            k.name = try h.arena_state.allocator().dupe(u8, ref.name);
            if (ref.symref_target) |t| k.symref_target = try h.arena_state.allocator().dupe(u8, t);
        }
        h.listed_at.clear();
        h.listed = kept;
        for (kept, 0..) |ref, i| _ = try h.listed_at.add(h.gpa, ref.name, i);
        // A symbolic ref has its target's value.
        for (given, kept) |*ref, *k| {
            const target = ref.symref_target orelse continue;
            ref.oid = given[h.listed_at.find(target) orelse continue].oid;
            k.oid = ref.oid;
        }
        return out;
    }

    /// Bring `wants` into the repository, through the helper's `fetch` or,
    /// failing that, its `import`.
    pub fn fetch(h: *Helper, wants_in: []const Want, options: FetchOptions) Self.Error!void {
        // A symbolic ref is asked for as its target, once, as git asks.
        var wants: std.ArrayList(Want) = .empty;
        defer wants.deinit(h.gpa);
        var aliases: std.ArrayList([2][]const u8) = .empty;
        defer aliases.deinit(h.gpa);
        var asked: Names = .{ .compared = &h.compared };
        defer asked.deinit(h.gpa);
        for (wants_in) |w| {
            if (h.unchanged.contains(w.name)) continue;
            var name = w.name;
            if (h.listed_at.find(w.name)) |i| if (h.listed[i].symref_target) |target| {
                name = target;
            };
            if (name.ptr != w.name.ptr) try aliases.append(h.gpa, .{ try h.arena_state.allocator().dupe(u8, w.name), name });
            if (try asked.add(h.gpa, name, wants.items.len)) try wants.append(h.gpa, .{ .name = name, .oid = w.oid });
        }
        // Room for every want the fetch records and every alias first, so
        // recording the aliases after the fetch, however it ends, cannot fail.
        try h.fetched.ensureUnusedCapacity(h.gpa, @intCast(aliases.items.len + wants.items.len));
        defer for (aliases.items) |pair| if (h.fetched.get(pair[1])) |oid| h.fetched.putAssumeCapacity(pair[0], oid);
        if (wants.items.len == 0) return;
        if (!h.caps.fetch and !h.caps.import) return error.HelperCannotFetch;
        if (options.cloning) _ = try h.option("cloning", "true", .raw);
        if (options.follow_tags) _ = try h.option("followtags", "true", .raw);
        if (options.filter) |spec| try h.requireOption("filter", spec, .quoted);
        if (options.deepen) |d| {
            var buf: [24]u8 = undefined;
            if (d.depth) |depth| try h.requireOption("depth", std.mem.print(&buf, "{d}", .{depth}) catch aegis.assert.never("a u32 depth is at most ten digits"), .quoted);
            if (d.since) |since| try h.requireOption("deepen-since", std.mem.print(&buf, "{d}", .{since}) catch aegis.assert.never("an i64 time is at most 20 characters with its sign"), .quoted);
            for (d.not) |n| try h.requireOption("deepen-not", n, .quoted);
            if (d.relative) try h.requireOption("deepen-relative", "true", .raw);
        }
        const repo = options.repo orelse return error.RepositoryNeeded;
        if (h.caps.fetch) return h.fetchWithFetch(repo, wants.items);
        return h.fetchWithImport(repo, wants.items, options.who orelse return error.RepositoryNeeded, options.hooks);
    }

    fn fetchWithFetch(h: *Helper, repo: *Repository, wants: []const Want) ErrorNamespace.Error!void {
        var buf: Io.Writer.Allocating = .init(h.gpa);
        defer buf.deinit();
        for (wants) |w| buf.writer.print("fetch {f} {s}\n", .{ w.oid, w.name }) catch return error.OutOfMemory;
        buf.writer.writeByte('\n') catch return error.OutOfMemory;
        try h.send(buf.written());
        while (true) {
            const line = try h.readLine();
            if (line.len == 0) break;
            if (std.mem.startsWith(u8, line, "lock ")) {
                try h.locks.append(h.gpa, try h.arena_state.allocator().dupe(u8, line["lock ".len..]));
            }
            // `connectivity-ok`, and anything else, is a word for git's
            // own checks; this repository's are its own.
        }
        try repo.objectDatabase().refresh(h.io);
    }

    fn fetchWithImport(h: *Helper, repo: *Repository, wants: []const Want, who: object.Signature, runner: ?*hooks_mod.Runner) ErrorNamespace.Error!void {
        const conn = h.conn.?;
        var buf: Io.Writer.Allocating = .init(h.gpa);
        defer buf.deinit();
        for (wants) |w| buf.writer.print("import {s}\n", .{w.name}) catch return error.OutOfMemory;
        buf.writer.writeByte('\n') catch return error.OutOfMemory;
        try h.send(buf.written());
        var report = fast_import.import(h.gpa, h.io, repo, try conn.advertisement(), .{
            .who = who,
            .hooks = runner,
            .allow_unsafe_features = true,
            .responses = if (h.caps.bidi_import) try conn.request() else null,
        }) catch |err| switch (err) {
            error.ReadFailed => return conn.failure(),
            else => |e| return e,
        };
        defer report.deinit();
        if (report.rejected.len != 0) return error.ImportRejected;
        // What each ref came to is in the helper's private namespace.
        for (wants) |w| {
            const private = try h.privateName(w.name) orelse continue;
            defer h.gpa.free(private);
            const resolved = try repo.refStore().resolve(h.gpa, h.io, private) orelse return error.ImportedRefMissing;
            h.gpa.free(resolved.name);
            try h.fetched.put(h.gpa, try h.arena_state.allocator().dupe(u8, w.name), resolved.oid);
        }
    }

    /// The private ref the helper's refspecs keep `name` in; with none,
    /// `name` itself, as git's implied `*:*`. The name is the caller's.
    fn privateName(h: *Helper, name: []const u8) Allocator.Error!?[]u8 {
        if (h.refspecs.items.len == 0) {
            const copy = try h.gpa.dupe(u8, name);
            return copy;
        }
        for (h.refspecs.items) |spec| {
            if (try spec.mapSource(h.gpa, name)) |mapped| return mapped;
        }
        return null;
    }

    /// Push `commands` through the helper's `push` or, failing that, its
    /// `export`, and its report. A private ref that cannot follow what the
    /// remote took is a warning: the push is done.
    pub fn push(h: *Helper, gpa: Allocator, commands: []const PushCommand, options: PushOptions) Self.Error!send_pack.Report {
        if (!h.caps.push and !h.caps.@"export") return error.HelperCannotPush;
        const repo = options.repo orelse return error.RepositoryNeeded;
        var report = if (h.caps.push)
            try h.pushWithPush(gpa, commands, options)
        else
            try h.pushWithExport(gpa, repo, commands, options);
        errdefer report.deinit();
        try h.updatePrivate(repo, commands, &report, options);
        return report;
    }

    fn commonPushOptions(h: *Helper, options: PushOptions) ErrorNamespace.Error!void {
        switch (options.push_cert) {
            .never => {},
            .always => try h.requireOption("pushcert", "true", .raw),
            .if_asked => try h.requireOption("pushcert", "if-asked", .raw),
        }
        if (options.atomic) try h.requireOption("atomic", "true", .raw);
        for (options.push_options) |o| try h.requireOption("push-option", o, .quoted);
    }

    fn pushWithPush(h: *Helper, gpa: Allocator, commands: []const PushCommand, options: PushOptions) ErrorNamespace.Error!send_pack.Report {
        var buf: Io.Writer.Allocating = .init(h.gpa);
        defer buf.deinit();
        const w = &buf.writer;
        for (commands) |c| {
            w.writeAll("push ") catch return error.OutOfMemory;
            if (!c.new.isZero()) {
                if (c.force) w.writeByte('+') catch return error.OutOfMemory;
                if (c.src) |src| w.writeAll(src) catch return error.OutOfMemory else w.print("{f}", .{c.new}) catch return error.OutOfMemory;
            }
            w.print(":{s}\n", .{c.dst}) catch return error.OutOfMemory;
        }
        if (buf.written().len == 0) return .{ .arena = .init(gpa), .unpack_ok = true, .unpack_message = null, .refs = &.{} };
        // As in git, whatever the answer: the lease held when the refs were
        // listed, and a helper that knows no `cas` can promise no more.
        for (commands) |c| {
            const expected = c.expected orelse continue;
            const value = try h.gpa.print("{s}:{f}", .{ c.dst, expected });
            defer h.gpa.free(value);
            _ = try h.option("cas", value, .raw);
        }
        try h.commonPushOptions(options);
        w.writeByte('\n') catch return error.OutOfMemory;
        try h.send(buf.written());
        return h.readStatus(gpa, commands);
    }

    fn pushWithExport(h: *Helper, gpa: Allocator, repo: *Repository, commands: []const PushCommand, options: PushOptions) ErrorNamespace.Error!send_pack.Report {
        if (h.refspecs.items.len == 0) return error.RefspecNeeded;
        try h.commonPushOptions(options);
        for (commands) |c| if (c.force) {
            _ = try h.option("force", "true", .raw);
            break;
        };
        try h.send("export\n");

        const arena = h.arena_state.allocator();
        // What the helper has is what its private refs hold: those, for
        // every ref it listed and every ref pushed, are left out.
        var exclude: std.ArrayList(Oid) = .empty;
        defer exclude.deinit(h.gpa);
        var names: std.ArrayList([]const u8) = .empty;
        defer names.deinit(h.gpa);
        for (h.listed) |r| try names.append(h.gpa, r.name);
        for (commands) |c| try names.append(h.gpa, c.dst);
        for (names.items) |name| {
            const private = try h.privateName(name) orelse continue;
            defer h.gpa.free(private);
            const resolved = try repo.refStore().resolve(h.gpa, h.io, private) orelse continue;
            h.gpa.free(resolved.name);
            try exclude.append(h.gpa, resolved.oid);
        }
        var tips: std.ArrayList(fast_export.Tip) = .empty;
        defer tips.deinit(h.gpa);
        var deletions: std.ArrayList([]const u8) = .empty;
        defer deletions.deinit(h.gpa);
        for (commands) |c| {
            if (c.new.isZero()) {
                try deletions.append(h.gpa, try arena.print(":{s}", .{c.dst}));
            } else try tips.append(h.gpa, .{ .name = c.dst, .oid = c.new });
        }
        const conn = h.conn.?;
        const w = try conn.request();
        const export_tmp = if (h.export_marks) |m| try arena.print("{s}.tmp", .{m}) else null;
        fast_export.write(h.gpa, h.io, w, repo, .{
            .tips = tips.items,
            .exclude = exclude.items,
            .use_done_feature = true,
            .signed_tags = if (h.caps.signed_tags) .verbatim else .strip,
            .refspecs = deletions.items,
            .import_marks = h.import_marks,
            .export_marks = export_tmp,
        }) catch |err| switch (err) {
            error.WriteFailed => return conn.failure(),
            else => |e| return e,
        };
        w.flush() catch return conn.failure();
        var report = try h.readStatus(gpa, commands);
        errdefer report.deinit();
        // The marks are an optimisation for the next push, as git's are:
        // kept when they can be, and the push stands either way, a cancel
        // put back for the caller's next cancelation point.
        if (export_tmp) |tmp| Io.Dir.rename(Io.Dir.cwd(), tmp, Io.Dir.cwd(), h.export_marks.?, h.io) catch |err| switch (err) {
            error.Canceled => h.io.recancel(),
            else => {},
        };
        return report;
    }

    /// The `ok <ref>` and `error <ref> <why>` lines up to a blank one, as
    /// git's `push_update_ref_status` reads them: a reason git knows is the
    /// state it names (`up to date`, `non-fast forward`, `no match` …,
    /// `forced update` a forced `ok`), any other one the message; `option`
    /// lines after an `ok` say what each update was; a ref nobody pushed
    /// or listed is warned of and passed over, and a ref pushed and not
    /// reported is `no match`, as git reports it.
    fn readStatus(h: *Helper, gpa: Allocator, commands: []const PushCommand) ErrorNamespace.Error!send_pack.Report {
        var report: send_pack.Report = .{ .arena = .init(gpa), .unpack_ok = true, .unpack_message = null, .refs = &.{} };
        errdefer report.arena.deinit();
        const a = report.arena.allocator();
        var refs: std.ArrayList(send_pack.RefReport) = .empty;
        var updates: std.ArrayList(std.ArrayList(send_pack.RefReport.Update)) = .empty;
        var reported: Names = .{ .compared = &h.compared };
        defer reported.deinit(h.gpa);
        var pushed: Names = .{ .compared = &h.compared };
        defer pushed.deinit(h.gpa);
        for (commands, 0..) |c, i| _ = try pushed.add(h.gpa, c.dst, i);
        // The ref the last status line was about, whether its `ok` opens an
        // update for the `option` lines after it, and whether one is open:
        // git's `hint`, `new_report` and `report`.
        var hint: ?usize = null;
        var new_update = false;
        var update_open = false;
        while (true) {
            const line = try h.readLine();
            if (line.len == 0) break;
            if (std.mem.startsWith(u8, line, "option ")) {
                const at = hint orelse return error.HelperProtocolError;
                if (!new_update and !update_open) return error.HelperProtocolError;
                if (new_update) {
                    try updates.items[at].append(a, .{});
                    new_update = false;
                    update_open = true;
                }
                const made = &updates.items[at];
                try made.items[made.items.len - 1].take(a, line["option ".len..], h.kind);
                continue;
            }
            new_update = false;
            update_open = false;
            var status: send_pack.RefReport.Status = undefined;
            var rest: []const u8 = undefined;
            if (std.mem.startsWith(u8, line, "ok ")) {
                status = .ok;
                rest = line["ok ".len..];
            } else if (std.mem.startsWith(u8, line, "error ")) {
                status = .rejected;
                rest = line["error ".len..];
            } else return error.HelperProtocolError;
            const space = std.mem.findScalar(u8, rest, ' ');
            const name = rest[0 .. space orelse rest.len];
            var message: ?[]const u8 = null;
            var forced = false;
            if (space) |sp| {
                const why = rest[sp + 1 ..];
                // `unquote_c_style`, whatever follows the closing quote.
                const text = if (try c_quote.unquote(a, why)) |u| u.name else try a.dupe(u8, why);
                if (statusNamed(text)) |named| {
                    status = named;
                } else if (std.mem.eql(u8, text, "forced update")) {
                    forced = true;
                } else message = text;
            }
            hint = reported.find(name);
            if (hint == null) {
                // git's remote refs: what was listed, and what is pushed.
                if (h.listed_at.find(name) == null and pushed.find(name) == null) {
                    try h.warn("helper reported unexpected status of {s}", .{name});
                    continue;
                }
                try refs.append(a, .{ .name = try a.dupe(u8, name), .status = .no_match });
                try updates.append(a, .empty);
                hint = refs.items.len - 1;
                _ = try reported.add(h.gpa, refs.items[hint.?].name, hint.?);
            } else if (status == .no_match and refs.items[hint.?].status != .no_match) {
                // A ref already settled keeps its state over `no match`.
                continue;
            }
            const ref = &refs.items[hint.?];
            ref.status = status;
            ref.forced = ref.forced or forced;
            ref.message = message;
            new_update = status == .ok;
        }
        // A ref pushed and never reported is git's `[no match]`.
        for (commands) |c| if (try reported.add(h.gpa, c.dst, refs.items.len)) {
            try refs.append(a, .{ .name = try a.dupe(u8, c.dst), .status = .no_match });
            try updates.append(a, .empty);
        };
        for (refs.items, updates.items) |*ref, *made| ref.updates = try made.toOwnedSlice(a);
        report.refs = try refs.toOwnedSlice(a);
        return report;
    }

    /// What the helper took moves its private ref, as git moves it: by
    /// each update an `option` named, or by the ref itself.
    fn updatePrivate(h: *Helper, repo: *Repository, commands: []const PushCommand, report: *const send_pack.Report, options: PushOptions) ErrorNamespace.Error!void {
        if (h.refspecs.items.len == 0 or h.caps.no_private_update) return;
        var reported: Names = .{ .compared = &h.compared };
        defer reported.deinit(h.gpa);
        for (report.refs, 0..) |r, i| _ = try reported.add(h.gpa, r.name, i);
        for (commands) |c| {
            const said = report.refs[reported.find(c.dst) orelse continue];
            if (said.status != .ok) continue;
            if (said.updates.len == 0) {
                try h.movePrivate(repo, c.dst, c.new, options);
            } else for (said.updates) |u| {
                try h.movePrivate(repo, u.refname orelse c.dst, u.new orelse c.new, options);
            }
        }
    }

    fn movePrivate(h: *Helper, repo: *Repository, name: []const u8, new: Oid, options: PushOptions) ErrorNamespace.Error!void {
        const private = try h.privateName(name) orelse return;
        defer h.gpa.free(private);
        h.writePrivate(repo, private, new, options) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Canceled => return error.Canceled,
            // The remote has moved whatever this ref does, and the next one
            // still follows, as after git's `UPDATE_REFS_MSG_ON_ERR`.
            else => |e| try warning.note(h.warnings, .{ .private_ref_not_moved = .{ .ref = private, .reason = @errorName(e) } }),
        };
    }

    fn writePrivate(h: *Helper, repo: *Repository, private: []const u8, new: Oid, options: PushOptions) ErrorNamespace.Error!void {
        var tx = repo.beginRefs(options.hooks);
        defer tx.deinit(h.io);
        if (new.isZero()) {
            const there = try repo.refStore().resolve(h.gpa, h.io, private) orelse return;
            h.gpa.free(there.name);
            try tx.delete(private, .any);
        } else try tx.update(private, .{ .direct = new }, .any);
        try tx.commit(h.io, if (options.who) |sig| .{ .who = sig, .message = "update by helper", .policy = repo.reflogPolicy() } else null);
    }
};

/// Where each name of a list is, the first of two alike, found without
/// reading the list. The names are borrowed.
const Names = struct {
    at: std.HashMapUnmanaged([]const u8, usize, Context, std.hash_map.default_max_load_percentage) = .empty,
    /// Counts every name a look-up compares with another.
    compared: *usize,

    const Context = struct {
        compared: *usize,

        pub fn hash(_: Context, name: []const u8) u64 {
            return std.hash_map.hashString(name);
        }

        pub fn eql(c: Context, a: []const u8, b: []const u8) bool {
            c.compared.* += 1;
            return std.mem.eql(u8, a, b);
        }
    };

    fn deinit(n: *Names, gpa: Allocator) void {
        n.at.deinit(gpa);
    }

    fn clear(n: *Names) void {
        n.at.clearRetainingCapacity();
    }

    /// Whether `name` is new, now at `position`.
    fn add(n: *Names, gpa: Allocator, name: []const u8, position: usize) Allocator.Error!bool {
        const entry = try n.at.getOrPutContext(gpa, name, .{ .compared = n.compared });
        if (!entry.found_existing) entry.value_ptr.* = position;
        return !entry.found_existing;
    }

    fn find(n: *const Names, name: []const u8) ?usize {
        return n.at.getContext(name, .{ .compared = n.compared });
    }
};

/// The state git's `push_update_ref_status` reads a reason as, or `null`
/// for a reason that is only words.
fn statusNamed(text: []const u8) ?send_pack.RefReport.Status {
    const names = [_]struct { []const u8, send_pack.RefReport.Status }{
        .{ "no match", .no_match },
        .{ "up to date", .up_to_date },
        .{ "non-fast forward", .rejected_non_fast_forward },
        .{ "already exists", .rejected_already_exists },
        .{ "fetch first", .rejected_fetch_first },
        .{ "needs force", .rejected_needs_force },
        .{ "stale info", .rejected_stale },
        .{ "remote ref updated since checkout", .rejected_remote_updated },
        .{ "expecting report", .expecting_report },
    };
    for (names) |entry| if (std.mem.eql(u8, text, entry[0])) return entry[1];
    return null;
}

/// What `get_oid_hex_algop` leaves in an object name it fails to read: the
/// bytes before the first pair that is not two hex digits, zero after.
fn oidAsRead(kind: hash.Kind, text: []const u8) Oid {
    var oid: Oid = .zero(kind);
    _ = readHex(&oid, text);
    return oid;
}

fn readHex(oid: *Oid, text: []const u8) bool {
    for (0..oid.kind.rawLen()) |i| {
        if (text.len < i * 2 + 2) return false;
        oid.bytes[i] = percent.hexPair(text[i * 2], text[i * 2 + 1]) orelse return false;
    }
    return true;
}

/// Whether the space-separated `attrs` hold `attr`.
fn hasAttribute(attrs: []const u8, attr: []const u8) bool {
    var it = std.mem.splitScalar(u8, attrs, ' ');
    while (it.next()) |a| if (std.mem.eql(u8, a, attr)) return true;
    return false;
}

test "a helper is named by remote.<name>.vcs, by <helper>::, or by a scheme" {
    const vcs = Spec.of("https://example.com/r", "origin", "hg").?;
    try std.testing.expectEqualStrings("hg", vcs.name);
    try std.testing.expectEqualStrings("origin", vcs.remote);
    const ext = Spec.of("ext::git %s /srv/r", null, null).?;
    try std.testing.expectEqualStrings("ext", ext.name);
    try std.testing.expectEqualStrings("ext::git %s /srv/r", ext.remote);
    try std.testing.expectEqualStrings("git %s /srv/r", ext.address.?);
    try std.testing.expect(Spec.of("/srv/r", null, null) == null);
}
