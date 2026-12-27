//! Receiving a pack: what `git index-pack --stdin --fix-thin` does.
//!
//! A fetch ends with a pack arriving on a stream, written by the other side
//! and trusted by nobody. It is copied into `objects/pack` under a temporary
//! name while its trailing checksum is taken; then every entry is read in
//! order, each whole object named as it is inflated, each delta's extent
//! found; then the deltas are resolved against their bases — an offset delta
//! against the entry that many bytes before it, a reference delta against the
//! object with that name — one chain at a time, so what is held is the chain
//! and not the pack. A reference delta whose base the pack does not carry is
//! a thin pack, and the base is read from the object database and appended to
//! the pack as a whole object, with the header's count and the trailing
//! checksum rewritten to match, which is what makes the pack stand on its
//! own. The index is written last, byte for byte the one `git index-pack`
//! writes for the same pack, and the two files are renamed into place pack
//! first, as git renames them.
//!
//! Every commit, tree and tag is checked the way git's `index-pack
//! --strict` checks one, with the levels `fsck.Rules` give, before it is
//! kept, and a malformed one is refused by name; the blobs trees name as
//! `.gitmodules` and `.gitattributes` are read back and checked once every
//! object is in hand. A stream that
//! is not a pack, or stops short, or carries a delta that reaches outside
//! itself, is a named error and leaves nothing behind.

const ErrorNamespace = @This();
const Self = @This();
const retention = @import("keep.zig");

const std = @import("std");
const expect = @import("shakedown").expect;
const aegis = @import("aegis");
const Bytes = aegis.units.Bytes(u64);
const shakedown = @import("shakedown");
const io_mod = @import("../testing/io.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const warp = @import("warp");
const config_mod = @import("../config/config.zig");

const hash = @import("../hash/hash.zig");
const object = @import("../object/object.zig");
const rev_index = @import("rev_index.zig");
const pack = @import("pack.zig");
const claimed = @import("../codec.zig").claimed;
const delta = @import("../codec.zig").delta;
const fs = @import("../fs/fs.zig");
const policy = @import("policy.zig");
const opening = @import("open.zig");
const database = @import("database.zig");
const Database = database.Database;
const odb_mod = @import("odb.zig"); // Test fixtures only.
const fsck = @import("../object/fsck.zig");
const pack_input = @import("index_pack/input.zig");
const PackFile = pack_input.PackFile;
const warning = @import("../report.zig").warning;
const progress_mod = @import("../report.zig").progress;
const sorting = @import("../sorting.zig");

const Oid = hash.Oid;
const Kind = hash.Kind;
const Progress = progress_mod.Progress;

/// Errors from receiving a pack.
pub const Error = error{
    /// The stream does not begin `PACK`.
    NotAPack,
    /// A pack version other than 2 or 3.
    UnsupportedPackVersion,
    /// The stream ended inside the header, an entry, or the trailer.
    TruncatedPack,
    /// Bytes after the last entry and before the trailer, in a stream that
    /// is the pack and nothing else (`Options.stream`).
    PackTrailingGarbage,
    /// A type field of 0 or 5, which git reserves and never writes.
    InvalidPackEntryType,
    /// An offset delta that points before the pack's header or at no
    /// entry's beginning.
    BadDeltaOffset,
    /// A reference delta whose base is neither in the pack nor, for a thin
    /// pack, in the object database or, in a partial clone, at its promisor
    /// remote. `Diagnostic.oid` names the base.
    DeltaBaseMissing,
    /// A chain deeper than `Options.max_delta_depth`.
    DeltaChainTooDeep,
    /// An entry inflated to a length other than the one its header states.
    PackEntrySizeMismatch,
    /// An entry's zlib stream did not inflate.
    CorruptPackEntry,
    /// The trailing checksum is not the hash of what came before it.
    PackChecksumMismatch,
    /// One object twice. An index's names must rise, so a pack carrying a
    /// name twice cannot be indexed. `Diagnostic.oid` names it.
    DuplicateObject,
    /// An object past `Options.max_object_bytes`.
    ObjectTooLarge,
    /// A stream past `Options.max_pack_bytes`.
    PackTooLarge,
    /// A SHA-1 name taken over bytes carrying the signature of a collision
    /// attack, from a database that asks for the check.
    CollisionAttack,
    /// An object the pack carries has the name of one the database already
    /// holds, and other bytes: a hash collision, which git's index-pack
    /// reports as "SHA1 COLLISION FOUND". `Diagnostic.oid` names it.
    HashCollision,
    /// A commit git's `fsck` refuses. `Diagnostic` names the object and
    /// the problem.
    MalformedCommit,
    /// A tree git's `fsck` refuses.
    MalformedTree,
    /// A tag git's `fsck` refuses.
    MalformedTag,
    /// A blob a tree names as `.gitmodules` or `.gitattributes` that git's
    /// `fsck` refuses, or one that is not there or not a blob.
    MalformedBlob,
    /// The stream being read failed; its own reader says why.
    ReadFailed,
} || retention.Error || delta.Error || policy.Error || Io.File.Reader.Error || Io.File.SetLengthError;

/// What the stream a pack is read from holds.
pub const Stream = enum {
    /// The pack, and then its end: it is read to there, and anything after
    /// the pack is refused, as git's index-pack refuses a file with junk at
    /// the end. A damaged pack is `error.PackChecksumMismatch`, whatever the
    /// damage did to an entry.
    whole,
    /// The pack, and then whatever the caller reads next, or nothing while
    /// the other side waits for an answer, as a push over a pipe does. The
    /// pack ends itself: nothing past its trailer is waited for, and what
    /// the reader had already buffered past it is left in the reader; one
    /// with no buffer has nowhere to keep it. A damaged pack is refused at
    /// the entry that shows it.
    leading,
};

/// How a pack is received.
pub const Options = struct {
    /// Whether the stream ends with the pack.
    stream: Stream = .whole,
    /// Retain a received pack until the caller releases Result.
    keep: bool = false,
    /// Complete a thin pack from the object database. Off, a reference
    /// delta whose base is not in the pack is `error.DeltaBaseMissing`.
    fix_thin: bool = true,
    /// The rules every commit, tree and tag is checked with, and the
    /// blobs trees name as `.gitmodules` and `.gitattributes`; `null`
    /// checks nothing. `fsck.forTransfer` gives what a repository's
    /// configuration asks for.
    fsck: ?*const fsck.Rules = &fsck.baseline,
    /// The pack comes from a promisor remote, which promises a found
    /// `.gitmodules` or `.gitattributes` the pack and the database lack, as
    /// git takes a promisor object as there.
    promised: bool = false,
    /// Where the blobs trees name as `.gitmodules` and `.gitattributes` go
    /// instead of being checked as the pack is done, for a fetch whose
    /// other packs may carry them: the caller checks them with
    /// `checkFound` once every pack is in, as git's fetch-pack calls
    /// `fsck_finish` after its packfile URIs.
    found: ?*fsck.Found = null,
    /// Where what the rules make warnings goes, as git prints them.
    warnings: ?*warning.Warnings = null,
    /// The most bytes the stream may carry, or `null` for no bound.
    max_pack_bytes: ?Bytes = null,
    /// The largest object, or delta, held in memory.
    max_object_bytes: Bytes = .literal("2GiB"),
    /// How deep a delta chain may go.
    max_delta_depth: u32 = pack.default_max_depth,
    /// `core.deltaBaseCacheLimit`: how many bytes of the bases along a
    /// delta chain one resolving thread holds. Past it the oldest are let
    /// go and rebuilt from the pack if another delta needs them, as git's
    /// index-pack prunes them, so a chain of large objects costs time and
    /// not its whole length in memory. git's default, 96 MiB.
    delta_base_cache_limit: Bytes = .literal("96MiB"),
    progress: ?Progress = null,
    /// Where the object behind a refusal is named, when the caller wants it.
    diagnostics: ?*Diagnostic = null,
    /// Write `pack-<name>.rev` beside the index, as git does while
    /// `pack.writeReverseIndex` is on: `rev_index.wanted`.
    reverse_index: bool = true,
    /// Where the names the pack's commits, trees and tags hold are
    /// collected, for a caller that checks the pack is connected without
    /// reading it again: `Links`.
    links: ?*Links = null,
    /// How many threads resolve the deltas: `pack.threads`
    /// (`configuredThreads`). Zero chooses as git's index-pack does from
    /// the processors: all of up to three, three of four or five, half of
    /// fewer than forty, and twenty at most. A fetch or clone that copies
    /// a repository on this machine writes its pack instead, on this many
    /// tasks (`odb.PackOptions.threads`, zero there for one per processor).
    threads: u32 = 0,
};

/// `pack.threads`, as index-pack reads it: zero, or unset, to choose from
/// the processors; a value that is not a number is zero.
pub fn configuredThreads(config: ?*const config_mod.Config) u32 {
    const c = config orelse return 0;
    const n = c.getInt(c_int, "pack.threads", 0) catch return 0;
    return std.math.cast(u32, n) orelse 0;
}

/// The names a received pack's commits, trees and tags hold, collected as
/// it is indexed — each object is in hand then — so that whether the pack
/// is connected is asked of the pack's index and the database alone,
/// without reading an object again: git's index-pack
/// `--check-self-contained-and-connected`.
pub const Links = struct {
    pub const Error = ErrorNamespace.Error;

    gpa: Allocator,
    /// Trees, blobs and tag targets named, each once.
    named: Oid.Set = .empty,
    /// Each commit with each parent it names: a parent of a commit on a
    /// shallow boundary is not looked for.
    parents: std.ArrayList([2]Oid) = .empty,
    /// An object did not read as its type says, and no conclusion is drawn:
    /// the caller walks instead.
    unreadable: bool = false,

    /// Nothing collected.
    pub fn init(gpa: Allocator) Links {
        return .{ .gpa = gpa };
    }

    /// Release everything.
    pub fn deinit(l: *Links) void {
        l.named.deinit(l.gpa);
        l.parents.deinit(l.gpa);
        l.* = undefined;
    }

    fn take(l: *Links, kind: Kind, t: object.Type, oid: Oid, bytes: []const u8) Allocator.Error!void {
        switch (t) {
            .blob => {},
            .commit => {
                var commit = object.Commit.parse(l.gpa, kind, bytes) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => {
                        l.unreadable = true;
                        return;
                    },
                };
                defer commit.deinit();
                try l.named.put(l.gpa, commit.tree, {});
                for (commit.parents) |parent| try l.parents.append(l.gpa, .{ oid, parent });
            },
            .tree => {
                var entries = object.Tree.parse(kind, bytes).iterate();
                while (entries.next() catch {
                    l.unreadable = true;
                    return;
                }) |entry| {
                    if (entry.mode == .gitlink) continue;
                    try l.named.put(l.gpa, entry.oid, {});
                }
            },
            .tag => {
                var tag = object.Tag.parse(l.gpa, kind, bytes) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => {
                        l.unreadable = true;
                        return;
                    },
                };
                defer tag.deinit();
                try l.named.put(l.gpa, tag.target, {});
            },
        }
    }

    /// Errors from `firstMissing`.
    pub const FirstMissingError = policy.Error || pack.IndexError;

    /// The first name the pack holds that is neither in the pack, whose
    /// index is `fresh`, nor in `db`; `null` when every one is there. A
    /// parent of a commit in `db`'s shallow boundary is not looked for.
    pub fn firstMissing(l: *const Links, io: Io, db: anytype, fresh: *const pack.Index) FirstMissingError!?Oid {
        var it = l.named.keyIterator();
        while (it.next()) |oid| {
            if ((try fresh.find(oid.*)) != null) continue;
            if (!try db.exists(io, oid.*)) return oid.*;
        }
        for (l.parents.items) |pair| {
            if (db.isShallow(pair[0])) continue;
            if ((try fresh.find(pair[1])) != null) continue;
            if (!try db.exists(io, pair[1])) return pair[1];
        }
        return null;
    }
};

/// What went wrong, and where, for a message.
pub const Diagnostic = struct {
    /// The object refused, or the base that was missing, when there is one.
    oid: ?Oid = null,
    /// What git's `fsck` calls the problem, for a malformed object;
    /// `null` with a malformed commit or tag that git's parser cannot read
    /// at all.
    problem: ?fsck.Problem = null,
    /// Where in the pack the entry begins.
    offset: ?u64 = null,
};

/// What was received.
pub const Result = struct {
    pub const Error = ErrorNamespace.Error;

    keep: ?retention.Token = null,

    /// The pack's checksum, which names both files: `pack-<name>.pack` and
    /// `pack-<name>.idx`. `null` when the pack held no objects, in which
    /// case nothing is kept.
    name: ?Oid,
    /// How many objects the kept pack holds, appended bases included.
    objects: u32,
    /// How many arrived as deltas.
    deltas: u32,
    /// How many bases a thin pack named and did not carry, appended from the
    /// object database.
    appended: u32,

    pub fn deinit(result: *Result, io: Io) void {
        if (result.keep) |*token| token.deinit(io);
        result.* = undefined;
    }
};

/// What `checkFound` checks with.
pub const FoundOptions = struct {
    pub const Error = ErrorNamespace.Error;

    rules: *const fsck.Rules,
    /// The packs came from a promisor remote: a blob nobody has is one it
    /// promises.
    promised: bool = false,
    warnings: ?*warning.Warnings = null,
    diagnostics: ?*Diagnostic = null,
    /// A blob past it is checked as git checks one it will not hold.
    max_object_bytes: Bytes = .literal("2GiB"),
};

/// Check the blobs packs received with `Options.found` collected, from the
/// database that now holds the packs, as git's `fsck_finish` does once a
/// fetch's packs are all in: a `.gitmodules` or `.gitattributes` that is
/// no blob, or that git's `fsck` refuses, or that nobody has and nothing
/// promises, is `error.MalformedBlob`, `options.diagnostics` naming it.
pub fn checkFound(gpa: Allocator, io: Io, owner: anytype, found: *const fsck.Found, options: FoundOptions) Error!void {
    const db: Database = .from(owner);
    var to_warnings: fsck.ToWarnings = .{ .warnings = options.warnings };
    const sink: ?*fsck.Sink = if (options.warnings != null) to_warnings.sink() else null;
    for ([_]fsck.Special{ .modules, .attributes }) |as| {
        const set = switch (as) {
            .modules => &found.modules,
            .attributes => &found.attributes,
        };
        var it = set.keyIterator();
        while (it.next()) |oid_ptr| {
            const oid = oid_ptr.*;
            const finding = if (try db.exists(io, oid)) blk: {
                const header = try db.readHeader(io, oid);
                if (header.type != .blob) break :blk try fsck.checkFoundObject(options.rules, oid, as, false, sink);
                if (Bytes.fromRaw(header.size).compare(options.max_object_bytes) == .gt) break :blk try fsck.checkBlob(gpa, options.rules, .{ .oid = oid, .as = as, .bytes = null }, .{ .sink = sink });
                const read = try db.read(io, oid);
                defer db.allocator().free(read.bytes);
                break :blk try fsck.checkBlob(gpa, options.rules, .{ .oid = oid, .as = as, .bytes = read.bytes }, .{ .sink = sink });
            } else if (options.promised) null else try fsck.checkFoundObject(options.rules, oid, as, true, sink);
            if (finding) |f| {
                if (options.diagnostics) |d| d.* = .{ .oid = oid, .problem = f.problem };
                return error.MalformedBlob;
            }
        }
    }
}

const EntryKind = enum(u2) { whole, ofs_delta, ref_delta };

const Entry = struct {
    offset: u64,
    /// Where the zlib stream begins.
    data_at: u64,
    /// The inflated length: the object's, or the delta's.
    size: u64,
    /// The offset of the base, for an offset delta.
    base_offset: u64 = 0,
    oid: Oid,
    crc: u32 = 0,
    kind: EntryKind,
    /// The object's type; for a delta, its base's, once resolved.
    type: object.Type = .blob,
    resolved: bool = false,
    /// The first of the reference deltas on one name, once a thread has
    /// taken them all to resolve.
    claimed: bool = false,
    /// What a delta was resolved against.
    base: Base = .none,
};

/// Where the object a delta was resolved against is.
const Base = union(enum) {
    /// The entry is whole, or not resolved.
    none,
    /// This entry of the pack.
    entry: u32,
    /// This one of `Indexer.thin_bases`, read from the database.
    thin: u32,
};

/// A reference delta and the name of its base.
const RefBase = struct {
    child: u32,
    base: Oid,

    fn lessThan(_: void, a: RefBase, b: RefBase) bool {
        return a.base.order(b.base) == .lt;
    }

    fn inPackOrder(_: void, a: RefBase, b: RefBase) bool {
        return a.child < b.child;
    }
};

/// A base reference deltas name that the pack did not carry when it was
/// looked for, read from the database.
const ThinBase = struct {
    oid: Oid,
    /// The longest chain of deltas resolved from it.
    deepest: u32 = 0,
    /// The entry that turned out to hold the same object, which is then
    /// the deltas' base, with nothing appended.
    carried: ?u32 = null,
};

/// An offset delta and the entry its base is.
const OfsBase = struct {
    child: u32,
    base: u32,

    fn lessThan(_: void, a: OfsBase, b: OfsBase) bool {
        return a.base < b.base;
    }
};

/// Read a pack from `in` into `pack_dir`, which is `db`'s `objects/pack`,
/// and refresh `db` so it reads the new pack.
///
/// `db` is where a thin pack's missing bases are read from and where the
/// received objects' names are checked for a collision attack when it asks
/// for that. On any error nothing temporary is left in `pack_dir`, and no
/// index; a pack whose index alone could not be given its name stays, which
/// nothing reads and the same pack received again replaces.
pub const Inputs = struct {
    /// `objects/pack`, which the caller keeps open and closes.
    pack_dir: aegis.own.Unowned(Io.Dir),
    in: *Io.Reader,
};

pub fn receive(
    gpa: Allocator,
    io: Io,
    db: anytype,
    inputs: Inputs,
    options: Options,
) Self.Error!Result {
    const pack_dir = inputs.pack_dir.get();
    // git's index-pack reads with replace refs off: a thin pack's bases and
    // a collision check take the objects of their names.
    const pauses = @hasDecl(@typeInfo(@TypeOf(db)).pointer.child, "pauseReplacements");
    const followed = if (pauses) db.pauseReplacements() else false;
    defer if (pauses) db.resumeReplacements(followed);

    var temp_buf: [64]u8 = undefined;
    const temp = fs.tempName(io, &temp_buf, "tmp_pack_");
    const file = try pack_dir.createFile(io, temp, .{ .exclusive = true, .read = true });
    var file_open = true;
    var kept = false;
    defer {
        if (file_open) file.close(io);
        // The receive's error is the one to report; a temporary pack left behind is what git gc prunes.
        if (!kept) fs.removeLeftover(io, pack_dir, temp);
    }

    var indexer: Indexer = try .init(gpa, io, Database.from(db), .of(file), options);
    defer indexer.deinit();
    const streamed = try indexStream(&indexer, inputs.in) orelse return .{ .name = null, .objects = 0, .deltas = 0, .appended = 0 };
    defer gpa.free(streamed.entries);

    // The pack and its indexes are synced as the database's `core.fsync`
    // says: a received pack is a `pack`, its indexes `pack-metadata`.
    const fsync = db.settings().fsync;
    try fs.syncFile(io, file, .{ .policy = fsync.sync(.pack) });
    file.close(io);
    file_open = false;

    var token: ?retention.Token = if (options.keep) try retention.Token.open(gpa, io, pack_dir, streamed.name) else null;
    errdefer if (token) |*t| t.deinit(io);
    const result: Result = .{
        .keep = token,
        .name = streamed.name,
        .objects = @intCast(streamed.entries.len), // one entry per object of the stream, which counts them in a u32
        .deltas = indexer.deltas,
        .appended = streamed.appended,
    };
    const published = try publish(gpa, io, db, .{
        .pack_dir = .of(pack_dir),
        .temp = temp,
        .name = streamed.name,
        .entries = streamed.entries,
        .fsync = fsync,
        .kept = &kept,
    }, options);
    if (published) try db.refresh(io);
    return result;
}

/// What reading a pack stream found: the name the pack takes, how many
/// bases a thin pack's deltas needed appended, and the index's entries,
/// `indexEntries`'s, which the caller frees.
const Streamed = struct { name: Oid, appended: u32 = 0, entries: []pack.IndexEntry };

/// Read the stream `in` once into `indexer`'s file, each entry as it
/// arrives, its bytes kept in the file on the way, as git's index-pack reads
/// its input, so that naming the objects goes on while the rest is still
/// coming, each object compared with the database's as it is named. Then
/// resolve the deltas, append the bases a thin pack left out, which renames
/// the pack, and check that each name is there once before anything looks an
/// entry up by its name. `null` for a pack of no objects.
fn indexStream(indexer: *Indexer, in: *Io.Reader) Self.Error!?Streamed {
    const tee_buffer = try indexer.gpa.alloc(u8, 64 * 1024);
    defer indexer.gpa.free(tee_buffer);
    var tee: Tee = .init(indexer.io, indexer.file, in, indexer.kind, tee_buffer, indexer.options);
    const count = try readPackHeader(&tee);
    const read = try readEntries(&tee, indexer, count);
    if (count == 0) return null;
    try indexer.findBases();
    try indexer.resolve();

    const appended = indexer.missingBases();
    const name = if (appended != 0) try indexer.appendBases(read.body_end, count) else read.trailer;
    const entries = try indexEntries(indexer.gpa, indexer, indexer.options);
    errdefer indexer.gpa.free(entries);
    try indexer.checkStreamed();
    try indexer.checkFound(entries);
    return .{
        .name = name,
        .appended = @intCast(appended), // one base for each of at most `count` deltas, a u32
        .entries = entries,
    };
}

/// A received pack, closed at `temp` in `pack_dir`, and what `publish`
/// writes beside it.
const Publication = struct {
    /// `objects/pack`, which the receive's caller keeps open.
    pack_dir: aegis.own.Unowned(Io.Dir),
    temp: []const u8,
    name: Oid,
    entries: []pack.IndexEntry,
    fsync: fs.Fsync,
    /// Set once the pack has its name, when `temp` is no longer there to
    /// remove.
    kept: *bool,
};

/// Write the pack's index, and its reverse index when `options` asks, and
/// rename the three into place: the pack first, then the reverse index,
/// the index last, as git renames them, since a reader finds a pack by its
/// index. The names are then synced as the pack is. The same pack received
/// twice has the same name, and the one already there, which a reader may
/// have open, is kept, its names synced all the same, since whoever put it
/// there may not have: `false`, nothing put in place. An index with no pack
/// beside it holds nothing, and is replaced. A pack that has its name stays
/// when a rename after it fails: another process may have received the same
/// one meanwhile, and be reading it by an index of its own.
fn publish(gpa: Allocator, io: Io, db: anytype, p: Publication, options: Options) Self.Error!bool {
    const pack_dir = p.pack_dir.get();
    const kind = db.objectFormat();
    var hex: [hash.max_hex_len]u8 = undefined;
    const text = p.name.hex(&hex);
    var pack_name_buf: PackFileName = undefined;
    const pack_name = packFileName(&pack_name_buf, text, "pack");
    var idx_name_buf: PackFileName = undefined;
    const idx_name = packFileName(&idx_name_buf, text, "idx");

    if (try opening.exists(io, pack_dir, idx_name) and try opening.exists(io, pack_dir, pack_name)) {
        try pack.syncNames(io, pack_dir, p.fsync);
        return false;
    }

    var idx_temp_buf: [64]u8 = undefined;
    const idx_temp = fs.tempName(io, &idx_temp_buf, "tmp_idx_");
    _ = try pack.writeIndexFile(gpa, io, pack_dir, idx_temp, .{ .kind = kind, .entries = p.entries, .pack_checksum = p.name, .sync = p.fsync.sync(.pack_metadata) });
    // The receive's error is the one to report; a temporary index left behind is what git gc prunes.
    errdefer fs.removeLeftover(io, pack_dir, idx_temp);
    var rev_temp_buf: [64]u8 = undefined;
    const rev_temp: ?[]const u8 = if (options.reverse_index) fs.tempName(io, &rev_temp_buf, "tmp_rev_") else null;
    if (rev_temp) |t| try rev_index.write(gpa, io, pack_dir, t, .{ .kind = kind, .entries = p.entries, .pack_checksum = p.name, .sync = p.fsync.sync(.pack_metadata) });
    // The receive's error is the one to report; a temporary reverse index left behind is what git gc prunes.
    errdefer if (rev_temp) |t| fs.removeLeftover(io, pack_dir, t);

    // read-only, as git leaves a pack and its indexes
    const shared = db.sharedPermissions();
    try fs.readOnlyObject(io, pack_dir, p.temp, shared);
    try fs.readOnlyObject(io, pack_dir, idx_temp, shared);
    if (rev_temp) |t| try fs.readOnlyObject(io, pack_dir, t, shared);
    try fs.rename(io, pack_dir, p.temp, pack_name);
    p.kept.* = true;
    if (rev_temp) |t| {
        var rev_name_buf: PackFileName = undefined;
        const rev_name = packFileName(&rev_name_buf, text, "rev");
        try fs.rename(io, pack_dir, t, rev_name);
    }
    try fs.rename(io, pack_dir, idx_temp, idx_name);
    try pack.syncNames(io, pack_dir, p.fsync);
    return true;
}

/// Room for `pack-<name>.<extension>`: the longest hex name, and an
/// extension of at most four letters.
const PackFileName = [hash.max_hex_len + "pack-.pack".len]u8;

/// `pack-<text>.<extension>` in `buf`, `text` a hex name.
fn packFileName(buf: *PackFileName, text: []const u8, comptime extension: []const u8) []const u8 {
    if (extension.len > "pack".len) @compileError("a pack's file name has an extension of at most four letters");
    aegis.assert.invariant(text.len <= hash.max_hex_len, "a hex name is at most max_hex_len digits");
    return std.mem.print(buf, "pack-{s}." ++ extension, .{text}) catch aegis.assert.never("the buffer holds pack-, the longest hex name, a dot and four letters");
}

/// A pack's own checksum, and where its entries end, which is where that
/// begins.
const Trailer = struct { trailer: Oid, body_end: u64 };

/// Read every entry of the stream through `tee` into `indexer`, then the
/// trailer: the pack's own checksum, which must end it exactly.
fn readEntries(tee: *Tee, indexer: *Indexer, count: u32) Error!Trailer {
    return readToTrailer(tee, indexer, count) catch |err| switch (err) {
        error.OutOfMemory, error.Canceled, error.ReadFailed, error.PackTooLarge => return err,
        else => {
            if (tee.options.stream == .leading) return err;
            // A damaged stream is named by its checksum, as when it was read
            // whole before any entry was looked at. One whose rest cannot be
            // read is named by the entry.
            const intact = restIsIntact(tee, indexer) catch |rest| {
                if (rest == error.Canceled) return error.Canceled;
                return err;
            };
            if (!intact) return error.PackChecksumMismatch;
            return err;
        },
    };
}

/// Whether the stream, read to its end, ends in the hash of what comes
/// before that.
fn restIsIntact(tee: *Tee, indexer: *Indexer) Error!bool {
    try tee.drain();
    return indexer.endsInChecksum(tee.written);
}

/// `readEntries`, any damage the entry's or the trailer's error.
fn readToTrailer(tee: *Tee, indexer: *Indexer, count: u32) Error!Trailer {
    const kind = indexer.kind;
    const body_end = try indexer.parse(tee, count);
    const checksum = try tee.checksum();
    var raw: [hash.max_raw_len]u8 = undefined;
    tee.interface.readSliceAll(raw[0..kind.rawLen()]) catch |err| return switch (err) {
        error.EndOfStream => error.TruncatedPack,
        error.ReadFailed => tee.err orelse error.ReadFailed,
    };
    const trailer = Oid.fromCut(kind, raw[0..kind.rawLen()]);
    switch (tee.options.stream) {
        // What follows the entries is not the trailer, or not all there is:
        // either garbage before a trailer that is right, or damage, which
        // the checksum at the stream's end tells apart.
        .whole => if (!trailer.eql(checksum) or try tee.goesOn()) return error.PackTrailingGarbage,
        .leading => {
            if (!trailer.eql(checksum)) return error.PackChecksumMismatch;
            tee.giveBack();
        },
    }
    try tee.settle();
    return .{ .trailer = trailer, .body_end = body_end };
}

/// The index's entries, sorted by name, every name once: a pack that holds
/// an object twice is not received. The caller frees them.
fn indexEntries(gpa: Allocator, indexer: *const Indexer, options: Options) Error![]pack.IndexEntry {
    const index_entries = try gpa.alloc(pack.IndexEntry, indexer.entries.items.len);
    errdefer gpa.free(index_entries);
    for (indexer.entries.items, index_entries) |entry, *out| {
        out.* = .{ .oid = entry.oid, .offset = entry.offset, .crc = entry.crc };
    }
    pack.IndexEntry.sort(index_entries);
    for (index_entries[1..], 0..) |entry, i| {
        if (entry.oid.eql(index_entries[i].oid)) {
            if (options.diagnostics) |d| d.* = .{ .oid = entry.oid };
            return error.DuplicateObject;
        }
    }
    return index_entries;
}

fn readPackHeader(tee: *Tee) Error!u32 {
    var header: [12]u8 = undefined;
    tee.interface.readSliceAll(&header) catch |err| return switch (err) {
        error.EndOfStream => error.TruncatedPack,
        error.ReadFailed => tee.err orelse error.ReadFailed,
    };
    if (!std.mem.eql(u8, header[0..4], "PACK")) return error.NotAPack;
    const version = std.mem.readInt(u32, header[4..8], .big);
    if (version != 2 and version != 3) return error.UnsupportedPackVersion;
    return std.mem.readInt(u32, header[8..12], .big);
}

/// The stream as the entries are read from it, through one buffer, as git's
/// index-pack reads its input: what has been read out of the buffer goes to
/// the file and into the pack's hash when the buffer makes room for more,
/// and into the checksum of the entry it is part of, so that nothing is read
/// back for either.
const Tee = struct {
    interface: Io.Reader,
    io: Io,
    /// The temporary pack, which `receive` opened and closes.
    file: PackFile,
    in: *Io.Reader,
    options: Options,
    /// Bytes taken from `in` into the buffer.
    taken: u64 = 0,
    /// Bytes in the file and in `hasher`.
    written: u64 = 0,
    hasher: hash.Hasher,
    /// Bytes in `crc`, or before the entry it is of.
    summed: u64 = 0,
    crc: warp.Crc32 = .init,
    err: ?Error = null,

    const vtable: Io.Reader.VTable = .{ .stream = stream, .discard = discard, .readVec = readVec, .rebase = rebase };

    fn init(io: Io, file: PackFile, in: *Io.Reader, kind: Kind, buffer: []u8, options: Options) Tee {
        return .{
            .interface = .{ .vtable = &vtable, .buffer = buffer, .seek = 0, .end = 0 },
            .io = io,
            .file = file,
            .in = in,
            .options = options,
            .hasher = .init(kind),
        };
    }

    /// Where in the pack the next byte read is.
    fn position(t: *const Tee) u64 {
        const buffered = t.interface.bufferedLen();
        aegis.assert.invariant(buffered <= t.taken, "what is buffered was taken");
        return t.taken - buffered;
    }

    /// The bytes read since `at`, which the buffer still holds: they are
    /// settled before it moves.
    fn readSince(t: *const Tee, at: u64) []const u8 {
        const len = t.position() - at;
        const seek = t.interface.seek;
        aegis.assert.invariant(len <= seek, "what was read and not settled is in the buffer");
        const n: usize = @intCast(len); // no more than `seek`
        return t.interface.buffer[seek - n .. seek];
    }

    /// Write and hash what has been read.
    fn settle(t: *Tee) Error!void {
        t.sum();
        const bytes = t.readSince(t.written);
        if (bytes.len == 0) return;
        if (t.options.max_pack_bytes) |most| {
            if (Bytes.fromRaw(t.position()).compare(most) == .gt) return error.PackTooLarge;
        }
        try t.file.get().writePositionalAll(t.io, bytes, t.written);
        t.hasher.update(bytes);
        t.written += bytes.len;
        Progress.emit(t.options.progress, .{ .received = t.written });
    }

    fn sum(t: *Tee) void {
        const bytes = t.readSince(t.summed);
        t.crc.update(bytes);
        t.summed += bytes.len;
    }

    /// The next byte read is an entry's first.
    fn beginEntry(t: *Tee) void {
        t.sum();
        t.crc = .init;
    }

    /// The checksum of the entry whose last byte was just read.
    fn endEntry(t: *Tee) u32 {
        t.sum();
        return t.crc.final();
    }

    /// The hash of the pack up to here.
    fn checksum(t: *Tee) Error!Oid {
        try t.settle();
        var hasher = t.hasher;
        return hasher.final();
    }

    fn stream(r: *Io.Reader, w: *Io.Writer, limit: Io.Limit) Io.Reader.StreamError!usize {
        _ = w;
        _ = limit;
        try more(r);
        return 0;
    }

    fn readVec(r: *Io.Reader, data: [][]u8) Io.Reader.Error!usize {
        _ = data;
        try more(r);
        return 0;
    }

    fn discard(r: *Io.Reader, limit: Io.Limit) Io.Reader.Error!usize {
        try more(r);
        const n = limit.minInt(r.bufferedLen());
        r.seek += n;
        return n;
    }

    fn rebase(r: *Io.Reader, capacity: usize) Io.Reader.RebaseError!void {
        _ = capacity;
        const t: *Tee = @alignCast(@fieldParentPtr("interface", r)); // this function is installed only on a Tee's interface
        t.compact() catch |err| {
            t.err = err;
            return error.ReadFailed;
        };
    }

    fn more(r: *Io.Reader) Io.Reader.Error!void {
        const t: *Tee = @alignCast(@fieldParentPtr("interface", r)); // this function is installed only on a Tee's interface
        const n = t.fill() catch |err| {
            t.err = err;
            return error.ReadFailed;
        };
        if (n == 0) return error.EndOfStream;
    }

    /// Move what is not yet read to the front of the buffer.
    fn compact(t: *Tee) Error!void {
        try t.settle();
        const r = &t.interface;
        const unread = r.buffered();
        @memmove(r.buffer[0..unread.len], unread);
        r.seek = 0;
        r.end = unread.len;
    }

    /// Take into the buffer what the stream has now, waiting for a byte of
    /// it and no more. Returns how many came: zero at the stream's end.
    fn fill(t: *Tee) Error!usize {
        const r = &t.interface;
        if (r.end == r.buffer.len) try t.compact();
        aegis.assert.invariant(r.end < r.buffer.len, "nothing the entries are read by asks for a whole buffer at once");
        const n = try t.pull(r.buffer[r.end..]);
        r.end += n;
        t.taken += n;
        return n;
    }

    /// One read of `in` into `dest`: straight into it, as a reader with no
    /// buffer of its own, like the side-band's, needs. Where the stream goes
    /// on past the pack it is through `in`'s buffer, so that `giveBack` can
    /// leave there what is not the pack's. Zero at the end.
    fn pull(t: *Tee, dest: []u8) Error!usize {
        const in = t.in;
        if (t.options.stream == .whole or in.buffer.len == 0) {
            var data = [1][]u8{dest};
            while (in.bufferedLen() == 0) {
                const n = in.readVec(&data) catch |err| switch (err) {
                    error.EndOfStream => return 0,
                    error.ReadFailed => return error.ReadFailed,
                };
                if (n != 0) return n;
            }
        }
        const held = in.peekGreedy(1) catch |err| switch (err) {
            error.EndOfStream => return 0,
            error.ReadFailed => return error.ReadFailed,
        };
        const n = @min(dest.len, held.len);
        @memcpy(dest[0..n], held[0..n]);
        in.toss(n);
        return n;
    }

    /// Leave in `in` what it gave past the pack, all of whose bytes have
    /// been read. It is the end of what the last `pull` took: that one was
    /// for bytes of the pack. `in` has not been read since, so its buffer
    /// still holds it.
    fn giveBack(t: *Tee) void {
        const past = t.interface.bufferedLen();
        if (t.in.buffer.len == 0) return;
        aegis.assert.invariant(past <= t.in.seek, "what is past the pack came from the reader's buffer");
        t.in.seek -= past;
        t.interface.end -= past;
        t.taken -= past;
    }

    /// Whether the stream goes on.
    fn goesOn(t: *Tee) Error!bool {
        _ = t.interface.peekByte() catch |err| return switch (err) {
            error.EndOfStream => false,
            error.ReadFailed => t.err orelse error.ReadFailed,
        };
        return true;
    }

    /// Read the rest of the stream into the file.
    fn drain(t: *Tee) Error!void {
        while (true) {
            t.interface.tossBuffered();
            if (try t.fill() == 0) break;
        }
        try t.settle();
    }
};

/// The state of one receive after the copy: the entries, and the file they
/// are read back from.
const Indexer = struct {
    gpa: Allocator,
    io: Io,
    db: Database,
    kind: Kind,
    /// The temporary pack, which `receive` opened and closes.
    file: PackFile,
    options: Options,
    /// `Options.max_object_bytes`, as the most a whole object is held in.
    object_limit: aegis.bounded.Limit(usize),
    read_buffer: *pack_input.Buffer,
    /// How the stream's entries are decoded while it is parsed.
    inflater: Inflater,
    reader: Io.File.Reader,
    entries: std.ArrayList(Entry) = .empty,
    ofs_bases: std.ArrayList(OfsBase) = .empty,
    ref_bases: std.ArrayList(RefBase) = .empty,
    /// Bases a thin pack named and the database supplied, in the order they
    /// are appended.
    thin_bases: std.ArrayList(ThinBase) = .empty,
    deltas: u32 = 0,
    /// Which of the pack's names the database holds. Whoever holds it is
    /// the one thread reading the database.
    held: aegis.BlockingGuarded(database.Held) = .init(.{}),
    /// The blobs too large to hold, compared with the database's once the
    /// file holds the pack.
    streamed: std.ArrayList(u32) = .empty,
    /// Held by the threads resolving deltas for what they share: the
    /// first failure and the found blobs, and around `Links`, the
    /// progress, the warnings and the reference deltas claimed.
    shared: aegis.BlockingGuarded(Shared) = .init(.{}),
    /// The whole objects deltas hang from, and the next one a thread takes.
    roots: []u32 = &.{},
    next_root: RootClaims = RootClaims.init(Roots.fromRaw(0)),
    /// Whether a thread failed, which stops the others; the failure is
    /// `shared`'s.
    failed: FailedCell = FailedCell.init(.running),
    /// Where fsck's warnings on this pack's objects go.
    fsck_sink: fsck.Sink = .{ .vtable = &.{ .report = noteFinding, .unknown = noteUnknown } },
    /// The stream, while `parse` reads from it.
    tee: ?*Tee = null,

    const Failed = enum(u8) { running, failed };
    const FailedCell = aegis.Atomic(Failed);
    const Roots = aegis.units.Count(Entry, usize);
    const RootClaims = aegis.Atomic(Roots);

    /// What `shared` guards.
    const Shared = struct {
        /// The first failure among the threads.
        failure: ?Error = null,
        /// The blobs trees name as `.gitmodules` and `.gitattributes`.
        found: fsck.Found = .{},
        /// How many deltas are resolved, for the progress.
        resolved: u64 = 0,
    };

    fn init(gpa: Allocator, io: Io, db: Database, file: PackFile, options: Options) Allocator.Error!Indexer {
        const read_buffer = try gpa.create(pack_input.Buffer);
        errdefer gpa.destroy(read_buffer);
        const inflater: Inflater = try .init(gpa, db.big_file_bytes);
        return .{
            .gpa = gpa,
            .io = io,
            .db = db,
            .kind = db.objectFormat(),
            .file = file,
            .options = options,
            .object_limit = .init(std.math.cast(usize, options.max_object_bytes.raw()) orelse std.math.maxInt(usize)),
            .read_buffer = read_buffer,
            .inflater = inflater,
            .reader = pack_input.readPack(io, file, read_buffer),
        };
    }

    fn deinit(x: *Indexer) void {
        x.entries.deinit(x.gpa);
        x.ofs_bases.deinit(x.gpa);
        x.ref_bases.deinit(x.gpa);
        x.thin_bases.deinit(x.gpa);
        x.held.teardown().deinit(x.gpa);
        x.streamed.deinit(x.gpa);
        x.gpa.destroy(x.read_buffer);
        x.inflater.deinit();
        x.gpa.free(x.roots);
        x.shared.teardown().found.deinit(x.gpa);
        x.* = undefined;
    }

    /// Fail with `err`, saying where for the caller that asked. With
    /// several threads the first failure is the one returned and said.
    /// The entry at `at`, a position the indexer's own tables name for a
    /// delta's base or child: one past the entries is `BadDeltaOffset`.
    fn entryOf(x: *Indexer, at: u32) Error!*Entry {
        if (at >= x.entries.items.len) return error.BadDeltaOffset;
        return &x.entries.items[at];
    }

    /// Whether an object of `size` bytes is past `Options.max_object_bytes`.
    fn tooLarge(x: *const Indexer, size: u64) bool {
        const len = std.math.cast(usize, size) orelse return true;
        return x.object_limit.exceeds(len);
    }

    fn firstFailure(x: *Indexer) ?Error {
        var guard = x.shared.acquireUncancelable(x.io);
        defer guard.deinit(x.io);
        return guard.value().failure;
    }

    fn fail(x: *Indexer, err: Error, diagnostic: Diagnostic) Error {
        var guard = x.shared.acquireUncancelable(x.io);
        defer guard.deinit(x.io);
        const shared = guard.value();
        if (shared.failure != null) return err;
        shared.failure = err;
        x.failed.store(.failed, .release);
        if (x.options.diagnostics) |d| d.* = diagnostic;
        return err;
    }

    fn takeByte(x: *Indexer) Error!u8 {
        return x.input().takeByte() catch |err| switch (err) {
            error.EndOfStream => error.TruncatedPack,
            error.ReadFailed => x.inputError() orelse error.ReadFailed,
        };
    }

    /// What entries are read from: the stream while it is parsed, the file
    /// after.
    fn input(x: *Indexer) *Io.Reader {
        return if (x.tee) |t| &t.interface else &x.reader.interface;
    }

    fn inputError(x: *const Indexer) ?Error {
        if (x.tee) |t| return t.err;
        return x.reader.err;
    }

    /// Read every entry in order from the stream, as it arrives: its
    /// header, and its zlib stream to the end so the next one's offset is
    /// known. Whole objects are named here. Returns where the last entry
    /// ends, which the caller checks against the trailer once the stream
    /// is all in.
    fn parse(x: *Indexer, tee: *Tee, count: u32) Error!u64 {
        const gpa = x.gpa;
        // A count is not believed for the allocation beyond this; the list
        // grows as the entries come.
        try x.entries.ensureTotalCapacity(gpa, @min(count, 1 << 16));
        x.tee = tee;
        defer x.tee = null;

        var i: u32 = 0;
        while (i < count) : (i += 1) {
            try x.io.checkCancel();
            const offset = tee.position();
            tee.beginEntry();
            var entry = try x.readHeader(offset);
            entry.data_at = tee.position();
            switch (entry.kind) {
                .whole => try x.inflateWhole(&entry),
                .ofs_delta, .ref_delta => {
                    x.deltas += 1;
                    if (x.tooLarge(entry.size)) return x.fail(error.ObjectTooLarge, .{ .offset = offset });
                    try x.inflate(entry.size, .discard, null);
                },
            }
            entry.crc = tee.endEntry();
            try x.entries.append(gpa, entry);
            Progress.emit(x.options.progress, .{ .indexed = .{ .done = i + 1, .total = count } });
        }
        return tee.position();
    }

    /// Where each delta's base is.
    fn findBases(x: *Indexer) Error!void {
        const gpa = x.gpa;
        for (x.entries.items, 0..) |entry, at| {
            switch (entry.kind) {
                .whole => {},
                .ofs_delta => {
                    const base = x.entryAt(entry.base_offset) orelse
                        return x.fail(error.BadDeltaOffset, .{ .offset = entry.offset });
                    try x.ofs_bases.append(gpa, .{ .child = @intCast(at), .base = base });
                },
                .ref_delta => {},
            }
        }
        try sorting.stable(OfsBase, gpa, x.ofs_bases.items, {}, OfsBase.lessThan);
        try sorting.stable(RefBase, gpa, x.ref_bases.items, {}, RefBase.lessThan);
    }

    /// The entry beginning exactly at `offset`, by bisection: the entries
    /// are in the order they were read, which is offset order.
    fn entryAt(x: *const Indexer, offset: u64) ?u32 {
        var lo: usize = 0;
        var hi: usize = x.entries.items.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            const at = x.entries.items[mid].offset;
            if (at == offset) return @intCast(mid);
            if (at < offset) lo = mid + 1 else hi = mid;
        }
        return null;
    }

    fn readHeader(x: *Indexer, offset: u64) Error!Entry {
        var byte = try x.takeByte();
        const type_bits: u3 = @truncate(byte >> 4);
        var size: u64 = byte & 0x0f;
        var shift: u6 = 4;
        while (byte & 0x80 != 0) {
            byte = try x.takeByte();
            if (shift > 57) return x.fail(error.CorruptPackEntry, .{ .offset = offset });
            size |= @as(u64, byte & 0x7f) << shift;
            shift += 7;
        }
        var entry: Entry = .{
            .offset = offset,
            .data_at = 0,
            .size = size,
            .oid = .zero(x.kind),
            .kind = .whole,
        };
        switch (type_bits) {
            1 => entry.type = .commit,
            2 => entry.type = .tree,
            3 => entry.type = .blob,
            4 => entry.type = .tag,
            6 => {
                // The biased offset varint: a different encoding from the
                // size varint a few bytes earlier in the same entry.
                byte = try x.takeByte();
                var back: u64 = byte & 0x7f;
                while (byte & 0x80 != 0) {
                    byte = try x.takeByte();
                    back = std.math.add(u64, back, 1) catch return x.fail(error.BadDeltaOffset, .{ .offset = offset });
                    if (back >> 57 != 0) return x.fail(error.BadDeltaOffset, .{ .offset = offset });
                    back = (back << 7) | (byte & 0x7f);
                }
                if (back == 0 or back > offset or offset - back < 12) return x.fail(error.BadDeltaOffset, .{ .offset = offset });
                entry.kind = .ofs_delta;
                entry.base_offset = offset - back;
            },
            7 => {
                var raw: [hash.max_raw_len]u8 = undefined;
                for (raw[0..x.kind.rawLen()]) |*b| b.* = try x.takeByte();
                entry.kind = .ref_delta;
                try x.ref_bases.append(x.gpa, .{
                    .child = @intCast(x.entries.items.len),
                    .base = Oid.fromCut(x.kind, raw[0..x.kind.rawLen()]),
                });
            },
            else => return x.fail(error.InvalidPackEntryType, .{ .offset = offset }),
        }
        return entry;
    }

    /// Inflate the entry at the stream's position, which must yield
    /// exactly `size` bytes and then end.
    fn inflate(x: *Indexer, size: u64, sink: Sink, hasher: ?*hash.Hasher) Error!void {
        const source: Source = if (x.tee) |t| .{ .tee = t } else .{ .file = &x.reader };
        return x.inflater.run(source, size, sink, hasher);
    }

    /// Name a whole object as it is inflated, and check it while its bytes
    /// are in hand. A blob too large to hold streams through the hash.
    fn inflateWhole(x: *Indexer, entry: *Entry) Error!void {
        var hasher: hash.Hasher = .initOptions(x.kind, x.hashOptions());
        hasher.updateHeader(entry.type.name(), entry.size);
        if (entry.type == .blob or (x.options.fsck == null and x.options.links == null)) {
            try x.inflate(entry.size, .{ .hash = &hasher }, null);
            entry.oid = try x.takeName(&hasher, entry.offset);
            // One past the cap is compared as it streams, held by neither side.
            const whole = if (x.tooLarge(entry.size)) null else x.inflater.held(entry.size);
            if (whole) |bytes| {
                try x.checkCollision(entry.oid, entry.type, bytes, entry.offset);
            } else try x.streamed.append(x.gpa, @intCast(x.entries.items.len));
        } else {
            const len = std.math.cast(usize, entry.size) orelse return x.fail(error.ObjectTooLarge, .{ .offset = entry.offset });
            if (x.object_limit.exceeds(len)) return x.fail(error.ObjectTooLarge, .{ .offset = entry.offset });
            var bytes: std.ArrayList(u8) = .empty;
            defer bytes.deinit(x.gpa);
            try x.inflate(entry.size, .{ .list = &bytes }, &hasher);
            entry.oid = try x.takeName(&hasher, entry.offset);
            try x.checkCollision(entry.oid, entry.type, bytes.items, entry.offset);
            try x.checkObject(entry.oid, entry.type, bytes.items, entry.offset);
            if (x.options.links) |l| try l.take(x.kind, entry.type, entry.oid, bytes.items);
        }
        entry.resolved = true;
    }

    /// The name `hasher` took over the entry at `offset`, unless its bytes
    /// carry the signature of a collision.
    fn takeName(x: *Indexer, hasher: *hash.Hasher, offset: u64) Error!Oid {
        const oid = hasher.final();
        if (hasher.collisionAttack()) return x.fail(error.CollisionAttack, .{ .oid = oid, .offset = offset });
        return oid;
    }

    fn hashOptions(x: *const Indexer) hash.Hasher.Options {
        return .{ .detect_collisions = x.db.detect_collisions };
    }

    fn checkObject(x: *Indexer, oid: Oid, t: object.Type, bytes: []const u8, offset: u64) Error!void {
        const rules = x.options.fsck orelse return;
        // The found blobs are shared by the threads; a tree's own are
        // gathered apart and added under the lock.
        var found: fsck.Found = .{};
        defer found.deinit(x.gpa);
        const finding = try fsck.inspect(x.gpa, rules, .{ .kind = x.kind, .oid = oid, .type = t, .bytes = bytes }, .{ .found = if (t == .tree) &found else null, .sink = x.fsckSink() });
        if (t == .tree and (found.modules.count() != 0 or found.attributes.count() != 0)) {
            var guard = x.shared.acquireUncancelable(x.io);
            defer guard.deinit(x.io);
            const shared = guard.value();
            var it = found.modules.keyIterator();
            while (it.next()) |k| try shared.found.modules.put(x.gpa, k.*, {});
            it = found.attributes.keyIterator();
            while (it.next()) |k| try shared.found.attributes.put(x.gpa, k.*, {});
        }
        const f = finding orelse return;
        const err: Error = switch (t) {
            .commit => error.MalformedCommit,
            .tree => error.MalformedTree,
            .tag => error.MalformedTag,
            .blob => error.MalformedBlob,
        };
        return x.fail(err, .{ .oid = oid, .problem = f.problem, .offset = offset });
    }

    fn fsckSink(x: *Indexer) ?*fsck.Sink {
        if (x.options.warnings == null) return null;
        return &x.fsck_sink;
    }

    fn noteFinding(interface: *fsck.Sink, finding: fsck.Finding) Allocator.Error!void {
        const x: *Indexer = @fieldParentPtr("fsck_sink", interface);
        var guard = x.shared.acquireUncancelable(x.io);
        defer guard.deinit(x.io);
        try fsck.note(x.options.warnings, finding);
    }

    fn noteUnknown(_: *fsck.Sink, _: []const u8) Allocator.Error!void {}

    /// Read back and check every blob a tree named as `.gitmodules` or
    /// `.gitattributes`, from the pack or else the database, as git's
    /// `fsck_finish` does once the pack is in. `sorted` is what
    /// `indexEntries` gave.
    fn checkFound(x: *Indexer, sorted: []const pack.IndexEntry) Error!void {
        const rules = x.options.fsck orelse return;
        // Taken out of `shared`: a finding's warning takes the lock.
        var named = blk: {
            var guard = x.shared.acquireUncancelable(x.io);
            defer guard.deinit(x.io);
            const taken = guard.value().found;
            guard.value().found = .{};
            break :blk taken;
        };
        defer named.deinit(x.gpa);
        if (named.modules.count() == 0 and named.attributes.count() == 0) return;
        if (x.options.found) |out| {
            for ([_][2]*Oid.Set{ .{ &out.modules, &named.modules }, .{ &out.attributes, &named.attributes } }) |sets| {
                var it = sets[1].keyIterator();
                while (it.next()) |k| try sets[0].put(x.gpa, k.*, {});
            }
            return;
        }
        var w: Worker = try .init(x);
        defer w.deinit();
        for ([_]fsck.Special{ .modules, .attributes }) |as| {
            const set = switch (as) {
                .modules => &named.modules,
                .attributes => &named.attributes,
            };
            var it = set.keyIterator();
            while (it.next()) |oid_ptr| {
                const oid = oid_ptr.*;
                const finding = if (x.entryNamed(sorted, oid)) |at| blk: {
                    const entry = (try x.entryOf(at)).*;
                    if (entry.type != .blob) break :blk try fsck.checkFoundObject(rules, oid, as, false, x.fsckSink());
                    if (x.tooLarge(entry.size)) break :blk try fsck.checkBlob(x.gpa, rules, .{ .oid = oid, .as = as, .bytes = null }, .{ .sink = x.fsckSink() });
                    const bytes = try x.readBack(&w, at);
                    defer x.gpa.free(bytes);
                    break :blk try fsck.checkBlob(x.gpa, rules, .{ .oid = oid, .as = as, .bytes = bytes }, .{ .sink = x.fsckSink() });
                } else if (try x.db.exists(x.io, oid)) blk: {
                    const found = try x.db.read(x.io, oid);
                    defer x.db.allocator().free(found.bytes);
                    if (found.type != .blob) break :blk try fsck.checkFoundObject(rules, oid, as, false, x.fsckSink());
                    break :blk try fsck.checkBlob(x.gpa, rules, .{ .oid = oid, .as = as, .bytes = found.bytes }, .{ .sink = x.fsckSink() });
                } else if (x.options.promised) null else try fsck.checkFoundObject(rules, oid, as, true, x.fsckSink());
                if (finding) |f| return x.fail(error.MalformedBlob, .{ .oid = oid, .problem = f.problem });
            }
        }
    }

    /// git's `sha1_object` check: an object the pack carries that the
    /// database already holds must have the bytes the database holds, or
    /// the pack is refused, whatever the hash and however the detector
    /// above is set. `bytes` are the object's, compared when it is named, so
    /// nothing is read back for it. Only a name already present costs a
    /// read, one thread's at a time.
    fn checkCollision(x: *Indexer, oid: Oid, t: object.Type, bytes: []const u8, offset: u64) Error!void {
        try x.io.checkCancel();
        const same = blk: {
            var guard = x.held.acquireUncancelable(x.io);
            defer guard.deinit(x.io);
            const header = (try x.heldHeader(guard.value(), oid)) orelse return;
            if (header.type != t or header.size != bytes.len) break :blk false;
            const theirs = x.db.read(x.io, oid) catch |err| switch (err) {
                error.ObjectNotFound => return,
                else => |e| return e,
            };
            defer x.db.allocator().free(theirs.bytes);
            break :blk std.mem.eql(u8, bytes, theirs.bytes);
        };
        if (!same) return x.fail(error.HashCollision, .{ .oid = oid, .offset = offset });
    }

    /// `checkCollision` for the blobs that streamed through the hash, now
    /// that the file holds the pack.
    fn checkStreamed(x: *Indexer) Error!void {
        for (x.streamed.items) |at| {
            try x.io.checkCancel();
            const entry = (try x.entryOf(at)).*;
            const same = blk: {
                var guard = x.held.acquireUncancelable(x.io);
                defer guard.deinit(x.io);
                const header = (try x.heldHeader(guard.value(), entry.oid)) orelse continue;
                if (header.type != entry.type or header.size != entry.size) break :blk false;
                break :blk x.sameStreamed(entry) catch |err| switch (err) {
                    error.ObjectNotFound => continue,
                    else => |e| return e,
                };
            };
            if (!same) return x.fail(error.HashCollision, .{ .oid = entry.oid, .offset = entry.offset });
        }
    }

    /// What the database holds under `oid`, or `null` when it holds nothing
    /// there, or no longer: another process may have pruned it since it was
    /// listed.
    fn heldHeader(x: *Indexer, held: *database.Held, oid: Oid) Error!?object.Header {
        if (!try held.holds(x.db, x.io, x.gpa, oid)) return null;
        const header = x.db.readHeader(x.io, oid) catch |err| switch (err) {
            error.ObjectNotFound => return null,
            else => |e| return e,
        };
        return header;
    }

    /// Whether the whole entry `entry` holds what the database holds under
    /// its name, both inflated as they are read and neither held, as git's
    /// `check_collision` compares an object past the threshold.
    fn sameStreamed(x: *Indexer, entry: Entry) Error!bool {
        const buffer = try x.gpa.create(pack_input.Buffer);
        defer x.gpa.destroy(buffer);
        const window = try x.gpa.alloc(u8, (1 << 15) + 4096);
        defer x.gpa.free(window);
        var file_reader = pack_input.readPack(x.io, x.file, buffer);
        file_reader.seekTo(entry.data_at) catch |err| return switch (err) {
            error.ReadFailed => file_reader.err orelse error.ReadFailed,
            else => error.TruncatedPack,
        };
        var inflating = warp.Inflate.Reader.init(&file_reader.interface, window, .{}) catch aegis.assert.never("zlib's default window, and the buffer holds it and a read");
        return x.db.same(x.io, entry.oid, &inflating.interface, entry.size) catch |err| switch (err) {
            error.ReadFailed => if (file_reader.err) |e| e else if (inflating.err()) |e| switch (e) {
                error.Truncated => error.TruncatedPack,
                else => error.CorruptPackEntry,
            } else error.CorruptPackEntry,
            else => |e| e,
        };
    }

    /// The entry of the object named `oid`, or `null` where the pack does
    /// not carry it. `sorted` is what `indexEntries` gave: each name once.
    fn entryNamed(x: *const Indexer, sorted: []const pack.IndexEntry, oid: Oid) ?u32 {
        const at = lowerBound(pack.IndexEntry, sorted, oid, struct {
            fn before(item: pack.IndexEntry, key: Oid) bool {
                return item.oid.order(key) == .lt;
            }
        }.before);
        if (at == sorted.len or !sorted[at].oid.eql(oid)) return null;
        return x.entryAt(sorted[at].offset);
    }

    /// The whole object the resolved entry `at` holds, read back from the
    /// pack along the bases it was resolved against. A base was resolved
    /// before what hangs from it, so the chain ends, at a whole entry or at
    /// a thin pack's base.
    fn readBack(x: *Indexer, w: *Worker, at: u32) Error![]u8 {
        // The deltas from the object down to that end.
        var chain: std.ArrayList(u32) = .empty;
        defer chain.deinit(x.gpa);
        var below = at;
        var bytes: []u8 = while (true) {
            switch ((try x.entryOf(below)).base) {
                .none => break try w.load(below),
                .entry => |base| {
                    try chain.append(x.gpa, below);
                    below = base;
                },
                .thin => |i| {
                    try chain.append(x.gpa, below);
                    const base = x.thin_bases.items[i];
                    if (base.carried) |copy| {
                        below = copy;
                        continue;
                    }
                    const found = try x.db.read(x.io, base.oid);
                    defer x.db.allocator().free(found.bytes);
                    break try x.gpa.dupe(u8, found.bytes);
                },
            }
        };
        errdefer x.gpa.free(bytes);
        while (chain.pop()) |child| {
            const patch = try w.load(child);
            defer x.gpa.free(patch);
            const applied = try delta.apply(x.gpa, bytes, patch);
            x.gpa.free(bytes);
            bytes = applied;
        }
        return bytes;
    }

    /// The hash of the file's bytes before `end`.
    fn hashFile(x: *Indexer, end: u64) Error!Oid {
        var hasher: hash.Hasher = .init(x.kind);
        var at: u64 = 0;
        while (at < end) {
            const got = try pack_input.readPackAt(x.io, x.file, x.read_buffer, at, end);
            if (got.len == 0) return error.TruncatedPack;
            hasher.update(got);
            at += got.len;
        }
        return hasher.final();
    }

    /// Whether the file, `size` bytes long, ends in the hash of what comes
    /// before that, as a pack does; one too short to be a pack is left to
    /// the error that says so.
    fn endsInChecksum(x: *Indexer, size: u64) Error!bool {
        const raw_len = x.kind.rawLen();
        if (size < 12 + raw_len) return true;
        const body_end = size - raw_len;
        const checksum = try x.hashFile(body_end);
        var raw: [hash.max_raw_len]u8 = undefined;
        const got = try pack_input.readPackAt(x.io, x.file, raw[0..raw_len], body_end, size);
        return got.len == raw_len and Oid.fromCut(x.kind, got).eql(checksum);
    }

    /// The range of `ofs_bases` whose base is `base`.
    fn ofsChildren(x: *const Indexer, base: u32) []const OfsBase {
        return rangeOf(OfsBase, x.ofs_bases.items, base, struct {
            fn order(item: OfsBase, key: u32) std.math.Order {
                return std.math.order(item.base, key);
            }
        }.order);
    }

    /// The range of `ref_bases` whose base is named `oid`.
    fn refChildren(x: *const Indexer, oid: Oid) []const RefBase {
        return rangeOf(RefBase, x.ref_bases.items, oid, struct {
            fn order(item: RefBase, key: Oid) std.math.Order {
                return item.base.order(key);
            }
        }.order);
    }

    /// One object on the chain being resolved: its bytes, the deltas on it
    /// this thread resolves, and which of them comes next.
    const Frame = struct {
        /// The entry, or a thin pack's base from the database: what the
        /// deltas on the object have for `Entry.base`.
        at: Base,
        type: object.Type,
        /// The object, or nothing while `dropped`.
        bytes: []u8,
        depth: u32,
        /// The offset deltas on it: an offset delta hangs from one entry,
        /// whose thread alone comes to it.
        ofs: []const OfsBase,
        /// The reference deltas on its name, if this frame took them.
        refs: []const RefBase,
        next_ofs: usize = 0,
        next_ref: usize = 0,
        /// Whether the bytes were let go to keep within
        /// `Options.delta_base_cache_limit`, and are rebuilt when wanted.
        dropped: bool = false,

        /// The next delta on the object, each once; `null` after the last.
        fn next(f: *Frame) ?u32 {
            if (f.next_ofs < f.ofs.len) {
                f.next_ofs += 1;
                return f.ofs[f.next_ofs - 1].child;
            }
            if (f.next_ref < f.refs.len) {
                f.next_ref += 1;
                return f.refs[f.next_ref - 1].child;
            }
            return null;
        }
    };

    /// An object deltas may hang from, for `frameOf`.
    const Resolved = struct { at: Base, oid: Oid, type: object.Type, bytes: []u8, depth: u32 };

    /// The frame of `resolved`, whose bytes it takes, with the deltas on it:
    /// found here, once for the object.
    fn frameOf(x: *Indexer, resolved: Resolved) Frame {
        const refs = x.refChildren(resolved.oid);
        return .{
            .at = resolved.at,
            .type = resolved.type,
            .bytes = resolved.bytes,
            .depth = resolved.depth,
            .ofs = switch (resolved.at) {
                .entry => |at| x.ofsChildren(at),
                .thin, .none => &.{},
            },
            .refs = if (x.claimRefs(refs)) refs else &.{},
        };
    }

    /// How many threads resolve deltas.
    fn threadCount(x: *const Indexer) usize {
        if (x.options.threads != 0) return x.options.threads;
        const cpus = std.Thread.getCpuCount() catch 1;
        return if (cpus < 4) cpus else if (cpus < 6) 3 else if (cpus < 40) cpus / 2 else 20;
    }

    /// Resolve every delta: from each whole object, down every chain, depth
    /// first so that what a thread holds is one chain's objects — the whole
    /// objects shared among as many threads as `threadCount` says, as git's
    /// index-pack shares them — and then from each base a thin pack left
    /// out.
    fn resolve(x: *Indexer) Error!void {
        if (x.deltas == 0) return;
        var roots: std.ArrayList(u32) = .empty;
        defer roots.deinit(x.gpa);
        for (x.entries.items, 0..) |entry, at| {
            if (entry.kind != .whole) continue;
            const index: u32 = @intCast(at);
            if (x.ofsChildren(index).len == 0 and x.refChildren(entry.oid).len == 0) continue;
            try roots.append(x.gpa, index);
        }
        x.roots = try roots.toOwnedSlice(x.gpa);

        const threads = @max(1, @min(x.threadCount(), x.roots.len));
        const workers = try x.gpa.alloc(Worker, threads);
        defer x.gpa.free(workers);
        var made: usize = 0;
        defer for (workers[0..made]) |*w| w.deinit();
        while (made < threads) : (made += 1) workers[made] = try .init(x);

        var group: Io.Group = .init;
        for (workers[1..]) |*w| group.concurrent(x.io, Worker.run, .{w}) catch |err| switch (err) {
            // No task to spare: the worker runs as the Io can, here before
            // this thread's own or later, and takes whatever whole objects
            // are left when it does.
            error.ConcurrencyUnavailable => group.async(x.io, Worker.run, .{w}),
        };
        // This thread is a worker too; with no others it is the only one.
        workers[0].run();
        // A failure stops the others at their next object, but one may be
        // waiting in a read. When the failure is this task's cancelation,
        // meeting it used the request up, and nothing else would end that
        // wait; so once anything failed, the others are canceled.
        if (x.failed.load(.acquire) == .failed) {
            group.cancel(x.io);
            return x.firstFailure().?;
        }
        group.await(x.io) catch |err| {
            group.cancel(x.io);
            return err;
        };
        if (x.firstFailure()) |err| return err;

        if (x.options.fix_thin) try x.complete(&workers[0]);

        for (x.ref_bases.items) |ref| {
            const entry = (try x.entryOf(ref.child)).*;
            if (!entry.resolved) return x.fail(error.DeltaBaseMissing, .{ .oid = ref.base, .offset = entry.offset });
        }
        for (x.entries.items) |entry| {
            // An offset delta whose chain never reached a whole object: one
            // that names a reference delta that was never resolved.
            if (!entry.resolved) return x.fail(error.DeltaBaseMissing, .{ .offset = entry.offset });
        }
    }

    /// Resolve what is left: reference deltas whose base the pack does not
    /// carry, a thin pack's, completed from the database. A base may also be
    /// a delta in the pack that hangs off such a base, so they are gone
    /// through in the pack's order, as git's `fix_unresolved_deltas` goes:
    /// one resolved on the way is not looked for. What the database does not
    /// hold is asked for once, all of it together: a partial clone's
    /// promisor remote has the base of a delta another remote sent.
    fn complete(x: *Indexer, w: *Worker) Error!void {
        var pending: std.ArrayList(RefBase) = .empty;
        defer pending.deinit(x.gpa);
        var i: usize = 0;
        while (i < x.ref_bases.items.len) {
            // The deltas on a name are resolved together, so the first
            // stands for them all.
            const first = x.ref_bases.items[i];
            i += x.refChildren(first.base).len;
            if (!(try x.entryOf(first.child)).resolved) try pending.append(x.gpa, first);
        }
        try sorting.stable(RefBase, x.gpa, pending.items, {}, RefBase.inPackOrder);
        try x.completeHeld(w, pending.items);
        var missing: std.ArrayList(Oid) = .empty;
        defer missing.deinit(x.gpa);
        for (pending.items) |ref| {
            if (!(try x.entryOf(ref.child)).resolved) try missing.append(x.gpa, ref.base);
        }
        if (missing.items.len != 0) {
            try x.db.bring(x.io, missing.items);
            try x.completeHeld(w, pending.items);
        }
        try x.dropCarried();
    }

    /// Resolve the unresolved among `pending` whose base the database holds.
    fn completeHeld(x: *Indexer, w: *Worker, pending: []const RefBase) Error!void {
        for (pending) |ref| {
            try x.io.checkCancel();
            if ((try x.entryOf(ref.child)).resolved) continue;
            if (!try x.db.exists(x.io, ref.base)) continue;
            const found = try x.db.read(x.io, ref.base);
            // The database's bytes are its allocator's; the stack
            // frees with this one.
            const bytes = blk: {
                defer x.db.allocator().free(found.bytes);
                break :blk try x.gpa.dupe(u8, found.bytes);
            };
            x.thin_bases.append(x.gpa, .{ .oid = ref.base }) catch |err| {
                x.gpa.free(bytes);
                return err;
            };
            const thin: u32 = @intCast(x.thin_bases.items.len - 1); // one base for each of at most as many deltas as a u32 counts
            w.deepest = 0;
            try w.walk(x.frameOf(.{ .at = .{ .thin = thin }, .oid = ref.base, .type = found.type, .bytes = bytes, .depth = 0 }));
            x.thin_bases.items[thin].deepest = w.deepest;
        }
    }

    /// Let the pack's own copy of an object stand for the one read from the
    /// database: a base looked for before the delta that makes it was
    /// resolved. A copy that itself hangs from the database's cannot, and
    /// the name is then in the pack twice.
    fn dropCarried(x: *Indexer) Error!void {
        if (x.thin_bases.items.len == 0) return;
        var by_name: Oid.Map(u32) = .empty;
        defer by_name.deinit(x.gpa);
        for (x.thin_bases.items, 0..) |thin, i| try by_name.put(x.gpa, thin.oid, @intCast(i)); // counted by a u32 in `complete`
        for (x.entries.items, 0..) |entry, at| {
            if (!entry.resolved) continue;
            // The first of the name alone is asked: a second is the name twice
            // whichever stands, which `indexEntries` refuses.
            const i = (by_name.fetchRemove(entry.oid) orelse continue).value;
            if (try x.depthOf(@intCast(at), i) != null) x.thin_bases.items[i].carried = @intCast(at);
        }
        // The chains below such a base are longer by the copy's own.
        for (x.thin_bases.items) |thin| {
            const at = thin.carried orelse continue;
            const above = (try x.depthOf(at, null)).?;
            if (above +| thin.deepest > x.options.max_delta_depth) return x.fail(error.DeltaChainTooDeep, .{ .oid = thin.oid });
        }
    }

    /// How many deltas the resolved entry `at` is from a whole object, or
    /// `null` when it hangs from the thin base `from`.
    fn depthOf(x: *Indexer, at: u32, from: ?u32) Error!?u32 {
        var below = at;
        var depth: u32 = 0;
        while (depth <= x.options.max_delta_depth) : (depth += 1) {
            switch ((try x.entryOf(below)).base) {
                .none => return depth,
                .entry => |base| below = base,
                .thin => |i| {
                    if (from == i) return null;
                    below = x.thin_bases.items[i].carried orelse return depth + 1;
                },
            }
        }
        return x.fail(error.DeltaChainTooDeep, .{ .offset = (try x.entryOf(at)).offset });
    }

    /// How many of `thin_bases` the pack is to have appended.
    fn missingBases(x: *const Indexer) usize {
        var n: usize = 0;
        for (x.thin_bases.items) |thin| {
            if (thin.carried == null) n += 1;
        }
        return n;
    }

    /// Take the reference deltas on one name to resolve, all of them:
    /// whether there are any and no frame has. They hang from a name, which
    /// a damaged pack may carry many times.
    fn claimRefs(x: *Indexer, refs: []const RefBase) bool {
        if (refs.len == 0) return false;
        var guard = x.shared.acquireUncancelable(x.io);
        defer guard.deinit(x.io);
        const first = x.entryOf(refs[0].child) catch return false;
        if (first.claimed) return false;
        first.claimed = true;
        return true;
    }

    /// Append the bases a thin pack left out, as whole objects, and make
    /// the header's count and the trailing checksum say so. Returns the new
    /// checksum.
    fn appendBases(x: *Indexer, body_end: u64, count: u32) Error!Oid {
        const io = x.io;
        try x.file.get().setLength(io, body_end);
        var end = body_end;
        var compressed: Io.Writer.Allocating = try .initCapacity(x.gpa, 4096);
        defer compressed.deinit();
        var compressor = try pack.Deflater.init(x.gpa);
        defer compressor.deinit(x.gpa);
        for (x.thin_bases.items) |base| {
            if (base.carried != null) continue;
            const found = try x.db.read(io, base.oid);
            defer x.db.allocator().free(found.bytes);

            var head: [16]u8 = undefined;
            const head_len = encodeTypeAndSize(&head, found.type, found.bytes.len);
            compressed.clearRetainingCapacity();
            try compressor.deflate(&compressed.writer, found.bytes, .default);

            var crc: warp.Crc32 = .init;
            crc.update(head[0..head_len]);
            crc.update(compressed.written());
            try x.file.get().writePositionalAll(io, head[0..head_len], end);
            try x.file.get().writePositionalAll(io, compressed.written(), end + head_len);
            try x.entries.append(x.gpa, .{
                .offset = end,
                .data_at = end + head_len,
                .size = found.bytes.len,
                .oid = base.oid,
                .crc = crc.final(),
                .kind = .whole,
                .type = found.type,
                .resolved = true,
            });
            end += head_len + compressed.written().len;
        }

        var count_bytes: [4]u8 = undefined;
        const thin = std.math.cast(u32, x.missingBases()) orelse return error.PackTooLarge;
        std.mem.writeInt(u32, &count_bytes, std.math.add(u32, count, thin) catch return error.PackTooLarge, .big);
        try x.file.get().writePositionalAll(io, &count_bytes, 8);

        const checksum = try x.hashFile(end);
        try x.file.get().writePositionalAll(io, checksum.raw(), end);
        return checksum;
    }
};

/// Where a decoded entry goes.
const Sink = union(enum) {
    discard,
    hash: *hash.Hasher,
    /// Exactly the entry's size, which its bytes are known to come to.
    buffer: []u8,
    /// Empty, and the inflater's allocator's: it grows as the bytes arrive,
    /// for an entry whose size is only stated yet.
    list: *std.ArrayList(u8),
};

/// What entries are read from: the stream while it is parsed, a file
/// reader of its own for each thread after.
const Source = union(enum) {
    tee: *Tee,
    file: *Io.File.Reader,

    fn reader(s: Source) *Io.Reader {
        return switch (s) {
            .tee => |t| &t.interface,
            .file => |f| &f.interface,
        };
    }

    fn err(s: Source) ?Error {
        return switch (s) {
            .tee => |t| t.err,
            .file => |f| f.err,
        };
    }
};

/// A decoder and what it decodes into, one to a thread.
const Inflater = struct {
    gpa: Allocator,
    /// relic's own decoder, for every entry that fits in memory whole.
    decoder: *warp.Decompressor,
    /// Where an entry whose bytes are not kept is decoded: a blob being
    /// named, a delta being measured.
    scratch: std.ArrayList(u8) = .empty,
    /// The most bytes such an entry is decoded whole for: `scratch_limit`,
    /// or `core.bigFileThreshold` when lower, past which git's index-pack
    /// streams a blob too (`unpack_entry_data`).
    whole_limit: aegis.bounded.Limit(usize),
    /// Warp's reader buffer, for an entry too large to hold,
    /// made when one comes.
    window: ?[]u8 = null,

    /// The most bytes an entry whose bytes are not kept is decoded whole
    /// for, whatever the threshold; a larger one streams through Warp's
    /// bounded reader.
    const scratch_limit = 16 << 20;

    fn init(gpa: Allocator, big_file_bytes: u64) Allocator.Error!Inflater {
        const decoder = try gpa.create(warp.Decompressor);
        decoder.* = .{};
        return .{ .gpa = gpa, .decoder = decoder, .whole_limit = .init(@intCast(@min(scratch_limit, big_file_bytes))) };
    }

    fn deinit(f: *Inflater) void {
        f.gpa.destroy(f.decoder);
        f.scratch.deinit(f.gpa);
        if (f.window) |w| f.gpa.free(w);
        f.* = undefined;
    }

    /// The bytes of the entry just decoded, `size` of them, which `run` was
    /// not given a buffer for: `null` where they streamed by. They hold
    /// until the next entry is decoded.
    fn held(f: *const Inflater, size: u64) ?[]const u8 {
        const len = std.math.cast(usize, size) orelse return null;
        if (f.whole_limit.exceeds(len)) return null;
        return f.scratch.items[0..len];
    }

    /// Inflate the entry at `source`'s position, which must yield exactly
    /// `size` bytes and then end.
    fn run(f: *Inflater, source: Source, size: u64, sink: Sink, hasher: ?*hash.Hasher) Error!void {
        const out: ?[]u8 = switch (sink) {
            .buffer => |b| b,
            .list => |l| blk: {
                const len = std.math.cast(usize, size) orelse break :blk null;
                if (len > claimed.first_room) break :blk null;
                try l.ensureTotalCapacityPrecise(f.gpa, len);
                l.items.len = len;
                break :blk l.items;
            },
            .discard, .hash => blk: {
                const len = std.math.cast(usize, size) orelse break :blk null;
                if (f.whole_limit.exceeds(len)) break :blk null;
                try f.scratch.resize(f.gpa, len);
                break :blk f.scratch.items;
            },
        };
        const whole = out orelse return f.streaming(source, size, sink, hasher);
        const n = f.decoder.inflateReader(source.reader(), whole, .{}) catch |err| return switch (err) {
            error.InvalidStream, error.ChecksumMismatch, error.DictionaryMismatch => error.CorruptPackEntry,
            error.OutputTooSmall => error.PackEntrySizeMismatch,
            error.Truncated => source.err() orelse error.TruncatedPack,
            error.ReadFailed => source.err() orelse error.ReadFailed,
        };
        if (n.out_len != size) return error.PackEntrySizeMismatch;
        switch (sink) {
            .hash => |h| h.update(whole),
            .discard, .buffer, .list => {},
        }
        if (hasher) |h| h.update(whole);
    }

    /// `run` for an entry too large to hold whole.
    fn streaming(f: *Inflater, source: Source, size: u64, sink: Sink, hasher: ?*hash.Hasher) Error!void {
        const window = f.window orelse blk: {
            const w = try f.gpa.alloc(u8, (1 << 15) + 4096);
            f.window = w;
            break :blk w;
        };
        var d = warp.Inflate.Reader.init(source.reader(), window, .{}) catch aegis.assert.never("zlib's default window, and the buffer holds it and a read");
        var chunk: [16 * 1024]u8 = undefined;
        var done: u64 = 0;
        while (true) {
            const remaining = std.math.sub(u64, size, done) catch return error.PackEntrySizeMismatch;
            const want: usize = @intCast(@min(@as(u64, chunk.len), remaining +| 1));
            const n = d.interface.readSliceShort(chunk[0..want]) catch {
                if (source.err()) |err| return err;
                return if (d.err()) |err| switch (err) {
                    error.Truncated => error.TruncatedPack,
                    else => error.CorruptPackEntry,
                } else error.CorruptPackEntry;
            };
            if (n > remaining) return error.PackEntrySizeMismatch;
            const got = chunk[0..n];
            switch (sink) {
                .discard => {},
                .hash => |h| h.update(got),
                .buffer => |b| @memcpy(b[@intCast(done)..][0..n], got),
                .list => |l| {
                    if (l.capacity - l.items.len < n) {
                        const stated = std.math.cast(usize, size) orelse return error.ObjectTooLarge;
                        try l.ensureTotalCapacityPrecise(f.gpa, claimed.room(l.items.len, stated));
                    }
                    l.appendSliceAssumeCapacity(got);
                },
            }
            if (hasher) |h| h.update(got);
            done += n;
            if (n < want) break;
        }
        if (done != size) return error.PackEntrySizeMismatch;
    }
};

/// One thread resolving deltas: its own reader of the pack, its own
/// decoder, and the chain it holds.
const Worker = struct {
    x: *Indexer,
    read_buffer: *pack_input.Buffer,
    reader: Io.File.Reader,
    inflater: Inflater,
    stack: std.ArrayList(Indexer.Frame) = .empty,
    /// The bytes the frames on `stack` hold.
    held: u64 = 0,
    /// The most deltas one object resolved here was from its root.
    deepest: u32 = 0,

    fn init(x: *Indexer) Allocator.Error!Worker {
        const read_buffer = try x.gpa.create(pack_input.Buffer);
        errdefer x.gpa.destroy(read_buffer);
        return .{
            .x = x,
            .read_buffer = read_buffer,
            .reader = pack_input.readPack(x.io, x.file, read_buffer),
            .inflater = try .init(x.gpa, x.db.big_file_bytes),
        };
    }

    fn deinit(w: *Worker) void {
        for (w.stack.items) |frame| w.x.gpa.free(frame.bytes);
        w.stack.deinit(w.x.gpa);
        w.inflater.deinit();
        w.x.gpa.destroy(w.read_buffer);
        w.* = undefined;
    }

    /// Take whole objects and resolve what hangs from each until none is
    /// left, or a thread has failed.
    fn run(w: *Worker) void {
        const x = w.x;
        while (x.failed.load(.acquire) == .running) {
            const claim = x.next_root.fetchAddWrapping(Indexer.Roots.fromRaw(1), .monotonic);
            if (claim.compare(.fromRaw(x.roots.len)) != .lt) return;
            const next = claim.raw();
            w.walkFrom(x.roots[next]) catch |err| {
                var guard = x.shared.acquireUncancelable(x.io);
                defer guard.deinit(x.io);
                if (guard.value().failure == null) guard.value().failure = err;
                x.failed.store(.failed, .release);
                return;
            };
        }
    }

    fn walkFrom(w: *Worker, index: u32) Error!void {
        const entry = (try w.x.entryOf(index)).*;
        const bytes = try w.load(index);
        try w.walk(w.x.frameOf(.{ .at = .{ .entry = index }, .oid = entry.oid, .type = entry.type, .bytes = bytes, .depth = 0 }));
    }

    /// The bytes of the entry at `at`, inflated. For a delta, the delta.
    fn load(w: *Worker, at: u32) Error![]u8 {
        const x = w.x;
        const entry = (try x.entryOf(at)).*;
        const len = std.math.cast(usize, entry.size) orelse return x.fail(error.ObjectTooLarge, .{ .offset = entry.offset });
        if (x.object_limit.exceeds(len)) return x.fail(error.ObjectTooLarge, .{ .offset = entry.offset });
        const bytes = try x.gpa.alloc(u8, len);
        errdefer x.gpa.free(bytes);
        w.reader.seekTo(entry.data_at) catch |err| switch (err) {
            error.EndOfStream => return error.TruncatedPack,
            error.ReadFailed => return w.reader.err orelse error.ReadFailed,
            else => return error.TruncatedPack,
        };
        try w.inflater.run(.{ .file = &w.reader }, entry.size, .{ .buffer = bytes }, null);
        return bytes;
    }

    /// Resolve everything below `root`, which the stack takes ownership of.
    fn walk(w: *Worker, root: Indexer.Frame) Error!void {
        const x = w.x;
        const stack = &w.stack;
        stack.append(x.gpa, root) catch |err| {
            x.gpa.free(root.bytes);
            return err;
        };
        w.held += root.bytes.len;
        while (stack.items.len != 0) {
            if (x.failed.load(.monotonic) == .failed) return;
            try x.io.checkCancel();
            const top = &stack.items[stack.items.len - 1];
            const at = top.next() orelse {
                const done = stack.pop().?;
                w.held -= done.bytes.len;
                x.gpa.free(done.bytes);
                continue;
            };
            const entry = try x.entryOf(at);
            if (top.depth + 1 > x.options.max_delta_depth) return x.fail(error.DeltaChainTooDeep, .{ .offset = entry.offset });
            try w.rebuild(stack.items.len - 1);

            const patch = try w.load(at);
            defer x.gpa.free(patch);
            const sizes = try delta.header(patch);
            if (x.tooLarge(sizes.target)) return x.fail(error.ObjectTooLarge, .{ .offset = entry.offset });
            const bytes = delta.apply(x.gpa, top.bytes, patch) catch |err| return x.fail(err, .{ .offset = entry.offset });
            var keep = false;
            defer if (!keep) x.gpa.free(bytes);

            const named = hash.Hasher.nameObject(x.kind, x.hashOptions(), top.type.name(), bytes);
            if (named.collision_attack) return x.fail(error.CollisionAttack, .{ .oid = named.oid, .offset = entry.offset });
            entry.oid = named.oid;
            entry.type = top.type;
            entry.base = top.at;
            w.deepest = @max(w.deepest, top.depth + 1);
            entry.resolved = true;
            try x.checkCollision(named.oid, top.type, bytes, entry.offset);
            try x.checkObject(named.oid, top.type, bytes, entry.offset);
            {
                var guard = x.shared.acquireUncancelable(x.io);
                defer guard.deinit(x.io);
                if (x.options.links) |l| try l.take(x.kind, top.type, named.oid, bytes);
                guard.value().resolved += 1;
                Progress.emit(x.options.progress, .{ .resolved = .{ .done = guard.value().resolved, .total = x.deltas } });
            }

            const frame = x.frameOf(.{ .at = .{ .entry = at }, .oid = named.oid, .type = entry.type, .bytes = bytes, .depth = top.depth + 1 });
            if (frame.ofs.len != 0 or frame.refs.len != 0) {
                try stack.append(x.gpa, frame);
                keep = true;
                w.held += bytes.len;
                w.prune(stack.items.len - 1);
            }
        }
    }

    /// Let go of the oldest bases on the stack until what it holds is
    /// within `Options.delta_base_cache_limit`, keeping the frame at
    /// `keep` and every one a thin pack took from the database, which is
    /// not rebuilt.
    fn prune(w: *Worker, keep: usize) void {
        const x = w.x;
        for (w.stack.items, 0..) |*frame, i| {
            if (Bytes.fromRaw(w.held).compare(x.options.delta_base_cache_limit) != .gt) return;
            if (i == keep or frame.dropped or frame.at == .thin) continue;
            w.held -= frame.bytes.len;
            x.gpa.free(frame.bytes);
            frame.bytes = &.{};
            frame.dropped = true;
        }
    }

    /// Give the frame at `index` its bytes again if they were let go: from
    /// the nearest frame below it that still has its own, a delta applied
    /// at each step, or from the pack for a whole object at the bottom.
    /// Each step's base is let go behind it while over the limit.
    fn rebuild(w: *Worker, index: usize) Error!void {
        const x = w.x;
        const frames = w.stack.items;
        if (!frames[index].dropped) return;
        var from = index;
        while (from > 0 and frames[from].dropped) from -= 1;
        if (frames[from].dropped) {
            // A whole object, read from the pack again.
            frames[from].bytes = try w.load(frames[from].at.entry);
            frames[from].dropped = false;
            w.held += frames[from].bytes.len;
        }
        var k = from;
        while (k < index) : (k += 1) {
            const patch = try w.load(frames[k + 1].at.entry);
            defer x.gpa.free(patch);
            const bytes = delta.apply(x.gpa, frames[k].bytes, patch) catch |err| return x.fail(err, .{ .offset = (try x.entryOf(frames[k + 1].at.entry)).offset });
            frames[k + 1].bytes = bytes;
            frames[k + 1].dropped = false;
            w.held += bytes.len;
            w.prune(k + 1);
        }
    }
};

fn lowerBound(comptime T: type, items: []const T, key: anytype, before: fn (T, @TypeOf(key)) bool) usize {
    var lo: usize = 0;
    var hi: usize = items.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (before(items[mid], key)) lo = mid + 1 else hi = mid;
    }
    return lo;
}

/// The items `order` finds equal to `key`, of `items` sorted by it: both
/// ends by bisection, however many lie between them.
fn rangeOf(comptime T: type, items: []const T, key: anytype, comptime order: fn (T, @TypeOf(key)) std.math.Order) []const T {
    const Key = @TypeOf(key);
    const S = struct {
        fn before(item: T, k: Key) bool {
            return order(item, k) == .lt;
        }
        fn notAfter(item: T, k: Key) bool {
            return order(item, k) != .gt;
        }
    };
    const rest = items[lowerBound(T, items, key, S.before)..];
    return rest[0..lowerBound(T, rest, key, S.notAfter)];
}

fn encodeTypeAndSize(buf: *[16]u8, t: object.Type, size: u64) usize {
    const type_bits: u8 = switch (t) {
        .commit => 1,
        .tree => 2,
        .blob => 3,
        .tag => 4,
    };
    var value = size;
    var first: u8 = (type_bits << 4) | @as(u8, @truncate(value & 0x0f));
    value >>= 4;
    if (value != 0) first |= 0x80;
    buf[0] = first;
    var i: usize = 1;
    while (value != 0) {
        var byte: u8 = @truncate(value & 0x7f);
        value >>= 7;
        if (value != 0) byte |= 0x80;
        buf[i] = byte;
        i += 1;
    }
    return i;
}

const testing = std.testing;

test {
    _ = pack_input;
}

const testgit = @import("../testing/git.zig");
const testremote = @import("../testing/remote.zig");

/// One entry of a pack built by hand, for the shapes a real packer does not
/// write.
const TestEntry = union(enum) {
    whole: struct { t: object.Type, bytes: []const u8 },
    /// An object of `bytes` that states `size` in its header.
    stated: struct { t: object.Type, size: u64, bytes: []const u8 },
    ref_delta: struct { base: Oid, patch: []const u8 },
    /// A delta against the entry `back` places before this one.
    ofs_delta: struct { back: usize, patch: []const u8 },
};

/// A pack's bytes, header to trailer, from `entries`.
fn buildPack(gpa: Allocator, kind: Kind, entries: []const TestEntry) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var header: [12]u8 = undefined;
    @memcpy(header[0..4], "PACK");
    std.mem.writeInt(u32, header[4..8], 2, .big);
    std.mem.writeInt(u32, header[8..12], @intCast(entries.len), .big);
    try out.appendSlice(gpa, &header);
    const offsets = try gpa.alloc(usize, entries.len);
    defer gpa.free(offsets);
    var compressor = try pack.Deflater.init(gpa);
    defer compressor.deinit(gpa);
    for (entries, 0..) |entry, i| {
        offsets[i] = out.items.len;
        var head: [16]u8 = undefined;
        const payload = switch (entry) {
            .whole => |w| blk: {
                const n = encodeTypeAndSize(&head, w.t, w.bytes.len);
                try out.appendSlice(gpa, head[0..n]);
                break :blk w.bytes;
            },
            .stated => |s| blk: {
                const n = encodeTypeAndSize(&head, s.t, s.size);
                try out.appendSlice(gpa, head[0..n]);
                break :blk s.bytes;
            },
            .ref_delta => |r| blk: {
                const n = encodeTypeAndSize(&head, .blob, r.patch.len);
                head[0] = (head[0] & 0x8f) | (7 << 4);
                try out.appendSlice(gpa, head[0..n]);
                try out.appendSlice(gpa, r.base.raw());
                break :blk r.patch;
            },
            .ofs_delta => |o| blk: {
                const n = encodeTypeAndSize(&head, .blob, o.patch.len);
                head[0] = (head[0] & 0x8f) | (6 << 4);
                try out.appendSlice(gpa, head[0..n]);
                const back = offsets[i] - offsets[i - o.back];
                var buf: [16]u8 = undefined;
                var pos: usize = buf.len - 1;
                var value = back;
                buf[pos] = @intCast(value & 0x7f);
                while (value >> 7 != 0) {
                    value >>= 7;
                    value -= 1;
                    pos -= 1;
                    buf[pos] = 0x80 | @as(u8, @intCast(value & 0x7f));
                }
                try out.appendSlice(gpa, buf[pos..]);
                break :blk o.patch;
            },
        };
        var compressed: Io.Writer.Allocating = try .initCapacity(gpa, 256);
        defer compressed.deinit();
        try compressor.deflate(&compressed.writer, payload, .fast);
        try out.appendSlice(gpa, compressed.written());
    }
    var hasher: hash.Hasher = .init(kind);
    hasher.update(out.items);
    try out.appendSlice(gpa, hasher.final().raw());
    return out.toOwnedSlice(gpa);
}

/// A delta that copies the whole of a base of `base_len` bytes and then
/// inserts `suffix`.
fn appendDelta(gpa: Allocator, base_len: usize, suffix: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    for ([_]usize{ base_len, base_len + suffix.len }) |size| {
        var value = size;
        while (true) {
            var byte: u8 = @truncate(value & 0x7f);
            value >>= 7;
            if (value != 0) byte |= 0x80;
            try out.append(gpa, byte);
            if (value == 0) break;
        }
    }
    if (base_len != 0) {
        // One copy from offset zero, its size in as many of the three size
        // bytes as it needs.
        aegis.assert.invariant(base_len < 1 << 24, "one copy's size is at most three bytes");
        var op: u8 = 0x80 | 0x01;
        var size_bytes: [3]u8 = undefined;
        var n: usize = 0;
        for (0..3) |i| {
            const byte: u8 = @truncate(base_len >> @intCast(8 * i));
            if (byte == 0) continue;
            op |= @as(u8, 0x10) << @intCast(i);
            size_bytes[n] = byte;
            n += 1;
        }
        try out.append(gpa, op);
        try out.append(gpa, 0);
        try out.appendSlice(gpa, size_bytes[0..n]);
    }
    try out.append(gpa, @intCast(suffix.len));
    try out.appendSlice(gpa, suffix);
    return out.toOwnedSlice(gpa);
}

/// A repository with some history: files that change a little each
/// commit, so the packer finds deltas, a directory, and an annotated tag.
fn historyRepo(gpa: Allocator, io: Io, commits: usize) !testgit.Repo {
    var repo = try testgit.Repo.init(gpa, io, &.{});
    errdefer repo.deinit();
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(gpa);
    for (0..40) |line| try text.print(gpa, "line {d} of a file that is long enough to delta well\n", .{line});
    for (0..commits) |i| {
        try text.print(gpa, "change {d}\n", .{i});
        try repo.writeFile(io, "src/a.txt", text.items);
        try repo.writeFile(io, "docs/b.md", text.items[0 .. text.items.len / 2]);
        var name_buf: [32]u8 = undefined;
        try repo.writeFile(io, try std.mem.print(&name_buf, "files/{d}.txt", .{i}), "new\n");
        try repo.exec(io, &.{ "add", "-A" });
        var msg_buf: [32]u8 = undefined;
        try repo.exec(io, &.{ "commit", "-q", "-m", try std.mem.print(&msg_buf, "commit {d}", .{i}) });
    }
    try repo.exec(io, &.{ "tag", "-a", "v1", "-m", "version one" });
    return repo;
}

/// The one pack in a repository's `objects/pack`, as `pack-<name>` without
/// an extension. The result is the caller's.
fn onlyPack(gpa: Allocator, io: Io, pack_dir: Io.Dir) ![]u8 {
    var found: ?[]u8 = null;
    errdefer if (found) |f| gpa.free(f);
    var it = pack_dir.iterate();
    while (try it.next(io)) |entry| {
        if (!std.mem.endsWith(u8, entry.name, ".pack")) continue;
        if (found != null) return error.TestUnexpectedResult;
        found = try gpa.dupe(u8, entry.name[0 .. entry.name.len - 5]);
    }
    return found orelse error.TestUnexpectedResult;
}

/// `onlyPack`, in `buffer`.
fn onlyPackIn(io: Io, pack_dir: Io.Dir, buffer: *[4096]u8) ![]const u8 {
    var fixed: std.heap.FixedBufferAllocator = .init(buffer);
    return try onlyPack(fixed.allocator(), io, pack_dir);
}

fn countEntries(io: Io, dir: Io.Dir) !usize {
    var n: usize = 0;
    var it = dir.iterate();
    while (try it.next(io)) |_| n += 1;
    return n;
}

test "a pack git wrote is received, and its index is byte for byte the one git wrote, with one thread resolving its deltas or several" {
    const gpa = testing.allocator;
    const io = testing.io;
    for ([_][]const u8{ "true", "false", "true", "false" }, [_]u32{ 1, 1, 4, 4 }) |offsets, threads| {
        var source = try historyRepo(gpa, io, 8);
        defer source.deinit();
        // Offset deltas, then reference deltas.
        var setting_buf: [64]u8 = undefined;
        const setting = try std.mem.print(&setting_buf, "repack.useDeltaBaseOffset={s}", .{offsets});
        try source.exec(io, &.{ "-c", setting, "repack", "-a", "-d", "-f", "-q" });
        var source_git = try source.gitDir(io);
        defer source_git.close(io);
        var source_packs = try source_git.openDir(io, "objects/pack", .{ .iterate = true });
        defer source_packs.close(io);
        const base = try onlyPack(gpa, io, source_packs);
        defer gpa.free(base);
        const pack_name = try gpa.print("{s}.pack", .{base});
        defer gpa.free(pack_name);
        const idx_name = try gpa.print("{s}.idx", .{base});
        defer gpa.free(idx_name);
        const pack_bytes = try source_packs.readFileAlloc(io, pack_name, gpa, .unlimited);
        defer gpa.free(pack_bytes);
        const idx_bytes = try source_packs.readFileAlloc(io, idx_name, gpa, .unlimited);
        defer gpa.free(idx_bytes);

        var target = try testgit.Repo.init(gpa, io, &.{"--bare"});
        defer target.deinit();
        var repo = try odb_mod.Odb.open(gpa, io, target.dir, .sha1, .{});
        defer repo.deinit(io);
        var pack_dir = try target.dir.openDir(io, "objects/pack", .{ .iterate = true });
        defer pack_dir.close(io);

        var in: Io.Reader = .fixed(pack_bytes);
        const result = try receive(gpa, io, &repo, .{ .pack_dir = .of(pack_dir), .in = &in }, .{ .threads = threads });
        try testing.expect(result.deltas > 0);
        try expect.equal(@as(u32, 0), result.appended);

        const received = try pack_dir.readFileAlloc(io, idx_name, gpa, .unlimited);
        defer gpa.free(received);
        try expect.equalSlices(u8, idx_bytes, received);

        // git reads it: the pack verifies, and with the history's refs in
        // place a strict fsck finds everything connected and well formed.
        const verify_path = try gpa.print("objects/pack/{s}", .{idx_name});
        defer gpa.free(verify_path);
        try target.exec(io, &.{ "verify-pack", verify_path });
        const head = try source.line(io, &.{ "rev-parse", "HEAD" });
        defer gpa.free(head);
        try target.exec(io, &.{ "update-ref", "refs/heads/main", head });
        try target.exec(io, &.{ "fsck", "--strict", "--no-dangling" });
        // The database reads the new pack at once.
        const found = try repo.read(io, try Oid.parse(.sha1, head));
        repo.allocator().free(found.bytes);
    }

    // git chooses the shape of the fixture above. Four independent bases
    // with one delta each give this test control over the task count.
    var single: Io.Threaded = .init_single_threaded;
    const bases = [_][]const u8{ "base 0", "base 1", "base 2", "base 3" };
    const patch = try appendDelta(gpa, bases[0].len, "more\n");
    defer gpa.free(patch);
    for ([_]bool{ false, true }) |references| {
        var entries: [8]TestEntry = undefined;
        for (bases, 0..) |base_bytes, i| {
            entries[2 * i] = .{ .whole = .{ .t = .blob, .bytes = base_bytes } };
            entries[2 * i + 1] = if (references)
                .{ .ref_delta = .{ .base = hash.Hasher.object(.sha1, "blob", base_bytes), .patch = patch } }
            else
                .{ .ofs_delta = .{ .back = 1, .patch = patch } };
        }
        const bytes = try buildPack(gpa, .sha1, &entries);
        defer gpa.free(bytes);
        var serial_index: ?[]u8 = null;
        defer if (serial_index) |index| gpa.free(index);
        var serial_result: Result = undefined;
        for ([_]Io{ io, single.io() }, 0..) |each_io, executor| {
            for ([_]u32{ 1, 2, 4, 8 }) |threads| {
                var tmp = testing.tmpDir(.{ .iterate = true });
                defer tmp.cleanup();
                var repo = try emptyDatabase(gpa, io, tmp.dir);
                defer repo.deinit(io);
                var pack_dir = try tmp.dir.openDir(io, "objects/pack", .{ .iterate = true });
                defer pack_dir.close(io);
                var in: Io.Reader = .fixed(bytes);
                var tasks: io_mod.Tasks = .init(each_io, .{ .inline_groups = executor != 0 });
                const counted = tasks.io();
                const result = try receive(gpa, counted, &repo, .{ .pack_dir = .of(pack_dir), .in = &in }, .{ .threads = threads });
                // The caller resolves too, and there are only four roots.
                try tasks.state.expectSettled(0, @min(threads, 4) - 1);
                try expect.equal(@as(u32, 8), result.objects);
                try expect.equal(@as(u32, 4), result.deltas);
                try expect.equal(@as(u32, 0), result.appended);
                const base = try onlyPack(gpa, io, pack_dir);
                defer gpa.free(base);
                const idx_name = try gpa.print("{s}.idx", .{base});
                defer gpa.free(idx_name);
                const index = try pack_dir.readFileAlloc(io, idx_name, gpa, .unlimited);
                if (serial_index) |want| {
                    defer gpa.free(index);
                    try testing.expectEqualDeep(serial_result, result);
                    try expect.equalSlices(u8, want, index);
                } else {
                    serial_index = index;
                    serial_result = result;
                }
            }
        }
    }
}

test "a thin pack is completed from the database, and git indexes the result identically" {
    const gpa = testing.allocator;
    const io = testing.io;
    var source = try historyRepo(gpa, io, 6);
    defer source.deinit();
    const old = try source.line(io, &.{ "rev-parse", "HEAD~3" });
    defer gpa.free(old);
    const new = try source.line(io, &.{ "rev-parse", "HEAD" });
    defer gpa.free(new);

    var target = try testgit.Repo.init(gpa, io, &.{"--bare"});
    defer target.deinit();
    var repo = try odb_mod.Odb.open(gpa, io, target.dir, .sha1, .{});
    defer repo.deinit(io);
    var pack_dir = try target.dir.openDir(io, "objects/pack", .{ .iterate = true });
    defer pack_dir.close(io);

    // First what the target already has: everything up to `old`.
    const first_input = try gpa.print("{s}\n", .{old});
    defer gpa.free(first_input);
    const first = try testremote.gitInput(gpa, io, source.dir, &.{ "pack-objects", "--revs", "--stdout", "-q" }, first_input);
    defer gpa.free(first);
    var first_in: Io.Reader = .fixed(first);
    _ = try receive(gpa, io, &repo, .{ .pack_dir = .of(pack_dir), .in = &first_in }, .{});
    const packs_before = try countEntries(io, pack_dir);

    // Then a thin pack of what is new, its deltas against what is not in it.
    const thin_input = try gpa.print("{s}\n^{s}\n", .{ new, old });
    defer gpa.free(thin_input);
    const thin = try testremote.gitInput(gpa, io, source.dir, &.{ "pack-objects", "--revs", "--thin", "--stdout", "-q" }, thin_input);
    defer gpa.free(thin);

    // Refused whole when completing it is not allowed, and nothing is left.
    var diagnostic: Diagnostic = .{};
    var refused_in: Io.Reader = .fixed(thin);
    try expect.failure(error.DeltaBaseMissing, receive(gpa, io, &repo, .{ .pack_dir = .of(pack_dir), .in = &refused_in }, .{
        .fix_thin = false,
        .diagnostics = &diagnostic,
    }));
    try testing.expect(diagnostic.oid != null);
    try expect.equal(packs_before, try countEntries(io, pack_dir));

    var thin_in: Io.Reader = .fixed(thin);
    const result = try receive(gpa, io, &repo, .{ .pack_dir = .of(pack_dir), .in = &thin_in }, .{});
    try testing.expect(result.appended > 0);

    var hex: [hash.max_hex_len]u8 = undefined;
    const pack_path = try gpa.print("objects/pack/pack-{s}.pack", .{result.name.?.hex(&hex)});
    defer gpa.free(pack_path);
    const idx_path = try gpa.print("objects/pack/pack-{s}.idx", .{result.name.?.hex(&hex)});
    defer gpa.free(idx_path);
    try target.exec(io, &.{ "index-pack", "--rev-index", "-o", "check.idx", pack_path });
    const ours = try target.readFile(io, idx_path);
    defer gpa.free(ours);
    const theirs = try target.readFile(io, "check.idx");
    defer gpa.free(theirs);
    try expect.equalSlices(u8, theirs, ours);
    // And the reverse index beside it, as git's index-pack writes it.
    const rev_path = try gpa.print("objects/pack/pack-{s}.rev", .{result.name.?.hex(&hex)});
    defer gpa.free(rev_path);
    const our_rev = try target.readFile(io, rev_path);
    defer gpa.free(our_rev);
    const their_rev = try target.readFile(io, "check.rev");
    defer gpa.free(their_rev);
    try expect.equalSlices(u8, their_rev, our_rev);
    try target.exec(io, &.{ "verify-pack", idx_path });
    try target.exec(io, &.{ "update-ref", "refs/heads/main", new });
    try target.exec(io, &.{ "fsck", "--strict", "--no-dangling" });
}

test "a thin pack's bases a partial clone does not hold are asked of its promisor remote, all at once" {
    // A promisor remote that has every blob it is asked for.
    const Promisor = struct {
        repo: *odb_mod.Odb,
        blobs: []const []const u8,
        requests: u32 = 0,
        asked: usize = 0,
        interface: odb_mod.Odb.Lazy = .{ .vtable = &.{ .fetch = fetch } },

        fn fetch(lazy: *odb_mod.Odb.Lazy, io: Io, oids: []const Oid) odb_mod.Odb.Lazy.FetchError!void {
            const p: *@This() = @fieldParentPtr("interface", lazy);
            p.requests += 1;
            p.asked += oids.len;
            for (oids) |oid| {
                for (p.blobs) |blob| {
                    if (!hash.Hasher.object(.sha1, "blob", blob).eql(oid)) continue;
                    _ = p.repo.write(io, .blob, blob) catch return error.PromisorFetchFailed;
                    break;
                } else return error.PromisorFetchFailed;
            }
        }
    };
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const olds = [_][]const u8{ "the first file as it was\n", "the second file as it was\n", "a third, which is here\n" };
    var entries: [olds.len]TestEntry = undefined;
    for (olds, &entries) |old, *entry| entry.* = .{ .ref_delta = .{ .base = hash.Hasher.object(.sha1, "blob", old), .patch = try appendDelta(arena, old.len, "and more\n") } };
    const thin = try buildPack(arena, .sha1, &entries);

    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var repo = try emptyDatabase(gpa, io, tmp.dir);
    defer repo.deinit(io);
    _ = try repo.write(io, .blob, olds[2]);
    var pack_dir = try tmp.dir.openDir(io, "objects/pack", .{ .iterate = true });
    defer pack_dir.close(io);

    // One that cannot give them all: the pack is refused.
    var short: Promisor = .{ .repo = &repo, .blobs = olds[1..2] };
    repo.lazy = &short.interface;
    var refused_in: Io.Reader = .fixed(thin);
    try expect.failure(error.PromisorFetchFailed, receive(gpa, io, &repo, .{ .pack_dir = .of(pack_dir), .in = &refused_in }, .{}));
    try expect.equal(@as(u32, 1), short.requests);
    try expect.equal(@as(usize, 0), try countEntries(io, pack_dir));

    var full: Promisor = .{ .repo = &repo, .blobs = &olds };
    const already = try repo.exists(io, hash.Hasher.object(.sha1, "blob", olds[1]));
    repo.lazy = &full.interface;
    var in: Io.Reader = .fixed(thin);
    var result = try receive(gpa, io, &repo, .{ .pack_dir = .of(pack_dir), .in = &in }, .{});
    defer result.deinit(io);
    repo.lazy = null;
    try expect.equal(@as(u32, 1), full.requests);
    try expect.equal(@as(usize, if (already) 1 else 2), full.asked);
    try expect.equal(@as(u32, olds.len), result.appended);
    for (olds) |old| {
        const new = try std.mem.concat(arena, u8, &.{ old, "and more\n" });
        const read = try repo.read(io, hash.Hasher.object(.sha1, "blob", new));
        defer gpa.free(read.bytes);
        try testing.expectEqualStrings(new, read.bytes);
    }
}

test "a malformed tree is refused by name, and nothing is kept" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var repo = try emptyDatabase(gpa, io, tmp.dir);
    defer repo.deinit(io);
    var pack_dir = try tmp.dir.openDir(io, "objects/pack", .{ .iterate = true });
    defer pack_dir.close(io);

    const blob_oid = hash.Hasher.object(.sha1, "blob", "x\n");
    var tree: std.ArrayList(u8) = .empty;
    defer tree.deinit(gpa);
    for ([_][]const u8{ "b", "a" }) |name| {
        try tree.print(gpa, "100644 {s}\x00", .{name});
        try tree.appendSlice(gpa, blob_oid.raw());
    }
    const bytes = try buildPack(gpa, .sha1, &.{
        .{ .whole = .{ .t = .blob, .bytes = "x\n" } },
        .{ .whole = .{ .t = .tree, .bytes = tree.items } },
    });
    defer gpa.free(bytes);
    var diagnostic: Diagnostic = .{};
    var in: Io.Reader = .fixed(bytes);
    try expect.failure(error.MalformedTree, receive(gpa, io, &repo, .{ .pack_dir = .of(pack_dir), .in = &in }, .{ .diagnostics = &diagnostic }));
    try expect.equal(fsck.Problem.tree_not_sorted, diagnostic.problem.?);
    try testing.expect(diagnostic.oid.?.eql(hash.Hasher.object(.sha1, "tree", tree.items)));
    try expect.equal(@as(usize, 0), try countEntries(io, pack_dir));

    // Asked not to check, the same pack is kept.
    var unchecked: Io.Reader = .fixed(bytes);
    const kept = try receive(gpa, io, &repo, .{ .pack_dir = .of(pack_dir), .in = &unchecked }, .{ .fsck = null });
    try expect.equal(@as(u32, 2), kept.objects);
}

test "a pack is refused where git's index-pack --fsck-objects refuses it, at the levels it is given" {
    const gpa = testing.allocator;
    const io = testing.io;
    // `.gitattributes` is checked from 2.40 on.
    var git = try testgit.Repo.init(gpa, io, &.{"--bare"});
    defer git.deinit();

    const zero_hex = &@as([40]u8, @splat('0'));
    const ident = "A <a@example.com> 1700000000 +0000";
    const blob_oid = hash.Hasher.object(.sha1, "blob", "x\n");
    const modules_base = "[submodule \"a\"]\n\tpath = a\n";
    const modules_text = modules_base ++ "\turl = -u/x\n";
    const modules_oid = hash.Hasher.object(.sha1, "blob", modules_text);
    const modules_delta = try appendDelta(gpa, modules_base.len, "\turl = -u/x\n");
    defer gpa.free(modules_delta);
    const attributes_text = @as([2100]u8, @splat('a')) ++ " text\n";
    const attributes_oid = hash.Hasher.object(.sha1, "blob", attributes_text);

    var padded: std.ArrayList(u8) = .empty;
    defer padded.deinit(gpa);
    try padded.appendSlice(gpa, "0100644 a\x00");
    try padded.appendSlice(gpa, blob_oid.raw());
    var with_modules: std.ArrayList(u8) = .empty;
    defer with_modules.deinit(gpa);
    try with_modules.appendSlice(gpa, "100644 .gitmodules\x00");
    try with_modules.appendSlice(gpa, modules_oid.raw());
    var with_attributes: std.ArrayList(u8) = .empty;
    defer with_attributes.deinit(gpa);
    try with_attributes.appendSlice(gpa, "100644 .gitattributes\x00");
    try with_attributes.appendSlice(gpa, attributes_oid.raw());

    const Case = struct { entries: []const TestEntry, levels: []const u8, problem: ?fsck.Problem };
    const bad_tz: TestEntry = .{ .whole = .{ .t = .commit, .bytes = "tree " ++ zero_hex ++ "\nauthor " ++ ident ++ "\ncommitter A <a@example.com> 1 +00\n\nm\n" } };
    const unparsable: TestEntry = .{ .whole = .{ .t = .commit, .bytes = "tree 123\nauthor " ++ ident ++ "\ncommitter " ++ ident ++ "\n\nm\n" } };
    const no_tagger: TestEntry = .{ .whole = .{ .t = .tag, .bytes = "object " ++ zero_hex ++ "\ntype commit\ntag v1\n\nold\n" } };
    const blob: TestEntry = .{ .whole = .{ .t = .blob, .bytes = "x\n" } };
    const modules_entries = [_]TestEntry{
        .{ .whole = .{ .t = .blob, .bytes = modules_base } },
        .{ .ofs_delta = .{ .back = 1, .patch = modules_delta } },
        .{ .whole = .{ .t = .tree, .bytes = with_modules.items } },
    };
    const attributes_entries = [_]TestEntry{
        .{ .whole = .{ .t = .tree, .bytes = with_attributes.items } },
        .{ .whole = .{ .t = .blob, .bytes = attributes_text } },
    };
    const padded_entries = [_]TestEntry{ blob, .{ .whole = .{ .t = .tree, .bytes = padded.items } } };
    const cases = [_]Case{
        .{ .entries = &padded_entries, .levels = "", .problem = .zero_padded_filemode },
        .{ .entries = &padded_entries, .levels = "zeroPaddedFilemode=ignore", .problem = null },
        .{ .entries = &.{bad_tz}, .levels = "", .problem = .bad_timezone },
        .{ .entries = &.{bad_tz}, .levels = "badTimezone=warn", .problem = null },
        // git's parser refuses it before any level is looked at.
        .{ .entries = &.{unparsable}, .levels = "badTreeSha1=ignore", .problem = null },
        .{ .entries = &.{no_tagger}, .levels = "", .problem = null },
        .{ .entries = &.{no_tagger}, .levels = "missingTaggerEntry=error", .problem = .missing_tagger_entry },
        .{ .entries = &modules_entries, .levels = "", .problem = .gitmodules_url },
        .{ .entries = &modules_entries, .levels = "gitmodulesUrl=warn", .problem = null },
        .{ .entries = &attributes_entries, .levels = "", .problem = .gitattributes_line_length },
    };
    for (cases, 0..) |case, n| {
        const bytes = try buildPack(gpa, .sha1, case.entries);
        defer gpa.free(bytes);

        var name_buf: [32]u8 = undefined;
        const name = try std.mem.print(&name_buf, "case{d}.pack", .{n});
        try git.writeFile(io, name, bytes);
        var arg_buf: [128]u8 = undefined;
        const arg = if (case.levels.len == 0) "--fsck-objects" else try std.mem.print(&arg_buf, "--fsck-objects={s}", .{case.levels});
        var said = try git.capture(io, &.{ "index-pack", arg, name });
        defer said.deinit(gpa);
        const git_refused = said.code != 0;

        var tmp = testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        var repo = try emptyDatabase(gpa, io, tmp.dir);
        defer repo.deinit(io);
        var pack_dir = try tmp.dir.openDir(io, "objects/pack", .{ .iterate = true });
        defer pack_dir.close(io);
        var rules: fsck.Rules = .{ .strict = true };
        defer rules.deinit(gpa);
        var levels = std.mem.tokenizeScalar(u8, case.levels, ',');
        while (levels.next()) |pair| {
            const eq = std.mem.findScalar(u8, pair, '=').?;
            const lowered = try std.ascii.allocLowerString(gpa, pair[0..eq]);
            defer gpa.free(lowered);
            try rules.set(lowered, pair[eq + 1 ..]);
        }
        var diagnostic: Diagnostic = .{};
        var in: Io.Reader = .fixed(bytes);
        const refused = if (receive(gpa, io, &repo, .{ .pack_dir = .of(pack_dir), .in = &in }, .{ .fsck = &rules, .diagnostics = &diagnostic })) |_| false else |err| switch (err) {
            error.MalformedCommit, error.MalformedTree, error.MalformedTag, error.MalformedBlob => true,
            else => return err,
        };
        if (refused != git_refused) {
            std.debug.print("case {d}: relic refused {}, git refused {} ({s})\n", .{ n, refused, git_refused, said.stderr });
            return error.TestUnexpectedResult;
        }
        if (case.problem) |problem| {
            try expect.equal(problem, diagnostic.problem.?);
            try testing.expect(std.mem.find(u8, said.stderr, problem.id()) != null);
        }
        if (refused) try expect.equal(@as(usize, 0), try countEntries(io, pack_dir));
    }
}

test "a .gitmodules a tree names and nobody has is refused unless promised" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var repo = try emptyDatabase(gpa, io, tmp.dir);
    defer repo.deinit(io);
    var pack_dir = try tmp.dir.openDir(io, "objects/pack", .{ .iterate = true });
    defer pack_dir.close(io);

    var tree: std.ArrayList(u8) = .empty;
    defer tree.deinit(gpa);
    try tree.appendSlice(gpa, "100644 .gitmodules\x00");
    try tree.appendSlice(gpa, hash.Hasher.object(.sha1, "blob", "absent\n").raw());
    const bytes = try buildPack(gpa, .sha1, &.{.{ .whole = .{ .t = .tree, .bytes = tree.items } }});
    defer gpa.free(bytes);
    const strict: fsck.Rules = .{ .strict = true };
    var diagnostic: Diagnostic = .{};
    var in: Io.Reader = .fixed(bytes);
    try expect.failure(error.MalformedBlob, receive(gpa, io, &repo, .{ .pack_dir = .of(pack_dir), .in = &in }, .{ .fsck = &strict, .diagnostics = &diagnostic }));
    try expect.equal(fsck.Problem.gitmodules_missing, diagnostic.problem.?);
    var promised: Io.Reader = .fixed(bytes);
    var warnings: warning.Warnings = .init(gpa);
    defer warnings.deinit();
    _ = try receive(gpa, io, &repo, .{ .pack_dir = .of(pack_dir), .in = &promised }, .{ .fsck = &strict, .promised = true, .warnings = &warnings });
    try expect.equal(@as(usize, 0), warnings.items.items.len);
}

test "a pack ends itself in a stream that goes on: nothing past its trailer is asked for, and what follows is left in the reader" {
    const gpa = testing.allocator;
    const io = testing.io;
    const patch = try appendDelta(gpa, 4, "more\n");
    defer gpa.free(patch);
    const good = try buildPack(gpa, .sha1, &.{
        .{ .whole = .{ .t = .blob, .bytes = "base" } },
        .{ .ofs_delta = .{ .back = 1, .patch = patch } },
    });
    defer gpa.free(good);
    const flipped = try gpa.dupe(u8, good);
    defer gpa.free(flipped);
    flipped[good.len - 1] ^= 1;
    // A pipe whose other side waits for an answer once the pack is sent: a
    // read past what it sent would never come back, and here it fails.
    const Open = struct {
        rest: []const u8,
        /// The most one read gives.
        most: usize,
        interface: Io.Reader,

        fn init(sent: []const u8, most: usize, buffer: []u8) @This() {
            return .{ .rest = sent, .most = most, .interface = .{ .vtable = &.{ .stream = stream }, .buffer = buffer, .seek = 0, .end = 0 } };
        }

        fn stream(r: *Io.Reader, w: *Io.Writer, limit: Io.Limit) Io.Reader.StreamError!usize {
            const o: *@This() = @alignCast(@fieldParentPtr("interface", r)); // the reader is an Open's interface
            if (o.rest.len == 0) return error.ReadFailed;
            const dest = limit.slice(try w.writableSliceGreedy(1));
            const n = @min(dest.len, o.rest.len, o.most);
            @memcpy(dest[0..n], o.rest[0..n]);
            w.advance(n);
            o.rest = o.rest[n..];
            return n;
        }
    };
    const next = "what the caller reads next";
    const followed = try std.mem.concat(gpa, u8, &.{ good, next });
    defer gpa.free(followed);
    for ([_][]const u8{ good, followed }) |sent| {
        for ([_]usize{ 1, 7, 4096 }) |most| {
            for ([_]usize{ 64, 4096 }) |buffer_len| {
                var tmp = testing.tmpDir(.{ .iterate = true });
                defer tmp.cleanup();
                var repo = try emptyDatabase(gpa, io, tmp.dir);
                defer repo.deinit(io);
                var pack_dir = try tmp.dir.openDir(io, "objects/pack", .{ .iterate = true });
                defer pack_dir.close(io);
                var buffer: [4096]u8 = undefined;
                var in: Open = .init(sent, most, buffer[0..buffer_len]);
                const result = try receive(gpa, io, &repo, .{ .pack_dir = .of(pack_dir), .in = &in.interface }, .{ .stream = .leading });
                try expect.equal(@as(u32, 2), result.objects);
                const left = try std.mem.concat(gpa, u8, &.{ in.interface.buffered(), in.rest });
                defer gpa.free(left);
                try testing.expectEqualStrings(sent[good.len..], left);

                // What is kept is the pack alone, as git reads it.
                var p = try pack.Pack.open(gpa, io, pack_dir, .{ .base = try onlyPackIn(io, pack_dir, &buffer), .kind = .sha1 }, .{});
                defer p.deinit(io);
                try expect.equal(@as(u64, good.len), p.size);
                try expect.equal(@as(u32, 2), (try p.verify(io, .{})).objects);
            }
        }
    }

    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var repo = try emptyDatabase(gpa, io, tmp.dir);
    defer repo.deinit(io);
    var pack_dir = try tmp.dir.openDir(io, "objects/pack", .{ .iterate = true });
    defer pack_dir.close(io);
    var buffer: [64]u8 = undefined;
    // Damage is answered as soon as it is met, with nothing more waited for.
    var damaged: Open = .init(flipped, 4096, &buffer);
    try expect.failure(error.PackChecksumMismatch, receive(gpa, io, &repo, .{ .pack_dir = .of(pack_dir), .in = &damaged.interface }, .{ .stream = .leading }));
    // A stream that is the pack and nothing else has nothing after it.
    var junk: Io.Reader = .fixed(followed);
    try expect.failure(error.PackChecksumMismatch, receive(gpa, io, &repo, .{ .pack_dir = .of(pack_dir), .in = &junk }, .{}));
    try expect.equal(@as(usize, 0), try countEntries(io, pack_dir));
}

test "receiving a pack reads none of it back to check its entries, however many they are" {
    const gpa = testing.allocator;
    const io = testing.io;
    const faults = try shakedown.FaultIo.init(gpa, io, .{ .track_paths = false });
    defer faults.deinit();
    const counted = faults.io();
    var reads: [2]u64 = undefined;
    for ([_]usize{ 8, 64 }, &reads) |count, *n| {
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const entries = try arena.alloc(TestEntry, count);
        for (entries, 0..) |*entry, i| entry.* = .{ .whole = .{ .t = .blob, .bytes = try arena.print("blob {d}\n", .{i}) } };
        const bytes = try buildPack(arena, .sha1, entries);
        var tmp = testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        var repo = try emptyDatabase(gpa, io, tmp.dir);
        defer repo.deinit(io);
        var pack_dir = try tmp.dir.openDir(io, "objects/pack", .{ .iterate = true });
        defer pack_dir.close(io);
        var in: Io.Reader = .fixed(bytes);
        faults.reset();
        const result = try receive(gpa, counted, &repo, .{ .pack_dir = .of(pack_dir), .in = &in }, .{ .threads = 1 });
        n.* = faults.count(.fileReadPositional);
        try expect.equal(@as(u32, @intCast(count)), result.objects);
        // The checksums the index gives are the entries'.
        var p = try pack.Pack.open(gpa, io, pack_dir, .{ .base = try onlyPackIn(io, pack_dir, try arena.create([4096]u8)), .kind = .sha1 }, .{});
        defer p.deinit(io);
        try expect.equal(result.objects, (try p.verify(io, .{})).objects);
    }
    try expect.equal(reads[0], reads[1]);
}

test "the deltas on one base are found in a few steps however many they are, and each is resolved once" {
    const gpa = testing.allocator;
    const io = testing.io;
    const Counted = struct {
        base: u32,
        steps: *u32,
        fn order(item: OfsBase, key: @This()) std.math.Order {
            key.steps.* += 1;
            return std.math.order(item.base, key.base);
        }
    };
    var steps: [2]u32 = .{ 0, 0 };
    for ([_]usize{ 1_000, 16_000 }, &steps) |count, *n| {
        const items = try gpa.alloc(OfsBase, count + 2);
        defer gpa.free(items);
        for (items, 0..) |*item, i| item.* = .{ .child = @intCast(i), .base = if (i == 0) 1 else if (i <= count) 2 else 3 };
        const found = rangeOf(OfsBase, items, Counted{ .base = 2, .steps = n }, Counted.order);
        try expect.equalSlices(OfsBase, items[1 .. count + 1], found);
        try expect.equal(@as(usize, 0), rangeOf(OfsBase, items, Counted{ .base = 4, .steps = n }, Counted.order).len);
    }
    // Sixteen times the deltas: four more halvings for each end looked for.
    try testing.expect(steps[1] <= steps[0] + 4 * 4 + 4);

    // Half of them by offset and half by name, all on one base.
    const count = 600;
    const base = "base\n";
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var entries: [count + 1]TestEntry = undefined;
    entries[0] = .{ .whole = .{ .t = .blob, .bytes = base } };
    for (entries[1..], 1..) |*entry, i| {
        const patch = try appendDelta(arena, base.len, try arena.print("{d}\n", .{i}));
        entry.* = if (i % 2 == 0)
            .{ .ofs_delta = .{ .back = i, .patch = patch } }
        else
            .{ .ref_delta = .{ .base = hash.Hasher.object(.sha1, "blob", base), .patch = patch } };
    }
    const bytes = try buildPack(arena, .sha1, &entries);
    for ([_]u32{ 1, 4 }) |threads| {
        var tmp = testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        var repo = try emptyDatabase(gpa, io, tmp.dir);
        defer repo.deinit(io);
        var pack_dir = try tmp.dir.openDir(io, "objects/pack", .{ .iterate = true });
        defer pack_dir.close(io);
        var in: Io.Reader = .fixed(bytes);
        const result = try receive(gpa, io, &repo, .{ .pack_dir = .of(pack_dir), .in = &in }, .{ .threads = threads });
        try expect.equal(@as(u32, count + 1), result.objects);
        try expect.equal(@as(u32, count), result.deltas);
        for (1..count + 1) |i| try testing.expect(try repo.exists(io, hash.Hasher.object(.sha1, "blob", try arena.print("{s}{d}\n", .{ base, i }))));
    }
}

test "a pack that carries an object twice, whole and as a delta, is refused by name before the object is read back" {
    const gpa = testing.allocator;
    const io = testing.io;
    // An object whole and as a delta, and a tree that names it as its
    // `.gitmodules`.
    const base = "[submodule \"a\"]\n\tpath = a\n";
    const longer = base ++ "#";
    const base_oid = hash.Hasher.object(.sha1, "blob", base);
    const grow = try appendDelta(gpa, base.len, "#");
    defer gpa.free(grow);
    const shrink = [_]u8{ longer.len, base.len, 0x90, base.len };
    var tree: std.ArrayList(u8) = .empty;
    defer tree.deinit(gpa);
    try tree.appendSlice(gpa, "100644 .gitmodules\x00");
    try tree.appendSlice(gpa, base_oid.raw());
    const entries = [_]TestEntry{
        .{ .whole = .{ .t = .blob, .bytes = base } },
        .{ .ref_delta = .{ .base = base_oid, .patch = grow } },
        .{ .ref_delta = .{ .base = hash.Hasher.object(.sha1, "blob", longer), .patch = &shrink } },
        .{ .whole = .{ .t = .tree, .bytes = tree.items } },
    };
    // Read back for the tree's sake, and to compare with the one held.
    for ([_]usize{ 4, 3 }, [_]bool{ false, true }) |count, held| {
        const bytes = try buildPack(gpa, .sha1, entries[0..count]);
        defer gpa.free(bytes);
        var tmp = testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        var repo = try emptyDatabase(gpa, io, tmp.dir);
        defer repo.deinit(io);
        if (held) _ = try repo.write(io, .blob, base);
        var pack_dir = try tmp.dir.openDir(io, "objects/pack", .{ .iterate = true });
        defer pack_dir.close(io);
        var diagnostic: Diagnostic = .{};
        var in: Io.Reader = .fixed(bytes);
        try expect.failure(error.DuplicateObject, receive(gpa, io, &repo, .{ .pack_dir = .of(pack_dir), .in = &in }, .{ .diagnostics = &diagnostic }));
        try testing.expect(diagnostic.oid.?.eql(base_oid));
        try expect.equal(@as(usize, 0), try countEntries(io, pack_dir));
    }
}

test "a .gitmodules that is a reference delta is read back along the bases it was resolved against, a thin pack's among them" {
    const gpa = testing.allocator;
    const io = testing.io;
    const old = "[submodule \"a\"]\n\tpath = a\n";
    const middle = old ++ "# more\n";
    const more = try appendDelta(gpa, old.len, "# more\n");
    defer gpa.free(more);
    for ([_][]const u8{ "\turl = ../x\n", "\turl = -u/x\n" }, [_]bool{ true, false }) |url, good| {
        const patch = try appendDelta(gpa, middle.len, url);
        defer gpa.free(patch);
        const text = try std.mem.concat(gpa, u8, &.{ middle, url });
        defer gpa.free(text);
        var tree: std.ArrayList(u8) = .empty;
        defer tree.deinit(gpa);
        try tree.appendSlice(gpa, "100644 .gitmodules\x00");
        try tree.appendSlice(gpa, hash.Hasher.object(.sha1, "blob", text).raw());
        const bytes = try buildPack(gpa, .sha1, &.{
            .{ .ref_delta = .{ .base = hash.Hasher.object(.sha1, "blob", middle), .patch = patch } },
            .{ .ref_delta = .{ .base = hash.Hasher.object(.sha1, "blob", old), .patch = more } },
            .{ .whole = .{ .t = .tree, .bytes = tree.items } },
        });
        defer gpa.free(bytes);
        var tmp = testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        var repo = try emptyDatabase(gpa, io, tmp.dir);
        defer repo.deinit(io);
        _ = try repo.write(io, .blob, old);
        var pack_dir = try tmp.dir.openDir(io, "objects/pack", .{ .iterate = true });
        defer pack_dir.close(io);
        var diagnostic: Diagnostic = .{};
        var in: Io.Reader = .fixed(bytes);
        const received = receive(gpa, io, &repo, .{ .pack_dir = .of(pack_dir), .in = &in }, .{ .diagnostics = &diagnostic });
        if (good) {
            try expect.equal(@as(u32, 1), (try received).appended);
        } else {
            try expect.failure(error.MalformedBlob, received);
            try expect.equal(fsck.Problem.gitmodules_url, diagnostic.problem.?);
            try expect.equal(@as(usize, 0), try countEntries(io, pack_dir));
        }
    }
}

test "a pack received where its index was left without it is put in place, and one that is whole is kept" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const patch = try appendDelta(gpa, 4, "more\n");
    defer gpa.free(patch);
    const bytes = try buildPack(gpa, .sha1, &.{
        .{ .whole = .{ .t = .blob, .bytes = "base" } },
        .{ .ofs_delta = .{ .back = 1, .patch = patch } },
    });
    defer gpa.free(bytes);
    const oid = hash.Hasher.object(.sha1, "blob", "basemore\n");
    var name: ?Oid = null;
    // Received, received over its orphan index, and received again whole.
    try tmp.dir.createDirPath(io, "objects/pack");
    var pack_dir = try tmp.dir.openDir(io, "objects/pack", .{ .iterate = true });
    defer pack_dir.close(io);
    for ([_]bool{ false, true, false }) |orphan| {
        if (orphan) {
            var buf: PackFileName = undefined;
            var hex: [hash.max_hex_len]u8 = undefined;
            try fs.deleteFile(io, pack_dir, packFileName(&buf, name.?.hex(&hex), "pack"));
        }
        var repo = try emptyDatabase(gpa, io, tmp.dir);
        defer repo.deinit(io);
        if (orphan) try testing.expect(!try repo.exists(io, oid));
        var in: Io.Reader = .fixed(bytes);
        const result = try receive(gpa, io, &repo, .{ .pack_dir = .of(pack_dir), .in = &in }, .{ .reverse_index = false });
        name = result.name;
        const read = try repo.read(io, oid);
        defer gpa.free(read.bytes);
        try testing.expectEqualStrings("basemore\n", read.bytes);
        // The pack and its index, and nothing temporary.
        try expect.equal(@as(usize, 2), try countEntries(io, pack_dir));
    }
}

test "a thin pack's delta on an object it carries as a delta is on that one, in either order and whichever name sorts first" {
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_]std.math.Order{ .lt, .gt }) |order| {
        // The database's object and the first delta's, named in that order.
        const old, const middle = for (0..256) |i| {
            const old = try arena.print("base {d}\n", .{i});
            const middle = try std.mem.concat(arena, u8, &.{ old, "more\n" });
            if (hash.Hasher.object(.sha1, "blob", middle).order(hash.Hasher.object(.sha1, "blob", old)) == order) break .{ old, middle };
        } else return error.TestUnexpectedResult;
        const new = try std.mem.concat(arena, u8, &.{ middle, "yet more\n" });
        const first: TestEntry = .{ .ref_delta = .{ .base = hash.Hasher.object(.sha1, "blob", old), .patch = try appendDelta(arena, old.len, "more\n") } };
        const second: TestEntry = .{ .ref_delta = .{ .base = hash.Hasher.object(.sha1, "blob", middle), .patch = try appendDelta(arena, middle.len, "yet more\n") } };
        for ([_][2]TestEntry{ .{ first, second }, .{ second, first } }) |entries| {
            for ([_]u32{ 2, 1 }) |most| {
                var tmp = testing.tmpDir(.{ .iterate = true });
                defer tmp.cleanup();
                var repo = try emptyDatabase(gpa, io, tmp.dir);
                defer repo.deinit(io);
                _ = try repo.write(io, .blob, old);
                _ = try repo.write(io, .blob, middle);
                var pack_dir = try tmp.dir.openDir(io, "objects/pack", .{ .iterate = true });
                defer pack_dir.close(io);
                var in: Io.Reader = .fixed(try buildPack(arena, .sha1, &entries));
                const received = receive(gpa, io, &repo, .{ .pack_dir = .of(pack_dir), .in = &in }, .{ .max_delta_depth = most });
                // The second object is two deltas from a whole one.
                if (most == 1) {
                    try expect.failure(error.DeltaChainTooDeep, received);
                    try expect.equal(@as(usize, 0), try countEntries(io, pack_dir));
                    continue;
                }
                const result = try received;
                try expect.equal(@as(u32, 1), result.appended);
                try expect.equal(@as(u32, 3), result.objects);
                var p = try pack.Pack.open(gpa, io, pack_dir, .{ .base = try onlyPack(arena, io, pack_dir), .kind = .sha1 }, .{});
                defer p.deinit(io);
                try expect.equal(@as(u32, 3), (try p.verify(io, .{})).objects);
                const read = try repo.read(io, hash.Hasher.object(.sha1, "blob", new));
                defer gpa.free(read.bytes);
                try testing.expectEqualStrings(new, read.bytes);
            }
        }
    }
}

test "a damaged stream is a named error and leaves nothing behind" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var repo = try emptyDatabase(gpa, io, tmp.dir);
    defer repo.deinit(io);
    var pack_dir = try tmp.dir.openDir(io, "objects/pack", .{ .iterate = true });
    defer pack_dir.close(io);

    const patch = try appendDelta(gpa, 4, "more\n");
    defer gpa.free(patch);
    const good = try buildPack(gpa, .sha1, &.{
        .{ .whole = .{ .t = .blob, .bytes = "base" } },
        .{ .ofs_delta = .{ .back = 1, .patch = patch } },
    });
    defer gpa.free(good);

    const Case = struct { bytes: []const u8, err: Error };
    const flipped = try gpa.dupe(u8, good);
    defer gpa.free(flipped);
    flipped[20] ^= 0x40;
    const not_pack = try gpa.dupe(u8, good);
    defer gpa.free(not_pack);
    not_pack[0] = 'Q';
    const missing_base = try buildPack(gpa, .sha1, &.{
        .{ .ref_delta = .{ .base = hash.Hasher.object(.sha1, "blob", "nowhere"), .patch = patch } },
    });
    defer gpa.free(missing_base);
    const cases = [_]Case{
        .{ .bytes = good[0 .. good.len - 7], .err = error.PackChecksumMismatch },
        .{ .bytes = good[0..10], .err = error.TruncatedPack },
        .{ .bytes = flipped, .err = error.PackChecksumMismatch },
        .{ .bytes = not_pack, .err = error.NotAPack },
        .{ .bytes = missing_base, .err = error.DeltaBaseMissing },
    };
    for (cases) |case| {
        var in: Io.Reader = .fixed(case.bytes);
        try expect.failure(case.err, receive(gpa, io, &repo, .{ .pack_dir = .of(pack_dir), .in = &in }, .{}));
        try expect.equal(@as(usize, 0), try countEntries(io, pack_dir));
    }

    var in: Io.Reader = .fixed(good);
    const result = try receive(gpa, io, &repo, .{ .pack_dir = .of(pack_dir), .in = &in }, .{});
    try expect.equal(@as(u32, 2), result.objects);
    const found = try repo.read(io, hash.Hasher.object(.sha1, "blob", "basemore\n"));
    defer repo.allocator().free(found.bytes);
    try testing.expectEqualStrings("basemore\n", found.bytes);
}

/// An allocator that remembers the most it ever held at once.
const Peak = struct {
    child: Allocator,
    held: usize = 0,
    most: usize = 0,
    /// All it ever gave out.
    total: usize = 0,

    fn allocator(p: *Peak) Allocator {
        return .{ .ptr = p, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    fn note(p: *Peak, grown: usize, shrunk: usize) void {
        p.held = p.held + grown - shrunk;
        p.total += grown -| shrunk;
        p.most = @max(p.most, p.held);
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret: usize) ?[*]u8 {
        const p: *Peak = @ptrCast(@alignCast(ctx)); // std.mem.Allocator erases its context; only `allocator` hands this Peak out
        const out = p.child.rawAlloc(len, alignment, ret) orelse return null;
        p.note(len, 0);
        return out;
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, len: usize, ret: usize) bool {
        const p: *Peak = @ptrCast(@alignCast(ctx)); // std.mem.Allocator erases its context; only `allocator` hands this Peak out
        if (!p.child.rawResize(memory, alignment, len, ret)) return false;
        p.note(len, memory.len);
        return true;
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, len: usize, ret: usize) ?[*]u8 {
        const p: *Peak = @ptrCast(@alignCast(ctx)); // std.mem.Allocator erases its context; only `allocator` hands this Peak out
        const out = p.child.rawRemap(memory, alignment, len, ret) orelse return null;
        p.note(len, memory.len);
        return out;
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret: usize) void {
        const p: *Peak = @ptrCast(@alignCast(ctx)); // std.mem.Allocator erases its context; only `allocator` hands this Peak out
        p.child.rawFree(memory, alignment, ret);
        p.note(0, memory.len);
    }
};

test "a commit, a tree or a tag takes memory as its bytes arrive, not by the size it states" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var repo = try emptyDatabase(gpa, io, tmp.dir);
    defer repo.deinit(io);
    var pack_dir = try tmp.dir.openDir(io, "objects/pack", .{ .iterate = true });
    defer pack_dir.close(io);
    for ([_]object.Type{ .commit, .tree, .tag }) |t| {
        const bytes = try buildPack(gpa, .sha1, &.{.{ .stated = .{ .t = t, .size = 1 << 30, .bytes = "short" } }});
        defer gpa.free(bytes);
        var in: Io.Reader = .fixed(bytes);
        var peak: Peak = .{ .child = gpa };
        try expect.failure(error.PackEntrySizeMismatch, receive(peak.allocator(), io, &repo, .{ .pack_dir = .of(pack_dir), .in = &in }, .{ .threads = 1 }));
        try testing.expect(peak.most < 2 * claimed.first_room);
        try expect.equal(@as(usize, 0), try countEntries(io, pack_dir));
    }

    // One that is as long as it says, past the room taken for the first of it.
    const head = "object " ++ @as([40]u8, @splat('0')) ++ "\ntype commit\ntag v1\ntagger A <a@example.com> 1 +0000\n\n";
    const tag = try gpa.alloc(u8, 2 * claimed.first_room + 7);
    defer gpa.free(tag);
    for (tag, 0..) |*b, i| b.* = 'a' + @as(u8, @truncate((i >> 12) % 26));
    @memcpy(tag[0..head.len], head);
    const bytes = try buildPack(gpa, .sha1, &.{.{ .whole = .{ .t = .tag, .bytes = tag } }});
    defer gpa.free(bytes);
    var in: Io.Reader = .fixed(bytes);
    const result = try receive(gpa, io, &repo, .{ .pack_dir = .of(pack_dir), .in = &in }, .{ .threads = 1 });
    try expect.equal(@as(u32, 1), result.objects);
    const read = try repo.read(io, hash.Hasher.object(.sha1, "tag", tag));
    defer gpa.free(read.bytes);
    try testing.expect(std.mem.eql(u8, tag, read.bytes));
}

test "a chain of large bases resolves within the base budget, rebuilding the ones let go" {
    // Four times the chain, and no more held at once: the bases past the
    // budget are let go, where every one was held to the end of its chain.
    const short = try receiveChain(10, 0);
    const long = try receiveChain(40, 1);
    try testing.expect(long < short + 2 * 64 * 1024);
}

test "a pack whose objects are all held is compared with them a delta at a time, whatever the depth of its chains" {
    // Four times the chain: about four times the bytes, where rebuilding
    // each object from its chain's start would be sixteen times.
    const short = try receiveHeldChain(10);
    const long = try receiveHeldChain(40);
    try testing.expect(long < 5 * short);
}

/// Receive a 64 KiB base and a chain of `chain` deltas each a byte longer
/// into a database that holds them all, and say how many bytes the receive
/// allocated in all.
fn receiveHeldChain(chain: usize) !usize {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var repo = try emptyDatabase(gpa, io, tmp.dir);
    defer repo.deinit(io);
    var pack_dir = try tmp.dir.openDir(io, "objects/pack", .{ .iterate = true });
    defer pack_dir.close(io);
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const base = try arena.alloc(u8, 64 * 1024);
    for (base, 0..) |*b, i| b.* = @truncate(i *% 7);
    const entries = try arena.alloc(TestEntry, chain + 1);
    entries[0] = .{ .whole = .{ .t = .blob, .bytes = base } };
    for (entries[1..], 0..) |*entry, i| entry.* = .{ .ofs_delta = .{ .back = 1, .patch = try appendDelta(arena, base.len + i, "x") } };
    const bytes = try buildPack(arena, .sha1, entries);
    var first: Io.Reader = .fixed(bytes);
    _ = try receive(gpa, io, &repo, .{ .pack_dir = .of(pack_dir), .in = &first }, .{ .threads = 1 });
    var again: Io.Reader = .fixed(bytes);
    var peak: Peak = .{ .child = gpa };
    const result = try receive(peak.allocator(), io, &repo, .{ .pack_dir = .of(pack_dir), .in = &again }, .{ .threads = 1 });
    try expect.equal(@as(u32, @intCast(chain + 1)), result.objects);
    return peak.total;
}

/// Receive a 64 KiB base and a chain of `chain` deltas each a byte longer,
/// with a second child hanging from the first delta, under a budget of
/// 100 KiB; check what it holds, and say the most the receive held at once.
/// Walking back to the second child needs a base the budget let go.
fn receiveChain(chain: usize, seed: u8) !usize {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var repo = try emptyDatabase(gpa, io, tmp.dir);
    defer repo.deinit(io);
    var pack_dir = try tmp.dir.openDir(io, "objects/pack", .{ .iterate = true });
    defer pack_dir.close(io);

    const base_len = 64 * 1024;
    const base = try gpa.alloc(u8, base_len);
    defer gpa.free(base);
    for (base, 0..) |*b, i| b.* = @truncate(i *% 7 +% seed);
    var entries: std.ArrayList(TestEntry) = .empty;
    defer entries.deinit(gpa);
    var patches: std.ArrayList([]u8) = .empty;
    defer {
        for (patches.items) |p| gpa.free(p);
        patches.deinit(gpa);
    }
    try entries.append(gpa, .{ .whole = .{ .t = .blob, .bytes = base } });
    for (0..chain) |i| {
        const patch = try appendDelta(gpa, base_len + i, "x");
        try patches.append(gpa, patch);
        try entries.append(gpa, .{ .ofs_delta = .{ .back = 1, .patch = patch } });
    }
    const side = try appendDelta(gpa, base_len + 1, "side");
    try patches.append(gpa, side);
    try entries.append(gpa, .{ .ofs_delta = .{ .back = chain, .patch = side } });
    const bytes = try buildPack(gpa, .sha1, entries.items);
    defer gpa.free(bytes);

    var in: Io.Reader = .fixed(bytes);
    var peak: Peak = .{ .child = gpa };
    const result = try receive(peak.allocator(), io, &repo, .{ .pack_dir = .of(pack_dir), .in = &in }, .{ .delta_base_cache_limit = .literal("100KiB"), .threads = 1 });
    try expect.equal(@as(u32, @intCast(chain + 2)), result.objects);
    const expected = try gpa.alloc(u8, base_len + chain + "side".len);
    defer gpa.free(expected);
    @memcpy(expected[0..base_len], base);
    @memset(expected[base_len..][0..chain], 'x');
    const last = try repo.read(io, hash.Hasher.object(.sha1, "blob", expected[0 .. base_len + chain]));
    defer gpa.free(last.bytes);
    try expect.equalSlices(u8, expected[0 .. base_len + chain], last.bytes);
    @memcpy(expected[base_len + 1 ..][0.."side".len], "side");
    const branched = expected[0 .. base_len + 1 + "side".len];
    const found = try repo.read(io, hash.Hasher.object(.sha1, "blob", branched));
    defer repo.allocator().free(found.bytes);
    try expect.equalSlices(u8, branched, found.bytes);
    return peak.most;
}

/// A loose object of the database in `dir` under the name `oid`, holding
/// `content`, header and all, whatever it is the name of.
fn writeLooseAs(gpa: Allocator, io: Io, dir: Io.Dir, oid: Oid, content: []const u8) !void {
    var hex: [hash.max_hex_len]u8 = undefined;
    const text = oid.hex(&hex);
    const loose_path = try gpa.print("objects/{s}/{s}", .{ text[0..2], text[2..] });
    defer gpa.free(loose_path);
    try dir.createDirPath(io, loose_path[0.."objects/xx".len]);
    var compressed: Io.Writer.Allocating = try .initCapacity(gpa, 256);
    defer compressed.deinit();
    var compressor = try pack.Deflater.init(gpa);
    defer compressor.deinit(gpa);
    try compressor.deflate(&compressed.writer, content, .fast);
    try dir.writeFile(io, .{ .sub_path = loose_path, .data = compressed.written() });
}

test "which of a pack's objects the database holds is asked of one listing of its directories, an alternate's among them" {
    const gpa = testing.allocator;
    const io = testing.io;
    const faults = try shakedown.FaultIo.init(gpa, io, .{ .track_paths = false });
    defer faults.deinit();
    const counted = faults.io();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var calls: [2]u64 = undefined;
    for ([_]usize{ 100, 1000 }, &calls) |count, *n| {
        const entries = try arena.alloc(TestEntry, count);
        for (entries, 0..) |*entry, i| entry.* = .{ .whole = .{ .t = .blob, .bytes = try arena.print("blob {d}\n", .{i}) } };
        const bytes = try buildPack(arena, .sha1, entries);
        var tmp = testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        try tmp.dir.createDirPath(io, "theirs/objects/pack");
        try tmp.dir.createDirPath(io, "ours");
        var ours_dir = try tmp.dir.openDir(io, "ours", .{ .iterate = true });
        defer ours_dir.close(io);
        var repo = try emptyDatabase(gpa, io, ours_dir);
        defer repo.deinit(io);
        const their_objects = try tmp.dir.realPathFileAlloc(io, "theirs/objects", gpa);
        defer gpa.free(their_objects);
        try repo.addAlternate(io, their_objects);
        var pack_dir = try ours_dir.openDir(io, "objects/pack", .{ .iterate = true });
        defer pack_dir.close(io);

        var in: Io.Reader = .fixed(bytes);
        faults.reset();
        const result = try receive(gpa, counted, &repo, .{ .pack_dir = .of(pack_dir), .in = &in }, .{ .threads = 1 });
        try expect.equal(@as(u32, @intCast(count)), result.objects);
        n.* = faults.count(.dirAccess) + faults.count(.dirOpenDir) + faults.count(.dirRead);
    }
    try expect.equal(calls[0], calls[1]);

    // One the alternate alone holds, loose, with other bytes.
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "theirs/objects/pack");
    try tmp.dir.createDirPath(io, "ours");
    var theirs_dir = try tmp.dir.openDir(io, "theirs", .{ .iterate = true });
    defer theirs_dir.close(io);
    const oid = hash.Hasher.object(.sha1, "blob", "base");
    try writeLooseAs(gpa, io, theirs_dir, oid, "blob 4\x00evil");
    var ours_dir = try tmp.dir.openDir(io, "ours", .{ .iterate = true });
    defer ours_dir.close(io);
    var repo = try emptyDatabase(gpa, io, ours_dir);
    defer repo.deinit(io);
    const their_objects = try tmp.dir.realPathFileAlloc(io, "theirs/objects", gpa);
    defer gpa.free(their_objects);
    try repo.addAlternate(io, their_objects);
    var pack_dir = try ours_dir.openDir(io, "objects/pack", .{ .iterate = true });
    defer pack_dir.close(io);
    const bytes = try buildPack(gpa, .sha1, &.{.{ .whole = .{ .t = .blob, .bytes = "base" } }});
    defer gpa.free(bytes);
    var diagnostic: Diagnostic = .{};
    var in: Io.Reader = .fixed(bytes);
    try expect.failure(error.HashCollision, receive(gpa, io, &repo, .{ .pack_dir = .of(pack_dir), .in = &in }, .{ .diagnostics = &diagnostic }));
    try testing.expect(diagnostic.oid.?.eql(oid));
}

test "an object the database holds under the same name with other bytes is refused, as git's index-pack refuses it" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var repo = try emptyDatabase(gpa, io, tmp.dir);
    defer repo.deinit(io);
    var pack_dir = try tmp.dir.openDir(io, "objects/pack", .{ .iterate = true });
    defer pack_dir.close(io);

    // The name of `base`, holding other bytes of the same type and size:
    // what a collision would look like from here, made the way git's own
    // test makes it.
    const oid = hash.Hasher.object(.sha1, "blob", "base");
    try writeLooseAs(gpa, io, tmp.dir, oid, "blob 4\x00evil");

    const patch = try appendDelta(gpa, 4, "more\n");
    defer gpa.free(patch);
    for ([_][]const TestEntry{
        &.{.{ .whole = .{ .t = .blob, .bytes = "base" } }},
        // The same object reached through a delta.
        &.{ .{ .whole = .{ .t = .blob, .bytes = "ba" } }, .{ .ofs_delta = .{ .back = 1, .patch = "\x02\x04\x90\x02\x02se" } } },
    }) |shape| {
        const bytes = try buildPack(gpa, .sha1, shape);
        defer gpa.free(bytes);
        var diagnostic: Diagnostic = .{};
        var in: Io.Reader = .fixed(bytes);
        try expect.failure(error.HashCollision, receive(gpa, io, &repo, .{ .pack_dir = .of(pack_dir), .in = &in }, .{ .diagnostics = &diagnostic }));
        try testing.expect(diagnostic.oid.?.eql(oid));
        try expect.equal(@as(usize, 0), try countEntries(io, pack_dir));
    }

    // The same bytes under the same name are no collision.
    const same = try buildPack(gpa, .sha1, &.{.{ .whole = .{ .t = .blob, .bytes = "evil" } }});
    defer gpa.free(same);
    var in: Io.Reader = .fixed(same);
    const evil = hash.Hasher.object(.sha1, "blob", "evil");
    _ = try repo.write(io, .blob, "evil");
    _ = try receive(gpa, io, &repo, .{ .pack_dir = .of(pack_dir), .in = &in }, .{});
    try testing.expect(try repo.exists(io, evil));
}

test "a pack added in front of an alternate's never reads that pack's cached delta bases" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "theirs");
    try tmp.dir.createDirPath(io, "ours");
    var theirs_dir = try tmp.dir.openDir(io, "theirs", .{ .iterate = true });
    defer theirs_dir.close(io);
    var ours_dir = try tmp.dir.openDir(io, "ours", .{ .iterate = true });
    defer ours_dir.close(io);
    var theirs = try emptyDatabase(gpa, io, theirs_dir);
    defer theirs.deinit(io);
    var ours = try emptyDatabase(gpa, io, ours_dir);
    defer ours.deinit(io);

    // Two packs of one shape: a base at offset 12 and a delta on it, so
    // their bases are cached under the same offset.
    const patch = try appendDelta(gpa, 4, "1");
    defer gpa.free(patch);
    var packs: [2][]u8 = undefined;
    for (&packs, [_][]const u8{ "AAAA", "BBBB" }) |*p, base| p.* = try buildPack(gpa, .sha1, &.{
        .{ .whole = .{ .t = .blob, .bytes = base } },
        .{ .ofs_delta = .{ .back = 1, .patch = patch } },
    });
    defer for (packs) |p| gpa.free(p);
    {
        var pack_dir = try theirs_dir.openDir(io, "objects/pack", .{ .iterate = true });
        defer pack_dir.close(io);
        var in: Io.Reader = .fixed(packs[0]);
        _ = try receive(gpa, io, &theirs, .{ .pack_dir = .of(pack_dir), .in = &in }, .{});
    }
    const their_objects = try theirs_dir.realPathFileAlloc(io, "objects", gpa);
    defer gpa.free(their_objects);
    try ours.addAlternate(io, their_objects);

    const a = try ours.read(io, hash.Hasher.object(.sha1, "blob", "AAAA1"));
    defer gpa.free(a.bytes);
    try testing.expectEqualStrings("AAAA1", a.bytes);

    // Our own pack now comes before the alternate's.
    var pack_dir = try ours_dir.openDir(io, "objects/pack", .{ .iterate = true });
    defer pack_dir.close(io);
    var in: Io.Reader = .fixed(packs[1]);
    _ = try receive(gpa, io, &ours, .{ .pack_dir = .of(pack_dir), .in = &in }, .{});
    const b = try ours.read(io, hash.Hasher.object(.sha1, "blob", "BBBB1"));
    defer gpa.free(b.bytes);
    try testing.expectEqualStrings("BBBB1", b.bytes);
}

/// A pack read that, once armed, parks until the task it runs on is
/// canceled: every task resolving beside the calling one parks at its first
/// read, and the calling task at its own once one of them has, so the cancel
/// reaches the caller while another task waits in a read. Each task beside
/// holds one root at most, so the calling task always has one left to read,
/// whichever runs first: when only the first task beside parked, another
/// could resolve every root while the calling task waited for a thread, and
/// the calling task, with none left, never read (relic's ci 50233782314, a
/// hosted Mac). The calling task resolves too, and could take every object
/// before another task starts: its read waits for one to park.
const Milliseconds = aegis.units.Duration(.millisecond, i64);

const Park = struct {
    const Layer = shakedown.Layer(State, .{ .fileReadPositional = read });
    const State = struct {
        caller: std.Thread.Id = undefined,
        armed: FlagCell = FlagCell.init(.unset),
        beside: FlagCell = FlagCell.init(.unset),
        on_caller: FlagCell = FlagCell.init(.unset),
        caller_parked: FlagCell = FlagCell.init(.unset),
        beside_canceled: FlagCell = FlagCell.init(.unset),
        /// Hears the receive's progress for `arm`.
        armer: progress_mod.Reporter = .{ .vtable = &.{ .report = arm } },
    };
    const Flag = enum(u8) { unset, set };
    const FlagCell = aegis.Atomic(Flag);

    fn read(userdata: ?*anyopaque, file: Io.File, data: []const []u8, offset: u64) Io.File.ReadPositionalError!usize {
        const l = Layer.of(userdata);
        const s = &l.state;
        if (s.armed.load(.acquire) == .set) {
            if (std.Thread.getCurrentId() != s.caller) {
                // Only the resolving tasks read on another thread; each parks.
                s.beside.store(.set, .release);
                wait(l.base) catch |err| {
                    s.beside_canceled.store(.set, .release);
                    return err;
                };
                return error.Unexpected;
            } else if (s.on_caller.cmpxchgStrong(.unset, .set, .acq_rel, .acquire) == null) {
                try waitBeside(s, l.base);
                s.caller_parked.store(.set, .release);
                try wait(l.base);
                return error.Unexpected;
            }
        }
        return pack_input.forwardRead(l.base, file, data, offset);
    }

    /// Until canceled, a short sleep at a time, since a sleep may also end
    /// early; twenty seconds is a hang, not a pass.
    fn wait(base: Io) Io.Cancelable!void {
        for (0..2000) |_| try base.sleep(Milliseconds.fromRaw(10).toIoDuration(), .awake);
    }

    /// Until a task beside the calling one parks, or twenty seconds.
    fn waitBeside(s: *State, base: Io) Io.Cancelable!void {
        for (0..20_000) |_| {
            if (s.beside.load(.acquire) == .set) return;
            try base.sleep(Milliseconds.fromRaw(1).toIoDuration(), .awake);
        }
    }

    fn receiveOn(gpa: Allocator, io: Io, db: *odb_mod.Odb, pack_dir: Io.Dir, bytes: []const u8) Error!Result {
        const s = &Layer.of(io.userdata).state;
        s.caller = std.Thread.getCurrentId();
        defer s.armed.store(.unset, .release);
        var in: Io.Reader = .fixed(bytes);
        return receive(gpa, io, db, .{ .pack_dir = .of(pack_dir), .in = &in }, .{ .threads = 3, .progress = .{ .reporter = &s.armer } });
    }

    /// Armed once every entry is indexed, so that what parks is a read
    /// resolving deltas, not one of the stream's.
    fn arm(reporter: *progress_mod.Reporter, event: progress_mod.Event) void {
        const s: *State = @fieldParentPtr("armer", reporter);
        switch (event) {
            .indexed => |n| if (n.done == n.total) s.armed.store(.set, .release),
            else => {},
        }
    }
};

test "a receive canceled while it resolves stops every resolving task, even one waiting in a read" {
    const gpa = testing.allocator;
    // Its own Io, as the pack writer's cancel test has, with two tasks
    // besides the calling one.
    var threaded: Io.Threaded = .init(gpa, .{ .async_limit = .limited(2) });
    defer threaded.deinit();
    const io = threaded.io();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var repo = try emptyDatabase(gpa, io, tmp.dir);
    defer repo.deinit(io);
    var pack_dir = try tmp.dir.openDir(io, "objects/pack", .{ .iterate = true });
    defer pack_dir.close(io);

    // Many whole objects, each with a delta and then an object larger than
    // a resolving task's read buffer, so every whole object is a read of
    // its own, and the calling task is still reading when another parks.
    const pairs = 128;
    const filler_len = 80 * 1024;
    const patch = try appendDelta(gpa, 12, "more\n");
    defer gpa.free(patch);
    const fillers = try gpa.alloc(u8, pairs * filler_len);
    defer gpa.free(fillers);
    var prng: std.Random.DefaultPrng = .init(7);
    prng.random().bytes(fillers);
    var names: [pairs][12]u8 = undefined;
    var entries: [3 * pairs]TestEntry = undefined;
    for (0..pairs) |i| {
        _ = std.mem.print(&names[i], "base {d:0>6}\n", .{i}) catch unreachable;
        entries[3 * i] = .{ .whole = .{ .t = .blob, .bytes = &names[i] } };
        entries[3 * i + 1] = .{ .ofs_delta = .{ .back = 1, .patch = patch } };
        entries[3 * i + 2] = .{ .whole = .{ .t = .blob, .bytes = fillers[i * filler_len ..][0..filler_len] } };
    }
    const bytes = try buildPack(gpa, .sha1, &entries);
    defer gpa.free(bytes);

    var park: Park.Layer = .init(io, .{});
    const s = &park.state;
    var future = try io.concurrent(Park.receiveOn, .{ gpa, park.io(), &repo, pack_dir, bytes });
    for (0..20_000) |_| {
        if (s.caller_parked.load(.acquire) == .set) break;
        try io.sleep(.fromMilliseconds(1), .awake);
    } else {
        _ = future.cancel(io) catch {};
        std.debug.print("the calling task did not park after another (beside: {}, caller read: {})\n", .{ s.beside.load(.acquire) == .set, s.on_caller.load(.acquire) == .set });
        return error.TestUnexpectedResult;
    }
    const started = Io.Clock.awake.now(io);
    try expect.failure(error.Canceled, future.cancel(io));
    // The task that waited was canceled too, rather than left to its wait.
    if (s.beside_canceled.load(.acquire) == .unset) {
        const waited = started.durationTo(Io.Clock.awake.now(io));
        std.debug.print("the task waiting in a read was left to its wait: the cancel took {d} ms\n", .{waited.toMilliseconds()});
        return error.TestUnexpectedResult;
    }
    try expect.equal(@as(usize, 0), try countEntries(io, pack_dir));

    // Unarmed, the same stream is received whole.
    var in: Io.Reader = .fixed(bytes);
    const result = try receive(gpa, io, &repo, .{ .pack_dir = .of(pack_dir), .in = &in }, .{ .threads = 3 });
    try expect.equal(@as(u32, 3 * pairs), result.objects);
}

test "fuzz: any stream is a pack or a named error, and a kept pack verifies" {
    try shakedown.check(testing.allocator, {}, fuzzReceive, .{});
}

fn fuzzReceive(_: void, case: *shakedown.Case) anyerror!void {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "objects/pack");
    const objects = try tmp.dir.openDir(io, "objects", .{ .iterate = true });
    defer objects.close(io);
    var db = try odb_mod.Odb.openAt(gpa, io, objects, .sha1, .{});
    defer db.deinit(io);
    var pack_dir = try tmp.dir.openDir(io, "objects/pack", .{ .iterate = true });
    defer pack_dir.close(io);

    var stream: []u8 = &.{};
    defer gpa.free(stream);
    if (shakedown.gen.intRange(case.source, u8, 0, 3) == 0) {
        var scratch: [512]u8 = undefined;
        const drawn = scratch[0..shakedown.gen.intRange(case.source, usize, 0, scratch.len)];
        case.source.bytes(drawn);
        stream = try gpa.dupe(u8, drawn);
    } else {
        // A pack that is well formed up to the damage done to it, so the
        // fuzzer spends its time inside the entries and not in the header.
        var entries: [4]TestEntry = @splat(.{ .whole = .{ .t = .blob, .bytes = "" } });
        var bodies: [4][64]u8 = undefined;
        var patches: [4][]u8 = .{ &.{}, &.{}, &.{}, &.{} };
        defer for (patches) |p| gpa.free(p);
        const count = shakedown.gen.intRange(case.source, u8, 1, 4);
        for (0..count) |i| {
            const body = bodies[i][0..shakedown.gen.intRange(case.source, usize, 0, bodies[i].len)];
            case.source.bytes(body);
            const choice = shakedown.gen.intRange(case.source, u8, 0, 5);
            if (i != 0 and choice >= 4) {
                patches[i] = try appendDelta(gpa, if (entries[i - 1] == .whole) entries[i - 1].whole.bytes.len else 0, body[0..@min(body.len, 100)]);
                entries[i] = if (choice == 4)
                    .{ .ofs_delta = .{ .back = 1, .patch = patches[i] } }
                else
                    .{ .ref_delta = .{ .base = hash.Hasher.object(.sha1, "blob", if (entries[i - 1] == .whole) entries[i - 1].whole.bytes else ""), .patch = patches[i] } };
            } else {
                entries[i] = .{ .whole = .{ .t = switch (choice) {
                    0 => .commit,
                    1 => .tree,
                    2 => .tag,
                    else => .blob,
                }, .bytes = body } };
            }
        }
        stream = try buildPack(gpa, .sha1, entries[0..count]);
        const flips = shakedown.gen.intRange(case.source, u8, 0, 3);
        for (0..flips) |_| {
            const at = shakedown.gen.intRange(case.source, u32, 0, @intCast(stream.len - 1));
            stream[at] ^= shakedown.gen.int(case.source, u8);
        }
    }

    var in: Io.Reader = .fixed(stream);
    const result = receive(gpa, io, &db, .{ .pack_dir = .of(pack_dir), .in = &in }, .{}) catch {
        // Whatever the refusal, nothing is left behind.
        if (try countEntries(io, pack_dir) != 0) return error.TemporaryLeftBehind;
        return;
    };
    const name = result.name orelse return;
    var hex: [hash.max_hex_len]u8 = undefined;
    var base_buf: [64]u8 = undefined;
    const base = try std.mem.print(&base_buf, "pack-{s}", .{name.hex(&hex)});
    var p = try pack.Pack.open(gpa, io, pack_dir, .{ .base = base, .kind = .sha1 }, .{});
    defer p.deinit(io);
    const checked = try p.verify(io, .{});
    if (checked.objects != result.objects) return error.PackDidNotVerify;
}

test "the names a pack holds are collected as it is indexed, and one that is nowhere is found without reading the pack again" {
    const gpa = testing.allocator;
    const io = testing.io;
    var source = try historyRepo(gpa, io, 2);
    defer source.deinit();
    // A commit and its tree, and none of the tree's blobs.
    const commit = try source.line(io, &.{ "rev-parse", "HEAD" });
    defer gpa.free(commit);
    const tree = try source.line(io, &.{ "rev-parse", "HEAD^{tree}" });
    defer gpa.free(tree);
    const listing = try gpa.print("{s}\n{s}\n", .{ commit, tree });
    defer gpa.free(listing);
    const bytes = try testremote.gitInput(gpa, io, source.dir, &.{ "pack-objects", "--stdout", "-q" }, listing);
    defer gpa.free(bytes);

    var target = try testgit.Repo.init(gpa, io, &.{"--bare"});
    defer target.deinit();
    var repo = try odb_mod.Odb.open(gpa, io, target.dir, .sha1, .{});
    defer repo.deinit(io);
    var pack_dir = try target.dir.openDir(io, "objects/pack", .{ .iterate = true });
    defer pack_dir.close(io);
    var links: Links = .init(gpa);
    defer links.deinit();
    var in: Io.Reader = .fixed(bytes);
    const result = try receive(gpa, io, &repo, .{ .pack_dir = .of(pack_dir), .in = &in }, .{ .fsck = null, .links = &links });
    var hex: [hash.max_hex_len]u8 = undefined;
    var idx_buf: [96]u8 = undefined;
    const idx_name = try std.mem.print(&idx_buf, "pack-{s}.idx", .{result.name.?.hex(&hex)});
    var index = try pack.Index.open(gpa, io, pack_dir, idx_name, .{ .kind = repo.objectFormat() });
    defer index.deinit();
    try testing.expect(!links.unreadable);
    // The commit's parent is not there either; what the tree names is
    // looked for first.
    const missing = (try links.firstMissing(io, &repo, &index)).?;
    const ls = try source.run(io, &.{ "ls-tree", "-r", "-t", "HEAD" });
    defer gpa.free(ls);
    try testing.expect(std.mem.find(u8, ls, missing.hex(&hex)) != null);
}

test "a thin pack canceled as a task while its bases are read from the database returns error.Canceled and leaves no file, on each backend (design §11)" {
    const cancel = @import("../testing/cancel.zig");
    const CancelThin = struct {
        target: *testgit.Repo,
        thin: []const u8,

        /// Receive the thin pack: how many objects it kept and how many of
        /// them were bases appended. What it kept is removed again, so the
        /// next receive appends them too.
        fn into(io: Io, c: *const @This(), threads: u32, fix_thin: bool) ![2]u32 {
            var pack_dir = try c.target.dir.openDir(io, "objects/pack", .{ .iterate = true });
            defer pack_dir.close(io);
            // Closed before its files go, which Windows refuses while open.
            const name, const counts = received: {
                var repo = try odb_mod.Odb.open(testing.allocator, io, c.target.dir, .sha1, .{});
                defer repo.deinit(io);
                var in: Io.Reader = .fixed(c.thin);
                var result = try receive(testing.allocator, io, &repo, .{ .pack_dir = .of(pack_dir), .in = &in }, .{ .threads = threads, .fix_thin = fix_thin });
                defer result.deinit(io);
                break :received .{ result.name.?, [2]u32{ result.objects, result.appended } };
            };
            var hex: [hash.max_hex_len]u8 = undefined;
            var name_buf: [64]u8 = undefined;
            const kept = try std.mem.print(&name_buf, "pack-{s}.", .{name.hex(&hex)});
            for ([_][]const u8{ "pack", "idx", "rev" }) |extension| {
                var path_buf: [80]u8 = undefined;
                pack_dir.deleteFile(io, try std.mem.print(&path_buf, "{s}{s}", .{ kept, extension })) catch |err| switch (err) {
                    error.FileNotFound => {},
                    else => |e| return e,
                };
            }
            return counts;
        }

        fn packFiles(c: *const @This(), io: Io) !usize {
            var pack_dir = try c.target.dir.openDir(io, "objects/pack", .{ .iterate = true });
            defer pack_dir.close(io);
            return countEntries(io, pack_dir);
        }

        fn run(c: *const @This(), io: Io) !void {
            const packs = try c.packFiles(io);
            for ([_]u32{ 1, 4 }) |threads| {
                // The points before the bases are looked for: those of a
                // receive not allowed to complete the pack.
                var refused = cancel.counted(io);
                try expect.failure(error.DeltaBaseMissing, into(refused.io(), c, threads, false));
                const before = cancel.points(&refused);
                var counter = cancel.counted(io);
                const objects, const appended = try into(counter.io(), c, threads, true);
                // Then a point for each base looked for, and one for each
                // delta on it resolved and one for it checked against the
                // database.
                try testing.expect(appended > 0 and objects > appended);
                try testing.expect(cancel.points(&counter) - before >= 3 * appended);
                try expect.equal(packs, try c.packFiles(io));
                // Canceled among the bases: `error.Canceled`, and nothing
                // left of the pack.
                try cancel.expectCanceled(io, before + appended / 2, 0, into, .{ c, threads, true });
                try expect.equal(packs, try c.packFiles(io));
            }
        }

        const files = 64;
    };
    const gpa = testing.allocator;
    const io = testing.io;
    var source = try testgit.Repo.init(gpa, io, &.{});
    defer source.deinit();
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(gpa);
    // Each file changed a little: a thin pack carries every new blob as a
    // delta against the old one, which it does not carry.
    for ([_][]const u8{ "old", "new" }) |version| {
        for (0..CancelThin.files) |f| {
            text.clearRetainingCapacity();
            for (0..40) |line| try text.print(gpa, "file {d} line {d} of a file that is long enough to delta well\n", .{ f, line });
            try text.print(gpa, "{s}\n", .{version});
            var name_buf: [32]u8 = undefined;
            try source.writeFile(io, try std.mem.print(&name_buf, "f/{d}.txt", .{f}), text.items);
        }
        try source.exec(io, &.{ "add", "-A" });
        try source.exec(io, &.{ "commit", "-q", "-m", version });
    }
    var target = try testgit.Repo.init(gpa, io, &.{"--bare"});
    defer target.deinit();
    const old = try testremote.gitInput(gpa, io, source.dir, &.{ "pack-objects", "--revs", "--stdout", "-q" }, "HEAD~1\n");
    defer gpa.free(old);
    {
        var repo = try odb_mod.Odb.open(gpa, io, target.dir, .sha1, .{});
        defer repo.deinit(io);
        var pack_dir = try target.dir.openDir(io, "objects/pack", .{ .iterate = true });
        defer pack_dir.close(io);
        var in: Io.Reader = .fixed(old);
        var result = try receive(gpa, io, &repo, .{ .pack_dir = .of(pack_dir), .in = &in }, .{});
        result.deinit(io);
    }
    const thin = try testremote.gitInput(gpa, io, source.dir, &.{ "pack-objects", "--revs", "--thin", "--stdout", "-q" }, "HEAD\n^HEAD~1\n");
    defer gpa.free(thin);
    const c: CancelThin = .{ .target = &target, .thin = thin };
    try cancel.eachBackend(&c, CancelThin.run);
}

fn emptyDatabase(gpa: Allocator, io: Io, dir: Io.Dir) odb_mod.Error!odb_mod.Odb {
    try dir.createDirPath(io, "objects/pack");
    return odb_mod.Odb.open(gpa, io, dir, .sha1, .{});
}

test "a pack received as a task and canceled, reading its stream or resolving its deltas, returns error.Canceled and leaves no file, on each backend (design §11)" {
    const cancel = @import("../testing/cancel.zig");
    // The pack as a network gives it: a little at a time.
    const Trickle = struct {
        source: []const u8,
        at: usize = 0,
        interface: Io.Reader,

        fn init(source: []const u8, buffer: []u8) @This() {
            return .{ .source = source, .interface = .{ .vtable = &.{ .stream = stream }, .buffer = buffer, .seek = 0, .end = 0 } };
        }

        fn stream(r: *Io.Reader, w: *Io.Writer, limit: Io.Limit) Io.Reader.StreamError!usize {
            const t: *@This() = @alignCast(@fieldParentPtr("interface", r)); // the reader is a Trickle's interface
            if (t.at == t.source.len) return error.EndOfStream;
            const dest = limit.slice(try w.writableSliceGreedy(1));
            const n = @min(dest.len, t.source.len - t.at, 256);
            @memcpy(dest[0..n], t.source[t.at..][0..n]);
            w.advance(n);
            t.at += n;
            return n;
        }
    };
    const CancelReceive = struct {
        pack_bytes: []const u8,

        /// Receive the pack into a new bare repository at `dir`: how many
        /// objects it kept and how many were deltas. `read` says how much
        /// of the stream it took.
        fn into(io: Io, gpa: Allocator, dir: Io.Dir, pack_bytes: []const u8, threads: u32, read: *usize) ![2]u32 {
            var repo = try odb_mod.Odb.open(gpa, io, dir, .sha1, .{});
            defer repo.deinit(io);
            var pack_dir = try dir.openDir(io, "objects/pack", .{ .iterate = true });
            defer pack_dir.close(io);
            var buffer: [256]u8 = undefined;
            var in: Trickle = .init(pack_bytes, &buffer);
            defer read.* = in.at;
            var result = try receive(gpa, io, &repo, .{ .pack_dir = .of(pack_dir), .in = &in.interface }, .{ .threads = threads });
            defer result.deinit(io);
            return .{ result.objects, result.deltas };
        }

        fn run(c: *const @This(), io: Io) !void {
            const gpa = testing.allocator;
            for ([_]u32{ 1, 4 }) |threads| {
                var target = try testgit.Repo.init(gpa, testing.io, &.{"--bare"});
                defer target.deinit();
                var read: usize = 0;
                var counter = cancel.counted(io);
                const objects, const deltas = try into(counter.io(), gpa, target.dir, c.pack_bytes, threads, &read);
                // A point for each object read from the stream, each delta
                // resolved, and each object checked against the database.
                const points = cancel.points(&counter);
                try testing.expect(deltas > 0);
                try testing.expect(points >= 2 * objects + deltas);
                try target.dir.deleteTree(io, "objects/pack");
                try target.dir.createDirPath(io, "objects/pack");
                // Canceled while it reads the stream, with the stream half
                // read, then while it resolves, with it all read: every
                // delta has two points there, so the last ones are.
                // `error.Canceled`, and the temporary pack gone.
                for ([_]u64{ objects / 2, points - deltas }, [_]bool{ false, true }) |at, whole| {
                    try cancel.expectCanceled(io, at, if (threads == 1) 0 else points, into, .{ gpa, target.dir, c.pack_bytes, threads, &read });
                    try expect.equal(whole, read == c.pack_bytes.len);
                    var emptied = try target.dir.openDir(io, "objects/pack", .{ .iterate = true });
                    defer emptied.close(io);
                    try expect.equal(@as(usize, 0), try countEntries(io, emptied));
                }
            }
        }
    };
    const gpa = testing.allocator;
    const io = testing.io;
    var source = try historyRepo(gpa, io, 30);
    defer source.deinit();
    // Blobs that do not compress, so the pack is many times what the
    // receive reads ahead.
    var prng: std.Random.DefaultPrng = .init(0xca9c);
    var noise: [8 << 10]u8 = undefined;
    for (0..64) |i| {
        prng.random().bytes(&noise);
        var name_buf: [32]u8 = undefined;
        try source.writeFile(io, try std.mem.print(&name_buf, "noise/{d}.bin", .{i}), &noise);
    }
    try source.exec(io, &.{ "add", "-A" });
    try source.exec(io, &.{ "commit", "-q", "-m", "noise" });
    try source.exec(io, &.{ "repack", "-a", "-d", "-f", "-q" });
    var source_git = try source.gitDir(io);
    defer source_git.close(io);
    var source_packs = try source_git.openDir(io, "objects/pack", .{ .iterate = true });
    defer source_packs.close(io);
    const base = try onlyPack(gpa, io, source_packs);
    defer gpa.free(base);
    const pack_name = try gpa.print("{s}.pack", .{base});
    defer gpa.free(pack_name);
    const pack_bytes = try source_packs.readFileAlloc(io, pack_name, gpa, .unlimited);
    defer gpa.free(pack_bytes);
    const c: CancelReceive = .{ .pack_bytes = pack_bytes };
    try cancel.eachBackend(&c, CancelReceive.run);
}
