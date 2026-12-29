//! git's dumb HTTP protocol: a repository served as plain files, as any
//! static host serves one (git 2.56's `remote-curl.c` `parse_info_refs` and
//! `fetch_dumb`, `http-walker.c`, `walker.c`).
//!
//! The refs are `info/refs`, a line per ref, and `HEAD`. A fetch walks from
//! what is wanted as git's walker does: a commit gives its tree and
//! parents, a tree its entries but gitlinks, a tag its target; an object
//! already here is read, not fetched, and what the local refs reach is
//! complete and stops the walk. Each missing object is asked for as a
//! loose file under `objects/`, inflated and named before it is kept; on a
//! 404 the server's alternates are read, once, and asked in turn; failing
//! that, or on any other failure, the pack `objects/info/packs` names that
//! holds it is downloaded and indexed, at the repository and then at each
//! alternate. An index that cannot be had or read is passed over, and a
//! listing or a pack that cannot leaves the object to the next place. What
//! a fetch receives is checked as every fetch's is, though git's dumb
//! client checks none of it: each commit, tree and tag as it comes, and the
//! `.gitmodules` and `.gitattributes` trees name once everything has, since
//! another pack may bring them. It is held apart until then
//! (`odb/quarantine.zig`), so nothing of a fetch refused or cut short is
//! here for the next to take as had. Nothing is pushed and no depth is
//! taken, as git's dumb transport neither pushes (git does over WebDAV) nor
//! deepens.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const smart_http = @import("smart_http.zig");
const Network = @import("network.zig").Network;
const protocol = @import("protocol.zig");
const policy = @import("policy.zig");
const url_mod = @import("url.zig");
const hash = @import("../hash/hash.zig");
const object = @import("../object/object.zig");
const fsck = @import("../object/fsck.zig");
const odb_mod = @import("../odb/odb.zig");
const pack = @import("../odb/pack.zig");
const index_pack = @import("../odb/index_pack.zig");
const keep_mod = @import("../odb/keep.zig");
const quarantine = @import("../odb/quarantine.zig");
const rev_walk = @import("../walk/walk.zig");
const warning = @import("../report.zig").warning;
const aegis = @import("aegis");
const warp = @import("warp");

const Oid = hash.Oid;
const RemoteRef = protocol.RemoteRef;

const ErrorNamespace = @This();

pub const Error = Own || smart_http.Error || odb_mod.Error || odb_mod.Odb.ReceiveError || quarantine.Error || pack.IndexError || object.Error;

const Own = error{
    /// `info/refs` is not git's listing: a line whose name is not that of
    /// the hash the first line's is, or a first line of no hash's length:
    /// git's "info/refs not valid".
    InvalidInfoRefs,
    /// A fetch asked for a depth, a date or an exclusion over dumb HTTP:
    /// git's "dumb http transport does not support shallow capabilities".
    /// git refuses the first two and fetches everything for an exclusion
    /// (remote-curl.c:1175); relic refuses all three.
    DumbHttpShallow,
    /// An object the walk needs is under no URL the server names, loose or
    /// packed, at the repository or an alternate: git's "Unable to find
    /// <hex> under <url>". `Remote.missing` names it.
    ObjectMissing,
    /// The same, where a loose file the server sent for it did not inflate
    /// to it: git's "File <hex> corrupt" and "has bad hash" before that.
    CorruptObject,
};

/// A dumb server, its refs read.
pub const Remote = struct {
    pub const Error = ErrorNamespace.Error;

    gpa: Allocator,
    arena: std.heap.ArenaAllocator,
    /// The repository's files.
    files: smart_http.Files,
    /// The repository's URL, as git names it in a message.
    url: []const u8,
    kind: hash.Kind,
    /// `HEAD` first when it resolves, then every line of `info/refs`.
    refs: []const RemoteRef,
    options: Options,
    /// The repository, then each alternate its files name, in order.
    bases: std.ArrayList(Base) = .empty,
    /// Whether the alternates were asked for and answered: they are, once.
    alternates_read: bool = false,
    /// The object a fetch could not find.
    missing: ?Oid = null,
    /// Loose requests at the repository begun before the walk reaches
    /// them.
    early: Prefetch = .{},

    /// What a remote reads besides its files: what an alternate may be.
    pub const Options = struct {
        pub const Error = ErrorNamespace.Error;

        /// The network the files came through, which opens an
        /// alternate's.
        network: *const Network,
        /// The conversation's own, for an alternate's files.
        http: smart_http.Options = .{ .programs = null },
        /// What `protocol.<name>.allow` an alternate's scheme is checked
        /// against.
        policy: policy.Options = .{},
        warnings: ?*warning.Warnings = null,
    };

    const Base = struct {
        /// The base's URL, which its files' paths are under.
        url: []const u8,
        /// `null` for the repository's own, which `files` are.
        files: ?smart_http.Files,
        /// The packs `objects/info/packs` lists, each with its index, once
        /// read; a pack fetched is taken off.
        packs: ?std.ArrayList(Listed) = null,
        /// What the last pack listed there without an index to be had or
        /// read failed with.
        passed_over: ?ErrorNamespace.Error = null,
    };

    const Listed = struct {
        name: []const u8,
        index: pack.Index,
    };

    /// The remote whose listing `files` holds. `HEAD` is asked for here,
    /// as git asks for it. Takes `files`.
    pub fn open(gpa: Allocator, io: Io, files: smart_http.Files, options: Options) Self.Error!*Remote {
        const r = gpa.create(Remote) catch |err| {
            var taken = files;
            taken.deinit(io);
            return err;
        };
        errdefer gpa.destroy(r);
        r.* = .{
            .gpa = gpa,
            .arena = .init(gpa),
            .files = files,
            .url = undefined,
            .kind = undefined,
            .refs = &.{},
            .options = options,
        };
        errdefer r.arena.deinit();
        errdefer r.files.deinit(io);
        const a = r.arena.allocator();
        r.url = try files.baseUrl(a);
        const parsed = try parseRefs(a, files.listing);
        r.kind = parsed.kind;
        r.refs = parsed.refs;
        if (try r.head(io)) |head_ref| {
            const all = try a.alloc(RemoteRef, r.refs.len + 1);
            all[0] = head_ref;
            @memcpy(all[1..], r.refs);
            r.refs = all;
        }
        try r.bases.append(gpa, .{ .url = r.url, .files = null });
        return r;
    }

    const fetchObject = fetchObjectImpl;
    const fromPack = fromPackImpl;
    const readPacks = readPacksImpl;
    const readIndex = readIndexImpl;
    const readAlternates = readAlternatesImpl;
    const alternateAllowed = alternateAllowedImpl;
    const warn = warnImpl;
    const filesOf = filesOfImpl;

    pub fn deinit(r: *Remote, io: Io) void {
        const gpa = r.gpa;
        r.early.deinit(gpa, io);
        for (r.bases.items) |*base| {
            if (base.files) |*f| f.deinit(io);
            if (base.packs) |*list| {
                for (list.items) |*listed| listed.index.deinit();
                list.deinit(gpa);
            }
        }
        r.bases.deinit(gpa);
        r.files.deinit(io);
        r.arena.deinit();
        gpa.destroy(r);
    }

    /// git's `http_fetch_ref` of `HEAD`, resolved as `resolve_remote_symref`
    /// resolves it: `ref: <name>` against the listing, a bare name as it
    /// is. `null` when the request fails, or names what is not listed.
    fn head(r: *Remote, io: Io) Self.Error!?RemoteRef {
        _ = io;
        const a = r.arena.allocator();
        const found = r.files.get("/HEAD") catch |err| switch (err) {
            error.OutOfMemory, error.Canceled => |e| return e,
            // Whatever the host says of it, the refs are listed without it.
            else => return null,
        };
        const body = found orelse return null;
        const raw = readWhole(a, body) catch |err| return switch (err) {
            error.ConnectionFailed => null,
            else => |e| e,
        };
        // git's `strbuf_rtrim`.
        const text = std.mem.trimEnd(u8, raw, " \t\n\r\x0b\x0c");
        if (text.len == r.kind.hexLen()) {
            const oid = Oid.parse(r.kind, text) catch return null;
            return .{ .name = "HEAD", .oid = oid };
        }
        if (std.mem.startsWith(u8, text, "ref: ")) {
            const target = text["ref: ".len..];
            for (r.refs) |ref| if (std.mem.eql(u8, ref.name, target)) {
                return .{ .name = "HEAD", .oid = ref.oid, .symref_target = target };
            };
        }
        return null;
    }

    /// The refs beginning with one of `prefixes`, or all when none are
    /// given. The list is the caller's.
    pub fn listRefs(r: *const Remote, gpa: Allocator, prefixes: []const []const u8) Allocator.Error!protocol.RefList {
        var list: protocol.RefList = .{ .arena = .init(gpa), .refs = &.{} };
        errdefer list.arena.deinit();
        const a = list.arena.allocator();
        var kept: std.ArrayList(RemoteRef) = .empty;
        for (r.refs) |ref| {
            if (prefixes.len != 0) {
                const wanted = for (prefixes) |prefix| {
                    if (std.mem.startsWith(u8, ref.name, prefix)) break true;
                } else false;
                if (!wanted) continue;
            }
            try kept.append(a, .{
                .name = try a.dupe(u8, ref.name),
                .oid = ref.oid,
                .symref_target = if (ref.symref_target) |t| try a.dupe(u8, t) else null,
            });
        }
        list.refs = try kept.toOwnedSlice(a);
        return list;
    }

    /// What a fetch brought.
    pub const Fetched = struct {
        pub const Error = ErrorNamespace.Error;

        /// Objects written loose.
        loose: u32 = 0,
        /// Packs downloaded and indexed.
        packs: u32 = 0,
    };

    /// Bring every object `wants` reaches that `db` lacks, short of what
    /// `tips` — the local refs — reach, as git's walker does. What comes is
    /// in `db` once all of it has, and none of it after a failure.
    ///
    /// The blobs trees name as `.gitmodules` and `.gitattributes` are checked
    /// once the walk is over, unless `receive.found` takes them.
    pub fn fetch(r: *Remote, io: Io, db: *odb_mod.Odb, wants: []const Oid, tips: []const Oid, receive: index_pack.Options) Self.Error!Fetched {
        var found: fsck.Found = .{};
        defer found.deinit(r.gpa);
        var receiving = receive;
        if (receive.fsck != null and receive.found == null) receiving.found = &found;
        var held: quarantine.Quarantine = try .begin(r.gpa, io, db, .incoming);
        defer held.deinit(io);
        var walk: Walk = .{ .r = r, .io = io, .db = &held.db, .receive = receiving };
        defer walk.deinit();
        // What the walk never came to.
        defer r.early.clear(io);
        for (tips) |tip| try walk.markComplete(tip);
        for (wants) |want| try walk.process(want);
        try walk.loop();
        if (receive.fsck) |rules| try index_pack.checkFound(r.gpa, io, &held.db, &found, .{
            .rules = rules,
            .promised = receive.promised,
            .warnings = receive.warnings,
            .diagnostics = receive.diagnostics,
            .max_object_bytes = receive.max_object_bytes,
        });
        var keeps: std.ArrayList(keep_mod.Token) = .empty;
        defer {
            for (keeps.items) |*token| token.deinit(io);
            keeps.deinit(r.gpa);
        }
        try held.migrate(io, db, &keeps);
        return walk.fetched;
    }
};

/// The listing's refs and the hash they are written in, as git's
/// `parse_info_refs` reads them: the hash from the first line's length, no
/// refs a SHA-1 repository's, and every line `<hex>\t<name>\n`.
pub fn parseRefs(a: Allocator, listing: []const u8) (Allocator.Error || Own)!struct { kind: hash.Kind, refs: []const RemoteRef } {
    const kind: hash.Kind = if (std.mem.findScalar(u8, listing, '\t')) |tab| switch (tab) {
        40 => .sha1,
        64 => .sha256,
        else => return error.InvalidInfoRefs,
    } else .sha1;
    var refs: std.ArrayList(RemoteRef) = .empty;
    var start: usize = 0;
    // git keeps the last tab it saw, from this line or one before.
    var mid: ?usize = null;
    for (listing, 0..) |c, i| {
        if (c == '\t') mid = i;
        if (c != '\n') continue;
        const tab = mid orelse return error.InvalidInfoRefs;
        if (tab < start or tab - start != kind.hexLen()) return error.InvalidInfoRefs;
        // git reads the hex whatever it holds; a name that is not hex
        // cannot be fetched, which a fetch then says.
        const oid = Oid.parse(kind, listing[start..tab]) catch return error.InvalidInfoRefs;
        const name = listing[tab + 1 .. i];
        // A peeled line stays a ref of its own, as git lists it, and is
        // what the tag before it peels to, as git's fetch reads it.
        if (std.mem.endsWith(u8, name, "^{}") and refs.items.len != 0) {
            const tag = &refs.items[refs.items.len - 1];
            if (std.mem.eql(u8, tag.name, name[0 .. name.len - "^{}".len])) tag.peeled = oid;
        }
        try refs.append(a, .{ .name = try a.dupe(u8, name), .oid = oid });
        start = i + 1;
    }
    return .{ .kind = kind, .refs = try refs.toOwnedSlice(a) };
}

/// git's `prefetch` and `fill_active_slots`: a loose request at the
/// repository begun as the walk finds an object missing, up to
/// `http.maxRequests` under way, each on a task of its own, the rest
/// waiting in order. The walk takes each in its turn and reads its body
/// itself, so the database is written by one task. With no task to run
/// one on, nothing is begun early and the walk asks for each in turn.
const Prefetch = struct {
    /// Every one begun or waiting, by the order the walk found them in.
    waiting: std.ArrayList(Ticket) = .empty,
    /// The first of `waiting` not yet begun.
    head: usize = 0,
    /// How many have been added.
    count: u64 = 0,
    lanes: []Lane = &.{},
    /// No task could be had: nothing more is begun early.
    off: bool = false,

    const Ticket = struct { oid: Oid, n: u64 };

    const Lane = struct {
        ticket: ?Ticket = null,
        early: smart_http.Early,
        task: ?Io.Future(smart_http.Early.Error!smart_http.Early.Answer) = null,
        path: LoosePath = undefined,
        buffer: [1 << 14]u8 = undefined,

        /// The lane free again, its task awaited or canceled.
        fn end(lane: *Lane, io: Io) void {
            // What it came to, an answer or a failure, is of no use now:
            // the lane's ticket is withdrawn.
            if (lane.task) |*task| _ = task.cancel(io) catch null;
            lane.task = null;
            lane.ticket = null;
            lane.early.reset(io);
        }
    };

    /// `oid` found missing: begun when a lane is free, else waiting.
    fn add(p: *Prefetch, r: *Remote, io: Io, db: *odb_mod.Odb, oid: Oid) Self.Error!void {
        if (p.off) return;
        if (p.lanes.len == 0) {
            p.lanes = try r.gpa.alloc(Lane, r.files.requests());
            for (p.lanes) |*lane| lane.* = .{ .early = .init(r.gpa) };
        }
        try p.waiting.append(r.gpa, .{ .oid = oid, .n = p.count });
        p.count += 1;
        try p.fill(r, io, db);
    }

    /// Each free lane given the next waiting object not here by now.
    fn fill(p: *Prefetch, r: *Remote, io: Io, db: *odb_mod.Odb) Self.Error!void {
        for (p.lanes) |*lane| {
            if (lane.ticket != null) continue;
            const ticket = while (p.head < p.waiting.items.len) {
                const next = p.waiting.items[p.head];
                p.head += 1;
                if (!try db.exists(io, next.oid)) break next;
            } else return;
            lane.ticket = ticket;
            try r.files.begin(&lane.early, loosePath(&lane.path, ticket.oid));
            lane.task = io.concurrent(smart_http.Early.send, .{ &lane.early, io }) catch {
                p.off = true;
                lane.ticket = null;
                return;
            };
        }
    }

    /// What `take` gives: the lane, to `end` when done with, and what its
    /// request came to.
    const Taken = struct { lane: *Lane, answer: smart_http.Early.Answer };

    /// `oid`'s request, done, or `null` when none was begun. Every one
    /// found before it the walk has passed, here by now: those begun are
    /// ended and those waiting dropped.
    fn take(p: *Prefetch, io: Io, oid: Oid) Self.Error!?Taken {
        var found: ?*Lane = null;
        var n: u64 = 0;
        for (p.lanes) |*lane| if (lane.ticket) |ticket| if (ticket.oid.eql(oid)) {
            found = lane;
            n = ticket.n;
        };
        // Those begun come before those waiting.
        if (found == null) n = for (p.waiting.items[p.head..], p.head..) |ticket, at| {
            if (ticket.oid.eql(oid)) {
                p.head = at + 1;
                break ticket.n;
            }
        } else return null;
        for (p.lanes) |*lane| if (lane.ticket) |ticket| if (ticket.n < n) lane.end(io);
        const lane = found orelse return null;
        var task = lane.task orelse return null;
        lane.task = null;
        return .{ .lane = lane, .answer = try task.await(io) };
    }

    /// Every lane ended and nothing waiting.
    fn clear(p: *Prefetch, io: Io) void {
        for (p.lanes) |*lane| lane.end(io);
        p.waiting.clearRetainingCapacity();
        p.head = 0;
    }

    fn deinit(p: *Prefetch, gpa: Allocator, io: Io) void {
        p.clear(io);
        for (p.lanes) |*lane| lane.early.deinit(io);
        gpa.free(p.lanes);
        p.waiting.deinit(gpa);
    }
};

/// git's walker over one fetch: the objects seen, the queue of those to
/// fetch or read, and the complete commits by date.
const Walk = struct {
    r: *Remote,
    io: Io,
    db: *odb_mod.Odb,
    receive: index_pack.Options,
    fetched: Remote.Fetched = .{},
    flags: std.HashMapUnmanaged(Oid, Flags, Oid.MapContext, std.hash_map.default_max_load_percentage) = .empty,
    queue: std.ArrayList(Oid) = .empty,
    head: usize = 0,
    /// The complete commits not yet popped, by committer date.
    complete: std.PriorityQueue(Dated, void, Dated.newerFirst) = .empty,

    const Flags = packed struct { seen: bool = false, complete: bool = false, scan: bool = false };

    const Dated = struct {
        oid: Oid,
        when: i64,

        fn newerFirst(_: void, a: Dated, b: Dated) std.math.Order {
            return std.math.order(b.when, a.when);
        }
    };

    fn deinit(w: *Walk) void {
        const gpa = w.r.gpa;
        w.flags.deinit(gpa);
        w.queue.deinit(gpa);
        w.complete.deinit(gpa);
    }

    fn flagsOf(w: *Walk, oid: Oid) Allocator.Error!*Flags {
        const got = try w.flags.getOrPut(w.r.gpa, oid);
        if (!got.found_existing) got.value_ptr.* = .{};
        return got.value_ptr;
    }

    /// git's `mark_complete`: a local ref's commit, a tag peeled to it.
    fn markComplete(w: *Walk, tip: Oid) Self.Error!void {
        var oid = tip;
        while (true) {
            const found = w.db.read(w.io, oid) catch |err| switch (err) {
                error.ObjectNotFound => return,
                else => |e| return e,
            };
            defer w.db.allocator().free(found.bytes);
            switch (found.type) {
                .tag => {
                    var tag = object.Tag.parse(w.r.gpa, w.r.kind, found.bytes) catch |err| switch (err) {
                        error.OutOfMemory => return error.OutOfMemory,
                        // A tag that does not parse ends the chain here.
                        else => return,
                    };
                    defer tag.deinit();
                    oid = tag.target;
                },
                .commit => {
                    var commit = object.Commit.parse(w.r.gpa, w.r.kind, found.bytes) catch |err| switch (err) {
                        error.OutOfMemory => return error.OutOfMemory,
                        // A commit that does not parse ends the chain here.
                        else => return,
                    };
                    defer commit.deinit();
                    const f = try w.flagsOf(oid);
                    if (f.complete) return;
                    f.complete = true;
                    try w.complete.push(w.r.gpa, .{ .oid = oid, .when = commit.committer.when_secs });
                    return;
                },
                else => return,
            }
        }
    }

    /// git's `process`: seen once; read when here, else fetched unless
    /// complete.
    fn process(w: *Walk, oid: Oid) Self.Error!void {
        const f = try w.flagsOf(oid);
        if (f.seen) return;
        f.seen = true;
        if (try w.db.exists(w.io, oid)) {
            f.scan = true;
        } else {
            if (f.complete) return;
            try w.r.early.add(w.r, w.io, w.db, oid);
        }
        try w.queue.append(w.r.gpa, oid);
    }

    fn loop(w: *Walk) Self.Error!void {
        while (w.head < w.queue.items.len) {
            const oid = w.queue.items[w.head];
            w.head += 1;
            const f = (try w.flagsOf(oid)).*;
            // git's `fetch_object` asks again: a pack fetched since may
            // have brought it.
            if (!f.scan and !try w.db.exists(w.io, oid)) {
                try w.r.fetchObject(w.io, w.db, oid, w.receive, &w.fetched);
                try w.r.early.fill(w.r, w.io, w.db);
            }
            try w.processObject(oid);
        }
    }

    fn processObject(w: *Walk, oid: Oid) Self.Error!void {
        const header = try w.db.readHeader(w.io, oid);
        if (header.type == .blob) return;
        const found = try w.db.read(w.io, oid);
        defer w.db.allocator().free(found.bytes);
        const gpa = w.r.gpa;
        switch (found.type) {
            .commit => {
                var commit = try object.Commit.parse(gpa, w.r.kind, found.bytes);
                defer commit.deinit();
                try w.popComplete(commit.committer.when_secs);
                if ((try w.flagsOf(oid)).complete) return;
                try w.process(commit.tree);
                for (rev_walk.parentsOf(w.db, oid, commit.parents)) |parent| try w.process(parent);
            },
            .tree => {
                var it = object.Tree.parse(w.r.kind, found.bytes).iterate();
                while (try it.next()) |entry| {
                    // A submodule's commit is not the superproject's.
                    if (entry.mode == .gitlink) continue;
                    try w.process(entry.oid);
                }
            },
            .tag => {
                var tag = try object.Tag.parse(gpa, w.r.kind, found.bytes);
                defer tag.deinit();
                try w.process(tag.target);
            },
            .blob => {},
        }
    }

    /// git's loop over `pop_most_recent_commit`: every complete commit as
    /// new as `when` is popped, its parents marked complete in its place.
    fn popComplete(w: *Walk, when: i64) Self.Error!void {
        while (w.complete.peek()) |top| {
            if (top.when < when) break;
            _ = w.complete.pop();
            const found = w.db.read(w.io, top.oid) catch |err| switch (err) {
                error.ObjectNotFound => continue,
                else => |e| return e,
            };
            defer w.db.allocator().free(found.bytes);
            var commit = object.Commit.parse(w.r.gpa, w.r.kind, found.bytes) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                // A commit that does not parse marks nothing further.
                else => continue,
            };
            defer commit.deinit();
            for (rev_walk.parentsOf(w.db, top.oid, commit.parents)) |parent| {
                const pf = try w.flagsOf(parent);
                if (pf.complete) continue;
                const parent_found = w.db.read(w.io, parent) catch |err| switch (err) {
                    error.ObjectNotFound => continue,
                    else => |e| return e,
                };
                defer w.db.allocator().free(parent_found.bytes);
                var parent_commit = object.Commit.parse(w.r.gpa, w.r.kind, parent_found.bytes) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    // A parent that does not parse is not marked.
                    else => continue,
                };
                defer parent_commit.deinit();
                pf.complete = true;
                try w.complete.push(w.r.gpa, .{ .oid = parent, .when = parent_commit.committer.when_secs });
            }
        }
    }
};

const Self = ErrorNamespace;

/// A body read whole, as git reads these files, up to
/// `smart_http.max_dumb_file_bytes`; a body cut short is the connection's
/// failure, unless its end settles it as a cancel.
fn readWhole(a: Allocator, body: aegis.io.ReadEnd) Self.Error![]u8 {
    var list: std.ArrayList(u8) = .empty;
    errdefer list.deinit(a);
    body.reader().appendRemaining(a, &list, .limited(smart_http.max_dumb_file_bytes)) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.ReadFailed => switch (body.settle(error.ReadFailed)) {
            error.Canceled => error.Canceled,
            error.ReadFailed => error.ConnectionFailed,
        },
        error.StreamTooLong => error.DumbHttpFileTooLarge,
    };
    return list.toOwnedSlice(a);
}

/// What a loose object's file came to.
const Loose = enum { written, corrupt };

fn fetchObjectImpl(r: *Remote, io: Io, db: *odb_mod.Odb, oid: Oid, receive: index_pack.Options, fetched: *Remote.Fetched) Self.Error!void {
    // Loose, at the repository and on a 404 at each alternate in turn.
    var corrupt = false;
    // What a request last failed with, a 404 aside: as git, the packs are
    // asked for the object all the same, and each place in turn, and it is
    // why the object is not had when none gives it.
    var refused: ?Self.Error = null;
    var i: usize = 0;
    // The repository's request, when it was begun early.
    if (try r.early.take(io, oid)) |taken| {
        const lane = taken.lane;
        defer lane.end(io);
        switch (taken.answer) {
            .ok => if (lane.early.body(io, &lane.buffer)) |body| {
                if (try writeLoose(io, db, oid, body, receive) == .written) {
                    fetched.loose += 1;
                    return;
                }
                corrupt = true;
                i = r.bases.items.len;
            },
            .missing => {
                try r.readAlternates(io);
                i = 1;
            },
            .again => {},
        }
    }
    var path_buf: LoosePath = undefined;
    const path = loosePath(&path_buf, oid);
    while (i < r.bases.items.len) : (i += 1) {
        const found = r.filesOf(i).get(path) catch |err| switch (err) {
            error.OutOfMemory, error.Canceled => |e| return e,
            else => |e| {
                refused = e;
                break;
            },
        };
        const body = found orelse {
            try r.readAlternates(io);
            continue;
        };
        // Inflated and named as it is written, git's `http_object_request`.
        switch (try writeLoose(io, db, oid, body, receive)) {
            .written => {
                fetched.loose += 1;
                return;
            },
            .corrupt => {
                corrupt = true;
                break;
            },
        }
    }
    // Packed, at each base in turn, the alternates read after the first.
    i = 0;
    while (i < r.bases.items.len) : (i += 1) {
        if (r.fromPack(io, db, i, oid, receive)) |brought| {
            if (brought) {
                fetched.packs += 1;
                return;
            }
            if (r.bases.items[i].passed_over) |err| refused = err;
        } else |err| switch (err) {
            error.OutOfMemory, error.Canceled => |e| return e,
            else => |e| refused = e,
        }
        try r.readAlternates(io);
    }
    r.missing = oid;
    return if (corrupt) error.CorruptObject else refused orelse error.ObjectMissing;
}

fn filesOfImpl(r: *Remote, i: usize) *smart_http.Files {
    const base = &r.bases.items[i];
    return if (base.files) |*f| f else &r.files;
}

const LoosePath = ["/objects/".len + 1 + hash.max_hex_len]u8;

/// `/objects/xx/yyyy…`, in `buf`.
fn loosePath(buf: *LoosePath, oid: Oid) []const u8 {
    var hex_buf: [hash.max_hex_len]u8 = undefined;
    const hex = oid.hex(&hex_buf);
    @memcpy(buf[0.."/objects/".len], "/objects/");
    @memcpy(buf["/objects/".len..][0..2], hex[0..2]);
    buf["/objects/".len + 2] = '/';
    @memcpy(buf["/objects/".len + 3 ..][0 .. hex.len - 2], hex[2..]);
    return buf[0 .. "/objects/".len + 1 + hex.len];
}

/// A loose object's file, `body`, inflated and written as `oid`. A read
/// that fails is a corrupt object, unless the body's end settles it as a
/// cancel. A commit, a tree or a tag is checked with `receive`'s rules
/// first, the blobs a tree names going to `receive.found`.
fn writeLoose(io: Io, db: *odb_mod.Odb, oid: Oid, body: aegis.io.ReadEnd, receive: index_pack.Options) Self.Error!Loose {
    var window: [(1 << 15) + 4096]u8 = undefined;
    var inflate = warp.Inflate.Reader.init(body.reader(), &window, .{}) catch aegis.assert.never("zlib's default window, and the buffer holds it and a read");
    const in = &inflate.interface;
    // The header: `<type> <size>\0`.
    var header_buf: [32]u8 = undefined;
    var header_len: usize = 0;
    for (&header_buf) |*slot| {
        const c = in.takeByte() catch |err| return switch (err) {
            error.EndOfStream => .corrupt,
            error.ReadFailed => switch (body.settle(error.ReadFailed)) {
                error.Canceled => error.Canceled,
                error.ReadFailed => .corrupt,
            },
        };
        slot.* = c;
        header_len += 1;
        if (c == 0) break;
    } else return .corrupt;
    const parsed = object.parseHeader(header_buf[0..header_len]) catch return .corrupt;
    const t = parsed.header.type;
    const size = parsed.header.size;
    var held: std.ArrayList(u8) = .empty;
    defer held.deinit(db.allocator());
    var checked: Io.Reader = undefined;
    const content = if (t == .blob or receive.fsck == null) in else whole: {
        if (aegis.units.Bytes(u64).fromRaw(size).compare(receive.max_object_bytes) == .gt) return refuse(receive, error.ObjectTooLarge, oid, null);
        const len = std.math.cast(usize, size) orelse return refuse(receive, error.ObjectTooLarge, oid, null);
        in.appendRemaining(db.allocator(), &held, .limited(len +| 1)) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.StreamTooLong => .corrupt,
            error.ReadFailed => switch (body.settle(error.ReadFailed)) {
                error.Canceled => error.Canceled,
                error.ReadFailed => .corrupt,
            },
        };
        if (held.items.len != len) return .corrupt;
        if (!hash.Hasher.object(oid.kind, t.name(), held.items).eql(oid)) return .corrupt;
        var to_warnings: fsck.ToWarnings = .{ .warnings = receive.warnings };
        if (try fsck.inspect(db.allocator(), receive.fsck.?, .{ .kind = oid.kind, .oid = oid, .type = t, .bytes = held.items }, .{ .found = receive.found, .sink = if (receive.warnings != null) to_warnings.sink() else null })) |finding| return refuse(receive, switch (t) {
            .commit => error.MalformedCommit,
            .tree => error.MalformedTree,
            .tag => error.MalformedTag,
            .blob => unreachable,
        }, oid, finding.problem);
        checked = .fixed(held.items);
        break :whole &checked;
    };
    var stream: odb_mod.ObjectStream = undefined;
    try db.writeStream(io, t, size, &stream);
    stream.expected = oid;
    var finished = false;
    defer if (!finished) stream.abort(io) else stream.deinit(io);
    // The stream holds the header's size: a byte past it fails the write,
    // one short of it `finish`.
    _ = content.streamRemaining(stream.writer()) catch |err| switch (err) {
        error.ReadFailed => switch (body.settle(error.ReadFailed)) {
            error.Canceled => return error.Canceled,
            error.ReadFailed => return .corrupt,
        },
        error.WriteFailed => switch (stream.failure orelse error.CorruptLooseObject) {
            error.CorruptLooseObject => return .corrupt,
            else => |e| return e,
        },
    };
    _ = stream.finish(io) catch |err| switch (err) {
        error.ObjectNameMismatch, error.CorruptLooseObject => return .corrupt,
        else => |e| return e,
    };
    finished = true;
    return .written;
}

/// `err`, with the object and the problem behind it where `receive` asks.
fn refuse(receive: index_pack.Options, err: Self.Error, oid: Oid, problem: ?fsck.Problem) Self.Error {
    if (receive.diagnostics) |d| d.* = .{ .oid = oid, .problem = problem };
    return err;
}

/// The pack at base `i` that holds `oid`, downloaded and indexed through
/// index-pack, as git's `http_fetch_pack`; `false` when no pack there
/// holds it. The pack is taken off the list once it is here: one that could
/// not be had is asked for again for the next object, as git asks.
fn fromPackImpl(r: *Remote, io: Io, db: *odb_mod.Odb, i: usize, oid: Oid, receive: index_pack.Options) Self.Error!bool {
    try r.readPacks(io, i);
    const list = &r.bases.items[i].packs.?;
    const at = for (list.items, 0..) |listed, n| {
        if (try listed.index.find(oid) != null) break n;
    } else return false;
    const path = try std.mem.concat(r.arena.allocator(), u8, &.{ "/objects/pack/", list.items[at].name, ".pack" });
    const files = r.filesOf(i);
    const body = (try files.get(path)) orelse return false;
    var received = db.receivePack(io, body.reader(), receive) catch |err| {
        if (err == error.ReadFailed and body.settle(error.ReadFailed) == error.Canceled) return error.Canceled;
        return err;
    };
    // git's `index-pack --stdin` keeps nothing.
    if (received.keep) |*token| token.deinit(io);
    var listed = list.orderedRemove(at);
    listed.index.deinit();
    // The walk asks for what the pack holds next: it is to be found.
    try db.refresh(io);
    return true;
}

/// `objects/info/packs` at base `i`, once, and the index of each pack it
/// names, verified (git's `fetch_indices`). A 404 lists none; a listing that
/// fails otherwise is asked for again for the next object. A pack whose
/// index cannot be had or read is passed over, as git passes it over: a
/// stale listing names packs that are gone.
fn readPacksImpl(r: *Remote, io: Io, i: usize) Self.Error!void {
    _ = io;
    if (r.bases.items[i].packs != null) return;
    var list: std.ArrayList(Remote.Listed) = .empty;
    errdefer {
        for (list.items) |*listed| listed.index.deinit();
        list.deinit(r.gpa);
    }
    const a = r.arena.allocator();
    const files = r.filesOf(i);
    const text = if (try files.get("/objects/info/packs")) |body| try readWhole(a, body) else "";
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        // git's `parse_info_packs`: `P pack-<hex>.pack`.
        if (!std.mem.startsWith(u8, line, "P pack-") or !std.mem.endsWith(u8, line, ".pack")) continue;
        const name = line["P ".len .. line.len - ".pack".len];
        if (name.len != "pack-".len + r.kind.hexLen()) continue;
        const path = try std.mem.concat(a, u8, &.{ "/objects/pack/", name, ".idx" });
        const listed_name = try a.dupe(u8, name);
        try list.ensureUnusedCapacity(r.gpa, 1);
        const index = r.readIndex(files, path) catch |err| switch (err) {
            error.OutOfMemory, error.Canceled => |e| return e,
            else => |e| {
                r.bases.items[i].passed_over = e;
                continue;
            },
        };
        list.appendAssumeCapacity(.{ .name = listed_name, .index = index orelse continue });
    }
    r.bases.items[i].packs = list;
}

/// The pack index at `path`, `null` where there is none.
fn readIndexImpl(r: *Remote, files: *smart_http.Files, path: []const u8) Self.Error!?pack.Index {
    const body = (try files.get(path)) orelse return null;
    // `parse` takes the bytes, whether it reads them or not.
    return try pack.Index.parse(r.gpa, r.kind, try readWhole(r.gpa, body));
}

/// The alternates the repository names, once: `objects/info/http-alternates`,
/// else `objects/info/alternates`, as git's `fetch_alternates` reads them.
/// A second request that fails, a 404 aside, names none for now: they are
/// asked for again when the next object is not found.
fn readAlternatesImpl(r: *Remote, io: Io) Self.Error!void {
    if (r.alternates_read) return;
    r.alternates_read = true;
    const a = r.arena.allocator();
    var http_specific = true;
    var text: []const u8 = "";
    // A request that fails, or an empty file, moves on to `alternates`.
    if (r.files.get("/objects/info/http-alternates")) |found| {
        if (found) |body| text = readWhole(a, body) catch |err| switch (err) {
            error.ConnectionFailed => "",
            else => |e| return e,
        };
    } else |err| switch (err) {
        error.OutOfMemory, error.Canceled => |e| return e,
        else => {},
    }
    if (text.len == 0) {
        http_specific = false;
        const found = r.files.get("/objects/info/alternates") catch |err| switch (err) {
            error.OutOfMemory, error.Canceled => |e| return e,
            else => {
                r.alternates_read = false;
                return;
            },
        };
        const body = found orelse return;
        text = readWhole(a, body) catch |err| switch (err) {
            error.ConnectionFailed => {
                r.alternates_read = false;
                return;
            },
            else => |e| return e,
        };
    }
    const base = r.url;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line_with_rest| {
        // git reads only lines that end in a newline.
        if (lines.index == null and !std.mem.endsWith(u8, text, "\n")) break;
        var line = line_with_rest;
        var server_len: usize = 0;
        var okay = false;
        if (std.mem.startsWith(u8, line, "/")) {
            // The same server, this path on it.
            if (std.mem.find(u8, base, "://")) |colon_ss| {
                server_len = std.mem.findScalarPos(u8, base, colon_ss + 3, '/') orelse base.len;
                okay = true;
            }
        } else if (std.mem.startsWith(u8, line, "../")) {
            // One more `../` than paths dropped from the base: borrowing
            // from a neighbour takes `../../`.
            line = line[3..];
            server_len = base.len;
            while (line.len > 2 and std.mem.startsWith(u8, line, "../")) {
                server_len -|= 1;
                while (server_len != 0 and base[server_len - 1] != '/') server_len -= 1;
                line = line[3..];
            }
            const colon = std.mem.findScalar(u8, base, ':') orelse 0;
            // If the server got removed, give up.
            okay = colon + 3 < server_len;
        } else if (http_specific) {
            const colon = std.mem.findScalar(u8, line, ':');
            const slash = std.mem.findScalar(u8, line, '/');
            okay = colon != null and slash != null and colon.? < slash.?;
        }
        if (!okay) continue;
        const target = try std.mem.concat(a, u8, &.{ base[0..server_len], line });
        if (!std.mem.endsWith(u8, target, "objects")) {
            try r.warn("ignoring alternate that does not end in 'objects': {f}", .{url_mod.forMessage(target)});
            continue;
        }
        const alt = target[0 .. target.len - "objects".len];
        if (!try r.alternateAllowed(alt)) continue;
        try r.warn("adding alternate object store: {f}", .{url_mod.forMessage(alt)});
        // An alternate that is no URL relic reads is passed over.
        const parsed: url_mod.Url = (url_mod.Url.parse(alt) catch null) orelse continue;
        const files = try r.options.network.openFiles(r.gpa, io, parsed, r.options.http);
        errdefer {
            var f = files;
            f.deinit(io);
        }
        try r.bases.append(r.gpa, .{ .url = std.mem.trimEnd(u8, alt, "/"), .files = files });
    }
}

/// git's `is_alternate_allowed`: only under `http.followRedirects=true`,
/// and only over a transport `protocol.allow` lets an alternate use. ftp
/// and ftps, which git reaches through curl, relic does not speak.
fn alternateAllowedImpl(r: *Remote, alt: []const u8) Self.Error!bool {
    if (r.files.follow_redirects != .always) {
        try r.warn("alternate disabled by http.followRedirects: {f}", .{url_mod.forMessage(alt)});
        return false;
    }
    const scheme = for ([_][]const u8{ "http", "https", "ftp", "ftps" }) |name| {
        if (std.mem.startsWith(u8, alt, name) and std.mem.startsWith(u8, alt[name.len..], "://")) break name;
    } else {
        try r.warn("ignoring alternate with unknown protocol: {f}", .{url_mod.forMessage(alt)});
        return false;
    };
    var from = r.options.policy;
    from.from_user = false;
    if (!policy.allowed(scheme, from)) {
        try r.warn("ignoring alternate with restricted protocol: {f}", .{url_mod.forMessage(alt)});
        return false;
    }
    if (scheme[0] == 'f') {
        try r.warn("ignoring alternate over {s}, which relic does not speak: {f}", .{ scheme, url_mod.forMessage(alt) });
        return false;
    }
    return true;
}

fn warnImpl(r: *Remote, comptime format: []const u8, args: anytype) Allocator.Error!void {
    const to = r.options.warnings orelse return;
    try warning.note(to, .{ .dumb_alternate = try r.arena.allocator().print(format, args) });
}
