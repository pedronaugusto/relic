//! Moving LFS objects between this repository's store and a remote's, as
//! git-lfs moves them: the batch API and the basic transfer adapter.
//!
//! A transfer asks the server first. One `POST <endpoint>/objects/batch`
//! names up to `lfs.transfer.batchSize` objects — their SHA-256 and size —
//! and the operation, and the server answers each with the actions that
//! move it: a URL to `GET` for a download, a URL to `PUT` and perhaps one to
//! verify for an upload, each with headers of its own, or an error of the
//! object's own. An upload the server answers with no actions is one it
//! already has. The transfers then run `lfs.concurrenttransfers` at a time
//! on the caller's `Io`; a download is streamed into the store under its
//! SHA-256 and kept only when the name comes out right, and an upload is
//! streamed out of the store.
//!
//! Failure is git-lfs's. A request that cannot be made at all, and a
//! transfer the server refuses — any status but a success, save 422 on an
//! upload — are tried again, up to `lfs.transfer.maxretries` times per
//! object, each time with a fresh batch, after a wait that starts at a
//! quarter of a second and doubles up to `lfs.transfer.maxretrydelay`
//! seconds; a `Retry-After` the server sends is waited instead, unless it is
//! longer than `lfs.transfer.maxRetryTime`. A batch the server answers with
//! 429 is waited on the same way; any other failed batch fails its objects,
//! as git-lfs fails them. What failed is in the outcome, object by object;
//! the operation itself fails only when it cannot go on at all.
//!
//! A custom transfer adapter (`custom.zig`) moves the objects when the
//! batch answer names one the configuration has, the adapters being
//! offered in the request, or with no batch at all when
//! `lfs.<url>.standalonetransferagent` names one: its processes are
//! started before the transfers and handed them one at a time.
//!
//! A remote whose server speaks git-lfs's pure-ssh protocol gets the same
//! batches and transfers over it instead, one connection per worker, as
//! git-lfs's `ssh` adapter moves them (`lfsssh.zig`).
//!
//! A remote on this machine has no API. Its store is found through its own
//! configuration and objects are copied between the two stores directly,
//! which is what git-lfs's `lfs-standalone-file` adapter does for one.
//!
//! Above the transfers: `Fetcher`, which is what checkout calls for the
//! objects it found missing; `fetch`, which brings the objects the trees at
//! some refs — or their whole history — point at, as `git lfs fetch` does;
//! `pull`, which fetches and then puts the content in place of the pointers
//! in the working tree, as `git lfs pull` does; and `pushObjects`, which
//! uploads the objects the commits a push sends point at, as git-lfs's
//! pre-push hook does.

const ErrorNamespace = @This();
const transfer = @This();

const std = @import("std");
const core = @import("relic_core");
const decimal = core.text.decimal;
const date = core.text.date;
const shakedown = @import("shakedown");
const aegis = @import("aegis");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const http = std.http;

const hash = core.hash;
const object_mod = core.object;
const odb_mod = core.odb;
const index_mod = core.index;
const repo_mod = core.repo;
const fs = core.fs.engine;
const worktree = core.worktree.engine;
const lfs = @import("lfs.zig");
const lfs_input = @import("input.zig");
const lfsapi = @import("api.zig");
const lfs_settings = @import("settings.zig");
const object_walk = core.walk.object.walk;
const progress_mod = core.report.progress;
const time_text = @import("time_text.zig");
const strand = @import("strand");
const lfsssh = @import("ssh.zig");
const custom = @import("custom.zig");
const byte_order = core.text.order;
const remote_mod = core.wire.remote;
const url_mod = core.wire.url;
const rev_walk = core.walk.engine;
const diff_mod = core.diff;
const config_mod = core.config;

const Oid = hash.Oid;
const Repository = repo_mod.Repository;

/// Errors from a transfer that could not go on. A transfer that went on
/// and failed for some objects is not one of these; the outcome says which.
pub const Error = error{
    /// The server's answer to a batch did not parse, or named a hash other
    /// than SHA-256.
    MalformedResponse,
    /// A batch the server refused: `Server.client.message` holds its
    /// status and reason.
    LfsBatchFailed,
    /// A remote on this machine whose repository does not open.
    LfsLocalRemoteUnreadable,
    /// The server chose a transfer adapter relic does not have: `tus`, or a
    /// name the configuration does not define for the direction.
    LfsTransferUnsupported,
} || custom.Error || lfsapi.Error || lfs.Store.InstallError || lfs.Store.OpenError || Io.ConcurrentError ||
    Io.File.ReadPositionalError || Io.File.WritePositionalError || Io.File.SetLengthError;

/// An object to move.
pub const Object = struct {
    oid: [64]u8,
    size: u64,
    /// A path the object is at, for a message. Borrowed.
    name: []const u8 = "",

    /// The object a pointer names.
    pub fn of(p: lfs.Pointer, name: []const u8) Object {
        return .{ .oid = p.oid, .size = p.size, .name = name };
    }

    fn asPointer(o: Object) lfs.Pointer {
        return .{ .oid = o.oid, .size = o.size };
    }
};

/// What happened to one object.
pub const Result = struct {
    oid: [64]u8,
    size: u64,
    name: []const u8,
    status: Status, // an object's outcome, every value final; the latest attempt's is kept
    /// Why it failed: the server's words, or the transfer's.
    message: ?[]const u8 = null,

    /// The object's fate.
    pub const Status = enum {
        /// Moved.
        transferred,
        /// Already where it was going: in the store, or on the server.
        present,
        /// The server answered for the object with an error of its own —
        /// it does not have it, or will not take it.
        refused,
        /// Every attempt failed.
        failed,
        /// An upload of an object the store does not have and the server
        /// lacks, which git-lfs refuses unless `lfs.allowincompletepush`.
        missing,
    };

    /// Whether the object did not get where it was going.
    pub fn isFailure(r: Result) bool {
        return switch (r.status) {
            .transferred, .present => false,
            else => true,
        };
    }
};

/// What a transfer did, object by object.
pub const Outcome = struct {
    pub const Error = ErrorNamespace.Error;

    arena: std.heap.ArenaAllocator,
    results: []Result,
    /// The name of the error the sweep of `lfs/tmp` ended in, when it
    /// failed; the transfer itself did not, as git-lfs's does not.
    sweep_failed: ?[]const u8 = null,

    /// Release everything.
    pub fn deinit(o: *Outcome) void {
        o.arena.deinit();
        o.* = undefined;
    }

    /// How many objects did not get where they were going.
    pub fn failures(o: *const Outcome) usize {
        var n: usize = 0;
        for (o.results) |r| {
            if (r.isFailure()) n += 1;
        }
        return n;
    }

    /// The result for `oid`, or `null`.
    pub fn find(o: *const Outcome, oid: []const u8) ?*const Result {
        for (o.results) |*r| {
            if (std.mem.eql(u8, &r.oid, oid)) return r;
        }
        return null;
    }
};

/// How a transfer runs.
pub const Options = struct {
    /// The ref the objects are for, sent in the batch as git-lfs sends it —
    /// `refs/heads/main` — so a server that scopes access by branch can.
    /// A download with none names `Server.download_ref`, as git-lfs's
    /// downloads all name the current branch's.
    ref: ?[]const u8 = null,
    /// Where `lfs_objects` and `lfs_bytes` events go. They are sent from
    /// the calling task.
    progress: ?progress_mod.Progress = null,
    /// How many transfers run at once. `lfs.concurrenttransfers` when
    /// `null`, which is eight unless set.
    concurrency: ?u32 = null,
};

/// The batch API's settings, read as git-lfs reads them.
const Limits = struct {
    batch_size: usize,
    max_retries: u32,
    max_retry_delay: Seconds,
    max_retry_time: Seconds,
    max_verifies: u32,
    concurrency: u32,
    allow_incomplete_push: bool,
    /// The adapters the batch request offers beside `basic`.
    transfers: []const []const u8 = &.{},

    fn read(settings: *const lfs_settings.Settings, options: Options) Limits {
        const retries = settings.getInt("lfs.transfer.maxretries", 8);
        const delay = settings.getInt("lfs.transfer.maxretrydelay", 10);
        const retry_time = settings.getInt("lfs.transfer.maxretrytime", 300);
        const verifies = settings.getInt("lfs.transfer.maxverifies", 3);
        const batch = settings.getInt("lfs.transfer.batchsize", 100);
        const concurrent = settings.getInt("lfs.concurrenttransfers", 8);
        return .{
            .batch_size = if (batch > 0) std.math.cast(usize, batch) orelse std.math.maxInt(usize) else 100,
            .max_retries = if (retries >= 1) @intCast(@min(retries, 1000)) else 8,
            .max_retry_delay = .fromRaw(if (delay >= 0) @intCast(@min(delay, 3600)) else 10),
            .max_retry_time = .fromRaw(if (retry_time >= 1) @intCast(@min(retry_time, 86400)) else 300),
            .max_verifies = @intCast(@max(3, @min(verifies, 100))),
            .concurrency = options.concurrency orelse (if (concurrent >= 1) @intCast(@min(concurrent, 256)) else 8),
            .allow_incomplete_push = settings.getBool("lfs.allowincompletepush", false),
        };
    }

    /// How long to wait before retry `attempt`: the server's `Retry-After`
    /// when it gave one, else the backoff. `null` when the server asks for
    /// longer than `lfs.transfer.maxRetryTime`, and the transfer fails, as
    /// git-lfs fails it.
    fn retryDelay(l: Limits, attempt: u32, after: ?Io.Duration) ?Nanos {
        const asked = after orelse return l.backoff(attempt).convert(.nanosecond, i96, .exact);
        const wait: Nanos = .fromIoDuration(asked, .exact);
        if (wait.compare(l.max_retry_time.convert(.nanosecond, i96, .exact)) == .gt) return null;
        return wait;
    }

    /// git-lfs's backoff: a quarter of a second, doubled each retry, up to
    /// the most it may wait.
    fn backoff(l: Limits, attempt: u32) Millis {
        if (attempt == 0) return .fromRaw(0);
        const most = l.max_retry_delay.convert(.millisecond, u64, .exact);
        const shift: u6 = @intCast(@min(attempt - 1, 40));
        const delay: Millis = .fromRaw(@as(u64, 250) << shift);
        return if (delay.compare(most) == .gt) most else delay;
    }

    const Seconds = aegis.units.Duration(.second, u32);
    const Millis = aegis.units.Duration(.millisecond, u64);
    /// std's nanoseconds, which hold every wait above exactly.
    const Nanos = aegis.units.Duration(.nanosecond, i96);
};

//=====================================================================
// The batch API's JSON
//=====================================================================

/// A batch answer, read as git-lfs's Go reads it (`tq.BatchResponse`), its
/// objects checked: none of them `null`.
pub const BatchResponse = struct {
    transfer: []const u8 = "",
    objects: []const BatchObject = &.{},
    hash_algo: []const u8 = "",
};

/// One object of a batch answer (`tq.Transfer`).
pub const BatchObject = struct {
    /// Read as git-lfs reads it; nothing uses it.
    name: []const u8 = "",
    oid: []const u8 = "",
    size: i64 = 0,
    authenticated: bool = false,
    actions: ActionSet = .{ .items = &.{} },
    /// What the API called `actions` before it was renamed; git-lfs still
    /// reads it.
    _links: ActionSet = .{ .items = &.{} },
    @"error": ?ObjectError = null,
    /// Read as git-lfs reads it; nothing uses it.
    path: []const u8 = "",

    /// Written as git-lfs's Go writes `tq.Transfer`: every member but
    /// `size` left out when it is empty.
    pub const strand = .{ .fields = .{
        .name = .{ .omit = .default_value },
        .oid = .{ .omit = .default_value },
        .authenticated = .{ .omit = .default_value },
        .actions = .{ .omit = .default_value },
        ._links = .{ .omit = .default_value },
        .@"error" = .{ .omit = .null_value },
        .path = .{ .omit = .default_value },
    } };

    /// The action named `rel`, from `actions` or else `_links`, as git-lfs's
    /// `Transfer.Rel` finds it.
    pub fn action(o: *const BatchObject, rel: Rel) ?Action {
        inline for (.{ o.actions, o._links }) |set| {
            for (set.items) |kv| if (std.mem.eql(u8, kv.key, @tagName(rel))) return kv.value;
        }
        return null;
    }
};

/// The actions an object may carry.
pub const Rel = enum { download, upload, verify };

/// An object's actions by name, as Go's `map[string]*Action` holds them.
/// `parseBatch` refuses one that is `null`, which git-lfs would dereference.
pub const ActionSet = strand.core.Pairs([]const u8, ?Action);

/// One action: where to go, and what to say when there (`tq.Action`).
pub const Action = struct {
    href: []const u8 = "",
    header: lfsapi.HeaderMap = .{ .items = &.{} },
    /// When the action stops working, or how many seconds after the answer.
    /// With `lfsapi.Options.now`, an action that expires within five
    /// seconds of it is not used, and the object gets a fresh batch, as
    /// git-lfs does; without it, a refused action gets one.
    expires_at: time_text.GoTime = .{},
    expires_in: i64 = 0,
    /// Over git-lfs's pure-ssh protocol: what the server named the object
    /// and the transfer by, handed back with each request for it. Never
    /// read from JSON, as git-lfs's `json:"-"`.
    id: ?[]const u8 = null,
    token: ?[]const u8 = null,
    /// Written as git-lfs's Go writes `tq.Action`: `header` and
    /// `expires_in` left out when empty, `expires_at` always there.
    pub const strand = .{ .fields = .{
        .header = .{ .omit = .default_value },
        .expires_in = .{ .omit = .default_value },
        .id = .{ .skip_decode = true, .skip_encode = true },
        .token = .{ .skip_decode = true, .skip_encode = true },
    } };

    /// Whether the action, answered at `now`, expires within five seconds
    /// of it.
    pub fn expiredAt(a: Action, now: Io.Timestamp) bool {
        return lfsapi.expiresWithin(now, a.expires_in, a.expires_at, 5);
    }

    /// Errors from `headers`.
    pub const HeadersError = Allocator.Error || error{InvalidHttpHeader};

    /// The action's headers, checked.
    pub fn headers(a: Action, arena: Allocator) HeadersError![]const http.Header {
        return lfsapi.headersOf(arena, a.header);
    }
};

/// An object's own error in a batch answer.
pub const ObjectError = struct {
    code: i64 = 0,
    message: []const u8 = "",
};

/// Errors from `parseBatch`.
pub const ParseBatchError = Allocator.Error || error{MalformedResponse};

/// Read a batch answer. Every string is allocated in `arena`. An answer that
/// does not parse, whose objects are not named by a SHA-256, or that names
/// another hash algorithm, is `error.MalformedResponse`.
pub fn parseBatch(arena: Allocator, answer: lfsapi.Unparsed) ParseBatchError!BatchResponse {
    // The answer as Go holds it: `[]*Transfer`, whose elements may be nil.
    const Json = struct {
        transfer: []const u8 = "",
        objects: []const ?BatchObject = &.{},
        hash_algo: []const u8 = "",
    };
    const parsed = try lfsapi.parseJson(Json, arena, answer, .http);
    if (parsed.hash_algo.len != 0 and !std.mem.eql(u8, parsed.hash_algo, "sha256")) return error.MalformedResponse;
    const objects = try arena.alloc(BatchObject, parsed.objects.len);
    for (parsed.objects, objects) |entry, *to| {
        // A `null` object or action is one git-lfs would dereference.
        const o = entry orelse return error.MalformedResponse;
        if (!isOid(o.oid)) return error.MalformedResponse;
        for ([_]ActionSet{ o.actions, o._links }) |set| for (set.items) |kv| {
            if (kv.value == null) return error.MalformedResponse;
        };
        to.* = o;
    }
    return .{ .transfer = parsed.transfer, .objects = objects, .hash_algo = parsed.hash_algo };
}

fn isOid(text: []const u8) bool {
    if (text.len != 64) return false;
    for (text) |c| switch (c) {
        '0'...'9', 'a'...'f' => {},
        else => return false,
    };
    return true;
}

/// A batch request as a server reads it (git-lfs's `tq.batchRequest`).
pub const BatchRequest = struct {
    operation: []const u8 = "",
    /// The transfer adapters the client offers; none means `basic`.
    transfers: []const []const u8 = &.{},
    ref: ?struct { name: []const u8 = "" } = null,
    objects: []const RequestObject = &.{},
    hash_algo: []const u8 = "",
};

/// One object a batch request names.
pub const RequestObject = struct {
    oid: []const u8 = "",
    size: i64 = 0,
};

/// Errors from `parseBatchRequest`.
pub const ParseBatchRequestError = Allocator.Error || error{MalformedResponse};

/// Read a batch request as git-lfs's Go reads JSON; one that does not
/// parse, or names an object `null`, is `error.MalformedResponse`. Strings
/// are allocated in `arena`.
pub fn parseBatchRequest(arena: Allocator, request: lfsapi.Unparsed) ParseBatchRequestError!BatchRequest {
    const Json = struct {
        operation: []const u8 = "",
        transfers: []const []const u8 = &.{},
        ref: ?struct { name: []const u8 = "" } = null,
        objects: []const ?RequestObject = &.{},
        hash_algo: []const u8 = "",
    };
    const parsed = try lfsapi.parseJson(Json, arena, request, .program);
    const objects = try arena.alloc(RequestObject, parsed.objects.len);
    for (parsed.objects, objects) |entry, *to| to.* = entry orelse return error.MalformedResponse;
    return .{
        .operation = parsed.operation,
        .transfers = parsed.transfers,
        .ref = if (parsed.ref) |r| .{ .name = r.name } else null,
        .objects = objects,
        .hash_algo = parsed.hash_algo,
    };
}

/// Errors from `writeBatch`.
pub const WriteBatchError = strand.json.WriteError(BatchResponse);

/// A batch answer, as git-lfs's Go writes `tq.BatchResponse`.
pub fn writeBatch(w: *Io.Writer, answer: BatchResponse) WriteBatchError!void {
    return strand.json.write(w, answer, .{});
}

/// The body of a batch request, as git-lfs writes it: the operation, the
/// objects, the ref, and the hash algorithm; the transfer adapters are left
/// out, which means `basic`.
pub fn writeBatchRequest(w: *Io.Writer, operation: lfsapi.Operation, objects: []const Object, ref: ?[]const u8) Io.Writer.Error!void {
    return writeBatchRequestOffering(w, operation, objects, ref, &.{});
}

/// A batch request offering the custom adapters `transfers` beside
/// `basic`, as git-lfs offers the adapters it has; with none, as
/// `writeBatchRequest` writes it.
pub fn writeBatchRequestOffering(w: *Io.Writer, operation: lfsapi.Operation, objects: []const Object, ref: ?[]const u8, transfers: []const []const u8) Io.Writer.Error!void {
    var s: std.json.Stringify = .{ .writer = w };
    try s.beginObject();
    try s.objectField("operation");
    try s.write(@tagName(operation));
    try s.objectField("objects");
    try s.beginArray();
    for (objects) |o| {
        try s.beginObject();
        try s.objectField("oid");
        try s.write(&o.oid);
        try s.objectField("size");
        try s.write(o.size);
        try s.endObject();
    }
    try s.endArray();
    if (transfers.len != 0) {
        try s.objectField("transfers");
        try s.beginArray();
        try s.write("basic");
        for (transfers) |t| try s.write(t);
        try s.endArray();
    }
    try s.objectField("ref");
    try s.beginObject();
    if (ref) |name| {
        try s.objectField("name");
        try s.write(name);
    }
    try s.endObject();
    try s.objectField("hash_algo");
    try s.write("sha256");
    try s.endObject();
}

//=====================================================================
// Transfers
//=====================================================================

/// Download `objects` into the repository's store. An object already there
/// is not asked for.
pub fn download(io: Io, server: *lfsapi.Server, objects: []const Object, options: Options) transfer.Error!Outcome {
    return run(io, server, .download, objects, options);
}

/// Upload `objects` from the repository's store. An object the server
/// already has is not sent.
pub fn upload(io: Io, server: *lfsapi.Server, objects: []const Object, options: Options) transfer.Error!Outcome {
    return run(io, server, .upload, objects, options);
}

/// One object's transfer, for a worker.
const Job = struct {
    result: *Result,
    action: Action,
    verify: ?Action,
    authenticated: bool,
    /// Moved by the custom adapter's processes.
    custom: bool = false,
    /// With no action: a standalone agent's.
    standalone: bool = false,
};

/// What a worker says to the task that started it.
const Event = union(enum) {
    bytes: u64,
    /// Bytes of an attempt that failed, taken back off.
    unsent: u64,
    object: void,
    worker_done: void,
};

const Run = struct {
    const Claims = aegis.units.Count(Job, usize);
    const Claimed = aegis.Atomic(Claims);

    operation_io: Io,
    server: *lfsapi.Server,
    operation: lfsapi.Operation,
    /// git-lfs's pure-ssh protocol, when the remote speaks it.
    ssh: ?*lfsssh.Transfer = null,
    /// A custom adapter's processes, one per worker.
    agents: []const *custom.Agent = &.{},
    /// The store's directory, absolute: where an upload's file is named.
    store_base: []const u8 = "",
    options: Options,
    limits: Limits,
    /// Where what outlives a job is kept: messages and fresh actions.
    arena: aegis.BlockingGuarded(Allocator),
    jobs: []Job,
    /// How many jobs the workers have claimed: each takes the next by its
    /// index until none is left.
    next: Claimed = Claimed.init(Claims.fromRaw(0)),
    events: ?*Io.Queue(Event) = null,
    /// The first error that stops every worker.
    fatal: aegis.BlockingGuarded(?Error) = .init(null),
    total_bytes: u64 = 0,
    done_bytes: u64 = 0,
    done_objects: u64 = 0,
    total_objects: u64 = 0,
    /// Told of an upload's bytes as they go out.
    bytes_sent: lfsapi.Client.BytesSent = .{ .vtable = &.{ .add = addBytes, .takeBack = takeBackBytes } },

    fn io(r: *const Run) Io {
        return r.operation_io;
    }

    fn setFatal(r: *Run, err: Error) void {
        var guard = r.fatal.acquireUncancelable(r.io());
        defer guard.deinit(r.io());
        if (guard.value().* == null) guard.value().* = err;
    }

    fn failure(r: *Run) ?Error {
        var guard = r.fatal.acquireUncancelable(r.io());
        defer guard.deinit(r.io());
        return guard.value().*;
    }

    fn dupe(r: *Run, bytes: []const u8) Allocator.Error![]const u8 {
        var guard = r.arena.acquireUncancelable(r.io());
        defer guard.deinit(r.io());
        return guard.value().dupe(u8, bytes);
    }

    fn print(r: *Run, comptime fmt: []const u8, args: anytype) Allocator.Error![]const u8 {
        var guard = r.arena.acquireUncancelable(r.io());
        defer guard.deinit(r.io());
        return guard.value().print(fmt, args);
    }

    /// What the server or the program last said about a failure, kept.
    fn message(r: *Run) Allocator.Error![]const u8 {
        var guard = r.arena.acquireUncancelable(r.io());
        defer guard.deinit(r.io());
        return r.server.client.message(r.io(), guard.value().*);
    }

    /// Say something to the calling task: through the queue from a worker,
    /// or straight to the caller's `Progress` when this is the calling task.
    /// A calling task that was canceled hears nothing more.
    fn say(r: *Run, event: Event) void {
        if (r.events) |q| {
            // glint-ignore: Z026 -- closed by a calling task that was canceled, which hears nothing more
            q.putOneUncancelable(r.io(), event) catch |err| switch (err) {
                error.Closed => {},
            };
            return;
        }
        r.hear(event);
    }

    fn hear(r: *Run, event: Event) void {
        switch (event) {
            .bytes => |n| {
                r.done_bytes += n;
                progress_mod.Progress.emit(r.options.progress, .{ .lfs_bytes = .{ .done = r.done_bytes, .total = r.total_bytes } });
            },
            .unsent => |n| {
                r.done_bytes -|= n;
                progress_mod.Progress.emit(r.options.progress, .{ .lfs_bytes = .{ .done = r.done_bytes, .total = r.total_bytes } });
            },
            .object => {
                r.done_objects += 1;
                progress_mod.Progress.emit(r.options.progress, .{ .lfs_objects = .{ .done = r.done_objects, .total = r.total_objects } });
            },
            .worker_done => {},
        }
    }
};

/// git-lfs's reference directories: the `lfs/objects` beside each object
/// directory the repository's alternates name — what `git clone
/// --reference` and `--shared` leave — where one is there. A relative path
/// is taken from `objects`, as git takes it.
fn referenceDirs(arena: Allocator, io: Io, store: *const lfs.Store, alternates: []const []const u8) (Allocator.Error || Io.Cancelable)![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (alternates) |path| {
        const line = std.mem.trimEnd(u8, path, "/");
        const parent = std.Io.Dir.path.dirname(line) orelse continue;
        const dir = if (std.Io.Dir.path.isAbsolute(parent))
            try arena.print("{s}/lfs/objects", .{parent})
        else
            try arena.print("objects/{s}/lfs/objects", .{parent});
        const stat = fs.statFollowing(io, store.base.get(), dir) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => continue,
        };
        if (stat.kind == .directory) try out.append(arena, dir);
    }
    return out.items;
}

/// Put the object in the store from the first reference directory that
/// has it at its size — a hard link, or a copy where one cannot be made —
/// as git-lfs's `LinkOrCopyFromReference` does before it asks a server.
/// A copy is checked against its name on the way in. One that cannot be
/// linked or copied is left for the server, as git-lfs leaves it.
fn fromReference(io: Io, store: *const lfs.Store, references: []const []const u8, pointer: *const lfs.Pointer) Error!bool {
    if (references.len == 0) return false;
    var object_buf: [lfs.Store.max_path]u8 = undefined;
    const object_path = try store.objectPath(&object_buf, &pointer.oid);
    for (references) |dir| {
        var ref_buf: [lfs.Store.max_path]u8 = undefined;
        // A path past the system's longest is one no reference directory
        // holds an object at, as a stat of it would answer.
        const printed: ?[]const u8 = std.mem.print(&ref_buf, "{s}/{s}/{s}/{s}", .{ dir, pointer.oid[0..2], pointer.oid[2..4], &pointer.oid }) catch null;
        const ref_path = printed orelse continue;
        const stat = fs.statFollowing(io, store.base.get(), ref_path) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => continue,
        };
        if (stat.kind != .file or stat.size != pointer.size) continue;
        try store.makeDirs(io, std.Io.Dir.path.dirnamePosix(object_path).?);
        if (fs.hardLink(io, store.base.get(), ref_path, object_path)) {
            return true;
        } else |err| if (err == error.Canceled) return error.Canceled;
        const file = store.base.get().openFile(io, ref_path, .{}) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => continue,
        };
        defer file.close(io);
        var buf: [64 * 1024]u8 = undefined;
        var reader = lfs_input.stream(io, file, &buf);
        _ = store.install(io, &reader.interface, pointer) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => continue,
        };
        return true;
    }
    return false;
}

fn run(io: Io, server: *lfsapi.Server, operation: lfsapi.Operation, objects: []const Object, given: Options) Error!Outcome {
    var outcome = try runTransfers(io, server, operation, objects, given);
    // git-lfs sweeps its temporary files when a command ends.
    if (server.client.options.now) |now| {
        sweepTmp(server.gpa, io, server.store(), now) catch |err| {
            if (err == error.Canceled) {
                outcome.deinit();
                return error.Canceled;
            }
            outcome.sweep_failed = @errorName(err);
        };
    }
    return outcome;
}

/// Errors from sweeping `lfs/tmp`.
pub const SweepError = Allocator.Error || Io.Dir.OpenError || Io.Dir.Iterator.Error || Io.Dir.StatFileError || Io.Dir.DeleteFileError || error{NameTooLong};

/// git-lfs's sweep of `lfs/tmp` at `now`, in seconds since the epoch: a
/// file named `<oid>-…` whose object the store has goes, and so does any
/// other file last changed more than an hour before, except in a
/// directory under it changed within the hour, whose files may be links
/// something is still using. Directories stay.
pub fn sweepTmp(gpa: Allocator, io: Io, store: *const lfs.Store, now_at: Io.Timestamp) transfer.SweepError!void {
    const now = date.instant(now_at);
    var path_buf: [lfs.Store.max_path]u8 = undefined;
    const tmp_path = std.mem.print(&path_buf, "{s}/tmp", .{store.root}) catch return error.NameTooLong;
    var tmp = store.base.get().openDir(io, tmp_path, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return,
        else => |e| return e,
    };
    defer tmp.close(io);
    var walker = try tmp.walk(gpa);
    defer walker.deinit();
    const hour = date.spanHours(1);
    while (try walker.next(io)) |entry| {
        if (entry.kind == .directory) continue;
        const name = entry.basename;
        if (name.len > 65 and name[64] == '-') {
            var object_buf: [lfs.Store.max_path]u8 = undefined;
            const object_path = store.objectPath(&object_buf, name[0..64]) catch |err| switch (err) {
                // No object is stored under a path too long to name, so
                // none has finished: the entry is left to the steps below.
                error.NameTooLong => null,
            };
            if (object_path) |path| {
                if (store.base.get().statFile(io, path, .{})) |st| {
                    if (st.kind != .directory) {
                        try tmp.deleteFile(io, entry.path);
                        continue;
                    }
                } else |err| if (err == error.Canceled) return error.Canceled;
            }
        }
        if (std.Io.Dir.path.dirname(entry.path)) |parent| {
            const dir_stat = tmp.statFile(io, parent, .{}) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                else => continue,
            };
            if (date.instant(dir_stat.mtime).saturatingDurationTo(now).compare(hour) != .gt) continue;
        }
        const st = tmp.statFile(io, entry.path, .{}) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => continue,
        };
        if (date.instant(st.mtime).saturatingDurationTo(now).compare(hour) == .gt) try tmp.deleteFile(io, entry.path);
    }
}

fn runTransfers(io: Io, server: *lfsapi.Server, operation: lfsapi.Operation, objects: []const Object, given: Options) Error!Outcome {
    const gpa = server.gpa;
    // A download names the ref git-lfs names, whatever it is for.
    var options = given;
    if (options.ref == null and operation == .download) options.ref = server.download_ref;
    var outcome: Outcome = .{ .arena = .init(gpa), .results = &.{} };
    errdefer outcome.arena.deinit();
    const arena = outcome.arena.allocator();

    // One result per object, the first name each is known by.
    var results: std.ArrayList(Result) = .empty;
    {
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        defer seen.deinit(gpa);
        for (objects) |*o| {
            const gop = try seen.getOrPut(gpa, &o.oid);
            if (gop.found_existing) continue;
            try results.append(arena, .{ .oid = o.oid, .size = o.size, .name = try arena.dupe(u8, o.name), .status = .failed });
        }
    }
    outcome.results = try results.toOwnedSlice(arena);
    const store = server.store();

    // A download of what the store has, or a reference directory has, or
    // of a pointer to nothing, moves nothing.
    var pending: std.ArrayList(usize) = .empty;
    var missing_here: std.ArrayList(bool) = .empty;
    try missing_here.resize(arena, outcome.results.len);
    const references: []const []const u8 = if (operation == .download) try referenceDirs(arena, io, store, server.alternates.paths) else &.{};
    for (outcome.results, 0..) |*r, i| {
        const pointer = Object.asPointer(.{ .oid = r.oid, .size = r.size });
        var here = try store.contains(io, &pointer);
        if (!here and r.size != 0) here = try fromReference(io, store, references, &pointer);
        missing_here.items[i] = !here;
        if (r.size == 0 or (operation == .download and here)) {
            r.status = .present;
            continue;
        }
        try pending.append(arena, i);
    }
    if (pending.items.len == 0) return outcome;

    var limits = Limits.read(&server.settings, options);
    const endpoint = try server.client.endpoint(io, operation);
    const adapters = try custom.configured(arena, server.settings.config);
    // A standalone agent moves everything with no API at all; git-lfs's own
    // for a remote on this machine is the store-to-store copy below.
    if (try standaloneAgent(arena, server, endpoint)) |name| {
        if (custom.find(adapters, name, operation)) |adapter| {
            try runStandalone(io, server, operation, adapter, &outcome, pending.items, missing_here.items, limits, options);
            return outcome;
        }
    }
    {
        var offered: std.ArrayList([]const u8) = .empty;
        for (adapters) |a| if (a.moves(operation)) try offered.append(arena, a.name);
        limits.transfers = try offered.toOwnedSlice(arena);
    }
    if (endpoint.isLocal()) {
        try copyLocal(io, server, endpoint, operation, &outcome, pending.items, missing_here.items, limits, options);
        return outcome;
    }

    var state: Run = .{
        .operation_io = io,
        .server = server,
        .operation = operation,
        .ssh = try server.client.sshTransfer(io, operation),
        .options = options,
        .limits = limits,
        .arena = .init(arena),
        .jobs = &.{},
    };
    var jobs: std.ArrayList(Job) = .empty;
    // The custom adapter the answers chose, if one did.
    var chosen: ?custom.Adapter = null;
    aegis.assert.invariant(limits.batch_size != 0, "Limits.read gives a batch at least one long");
    var rest = pending.items;
    while (rest.len != 0) {
        const chunk = rest[0..@min(rest.len, limits.batch_size)];
        rest = rest[chunk.len..];
        try batchChunk(&state, chunk, outcome.results, missing_here.items, adapters, &chosen, &jobs);
    }
    if (jobs.items.len == 0) return outcome;
    // Each job settles one pending object's result, once.
    aegis.assert.invariant(jobs.items.len <= pending.items.len, "each job settles one pending object's result, once");
    state.jobs = try jobs.toOwnedSlice(arena);
    state.total_objects = state.jobs.len;
    for (state.jobs) |j| state.total_bytes += j.result.size;

    if (chosen) |adapter| try startAgents(&state, adapter);
    defer stopAgents(&state);
    try runJobs(&state);
    if (state.failure()) |err| return err;
    return outcome;
}

/// One batch request for the pending objects `chunk` names: what the
/// server answered becomes jobs, in the order of its answer, as git-lfs's
/// queue takes them; an object it left out, refused, or has no action for
/// is settled here. The custom adapter an answer chooses must be the one
/// any other answer chose.
fn batchChunk(
    state: *Run,
    chunk: []const usize,
    results: []Result,
    missing_here: []const bool,
    adapters: []const custom.Adapter,
    chosen: *?custom.Adapter,
    jobs: *std.ArrayList(Job),
) Error!void {
    const server = state.server;
    const operation = state.operation;
    const gpa = server.gpa;
    // On the calling task before any worker starts: held throughout.
    var guard = state.arena.acquireUncancelable(state.io());
    defer guard.deinit(state.io());
    const arena = guard.value().*;
    var wanted: std.ArrayList(Object) = .empty;
    defer wanted.deinit(gpa);
    for (chunk) |i| {
        const r = results[i];
        try wanted.append(gpa, .{ .oid = r.oid, .size = r.size, .name = r.name });
    }
    const answer = batchRequest(state.io(), server, operation, wanted.items, state.options.ref, state.limits, arena) catch |err| switch (err) {
        error.LfsBatchFailed => {
            const why = try server.client.message(state.io(), arena);
            for (chunk) |i| {
                results[i].status = .failed;
                results[i].message = why;
            }
            return;
        },
        else => |e| return e,
    };
    var by_custom = false;
    {
        const t = answer.transfer;
        if (state.ssh == null and t.len != 0 and !std.mem.eql(u8, t, "basic")) {
            const adapter = custom.find(adapters, t, operation) orelse return error.LfsTransferUnsupported;
            if (chosen.*) |c| if (!std.mem.eql(u8, c.name, adapter.name)) return error.LfsTransferUnsupported;
            chosen.* = adapter;
            by_custom = true;
        }
    }
    // The transfers go in the order of the server's answer, as
    // git-lfs's queue takes them; an object it left out fails.
    var asked: std.StringHashMapUnmanaged(usize) = .empty;
    defer asked.deinit(gpa);
    for (chunk) |i| try asked.put(gpa, &results[i].oid, i);
    var order: std.ArrayList(struct { i: usize, o: ?*const BatchObject }) = .empty;
    defer order.deinit(gpa);
    for (answer.objects) |*o| {
        const kv = asked.fetchRemove(o.oid) orelse continue;
        try order.append(gpa, .{ .i = kv.value, .o = o });
    }
    for (chunk) |i| {
        if (asked.contains(&results[i].oid)) try order.append(gpa, .{ .i = i, .o = null });
    }
    for (order.items) |entry| {
        const i = entry.i;
        const r = &results[i];
        const o = entry.o orelse {
            r.status = .failed;
            r.message = "the server's answer left the object out";
            continue;
        };
        if (o.@"error") |e| {
            r.status = .refused;
            r.message = try arena.print("[{d}] {s}", .{ e.code, e.message });
            continue;
        }
        switch (operation) {
            .download => {
                const a = o.action(.download) orelse {
                    r.status = .refused;
                    r.message = "the server has no download for the object";
                    continue;
                };
                try jobs.append(arena, .{ .result = r, .action = a, .verify = null, .authenticated = o.authenticated, .custom = by_custom });
            },
            .upload => {
                const a = o.action(.upload) orelse {
                    r.status = .present;
                    continue;
                };
                if (missing_here[i]) {
                    r.status = if (state.limits.allow_incomplete_push) .present else .missing;
                    r.message = "the object is not in the store, and the server does not have it";
                    continue;
                }
                try jobs.append(arena, .{ .result = r, .action = a, .verify = o.action(.verify), .authenticated = o.authenticated, .custom = by_custom });
            },
        }
    }
}

/// The standalone agent `lfs.<url>.standalonetransferagent` names for the
/// endpoint, else git-lfs's own for a remote on this machine.
fn standaloneAgent(arena: Allocator, server: *lfsapi.Server, endpoint: lfsapi.Endpoint) Error!?[]const u8 {
    if (try server.settings.urlGet(arena, "lfs", endpoint.url, "standalonetransferagent")) |name| {
        if (name.len != 0) return name;
    }
    return if (endpoint.isLocal()) "lfs-standalone-file" else null;
}

/// Every object through a standalone agent, which asks no server: a
/// download of each the store lacks, an upload of each it has.
fn runStandalone(
    io: Io,
    server: *lfsapi.Server,
    operation: lfsapi.Operation,
    adapter: custom.Adapter,
    outcome: *Outcome,
    pending: []const usize,
    missing_here: []const bool,
    limits: Limits,
    options: Options,
) Error!void {
    const arena = outcome.arena.allocator();
    var state: Run = .{
        .operation_io = io,
        .server = server,
        .operation = operation,
        .options = options,
        .limits = limits,
        .arena = .init(arena),
        .jobs = &.{},
    };
    var jobs: std.ArrayList(Job) = .empty;
    for (pending) |i| {
        const r = &outcome.results[i];
        if (operation == .upload and missing_here[i]) {
            r.status = if (limits.allow_incomplete_push) .present else .missing;
            r.message = "the object is not in the store";
            continue;
        }
        try jobs.append(arena, .{ .result = r, .action = .{ .href = "" }, .verify = null, .authenticated = false, .custom = true, .standalone = true });
    }
    if (jobs.items.len == 0) return;
    state.jobs = try jobs.toOwnedSlice(arena);
    state.total_objects = state.jobs.len;
    for (state.jobs) |j| state.total_bytes += j.result.size;
    try startAgents(&state, adapter);
    defer stopAgents(&state);
    try runJobs(&state);
    if (state.failure()) |err| return err;
}

/// Start the adapter's processes, `lfs.concurrenttransfers` of them or
/// one, as git-lfs starts them, each told `init`.
fn startAgents(state: *Run, adapter: custom.Adapter) Error!void {
    const server = state.server;
    const programs = server.client.options.means.programs orelse return error.ProgramsNotGranted;
    const count: u32 = if (adapter.concurrent) state.limits.concurrency else 1;
    // On the calling task before any worker starts: held throughout.
    var guard = state.arena.acquireUncancelable(state.io());
    defer guard.deinit(state.io());
    const arena = guard.value().*;
    const agents = try arena.alloc(*custom.Agent, count);
    var started: usize = 0;
    errdefer endAgents(state.io(), agents[0..started]);
    while (started < count) : (started += 1) {
        agents[started] = try custom.Agent.open(server.gpa, state.io(), programs, .{ .cwd = server.base_path, .adapter = adapter, .end_limit = server.client.options.agent_end_limit, .init = .{
            .operation = state.operation,
            .remote = server.remote,
            .concurrent = adapter.concurrent,
            .concurrent_transfers = state.limits.concurrency,
        } });
    }
    state.agents = agents;
    state.limits.concurrency = count;
    const base = try server.store().base.get().realPathFileAlloc(state.io(), ".", server.gpa);
    defer server.gpa.free(base);
    state.store_base = try arena.dupe(u8, base);
}

fn stopAgents(state: *Run) void {
    endAgents(state.io(), state.agents);
    state.agents = &.{};
}

/// End `agents`: every one is told before any is waited for, so they have
/// one limit between them.
fn endAgents(io: Io, agents: []const *custom.Agent) void {
    for (agents) |a| a.terminate(io);
    for (agents) |a| a.deinit(io);
}

/// One transfer through the worker's own process.
fn attemptCustom(moved: *Moved, worker: usize, r: *Result, action: ?Action, verify: ?Action, authenticated: bool) Error!Attempt {
    const state = moved.state;
    const server = state.server;
    const io = state.io();
    const store = server.store();
    var scratch_state: std.heap.ArenaAllocator = .init(server.gpa);
    defer scratch_state.deinit();
    const scratch = scratch_state.allocator();
    var path_buf: [lfs.Store.max_path]u8 = undefined;
    const upload_path: ?[]const u8 = if (state.operation == .upload)
        try std.Io.Dir.path.join(scratch, &.{ state.store_base, try store.objectPath(&path_buf, &r.oid) })
    else
        null;
    var request_action: ?custom.Action = null;
    if (action) |a| {
        var headers: std.ArrayList(custom.Action.Header) = .empty;
        for (a.header.items) |kv| try headers.append(scratch, .{ .name = kv.key, .value = kv.value });
        request_action = .{ .href = a.href, .header = headers.items, .expires_at = a.expires_at, .expires_in = a.expires_in };
    }
    const Progress = struct {
        pub const Self = @This();

        moved: *Moved,
        pub fn bytes(p: Self, n: u64) void {
            p.moved.add(n);
        }
    };
    const ended = state.agents[worker].transfer(io, .{
        .operation = state.operation,
        .oid = &r.oid,
        .size = r.size,
        .path = upload_path,
        .action = request_action,
    }, Progress{ .moved = moved }) catch |err| switch (err) {
        // The object fails as git-lfs's does when it cannot marshal the
        // request, with Go's words.
        error.UnwritableTime => return .{ .fail = "json: error calling MarshalJSON for type *time.Time: timezone hour outside of range [0,23]" },
        else => |e| return e,
    };
    switch (ended) {
        .failed => |f| return .{ .fail = try state.print("[{d}] {s}", .{ f.code, f.message }) },
        .done => |path| {
            if (state.operation == .upload) {
                const v = verify orelse return .ok;
                return verifyUpload(state, r, v, authenticated);
            }
            const named = path orelse return .{ .fail = "the custom transfer named no file" };
            const full = if (std.Io.Dir.path.isAbsolute(named)) named else try std.Io.Dir.path.join(scratch, &.{ server.base_path, named });
            return takeNamed(io, store, full, &.{ .oid = r.oid, .size = r.size });
        },
    }
}

/// The file at the absolute path `full`, which a custom transfer names as
/// the object `pointer` and gives up, taken into the store once its bytes
/// are found to be the object. An agent may have written it where the store
/// has it: that file stays. Any other is renamed into place, as git-lfs
/// renames it, or copied where it cannot be, from another file system or
/// through a link, and is gone afterwards.
fn takeNamed(io: Io, store: *const lfs.Store, full: []const u8, pointer: *const lfs.Pointer) Error!Attempt {
    const cwd: Io.Dir = .cwd();
    const found: lfs.Pointer = hashed: {
        const file = core.fs.disk_names.openFile(io, cwd, full, .{}) catch |err|
            return if (err == error.Canceled) error.Canceled else .{ .fail = "the custom transfer's file cannot be read" };
        defer file.close(io);
        var buf: [64 * 1024]u8 = undefined;
        var fr = lfs_input.stream(io, file, &buf);
        break :hashed lfs.hashOnly(&fr.interface) catch |err| switch (err) {
            error.ReadFailed => return fr.err.?,
        };
    };
    if (!std.mem.eql(u8, &found.oid, &pointer.oid) or found.size != pointer.size) {
        fs.removeLeftover(io, cwd, full);
        return .{ .fail = "the custom transfer's file is not the object" };
    }
    var object_buf: [lfs.Store.max_path]u8 = undefined;
    const object_path = try store.objectPath(&object_buf, &pointer.oid);
    if (try fs.sameFile(io, cwd, full, store.base.get(), object_path)) {
        try fs.adjustShared(io, store.base.get(), object_path, store.shared);
        return .ok;
    }
    if (try renamedInto(io, store, full, pointer)) return .ok;
    defer fs.removeLeftover(io, cwd, full);
    if (try store.contains(io, pointer)) return .ok;
    const file = core.fs.disk_names.openFile(io, cwd, full, .{}) catch |err|
        return if (err == error.Canceled) error.Canceled else .{ .fail = "the custom transfer's file cannot be read" };
    defer file.close(io);
    var buf: [64 * 1024]u8 = undefined;
    var fr = lfs_input.stream(io, file, &buf);
    _ = store.install(io, &fr.interface, pointer) catch |err| switch (err) {
        error.LfsObjectMismatch => return .{ .fail = "the custom transfer's file is not the object" },
        error.ReadFailed => return fr.err.?,
        else => |e| return e,
    };
    return .ok;
}

/// Whether the file at `full` was renamed to the object's own name. One
/// that is a link is not: what it leads to may be anyone's.
fn renamedInto(io: Io, store: *const lfs.Store, full: []const u8, pointer: *const lfs.Pointer) Io.Cancelable!bool {
    const found = fs.statAt(io, .cwd(), full) catch |err| return if (err == error.Canceled) error.Canceled else false;
    if (found == null or found.?.kind != .file) return false;
    // A rename that failed says only that the file is to be copied.
    return store.place(io, full, pointer) catch |err| return if (err == error.Canceled) error.Canceled else false;
}

/// Run the jobs `concurrency` at a time. Workers run on the caller's `Io`;
/// what they have to say comes back through a queue, so the caller's
/// `Progress` is only ever called from the caller's own task. An `Io`
/// without concurrency runs them one after another on the calling task.
fn runJobs(state: *Run) Error!void {
    const io = state.io();
    const workers = @min(state.limits.concurrency, state.jobs.len);
    if (workers <= 1) {
        work(state, 0);
        return;
    }
    var buffer: [256]Event = undefined;
    var queue: Io.Queue(Event) = .init(&buffer);
    state.events = &queue;
    // The queue is this frame's: the run does not name it past the return.
    defer state.events = null;
    var group: Io.Group = .init;
    var spawned: usize = 0;
    while (spawned < workers) : (spawned += 1) {
        // An `Io` with no room for another task runs the jobs on the
        // workers it has, or on the calling task when it has none.
        const started = if (group.concurrent(io, workerTask, .{ state, spawned })) true else |err| switch (err) {
            error.ConcurrencyUnavailable => false,
        };
        if (!started) break;
    }
    if (spawned == 0) {
        state.events = null;
        work(state, 0);
        return;
    }
    var finished: usize = 0;
    while (finished < spawned) {
        const event = queue.getOne(io) catch |err| switch (err) {
            error.Canceled => {
                // Nothing is read from here on, and a worker with something
                // to say would wait for room in the queue: closed, it ends.
                queue.close(io);
                group.cancel(io);
                return error.Canceled;
            },
            error.Closed => aegis.assert.never("only this task closes the queue, and returns"),
        };
        switch (event) {
            .worker_done => finished += 1,
            else => state.hear(event),
        }
    }
    try group.await(io);
}

test "a canceled transfer ends however many workers still have something to say" {
    // Each says that its object and then itself is done, which together is
    // more than the queue holds.
    const workers = 130;
    const Waiting = struct {
        const Layer = shakedown.Layer(State, .{ .sleep = sleep });
        const State = struct { arrived: Io.Semaphore = .{} };

        /// The wait before a retry: until the worker is canceled.
        fn sleep(userdata: ?*anyopaque, _: Io.Timeout) Io.Cancelable!void {
            const l = Layer.of(userdata);
            l.state.arrived.post(l.base);
            var never: Io.Event = .unset;
            return never.wait(l.base);
        }

        fn cancel(running: *Io.Future(Error!void), io: Io, ended: *Io.Event) Error!void {
            defer ended.set(io);
            return running.cancel(io);
        }
    };
    const io = testing.io;
    var server: lfsapi.Server = undefined;
    server.client.options.now = date.timestamp(0);
    var results: [workers]Result = undefined;
    var jobs: [workers]Job = undefined;
    for (&results, &jobs) |*r, *job| {
        r.* = .{ .oid = @splat('0'), .size = 1, .name = "", .status = .failed };
        // Already expiring: each worker's first step is to wait and ask
        // again.
        job.* = .{ .result = r, .action = .{ .expires_in = 1 }, .verify = null, .authenticated = false };
    }
    var state: Run = .{
        .operation_io = undefined,
        .server = &server,
        .operation = .download,
        .options = .{},
        .limits = .{ .batch_size = 100, .max_retries = 8, .max_retry_delay = .fromRaw(10), .max_retry_time = .fromRaw(300), .max_verifies = 3, .concurrency = workers, .allow_incomplete_push = false },
        .arena = .init(testing.allocator),
        .jobs = &jobs,
    };
    var layer: Waiting.Layer = .init(io, .{});
    state.operation_io = layer.io();
    var running = io.concurrent(runJobs, .{&state}) catch return error.SkipZigTest;
    for (0..workers) |_| layer.state.arrived.waitTimeout(io, .{ .duration = .{ .raw = .fromSeconds(10), .clock = .awake } }) catch {
        // An `Io` with no room for so many tasks has too few to fill the
        // queue.
        running.cancel(io) catch {};
        return error.SkipZigTest;
    };
    var ended: Io.Event = .unset;
    var canceling = io.concurrent(Waiting.cancel, .{ &running, io, &ended }) catch |err| {
        running.cancel(io) catch {};
        return err;
    };
    ended.waitTimeout(io, .{ .duration = .{ .raw = .fromSeconds(10), .clock = .awake } }) catch |err| {
        // The workers wait for room: read what they say, so that they end.
        const queue = state.events.?;
        for (0..2 * workers) |_| _ = queue.getOneUncancelable(io) catch break;
        canceling.await(io) catch {};
        return err;
    };
    try testing.expectError(error.Canceled, canceling.await(io));
}

test "a transfer worker observes a fatal error under its publication lock" {
    const Controlled = struct {
        const Layer = shakedown.Layer(State, .{ .futexWaitUncancelable = wait, .futexWake = wake });
        const State = struct {
            held: aegis.BlockingGuarded(?Error).Guard,
            waited: bool = false,
        };

        fn wait(userdata: ?*anyopaque, _: *const u32, _: u32) void {
            const l = Layer.of(userdata);
            l.state.waited = true;
            // Another worker already holds the lock, and publishes its
            // failure before handing it to this worker.
            l.state.held.value().* = error.OutOfMemory;
            l.state.held.deinit(l.base);
        }

        fn wake(_: ?*anyopaque, _: *const u32, _: u32) void {}
    };
    var server: lfsapi.Server = undefined;
    var state: Run = .{
        .operation_io = std.testing.io,
        .server = &server,
        .operation = .download,
        .options = .{},
        .limits = undefined,
        .arena = .init(std.testing.allocator),
        .jobs = &.{},
    };
    var control: Controlled.Layer = .init(std.testing.io, .{ .held = state.fatal.tryAcquire().? });
    state.operation_io = control.io();
    work(&state, 0);
    try std.testing.expect(control.state.waited);
    try std.testing.expectEqual(@as(usize, 0), state.next.load(.acquire).raw());
    state.setFatal(error.Canceled);
    try std.testing.expectEqual(error.OutOfMemory, state.failure().?);
}

fn workerTask(state: *Run, worker: usize) void {
    work(state, worker);
    state.say(.worker_done);
}

fn work(state: *Run, worker: usize) void {
    while (true) {
        if (state.failure() != null) return;
        const claim = state.next.fetchAddWrapping(Run.Claims.fromRaw(1), .monotonic);
        if (claim.compare(.fromRaw(state.jobs.len)) != .lt) return;
        const i = claim.raw();
        runJob(state, &state.jobs[i], worker) catch |err| state.setFatal(err);
        state.say(.object);
    }
}

/// The bytes one attempt has said it moved. An attempt that fails takes
/// them back off the count, as git-lfs rewinds its meter: the next says
/// them again, those of a partial file it goes on from among them.
const Moved = struct {
    state: *Run,
    said: u64 = 0,

    fn add(m: *Moved, n: u64) void {
        if (n == 0) return;
        m.said += n;
        m.state.say(.{ .bytes = n });
    }

    fn takeBack(m: *Moved) void {
        if (m.said == 0) return;
        m.state.say(.{ .unsent = m.said });
        m.said = 0;
    }
};

/// Why one attempt at a transfer failed, and whether to try again.
const Attempt = union(enum) {
    ok,
    /// Try again, after the backoff or the server's `Retry-After`.
    retry: struct { message: []const u8, after: ?Io.Duration = null },
    /// Give up.
    fail: []const u8,
};

fn runJob(state: *Run, job: *Job, worker: usize) Error!void {
    const r = job.result;
    var retries: u32 = 0;
    var action = job.action;
    var verify = job.verify;
    var authenticated = job.authenticated;
    while (true) {
        const expired: ?Rel = if (job.standalone) null else if (state.server.client.options.now) |now|
            (if (action.expiredAt(now)) (if (state.operation == .download) Rel.download else Rel.upload) else if (verify != null and verify.?.expiredAt(now)) Rel.verify else null)
        else
            null;
        var moved: Moved = .{ .state = state };
        const attempt: Attempt = if (expired) |rel|
            .{ .retry = .{ .message = switch (rel) {
                .download => "the download action has expired",
                .upload => "the upload action has expired",
                .verify => "the verify action has expired",
            } } }
        else if (job.custom)
            try attemptCustom(&moved, worker, r, if (job.standalone) null else action, verify, authenticated)
        else if (state.ssh) |t| switch (state.operation) {
            // One connection per worker, as git-lfs runs them.
            .download => try attemptDownloadSsh(&moved, t, worker, r, action),
            .upload => try attemptUploadSsh(&moved, t, worker, r, action),
        } else switch (state.operation) {
            .download => try attemptDownload(&moved, r, action, authenticated),
            .upload => try attemptUpload(&moved, r, action, verify, authenticated),
        };
        if (attempt != .ok) moved.takeBack();
        switch (attempt) {
            .ok => {
                r.status = .transferred;
                return;
            },
            .fail => |why| {
                r.status = .failed;
                r.message = why;
                return;
            },
            .retry => |why| {
                if (retries >= state.limits.max_retries) {
                    r.status = .failed;
                    r.message = why.message;
                    return;
                }
                retries += 1;
                const delay = state.limits.retryDelay(retries, why.after) orelse {
                    r.status = .failed;
                    r.message = why.message;
                    return;
                };
                if (!delay.eql(.fromRaw(0))) try state.io().sleep(delay.toIoDuration(), .awake);
                // A fresh batch for the object, as git-lfs retries it: the
                // action may have expired, or pointed somewhere that failed.
                const again = batchRequest(state.io(), state.server, state.operation, &.{.{ .oid = r.oid, .size = r.size, .name = r.name }}, state.options.ref, state.limits, null) catch |err| switch (err) {
                    error.LfsBatchFailed => {
                        r.status = .failed;
                        r.message = try state.message();
                        return;
                    },
                    else => |e| return e,
                };
                defer again.arena.deinit();
                // By its name, as the first batch's answer is taken.
                const o = for (again.response.objects) |*o| {
                    if (std.mem.eql(u8, o.oid, &r.oid)) break o;
                } else {
                    r.status = .failed;
                    r.message = "the server's answer left the object out";
                    return;
                };
                if (o.@"error") |e| {
                    r.status = .refused;
                    r.message = try state.dupe(e.message);
                    return;
                }
                const rel: Rel = if (state.operation == .download) .download else .upload;
                const fresh = o.action(rel) orelse {
                    // An upload the server now has, or a download it no
                    // longer offers.
                    r.status = if (state.operation == .upload) .transferred else .refused;
                    return;
                };
                action = try copyAction(state, fresh);
                verify = if (o.action(.verify)) |v| try copyAction(state, v) else null;
                authenticated = o.authenticated;
            },
        }
    }
}

fn copyAction(state: *Run, a: Action) Error!Action {
    var guard = state.arena.acquireUncancelable(state.io());
    defer guard.deinit(state.io());
    const arena = guard.value().*;
    var out: Action = .{
        .href = try arena.dupe(u8, a.href),
        .expires_at = a.expires_at,
        .expires_in = a.expires_in,
        .id = if (a.id) |v| try arena.dupe(u8, v) else null,
        .token = if (a.token) |v| try arena.dupe(u8, v) else null,
    };
    const copy = try arena.alloc(@TypeOf(a.header.items[0]), a.header.items.len);
    for (a.header.items, copy) |kv, *to| to.* = .{ .key = try arena.dupe(u8, kv.key), .value = try arena.dupe(u8, kv.value) };
    out.header = .{ .items = copy };
    return out;
}

/// An action's URL, rewritten by `url.<base>.insteadOf` — or
/// `pushInsteadOf` for an upload — when `lfs.transfer.enablehrefrewrite`
/// asks, as git-lfs rewrites it.
fn rewriteHref(state: *Run, scratch: Allocator, href: []const u8) Error![]const u8 {
    if (!state.server.settings.getBool("lfs.transfer.enablehrefrewrite", false)) return href;
    const config = state.server.settings.config;
    const rewrite = remote_mod.rewrite;
    const pushed = if (state.operation == .upload) rewrite(scratch, config, href, .push) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.MalformedValue,
    } else null;
    if (pushed) |p| return p;
    return (rewrite(scratch, config, href, .fetch) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.MalformedValue,
    }) orelse href;
}

/// The URL whose access mode a transfer uses, as git-lfs finds it: the
/// action's up to the object's name.
fn accessUrl(href: []const u8, oid: []const u8) []const u8 {
    const at = std.mem.find(u8, href, oid) orelse return href;
    return href[0..at];
}

fn attemptDownload(moved: *Moved, r: *Result, action: Action, authenticated: bool) Error!Attempt {
    const state = moved.state;
    const server = state.server;
    const io = state.io();
    const store = server.store();
    var scratch_state: std.heap.ArenaAllocator = .init(server.gpa);
    defer scratch_state.deinit();
    const scratch = scratch_state.allocator();
    const href = try rewriteHref(state, scratch, action.href);
    const headers = action.headers(scratch) catch |err| switch (err) {
        error.InvalidHttpHeader => return .{ .fail = "the server's action has a header with a line break in it" },
        error.OutOfMemory => return error.OutOfMemory,
    };
    const accept = switch (try downloadAccept(state, scratch, action.href)) {
        .accept => |a| a,
        .fail => |why| return .{ .fail = why },
    };

    // The download goes into `<lfs>/incomplete`, as git-lfs's does, and a
    // download that breaks off leaves `<oid>.part` there for the next
    // attempt — this operation's or a later one's — to go on from. What is
    // there is kept however this attempt ends, unless it is found not to be
    // the object's.
    const incomplete = try scratch.print("{s}/incomplete", .{store.root});
    try store.makeDirs(io, incomplete);
    const part_path = try scratch.print("{s}/{s}.part", .{ incomplete, &r.oid });
    var name_buf: [64]u8 = undefined;
    const temp_path = try scratch.print("{s}/{s}", .{ incomplete, fs.tempName(io, &name_buf, "dl-") });
    var resumed = true;
    fs.rename(io, store.base.get(), part_path, temp_path) catch |err| switch (err) {
        error.FileNotFound => resumed = false,
        else => |e| return e,
    };
    var partial: Partial = .{
        .keep = resumed,
        .file = .init(if (resumed)
            store.base.get().openFile(io, temp_path, .{ .mode = .read_write }) catch |err| {
                // One that cannot be opened at all is of no use to the next
                // attempt; one this attempt had no room or time to open is.
                switch (err) {
                    error.Canceled, error.ProcessFdQuotaExceeded, error.SystemFdQuotaExceeded, error.SystemResources => keepPart(io, store, temp_path, part_path),
                    else => fs.removeLeftover(io, store.base.get(), temp_path),
                }
                return err;
            }
        else
            try store.base.get().createFile(io, temp_path, .{ .exclusive = true, .read = true })),
    };
    var installed = false;
    defer {
        partial.file.deinit(io);
        if (!installed) {
            if (partial.keep) {
                keepPart(io, store, temp_path, part_path);
            } else {
                // The download's error is the one to report; a temporary left in the store is what git-lfs prune removes.
                fs.removeLeftover(io, store.base.get(), temp_path);
            }
        }
    }
    // What this attempt leaves is opened for writing by whoever goes on
    // from it.
    if (resumed) try partial.hashResumed(io, r.size) else try fs.adjustShared(io, store.base.get(), temp_path, store.shared);
    const resumed_from = partial.from;

    if (partial.from != 0 and partial.from == r.size) {
        // All of it had come: only its name is left to check.
        moved.add(partial.from);
    } else {
        const ex = switch (try requestFrom(state, scratch, &partial, .{
            .href = href,
            .action_href = action.href,
            .headers = headers,
            .accept = accept,
            .authenticated = authenticated,
            .oid = &r.oid,
            .size = r.size,
        })) {
            .exchange => |ex| ex,
            .done => |attempt| return attempt,
        };
        defer ex.deinit(io);
        if (try partial.receive(scratch, moved, ex, r.size, action.href)) |attempt| return attempt;
    }

    var digest: [32]u8 = undefined;
    partial.sha.final(&digest);
    var hex: [64]u8 = undefined;
    _ = std.mem.print(&hex, "{x}", .{&digest}) catch aegis.assert.never("a SHA-256 digest is 32 bytes, 64 hex digits");
    if (!std.mem.eql(u8, &hex, &r.oid)) {
        partial.keep = false;
        // A partial file that was not the start of this object: it is
        // thrown away, and the next attempt starts from nothing.
        if (resumed_from > 0) return .{ .retry = .{ .message = "a partial download was not the object's beginning" } };
        return .{ .fail = "the bytes the server sent are not the object" };
    }

    installed = try store.place(io, temp_path, &.{ .oid = r.oid, .size = r.size });
    // Where it was not, the store has the object from someone else.
    partial.keep = false;
    return .ok;
}

/// Leave a download's file as the `<oid>.part` the next attempt goes on
/// from. One that cannot be left so goes, and why is not said: the error
/// the attempt ends in is the one to report. A cancel that lands here waits
/// for the task's next cancelation point.
fn keepPart(io: Io, store: *const lfs.Store, temp_path: []const u8, part_path: []const u8) void {
    const protection = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(protection);
    fs.rename(io, store.base.get(), temp_path, part_path) catch fs.removeLeftover(io, store.base.get(), temp_path);
}

/// The encoding a download asks for, or why it cannot be asked.
const DownloadAccept = union(enum) { accept: lfsapi.Client.Accept, fail: []const u8 };

/// `lfs.transfer.<url>.httpDownloadEncoding`, which git-lfs reads for the
/// action's own URL: gzip unless it says zstd.
fn downloadAccept(state: *Run, scratch: Allocator, href: []const u8) Error!DownloadAccept {
    const encoding = try state.server.settings.urlGet(scratch, "lfs.transfer", href, "httpdownloadencoding");
    if (encoding == null or encoding.?.len == 0 or std.mem.eql(u8, encoding.?, "gzip")) return .{ .accept = .gzip };
    if (std.mem.eql(u8, encoding.?, "zstd")) return .{ .accept = .zstd };
    return .{ .fail = try state.dupe(try scratch.print("unsupported lfs.transfer.httpDownloadEncoding value \"{s}\": must be \"gzip\" or \"zstd\"", .{encoding.?})) };
}

/// A download's file in `<lfs>/incomplete`, and how far it has come.
const Partial = struct {
    file: fs.OwnedFile,
    /// The hash of the file's first `from` bytes.
    sha: std.crypto.hash.sha2.Sha256 = .init(.{}),
    from: u64 = 0,
    /// Whether the file is kept as `<oid>.part` for the next attempt: from
    /// when it holds a byte of the object until it is found to hold one
    /// that is not.
    keep: bool,

    /// What an earlier attempt left is hashed again, so the name is taken
    /// over the whole object whichever attempt brought each byte. A file
    /// longer than the object starts again, and one that cannot be read
    /// back is not kept.
    fn hashResumed(p: *Partial, io: Io, size: u64) Error!void {
        aegis.assert.invariant(p.from == 0, "a resumed partial is hashed from its start");
        var buf: [64 * 1024]u8 = undefined;
        while (true) {
            const n = lfs_input.at(io, p.file.borrow().*, &buf, p.from) catch |err| {
                if (err != error.Canceled) p.keep = false;
                return err;
            };
            if (n == 0) break;
            p.sha.update(buf[0..n]);
            p.from += n;
            if (n < buf.len) break;
        }
        if (p.from == 0 or p.from > size) try p.restart(io);
    }

    /// Start again from nothing.
    fn restart(p: *Partial, io: Io) Error!void {
        p.keep = false;
        try p.file.borrow().*.setLength(io, 0);
        p.from = 0;
        p.sha = .init(.{});
    }

    /// Read the body of the answer from `href` onto the file after what is
    /// there: `null` once the whole object has come, else why the attempt
    /// ends.
    fn receive(p: *Partial, scratch: Allocator, moved: *Moved, ex: *lfsapi.Exchange, size: u64, href: []const u8) Error!?Attempt {
        const state = moved.state;
        const io = state.io();
        const status = ex.status();
        if (status.class() != .success) {
            const why = try scratch.print("HTTP {d} from {f}", .{ @backingInt(status), url_mod.forMessage(href) });
            if (status == .too_many_requests) return .{ .retry = .{ .message = try state.dupe(why), .after = ex.retryAfter() } };
            return .{ .retry = .{ .message = try state.dupe(why) } };
        }
        moved.add(p.from);
        const body = ex.reader(io, .fromRaw(size - p.from)) catch |err| switch (err) {
            error.LfsZstdWindowTooLarge => return .{ .fail = "the server's zstd frame asks for a window wider than 512 MiB" },
            else => |e| return e,
        };
        var counting: Counting = .init(body.reader(), moved);
        var buf: [64 * 1024]u8 = undefined;
        var at = p.from;
        while (true) {
            // Filled as far as the body goes, and what came before a break
            // is kept like the rest.
            var n: usize = 0;
            var broken = false;
            while (n < buf.len) {
                var w: Io.Writer = .fixed(buf[n..]);
                n += counting.interface.stream(&w, .limited(buf.len - n)) catch |err| switch (err) {
                    error.EndOfStream => break,
                    error.ReadFailed => {
                        broken = true;
                        break;
                    },
                    error.WriteFailed => aegis.assert.never("the limit is the room the writer has"),
                };
            }
            if (at + n > size) {
                p.keep = false;
                return .{ .fail = too_long };
            }
            p.sha.update(buf[0..n]);
            try p.file.borrow().*.writePositionalAll(io, buf[0..n], at);
            at += n;
            if (n != 0) p.keep = true;
            if (broken) {
                // Broken off: what came is kept for the next attempt, unless
                // more than the object was coming.
                if (ex.isTooLong()) p.keep = false;
                return switch (body.settle(error.ReadFailed)) {
                    error.Canceled => error.Canceled,
                    error.ReadFailed => if (ex.isOutOfMemory()) error.OutOfMemory else if (ex.isTooLong()) .{ .fail = too_long } else .{ .retry = .{ .message = try state.dupe(ex.bodyError()) } },
                };
            }
            if (n < buf.len) break;
        }
        counting.flush();
        if (at < size) {
            // The body ended early: what came is kept for the next attempt.
            return .{ .retry = .{ .message = "the download broke off" } };
        }
        aegis.assert.invariant(at == size, "at == size");
        return null;
    }
};

/// Why an object longer than its pointer says is not taken.
const too_long = "the server sent more than the object's size";

/// What `requestFrom` asks for.
const DownloadRequest = struct {
    /// The URL asked, after `lfs.transfer.enablehrefrewrite`.
    href: []const u8,
    /// The action's own URL, which settings and access are keyed by.
    action_href: []const u8,
    headers: []const http.Header,
    accept: lfsapi.Client.Accept,
    authenticated: bool,
    oid: []const u8,
    size: u64,
};

/// What asking for a download gave: the exchange to read, or the end of
/// the attempt.
const Requested = union(enum) { exchange: *lfsapi.Exchange, done: Attempt };

/// Ask for the object from where `partial` has come to, with a Range when
/// that is past the start: a server that will not go on from there, or
/// goes on from elsewhere, is asked again for the whole object, and one
/// that passed the Range over sends it whole.
fn requestFrom(state: *Run, scratch: Allocator, partial: *Partial, req: DownloadRequest) Error!Requested {
    const server = state.server;
    const io = state.io();
    var range_buf: [64]u8 = undefined;
    var attempt_range = partial.from > 0;
    while (true) {
        var all: std.ArrayList(http.Header) = .empty;
        try all.appendSlice(scratch, req.headers);
        // A file as long as the object asks for nothing.
        if (attempt_range) aegis.assert.invariant(partial.from < req.size, "partial.from < req.size");
        if (attempt_range) try all.append(scratch, .{ .name = "Range", .value = try std.mem.print(&range_buf, "bytes={d}-{d}", .{ partial.from, req.size - 1 }) });
        const sent = server.client.send(io, .{
            .method = .GET,
            .url = req.href,
            .headers = all.items,
            .authenticated = req.authenticated,
            .access_url = accessUrl(req.action_href, req.oid),
            // git-lfs asks for no encoding with a Range, and its client
            // asks for gzip itself without one.
            .accept = if (attempt_range) .none else req.accept,
        }) catch |err| switch (err) {
            // Nothing answered: git-lfs tries a request again whenever no
            // response came, the TLS handshake and the proxy refusing it
            // as much as the connection failing.
            error.ConnectionFailed, error.AuthenticationFailed, error.TooManyRedirects, error.ClientCertificateRejected, error.ClientCertificateSchemeUnsupported, error.ProxyRefused, error.ProxyAuthenticationRequired, error.ProxyAuthMethodUnsupported, error.ProxyHostUnreachable, error.ProxyAddressUnsupported, error.ProxyProtocolError, error.MalformedResponse => return .{ .done = .{ .retry = .{ .message = try state.message() } } },
            error.OutOfMemory, error.Canceled => |e| return e,
            else => |e| return .{ .done = .{ .fail = @errorName(e) } },
        };
        if (!attempt_range) return .{ .exchange = sent };
        const status = sent.status();
        if (status == .range_not_satisfiable) {
            // The server will not go on from there: from the start.
            sent.deinit(io);
            try partial.restart(io);
            attempt_range = false;
            continue;
        }
        if (status == .partial_content) {
            const content_range = sent.header("content-range") orelse "";
            var want_buf: [32]u8 = undefined;
            const want = std.mem.print(&want_buf, "bytes {d}-", .{partial.from}) catch aegis.assert.never("a u64 is at most 20 digits, 27 bytes with the words around it");
            if (!std.mem.startsWith(u8, content_range, want)) {
                sent.deinit(io);
                try partial.restart(io);
                attempt_range = false;
                continue;
            }
        } else if (status == .ok) {
            // The Range was passed over and the whole object came.
            try partial.restart(io);
        }
        return .{ .exchange = sent };
    }
}

fn attemptUpload(moved: *Moved, r: *Result, action: Action, verify: ?Action, authenticated: bool) Error!Attempt {
    const state = moved.state;
    const server = state.server;
    var scratch_state: std.heap.ArenaAllocator = .init(server.gpa);
    defer scratch_state.deinit();
    const scratch = scratch_state.allocator();
    const href = try rewriteHref(state, scratch, action.href);
    const headers = action.headers(scratch) catch |err| switch (err) {
        error.InvalidHttpHeader => return .{ .fail = "the server's action has a header with a line break in it" },
        error.OutOfMemory => return error.OutOfMemory,
    };
    const ex = server.client.send(state.io(), .{
        .method = .PUT,
        .url = href,
        .headers = headers,
        .body = .{ .object = .{ .store = server.store(), .pointer = .{ .oid = r.oid, .size = r.size } } },
        .authenticated = authenticated,
        .access_url = accessUrl(action.href, &r.oid),
        .on_bytes = &state.bytes_sent,
        .sent = &moved.said,
    }) catch |err| switch (err) {
        // Nothing answered, as for a download.
        error.ConnectionFailed, error.AuthenticationFailed, error.TooManyRedirects, error.ClientCertificateRejected, error.ClientCertificateSchemeUnsupported, error.ProxyRefused, error.ProxyAuthenticationRequired, error.ProxyAuthMethodUnsupported, error.ProxyHostUnreachable, error.ProxyAddressUnsupported, error.ProxyProtocolError, error.MalformedResponse => return .{ .retry = .{ .message = try state.message() } },
        error.OutOfMemory, error.Canceled => |e| return e,
        else => |e| return .{ .fail = @errorName(e) },
    };
    const status = ex.status();
    const after = if (status == .too_many_requests) ex.retryAfter() else null;
    ex.deinit(state.io());
    if (status.class() != .success) {
        const why = try state.dupe(try scratch.print("HTTP {d} from {f}", .{ @backingInt(status), url_mod.forMessage(action.href) }));
        return switch (status) {
            .unprocessable_entity => .{ .fail = why },
            else => .{ .retry = .{ .message = why, .after = after } },
        };
    }
    const v = verify orelse return .ok;
    return verifyUpload(state, r, v, authenticated);
}

fn verifyUpload(state: *Run, r: *Result, action: Action, authenticated: bool) Error!Attempt {
    const server = state.server;
    var scratch_state: std.heap.ArenaAllocator = .init(server.gpa);
    defer scratch_state.deinit();
    const scratch = scratch_state.allocator();
    const href = try rewriteHref(state, scratch, action.href);
    const headers = action.headers(scratch) catch |err| switch (err) {
        error.InvalidHttpHeader => return .{ .fail = "the server's verify action has a header with a line break in it" },
        error.OutOfMemory => return error.OutOfMemory,
    };
    const body = try scratch.print("{{\"oid\":\"{s}\",\"size\":{d}}}", .{ &r.oid, r.size });
    var last: []const u8 = "";
    var attempt: u32 = 0;
    while (attempt < state.limits.max_verifies) : (attempt += 1) {
        const ex = server.client.send(state.io(), .{
            .method = .POST,
            .url = href,
            .headers = headers,
            .body = .{ .bytes = body },
            .api = true,
            .authenticated = authenticated,
            .access_url = href,
        }) catch |err| switch (err) {
            error.OutOfMemory, error.Canceled => |e| return e,
            else => {
                last = try state.message();
                continue;
            },
        };
        const status = ex.status();
        ex.deinit(state.io());
        if (status.class() == .success) return .ok;
        last = try scratch.print("verify: HTTP {d}", .{@backingInt(status)});
    }
    return .{ .fail = try state.dupe(last) };
}

fn takeBackBytes(sent: *lfsapi.Client.BytesSent, n: u64) void {
    const state: *Run = @fieldParentPtr("bytes_sent", sent);
    state.say(.{ .unsent = n });
}

fn addBytes(sent: *lfsapi.Client.BytesSent, n: u64) void {
    const state: *Run = @fieldParentPtr("bytes_sent", sent);
    state.say(.{ .bytes = n });
}

/// A reader that counts what passes through it, for a download's progress.
const Counting = struct {
    inner: *Io.Reader,
    moved: *Moved,
    pending: u64 = 0,
    interface: Io.Reader,

    fn init(inner: *Io.Reader, moved: *Moved) Counting {
        return .{
            .inner = inner,
            .moved = moved,
            .interface = .{ .vtable = &.{ .stream = stream }, .buffer = &.{}, .seek = 0, .end = 0 },
        };
    }

    fn stream(r: *Io.Reader, w: *Io.Writer, limit: Io.Limit) Io.Reader.StreamError!usize {
        const c: *Counting = @alignCast(@fieldParentPtr("interface", r)); // std.Io vtable: this function is installed only on a Counting's interface
        const n = c.inner.stream(w, limit) catch |err| {
            c.flush();
            return err;
        };
        c.pending += n;
        // A report per quarter megabyte, so a large object moves the bar
        // without a report per packet.
        if (c.pending >= 256 * 1024) c.flush();
        return n;
    }

    fn flush(c: *Counting) void {
        c.moved.add(c.pending);
        c.pending = 0;
    }
};

/// A batch's answer and the arena it lives in.
const Answered = struct {
    arena: std.heap.ArenaAllocator,
    response: BatchResponse,
};

/// Send one batch, waiting out a 429 as git-lfs does, and read the answer.
/// With `into`, the answer is allocated there; without, in an arena of its
/// own the caller releases.
fn batchRequest(
    io: Io,
    server: *lfsapi.Server,
    operation: lfsapi.Operation,
    objects: []const Object,
    ref: ?[]const u8,
    limits: Limits,
    comptime_into: anytype,
) Error!if (@TypeOf(comptime_into) == @TypeOf(null)) Answered else BatchResponse {
    const own = @TypeOf(comptime_into) == @TypeOf(null);
    var arena_state: std.heap.ArenaAllocator = .init(server.gpa);
    errdefer arena_state.deinit();
    const a = if (own) arena_state.allocator() else comptime_into;
    if (!own) arena_state.deinit();

    if (try server.client.sshTransfer(io, operation)) |t| {
        const response = try sshBatch(a, io, server, t, objects, ref);
        if (own) return .{ .arena = arena_state, .response = response };
        return response;
    }

    var body: Io.Writer.Allocating = .init(server.gpa);
    defer body.deinit();
    writeBatchRequestOffering(&body.writer, operation, objects, ref, limits.transfers) catch return error.OutOfMemory;

    var retries: u32 = 0;
    while (true) {
        const ex = server.client.api(io, .{ .operation = operation, .method = .POST, .suffix = "objects/batch", .body = body.written(), .network_retries = limits.max_retries }) catch |err| switch (err) {
            error.ConnectionFailed, error.HttpStatus, error.AuthenticationFailed, error.TooManyRedirects, error.InsecureRedirect => return error.LfsBatchFailed,
            else => |e| return e,
        };
        defer ex.deinit(io);
        const status = ex.status();
        if (status == .too_many_requests and retries < limits.max_retries) {
            retries += 1;
            const delay = limits.retryDelay(retries, ex.retryAfter()) orelse {
                try server.client.noteStatus(io, ex, "batch");
                return error.LfsBatchFailed;
            };
            if (!delay.eql(.fromRaw(0))) try io.sleep(delay.toIoDuration(), .awake);
            continue;
        }
        if (status != .ok) {
            try server.client.noteStatus(io, ex, "batch");
            return error.LfsBatchFailed;
        }
        const bytes = try ex.readJson(io, 64 << 20);
        const response = try parseBatch(a, bytes);
        if (own) return .{ .arena = arena_state, .response = response };
        return response;
    }
}

//=====================================================================
// git-lfs's pure-ssh protocol
//=====================================================================

/// A batch over the pure-ssh protocol, on the first connection, as
/// git-lfs asks it: `transfer=ssh`, `hash-algo=sha256` and the ref, then
/// `<oid> <size>` lines; the answer's lines are `<oid> <size> <action>`
/// with the action's `id`, `token` and expiry, `noop` for an object with
/// nothing to do.
fn sshBatch(a: Allocator, io: Io, server: *lfsapi.Server, t: *lfsssh.Transfer, objects: []const Object, ref: ?[]const u8) Error!BatchResponse {
    var held = t.connection(io, 0) catch |err| return sshBatchFailed(io, server, err, try t.failure(io, a));
    defer held.deinit(io);
    const conn = held.value();
    var args: std.ArrayList([]const u8) = .empty;
    try args.appendSlice(a, &.{ "transfer=ssh", "hash-algo=sha256" });
    if (ref) |r| try args.append(a, try a.print("refname={s}", .{r}));
    var lines: std.ArrayList([]const u8) = .empty;
    for (objects) |o| try lines.append(a, try a.print("{s} {d}", .{ &o.oid, o.size }));
    conn.sendLines(io, "batch", args.items, lines.items) catch |err| return sshBatchFailed(io, server, err, "");
    const status = conn.readAnswer(a, io) catch |err| return sshBatchFailed(io, server, err, "");
    if (status.code != 200) {
        server.client.say(io, "batch response: status {d} from server ({s})", .{
            status.code,
            status.message() orelse "no message provided",
        });
        return error.LfsBatchFailed;
    }
    if (status.arg("hash-algo")) |algo| {
        if (!std.mem.eql(u8, algo, "sha256")) return error.MalformedResponse;
    }
    return parseSshBatch(a, status.lines);
}

/// Errors from `parseSshBatch`.
pub const ParseSshBatchError = Allocator.Error || error{MalformedResponse};

/// Read the lines of a batch answer over ssh, sorted as git-lfs sorts
/// them: `<oid> <size> <action>` with `id=`, `token=`, `expires-in=` and
/// `expires-at=`, the lines for one object together, `noop` for one with
/// nothing to do. A line that is not that is `error.MalformedResponse`.
pub fn parseSshBatch(a: Allocator, lines: lfsssh.Lines) ParseSshBatchError!BatchResponse {
    const sorted = try a.dupe([]const u8, lines.readForParse());
    byte_order.bytes([]const u8, sorted);
    var out: std.ArrayList(BatchObject) = .empty;
    var actions: std.ArrayList(strand.core.Pair([]const u8, ?Action)) = .empty;
    for (sorted) |line| {
        var fields: std.ArrayList([]const u8) = .empty;
        var it = std.mem.splitScalar(u8, line, ' ');
        while (it.next()) |f| try fields.append(a, f);
        if (fields.items.len < 3) return error.MalformedResponse;
        const oid = fields.items[0];
        const size = decimal.goInt(i64, fields.items[1]) orelse return error.MalformedResponse;
        if (out.items.len == 0 or !std.mem.eql(u8, out.items[out.items.len - 1].oid, oid)) {
            actions = .empty;
            try out.append(a, .{ .oid = oid, .size = size });
        }
        const obj = &out.items[out.items.len - 1];
        obj.size = size;
        const name = fields.items[2];
        if (std.mem.eql(u8, name, "noop")) continue;
        var action: Action = .{};
        for (fields.items[3..]) |kv| {
            if (std.mem.startsWith(u8, kv, "id=")) {
                action.id = kv[3..];
            } else if (std.mem.startsWith(u8, kv, "token=")) {
                action.token = kv[6..];
            } else if (std.mem.startsWith(u8, kv, "expires-in=")) {
                action.expires_in = decimal.goInt(i64, kv[11..]) orelse return error.MalformedResponse;
            } else if (std.mem.startsWith(u8, kv, "expires-at=")) {
                action.expires_at = time_text.GoTime.parse(kv[11..]) orelse return error.MalformedResponse;
            }
        }
        // As git-lfs sets `Actions[name]`: a later line for a name replaces it.
        for (actions.items) |*e| {
            if (std.mem.eql(u8, e.key, name)) {
                e.value = action;
                break;
            }
        } else try actions.append(a, .{ .key = name, .value = action });
        obj.actions = .{ .items = actions.items };
    }
    return .{ .transfer = "ssh", .objects = out.items, .hash_algo = "sha256" };
}

fn sshBatchFailed(io: Io, server: *lfsapi.Server, err: lfsssh.Error, said: []const u8) Error {
    switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Canceled => return error.Canceled,
        else => {},
    }
    server.client.say(io, "batch request: {s}{s}{s}", .{ @errorName(err), if (said.len != 0) ": " else "", said });
    return error.LfsBatchFailed;
}

/// `size=`, then `id=` and `token=` when the server gave them: what every
/// request for an object carries.
fn sshObjectArgs(a: Allocator, r: *const Result, action: Action) Allocator.Error![]const []const u8 {
    var args: std.ArrayList([]const u8) = .empty;
    try args.append(a, try a.print("size={d}", .{r.size}));
    if (action.id) |v| if (v.len != 0) try args.append(a, try a.print("id={s}", .{v}));
    if (action.token) |v| if (v.len != 0) try args.append(a, try a.print("token={s}", .{v}));
    return args.items;
}

/// An attempt whose connection failed: tried again, as git-lfs's
/// retriable errors are.
fn sshRetry(state: *Run, err: anyerror) Error!Attempt {
    switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Canceled => return error.Canceled,
        else => {},
    }
    return .{ .retry = .{ .message = try state.dupe(@errorName(err)) } };
}

fn attemptDownloadSsh(moved: *Moved, t: *lfsssh.Transfer, worker: usize, r: *Result, action: Action) Error!Attempt {
    const state = moved.state;
    const io = state.io();
    var scratch_state: std.heap.ArenaAllocator = .init(state.server.gpa);
    defer scratch_state.deinit();
    const scratch = scratch_state.allocator();
    var held = t.connection(io, worker) catch |err| return sshRetry(state, err);
    defer held.deinit(io);
    const conn = held.value();
    const command = try scratch.print("get-object {s}", .{&r.oid});
    conn.send(io, command, try sshObjectArgs(scratch, r, action)) catch |err| return sshRetry(state, err);
    const head = conn.readHead(scratch, io) catch |err| return sshRetry(state, err);
    if (head.code < 200 or head.code > 299) {
        var said: std.ArrayList(u8) = .empty;
        while (conn.nextData(io) catch |err| return sshRetry(state, err)) |bytes| {
            if (said.items.len < 1024) try said.appendSlice(scratch, bytes[0..@min(bytes.len, 1024 - said.items.len)]);
        }
        return .{ .retry = .{ .message = try state.dupe(try scratch.print("got status {d} when fetching OID {s}: {s}", .{ head.code, &r.oid, said.items })) } };
    }
    const size_text = lfsssh.argValue(head.args, "size") orelse {
        conn.skipData(io) catch |err| return sshRetry(state, err);
        return .{ .fail = "the server's answer gave no size" };
    };
    _ = decimal.goInt(u64, size_text) orelse {
        conn.skipData(io) catch |err| return sshRetry(state, err);
        return .{ .fail = "the server's answer gave a size that is not one" };
    };
    var data: SshData = .init(conn, state);
    // One byte past the object says there is more, and no other is stored.
    var bounded = data.interface.limited(.limited64(r.size +| 1), &.{});
    var counting: Counting = .init(&bounded.interface, moved);
    const pointer: lfs.Pointer = .{ .oid = r.oid, .size = r.size };
    const installed = state.server.store().install(io, &counting.interface, &pointer);
    counting.flush();
    if (data.failed) |err| return sshRetry(state, err);
    const attempt: Attempt = if (installed) |_| .ok else |err| switch (err) {
        error.LfsObjectMismatch => mismatch: {
            if (bounded.remaining != .nothing) break :mismatch .{ .fail = "the bytes the server sent are not the object" };
            // However much is still to come is not read for the next
            // answer: the next request starts another conversation.
            conn.ended = true;
            return .{ .fail = too_long };
        },
        error.ReadFailed => .{ .retry = .{ .message = "the download broke off" } },
        // Nothing more is asked after one of these, so what the server has
        // still to send is not read for it.
        else => |e| {
            if (!data.done) conn.ended = true;
            return e;
        },
    };
    // The next request's answer comes after the rest of this one's.
    if (!data.done) conn.skipData(io) catch |err| return sshRetry(state, err);
    return attempt;
}

/// Send the `size` bytes of `file` as the data of the request begun on
/// `conn`, to its end: `null` once they are sent, else why the attempt
/// ends. A conversation whose data stopped before that is over: the server
/// would take the next request for more of it.
fn sendObject(moved: *Moved, conn: *lfsssh.Connection, file: Io.File, size: u64) Error!?Attempt {
    const state = moved.state;
    const io = state.io();
    var whole = false;
    defer if (!whole) {
        conn.ended = true;
    };
    var chunk: [32 * 1024]u8 = undefined;
    var fr = lfs_input.stream(io, file, &.{});
    const object_end: aegis.io.ReadEnd = .fromFile(&fr);
    var left = size;
    while (left > 0) {
        const want: usize = @intCast(@min(left, chunk.len));
        const n = object_end.reader().readSliceShort(chunk[0..want]) catch |err| switch (object_end.settle(err)) {
            error.Canceled => return error.Canceled,
            error.ReadFailed => return .{ .fail = "upload: reading the object" },
        };
        if (n == 0) return .{ .fail = "upload: the object is shorter than its pointer" };
        conn.writeData(io, chunk[0..n]) catch |err| return try sshRetry(state, err);
        left -= n;
        moved.add(n);
    }
    conn.endData(io) catch |err| return try sshRetry(state, err);
    whole = true;
    return null;
}

fn attemptUploadSsh(moved: *Moved, t: *lfsssh.Transfer, worker: usize, r: *Result, action: Action) Error!Attempt {
    const state = moved.state;
    const io = state.io();
    var scratch_state: std.heap.ArenaAllocator = .init(state.server.gpa);
    defer scratch_state.deinit();
    const scratch = scratch_state.allocator();
    const store = state.server.store();
    const pointer: lfs.Pointer = .{ .oid = r.oid, .size = r.size };
    var owned = (try store.open(io, &pointer)) orelse return .{ .fail = "the object is not in the store" };
    defer owned.deinit(io);
    const file = owned.borrow().*;
    var held = t.connection(io, worker) catch |err| return sshRetry(state, err);
    defer held.deinit(io);
    const conn = held.value();
    const args = try sshObjectArgs(scratch, r, action);
    const put = try scratch.print("put-object {s}", .{&r.oid});
    conn.beginData(io, put, args) catch |err| return sshRetry(state, err);
    if (try sendObject(moved, conn, file, r.size)) |attempt| return attempt;
    const status = conn.readAnswer(scratch, io) catch |err| return sshRetry(state, err);
    if (!status.ok()) {
        // A 403 is likely a token that expired, and a 429 a server that
        // asks for a pause: both are tried again, as git-lfs tries them.
        const why = try state.dupe(try scratch.print("got status {d} when uploading OID {s}{s}{s}", .{
            status.code,
            &r.oid,
            if (status.message() != null) ": " else "",
            status.message() orelse "",
        }));
        if (status.code == 403 or status.code == 429) return .{ .retry = .{ .message = why } };
        return .{ .fail = why };
    }
    // git-lfs verifies every upload over ssh, with the upload's own
    // arguments.
    const verify = try scratch.print("verify-object {s}", .{&r.oid});
    conn.send(io, verify, args) catch |err| return sshRetry(state, err);
    const verified = conn.readAnswer(scratch, io) catch |err| return sshRetry(state, err);
    if (!verified.ok()) {
        return .{ .fail = try state.dupe(try scratch.print("got status {d} when verifying upload OID {s}{s}{s}", .{
            verified.code,
            &r.oid,
            if (verified.message() != null) ": " else "",
            verified.message() orelse "",
        })) };
    }
    return .ok;
}

/// The data of a `get-object` answer, as a reader, to its flush.
const SshData = struct {
    conn: *lfsssh.Connection,
    operation: *Run,
    pending: []const u8 = &.{},
    done: bool = false,
    failed: ?lfsssh.Error = null,
    interface: Io.Reader,

    fn init(conn: *lfsssh.Connection, operation: *Run) SshData {
        return .{
            .conn = conn,
            .operation = operation,
            .interface = .{ .vtable = &.{ .stream = stream }, .buffer = &.{}, .seek = 0, .end = 0 },
        };
    }

    fn stream(r: *Io.Reader, w: *Io.Writer, limit: Io.Limit) Io.Reader.StreamError!usize {
        const d: *SshData = @alignCast(@fieldParentPtr("interface", r)); // std.Io vtable: this function is installed only on a SshData's interface
        while (d.pending.len == 0) {
            if (d.done) return error.EndOfStream;
            const next = d.conn.nextData(d.operation.io()) catch |err| {
                d.failed = err;
                return error.ReadFailed;
            };
            if (next) |bytes| d.pending = bytes else {
                d.done = true;
                return error.EndOfStream;
            }
        }
        const n = try w.write(d.pending[0..limit.minInt(d.pending.len)]);
        d.pending = d.pending[n..];
        return n;
    }
};

//=====================================================================
// A remote on this machine
//=====================================================================

/// Why a remote on this machine did not open: it cannot be read, unless
/// it was not the remote that failed.
fn localUnreadable(err: anyerror) error{ Canceled, OutOfMemory, LfsLocalRemoteUnreadable } {
    return switch (err) {
        error.Canceled => error.Canceled,
        error.OutOfMemory => error.OutOfMemory,
        else => error.LfsLocalRemoteUnreadable,
    };
}

/// Copy objects between this store and the store of the repository a
/// `file://` endpoint names.
fn copyLocal(
    io: Io,
    server: *lfsapi.Server,
    endpoint: lfsapi.Endpoint,
    operation: lfsapi.Operation,
    outcome: *Outcome,
    pending: []const usize,
    missing_here: []const bool,
    limits: Limits,
    options: Options,
) Error!void {
    const gpa = server.gpa;
    const path = endpoint.local_path.?;
    var dir = core.fs.disk_names.openDir(io, .cwd(), path, .{}) catch |err| return localUnreadable(err);
    defer dir.close(io);
    var remote = Repository.open(gpa, io, dir, .{ .discover = false }) catch |err| return localUnreadable(err);
    defer remote.deinit(io);
    var remote_lfs = lfs.Lfs.load(gpa, &.{ .gpa = gpa, .config = remote.configuration() }, .{
        .common_dir = .of(remote.commonDirectory()),
        .shared = remote.sharedPermissions(),
    }) catch |err| return localUnreadable(err);
    defer remote_lfs.deinit();
    const here = server.store();
    const there = &remote_lfs.store;
    const from = if (operation == .download) there else here;
    const to = if (operation == .download) here else there;

    var total_bytes: u64 = 0;
    for (pending) |i| total_bytes += outcome.results[i].size;
    var done_bytes: u64 = 0;
    var done: u64 = 0;
    for (pending) |i| {
        const r = &outcome.results[i];
        const pointer: lfs.Pointer = .{ .oid = r.oid, .size = r.size };
        if (operation == .upload and try to.contains(io, &pointer)) {
            r.status = .present;
            continue;
        }
        if (operation == .upload and missing_here[i]) {
            r.status = if (limits.allow_incomplete_push) .present else .missing;
            r.message = "the object is not in the store, and the remote does not have it";
            continue;
        }
        var owned = (try from.open(io, &pointer)) orelse {
            r.status = .refused;
            r.message = "the remote does not have the object";
            continue;
        };
        defer owned.deinit(io);
        const file = owned.borrow().*;
        var buf: [64 * 1024]u8 = undefined;
        var fr = lfs_input.stream(io, file, &buf);
        _ = to.install(io, &fr.interface, &pointer) catch |err| switch (err) {
            error.LfsObjectMismatch => {
                r.status = .failed;
                r.message = "the remote's copy is not the object";
                continue;
            },
            error.ReadFailed => return fr.err.?,
            else => |e| return e,
        };
        r.status = .transferred;
        done += 1;
        done_bytes += r.size;
        progress_mod.Progress.emit(options.progress, .{ .lfs_bytes = .{ .done = done_bytes, .total = total_bytes } });
        progress_mod.Progress.emit(options.progress, .{ .lfs_objects = .{ .done = done, .total = pending.len } });
    }
}

//=====================================================================
// What checkout, fetch, pull and push call
//=====================================================================

/// What checkout hands its missing objects to: `lfs.Fetcher` over a server.
///
/// An object that does not come fails the checkout with
/// `error.LfsFetchFailed`, as git-lfs's smudge filter fails it, unless
/// download errors are skipped: then it is left as its pointer and the
/// checkout goes on.
pub const Fetcher = struct {
    pub const Error = ErrorNamespace.Error;

    server: *lfsapi.Server,
    options: Options = .{},
    /// Leave an object that did not come as its pointer. `null` asks
    /// `GIT_LFS_SKIP_DOWNLOAD_ERRORS` in the environment the server's
    /// programs run with, then `lfs.skipdownloaderrors`, as git-lfs does.
    skip_download_errors: ?bool = null,
    /// The last fetch's outcome, kept until the fetcher is deinitialised,
    /// so a caller can say which objects did not come and why.
    last: ?Outcome = null,
    interface: lfs.Fetcher = .{ .vtable = &.{ .fetch = fetchFn } },

    /// The `lfs.Fetcher` checkout is handed.
    pub fn fetcher(f: *Fetcher) *lfs.Fetcher {
        return &f.interface;
    }

    /// Release the last outcome.
    pub fn deinit(f: *Fetcher) void {
        if (f.last) |*o| o.deinit();
        f.* = undefined;
    }

    fn fetchFn(seam: *lfs.Fetcher, io: Io, store: *const lfs.Store, settings: *const lfs.Settings, wanted: []const lfs.Wanted) lfs.FetchError!void {
        _ = store;
        _ = settings;
        const f: *Fetcher = @fieldParentPtr("interface", seam);
        var objects: std.ArrayList(Object) = .empty;
        defer objects.deinit(f.server.gpa);
        for (wanted) |w| objects.append(f.server.gpa, .of(w.pointer, w.path)) catch return error.OutOfMemory;
        const outcome = download(io, f.server, objects.items, f.options) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Canceled => return error.Canceled,
            else => return error.LfsFetchFailed,
        };
        if (f.last) |*o| o.deinit();
        f.last = outcome;
        if (outcome.failures() != 0 and !f.skipDownloadErrors()) return error.LfsFetchFailed;
    }

    fn skipDownloadErrors(f: *const Fetcher) bool {
        if (f.skip_download_errors) |skip| return skip;
        if (f.server.client.options.means.programs) |programs| {
            if (lfsapi.gitLfsBool(programs.environ.get("GIT_LFS_SKIP_DOWNLOAD_ERRORS"), false)) return true;
        }
        var buf: [256]u8 = undefined;
        var fba: std.heap.FixedBufferAllocator = .init(&buf);
        // A value too long to be a boolean is not one.
        const value = f.server.settings.get(fba.allocator(), "lfs.skipdownloaderrors") catch return false;
        return lfsapi.gitLfsBool(value, false);
    }
};

/// How `fetch` chooses what to bring.
pub const FetchOptions = struct {
    /// The commits whose trees are read: ref names as git abbreviates
    /// them, `HEAD`, or object names.
    refs: []const []const u8 = &.{"HEAD"},
    /// Every commit reachable from `refs`, not only their tips: `git lfs
    /// fetch --all` for the refs given.
    history: bool = false,
    /// Commits the history walk stops at: with `history`, the objects of
    /// `exclude..refs`, a range.
    exclude: []const []const u8 = &.{},
    /// Leave `lfs.fetchinclude` and `lfs.fetchexclude` out of it, as
    /// `git lfs fetch --all` does.
    all_paths: bool = false,
    /// `git lfs fetch --recent`: also the tips of the refs with a commit in
    /// the last `lfs.fetchrecentrefsdays` days — the remote's branches too
    /// unless `lfs.fetchrecentremoterefs` is false — and the versions of
    /// files the commits of the `lfs.fetchrecentcommitsdays` days before
    /// each tip replaced. `null` takes `lfs.fetchrecentalways`.
    recent: ?bool = null,
    /// Now, in seconds since 1970, which the recent refs' days are counted
    /// back from. relic reads no clock, so a recent fetch that looks at
    /// refs needs the caller's.
    now: ?std.Io.Timestamp = null,
    transfer: Options = .{},
};

/// Errors from `fetch` and `pull`.
pub const FetchError = Error || object_walk.Error || repo_mod.Error || error{
    /// A name in `refs` or `exclude` that names nothing here.
    RefNotFound,
    /// A recent fetch counts `lfs.fetchrecentrefsdays` back from now, and
    /// `FetchOptions.now` was not given.
    LfsRecentNeedsTime,
    /// A tree nests deeper than `core.maxTreeDepth`.
    TreeTooDeep,
} || rev_walk.Error || diff_mod.Error || index_mod.ReadError || index_mod.WriteError || fs.AtomicWriteError || fs.StatError || Io.Dir.SetFilePermissionsError;

/// Bring the LFS objects the trees at `options.refs` point at into the
/// store, as `git lfs fetch <remote> <refs>` does. A path
/// `lfs.fetchinclude` leaves out, or `lfs.fetchexclude` names, is not
/// fetched unless `all_paths` says so.
pub fn fetch(io: Io, server: *lfsapi.Server, repo: *Repository, options: FetchOptions) transfer.FetchError!Outcome {
    const gpa = server.gpa;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var pointers: Pointers = .{ .arena = arena, .io = io, .repo = repo, .paths = if (options.all_paths) null else &server.lfs.settings };
    const tips = try scan(&pointers, options);
    const recent = options.recent orelse server.settings.getBool("lfs.fetchrecentalways", false);
    if (recent and !options.history) {
        try addRecent(&pointers, server, tips, options.now orelse server.client.options.now);
    }
    return download(io, server, pointers.found.items, options.transfer);
}

/// The LFS objects the trees and blobs shown to it point at, each once,
/// under the first path fetched that it was found at. A path is judged
/// before its blob is looked at: an object at several paths is found when
/// any of them is fetched, as git-lfs filters the entries of a tree and not
/// the objects they come to.
const Pointers = struct {
    arena: Allocator,
    io: Io,
    repo: *Repository,
    /// What says which paths are fetched; `null` fetches every one.
    paths: ?*const lfs.Settings,
    found: std.ArrayList(Object) = .empty,
    /// The LFS objects in `found`, by name.
    listed: std.StringHashMapUnmanaged(void) = .empty,
    /// The blobs looked at, and the trees gone through: what is under a
    /// tree depends on where it is when paths are judged, so each is kept
    /// with its path then.
    blobs: Oid.Set = .empty,
    trees: std.StringHashMapUnmanaged(void) = .empty,
    /// Where `addTree` is, and the key it looks a tree up by.
    path: std.ArrayList(u8) = .empty,
    key: std.ArrayList(u8) = .empty,

    fn fetched(p: *const Pointers, path: []const u8) bool {
        return if (p.paths) |settings| settings.fetchAllowed(path) else true;
    }

    /// The object the blob `oid` points at, when `path` is fetched and the
    /// blob is a pointer.
    fn addBlob(p: *Pointers, oid: Oid, path: []const u8) FetchError!void {
        if (!p.fetched(path)) return;
        const looked = try p.blobs.getOrPut(p.arena, oid);
        if (looked.found_existing) return;
        const db = p.repo.objectDatabase();
        const header = try db.readHeader(p.io, oid);
        if (!maybePointer(header)) return;
        const read = try db.read(p.io, oid);
        defer db.allocator().free(read.bytes);
        const pointer = lfs.Pointer.recognize(read.bytes) orelse return;
        if (pointer.size == 0) return;
        const gop = try p.listed.getOrPut(p.arena, try p.arena.dupe(u8, &pointer.oid));
        if (gop.found_existing) return;
        try p.found.append(p.arena, .of(pointer, try p.arena.dupe(u8, path)));
    }

    /// The objects under `tree`, which is at `path`; with `only`, those of
    /// its blobs alone.
    fn addTree(p: *Pointers, tree: Oid, only: ?*const Oid.Set, depth: u32) FetchError!void {
        if (depth > p.repo.objectDatabase().maxTreeDepth()) return error.TreeTooDeep;
        p.key.clearRetainingCapacity();
        try p.key.appendSlice(p.arena, tree.raw());
        if (p.paths != null) try p.key.appendSlice(p.arena, p.path.items);
        if (p.trees.contains(p.key.items)) return;
        try p.trees.put(p.arena, try p.arena.dupe(u8, p.key.items), {});
        const db = p.repo.objectDatabase();
        const read = try db.read(p.io, tree);
        defer db.allocator().free(read.bytes);
        const top = p.path.items.len;
        defer p.path.shrinkRetainingCapacity(top);
        var entries = object_mod.Tree.parse(p.repo.objectFormat(), read.bytes).iterate();
        while (try entries.next()) |entry| {
            p.path.shrinkRetainingCapacity(top);
            if (top != 0) try p.path.append(p.arena, '/');
            try p.path.appendSlice(p.arena, entry.name);
            switch (entry.mode) {
                .tree => try p.addTree(entry.oid, only, depth + 1),
                .file, .exec => {
                    if (only) |wanted| if (!wanted.contains(entry.oid)) continue;
                    try p.addBlob(entry.oid, p.path.items);
                },
                else => {},
            }
        }
    }

    /// The objects reachable from `tips` and not from `exclude`, as git-lfs
    /// has them of `rev-list --objects`.
    fn addHistory(p: *Pointers, tips: []const Oid, exclude: []const Oid) FetchError!void {
        const db = p.repo.objectDatabase();
        // A bitmap answers with no paths, and it is the paths that say what
        // is fetched and what the objects are called.
        var collected = try object_walk.missing(p.arena, p.io, db, tips, .{ .exclude = exclude, .use_bitmaps = false, .whole_edges = true });
        defer collected.deinit();
        // The walk names each object once, by one path it is at. A blob
        // that path does not fetch may be at one that is.
        var elsewhere: Oid.Set = .empty;
        for (collected.entries) |e| {
            if (e.hint.len == 0) continue;
            const header = try db.readHeader(p.io, e.oid);
            if (header.type != .blob or !maybePointer(header)) continue;
            if (p.fetched(e.hint)) try p.addBlob(e.oid, e.hint) else try elsewhere.put(p.arena, e.oid, {});
        }
        if (elsewhere.count() == 0) return;
        for (collected.entries) |e| {
            if (e.hint.len != 0) continue;
            const tree = switch ((try db.readHeader(p.io, e.oid)).type) {
                .commit => try treeOfCommit(p.arena, p.io, p.repo, e.oid),
                // A commit's, gone through once, or one of `tips` itself.
                .tree => e.oid,
                else => continue,
            };
            try p.addTree(tree, &elsewhere, 0);
        }
    }

    /// git-lfs's scanners look at a blob only when it is short enough to be
    /// a pointer.
    fn maybePointer(header: object_mod.Header) bool {
        return header.size != 0 and header.size < lfs.pointer_size_cutoff;
    }
};

/// What `git lfs fetch --recent` adds: the tips of the recent refs, and the
/// versions the recent commits before each tip replaced.
fn addRecent(pointers: *Pointers, server: *lfsapi.Server, tips: []const Oid, now_at: ?Io.Timestamp) FetchError!void {
    const arena = pointers.arena;
    const io = pointers.io;
    const repo = pointers.repo;
    const now: ?i64 = if (now_at) |t| date.seconds(t) else null;
    const settings = &server.settings;
    const refs_days = settings.getInt("lfs.fetchrecentrefsdays", 7);
    const commits_days = settings.getInt("lfs.fetchrecentcommitsdays", 0);
    const remote_refs = settings.getBool("lfs.fetchrecentremoterefs", true);
    var unique: std.ArrayList(Oid) = .empty;
    for (tips) |t| {
        if (!containsOid(unique.items, t)) try unique.append(arena, t);
    }

    if (refs_days > 0) {
        const since = daysBefore(now orelse return error.LfsRecentNeedsTime, refs_days);
        var listing = try repo.refStore().list(server.gpa, io, "refs/");
        defer listing.deinit();
        const remote_prefix = try arena.print("refs/remotes/{s}/", .{server.remote});
        for (listing.entries) |entry| {
            // git-lfs's pattern takes `refs/<kind>/<name>`: a branch, a
            // tag, a remote's branch.
            if (std.mem.count(u8, entry.name, "/") < 2) continue;
            if (std.mem.startsWith(u8, entry.name, "refs/remotes/")) {
                if (!remote_refs or !std.mem.startsWith(u8, entry.name, remote_prefix)) continue;
            }
            const resolved = (try repo.refStore().resolve(arena, io, entry.name)) orelse continue;
            const when = (try commitTime(arena, io, repo, resolved.oid)) orelse continue;
            if (when < since) continue;
            if (containsOid(unique.items, resolved.oid)) continue;
            try unique.append(arena, resolved.oid);
            try pointers.addTree(try treeOfCommit(arena, io, repo, resolved.oid), null, 0);
        }
    }

    if (commits_days > 0) {
        // The commits compared with what they replaced, for whichever tip.
        var compared: Oid.Set = .empty;
        for (unique.items) |tip| {
            const tip_time = (try commitTime(arena, io, repo, tip)) orelse continue;
            const since = daysBefore(tip_time, commits_days);
            var walk = rev_walk.Walk.init(server.gpa, repo.objectDatabase());
            defer walk.deinit();
            // The `--since` git-lfs gives git log: the walk ends there.
            walk.max_age = since;
            try walk.push(tip);
            while (try walk.next(io)) |c| {
                // git log -p shows no diff for a merge, and a root commit
                // replaced nothing.
                if (c.parents.len != 1) continue;
                if ((try compared.getOrPut(arena, c.oid)).found_existing) continue;
                const old_tree = try treeOfCommit(arena, io, repo, c.parents[0]);
                const new_tree = try treeOfCommit(arena, io, repo, c.oid);
                var changes = try diff_mod.tree(server.gpa, io, repo.objectDatabase(), .{ .old = old_tree, .new = new_tree }, .{});
                defer changes.deinit();
                for (changes.items) |change| {
                    const old = change.old orelse continue;
                    if (old.mode != .file and old.mode != .exec) continue;
                    try pointers.addBlob(old.oid, old.path);
                }
            }
        }
    }
}

fn containsOid(list: []const Oid, oid: Oid) bool {
    for (list) |o| {
        if (o.eql(oid)) return true;
    }
    return false;
}

/// `days` days (above zero) before `from`, as git-lfs's
/// `AddDate(0, 0, -days)` asks: a span past what a timestamp holds reaches
/// back past every commit, where the product overflowed.
fn daysBefore(from: i64, days: i64) i64 {
    const span = std.math.mul(i64, days, 86400) catch return std.math.minInt(i64);
    return std.math.sub(i64, from, span) catch std.math.minInt(i64);
}

/// The committer time of `oid`, null when it is no commit or is not here, as
/// git-lfs goes on past a ref whose commit is missing. One that cannot be
/// read is an error: the fetch would leave out its objects and say nothing.
fn commitTime(arena: Allocator, io: Io, repo: *Repository, oid: Oid) FetchError!?i64 {
    const found = repo.objectDatabase().read(io, oid) catch |err| switch (err) {
        error.ObjectNotFound => return null,
        else => |e| return e,
    };
    defer repo.objectDatabase().allocator().free(found.bytes);
    if (found.type != .commit) return null;
    var commit = try object_mod.Commit.parse(arena, repo.objectFormat(), found.bytes);
    defer commit.deinit();
    return commit.committer.when_secs;
}

fn treeOfCommit(arena: Allocator, io: Io, repo: *Repository, oid: Oid) FetchError!Oid {
    const found = try repo.objectDatabase().read(io, oid);
    defer repo.objectDatabase().allocator().free(found.bytes);
    var commit = try object_mod.Commit.parse(arena, repo.objectFormat(), found.bytes);
    defer commit.deinit();
    return commit.tree;
}

/// The pointers in the trees `options` asks for, or in the history. Returns
/// what `options.refs` name, in `pointers.arena`.
fn scan(pointers: *Pointers, options: FetchOptions) FetchError![]const Oid {
    const arena = pointers.arena;
    const io = pointers.io;
    const repo = pointers.repo;
    var tips: std.ArrayList(Oid) = .empty;
    for (options.refs) |name| {
        const found = try resolve(arena, io, repo, name);
        try tips.append(arena, (try repo.objectDatabase().peelTo(io, found.oid, .any)).?);
    }
    if (options.history) {
        var exclude: std.ArrayList(Oid) = .empty;
        for (options.exclude) |name| try exclude.append(arena, (try resolve(arena, io, repo, name)).oid);
        try pointers.addHistory(tips.items, exclude.items);
        return tips.items;
    }
    for (tips.items) |tip| {
        const tree = switch ((try repo.objectDatabase().readHeader(io, tip)).type) {
            .commit => try treeOfCommit(arena, io, repo, tip),
            .tree => tip,
            else => continue,
        };
        try pointers.addTree(tree, null, 0);
    }
    return tips.items;
}

const Resolved = struct { oid: Oid, ref: ?[]const u8 };

/// A name as git's rev-parse reads a ref: `HEAD`, a full ref, a short one
/// by git's rules, or an object name.
fn resolve(arena: Allocator, io: Io, repo: *Repository, name: []const u8) FetchError!Resolved {
    if (try repo.refStore().resolveShort(arena, io, name)) |found| return .{ .oid = found.oid, .ref = found.name };
    // Text that is no full object id is no object here: the name resolves
    // no further.
    const oid = Oid.parse(repo.objectFormat(), name) catch return error.RefNotFound;
    if (try repo.objectDatabase().exists(io, oid)) return .{ .oid = oid, .ref = null };
    return error.RefNotFound;
}

/// What `pull` did.
pub const PullOutcome = struct {
    pub const Error = ErrorNamespace.Error;

    fetched: Outcome,
    /// Pointer files in the working tree replaced by their content.
    replaced: u32 = 0,
    /// Pointer files left as they are: the object is still not in the
    /// store, or the pointer names an extension, whose program would have
    /// to make the content from the object.
    left: u32 = 0,

    /// Release everything.
    pub fn deinit(p: *PullOutcome) void {
        p.fetched.deinit();
        p.* = undefined;
    }
};

/// `git lfs pull`: fetch the objects of `HEAD` — or of `options.refs` —
/// and put their content in place of every pointer in the working tree
/// whose object is now in the store. A file that is not its pointer any
/// more is somebody's work and is left alone.
pub fn pull(io: Io, server: *lfsapi.Server, repo: *Repository, options: FetchOptions) transfer.FetchError!PullOutcome {
    var fetched = try fetch(io, server, repo, options);
    errdefer fetched.deinit();
    var out: PullOutcome = .{ .fetched = fetched };
    const counts = try checkoutPointers(server.gpa, io, repo, server.store());
    out.replaced = counts.replaced;
    out.left = counts.left;
    return out;
}

/// `git lfs checkout`: every file in the working tree that is still the
/// pointer its index entry names is replaced by the object, when the store
/// has it, and its index entry is refreshed so git and relic both call it
/// clean. `left` counts those that stay their pointer, as
/// `PullOutcome.left`.
pub fn checkoutPointers(gpa: Allocator, io: Io, repo: *Repository, store: *const lfs.Store) transfer.FetchError!struct { replaced: u32, left: u32 } {
    const wt = repo.workDirectory() orelse return .{ .replaced = 0, .left = 0 };
    var locked_index = try repo.lockIndex(io);
    defer locked_index.deinit(io);
    const index = &locked_index.index;
    var replaced: u32 = 0;
    var left: u32 = 0;
    for (index.entries.items) |*entry| {
        if (entry.stage != 0 or entry.skip_worktree) continue;
        if (entry.mode != .file and entry.mode != .exec) continue;
        const header = (repo.objectDatabase().readHeader(io, entry.oid) catch |err| switch (err) {
            // An entry whose blob is not here (a partial clone's, its
            // promisor unable to give it) is no pointer to check out, as
            // git-lfs passes over a blob cat-file calls missing.
            error.ObjectNotFound, error.PromisorFetchFailed => null,
            else => |e| return e,
        }) orelse continue;
        if (header.size >= lfs.pointer_size_cutoff or header.size == 0) continue;
        const found = try repo.objectDatabase().read(io, entry.oid);
        defer repo.objectDatabase().allocator().free(found.bytes);
        const pointer = lfs.Pointer.recognize(found.bytes) orelse continue;
        if (pointer.size == 0) continue;
        // Only a file that is still exactly its pointer is replaced.
        const unsmudged: PointerFile = .{ .path = entry.path, .blob = found.bytes, .pointer = &pointer };
        if (!try unsmudged.stands(gpa, io, wt)) continue;
        // The content of a pointer with extensions is made by programs run
        // on the object, which is not that content by itself.
        if (pointer.extension_count != 0) {
            left += 1;
            continue;
        }
        var owned = (try store.open(io, &pointer)) orelse {
            left += 1;
            continue;
        };
        defer owned.deinit(io);
        const file = owned.borrow().*;
        switch (try replaceWith(gpa, io, wt, &unsmudged, file, entry.mode == .exec)) {
            .left => continue,
            .replaced => |stat| if (stat) |now| {
                entry.stat = now;
            },
        }
        replaced += 1;
    }
    if (replaced != 0) try locked_index.commit(io);
    return .{ .replaced = replaced, .left = left };
}

/// A file of the working tree that has to be its pointer still to be
/// replaced.
const PointerFile = struct {
    path: []const u8,
    /// The index's blob, which is the pointer, and what it says.
    blob: []const u8,
    pointer: *const lfs.Pointer,

    /// Whether the file is exactly its pointer now, as the blob has it or
    /// as git-lfs writes it. A file behind a symbolic link is not the
    /// working tree's, whatever it holds.
    fn stands(p: *const PointerFile, gpa: Allocator, io: Io, wt: Io.Dir) FetchError!bool {
        if (!try worktree.realLeadingPath(io, wt, p.path)) return false;
        const disk = (try fs.statAt(io, wt, p.path)) orelse return false;
        if (disk.kind != .file or disk.size >= lfs.pointer_size_cutoff) return false;
        // Bounded too: the file may have grown since.
        const on_disk = (fs.readFileAlloc(gpa, io, wt, p.path, lfs.pointer_size_cutoff) catch |err| switch (err) {
            error.StreamTooLong => return false,
            else => |e| return e,
        }) orelse return false;
        defer gpa.free(on_disk);
        if (std.mem.eql(u8, on_disk, p.blob)) return true;
        var canonical_buf: [lfs.Pointer.max_encoded_len]u8 = undefined;
        const canonical = p.pointer.encodeBuf(&canonical_buf) catch aegis.assert.never("a pointer decode made fits its encoding");
        return std.mem.eql(u8, on_disk, canonical);
    }
};

/// What became of a pointer file.
const Replaced = union(enum) {
    /// It was no longer its pointer once the content was ready.
    left,
    /// It holds the content, with this stat, or `null` where someone has
    /// changed it since.
    replaced: ?fs.Stat,
};

/// Put `source`'s content in the place of `file`, which stays read-only when
/// it is, as a lockable file nobody here holds the lock of is. The content
/// may take long to copy, so the file is looked at again right before it is
/// replaced.
fn replaceWith(gpa: Allocator, io: Io, wt: Io.Dir, file: *const PointerFile, source: Io.File, executable: bool) FetchError!Replaced {
    const path = file.path;
    var name_buf: [64]u8 = undefined;
    const temp_name = fs.tempName(io, &name_buf, ".relic-lfs-");
    const dir_path = std.Io.Dir.path.dirnamePosix(path);
    var temp_path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const temp_path = if (dir_path) |d|
        std.mem.print(&temp_path_buf, "{s}/{s}", .{ d, temp_name }) catch return error.NameTooLong
    else
        temp_name;
    const out = try wt.createFile(io, temp_path, .{ .exclusive = true, .permissions = fs.permissionsFor(executable) });
    var done = false;
    // The smudge's error is the one to report; a temporary left in the tree is what git-lfs leaves too.
    defer if (!done) fs.removeLeftover(io, wt, temp_path);
    {
        defer out.close(io);
        var write_buf: [64 * 1024]u8 = undefined;
        var fw = out.writer(io, &write_buf);
        var read_buf: [64 * 1024]u8 = undefined;
        var fr = lfs_input.stream(io, source, &read_buf);
        _ = fr.interface.streamRemaining(&fw.interface) catch |err| switch (err) {
            error.ReadFailed => return fr.err.?,
            error.WriteFailed => return fw.err.?,
        };
        fw.interface.flush() catch return fw.err.?;
    }
    const replaced = try fs.permissionsAt(io, wt, path);
    if (replaced != null and fs.isReadOnly(replaced.?.permissions)) {
        const made = (try fs.permissionsAt(io, wt, temp_path)) orelse return error.FileNotFound;
        try fs.setFilePermissions(io, wt, temp_path, fs.withReadOnly(made.permissions, true));
    }
    const written = (try fs.statAt(io, wt, temp_path)) orelse return error.FileNotFound;
    if (!try file.stands(gpa, io, wt)) return .left;
    try fs.rename(io, wt, temp_path, path);
    done = true;
    // A rename changes no more than the status-change time.
    const now = (try fs.statAt(io, wt, path)) orelse return .{ .replaced = null };
    const same = written.stat.matches(now.stat, .{ .trust_ctime = false, .resolution = .nanosecond });
    return .{ .replaced = if (same) now.stat else null };
}

/// Upload the LFS objects among `pushed` — the objects a push is about to
/// send, each with the path it was found at — that the server does not
/// have, as git-lfs's pre-push hook uploads them. A blob that is not a
/// pointer is not looked at twice.
pub fn pushObjects(io: Io, server: *lfsapi.Server, db: *odb_mod.Odb, pushed: []const odb_mod.PackEntry, options: Options) transfer.FetchError!Outcome {
    const gpa = server.gpa;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var objects: std.ArrayList(Object) = .empty;
    for (pushed) |e| {
        if (e.hint.len == 0) continue;
        const header = try db.readHeader(io, e.oid);
        if (header.type != .blob or header.size >= lfs.pointer_size_cutoff or header.size == 0) continue;
        const found = try db.read(io, e.oid);
        defer db.allocator().free(found.bytes);
        const pointer = lfs.Pointer.recognize(found.bytes) orelse continue;
        if (pointer.size == 0) continue;
        try objects.append(arena, .of(pointer, e.hint));
    }
    return upload(io, server, objects.items, options);
}

const testing = std.testing;

/// An `Io` whose stat is the bug std's is on Linux for a component of 256
/// bytes or more, and counts what asks it: this file is relic_lfs's, which
/// cannot reach the core's `testing/io.zig` for `LongNames`.
const NoStat = shakedown.Layer(struct { met: usize = 0 }, .{ .dirStatFile = noStat });

fn noStat(userdata: ?*anyopaque, _: Io.Dir, _: []const u8, _: Io.Dir.StatFileOptions) Io.Dir.StatFileError!Io.File.Stat {
    NoStat.of(userdata).state.met += 1;
    return error.Unexpected;
}

test "an alternate with a name too long for a file has no reference directory, and no object" {
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const long: *const [256]u8 = &@splat('n');
    var layer: NoStat = .init(testing.io, .{});
    const io = layer.io();
    const store: lfs.Store = .{ .base = .of(tmp.dir), .root = "lfs" };
    const there = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    const away = try arena.print("{s}/{s}", .{ there, long });
    try testing.expectEqual(@as(usize, 0), (try referenceDirs(arena, io, &store, &.{ try arena.print("{s}/objects", .{away}), "../" ++ long ++ "/objects" })).len);
    const pointer: lfs.Pointer = .{ .oid = @splat('a'), .size = 1 };
    try testing.expect(!try fromReference(io, &store, &.{away}, &pointer));
    try testing.expectEqual(@as(usize, 0), layer.state.met);
}

test "a batch answer is read as git-lfs reads it, legacy links and errors included" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const oid = "5891b5b522d5df086d0ff0b110fbd9d21bb4fc7163af34d08286a2e846f6be03";
    const answer = try parseBatch(a, .init("{\"transfer\":\"basic\",\"objects\":[" ++
        "{\"oid\":\"" ++ oid ++ "\",\"size\":6,\"authenticated\":true,\"actions\":{\"download\":{\"href\":\"https://x/o\",\"header\":{\"A\":\"b\"},\"expires_in\":60}},\"extra\":1}," ++
        "{\"oid\":\"" ++ oid ++ "\",\"size\":6,\"_links\":{\"upload\":{\"href\":\"https://x/u\"},\"verify\":{\"href\":\"https://x/v\"}}}," ++
        "{\"oid\":\"" ++ oid ++ "\",\"size\":6,\"error\":{\"code\":404,\"message\":\"Object does not exist\"}}" ++
        "],\"hash_algo\":\"sha256\"}"));
    try testing.expectEqual(@as(usize, 3), answer.objects.len);
    try testing.expect(answer.objects[0].authenticated);
    const d = answer.objects[0].action(.download).?;
    try testing.expectEqualStrings("https://x/o", d.href);
    try testing.expectEqualStrings("b", (try d.headers(a))[0].value);
    try testing.expectEqualStrings("https://x/u", answer.objects[1].action(.upload).?.href);
    try testing.expectEqualStrings("https://x/v", answer.objects[1].action(.verify).?.href);
    try testing.expectEqual(@as(i64, 404), answer.objects[2].@"error".?.code);

    try testing.expectError(error.MalformedResponse, parseBatch(a, .init("{\"objects\":[],\"hash_algo\":\"sha512\"}")));
    try testing.expectError(error.MalformedResponse, parseBatch(a, .init("{\"objects\":[{\"oid\":\"../../etc/passwd\",\"size\":1}]}")));
    try testing.expectError(error.MalformedResponse, parseBatch(a, .init("[")));
}

test "a batch request is written as git-lfs writes one" {
    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    const oid = "5891b5b522d5df086d0ff0b110fbd9d21bb4fc7163af34d08286a2e846f6be03";
    try writeBatchRequest(&out.writer, .download, &.{.{ .oid = oid.*, .size = 6 }}, "refs/heads/main");
    try testing.expectEqualStrings("{\"operation\":\"download\",\"objects\":[{\"oid\":\"" ++ oid ++ "\",\"size\":6}],\"ref\":{\"name\":\"refs/heads/main\"},\"hash_algo\":\"sha256\"}", out.written());
}

test "a Retry-After longer than lfs.transfer.maxRetryTime fails the retry, however long it is" {
    const l: Limits = .{ .batch_size = 100, .max_retries = 8, .max_retry_delay = .fromRaw(10), .max_retry_time = .fromRaw(300), .max_verifies = 3, .concurrency = 8, .allow_incomplete_push = false };
    try testing.expect(l.retryDelay(1, null).?.eql(Limits.Millis.fromRaw(250).convert(.nanosecond, i96, .exact)));
    try testing.expect(l.retryDelay(1, lfsapi.parseRetryAfter("300", null)).?.eql(Limits.Seconds.fromRaw(300).convert(.nanosecond, i96, .exact)));
    try testing.expectEqual(@as(?Limits.Nanos, null), l.retryDelay(1, lfsapi.parseRetryAfter("301", null)));
    // Past a u32 of seconds is still a wait, and fails rather than retrying
    // on the backoff.
    try testing.expectEqual(@as(?Limits.Nanos, null), l.retryDelay(1, lfsapi.parseRetryAfter("4294967296", null)));
    try testing.expectEqual(@as(?Limits.Nanos, null), l.retryDelay(1, lfsapi.parseRetryAfter("18446744073709551615", null)));
}

test "the backoff is git-lfs's: a quarter second, doubling, capped" {
    const l: Limits = .{ .batch_size = 100, .max_retries = 8, .max_retry_delay = .fromRaw(10), .max_retry_time = .fromRaw(300), .max_verifies = 3, .concurrency = 8, .allow_incomplete_push = false };
    try testing.expectEqual(@as(u64, 250), l.backoff(1).raw());
    try testing.expectEqual(@as(u64, 500), l.backoff(2).raw());
    try testing.expectEqual(@as(u64, 8000), l.backoff(6).raw());
    try testing.expectEqual(@as(u64, 10000), l.backoff(7).raw());
    try testing.expectEqual(@as(u64, 10000), l.backoff(40).raw());
}

test "fuzz: any batch answer is read or refused by name" {
    try shakedown.check(testing.allocator, {}, fuzzBatch, .{});
}

fn fuzzBatch(_: void, case: *shakedown.Case) anyerror!void {
    var scratch: [1024]u8 = undefined;
    const n = shakedown.gen.intRange(case.source, usize, 0, scratch.len);
    case.source.bytes(scratch[0..n]);
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const answer = parseBatch(a, .init(scratch[0..n])) catch |err| switch (err) {
        error.MalformedResponse => return,
        else => return err,
    };
    for (answer.objects) |*o| {
        try testing.expect(isOid(o.oid));
        inline for (.{ Rel.download, Rel.upload, Rel.verify }) |rel| {
            if (o.action(rel)) |act| _ = act.headers(a) catch |err| switch (err) {
                error.InvalidHttpHeader => {},
                else => return err,
            };
        }
    }
}

test "fuzz: any lines of an ssh batch answer are read or refused by name" {
    try shakedown.check(testing.allocator, {}, fuzzSshBatch, .{});
}

fn fuzzSshBatch(_: void, case: *shakedown.Case) anyerror!void {
    var scratch: [512]u8 = undefined;
    const len = shakedown.gen.intRange(case.source, usize, 0, scratch.len);
    case.source.bytes(scratch[0..len]);
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var lines: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, scratch[0..len], '\n');
    while (it.next()) |line| try lines.append(a, line);
    _ = parseSshBatch(a, .init(lines.items)) catch |err| switch (err) {
        error.MalformedResponse => return,
        else => return err,
    };
}

test "an ssh batch answer's lines become the objects and actions git-lfs reads from them" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const b = &@as([64]u8, @splat('b'));
    const c = &@as([64]u8, @splat('c'));
    const got = try parseSshBatch(a, .init(&.{
        c ++ " 3 noop",
        b ++ " 5 download id=x token=y expires-in=60",
        b ++ " 5 verify",
    }));
    try testing.expectEqual(@as(usize, 2), got.objects.len);
    try testing.expectEqualStrings(b, got.objects[0].oid);
    const dl = got.objects[0].action(.download).?;
    try testing.expectEqualStrings("x", dl.id.?);
    try testing.expectEqualStrings("y", dl.token.?);
    try testing.expectEqual(@as(i64, 60), dl.expires_in);
    try testing.expect(got.objects[0].action(.verify) != null);
    try testing.expect(got.objects[1].action(.download) == null);
    try testing.expectError(error.MalformedResponse, parseSshBatch(a, .init(&.{"short line"})));
    try testing.expectError(error.MalformedResponse, parseSshBatch(a, .init(&.{b ++ " x download"})));
    try testing.expectError(error.MalformedResponse, parseSshBatch(a, .init(&.{b ++ " 1 download expires-at=soon"})));
}

test "LFS URL rewriting preserves allocation resource failures" {
    var config = try config_mod.Config.parseText(testing.allocator, "[lfs.transfer]\nenablehrefrewrite = true\n[url \"https://new/\"]\ninsteadOf = https://old/\npushInsteadOf = https://old/\n", .local);
    defer config.deinit();
    var server: lfsapi.Server = undefined;
    server.settings = .{ .gpa = testing.allocator, .config = &config };
    var state: Run = undefined;
    state.server = &server;
    inline for (.{ lfsapi.Operation.download, lfsapi.Operation.upload }) |op| {
        state.operation = op;
        var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 0 });
        try testing.expectError(error.OutOfMemory, rewriteHref(&state, failing.allocator(), "https://old/object"));
    }
}

test "a recent-fetch span past what a timestamp holds reaches back past every commit" {
    try std.testing.expectEqual(@as(i64, 1_000_000 - 7 * 86400), daysBefore(1_000_000, 7));
    try std.testing.expectEqual(@as(i64, std.math.minInt(i64)), daysBefore(1_000_000, std.math.maxInt(i64)));
    try std.testing.expectEqual(@as(i64, std.math.minInt(i64)), daysBefore(std.math.minInt(i64) + 1, 2));
}
