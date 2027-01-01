//! Locks on paths, held on a remote's LFS server: git-lfs's locking API, the
//! read-only working files it keeps for paths marked `lockable`, and the check
//! a push makes against other people's locks.
//!
//! A lock is the server's: `POST <endpoint>/locks` takes one, `GET /locks`
//! lists them, `POST /locks/verify` lists them split into the person's own and
//! everyone else's — which is how the server says who the person is — and
//! `POST /locks/<id>/unlock` gives one back, or breaks someone else's when
//! forced. Each request names the ref the lock is for, as git-lfs names it:
//! the branch the current one pushes to.
//!
//! What the server last said is kept where git-lfs keeps it, so either can
//! show it offline: the listing at `<lfs>/cache/locks/<ref>/remote` and the
//! split at `<lfs>/cache/locks/<ref>/verifiable`, under the repository's LFS
//! directory, in git-lfs's own JSON. A lock taken or given back here updates
//! those that are there, and makes neither: a file that held one lock would
//! say it is all the server has. A lock taken with no split to add it to is
//! kept beside them, in `taken`, a list in the same JSON that git-lfs does
//! not read, until a verify brings the split. `Table` is the view a program
//! shows a person: a path, who holds it, since when, and whether it is the
//! person themselves.
//!
//! A path with the `lockable` attribute is kept read-only in the working tree
//! unless the person holds its lock, which is how git-lfs reminds someone to
//! take a lock before editing a file nobody can merge. `fixWriteFlags` sets
//! the bits as git-lfs's post-checkout hook sets them, from what is cached for
//! every ref, since a lock is still held once another branch is checked out;
//! and `lock` and `unlock` set them for the path they touch. A lock taken by
//! git-lfs is known here once a verify has listed it: the record git-lfs
//! keeps of its own (`lockcache.db`) is not read.
//! `lfs.setlockablereadonly` false turns all of it off, as in git-lfs.

const ErrorNamespace = @This();
const Self = @This();

const std = @import("std");
const shakedown = @import("shakedown");
const aegis = @import("aegis");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const core = @import("relic_core");
const repo_mod = core.repo;
const attributes = core.patterns.attributes;
const fs = core.fs.engine;
const worktree = core.worktree.engine;
const lfs = @import("lfs.zig");
const lfsapi = @import("api.zig");
const lfs_settings = @import("settings.zig");
const lfsssh = @import("ssh.zig");
const time_text = @import("time_text.zig");
const go_text = @import("go_text.zig");
const index_mod = core.index;

const Repository = repo_mod.Repository;

/// Errors from the locking API and the files it keeps.
pub const Error = error{
    /// The server has no locking API: it answered 404 or 501.
    LockingUnsupported,
    /// No lock is held on that path, or none has that id.
    LockNotFound,
    /// More than one lock matched the path, which a server should never
    /// allow.
    LockAmbiguous,
    /// The lock is someone else's, and the unlock was not forced.
    LockOwnedByOther,
    /// The server would not take or give back a lock, for a reason of its
    /// own: `Server.client.message` holds it.
    LockRefused,
    /// A path that is not inside the working tree, or is a directory.
    InvalidLockPath,
    /// A listing came to more than `Options.max_message_bytes`.
    MessageTooLarge,
} || attributes.Error || lfsapi.Error || fs.AtomicWriteError || fs.LockFile.OpenError || Io.Dir.CreateDirPathError || Io.Dir.StatFileError ||
    Io.Dir.SetFilePermissionsError || Io.Dir.OpenError || Io.Dir.Iterator.Error || Io.Dir.DeleteFileError || repo_mod.Error || index_mod.ReadError ||
    lfs_settings.Settings.LoadRepoError || lfs.Lfs.LoadError;

/// A lock, as the server reports it. Every slice is owned by whatever
/// returned it.
pub const Lock = struct {
    id: []const u8,
    /// `/`-separated, from the top of the working tree.
    path: []const u8,
    /// Who holds it, as the server names them.
    owner: ?[]const u8 = null,
    /// When it was taken; Go's zero time when the server gave none.
    locked_at: time_text.GoTime = .{},
};

//=====================================================================
// The API's JSON
//=====================================================================

/// A lock as git-lfs's Go reads one (`locking.Lock`, its owner a `*User`).
const LockJson = struct {
    id: []const u8 = "",
    path: []const u8 = "",
    owner: ?struct { name: []const u8 = "" } = null,
    locked_at: time_text.GoTime = .{},

    fn toLock(j: LockJson) Lock {
        return .{ .id = j.id, .path = j.path, .owner = if (j.owner) |o| o.name else null, .locked_at = j.locked_at };
    }
};

/// An answer to taking or giving back a lock.
pub const LockAnswer = struct {
    lock: ?Lock = null,
    message: ?[]const u8 = null,
};

/// One page of a listing.
pub const ListPage = struct {
    locks: []const Lock = &.{},
    next_cursor: ?[]const u8 = null,
    message: ?[]const u8 = null,
};

/// One page of a verify answer.
pub const VerifyPage = struct {
    ours: []const Lock = &.{},
    theirs: []const Lock = &.{},
    next_cursor: ?[]const u8 = null,
    message: ?[]const u8 = null,
};

/// An answer, or a cache file, read as git-lfs's `json.Decoder` reads either:
/// the first value, what follows it left.
fn parseJson(comptime T: type, arena: Allocator, text: lfsapi.Unparsed) (Allocator.Error || error{MalformedResponse})!T {
    return lfsapi.parseJson(T, arena, text, .http);
}

fn toLocks(arena: Allocator, raw: []const LockJson) (Allocator.Error || error{MalformedResponse})![]const Lock {
    const out = try arena.alloc(Lock, raw.len);
    for (raw, out) |j, *l| {
        if (j.id.len == 0) return error.MalformedResponse;
        l.* = j.toLock();
    }
    return out;
}

/// Errors from `parseLockAnswer`.
pub const ParseLockAnswerError = Allocator.Error || error{MalformedResponse};

/// Read an answer to `POST /locks` or `POST /locks/<id>/unlock`.
pub fn parseLockAnswer(arena: Allocator, answer: lfsapi.Unparsed) ParseLockAnswerError!LockAnswer {
    const Raw = struct {
        lock: ?LockJson = null,
        message: []const u8 = "",
        // Read as git-lfs reads them, though nothing uses them: a value of
        // another kind refuses the answer, as it does git-lfs's.
        documentation_url: []const u8 = "",
        request_id: []const u8 = "",
    };
    const raw = try parseJson(Raw, arena, answer);
    const message: ?[]const u8 = if (raw.message.len != 0) raw.message else null;
    if (raw.lock) |l| {
        if (l.id.len == 0) return error.MalformedResponse;
        return .{ .lock = l.toLock(), .message = message };
    }
    return .{ .message = message };
}

/// Errors from `parseListPage`.
pub const ParseListPageError = Allocator.Error || error{MalformedResponse};

/// Read a page of `GET /locks`, or the `remote` cache git-lfs writes, which
/// is a bare array of locks.
pub fn parseListPage(arena: Allocator, page: lfsapi.Unparsed) ParseListPageError!ListPage {
    const trimmed = std.mem.trim(u8, page.readForParse(), " \t\r\n");
    if (trimmed.len != 0 and trimmed[0] == '[') {
        return .{ .locks = try toLocks(arena, try parseJson([]const LockJson, arena, page)) };
    }
    const Raw = struct {
        locks: []const LockJson = &.{},
        next_cursor: []const u8 = "",
        message: []const u8 = "",
        // Read as git-lfs reads them, though nothing uses them: a value of
        // another kind refuses the answer, as it does git-lfs's.
        documentation_url: []const u8 = "",
        request_id: []const u8 = "",
    };
    const raw = try parseJson(Raw, arena, page);
    return .{ .locks = try toLocks(arena, raw.locks), .next_cursor = nonEmpty(raw.next_cursor), .message = nonEmpty(raw.message) };
}

/// Errors from `parseVerifyPage`.
pub const ParseVerifyPageError = Allocator.Error || error{MalformedResponse};

/// Read a page of `POST /locks/verify`, or the `verifiable` cache.
pub fn parseVerifyPage(arena: Allocator, page: lfsapi.Unparsed) ParseVerifyPageError!VerifyPage {
    const Raw = struct {
        ours: []const LockJson = &.{},
        theirs: []const LockJson = &.{},
        next_cursor: []const u8 = "",
        message: []const u8 = "",
        // Read as git-lfs reads them, though nothing uses them: a value of
        // another kind refuses the answer, as it does git-lfs's.
        documentation_url: []const u8 = "",
        request_id: []const u8 = "",
    };
    const raw = try parseJson(Raw, arena, page);
    return .{
        .ours = try toLocks(arena, raw.ours),
        .theirs = try toLocks(arena, raw.theirs),
        .next_cursor = nonEmpty(raw.next_cursor),
        .message = nonEmpty(raw.message),
    };
}

/// A Go string git-lfs tests against `""`, as an optional.
fn nonEmpty(text: []const u8) ?[]const u8 {
    return if (text.len != 0) text else null;
}

/// A lock as git-lfs's Go writes one. A path or an owner need not be UTF-8,
/// and is a string all the same.
const LockText = struct {
    id: go_text.Json,
    path: go_text.Json,
    owner: ?struct { name: go_text.Json },
    locked_at: time_text.GoTime,

    fn of(arena: Allocator, l: Lock) Allocator.Error!LockText {
        return .{
            .id = try go_text.json(arena, l.id),
            .path = try go_text.json(arena, l.path),
            .owner = if (l.owner) |name| .{ .name = try go_text.json(arena, name) } else null,
            .locked_at = l.locked_at,
        };
    }

    fn all(arena: Allocator, held: []const Lock) Allocator.Error![]const LockText {
        const out = try arena.alloc(LockText, held.len);
        for (held, out) |l, *to| to.* = try of(arena, l);
        return out;
    }
};

/// A page of a verify as it is written, and with no cursor the `verifiable`
/// cache.
const SplitText = struct {
    ours: []const LockText,
    theirs: []const LockText,
    next_cursor: ?go_text.Json = null,

    fn of(arena: Allocator, ours: []const Lock, theirs: []const Lock) Allocator.Error!SplitText {
        return .{ .ours = try LockText.all(arena, ours), .theirs = try LockText.all(arena, theirs) };
    }
};

fn optionalText(arena: Allocator, text: ?[]const u8) Allocator.Error!?go_text.Json {
    return if (text) |t| try go_text.json(arena, t) else null;
}

/// What a cache file holds: `value` and a line break, as
/// `json.Encoder.Encode` ends one; or nothing, as git-lfs's file is left when
/// Go refuses to write a time in it, which then reads as no cache.
fn encoded(arena: Allocator, value: anytype) Allocator.Error![]const u8 {
    var out: Io.Writer.Allocating = .init(arena);
    go_text.write(arena, &out.writer, value) catch |err| switch (err) {
        error.UnwritableTime => return "",
        error.WriteFailed, error.OutOfMemory => return error.OutOfMemory,
    };
    out.writer.writeByte('\n') catch return error.OutOfMemory;
    return out.written();
}

/// A request's `ref`, which names the branch a lock is for.
pub const RefJson = struct { name: []const u8 = "" };

/// `POST /locks`, as a server reads it (git-lfs's `lockRequest`).
pub const LockRequest = struct {
    path: []const u8 = "",
    ref: ?RefJson = null,
};

/// `POST /locks/<id>/unlock`, as a server reads it (`unlockRequest`).
pub const UnlockRequest = struct {
    force: bool = false,
    ref: ?RefJson = null,
};

/// `POST /locks/verify`, as a server reads it (`lockVerifiableRequest`).
pub const VerifyRequest = struct {
    cursor: []const u8 = "",
    limit: i64 = 0,
    ref: ?RefJson = null,
};

/// Errors from reading a request.
pub const ParseRequestError = Allocator.Error || error{MalformedResponse};

/// A request body read into `T` (`LockRequest`, `UnlockRequest` or
/// `VerifyRequest`) as git-lfs's Go reads JSON. An empty body is every
/// field's default, as git-lfs sends no body for an unlock it does not
/// force.
pub fn parseRequest(comptime T: type, arena: Allocator, body: lfsapi.Unparsed) ParseRequestError!T {
    if (std.mem.trim(u8, body.readForParse(), " \t\r\n").len == 0) return .{};
    return lfsapi.parseJson(T, arena, body, .program);
}

/// Errors from writing an answer.
pub const WriteAnswerError = go_text.WriteError;

/// An answer to taking or giving back a lock, as git-lfs's Go writes one
/// (`lockResponse`): the lock, and a message when there is one. What writing
/// it holds is `arena`'s, here and in the three below.
pub fn writeLockAnswer(arena: Allocator, w: *Io.Writer, l: ?Lock, message: ?[]const u8) WriteAnswerError!void {
    const Json = struct { lock: ?LockText, message: ?go_text.Json };
    const answer: Json = .{
        .lock = if (l) |held| try LockText.of(arena, held) else null,
        .message = try optionalText(arena, message),
    };
    return go_text.write(arena, w, answer);
}

/// A page of `GET /locks` (`lockList`).
pub fn writeListPage(arena: Allocator, w: *Io.Writer, page: []const Lock, next_cursor: ?[]const u8) WriteAnswerError!void {
    const Json = struct { locks: []const LockText, next_cursor: ?go_text.Json };
    const listing: Json = .{ .locks = try LockText.all(arena, page), .next_cursor = try optionalText(arena, next_cursor) };
    return go_text.write(arena, w, listing);
}

/// A page of `POST /locks/verify` (`lockVerifiableList`).
pub fn writeVerifyPage(arena: Allocator, w: *Io.Writer, ours: []const Lock, theirs: []const Lock, next_cursor: ?[]const u8) WriteAnswerError!void {
    var split: SplitText = try .of(arena, ours, theirs);
    split.next_cursor = try optionalText(arena, next_cursor);
    return go_text.write(arena, w, split);
}

/// Locks as a bare array, as git-lfs writes its `remote` cache, a line
/// break after it; `parseListPage` reads it back.
pub fn writeLockList(arena: Allocator, w: *Io.Writer, held: []const Lock) WriteAnswerError!void {
    try go_text.write(arena, w, try LockText.all(arena, held));
    try w.writeByte('\n');
}

//=====================================================================
// Operations
//=====================================================================

/// How a lock operation runs.
pub const Options = struct {
    /// Break a lock owned by someone else during unlock.
    force: bool = false,
    /// The ref the lock is for, as git-lfs names it: `refs/heads/main`.
    /// `null` takes the one git-lfs would: the branch at the remote that the
    /// current one pushes to, or `HEAD` when it is detached.
    ref: ?[]const u8 = null,
    /// The most a listing's pages may come to together; past it the listing
    /// is `error.MessageTooLarge`. A million locks come to about 150 MB.
    max_message_bytes: aegis.units.Bytes(u64) = .literal("1GiB"),
};

/// What taking a lock came to.
pub const Acquired = union(enum) {
    /// The lock is the person's now.
    locked: Lock,
    /// Someone holds it already: the server's answer says who.
    held: Lock,
};

/// The locks, split by the server into the person's and everyone else's.
pub const Verified = struct {
    pub const Error = ErrorNamespace.Error;

    arena: std.heap.ArenaAllocator,
    ours: []const Lock,
    theirs: []const Lock,

    /// Release everything.
    pub fn deinit(v: *Verified) void {
        v.arena.deinit();
        v.* = undefined;
    }
};

/// A listing of locks.
pub const Listing = struct {
    pub const Error = ErrorNamespace.Error;

    arena: std.heap.ArenaAllocator,
    locks: []const Lock,

    /// Release everything.
    pub fn deinit(l: *Listing) void {
        l.arena.deinit();
        l.* = undefined;
    }
};

/// The ref a lock request to `server` names: the caller's, else git-lfs's,
/// `lfsapi.lockRef`.
fn refFor(arena: Allocator, io: Io, server: *const lfsapi.Server, repo: *Repository, options: Options) Error![]const u8 {
    return options.ref orelse lfsapi.lockRef(arena, io, repo, &server.settings, server.remote);
}

/// A request's `ref` as it is written.
const RefText = struct {
    name: go_text.Json,

    fn of(arena: Allocator, ref: ?[]const u8) Allocator.Error!?RefText {
        return if (ref) |name| .{ .name = try go_text.json(arena, name) } else null;
    }
};

/// A request's body: `value`, which holds no time.
fn requestBody(arena: Allocator, value: anytype) Allocator.Error![]const u8 {
    var out: Io.Writer.Allocating = .init(arena);
    go_text.write(arena, &out.writer, value) catch |err| switch (err) {
        error.UnwritableTime => aegis.assert.never("a request about locks holds no time"),
        error.WriteFailed, error.OutOfMemory => return error.OutOfMemory,
    };
    return out.written();
}

pub const LockOptions = struct { path: []const u8, request: Options = .{} };

/// Take the lock on `path`, as `git lfs lock <path>` takes it. On success the
/// file, when it is there, is made writable, and what is cached says the lock
/// is the person's.
pub fn lock(arena: Allocator, io: Io, server: *lfsapi.Server, repo: *Repository, with: LockOptions) Self.Error!Acquired {
    const path = with.path;
    const options = with.request;
    try checkPath(path);
    const ref = try refFor(arena, io, server, repo, options);
    if (try server.client.sshTransfer(io, .upload)) |t| {
        const acquired = try sshLock(arena, io, server, t, path, ref);
        switch (acquired) {
            .locked => |taken| try tookLock(arena, io, server, repo, taken, path, ref),
            .held => {},
        }
        return acquired;
    }
    const Asked = struct { path: go_text.Json, ref: ?RefText };
    const asked: Asked = .{ .path = try go_text.json(arena, path), .ref = try RefText.of(arena, ref) };
    const body = try requestBody(arena, asked);
    const ex = try server.client.api(io, .{ .operation = .upload, .method = .POST, .suffix = "locks", .body = body, .network_retries = 0 });
    defer ex.deinit(io);
    const status = ex.status();
    if (status == .not_found or status == .not_implemented) {
        try server.client.noteStatus(io, ex, "lock");
        return error.LockingUnsupported;
    }
    if (status == .unauthorized or status == .forbidden) return server.client.failStatus(io, ex, "lock");
    const answer = try parseLockAnswer(arena, try ex.readJson(io, 1 << 20));
    if (status == .conflict) {
        if (answer.lock) |held| return .{ .held = held };
        return error.LockRefused;
    }
    const taken = answer.lock orelse {
        try server.client.noteStatus(io, ex, answer.message orelse "lock");
        return error.LockRefused;
    };
    if (status.class() != .success) return error.LockRefused;
    try tookLock(arena, io, server, repo, taken, path, ref);
    return .{ .locked = taken };
}

/// A lock taken: what is cached says it is the person's, and the file asked
/// for — `path`, never the path the server answered with — is made
/// writable, as git-lfs's `LockFile` makes the path it asked about writable.
fn tookLock(arena: Allocator, io: Io, server: *lfsapi.Server, repo: *Repository, taken: Lock, path: []const u8, ref: ?[]const u8) Error!void {
    {
        var held = try Cache.hold(io, server);
        defer held.deinit(io);
        var cache = try Cache.load(arena, io, server, ref);
        try cache.addOurs(arena, taken);
        try cache.save(arena, io, server, ref);
    }
    if (repo.workDirectory()) |wt| _ = try setWritable(io, wt, path, true);
}

pub const UnlockOptions = struct { id: []const u8, request: Options = .{} };

/// Give back the lock with `id`, or break someone else's with `force`, as
/// `git lfs unlock --id` does. The file is made read-only again when it is
/// lockable, and the caches forget the lock.
pub fn unlock(arena: Allocator, io: Io, server: *lfsapi.Server, repo: *Repository, with: UnlockOptions) Self.Error!Lock {
    const id = with.id;
    const options = with.request;
    return unlockAsked(arena, io, server, repo, id, null, options.force, options);
}

/// `unlock`, for the lock on `asked` when the caller named the path.
fn unlockAsked(arena: Allocator, io: Io, server: *lfsapi.Server, repo: *Repository, id: []const u8, asked: ?[]const u8, force: bool, options: Options) Self.Error!Lock {
    const ref = try refFor(arena, io, server, repo, options);
    if (try server.client.sshTransfer(io, .upload)) |t| {
        const released = try sshUnlock(arena, io, server, t, id, ref);
        try gaveBack(arena, io, server, repo, released, asked, id);
        return released;
    }
    const Request = struct { force: bool, ref: ?RefText };
    const request: Request = .{ .force = force, .ref = try RefText.of(arena, ref) };
    const body = try requestBody(arena, request);
    const suffix = try arena.print("locks/{s}/unlock", .{id});
    const ex = try server.client.api(io, .{ .operation = .upload, .method = .POST, .suffix = suffix, .body = body, .network_retries = 0 });
    defer ex.deinit(io);
    const status = ex.status();
    switch (status) {
        .not_implemented => {
            try server.client.noteStatus(io, ex, "unlock");
            return error.LockingUnsupported;
        },
        .not_found => {
            try server.client.noteStatus(io, ex, "unlock");
            return error.LockNotFound;
        },
        .forbidden => {
            try server.client.noteStatus(io, ex, "unlock");
            return error.LockOwnedByOther;
        },
        .unauthorized => return server.client.failStatus(io, ex, "unlock"),
        else => {},
    }
    const answer = try parseLockAnswer(arena, try ex.readJson(io, 1 << 20));
    if (answer.message) |m| {
        if (answer.lock == null or status.class() != .success) {
            try server.client.noteStatus(io, ex, m);
            return error.LockRefused;
        }
    }
    const released = answer.lock orelse return error.LockRefused;
    try gaveBack(arena, io, server, repo, released, asked, id);
    return released;
}

/// A lock given back: the caches forget it, whichever ref it was cached
/// for, and the file is read-only again when it is lockable. The file is the
/// one the caller `asked` about; for a lock given back by id, the path the
/// server answered with, only when it is a plain path inside the working
/// tree — a server cannot reach any other file.
fn gaveBack(arena: Allocator, io: Io, server: *lfsapi.Server, repo: *Repository, released: Lock, asked: ?[]const u8, id: []const u8) Error!void {
    {
        var held = try Cache.hold(io, server);
        defer held.deinit(io);
        for (try Cache.refs(arena, io, server.store())) |ref| {
            var cache = try Cache.load(arena, io, server, ref);
            if (try cache.remove(arena, id)) try cache.save(arena, io, server, ref);
        }
    }
    // A path the server answered with that is no plain path inside the
    // working tree names no file here.
    const path = asked orelse (if (checkPath(released.path)) released.path else |_| null) orelse return;
    if (repo.workDirectory()) |wt| {
        const environ = if (server.client.options.means.programs) |programs| programs.environ else null;
        if (readOnlyWanted(&server.settings, environ)) {
            var lockables = try Lockables.load(io, repo);
            defer lockables.deinit();
            if (try lockables.isLockable(arena, io, path)) _ = try setWritable(io, wt, path, false);
        }
    }
}

pub const UnlockPathOptions = struct { path: []const u8, request: Options = .{} };

/// Give back the lock on `path`: its id is asked for first, as `git lfs
/// unlock <path>` asks.
pub fn unlockPath(arena: Allocator, io: Io, server: *lfsapi.Server, repo: *Repository, with: UnlockPathOptions) Self.Error!Lock {
    const path = with.path;
    const options = with.request;
    const force = options.force;
    try checkPath(path);
    var found = try list(io, server, repo, .{ .path = path }, options);
    defer found.deinit();
    switch (found.locks.len) {
        0 => return error.LockNotFound,
        1 => {},
        else => return error.LockAmbiguous,
    }
    const id = try arena.dupe(u8, found.locks[0].id);
    return unlockAsked(arena, io, server, repo, id, path, force, options);
}

/// How far a listing has come, over HTTP or ssh, asked for or verified. It
/// ends: at a cursor seen before, a cycle longer than one included, or
/// `max_idle` pages running with no lock not listed yet, which are malformed
/// responses, and past `most`.
const Pagination = struct {
    /// What the pages may come to together, and what they have.
    most: aegis.units.Bytes(u64),
    taken: u64 = 0,
    seen: std.StringHashMapUnmanaged(void) = .empty,
    /// The ids listed, borrowed from the pages.
    ids: std.StringHashMapUnmanaged(void) = .empty,
    /// The ids before this page's, and the pages running that added none.
    known: usize = 0,
    idle: usize = 0,

    /// A server that leaves locks out once a page is cut may send an empty
    /// one with more to come, but not so many running.
    const max_idle = 100;

    /// Count a page of `len` bytes, before it is read.
    fn took(p: *Pagination, len: u64) error{MessageTooLarge}!void {
        if (len > p.most.raw() -| p.taken) return error.MessageTooLarge;
        p.taken += len;
    }

    fn saw(p: *Pagination, arena: Allocator, locks: []const Lock) Allocator.Error!void {
        for (locks) |l| try p.ids.put(arena, l.id, {});
    }

    fn next(p: *Pagination, arena: Allocator, cursor: ?[]const u8) Self.Error!?[]const u8 {
        const value = cursor orelse return null;
        if (value.len == 0) return null;
        p.idle = if (p.ids.count() == p.known) p.idle + 1 else 0;
        p.known = p.ids.count();
        if (p.idle == max_idle) return error.MalformedResponse;
        const entry = try p.seen.getOrPut(arena, value);
        if (entry.found_existing) return error.MalformedResponse;
        entry.key_ptr.* = try arena.dupe(u8, value);
        return entry.key_ptr.*;
    }
};

/// What a listing asks for.
pub const Filter = struct {
    path: ?[]const u8 = null,
    id: ?[]const u8 = null,
    /// The most locks returned; zero for all.
    limit: usize = 0,
};

/// List the locks on the server, following its pages, as `git lfs locks`
/// does. A full listing — no filter, no limit — is kept as the `remote`
/// cache.
pub fn list(io: Io, server: *lfsapi.Server, repo: *Repository, filter: Filter, options: Options) Self.Error!Listing {
    var out: Listing = .{ .arena = .init(server.gpa), .locks = &.{} };
    errdefer out.arena.deinit();
    const arena = out.arena.allocator();
    const ref = try refFor(arena, io, server, repo, options);
    const whole = filter.path == null and filter.id == null and filter.limit == 0;
    const before: Cache = if (whole) try .load(arena, io, server, ref) else .{};
    var locks: std.ArrayList(Lock) = .empty;
    var cursor: ?[]const u8 = null;
    var pages: Pagination = .{ .most = options.max_message_bytes };
    const ssh = try server.client.sshTransfer(io, .download);
    while (true) {
        if (ssh) |t| {
            const page = try sshListPage(arena, io, server, t, .{ .path = filter.path, .id = filter.id, .cursor = cursor, .limit = filter.limit, .refspec = ref, .verify = false });
            try pages.took(page.bytes);
            for (page.locks) |l| {
                try pages.saw(arena, &.{l.lock});
                try locks.append(arena, l.lock);
                if (filter.limit != 0 and locks.items.len >= filter.limit) break;
            }
            if (filter.limit != 0 and locks.items.len >= filter.limit) break;
            cursor = try pages.next(arena, page.next_cursor) orelse break;
            continue;
        }
        var query: std.ArrayList(u8) = .empty;
        try query.appendSlice(arena, "locks");
        var sep: u8 = '?';
        const params = [_]struct { []const u8, ?[]const u8 }{
            .{ "path", filter.path },
            .{ "id", filter.id },
            .{ "cursor", cursor },
            .{ "limit", if (filter.limit != 0) try arena.print("{d}", .{filter.limit}) else null },
            .{ "refspec", ref },
        };
        for (params) |p| {
            const value = p[1] orelse continue;
            try query.print(arena, "{c}{s}=", .{ sep, p[0] });
            try percentEncode(arena, &query, value);
            sep = '&';
        }
        const ex = try server.client.api(io, .{ .operation = .download, .method = .GET, .suffix = query.items, .body = null, .network_retries = 0 });
        defer ex.deinit(io);
        const status = ex.status();
        if (status == .not_found or status == .not_implemented) {
            try server.client.noteStatus(io, ex, "locks");
            return error.LockingUnsupported;
        }
        if (status != .ok) return server.client.failStatus(io, ex, "locks");
        const json = try ex.readJson(io, 64 << 20);
        try pages.took(json.readForParse().len);
        const page = try parseListPage(arena, json);
        if (page.message) |m| {
            try server.client.noteStatus(io, ex, m);
            return error.LockRefused;
        }
        try pages.saw(arena, page.locks);
        for (page.locks) |l| {
            try locks.append(arena, l);
            if (filter.limit != 0 and locks.items.len >= filter.limit) break;
        }
        if (filter.limit != 0 and locks.items.len >= filter.limit) break;
        cursor = try pages.next(arena, page.next_cursor) orelse break;
    }
    out.locks = try locks.toOwnedSlice(arena);
    if (whole) {
        var held = try Cache.hold(io, server);
        defer held.deinit(io);
        var cache = try Cache.load(arena, io, server, ref);
        cache.remote = try Cache.caughtUp(arena, out.locks, &before, &cache, &.{ cache.remote, cache.ours, cache.taken });
        cache.have_remote = true;
        // One the server does not list any more was broken.
        cache.taken = try Cache.within(arena, cache.taken, cache.remote);
        try cache.save(arena, io, server, ref);
    }
    return out;
}

/// Ask the server which locks are the person's and which are not, following
/// its pages, as `git lfs locks --verify` and the pre-push check ask. The
/// answer is kept as the `verifiable` cache.
pub fn verify(io: Io, server: *lfsapi.Server, repo: *Repository, options: Options) Self.Error!Verified {
    var out: Verified = .{ .arena = .init(server.gpa), .ours = &.{}, .theirs = &.{} };
    errdefer out.arena.deinit();
    const arena = out.arena.allocator();
    const ref = try refFor(arena, io, server, repo, options);
    const before: Cache = try .load(arena, io, server, ref);
    var ours: std.ArrayList(Lock) = .empty;
    var theirs: std.ArrayList(Lock) = .empty;
    var cursor: ?[]const u8 = null;
    var pages: Pagination = .{ .most = options.max_message_bytes };
    const ssh = try server.client.sshTransfer(io, .upload);
    while (true) {
        if (ssh) |t| {
            const page = try sshListPage(arena, io, server, t, .{ .cursor = cursor, .refspec = ref, .verify = true });
            try pages.took(page.bytes);
            for (page.locks) |l| {
                try pages.saw(arena, &.{l.lock});
                switch (l.who) {
                    .ours => try ours.append(arena, l.lock),
                    .theirs => try theirs.append(arena, l.lock),
                    .unknown => {},
                }
            }
            cursor = try pages.next(arena, page.next_cursor) orelse break;
            continue;
        }
        const Asked = struct { ref: ?RefText, cursor: ?go_text.Json };
        const asked: Asked = .{ .ref = try RefText.of(arena, ref), .cursor = try optionalText(arena, cursor) };
        const body = try requestBody(arena, asked);
        const ex = try server.client.api(io, .{ .operation = .upload, .method = .POST, .suffix = "locks/verify", .body = body, .network_retries = 0 });
        defer ex.deinit(io);
        const status = ex.status();
        if (status == .not_found or status == .not_implemented) {
            try server.client.noteStatus(io, ex, "locks/verify");
            return error.LockingUnsupported;
        }
        if (status != .ok) return server.client.failStatus(io, ex, "locks/verify");
        const json = try ex.readJson(io, 64 << 20);
        try pages.took(json.readForParse().len);
        const page = try parseVerifyPage(arena, json);
        if (page.message) |m| {
            try server.client.noteStatus(io, ex, m);
            return error.LockRefused;
        }
        try pages.saw(arena, page.ours);
        try pages.saw(arena, page.theirs);
        try ours.appendSlice(arena, page.ours);
        try theirs.appendSlice(arena, page.theirs);
        cursor = try pages.next(arena, page.next_cursor) orelse break;
    }
    out.ours = try ours.toOwnedSlice(arena);
    out.theirs = try theirs.toOwnedSlice(arena);
    var held = try Cache.hold(io, server);
    defer held.deinit(io);
    var cache = try Cache.load(arena, io, server, ref);
    const ours_now = try Cache.caughtUp(arena, out.ours, &before, &cache, &.{ cache.ours, cache.taken });
    const theirs_now = try Cache.caughtUp(arena, out.theirs, &before, &cache, &.{cache.theirs});
    cache.ours = ours_now;
    cache.theirs = theirs_now;
    cache.have_verifiable = true;
    cache.taken = &.{};
    try cache.save(arena, io, server, ref);
    return out;
}

//=====================================================================
// Over git-lfs's pure-ssh protocol
//=====================================================================

/// The status of a lock answer over ssh, as the HTTP API's would be.
fn sshFailed(io: Io, server: *lfsapi.Server, status: lfsssh.Status, what: []const u8) Error {
    sshSay(io, server, status, what);
    return switch (status.code) {
        404, 501 => error.LockingUnsupported,
        401 => error.AuthenticationFailed,
        else => error.LockRefused,
    };
}

/// Leave what the server said about a refused `what` as the client's message.
fn sshSay(io: Io, server: *lfsapi.Server, status: lfsssh.Status, what: []const u8) void {
    server.client.say(io, "{s}: status {d}{s}{s}", .{
        what,
        status.code,
        if (status.message() != null) ": " else "",
        status.message() orelse "",
    });
}

/// The lock an answer's `id`, `path`, `locked-at` and `ownername`
/// arguments describe, all four of which git-lfs requires.
fn sshLockOf(arena: Allocator, status: lfsssh.Status) Error!Lock {
    const id = status.arg("id") orelse return error.MalformedResponse;
    const path = status.arg("path") orelse return error.MalformedResponse;
    const at = status.arg("locked-at") orelse return error.MalformedResponse;
    const owner = status.arg("ownername") orelse return error.MalformedResponse;
    const locked_at = time_text.GoTime.parse(at) orelse return error.MalformedResponse;
    return .{ .id = try arena.dupe(u8, id), .path = try arena.dupe(u8, path), .owner = try arena.dupe(u8, owner), .locked_at = locked_at };
}

fn sshLock(arena: Allocator, io: Io, server: *lfsapi.Server, t: *lfsssh.Transfer, path: []const u8, ref: ?[]const u8) Error!Acquired {
    var held = try t.connection(io, 0);
    defer held.deinit(io);
    const conn = held.value();
    var args: std.ArrayList([]const u8) = .empty;
    try args.append(arena, try arena.print("path={s}", .{path}));
    if (ref) |r| try args.append(arena, try arena.print("refname={s}", .{r}));
    try conn.send(io, "lock", args.items);
    const status = try conn.readAnswer(arena, io);
    if (status.code == 409) return .{ .held = try sshLockOf(arena, status) };
    if (!status.ok()) return sshFailed(io, server, status, "lock");
    return .{ .locked = try sshLockOf(arena, status) };
}

/// git-lfs asks an unlock over ssh with the ref alone — a forced unlock is
/// no different there, and the server decides — and names the ref as its
/// `Ref.Name` does, `main` for `refs/heads/main`, where every other request
/// names it in full.
fn sshUnlock(arena: Allocator, io: Io, server: *lfsapi.Server, t: *lfsssh.Transfer, id: []const u8, ref: ?[]const u8) Error!Lock {
    var held = try t.connection(io, 0);
    defer held.deinit(io);
    const conn = held.value();
    var args: std.ArrayList([]const u8) = .empty;
    if (ref) |r| {
        var short = r;
        for ([_][]const u8{ "refs/heads/", "refs/tags/", "refs/remotes/" }) |prefix| {
            if (std.mem.startsWith(u8, r, prefix)) short = r[prefix.len..];
        }
        try args.append(arena, try arena.print("refname={s}", .{short}));
    }
    try conn.send(io, try arena.print("unlock {s}", .{id}), args.items);
    const status = try conn.readAnswer(arena, io);
    if (!status.ok()) {
        sshSay(io, server, status, "unlock");
        return switch (status.code) {
            404 => error.LockNotFound,
            403 => error.LockOwnedByOther,
            501 => error.LockingUnsupported,
            else => error.LockRefused,
        };
    }
    return sshLockOf(arena, status);
}

/// A lock a `list-lock` answer names, and whose the server says it is.
pub const SshListed = struct { lock: Lock, who: enum { ours, theirs, unknown } };

const SshQuery = struct {
    path: ?[]const u8 = null,
    id: ?[]const u8 = null,
    cursor: ?[]const u8 = null,
    limit: usize = 0,
    refspec: ?[]const u8 = null,
    /// A verify, which names the ref `refname`; a listing names it
    /// `refspec`, as git-lfs's query does.
    verify: bool,
};

/// A page of `list-lock`, and what its lines came to.
const SshPage = struct { locks: []const SshListed, next_cursor: ?[]const u8, bytes: u64 };

/// One page of `list-lock`: the locks, each declared by a `lock <id>` line
/// and described by `path`, `locked-at`, `ownername` and `owner` lines
/// naming the same id.
fn sshListPage(arena: Allocator, io: Io, server: *lfsapi.Server, t: *lfsssh.Transfer, q: SshQuery) Error!SshPage {
    var held = try t.connection(io, 0);
    defer held.deinit(io);
    const conn = held.value();
    var args: std.ArrayList([]const u8) = .empty;
    if (q.path) |v| try args.append(arena, try arena.print("path={s}", .{v}));
    if (q.id) |v| try args.append(arena, try arena.print("id={s}", .{v}));
    if (q.verify) {
        if (q.refspec) |v| try args.append(arena, try arena.print("refname={s}", .{v}));
        if (q.cursor) |v| try args.append(arena, try arena.print("cursor={s}", .{v}));
    } else {
        if (q.cursor) |v| try args.append(arena, try arena.print("cursor={s}", .{v}));
        if (q.limit != 0) try args.append(arena, try arena.print("limit={d}", .{q.limit}));
        if (q.refspec) |v| try args.append(arena, try arena.print("refspec={s}", .{v}));
    }
    try conn.send(io, "list-lock", args.items);
    const status = try conn.readAnswer(arena, io);
    if (!status.ok()) return sshFailed(io, server, status, if (q.verify) "locks/verify" else "locks");
    var bytes: u64 = 0;
    for (status.lines.readForParse()) |line| bytes += line.len;
    for (status.args) |arg| bytes += arg.len;
    return .{ .locks = try parseSshLocks(arena, status.lines), .next_cursor = status.arg("next-cursor"), .bytes = bytes };
}

/// Errors from `parseSshLocks`.
pub const ParseSshLocksError = Allocator.Error || error{MalformedResponse};

/// Read the lines of a `list-lock` answer: each lock declared by `lock
/// <id>` and described by `path`, `locked-at`, `ownername` and `owner`
/// lines naming the same id, as git-lfs reads them. Anything else is
/// `error.MalformedResponse`.
pub fn parseSshLocks(arena: Allocator, lines: lfsssh.Lines) ParseSshLocksError![]const SshListed {
    var out: std.ArrayList(SshListed) = .empty;
    for (lines.readForParse()) |line| {
        var it = std.mem.splitScalar(u8, line, ' ');
        const cmd = it.next() orelse return error.MalformedResponse;
        const id = it.next() orelse return error.MalformedResponse;
        if (std.mem.eql(u8, cmd, "lock")) {
            if (it.next() != null) return error.MalformedResponse;
            if (out.items.len != 0) try sshComplete(out.items[out.items.len - 1]);
            try out.append(arena, .{ .lock = .{ .id = id, .path = "" }, .who = .unknown });
            continue;
        }
        const value = it.rest();
        if (out.items.len == 0 or !std.mem.eql(u8, out.items[out.items.len - 1].lock.id, id)) return error.MalformedResponse;
        const last = &out.items[out.items.len - 1];
        if (std.mem.eql(u8, cmd, "path")) {
            last.lock.path = value;
        } else if (std.mem.eql(u8, cmd, "ownername")) {
            last.lock.owner = value;
        } else if (std.mem.eql(u8, cmd, "locked-at")) {
            last.lock.locked_at = time_text.GoTime.parse(value) orelse return error.MalformedResponse;
        } else if (std.mem.eql(u8, cmd, "owner")) {
            last.who = if (std.mem.eql(u8, value, "ours")) .ours else if (std.mem.eql(u8, value, "theirs")) .theirs else .unknown;
        }
    }
    if (out.items.len != 0) try sshComplete(out.items[out.items.len - 1]);
    return out.items;
}

fn sshComplete(l: SshListed) error{MalformedResponse}!void {
    if (l.lock.path.len == 0 or l.lock.owner == null or l.lock.locked_at.isZero()) return error.MalformedResponse;
}

fn percentEncode(a: Allocator, out: *std.ArrayList(u8), text: []const u8) Allocator.Error!void {
    for (text) |c| {
        if (std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c == '.' or c == '~' or c == '/') {
            try out.append(a, c);
        } else try out.print(a, "%{X:0>2}", .{c});
    }
}

/// A lock path must be a relative, `/`-separated path inside the tree.
fn checkPath(path: []const u8) Error!void {
    if (path.len == 0 or path[0] == '/' or std.mem.findScalar(u8, path, '\\') != null) return error.InvalidLockPath;
    var parts = std.mem.splitScalar(u8, path, '/');
    while (parts.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return error.InvalidLockPath;
    }
}

//=====================================================================
// The cache git-lfs keeps
//=====================================================================

/// The last listing and the last split, as git-lfs keeps them, and the locks
/// taken since that no split holds.
pub const Cache = struct {
    remote: []const Lock = &.{},
    ours: []const Lock = &.{},
    theirs: []const Lock = &.{},
    /// Locks taken here with no split cached to add them to: the person's.
    /// None once there is a split.
    taken: []const Lock = &.{},
    have_remote: bool = false,
    have_verifiable: bool = false,

    /// Where the cache for `ref` lives, under the store's root:
    /// `<lfs>/cache/locks/<ref>`, or `<lfs>/cache/locks` with no ref.
    pub fn dirPath(a: Allocator, store: *const lfs.Store, ref: ?[]const u8) Allocator.Error![]const u8 {
        if (ref) |r| return a.print("{s}/cache/locks/{s}", .{ store.root, r });
        return a.print("{s}/cache/locks", .{store.root});
    }

    /// Read what is cached for `ref`, which is nothing when there is no
    /// cache or it does not parse.
    pub fn read(a: Allocator, io: Io, store: *const lfs.Store, ref: ?[]const u8) Self.Error!Cache {
        var c: Cache = .{};
        const dir = try dirPath(a, store, ref);
        if (try readList(a, io, store, try a.print("{s}/remote", .{dir}))) |held| {
            c.remote = held;
            c.have_remote = true;
        }
        const verifiable_path = try a.print("{s}/verifiable", .{dir});
        if (try fs.readFileAlloc(a, io, store.base.get(), verifiable_path, 64 << 20)) |bytes| {
            const parsed: ?VerifyPage = parseVerifyPage(a, .init(bytes)) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                // A cached page that does not parse is no cache: the
                // locks are asked for again.
                error.MalformedResponse => null,
            };
            if (parsed) |page| {
                c.ours = page.ours;
                c.theirs = page.theirs;
                c.have_verifiable = true;
            }
        }
        if (!c.have_verifiable) {
            c.taken = (try readList(a, io, store, try a.print("{s}/taken", .{dir}))) orelse &.{};
        }
        return c;
    }

    /// The locks in the file at `path`, or null when there is none or it
    /// does not parse, which is no cache: the locks are asked for again.
    fn readList(a: Allocator, io: Io, store: *const lfs.Store, path: []const u8) Error!?[]const Lock {
        const bytes = (try fs.readFileAlloc(a, io, store.base.get(), path, 64 << 20)) orelse return null;
        const page = parseListPage(a, .init(bytes)) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.MalformedResponse => return null,
        };
        return page.locks;
    }

    fn load(a: Allocator, io: Io, server: *lfsapi.Server, ref: ?[]const u8) Error!Cache {
        return read(a, io, server.store(), ref);
    }

    /// Hold the caches of every ref while one is read, changed and written
    /// back, so that two locks taken at once are both kept: under git's
    /// lock file, `<lfs>/cache/locks.lock`, which nothing is written to.
    /// Reading alone needs none, each file being replaced whole. Never held
    /// while the server is asked.
    fn hold(io: Io, server: *lfsapi.Server) Error!fs.LockFile {
        const store = server.store();
        const path = try dirPath(server.gpa, store, null);
        defer server.gpa.free(path);
        try store.makeDirs(io, path);
        return fs.LockFile.open(server.gpa, io, store.base.get(), .{ .sub_path = path, .buffer = &.{} }, .{
            .on_contention = .{ .wait = aegis.units.Duration(.second, u32).fromRaw(10).toIoDuration() },
            .sync = .none,
            .shared = store.shared,
        });
    }

    /// What a server answered, with what changed here while it was asked: a
    /// lock cached in any list `before` and in none `now` was given back, and
    /// one of `since`, the lists of `now` that belong in this answer, that no
    /// list held `before` was taken. One that only moved from list to list,
    /// as a split kept meanwhile moves `taken`, is the server's to say.
    fn caughtUp(a: Allocator, answered: []const Lock, before: *const Cache, now: *const Cache, since: []const []const Lock) Allocator.Error![]const Lock {
        const had = try ids(a, &before.lists());
        const has = try ids(a, &now.lists());
        var out: std.ArrayList(Lock) = .empty;
        var listed: std.StringHashMapUnmanaged(void) = .empty;
        for (answered) |l| {
            try listed.put(a, l.id, {});
            if (!had.contains(l.id) or has.contains(l.id)) try out.append(a, l);
        }
        for (since) |held| for (held) |l| {
            if (had.contains(l.id) or (try listed.getOrPut(a, l.id)).found_existing) continue;
            try out.append(a, l);
        };
        return out.items;
    }

    /// Every list of the cache.
    fn lists(c: *const Cache) [4][]const Lock {
        return .{ c.remote, c.ours, c.theirs, c.taken };
    }

    fn ids(a: Allocator, of: []const []const Lock) Allocator.Error!std.StringHashMapUnmanaged(void) {
        var out: std.StringHashMapUnmanaged(void) = .empty;
        for (of) |held| for (held) |l| try out.put(a, l.id, {});
        return out;
    }

    /// The refs something is cached for, in no order; null is no ref's own.
    fn refs(a: Allocator, io: Io, store: *const lfs.Store) Error![]const ?[]const u8 {
        var out: std.ArrayList(?[]const u8) = .empty;
        var dir = store.base.get().openDir(io, try dirPath(a, store, null), .{ .iterate = true }) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => return &.{},
            else => |e| return e,
        };
        defer dir.close(io);
        try refsUnder(a, io, dir, null, &out);
        return out.items;
    }

    /// The refs cached in `dir`, which is `ref`'s own, and below it.
    fn refsUnder(a: Allocator, io: Io, dir: Io.Dir, ref: ?[]const u8, out: *std.ArrayList(?[]const u8)) Error!void {
        var cached = false;
        var it = dir.iterate();
        while (try it.next(io)) |entry| {
            const named = for ([_][]const u8{ "remote", "verifiable", "taken" }) |name| {
                if (std.mem.eql(u8, entry.name, name)) break true;
            } else false;
            // A filesystem that does not say what an entry is leaves it to
            // the open.
            if (entry.kind != .directory and entry.kind != .unknown) {
                if (named) cached = true;
                continue;
            }
            const below = if (ref) |r| try a.print("{s}/{s}", .{ r, entry.name }) else try a.dupe(u8, entry.name);
            var sub = dir.openDir(io, entry.name, .{ .iterate = true }) catch |err| switch (err) {
                error.FileNotFound => continue,
                error.NotDir => {
                    if (named) cached = true;
                    continue;
                },
                else => |e| return e,
            };
            defer sub.close(io);
            try refsUnder(a, io, sub, below, out);
        }
        if (cached) try out.append(a, ref);
    }

    /// A lock taken: in the listing and the split where they are cached,
    /// and kept apart where there is no split to say it is the person's.
    fn addOurs(c: *Cache, a: Allocator, l: Lock) Allocator.Error!void {
        _ = try c.remove(a, l.id);
        if (c.have_remote) c.remote = try std.mem.concat(a, Lock, &.{ c.remote, &.{l} });
        const own = if (c.have_verifiable) &c.ours else &c.taken;
        own.* = try std.mem.concat(a, Lock, &.{ own.*, &.{l} });
    }

    /// Forget the lock with `id`: whether anything held it.
    fn remove(c: *Cache, a: Allocator, id: []const u8) Allocator.Error!bool {
        var found = false;
        for ([_]*[]const Lock{ &c.ours, &c.theirs, &c.remote, &c.taken }) |held| {
            const left = try without(a, held.*, id);
            if (left.len != held.len) found = true;
            held.* = left;
        }
        return found;
    }

    fn without(a: Allocator, locks: []const Lock, id: []const u8) Allocator.Error![]const Lock {
        var out: std.ArrayList(Lock) = .empty;
        for (locks) |l| {
            if (!std.mem.eql(u8, l.id, id)) try out.append(a, l);
        }
        return out.items;
    }

    /// Those of `locks` that `listed` holds too, by id.
    fn within(a: Allocator, locks: []const Lock, listed: []const Lock) Allocator.Error![]const Lock {
        const there = try ids(a, &.{listed});
        var out: std.ArrayList(Lock) = .empty;
        for (locks) |l| if (there.contains(l.id)) try out.append(a, l);
        return out.items;
    }

    fn save(c: *const Cache, a: Allocator, io: Io, server: *lfsapi.Server, ref: ?[]const u8) Error!void {
        const store = server.store();
        const dir_path = try dirPath(a, store, ref);
        try store.makeDirs(io, dir_path);
        var dir = try store.base.get().openDir(io, dir_path, .{});
        defer dir.close(io);
        if (c.have_remote) try saveList(a, io, dir, "remote", c.remote, store.shared);
        if (c.have_verifiable) {
            const split: SplitText = try .of(a, c.ours, c.theirs);
            try saveFile(io, dir, "verifiable", try encoded(a, split), store.shared);
        }
        if (c.taken.len != 0) return saveList(a, io, dir, "taken", c.taken, store.shared);
        dir.deleteFile(io, "taken") catch |err| switch (err) {
            error.FileNotFound => {},
            else => |e| return e,
        };
    }

    fn saveList(a: Allocator, io: Io, dir: Io.Dir, name: []const u8, held: []const Lock, shared: fs.Shared) Error!void {
        try saveFile(io, dir, name, try encoded(a, try LockText.all(a, held)), shared);
    }

    fn saveFile(io: Io, dir: Io.Dir, name: []const u8, bytes: []const u8, shared: fs.Shared) Error!void {
        try fs.atomicWrite(io, dir, name, bytes, .{ .prefix = ".relic-locks-", .sync = .none });
        try fs.adjustShared(io, dir, name, shared);
    }
};

/// Who holds what, for a program to show: a path, who holds its lock and
/// since when, and whether that is the person.
pub const Table = struct {
    pub const Error = ErrorNamespace.Error;

    arena: std.heap.ArenaAllocator,
    entries: std.StringHashMapUnmanaged(Entry) = .empty,

    /// One locked path.
    pub const Entry = struct {
        id: []const u8,
        owner: ?[]const u8,
        locked_at: time_text.GoTime,
        /// Whether the server said the lock is the person's; `null` when
        /// the table came from a listing that does not say.
        ours: ?bool,
    };

    /// A table of `ours` and `theirs`, the server's split.
    pub fn fromVerified(gpa: Allocator, ours: []const Lock, theirs: []const Lock) Allocator.Error!Table {
        var t: Table = .{ .arena = .init(gpa) };
        errdefer t.arena.deinit();
        for (ours) |l| try t.put(l, true);
        for (theirs) |l| try t.put(l, false);
        return t;
    }

    /// A table of a listing, which does not say whose a lock is.
    pub fn fromListing(gpa: Allocator, locks: []const Lock) Allocator.Error!Table {
        var t: Table = .{ .arena = .init(gpa) };
        errdefer t.arena.deinit();
        for (locks) |l| try t.put(l, null);
        return t;
    }

    /// The table from what is cached for `ref`, with no network: the split
    /// when there is one, else the listing and the locks taken here, which
    /// are the person's. What a program shows offline.
    pub fn cached(gpa: Allocator, io: Io, store: *const lfs.Store, ref: ?[]const u8) Self.Error!Table {
        var scratch: std.heap.ArenaAllocator = .init(gpa);
        defer scratch.deinit();
        const c = try Cache.read(scratch.allocator(), io, store, ref);
        if (c.have_verifiable) return fromVerified(gpa, c.ours, c.theirs);
        var t = try fromListing(gpa, c.remote);
        errdefer t.deinit();
        for (c.taken) |l| try t.put(l, true);
        return t;
    }

    fn put(t: *Table, l: Lock, ours: ?bool) Allocator.Error!void {
        const a = t.arena.allocator();
        try t.entries.put(a, try a.dupe(u8, l.path), .{
            .id = try a.dupe(u8, l.id),
            .owner = if (l.owner) |o| try a.dupe(u8, o) else null,
            .locked_at = l.locked_at,
            .ours = ours,
        });
    }

    /// Who holds `path`, or `null` when nobody does. A path that is not
    /// UTF-8 is found by what the server's JSON made of it.
    pub fn find(t: *const Table, path: []const u8) ?Entry {
        if (t.entries.get(path)) |e| return e;
        if (std.unicode.utf8ValidateSlice(path)) return null;
        var it = t.entries.iterator();
        while (it.next()) |e| if (go_text.same(e.key_ptr.*, path)) return e.value_ptr.*;
        return null;
    }

    /// Release everything.
    pub fn deinit(t: *Table) void {
        t.arena.deinit();
        t.* = undefined;
    }
};

//=====================================================================
// Lockable files
//=====================================================================

/// The attributes that say which paths are `lockable`: the repository's
/// own, and the `.gitattributes` of every directory down to a path, read as
/// the path is asked about.
pub const Lockables = struct {
    pub const Error = ErrorNamespace.Error;

    attrs: attributes.Attrs,
    /// The repository's working tree, which the repository keeps and
    /// closes.
    work_dir: ?aegis.own.Unowned(Io.Dir),

    /// Load them for `repo`.
    pub fn load(io: Io, repo: *Repository) Self.Error!Lockables {
        return .{ .attrs = try repo.loadAttrs(io), .work_dir = if (repo.workDirectory()) |wt| aegis.own.Unowned(Io.Dir).of(wt) else null };
    }

    /// Whether `path` has the `lockable` attribute.
    pub fn isLockable(l: *Lockables, scratch: Allocator, io: Io, path: []const u8) Self.Error!bool {
        // git-lfs reads the working tree's own files and asks no index.
        if (l.work_dir) |wt| try l.attrs.enter(io, .{ .wt = wt, .behind = null }, path);
        const found = try l.attrs.lookup(scratch, path, .file);
        return found.isSet("lockable");
    }

    /// Release everything.
    pub fn deinit(l: *Lockables) void {
        l.attrs.leave();
        l.attrs.deinit();
        l.* = undefined;
    }
};

/// Whether lockable files are kept read-only: `GIT_LFS_SET_LOCKABLE_READONLY`
/// in `environ` and `lfs.setlockablereadonly` both true or unset, as
/// git-lfs's `SetLockableFilesReadOnly` reads them. A null `environ` holds
/// nothing.
fn readOnlyWanted(settings: *const lfs_settings.Settings, environ: ?*const std.process.Environ.Map) bool {
    if (environ) |env| if (!lfsapi.gitLfsBool(env.get("GIT_LFS_SET_LOCKABLE_READONLY"), true)) return false;
    return settings.getBool("lfs.setlockablereadonly", true);
}

/// What `fixWriteFlags` did.
pub const Fixed = struct {
    /// Lockable files made read-only, or left so.
    read_only: u32 = 0,
    /// Lockable files the person holds the lock on, made writable.
    writable: u32 = 0,
};

/// The paths whose locks the person holds, by what is cached for every ref: a
/// lock is held whatever branch is checked out. The split of the ref asked
/// about is taken at its word; from the others the newest lock on a path
/// decides, since each is as old as the last time its ref was asked about.
/// Paths are as JSON keeps them.
const Holding = struct {
    here: std.StringHashMapUnmanaged(void) = .empty,
    newest: std.StringHashMapUnmanaged(Newest) = .empty,

    const Newest = struct { at: time_text.GoTime.Instant, ours: bool };

    fn load(arena: Allocator, io: Io, store: *const lfs.Store, ref: ?[]const u8) Error!Holding {
        var h: Holding = .{};
        const own = try Cache.read(arena, io, store, ref);
        for ([_][]const Lock{ own.ours, own.taken }) |held| {
            for (held) |l| try h.here.put(arena, try go_text.replaced(arena, l.path), {});
        }
        for (try Cache.refs(arena, io, store)) |cached| {
            const c = try Cache.read(arena, io, store, cached);
            for ([_][]const Lock{ c.ours, c.taken }) |held| {
                for (held) |l| try h.note(arena, l, true);
            }
            for (c.theirs) |l| try h.note(arena, l, false);
        }
        return h;
    }

    fn note(h: *Holding, arena: Allocator, l: Lock, ours: bool) Allocator.Error!void {
        const at = l.locked_at.instant();
        const gop = try h.newest.getOrPut(arena, try go_text.replaced(arena, l.path));
        if (gop.found_existing) switch (at.compare(gop.value_ptr.at)) {
            .lt => return,
            .eq => if (gop.value_ptr.ours) return,
            .gt => {},
        };
        gop.value_ptr.* = .{ .at = at, .ours = ours };
    }

    fn has(h: *const Holding, path: []const u8) bool {
        if (h.here.contains(path)) return true;
        return if (h.newest.get(path)) |lock_on| lock_on.ours else false;
    }
};

/// What `fixWriteFlags` fixes, and how it decides.
pub const Fix = struct {
    /// Only these files, or every lockable one when null.
    paths: ?[]const []const u8 = null,
    /// The environment git-lfs would run in, for
    /// `GIT_LFS_SET_LOCKABLE_READONLY`.
    environ: *const std.process.Environ.Map,
    /// The ref whose cached split of the locks is taken at its word that a
    /// lock is the person's, whatever a newer one of another ref's says.
    request: Options = .{},
};

/// Make every lockable file in the working tree — or only `fix.paths` —
/// read-only unless the person holds its lock, and writable if they do, as
/// git-lfs's post-checkout hook does after a checkout. Whose a lock is comes
/// from what is cached (`Holding`); nothing is sent. Nothing is done when
/// `lfs.setlockablereadonly` is false, or `GIT_LFS_SET_LOCKABLE_READONLY` in
/// `fix.environ`.
pub fn fixWriteFlags(gpa: Allocator, io: Io, repo: *Repository, fix: Fix) Self.Error!Fixed {
    var fixed: Fixed = .{};
    const wt = repo.workDirectory() orelse return fixed;
    var settings: lfs_settings.Settings = try .loadRepo(gpa, io, repo);
    defer settings.deinit();
    if (!readOnlyWanted(&settings, fix.environ)) return fixed;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var store_settings = try lfs.Lfs.load(gpa, &settings, .{ .common_dir = .of(repo.commonDirectory()), .shared = repo.sharedPermissions() });
    defer store_settings.deinit();
    const ref = fix.request.ref orelse blk: {
        const branch = try repo.refStore().currentBranch(arena, io);
        const remote = try lfsapi.defaultRemote(arena, &settings, branch, .upload);
        break :blk try lfsapi.lockRef(arena, io, repo, &settings, remote);
    };
    const holding: Holding = try .load(arena, io, &store_settings.store, ref);
    var lockables = try Lockables.load(io, repo);
    defer lockables.deinit();
    const candidates: []const []const u8 = fix.paths orelse blk: {
        var index = try repo.openIndex(io);
        defer index.deinit();
        const all = try arena.alloc([]const u8, index.entries.items.len);
        for (index.entries.items, all) |e, *p| p.* = try arena.dupe(u8, e.path);
        break :blk all;
    };
    for (candidates) |path| {
        if (!try lockables.isLockable(arena, io, path)) continue;
        const writable = holding.has(try go_text.replaced(arena, path));
        if (try setWritable(io, wt, path, writable)) {
            if (writable) fixed.writable += 1 else fixed.read_only += 1;
        }
    }
    return fixed;
}

/// Make the files at `paths`, from the top of the working tree, writable, as
/// git-lfs does for paths that are lockable no more. Returns how many files
/// were there.
pub fn allowWrites(io: Io, repo: *Repository, paths: []const []const u8) Self.Error!usize {
    const wt = repo.workDirectory() orelse return 0;
    var count: usize = 0;
    for (paths) |path| {
        if (try setWritable(io, wt, path, true)) count += 1;
    }
    return count;
}

/// Give the file at `path` its owner's write bit, or take every write bit
/// away, as git-lfs does; a file that is not there is left alone, and so is
/// one behind a symbolic link, which is not the working tree's. Returns
/// whether a file was there.
fn setWritable(io: Io, wt: Io.Dir, path: []const u8, writable: bool) Error!bool {
    if (!try worktree.realLeadingPath(io, wt, path)) return false;
    const found = (try fs.permissionsAt(io, wt, path)) orelse return false;
    if (found.kind != .file) return false;
    const now = found.permissions;
    const wanted = fs.withReadOnly(now, !writable);
    if (wanted != now) try fs.setFilePermissions(io, wt, path, wanted);
    return true;
}

const testing = std.testing;

test "the locking API's answers and git-lfs's cache files are read" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const created = try parseLockAnswer(a, .init("{\"lock\":{\"id\":\"7\",\"path\":\"a.bin\",\"owner\":{\"name\":\"Ada\"},\"locked_at\":\"2016-05-17T15:49:06+00:00\"}}"));
    try testing.expectEqualStrings("Ada", created.lock.?.owner.?);
    try testing.expectEqual(@as(i64, 1463500146), created.lock.?.locked_at.unix);
    const refused = try parseLockAnswer(a, .init("{\"message\":\"no\"}"));
    try testing.expect(refused.lock == null);
    // A member given twice is read into what the first left, as git-lfs's
    // Go reads it.
    const twice = try parseLockAnswer(a, .init("{\"message\":\"first\",\"lock\":{\"id\":\"1\",\"path\":\"x\"},\"message\":\"last\",\"LOCK\":{\"path\":\"y\",\"locked_at\":null}}"));
    try testing.expectEqualStrings("last", twice.message.?);
    try testing.expectEqualStrings("1", twice.lock.?.id);
    try testing.expectEqualStrings("y", twice.lock.?.path);
    try testing.expect(twice.lock.?.locked_at.isZero());
    // A time Go cannot read, or a value of another kind, is no answer.
    try testing.expectError(error.MalformedResponse, parseLockAnswer(a, .init("{\"lock\":{\"id\":\"1\",\"locked_at\":\"yesterday\"}}")));
    try testing.expectError(error.MalformedResponse, parseLockAnswer(a, .init("{\"lock\":{\"id\":\"1\",\"locked_at\":0}}")));
    const page = try parseListPage(a, .init("{\"locks\":[{\"id\":\"1\",\"path\":\"x\"}],\"next_cursor\":\"2\"}"));
    try testing.expectEqualStrings("2", page.next_cursor.?);
    const cached = try parseListPage(a, .init("[{\"id\":\"1\",\"path\":\"x\",\"owner\":{\"name\":\"b\"},\"locked_at\":\"2026-09-24T10:01:00Z\"}]\n"));
    try testing.expectEqualStrings("b", cached.locks[0].owner.?);
    const split = try parseVerifyPage(a, .init("{\"ours\":[{\"id\":\"1\",\"path\":\"x\"}],\"theirs\":[]}"));
    try testing.expectEqual(@as(usize, 1), split.ours.len);
    try testing.expectError(error.MalformedResponse, parseListPage(a, .init("{\"locks\":[{\"path\":\"x\"}]}")));
    try testing.expectError(error.MalformedResponse, parseVerifyPage(a, .init("{")));
}

test "a lock is written to the cache as git-lfs writes it" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const held: Lock = .{ .id = "1", .path = "x.bin", .owner = "ada", .locked_at = time_text.GoTime.parse("2026-09-24T10:01:00Z").? };
    const lock_text = "{\"id\":\"1\",\"path\":\"x.bin\",\"owner\":{\"name\":\"ada\"},\"locked_at\":\"2026-09-24T10:01:00Z\"}";
    try testing.expectEqualStrings("[" ++ lock_text ++ "]\n", try encoded(a, try LockText.all(a, &.{held})));
    try testing.expectEqualStrings("{\"ours\":[" ++ lock_text ++ "],\"theirs\":[]}\n", try encoded(a, try SplitText.of(a, &.{held}, &.{})));
    // A time Go refuses to write leaves the file empty, as git-lfs's is.
    const late = time_text.GoTime.parse("2006-01-02T15:04:05+24:00").?;
    try testing.expectEqualStrings("", try encoded(a, try LockText.all(a, &.{.{ .id = "1", .path = "x", .locked_at = late }})));
}

test "an answer about locks, and a request, leave out what they do not say" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const held: Lock = .{ .id = "1", .path = "a<b>\xff", .locked_at = time_text.GoTime.parse("2026-09-24T10:01:00Z").? };
    const lock_text = "{\"id\":\"1\",\"path\":\"a\\u003cb\\u003e\\ufffd\",\"locked_at\":\"2026-09-24T10:01:00Z\"}";
    var out: Io.Writer.Allocating = .init(a);
    try writeLockAnswer(a, &out.writer, held, null);
    try testing.expectEqualStrings("{\"lock\":" ++ lock_text ++ "}", out.written());
    out.clearRetainingCapacity();
    try writeLockAnswer(a, &out.writer, null, "Lock not found");
    try testing.expectEqualStrings("{\"message\":\"Lock not found\"}", out.written());
    out.clearRetainingCapacity();
    try writeListPage(a, &out.writer, &.{held}, "2");
    try testing.expectEqualStrings("{\"locks\":[" ++ lock_text ++ "],\"next_cursor\":\"2\"}", out.written());
    out.clearRetainingCapacity();
    try writeVerifyPage(a, &out.writer, &.{}, &.{held}, null);
    try testing.expectEqualStrings("{\"ours\":[],\"theirs\":[" ++ lock_text ++ "]}", out.written());
    const Request = struct { force: bool, ref: ?RefText };
    const named: Request = .{ .force = true, .ref = try RefText.of(a, "refs/heads/main") };
    try testing.expectEqualStrings("{\"force\":true,\"ref\":{\"name\":\"refs/heads/main\"}}", try requestBody(a, named));
    const unnamed: Request = .{ .force = false, .ref = try RefText.of(a, null) };
    try testing.expectEqualStrings("{\"force\":false}", try requestBody(a, unnamed));
}

test "what changed here while the server was asked is in what is kept of its answer" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const kept: Lock = .{ .id = "kept", .path = "a" };
    const returned: Lock = .{ .id = "returned", .path = "b" };
    const taken: Lock = .{ .id = "taken", .path = "c" };
    const elsewhere: Lock = .{ .id = "elsewhere", .path = "d" };
    const broken: Lock = .{ .id = "broken", .path = "e" };
    const moved: Lock = .{ .id = "moved", .path = "f" };
    // The server spoke before `returned` was given back and `taken` was
    // taken; what it alone knows stays its to say.
    const answered = [_]Lock{ kept, returned, elsewhere, moved };
    const Case = struct { before: Cache, now: Cache };
    for ([_]Case{
        .{
            .before = .{ .remote = &.{ kept, returned, broken }, .taken = &.{moved} },
            .now = .{ .remote = &.{ kept, broken }, .taken = &.{ moved, taken } },
        },
        // A split was kept meanwhile, and what was taken is in it.
        .{
            .before = .{ .remote = &.{ kept, returned, broken, moved }, .taken = &.{moved} },
            .now = .{ .remote = &.{ kept, broken }, .ours = &.{ moved, taken } },
        },
        // No listing was cached, only a split.
        .{
            .before = .{ .ours = &.{ returned, moved }, .theirs = &.{ kept, broken } },
            .now = .{ .ours = &.{ moved, taken }, .theirs = &.{ kept, broken } },
        },
    }) |case| {
        const now = try Cache.caughtUp(a, &answered, &case.before, &case.now, &.{ case.now.remote, case.now.ours, case.now.taken });
        try testing.expectEqual(@as(usize, 4), now.len);
        for ([_]Lock{ kept, elsewhere, moved, taken }, now) |want, got| try testing.expectEqualStrings(want.id, got.id);
    }
}

test "a lock whose path and owner are not UTF-8 is read back, and its path finds it" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const held: Lock = .{ .id = "1", .path = "a\xff.bin", .owner = "ad\xe9", .locked_at = time_text.GoTime.parse("2026-09-24T10:01:00Z").? };
    const other: Lock = .{ .id = "2", .path = "b.bin", .locked_at = held.locked_at };
    var list_text: Io.Writer.Allocating = .init(a);
    try writeLockList(a, &list_text.writer, &.{ held, other });
    const page = try parseListPage(a, .init(list_text.written()));
    try testing.expectEqual(@as(usize, 2), page.locks.len);
    try testing.expectEqualStrings("a\u{fffd}.bin", page.locks[0].path);
    try testing.expectEqualStrings("ad\u{fffd}", page.locks[0].owner.?);
    var split_text: Io.Writer.Allocating = .init(a);
    try writeVerifyPage(a, &split_text.writer, &.{held}, &.{other}, "\xff");
    const split = try parseVerifyPage(a, .init(split_text.written()));
    var table = try Table.fromVerified(testing.allocator, split.ours, split.theirs);
    defer table.deinit();
    try testing.expectEqualStrings("1", table.find("a\xff.bin").?.id);
    try testing.expectEqualStrings("2", table.find("b.bin").?.id);
    try testing.expect(table.find("a\xffb.bin") == null);
}

test "a lock path is inside the tree" {
    try checkPath("a/b.bin");
    for ([_][]const u8{ "", "/abs", "a/../b", "./a", "a//b", "a\\b" }) |p| try testing.expectError(error.InvalidLockPath, checkPath(p));
}

test "fuzz: any locking answer is read or refused by name" {
    try shakedown.check(testing.allocator, {}, fuzzLocks, .{});
}

fn fuzzLocks(_: void, case: *shakedown.Case) anyerror!void {
    var scratch: [768]u8 = undefined;
    const n = shakedown.gen.intRange(case.source, usize, 0, scratch.len);
    case.source.bytes(scratch[0..n]);
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const bytes = scratch[0..n];
    if (parseLockAnswer(a, .init(bytes))) |answer| {
        if (answer.lock) |l| try testing.expect(l.id.len != 0);
    } else |err| if (err != error.MalformedResponse) return err;
    if (parseListPage(a, .init(bytes))) |page| {
        for (page.locks) |l| try testing.expect(l.id.len != 0);
        var t = try Table.fromListing(testing.allocator, page.locks);
        t.deinit();
    } else |err| if (err != error.MalformedResponse) return err;
    if (parseVerifyPage(a, .init(bytes))) |page| {
        var t = try Table.fromVerified(testing.allocator, page.ours, page.theirs);
        t.deinit();
    } else |err| if (err != error.MalformedResponse) return err;
}

test "fuzz: any lines of an ssh lock listing are read or refused by name" {
    try shakedown.check(testing.allocator, {}, fuzzSshLocks, .{});
}

fn fuzzSshLocks(_: void, case: *shakedown.Case) anyerror!void {
    var scratch: [512]u8 = undefined;
    const len = shakedown.gen.intRange(case.source, usize, 0, scratch.len);
    case.source.bytes(scratch[0..len]);
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var lines: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, scratch[0..len], '\n');
    while (it.next()) |line| try lines.append(a, line);
    _ = parseSshLocks(a, .init(lines.items)) catch |err| switch (err) {
        error.MalformedResponse => return,
        else => return err,
    };
}
