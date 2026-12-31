//! The object database: loose objects, the packs, and `objects/info/alternates`.
//!
//! Reading takes an allocator and gives the caller the bytes. Writing goes
//! through a uniquely-named temporary and a rename, so two writers of the same
//! object never meet and a reader never sees half of one.

const ErrorNamespace = @This();
const fs = @import("../fs/fs.zig");
const disk_names = @import("../fs.zig").disk_names;
const opening = @import("open.zig");
const reachability = @import("bitmap/reachability.zig");
const midx = @import("midx.zig");
const mtimes = @import("mtimes.zig");
const store_input = @import("store_input.zig");
const retention = @import("keep.zig");
const warning = @import("../report.zig").warning;
// The modules relic's API puts under this one, as `relic.odb.<name>`.
const pack = @import("pack.zig");
const claimed = @import("../codec.zig").claimed;
const delta = @import("../codec.zig").delta;

const std = @import("std");
const expect = @import("shakedown").expect;
const ctype = @import("../text.zig").ctype;
const policy_mod = @import("policy.zig");
const database = @import("database.zig");
const islands_mod = @import("islands.zig");
const indexpack_mod = @import("index_pack.zig");
const aegis = @import("aegis");
const shakedown = @import("shakedown");
const airlock_testing = @import("airlock.testing");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const warp = @import("warp");

const hash = @import("../hash/hash.zig");
const commit_graph_mod = @import("commit_graph.zig");
const rev_index_mod = @import("rev_index.zig");
const object = @import("../object/object.zig");

const Oid = hash.Oid;
const Kind = hash.Kind;

/// How the object database behaves. The only caches in this package are
/// named here.
pub const Options = policy_mod.Options;

/// Errors from the object database.
pub const Error = policy_mod.Error;

/// What `Odb.peelTo` follows a chain of tags to.
pub const PeelWant = enum {
    /// Whatever the last tag names.
    any,
    commit,
    /// A tree, or the tree of a commit.
    tree,
};

/// Errors from `Odb.peelTo`.
pub const PeelError = Error || object.ParseError || error{
    /// A chain of more tags than `max_tag_depth`.
    TagDepthExceeded,
};

/// The most tags `Odb.peelTo` follows. git has no limit, but a replace ref
/// can make a tag name itself.
const max_tag_depth = 2048;

/// What `Odb.treeEntry` finds at a path.
pub const TreeEntry = struct { mode: object.Mode, oid: Oid };

/// Errors from `Odb.treeEntry`.
pub const TreeEntryError = Error || object.TreeParseError;

/// Paths named directly by one `objects/info/alternates` file. `paths` hold
/// decoded names, and `text` holds the original file; release both with
/// `deinit` when finished.
pub const Alternates = struct {
    pub const Error = ErrorNamespace.Error;

    gpa: Allocator,
    text: []u8,
    paths: [][]u8,

    pub fn deinit(a: *Alternates) void {
        for (a.paths) |path| a.gpa.free(path);
        a.gpa.free(a.paths);
        a.gpa.free(a.text);
        a.* = undefined;
    }
};

/// One entry of an alternates file, cut as git's `parse_alt_odb_entries`
/// cuts the whole file: a comment runs to the newline, a quoted path to its
/// closing quote, anything else to the newline with nothing trimmed (a CR
/// stays part of the path). Broken quoting is read as an unquoted path.
/// After either, one more byte is passed over, which is the newline.
const AlternateEntry = struct {
    /// The path, the caller's; `null` for a comment or an empty entry.
    path: ?[]u8,
    /// The bytes of the file the entry took.
    start: usize,
    end: usize,
};

const c_quote = @import("../text.zig").c_quote;
const percent = @import("../text.zig").percent;
const date = @import("../text.zig").date;

fn nextAlternate(gpa: Allocator, text: []const u8, cursor: *usize) Allocator.Error!?AlternateEntry {
    const start = cursor.*;
    if (start >= text.len) return null;
    const rest = text[start..];
    var path: ?[]u8 = null;
    var taken: usize = undefined;
    const quoted = if (rest[0] == '"') try c_quote.unquoteUntil(gpa, rest, .string) else null;
    if (rest[0] == '#') {
        taken = std.mem.findScalar(u8, rest, '\n') orelse rest.len;
    } else if (quoted) |q| {
        path = q.name;
        taken = q.consumed;
    } else {
        taken = std.mem.findScalar(u8, rest, '\n') orelse rest.len;
        path = try gpa.dupe(u8, rest[0..taken]);
    }
    if (taken < rest.len) taken += 1;
    cursor.* = start + taken;
    // A C string ends at its first NUL, and an empty path names nothing.
    if (path) |p| {
        const len = std.mem.findScalar(u8, p, 0) orelse p.len;
        if (len == 0) {
            gpa.free(p);
            path = null;
        } else if (len < p.len) {
            path = if (gpa.resize(p, len)) p[0..len] else blk: {
                defer gpa.free(p);
                break :blk try gpa.dupe(u8, p[0..len]);
            };
        }
    }
    return .{ .path = path, .start = start, .end = cursor.* };
}

fn appendAlternatePath(gpa: Allocator, out: *std.ArrayList(u8), path: []const u8) Allocator.Error!void {
    var quoted = path[0] == '#';
    for (path) |c| if (c < ' ' or c == 127 or c == '\\' or c == '"') {
        quoted = true;
        break;
    };
    if (!quoted) return out.appendSlice(gpa, path);
    try out.append(gpa, '"');
    for (path) |c| {
        switch (c) {
            '\\', '"' => {
                try out.append(gpa, '\\');
                try out.append(gpa, c);
            },
            '\n' => try out.appendSlice(gpa, "\\n"),
            '\r' => try out.appendSlice(gpa, "\\r"),
            '\t' => try out.appendSlice(gpa, "\\t"),
            1...8, 11...12, 14...31, 127 => {
                try out.append(gpa, '\\');
                try out.append(gpa, '0' + (c >> 6));
                try out.append(gpa, '0' + ((c >> 3) & 7));
                try out.append(gpa, '0' + (c & 7));
            },
            else => try out.append(gpa, c),
        }
    }
    try out.append(gpa, '"');
}

const storage = @import("state.zig");
const unsynced = @import("unsynced.zig");
const Held = @import("held.zig").Held;
const LockedAllocator = @import("../locked_allocator.zig").LockedAllocator;
const Source = storage.Source;
const DeflateState = storage.DeflateState;

/// How many bytes of an object's compressed form are gathered before the
/// first write. Sixty-four kilobytes is one write for anything a working tree
/// holds by the thousand, and a bound rather than a promise for the rest.
const deflate_output_buffer_len = 64 * 1024;

/// Counters saying how lookups resolved and what writing cost. Nothing
/// depends on them; they are how a caller, or a test, sees that an
/// accelerator is being used and that a batch of writes stayed cheap.
pub const Stats = policy_mod.Stats;
const testgit = @import("../testing/git.zig");
const io_mod = @import("../testing/io.zig");
const byte_order = @import("../text.zig").order;
const sorting = @import("../sorting.zig");

/// The object database.
pub const Odb = struct {
    pub const Error = ErrorNamespace.Error;

    /// Private: the format and storage state; never reassigned piecemeal.
    state: *storage.Data,
    /// How lookups resolved. Read it; nothing in the package does.
    stats: Stats = .{},
    /// The commits of a shallow repository's boundary, `.git/shallow`,
    /// which `Repository.open` fills: every history walk takes them as
    /// having no parents, because theirs are not here. Empty in a whole
    /// repository.
    shallow: Oid.Set = .empty,
    /// What asks a partial clone's promisor remote for an object this
    /// database does not have, when a read meets one. `null` — the default,
    /// and the case in every repository that is not a partial clone — and a
    /// miss is `error.ObjectNotFound`.
    lazy: ?*Lazy = null,
    /// git's replace refs: the objects read in place of others. `read`,
    /// `readInto`, `stream`, `readOrStream`, `readHeader` and `placement`
    /// take an object's replacement, and its replacement's, while they are
    /// enabled; the empty tree and `exists` are never replaced, as git's
    /// are not.
    replacements: Replacements = .{},
    /// What `index_pack` reads this database's objects through.
    reception: database.Source = .{ .vtable = &.{ .read = receptionRead, .header = receptionHeader, .exists = receptionExists, .bring = receptionBring, .same = receptionSame, .in_pack = receptionInPack, .loose_fans = receptionLooseFans, .loose_names = receptionLooseNames } },

    /// Where a pack gets a delta's base whose entry in it is damaged.
    elsewhere: pack.Pack.Elsewhere = .{ .vtable = &.{ .read = readElsewhere } },

    /// What reads take in place of what.
    pub const Replacements = struct {
        /// Lists the replacements at the first read that asks:
        /// `Repository.open` installs the one over its replace refs.
        /// `null` replaces nothing.
        lister: ?*Lister = null,
        /// Off under `core.useReplaceRefs=false` or the caller's
        /// `GIT_NO_REPLACE_OBJECTS`, and while an operation git runs with
        /// replace refs off runs (`pauseReplacements`).
        enabled: bool = true,
        /// Each replaced object and what is read for it, once `lister` has
        /// listed them.
        map: ?Oid.Map(Oid) = null,
        /// How many times `lister` has listed them.
        listings: u64 = 0,

        /// What lists them: a node its owner embeds, found again from the
        /// node by `@fieldParentPtr`.
        pub const Lister = struct {
            vtable: *const VTable,

            pub const VTable = struct {
                /// Put each replaced object and its replacement in `map`,
                /// which allocates with `gpa`.
                list: *const fn (lister: *Lister, io: Io, gpa: Allocator, map: *Oid.Map(Oid)) Replacements.ListError!void,
            };

            pub fn list(l: *Lister, io: Io, gpa: Allocator, map: *Oid.Map(Oid)) Replacements.ListError!void {
                return l.vtable.list(l, io, gpa, map);
            }
        };

        pub const ListError = Allocator.Error || Io.Cancelable || error{ ReplaceRefsUnreadable, DuplicateReplaceRef };
    };

    /// git's `MAXREPLACEDEPTH`: the replacements followed from one object
    /// before it is `error.ReplaceDepthTooHigh`.
    const max_replace_depth = 5;

    /// What a read takes for `oid`, as git's `lookup_replace_object` finds
    /// it: its replacement, followed four times at most.
    fn replacementOf(odb: *Odb, io: Io, oid: Oid) ErrorNamespace.Error!Oid {
        const map = (try odb.replaceMap(io)) orelse return oid;
        var current = oid;
        for (0..max_replace_depth) |_| current = map.get(current) orelse return current;
        return error.ReplaceDepthTooHigh;
    }

    /// The replacements reads follow, listed the first time they are asked
    /// for; `null` while they are off and where there are none.
    fn replaceMap(odb: *Odb, io: Io) ErrorNamespace.Error!?*const Oid.Map(Oid) {
        const r = &odb.replacements;
        if (!r.enabled) return null;
        if (r.map == null) {
            const lister = r.lister orelse return null;
            const gpa = odb.backendData().gpa;
            var map: Oid.Map(Oid) = .empty;
            errdefer map.deinit(gpa);
            try lister.list(io, gpa, &map);
            r.map = map;
            r.listings += 1;
        }
        return if (r.map.?.count() == 0) null else &r.map.?;
    }

    /// Whether reads take replacements now: enabled, and some listed. git
    /// leaves a commit-graph aside while they do, since the parents it
    /// records are the replaced commits' own.
    pub fn replacing(odb: *Odb, io: Io) ErrorNamespace.Error!bool {
        return try odb.replaceMap(io) != null;
    }

    /// Which replacements reads take now, for whoever keeps what it read: a
    /// number that is another one once they are listed again, and 0 while
    /// reads take none.
    pub fn replacementListing(odb: *Odb, io: Io) ErrorNamespace.Error!u64 {
        return if (try odb.replacing(io)) odb.replacements.listings else 0;
    }

    fn receptionRead(source: *database.Source, io: Io, oid: Oid) policy_mod.Error!database.Read {
        const odb: *Odb = @fieldParentPtr("reception", source);
        const result = try odb.read(io, oid);
        return .{ .type = result.type, .bytes = result.bytes };
    }

    fn receptionHeader(source: *database.Source, io: Io, oid: Oid) policy_mod.Error!object.Header {
        const odb: *Odb = @fieldParentPtr("reception", source);
        return odb.readHeader(io, oid);
    }

    fn receptionExists(source: *database.Source, io: Io, oid: Oid) policy_mod.Error!bool {
        const odb: *Odb = @fieldParentPtr("reception", source);
        return odb.exists(io, oid);
    }

    fn receptionBring(source: *database.Source, io: Io, oids: []const Oid) policy_mod.Error!void {
        const odb: *Odb = @fieldParentPtr("reception", source);
        try odb.refresh(io);
        if (odb.lazy == null) return;
        const gpa = odb.backendData().gpa;
        var missing: std.ArrayList(Oid) = .empty;
        defer missing.deinit(gpa);
        for (oids) |oid| {
            if (!try odb.exists(io, oid)) try missing.append(gpa, oid);
        }
        if (missing.items.len != 0) try odb.fetchMissing(io, missing.items);
    }

    fn receptionSame(source: *database.Source, io: Io, oid: Oid, ours: *Io.Reader, size: u64) policy_mod.Error!bool {
        const odb: *Odb = @fieldParentPtr("reception", source);
        const theirs = try odb.stream(io, oid);
        defer theirs.close(io);
        if (theirs.size != size) return false;
        var held: [16 * 1024]u8 = undefined;
        var given: [16 * 1024]u8 = undefined;
        var left = size;
        while (left != 0) {
            const n: usize = @intCast(@min(@as(u64, held.len), left));
            theirs.reader().readSliceAll(held[0..n]) catch |err| return switch (err) {
                error.ReadFailed => theirs.err() orelse error.ReadFailed,
                error.EndOfStream => error.CorruptLooseObject,
            };
            // The caller's reader failing is the caller's to name.
            ours.readSliceAll(given[0..n]) catch return error.ReadFailed;
            if (!std.mem.eql(u8, held[0..n], given[0..n])) return false;
            left -= n;
        }
        return true;
    }

    fn receptionInPack(source: *database.Source, oid: Oid) policy_mod.Error!bool {
        const odb: *Odb = @fieldParentPtr("reception", source);
        return odb.isEmptyTree(oid) or try odb.isPacked(oid);
    }

    fn receptionLooseFans(source: *database.Source, io: Io) policy_mod.Error!database.Fans {
        const odb: *Odb = @fieldParentPtr("reception", source);
        var fans: database.Fans = .empty;
        for (odb.backendData().sources.items) |s| fans.setUnion(try listFans(io, s.directory()));
        return fans;
    }

    fn receptionLooseNames(source: *database.Source, io: Io, gpa: Allocator, fan: u8, names: *Oid.Set) policy_mod.Error!void {
        const odb: *Odb = @fieldParentPtr("reception", source);
        const hex = std.fmt.hex(fan);
        for (odb.backendData().sources.items) |s| {
            var opened = (try opening.openDirectory(io, s.directory(), &hex)) orelse continue;
            defer opened.deinit(io);
            var it = opened.borrow().*.iterate();
            while (try it.next(io)) |entry| {
                if (entry.kind == .directory) continue;
                const oid = looseFileOid(odb.backendData().kind, &hex, entry.name) orelse continue;
                try names.put(gpa, oid, {});
            }
        }
    }

    /// Read every object as stored until `resumeReplacements` is given what
    /// this returns, as git's `disable_replace_refs` does for the commands
    /// that pack, index, check, prune or serve objects: what they copy or
    /// keep must be the object of its name.
    pub fn pauseReplacements(odb: *Odb) bool {
        const was = odb.replacements.enabled;
        odb.replacements.enabled = false;
        return was;
    }

    /// Follow replacements again as before `pauseReplacements`.
    pub fn resumeReplacements(odb: *Odb, was: bool) void {
        odb.replacements.enabled = was;
    }

    /// Drop the listed replacements, so that the next read lists them
    /// again: after the replace refs changed.
    pub fn forgetReplacements(odb: *Odb) void {
        if (odb.replacements.map) |*map| map.deinit(odb.backendData().gpa);
        odb.replacements.map = null;
    }

    fn backendData(db: *const Odb) *storage.Data {
        return db.state;
    }

    /// Whether an object of `size` bytes is past `Options.max_object_bytes`.
    fn tooLarge(db: *const Odb, size: u64) bool {
        return aegis.units.Bytes(u64).fromRaw(size).compare(db.backendData().options.max_object_bytes.convert(u64)) == .gt;
    }

    /// The hash format selected at construction.
    pub fn objectFormat(db: *const Odb) Kind {
        return db.backendData().kind;
    }

    /// A copy of the storage policy selected at construction.
    pub fn settings(db: *const Odb) Options {
        return db.backendData().options;
    }

    /// How a loose object this database writes is synced.
    fn looseSync(db: *const Odb) fs.Sync {
        return db.backendData().options.fsync.sync(.loose_object);
    }

    /// Change the permissions and syncs of what this database writes, as a
    /// refreshed configuration's `core.sharedRepository` and `core.fsync`
    /// say. Objects a `batch` wrote before it are still synced by `syncBatch`.
    pub fn configureWrites(db: *Odb, shared: fs.Shared, fsync: fs.Fsync) void {
        db.backendData().options.shared = shared;
        db.backendData().options.fsync = fsync;
    }

    /// Name each lock's holder from here on, or not, as a refreshed
    /// configuration's `core.lockfilePid` says.
    pub fn configureLockPid(db: *Odb, pid_file: bool) void {
        db.backendData().options.pid_file = pid_file;
    }

    /// Take `mode` for every loose object from here on, as a refreshed
    /// configuration's `core.createObject` says.
    pub fn configureCreateObject(db: *Odb, mode: policy_mod.CreateObject) void {
        db.backendData().options.create_object = mode;
    }

    /// Take a refreshed configuration's `core.commitGraph` and
    /// `core.maxTreeDepth` for every read from here on. No I/O, and it
    /// cannot fail.
    pub fn configureReads(db: *Odb, reads: struct { use_commit_graph: bool, max_tree_depth: u32 }) void {
        db.backendData().options.use_commit_graph = reads.use_commit_graph;
        db.backendData().options.max_tree_depth = reads.max_tree_depth;
    }

    /// How deep trees may nest before a walk of them is
    /// `error.TreeTooDeep`: `core.maxTreeDepth`.
    pub fn maxTreeDepth(db: *const Odb) u32 {
        return db.backendData().options.max_tree_depth;
    }

    /// `core.lockfilePid`, as `configureLockPid` last said.
    pub fn lockfilePid(db: *const Odb) bool {
        return db.backendData().options.pid_file;
    }

    /// Take `packing`, the configuration's settings for what is written,
    /// for every write from here on.
    pub fn configurePacking(db: *Odb, packing: policy_mod.Packing) void {
        const data = db.backendData();
        // The loose objects' compressor is made at its level; a new level
        // makes a new one at the next write.
        if (data.options.packing.loose_compression != packing.loose_compression) if (data.deflate_state) |state| {
            state.compress.deinit();
            data.gpa.destroy(state.compress);
            data.gpa.free(state.buffer);
            data.gpa.free(state.input);
            data.deflate_state = null;
        };
        data.options.packing = packing;
    }

    /// The `PackOptions` this database's configuration gives a pack, as
    /// git's pack-objects reads its settings: what a write takes unless
    /// its caller says otherwise.
    pub fn packOptions(db: *const Odb) PackOptions {
        const p = db.backendData().options.packing;
        return .{ .window = p.window, .depth = p.depth, .window_bytes = p.window_bytes, .compression = p.compression, .index_version = p.index_version, .big_file_bytes = .fromRaw(p.big_file_bytes) };
    }

    /// The allocator that owns returned object bytes.
    pub fn allocator(db: *const Odb) Allocator {
        return db.backendData().gpa;
    }

    /// The writable objects directory, lent until this database is closed.
    /// Accelerator writers use it so storage paths have one owner.
    pub fn objectsDirectory(db: *const Odb) Io.Dir {
        for (db.backendData().sources.items) |source| if (source.writable) return source.directory();
        unreachable;
    }

    /// Every objects directory the database reads, `objectsDirectory` first
    /// and then the alternates' in the order they are looked in, each lent
    /// until this database is closed; the slice is the caller's.
    pub fn objectsDirectories(db: *const Odb, gpa: Allocator) Allocator.Error![]Io.Dir {
        const sources = db.backendData().sources.items;
        const dirs = try gpa.alloc(Io.Dir, sources.len);
        aegis.assert.invariant(sources[0].writable, "the first source is the writable one");
        for (dirs, sources) |*dir, source| dir.* = source.directory();
        return dirs;
    }

    /// The optional reachability bitmap, opened on first use and kept while
    /// the packs and the multi-pack index it was found beside are the ones
    /// there.
    /// One that cannot be read, or is malformed or unsupported, is none:
    /// objects are traversed instead.
    pub fn reachabilityBitmap(db: *Odb, io: Io) ErrorNamespace.Error!?*const reachability.Store {
        const data = db.backendData();
        if (!data.options.use_bitmaps or db.shallow.count() != 0) return null;
        const packs_at = db.writableSource().changes;
        if (data.bitmap_at != packs_at) db.clearBitmap();
        if (!data.bitmap_checked) {
            data.bitmap = try db.openBitmap(io);
            data.bitmap_checked = true;
            data.bitmap_at = packs_at;
        }
        return if (data.bitmap) |*value| value else null;
    }

    /// The first bitmap that reads, as git looks for one: beside the
    /// multi-pack index, then beside a pack, of those held open. A bitmap of
    /// a pack not held is no one's, and is not opened.
    fn openBitmap(db: *Odb, io: Io) ErrorNamespace.Error!?reachability.Store {
        const gpa = db.backendData().gpa;
        const source = db.writableSource();
        const dir = source.packDirectory() orelse return null;
        if (source.midx_matched) if (source.midx) |*index| {
            const all_held = for (source.midx_packs.items) |at| {
                if (at == null) break false;
            } else true;
            if (all_held) if (try usableBitmap(reachability.Store.ofMidx(gpa, io, dir, index))) |store| return store;
        };
        var it = dir.iterate();
        while (try it.next(io)) |entry| {
            const base = reachability.Store.packBase(entry.name) orelse continue;
            const named = for (source.packs.items) |named| {
                if (std.mem.eql(u8, named.name, base)) break named;
            } else continue;
            if (try usableBitmap(reachability.Store.ofPack(gpa, io, dir, base, named.pack.index))) |store| return store;
        }
        return null;
    }

    /// `opened`, a bitmap that cannot be read or does not read as one taken
    /// as none, as git warns of it and goes on.
    fn usableBitmap(opened: reachability.Error!?reachability.Store) (Allocator.Error || Io.Cancelable)!?reachability.Store {
        return opened catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.Canceled => error.Canceled,
            else => null,
        };
    }

    fn clearBitmap(db: *Odb) void {
        const data = db.backendData();
        if (data.bitmap) |*value| value.deinit();
        data.bitmap = null;
        data.bitmap_checked = false;
    }

    /// A fetch of missing objects, installed by the caller: a node its
    /// owner embeds, found again from the node by `@fieldParentPtr`.
    /// `partial.zig` makes one.
    pub const Lazy = struct {
        vtable: *const VTable,

        pub const FetchError = Allocator.Error || Io.Cancelable || error{PromisorFetchFailed};

        pub const VTable = struct {
            /// Bring `oids` into the database. Called with `lazy` unset, so
            /// a read it makes cannot ask again.
            fetch: *const fn (lazy: *Lazy, io: Io, oids: []const Oid) FetchError!void,
        };

        pub fn fetch(lazy: *Lazy, io: Io, oids: []const Oid) FetchError!void {
            return lazy.vtable.fetch(lazy, io, oids);
        }
    };

    /// Ask the promisor remote for `oids`, then look again.
    pub fn fetchMissing(odb: *Odb, io: Io, oids: []const Oid) ErrorNamespace.Error!void {
        const lazy = odb.lazy orelse return error.ObjectNotFound;
        odb.lazy = null;
        defer odb.lazy = lazy;
        try lazy.fetch(io, oids);
        try odb.refresh(io);
    }

    /// Open the object database under `git_dir`.
    ///
    /// `objects/pack` is scanned once here; a miss re-scans it before giving
    /// up, because a concurrent `git gc` may have packed an object away
    /// between the two.
    pub fn open(
        gpa: Allocator,
        io: Io,
        git_dir: Io.Dir,
        kind: Kind,
        options: Options,
    ) ErrorNamespace.Error!Odb {
        var odb = try opening.empty(Odb, gpa, io, kind, options);
        errdefer odb.deinit(io);

        var objects = fs.OwnedDir.init(try git_dir.openDir(io, "objects", .{ .iterate = true }));
        try odb.addSource(io, &objects, true, 0);
        return odb;
    }

    /// Open an object database at an `objects` directory directly, for a
    /// caller that has one without a repository around it. The supplied
    /// handle is borrowed on success and failure; close it in the caller.
    pub fn openAt(
        gpa: Allocator,
        io: Io,
        objects_dir: Io.Dir,
        kind: Kind,
        options: Options,
    ) ErrorNamespace.Error!Odb {
        var odb = try opening.empty(Odb, gpa, io, kind, options);
        errdefer odb.deinit(io);
        var owned = fs.OwnedDir.init(try objects_dir.openDir(io, ".", .{ .iterate = true }));
        try odb.addSource(io, &owned, true, 0);
        return odb;
    }

    /// Read the paths named directly by this database's alternates file.
    /// Relative paths are relative to its `objects` directory, as in git.
    /// Comments and empty lines are omitted, quoted names are decoded, and
    /// the caller owns the result.
    pub fn listAlternates(odb: *Odb, gpa: Allocator, io: Io) ErrorNamespace.Error!Alternates {
        const file = (try fs.readFileAlloc(gpa, io, odb.backendData().sources.items[0].directory(), "info/alternates", 1 << 20)) orelse try gpa.alloc(u8, 0);
        errdefer gpa.free(file);
        var paths: std.ArrayList([]u8) = .empty;
        errdefer {
            for (paths.items) |path| gpa.free(path);
            paths.deinit(gpa);
        }
        var cursor: usize = 0;
        while (try nextAlternate(gpa, file, &cursor)) |entry| if (entry.path) |path| {
            paths.append(gpa, path) catch {
                gpa.free(path);
                return error.OutOfMemory;
            };
        };
        return .{ .gpa = gpa, .text = file, .paths = try paths.toOwnedSlice(gpa) };
    }

    /// Every object directory this database borrows from, absolute, in the
    /// order they are searched: each one named, then those its own
    /// alternates file names, as git's `odb_for_each_alternate` goes through
    /// them. Allocated in `arena`.
    pub fn borrowedDirectories(odb: *const Odb, arena: Allocator) Allocator.Error![]const []const u8 {
        const sources = odb.backendData().sources.items[1..];
        const paths = try arena.alloc([]const u8, sources.len);
        for (sources, paths) |source, *path| path.* = try arena.dupe(u8, source.real_path);
        return paths;
    }

    /// Errors from changing the alternates file.
    pub const AlternatesError = ErrorNamespace.Error || fs.LockError || fs.CommitError;

    /// Append one object-directory path if it is not already named. The
    /// newly named objects are available through this open database at once.
    /// The file is read and replaced under `info/alternates.lock`, as git's
    /// `add_to_alternates_file` does: while another process holds it,
    /// `error.LockHeld`, and the file is as it was.
    pub fn addAlternate(odb: *Odb, io: Io, path: []const u8) AlternatesError!void {
        if (path.len == 0 or std.mem.findScalar(u8, path, 0) != null) return error.InvalidAlternatePath;
        var buffer: [1024]u8 = undefined;
        try odb.backendData().sources.items[0].directory().createDirPath(io, "info");
        var lock = try odb.lockAlternates(io, &buffer);
        defer lock.deinit(io);
        var listed = try odb.listAlternates(odb.backendData().gpa, io);
        defer listed.deinit();
        for (listed.paths) |existing| if (std.mem.eql(u8, existing, path)) return;
        var content: std.ArrayList(u8) = .empty;
        defer content.deinit(odb.backendData().gpa);
        try content.appendSlice(odb.backendData().gpa, listed.text);
        if (content.items.len != 0 and content.items[content.items.len - 1] != '\n') try content.append(odb.backendData().gpa, '\n');
        try appendAlternatePath(odb.backendData().gpa, &content, path);
        try content.append(odb.backendData().gpa, '\n');
        try odb.writeAlternates(io, &lock, content.items);
    }

    /// Read the objects of `objects_dir` too, after this database's own and
    /// its alternates', as an alternate is read but written down nowhere:
    /// git's `GIT_ALTERNATE_OBJECT_DIRECTORIES`, how a quarantine reads the
    /// repository it is beside (`quarantine.zig`). `objects_dir`'s own
    /// alternates come with it. The handle is borrowed.
    pub fn borrow(odb: *Odb, io: Io, objects_dir: Io.Dir) ErrorNamespace.Error!void {
        var dir = fs.OwnedDir.init(try objects_dir.openDir(io, ".", .{ .iterate = true }));
        const already = odb.alreadySource(io, dir.borrow().*) catch |err| {
            dir.deinit(io);
            return err;
        };
        if (already) {
            dir.deinit(io);
            return;
        }
        const before = odb.backendData().sources.items.len;
        odb.addSource(io, &dir, false, 1) catch |err| {
            // The sources registered, deeper ones included, are undone.
            for (odb.backendData().sources.items[before..]) |source| odb.closeSource(io, source);
            odb.backendData().sources.items.len = before;
            return err;
        };
        odb.backendData().generation += 1;
    }

    /// Remove every direct line naming `path`, preserving other paths and
    /// comments. A path absent from the file changes nothing. Under the lock
    /// `addAlternate` takes.
    pub fn removeAlternate(odb: *Odb, io: Io, path: []const u8) AlternatesError!void {
        var buffer: [1024]u8 = undefined;
        var lock = odb.lockAlternates(io, &buffer) catch |err| switch (err) {
            // No `info` directory, so no file in it.
            error.FileNotFound => return,
            else => |e| return e,
        };
        defer lock.deinit(io);
        var listed = try odb.listAlternates(odb.backendData().gpa, io);
        defer listed.deinit();
        var content: std.ArrayList(u8) = .empty;
        defer content.deinit(odb.backendData().gpa);
        var changed = false;
        var cursor: usize = 0;
        while (try nextAlternate(odb.backendData().gpa, listed.text, &cursor)) |entry| {
            if (entry.path) |existing| {
                defer odb.backendData().gpa.free(existing);
                if (std.mem.eql(u8, existing, path)) {
                    changed = true;
                    continue;
                }
            }
            try content.appendSlice(odb.backendData().gpa, listed.text[entry.start..entry.end]);
        }
        if (changed) try odb.writeAlternates(io, &lock, content.items);
    }

    /// The lock on `info/alternates`, held from before the file is read to
    /// the rename or the removal that ends it, so no other's line is lost
    /// between; `error.FileNotFound` where there is no `info` directory.
    fn lockAlternates(odb: *Odb, io: Io, buffer: []u8) AlternatesError!fs.LockFile {
        const data = odb.backendData();
        const dir = data.sources.items[0].directory();
        // git syncs `info/alternates` under no `core.fsync` component.
        return fs.LockFile.open(data.gpa, io, dir, .{ .sub_path = "info/alternates", .buffer = buffer }, .{ .sync = .none, .shared = data.options.shared, .write_pid = data.options.pid_file });
    }

    fn writeAlternates(odb: *Odb, io: Io, lock: *fs.LockFile, content: []const u8) AlternatesError!void {
        if (content.len > 1 << 20) return error.AlternatesTooLarge;
        try lock.writeAll(content);
        try lock.commit(io);
        try odb.rebuildChain(io);
    }

    /// Remove `objects/info/alternates` whole, comments with it, as git's
    /// `clone --dissociate` does once what was borrowed is copied in: from
    /// here on only this database's own objects are read, and an object an
    /// alternate held is written here like any other. With no such file
    /// nothing changes. Under the lock `addAlternate` takes.
    pub fn removeAlternates(odb: *Odb, io: Io) AlternatesError!void {
        var buffer: [64]u8 = undefined;
        var lock = odb.lockAlternates(io, &buffer) catch |err| switch (err) {
            // No `info` directory, so no file in it.
            error.FileNotFound => return,
            else => |e| return e,
        };
        defer lock.deinit(io);
        odb.backendData().sources.items[0].directory().deleteFile(io, "info/alternates") catch |err| switch (err) {
            error.FileNotFound => return,
            else => |e| return e,
        };
        try odb.rebuildChain(io);
    }

    /// The own source remains open; the chain below it is read again from
    /// `info/alternates`, so lookups see additions at once and stop seeing
    /// removed alternates.
    fn rebuildChain(odb: *Odb, io: Io) ErrorNamespace.Error!void {
        for (odb.backendData().sources.items[1..]) |source| odb.closeSource(io, source);
        odb.backendData().sources.items.len = 1;
        odb.backendData().cache.clear();
        // The names listed are of the alternates that were, too.
        odb.backendData().loose_list.forgetAll();
        // As may the layers of the commit-graph be.
        odb.dropCommitGraph();
        try odb.readAlternates(io, odb.backendData().sources.items[0].directory(), 0);
        odb.backendData().generation += 1;
    }

    /// `dir` made a source, taken as `opening.register` takes it, with its
    /// packs and its alternates.
    fn addSource(odb: *Odb, io: Io, dir: *fs.OwnedDir, writable: bool, depth: u8) ErrorNamespace.Error!void {
        try opening.register(io, odb, dir, writable);
        const at = odb.backendData().sources.items.len - 1;
        try odb.scanPacks(io, at);
        try odb.readAlternates(io, odb.backendData().sources.items[at].directory(), depth);
    }

    /// Add the alternates `dir` names, as git's `link_alt_odb_entries`
    /// does: one already in the chain, this database's own directory
    /// included, is skipped, and a file deeper than
    /// `Options.max_alternate_depth` is not read, which git only logs.
    fn readAlternates(odb: *Odb, io: Io, dir: Io.Dir, depth: u8) ErrorNamespace.Error!void {
        if (depth > odb.backendData().options.max_alternate_depth) return;
        const text = (try fs.readFileAlloc(odb.backendData().gpa, io, dir, "info/alternates", 1 << 20)) orelse return;
        defer odb.backendData().gpa.free(text);
        var cursor: usize = 0;
        while (try nextAlternate(odb.backendData().gpa, text, &cursor)) |entry| {
            const line = entry.path orelse continue;
            defer odb.backendData().gpa.free(line);
            var alt = (try opening.openDirectory(io, dir, line)) orelse continue;
            const already = odb.alreadySource(io, alt.borrow().*) catch |err| {
                alt.deinit(io);
                return err;
            };
            if (already) {
                alt.deinit(io);
                continue;
            }
            const before = odb.backendData().sources.items.len;
            odb.addSource(io, &alt, false, depth + 1) catch |err| {
                // The sources registered, deeper ones included, are undone.
                for (odb.backendData().sources.items[before..]) |source| odb.closeSource(io, source);
                odb.backendData().sources.items.len = before;
                return err;
            };
        }
    }

    /// Whether `dir` is a directory the chain already reads.
    fn alreadySource(odb: *Odb, io: Io, dir: Io.Dir) ErrorNamespace.Error!bool {
        const gpa = odb.backendData().gpa;
        const path = try opening.realPath(gpa, io, dir);
        defer gpa.free(path);
        if (path.len == 0) return false;
        for (odb.backendData().sources.items) |source| {
            if (std.mem.eql(u8, source.real_path, path)) return true;
        }
        return false;
    }

    /// Read one source's pack directory again: a pack that came is opened,
    /// and one that went is searched no more. The loose objects are listed
    /// again too, when they are next looked for by a prefix.
    fn scanPacks(odb: *Odb, io: Io, source_index: usize) ErrorNamespace.Error!void {
        odb.backendData().loose_list.forgetAll();
        const source = odb.backendData().sources.items[source_index];
        // A `pack` directory made since the database was opened is found
        // here, as git reads `objects/pack` again on every scan.
        if (source.pack_dir == null) source.pack_dir = try opening.openDirectory(io, source.directory(), "pack");
        const pack_dir = source.packDirectory() orelse return;
        // What replaced a pack that went may have come after the listing
        // passed its place: the directory is listed until no pack is gone.
        while (try odb.listPacksIn(io, source, pack_dir)) {}
        // `core.multiPackIndex` off: no index is read, as git reads none.
        if (odb.backendData().options.packing.multi_pack_index) try odb.loadMidx(io, source_index);
    }

    /// List `source`'s pack directory once, opening each pack not open yet
    /// and retiring each open one whose files are gone; whether one was.
    fn listPacksIn(odb: *Odb, io: Io, source: *Source, pack_dir: Io.Dir) ErrorNamespace.Error!bool {
        var open_packs: std.StringHashMapUnmanaged(*storage.NamedPack) = .empty;
        defer open_packs.deinit(odb.backendData().gpa);
        for (source.packs.items) |named| {
            named.listed = .{};
            try open_packs.put(odb.backendData().gpa, named.name, named);
        }
        var it = pack_dir.iterate();
        while (try it.next(io)) |entry| {
            if (entry.kind == .directory) continue;
            const dot = std.mem.findScalarLast(u8, entry.name, '.') orelse continue;
            const base = entry.name[0..dot];
            const extension = entry.name[dot..];
            if (open_packs.get(base)) |named| {
                if (std.mem.eql(u8, extension, ".idx")) named.listed.idx = true;
                if (std.mem.eql(u8, extension, ".pack")) named.listed.pack = true;
                if (std.mem.eql(u8, extension, ".mtimes")) named.listed.mtimes = true;
                continue;
            }
            if (!std.mem.eql(u8, extension, ".idx")) continue;
            // As git lists packs: by their `.pack`, which a pack being
            // written has not got yet, and leaving out, as git warns and
            // leaves out, one whose files do not read as a pack; `verify`
            // names it. A refusal to read the files is still an error; a
            // directory with a pack's name is no pack.
            var opened = (odb.openPack(io, pack_dir, base) catch |err| {
                if (err != error.IsDir and opening.readRefusal(err)) return err;
                continue;
            }) orelse continue;
            errdefer opened.deinit(io);
            const gpa = odb.backendData().gpa;
            const name = try gpa.dupe(u8, base);
            errdefer gpa.free(name);
            const cruft = try hasCompanion(io, pack_dir, name, ".mtimes");
            const named = try gpa.create(storage.NamedPack);
            errdefer gpa.destroy(named);
            try source.packs.ensureUnusedCapacity(gpa, 1);
            try open_packs.ensureUnusedCapacity(gpa, 1);
            named.* = .{
                .pack = opened,
                .name = name,
                .id = odb.backendData().next_pack_id,
                .cruft = cruft,
                .listed = .{ .idx = true, .pack = true, .mtimes = cruft },
            };
            source.packs.appendAssumeCapacity(named);
            // A listing taken while the directory changes may give it twice.
            open_packs.putAssumeCapacity(name, named);
            source.packsChanged();
            odb.backendData().next_pack_id += 1;
        }
        return odb.retirePacks(io, source);
    }

    /// Take each pack of `source` whose files are gone out of its lookups;
    /// whether one was. A listing taken while the directory changes may miss
    /// a name, so a pack it did not hold is asked for by name.
    fn retirePacks(odb: *Odb, io: Io, source: *Source) ErrorNamespace.Error!bool {
        var gone = false;
        var at: usize = 0;
        while (at < source.packs.items.len) {
            const named = source.packs.items[at];
            if (named.listed.idx and named.listed.pack) {
                named.cruft = named.listed.mtimes;
                at += 1;
                continue;
            }
            if (try packStands(io, source, named)) {
                at += 1;
                continue;
            }
            try source.retired.append(odb.backendData().gpa, named);
            _ = source.packs.orderedRemove(at);
            source.packsChanged();
            gone = true;
        }
        return gone;
    }

    /// Whether `named`'s index and pack are in `source`'s directory still.
    /// Another process may have removed a pack that is open here, which
    /// reads on through its open file and is there for nobody else.
    fn packStands(io: Io, source: *Source, named: *const storage.NamedPack) ErrorNamespace.Error!bool {
        const pack_dir = source.packDirectory() orelse return false;
        return try hasCompanion(io, pack_dir, named.name, ".idx") and
            try hasCompanion(io, pack_dir, named.name, ".pack");
    }

    /// Which packs are taken to hold an object.
    const Counted = enum {
        /// Those whose files are in their directory.
        standing,
        /// Of those, the ones that stay there: no fetch or push under way
        /// holds them, which may store what is in one loose and take it away
        /// (`unpackPack`). Asked for wherever another copy of an object is
        /// let go, or not made, because a pack holds it: two packs that wait
        /// to be unpacked would each count on the other.
        staying,
    };

    /// Whether `named` is one of the `counted` packs.
    fn counts(odb: *Odb, io: Io, source: *Source, named: *const storage.NamedPack, counted: Counted) ErrorNamespace.Error!bool {
        const pack_dir = source.packDirectory() orelse return false;
        if (!try packStands(io, source, named)) return false;
        return switch (counted) {
            .standing => true,
            .staying => !try retention.underWay(odb.backendData().gpa, io, pack_dir, named.name),
        };
    }

    /// The pack named `base` in `pack_dir`, or `null` when its `.idx` or
    /// its `.pack` is not there.
    fn openPack(odb: *Odb, io: Io, pack_dir: Io.Dir, base: []const u8) pack.Error!?pack.Pack {
        return pack.Pack.open(odb.backendData().gpa, io, pack_dir, .{ .base = base, .kind = odb.backendData().kind }, .{
            .access = if (odb.backendData().options.map_packs) .map else .read,
            .max_depth = odb.backendData().options.max_delta_depth,
            .read_cache_bytes = odb.backendData().options.pack_read_cache_bytes.raw(),
        }) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => null,
            else => err,
        };
    }

    /// Every pack `scanPacks` left out because it did not read as one,
    /// opened again for its error.
    fn verifyUnopened(odb: *Odb, io: Io, source: *Source, found: *Findings) ErrorNamespace.Error!void {
        const pack_dir = source.packDirectory() orelse return;
        var it = pack_dir.iterate();
        while (try it.next(io)) |entry| {
            if (entry.kind == .directory or !std.mem.endsWith(u8, entry.name, ".idx")) continue;
            const base = entry.name[0 .. entry.name.len - 4];
            const listed = for (source.packs.items) |named| {
                if (std.mem.eql(u8, named.name, base)) break true;
            } else false;
            if (listed) continue;
            var opened = (odb.openPack(io, pack_dir, base) catch |err| {
                const path = try odb.backendData().gpa.print("pack/{s}.pack", .{base});
                defer odb.backendData().gpa.free(path);
                try found.take(source, .{ .file = .pack, .path = path }, err);
                continue;
            }) orelse continue;
            opened.deinit(io);
        }
    }

    /// Read `pack/multi-pack-index` and match its pack names to the packs
    /// open here.
    ///
    /// Looked at on every scan, because a `gc` replaces it along with the
    /// packs it names, and read again only when it is another file. An index
    /// that cannot be read or does not parse is left out: it is an
    /// accelerator, and a repository reads the same without one.
    fn loadMidx(odb: *Odb, io: Io, source_index: usize) ErrorNamespace.Error!void {
        const source = odb.backendData().sources.items[source_index];
        const pack_dir = source.packDirectory() orelse return;
        // Taken before the read: an index put in place since is another one
        // to the next scan.
        const found = try storage.Seen.look(io, pack_dir, "multi-pack-index");
        if (!std.meta.eql(found, source.midx_seen)) {
            source.dropMidx();
            source.midx = try midx.Index.openUsable(odb.backendData().gpa, io, pack_dir, odb.backendData().kind);
            source.midx_seen = found;
        }
        if (source.midx_matched) return;
        // A scan that failed part way left some of them.
        source.midx_packs.clearRetainingCapacity();
        if (source.midx) |*index| {
            var names = index.packNames();
            while (names.next()) |text| {
                var at: ?u32 = null;
                for (source.packs.items, 0..) |named, i| {
                    if (std.mem.eql(u8, named.name, text)) {
                        at = @intCast(i);
                        break;
                    }
                }
                source.midx_packs.append(odb.backendData().gpa, at) catch return error.OutOfMemory;
            }
        }
        source.midx_matched = true;
    }

    /// Re-scan every pack directory, picking up packs written since the last
    /// scan. `read` does this once on a miss; a caller watching a repository
    /// a `gc` runs in may call it. A pack taken away since is searched no
    /// more: only a stream already open over it reads on.
    pub fn refresh(odb: *Odb, io: Io) ErrorNamespace.Error!void {
        // That there was no bitmap is asked again; one that was read stays
        // while its packs do (`reachabilityBitmap`).
        if (odb.backendData().bitmap == null) odb.backendData().bitmap_checked = false;
        for (0..odb.backendData().sources.items.len) |i| try odb.scanPacks(io, i);
        odb.backendData().generation += 1;
    }

    /// Close every pack and release everything held. Nothing is synced: a
    /// caller that has written objects, and keeps their names somewhere of
    /// its own, calls `syncBatch` first.
    pub fn deinit(odb: *Odb, io: Io) void {
        odb.clearBitmap();
        odb.dropCommitGraph();
        for (odb.backendData().sources.items) |source| odb.closeSource(io, source);
        odb.backendData().sources.deinit(odb.backendData().gpa);
        if (odb.backendData().deflate_state) |state| {
            state.compress.deinit();
            odb.backendData().gpa.destroy(state.compress);
            odb.backendData().gpa.free(state.buffer);
            odb.backendData().gpa.free(state.input);
        }
        odb.backendData().cache.deinit();
        odb.backendData().loose_list.deinit(odb.backendData().gpa);
        odb.dropHeld();
        odb.shallow.deinit(odb.backendData().gpa);
        odb.forgetReplacements();
        const owned = odb.backendData();
        owned.gpa.destroy(owned);
        odb.* = undefined;
    }

    fn closeSource(odb: *Odb, io: Io, source: *Source) void {
        const gpa = odb.backendData().gpa;
        for ([_][]const *storage.NamedPack{ source.packs.items, source.retired.items }) |list| for (list) |named| {
            named.deinit(gpa, io);
            gpa.destroy(named);
        };
        source.packs.deinit(gpa);
        source.retired.deinit(gpa);
        if (source.midx) |*index| index.deinit();
        source.midx_packs.deinit(gpa);
        if (source.pack_dir) |*d| d.deinit(io);
        source.dir.deinit(io);
        gpa.free(source.real_path);
        gpa.destroy(source);
    }

    /// The hash every name in this database is written with.
    pub fn hashKind(odb: *const Odb) Kind {
        return odb.backendData().kind;
    }

    fn loosePath(odb: *const Odb, oid: Oid, buf: *[hash.max_hex_len + 2]u8) []const u8 {
        _ = odb;
        return looseName(oid, buf);
    }

    /// An object's type and bytes. The bytes are the caller's.
    pub const Read = struct {
        type: object.Type,
        bytes: []u8,
    };

    /// Read the object named `oid` whole.
    ///
    /// On a miss the pack directories are re-scanned once and the lookup is
    /// tried again, because a concurrent `git gc` may have just packed the
    /// object away; then it is `error.ObjectNotFound`. The empty tree is
    /// there whether or not a file holds it, as in git's. An object longer
    /// than `Options.max_object_bytes`, or a delta base on the way to it, is
    /// `error.ObjectTooLarge`: `stream` reads an object of any length.
    ///
    /// A pack's entry that is damaged is passed over, here and by every
    /// later lookup, for another pack's or a loose one, and so is a damaged
    /// base on the way to the object, as git reads on; what it failed as is
    /// the error when there is no other copy.
    pub fn read(odb: *Odb, io: Io, oid: Oid) ErrorNamespace.Error!Read {
        while (true) {
            var location = try odb.find(io, oid);
            switch (location) {
                .empty_tree => return .{ .type = .tree, .bytes = try odb.backendData().gpa.alloc(u8, 0) },
                .held => |found| return .{ .type = found.type, .bytes = try odb.backendData().gpa.dupe(u8, found.bytes) },
                .loose => |*file| {
                    defer file.deinit(io);
                    return odb.readLooseFile(io, file.borrow().*);
                },
                .in_pack => |at| {
                    const obj = at.named.pack.readAt(io, at.offset, odb.packRead(at.named)) catch |err| {
                        try odb.passOver(at, err);
                        continue;
                    };
                    return .{ .type = obj.type, .bytes = obj.bytes };
                },
            }
        }
    }

    /// An object read into a buffer the caller keeps: `bytes` is that
    /// buffer's `items`.
    pub const Borrowed = struct {
        type: object.Type,
        bytes: []const u8,
    };

    /// Read the object named `oid` into `buffer`, which keeps its capacity
    /// from one call to the next, so that reading many objects one after
    /// another reuses one allocation for their bytes.
    ///
    /// `buffer` is cleared, grows with `allocator()` when the object needs
    /// more room, and is the caller's to free with that allocator. The
    /// returned `bytes` are `buffer.items`, borrowed: valid until `buffer`
    /// is next read into, changed or freed. On an error `buffer`'s contents
    /// are unspecified, and it is still the caller's to reuse or free.
    /// Looking up, re-scanning, asking a promisor, passing over a damaged
    /// entry and the length allowed are as `read` has them. A packed whole
    /// object needs no other allocation once `buffer` is large enough; a
    /// delta allocates its chain.
    pub fn readInto(odb: *Odb, io: Io, oid: Oid, buffer: *std.ArrayList(u8)) ErrorNamespace.Error!Borrowed {
        while (true) {
            var location = try odb.find(io, oid);
            switch (location) {
                .empty_tree => {
                    buffer.clearRetainingCapacity();
                    return .{ .type = .tree, .bytes = buffer.items };
                },
                .held => |found| {
                    buffer.clearRetainingCapacity();
                    try buffer.appendSlice(odb.backendData().gpa, found.bytes);
                    return .{ .type = found.type, .bytes = buffer.items };
                },
                .loose => |*file| {
                    defer file.deinit(io);
                    const found = try odb.readLooseFrom(io, file.borrow().*, .{ .list = buffer });
                    return .{ .type = found.header.type, .bytes = buffer.items };
                },
                .in_pack => |at| {
                    const t = at.named.pack.readAtInto(io, at.offset, buffer, odb.packRead(at.named)) catch |err| {
                        try odb.passOver(at, err);
                        continue;
                    };
                    return .{ .type = t, .bytes = buffer.items };
                },
            }
        }
    }

    /// An object open for reading, of any length: `stream`'s, the caller's
    /// to `close`.
    ///
    /// `reader()` gives exactly `size` bytes, then the end of the stream.
    /// Where the stored object cannot give them -- a zlib stream that does
    /// not inflate, one longer or shorter than its header says, bytes after
    /// a loose object's -- the read fails (`error.ReadFailed`) and `err` says
    /// why: `error.CorruptLooseObject`, `error.CorruptPackEntry`, or what the
    /// file's read met. Nothing checks the bytes against the object's name;
    /// a caller that must know hashes them as it reads.
    ///
    /// It borrows the database: a pack's object is read from the pack, which
    /// stays open until the database's packs change (a repack, an alternate
    /// removed) or the database is closed.
    pub const Stream = struct {
        type: object.Type,
        size: u64,
        gpa: Allocator,
        interface: Io.Reader,
        remaining: u64,
        failure: ?ErrorNamespace.Error = null,
        source: Backing,
        buffer: [stream_buffer_bytes]u8,

        const stream_buffer_bytes = 64 * 1024;

        /// Where the bytes come from; the stream's own, read through
        /// `reader()`.
        pub const Backing = union(enum) {
            /// Held whole: the empty tree, a delta resolved, or an object
            /// `holdWrites` keeps in memory.
            memory: struct { bytes: []u8, reader: Io.Reader },
            loose: struct { file: fs.OwnedFile, inflating: LooseInflate, input: [loose_input_bytes]u8, window: [inflate_window_bytes]u8 },
            /// A pack's whole entry, inflated from its data as it is read:
            /// from the mapping, or by positional reads of its own.
            entry: struct {
                at: PackedObject,
                mapped: bool,
                file_reader: Io.File.Reader,
                fixed: Io.Reader,
                inflate: warp.Inflate.Reader,
                input: [stream_buffer_bytes]u8,
                window: [inflate_window_bytes]u8,
            },
        };

        const vtable: Io.Reader.VTable = .{ .stream = streamBody };

        /// The object's bytes.
        pub fn reader(s: *Stream) *Io.Reader {
            return &s.interface;
        }

        /// Why the last read failed, when it did.
        pub fn err(s: *const Stream) ?ErrorNamespace.Error {
            return s.failure;
        }

        pub fn close(s: *Stream, io: Io) void {
            s.release(io);
            s.gpa.destroy(s);
        }

        fn release(s: *Stream, io: Io) void {
            switch (s.source) {
                .memory => |m| s.gpa.free(m.bytes),
                .loose => |*l| l.file.deinit(io),
                .entry => {},
            }
        }

        fn inner(s: *Stream) *Io.Reader {
            return switch (s.source) {
                .memory => |*m| &m.reader,
                .loose => |*l| &l.inflating.inflate.interface,
                .entry => |*e| &e.inflate.interface,
            };
        }

        fn streamBody(r: *Io.Reader, w: *Io.Writer, limit: Io.Limit) Io.Reader.StreamError!usize {
            const s: *Stream = @alignCast(@fieldParentPtr("interface", r)); // the vtable is installed only on a Stream's interface
            if (s.failure != null) return error.ReadFailed;
            if (s.remaining == 0) return error.EndOfStream;
            const n = s.inner().stream(w, limit.min(.limited64(s.remaining))) catch |e| switch (e) {
                error.WriteFailed => return error.WriteFailed,
                error.EndOfStream => return s.fail(s.short()),
                error.ReadFailed => return s.fail(s.cause()),
            };
            s.remaining = std.math.sub(u64, s.remaining, n) catch return s.fail(s.short());
            if (s.remaining == 0) s.finish() catch |e| return s.fail(e);
            return n;
        }

        /// A damaged entry of a pack is passed over by the next lookup; the
        /// bytes this stream gave may be damaged too, and it does not go on
        /// from another copy.
        fn fail(s: *Stream, e: ErrorNamespace.Error) error{ReadFailed} {
            s.failure = e;
            if (s.source == .entry) {
                const at = s.source.entry.at;
                at.named.passOver(s.gpa, at.oid, e) catch return error.ReadFailed; // `failure` says it already
            }
            return error.ReadFailed;
        }

        /// What an inflater's `ReadFailed` meant: a failed file read, or a
        /// stream that does not inflate.
        fn cause(s: *Stream) ErrorNamespace.Error {
            return switch (s.source) {
                // unreachable: a fixed reader has nothing to fail
                .memory => unreachable,
                .loose => |*l| looseInflateError(&l.inflating.file_reader),
                .entry => |*e| if (e.mapped) error.CorruptPackEntry else e.file_reader.err orelse error.CorruptPackEntry,
            };
        }

        /// The error for a stream that ended before its header's length.
        fn short(s: *Stream) ErrorNamespace.Error {
            return switch (s.source) {
                // unreachable: the bytes held are exactly `size`
                .memory => unreachable,
                .loose => error.CorruptLooseObject,
                .entry => error.CorruptPackEntry,
            };
        }

        /// Check that the stored object ends where its header said.
        fn finish(s: *Stream) ErrorNamespace.Error!void {
            switch (s.source) {
                .memory => {},
                .loose => |*l| try l.inflating.end(),
                .entry => |*e| {
                    _ = e.inflate.interface.peekByte() catch |x| switch (x) {
                        error.EndOfStream => return,
                        error.ReadFailed => return s.cause(),
                    };
                    return error.CorruptPackEntry;
                },
            }
        }

        fn hold(s: *Stream, t: object.Type, bytes: []u8) void {
            s.type = t;
            s.size = bytes.len;
            s.source = .{ .memory = .{ .bytes = bytes, .reader = .fixed(bytes) } };
        }
    };

    /// Open the object named `oid` for reading, whatever its length: git's
    /// `open_istream`. A loose object and a pack's whole entry are inflated
    /// as they are read, with no more held than the stream's buffers; a
    /// delta is resolved whole first, within `Options.max_object_bytes`
    /// (`error.ObjectTooLarge` past it), as git falls back to its in-core
    /// reader -- no pack relic or git writes deltifies a blob past
    /// `core.bigFileThreshold`. Looking up, re-scanning and asking a
    /// promisor are as `read` does them, and an entry whose damage shows as
    /// it is opened is passed over as `read` passes over one; damage met
    /// later fails the stream, and the next one opened reads another copy.
    /// The stream is the caller's to `close`.
    pub fn stream(odb: *Odb, io: Io, oid: Oid) ErrorNamespace.Error!*Stream {
        while (true) {
            var location = try odb.find(io, oid);
            return odb.streamAt(io, &location) catch |err| {
                if (location != .in_pack) return err;
                try odb.passOver(location.in_pack, err);
                continue;
            };
        }
    }

    /// An object read whole, or open for reading: `readOrStream`.
    pub const ReadOrStream = union(enum) {
        /// The bytes are the caller's.
        whole: Read,
        /// The caller's to `close`.
        stream: *Stream,
    };

    /// The object named `oid` read whole where it is at most `limit` bytes
    /// long, else opened as `stream` opens it: one lookup for a caller that
    /// reads its objects whole up to a length, git's
    /// `core.bigFileThreshold`, and streams the rest. A delta is read whole
    /// whatever its length, within `Options.max_object_bytes`, as `stream`
    /// makes one whole.
    pub fn readOrStream(odb: *Odb, io: Io, oid: Oid, limit: u64) ErrorNamespace.Error!ReadOrStream {
        while (true) {
            var location = try odb.find(io, oid);
            if (location == .in_pack) {
                const at = location.in_pack;
                return odb.readOrStreamPacked(io, at, limit) catch |err| {
                    try odb.passOver(at, err);
                    continue;
                };
            }
            return odb.readOrStreamAt(io, &location, limit);
        }
    }

    /// `readOrStream` of the object at `location`, which it takes.
    fn readOrStreamAt(odb: *Odb, io: Io, location: *Location, limit: u64) ErrorNamespace.Error!ReadOrStream {
        switch (location.*) {
            .empty_tree => return .{ .whole = .{ .type = .tree, .bytes = try odb.backendData().gpa.alloc(u8, 0) } },
            .held => |found| {
                if (found.bytes.len > limit) return .{ .stream = try odb.streamAt(io, location) };
                return .{ .whole = .{ .type = found.type, .bytes = try odb.backendData().gpa.dupe(u8, found.bytes) } };
            },
            .loose => |*file| {
                var close = true;
                defer if (close) file.deinit(io);
                var input: [loose_input_bytes]u8 = undefined;
                var window: [inflate_window_bytes]u8 = undefined;
                var inflating: LooseInflate = undefined;
                try inflating.start(io, file.borrow().*, &input, &window);
                if (inflating.header.size > limit) {
                    // The stream reads the file again from its start: the
                    // reads are positional. It takes the file.
                    close = false;
                    return .{ .stream = try odb.streamAt(io, location) };
                }
                const gpa = odb.backendData().gpa;
                const bytes = try gpa.alloc(u8, try odb.wholeLength(inflating.header.size));
                errdefer gpa.free(bytes);
                try inflating.body(bytes);
                return .{ .whole = .{ .type = inflating.header.type, .bytes = bytes } };
            },
            .in_pack => |at| return odb.readOrStreamPacked(io, at, limit),
        }
    }

    fn readOrStreamPacked(odb: *Odb, io: Io, at: PackedObject, limit: u64) ErrorNamespace.Error!ReadOrStream {
        const entry = try at.named.pack.entryHeaderAt(io, at.offset);
        if (entry.kind == .object and entry.size > limit) {
            var location: Location = .{ .in_pack = at };
            return .{ .stream = try odb.streamAt(io, &location) };
        }
        const obj = try at.named.pack.readAt(io, at.offset, odb.packRead(at.named));
        return .{ .whole = .{ .type = obj.type, .bytes = obj.bytes } };
    }

    /// `stream` of the object at `location`, which it takes: a loose file
    /// is the stream's to close, on an error too.
    fn streamAt(odb: *Odb, io: Io, location: *Location) ErrorNamespace.Error!*Stream {
        const gpa = odb.backendData().gpa;
        const s = gpa.create(Stream) catch |err| {
            if (location.* == .loose) location.loose.deinit(io);
            return err;
        };
        errdefer gpa.destroy(s);
        s.* = .{
            .type = undefined,
            .size = undefined,
            .gpa = gpa,
            .interface = .{ .vtable = &Stream.vtable, .buffer = &s.buffer, .seek = 0, .end = 0 },
            .remaining = undefined,
            .source = undefined,
            .buffer = undefined,
        };
        switch (location.*) {
            .empty_tree => s.hold(.tree, try gpa.alloc(u8, 0)),
            // The stream's own copy: what is held may be dropped before it.
            .held => |found| s.hold(found.type, try gpa.dupe(u8, found.bytes)),
            .loose => |*file| {
                s.source = .{ .loose = .{ .file = file.move(), .inflating = undefined, .input = undefined, .window = undefined } };
                const l = &s.source.loose;
                l.inflating.start(io, l.file.borrow().*, &l.input, &l.window) catch |err| {
                    l.file.deinit(io);
                    return err;
                };
                s.type = l.inflating.header.type;
                s.size = l.inflating.header.size;
            },
            .in_pack => |at| {
                const p = &at.named.pack;
                const entry = try p.entryHeaderAt(io, at.offset);
                switch (entry.kind) {
                    .object => |t| {
                        s.type = t;
                        s.size = entry.size;
                        s.source = .{ .entry = undefined };
                        const e = &s.source.entry;
                        e.at = at;
                        e.mapped = p.memory != null;
                        const input: *Io.Reader = if (p.memory) |mem| blk: {
                            e.fixed = .fixed(pack.mappedFrom(mem, entry.data_at) orelse return error.TruncatedPack);
                            break :blk &e.fixed;
                        } else blk: {
                            e.file_reader = store_input.objectFile(io, p.file.borrow().*, &e.input);
                            e.file_reader.seekTo(entry.data_at) catch |x| return switch (x) {
                                error.EndOfStream => error.TruncatedPack,
                                error.ReadFailed => e.file_reader.err orelse error.ReadFailed,
                                else => |other| other,
                            };
                            break :blk &e.file_reader.interface;
                        };
                        e.inflate = warp.Inflate.Reader.init(input, &e.window, .{}) catch aegis.assert.never("zlib's default window, and the buffer holds it and a read");
                    },
                    .ofs_delta, .ref_delta => {
                        const obj = try p.readAt(io, at.offset, odb.packRead(at.named));
                        s.hold(obj.type, obj.bytes);
                    },
                }
            },
        }
        s.remaining = s.size;
        // A loose file's end is checked here when there is no read to
        // check it; anything held whole has none to check.
        if (s.size == 0) s.finish() catch |err| {
            s.release(io);
            return err;
        };
        return s;
    }

    /// How a pack is read for `read`, `readInto` and `stream`: through the
    /// delta-base cache, nothing longer than `Options.max_object_bytes`, a
    /// damaged base from its other copies.
    fn packRead(odb: *Odb, named: *const storage.NamedPack) pack.Pack.ReadOptions {
        return .{
            .cache = &odb.backendData().cache,
            .pack_id = named.id,
            .max_bytes = odb.backendData().options.max_object_bytes.convert(u64).raw(),
            .elsewhere = &odb.elsewhere,
        };
    }

    /// How many damaged bases are read one for another before the first is
    /// given up: two packs, each with the other's base damaged, name each
    /// other's without end.
    const max_elsewhere_depth = 8;

    /// The object at `offset` in `p`, one of this database's packs, from
    /// another copy of it: `Pack.Elsewhere`.
    fn readElsewhere(from: *pack.Pack.Elsewhere, io: Io, p: *pack.Pack, offset: u64, err: pack.Error) pack.Error!pack.Object {
        const odb: *Odb = @fieldParentPtr("elsewhere", from);
        const named: *storage.NamedPack = @fieldParentPtr("pack", p); // only `packRead` names `elsewhere`, for a NamedPack's
        const data = odb.backendData();
        if (data.elsewhere_depth == max_elsewhere_depth) return err;
        data.elsewhere_depth += 1;
        defer data.elsewhere_depth -= 1;
        // A base is the object of its name, whatever replaces it.
        const followed = odb.pauseReplacements();
        defer odb.resumeReplacements(followed);
        const found = odb.readBesides(io, named, offset, err) catch |other| return switch (other) {
            error.OutOfMemory => error.OutOfMemory,
            error.Canceled => error.Canceled,
            // What was wrong first is what is wrong.
            else => err,
        };
        return .{ .type = found.type, .bytes = found.bytes };
    }

    /// The object at `offset` in `named`, where it failed as `err`, as
    /// `read` finds it without that entry.
    fn readBesides(odb: *Odb, io: Io, named: *storage.NamedPack, offset: u64, err: pack.Error) ErrorNamespace.Error!Read {
        const gpa = odb.backendData().gpa;
        const oid = (try named.nameAt(gpa, offset)) orelse return err;
        try named.passOver(gpa, oid, err);
        return odb.read(io, oid);
    }

    /// Look for the object at `at`, whose entry failed as `err`, elsewhere
    /// from now on; or `err`, where that does not say it is damaged.
    fn passOver(odb: *Odb, at: PackedObject, err: ErrorNamespace.Error) ErrorNamespace.Error!void {
        return at.named.passOver(odb.backendData().gpa, at.oid, err);
    }

    /// Why no copy of `oid` is found: what its entry in a pack failed as,
    /// when one did, and otherwise that there is none.
    fn absence(odb: *const Odb, oid: Oid) ErrorNamespace.Error {
        for (odb.backendData().sources.items) |source| {
            for (source.packs.items) |named| {
                if (named.damaged.get(oid)) |err| return err;
            }
        }
        return error.ObjectNotFound;
    }

    /// Ask the promisor for `oid`, which no copy here gives; what a damaged
    /// one failed as is the error where the promisor does not give it.
    fn fetchAbsent(odb: *Odb, io: Io, oid: Oid) ErrorNamespace.Error!void {
        odb.fetchMissing(io, &.{oid}) catch |err| switch (err) {
            error.PromisorFetchFailed => return switch (odb.absence(oid)) {
                error.ObjectNotFound => err,
                else => |why| why,
            },
            else => |e| return e,
        };
    }

    /// An object's entry in one of the packs.
    const PackedObject = struct { named: *storage.NamedPack, offset: u64, oid: Oid };

    /// Where an object is, as `read`, `readInto` and `stream` open it.
    const Location = union(enum) {
        /// The empty tree, which no file need hold.
        empty_tree,
        /// In memory, where `holdWrites` keeps it.
        held: Held.Object,
        /// In this pack, its entry at this offset.
        in_pack: PackedObject,
        /// Loose, this file, open: the caller's.
        loose: fs.OwnedFile,
    };

    /// Where the object named `oid` is. On a miss the pack directories are
    /// scanned again once, and a promisor asked; then it is
    /// `error.ObjectNotFound`, or what the damaged entry of it failed as.
    fn find(odb: *Odb, io: Io, name: Oid) ErrorNamespace.Error!Location {
        // git looks the empty tree up by the name asked for.
        if (odb.isEmptyTree(name)) return .empty_tree;
        const oid = try odb.replacementOf(io, name);
        if (try odb.findOnce(io, oid)) |found| return found;
        try odb.refresh(io);
        if (try odb.findOnce(io, oid)) |found| return found;
        if (odb.lazy != null) {
            try odb.fetchAbsent(io, oid);
            if (try odb.findOnce(io, oid)) |found| return found;
        }
        return odb.absence(oid);
    }

    /// What is in memory first, which costs nothing to ask, then the packs,
    /// then the loose objects, as git looks: a name is its
    /// content, so where it is found does not change what is read, and in a
    /// packed repository a loose lookup first is a failed `open` for every
    /// object.
    fn findOnce(odb: *Odb, io: Io, oid: Oid) ErrorNamespace.Error!?Location {
        if (odb.heldObject(oid)) |found| return .{ .held = found };
        for (odb.backendData().sources.items) |source| {
            const located = (try source.findPack(oid, &odb.stats)) orelse continue;
            return .{ .in_pack = .{ .named = source.packs.items[located.at], .offset = located.offset, .oid = oid } };
        }
        return .{ .loose = (try odb.openLoose(io, oid)) orelse return null };
    }

    /// The loose file of `oid` in the first source holding one, open, or
    /// `null`.
    fn openLoose(odb: *const Odb, io: Io, oid: Oid) ErrorNamespace.Error!?fs.OwnedFile {
        var path_buf: [hash.max_hex_len + 2]u8 = undefined;
        const path = odb.loosePath(oid, &path_buf);
        for (odb.backendData().sources.items) |source| {
            return fs.OwnedFile.init(source.directory().openFile(io, path, .{}) catch |err| switch (err) {
                error.FileNotFound, error.NotDir => continue,
                else => |e| return e,
            });
        }
        return null;
    }

    /// The loose object `oid`, wherever a pack holds it too, or `null`.
    fn readLoose(odb: *Odb, io: Io, oid: Oid) ErrorNamespace.Error!?Read {
        var file = (try odb.openLoose(io, oid)) orelse return null;
        defer file.deinit(io);
        return try odb.readLooseFile(io, file.borrow().*);
    }

    fn readLooseFile(odb: *const Odb, io: Io, file: Io.File) ErrorNamespace.Error!Read {
        var input: [loose_input_bytes]u8 = undefined;
        var window: [inflate_window_bytes]u8 = undefined;
        var inflating: LooseInflate = undefined;
        try inflating.start(io, file, &input, &window);
        const gpa = odb.backendData().gpa;
        const bytes = try gpa.alloc(u8, try odb.wholeLength(inflating.header.size));
        errdefer gpa.free(bytes);
        try inflating.body(bytes);
        return .{ .type = inflating.header.type, .bytes = bytes };
    }

    /// `size` as the length of an object read whole: `error.ObjectTooLarge`
    /// past `Options.max_object_bytes` or the address space.
    fn wholeLength(odb: *const Odb, size: u64) ErrorNamespace.Error!usize {
        if (odb.tooLarge(size)) return error.ObjectTooLarge;
        return std.math.cast(usize, size) orelse error.ObjectTooLarge;
    }

    /// What an inflater needs past its window: zlib's 32 KiB and the
    /// decoder's room.
    const inflate_window_bytes = (1 << 15) + 4096;
    /// Most loose blobs fit this read, including the zlib trailer. A tiny
    /// input buffer made the body cache pay several syscalls for the single
    /// inflate it was meant to save.
    const loose_input_bytes = 16 * 1024;

    /// A loose object's file, inflating: its header read by `start`, its
    /// body next from `inflate.interface`. It stays where `start` put it,
    /// which its readers point into. Public as `Stream.Backing` holds one;
    /// only this file starts and reads it.
    pub const LooseInflate = struct {
        file_reader: Io.File.Reader,
        inflate: warp.Inflate.Reader,
        header: object.Header,

        /// Begin inflating `file`, read ahead into `input`, with `window`
        /// (`inflate_window_bytes`) the inflater's.
        fn start(l: *LooseInflate, io: Io, file: Io.File, input: []u8, window: []u8) ErrorNamespace.Error!void {
            l.file_reader = store_input.objectFile(io, file, input);
            l.inflate = warp.Inflate.Reader.init(&l.file_reader.interface, window, .{}) catch aegis.assert.never("zlib's default window, and the buffer holds it and a read");
            const r = &l.inflate.interface;
            const head = r.peekDelimiterInclusive(0) catch |err| return switch (err) {
                error.ReadFailed => looseInflateError(&l.file_reader),
                error.EndOfStream, error.StreamTooLong => error.CorruptLooseObject,
            };
            const parsed = object.parseHeader(head) catch return error.CorruptLooseObject;
            r.toss(parsed.len);
            l.header = parsed.header;
            // A size worth the look at the file's own: one its bytes cannot
            // inflate to is refused before the body has memory.
            if (l.header.size > claimed.first_room and l.header.size > claimed.mostInflated(try file.length(io))) return error.CorruptLooseObject;
        }

        /// The body into `out`, which is exactly the header's length, and
        /// the end checked (`end`).
        fn body(l: *LooseInflate, out: []u8) ErrorNamespace.Error!void {
            l.inflate.interface.readSliceAll(out) catch |err| return switch (err) {
                error.ReadFailed => looseInflateError(&l.file_reader),
                error.EndOfStream => error.CorruptLooseObject,
            };
            try l.end();
        }

        /// Refuse more inflated bytes than the header said, and bytes after
        /// the zlib stream, as git does ("garbage at end of loose object").
        fn end(l: *LooseInflate) ErrorNamespace.Error!void {
            _ = l.inflate.interface.peekByte() catch |err| switch (err) {
                error.EndOfStream => return looseEnd(&l.file_reader),
                error.ReadFailed => return looseInflateError(&l.file_reader),
            };
            return error.CorruptLooseObject;
        }
    };

    /// Refuse bytes after a loose object's zlib stream. The inflater reads
    /// its input to the end of the stream's checksum and no further.
    fn looseEnd(file_reader: *Io.File.Reader) ErrorNamespace.Error!void {
        _ = file_reader.interface.peekByte() catch |err| switch (err) {
            error.EndOfStream => return,
            error.ReadFailed => return file_reader.err orelse error.ReadFailed,
        };
        return error.CorruptLooseObject;
    }

    // The inflater's ReadFailed can mean bad zlib or a failed file read.
    // Only the latter has a cause on the file reader.
    fn looseInflateError(reader: *const Io.File.Reader) ErrorNamespace.Error {
        return reader.err orelse error.CorruptLooseObject;
    }

    /// The type and length of `oid`, with no body inflated where the object
    /// is packed and with only its header inflated where it is loose.
    pub fn readHeader(odb: *Odb, io: Io, oid: Oid) ErrorNamespace.Error!object.Header {
        if (odb.isEmptyTree(oid)) return .{ .type = .tree, .size = 0 };
        return (try odb.readHeaderForPack(io, try odb.replacementOf(io, oid), 0)).header;
    }

    /// `oid` with its tags followed: to anything else (`.any`), a commit, or
    /// a tree (a commit gives its own). Null when it ends at another type,
    /// which `.any` never does; `error.ObjectNotFound` when an object on
    /// the way is missing. The tree a commit gives is not looked for.
    pub fn peelTo(odb: *Odb, io: Io, oid: Oid, want: PeelWant) PeelError!?Oid {
        const gpa = odb.allocator();
        var at = oid;
        for (0..max_tag_depth + 1) |_| {
            switch ((try odb.readHeader(io, at)).type) {
                .tag => {},
                .commit => {
                    if (want != .tree) return at;
                    const found = try odb.read(io, at);
                    defer gpa.free(found.bytes);
                    var commit = try object.Commit.parse(gpa, odb.objectFormat(), found.bytes);
                    defer commit.deinit();
                    return commit.tree;
                },
                .tree => return if (want == .commit) null else at,
                .blob => return if (want == .any) at else null,
            }
            const found = try odb.read(io, at);
            defer gpa.free(found.bytes);
            var tag = try object.Tag.parse(gpa, odb.objectFormat(), found.bytes);
            defer tag.deinit();
            at = tag.target;
        }
        return error.TagDepthExceeded;
    }

    /// What `path` names in `tree`, `/`-separated, as git's `get_tree_entry`
    /// finds it. Null when nothing does, or when `tree` or a part before the
    /// last is not a tree. Empty is the tree itself, which is not read; one
    /// trailing slash asks for a tree.
    pub fn treeEntry(odb: *Odb, io: Io, tree: Oid, path: []const u8) TreeEntryError!?TreeEntry {
        var at: TreeEntry = .{ .mode = .tree, .oid = tree };
        var rest = path;
        while (rest.len != 0) {
            const found = try odb.read(io, at.oid);
            defer odb.allocator().free(found.bytes);
            if (found.type != .tree) return null;
            var entries = object.Tree.parse(odb.objectFormat(), found.bytes).iterate();
            // The first entry whose name is `rest`, or `rest` up to a slash:
            // a name git let hold a slash is met as git meets it.
            at = while (try entries.next()) |entry| {
                if (!std.mem.startsWith(u8, rest, entry.name)) continue;
                if (entry.name.len == rest.len) return .{ .mode = entry.mode, .oid = entry.oid };
                if (rest[entry.name.len] != '/') continue;
                if (!entry.mode.isTree()) return null;
                rest = rest[entry.name.len + 1 ..];
                break .{ .mode = entry.mode, .oid = entry.oid };
            } else return null;
        }
        return at;
    }

    /// git's in-memory source (`odb/source-inmemory.c`): the empty tree is
    /// an object every database has, read from no file.
    fn isEmptyTree(odb: *const Odb, oid: Oid) bool {
        return oid.kind == odb.hashKind() and oid.eql(odb.hashKind().emptyTree());
    }

    /// Where an object is kept, beyond its header: what git's
    /// `%(objectsize:disk)` and `%(deltabase)` report.
    pub const Placement = struct {
        /// The bytes it takes where it is kept: the loose file, or its pack
        /// entry from its header to the next entry; none for one that is in
        /// memory alone.
        disk_size: u64,
        /// The object a packed delta is made against, `null` for a whole
        /// object or a loose one.
        delta_base: ?Oid,
    };

    /// Where `oid` is kept, looking in the packs first, as git does.
    pub fn placement(odb: *Odb, io: Io, asked: Oid) ErrorNamespace.Error!Placement {
        const oid = try odb.replacementOf(io, asked);
        for (odb.backendData().sources.items) |source| {
            const located = (try source.findPack(oid, &odb.stats)) orelse continue;
            const named = source.packs.items[located.at];
            const gpa = odb.backendData().gpa;
            const entry = named.pack.entryHeaderAt(io, located.offset) catch |err| {
                try named.passOver(gpa, oid, err);
                return odb.placement(io, asked);
            };
            const base: ?Oid = switch (entry.kind) {
                .object => null,
                .ofs_delta => |back| try named.nameAt(gpa, std.math.sub(u64, located.offset, back) catch return error.BadDeltaOffset),
                .ref_delta => |name| name,
            };
            const end = (try named.entryOrder(gpa)).endOf(located.offset);
            return .{ .disk_size = std.math.sub(u64, end, located.offset) catch return error.TruncatedPack, .delta_base = base };
        }
        var path_buf: [hash.max_hex_len + 2]u8 = undefined;
        const path = odb.loosePath(oid, &path_buf);
        for (odb.backendData().sources.items) |source| {
            const stat = source.directory().statFile(io, path, .{}) catch |err| switch (err) {
                error.FileNotFound, error.NotDir => continue,
                else => |e| return e,
            };
            return .{ .disk_size = stat.size, .delta_base = null };
        }
        if (odb.heldObject(oid) != null) return .{ .disk_size = 0, .delta_base = null };
        return odb.absence(oid);
    }

    /// The header of `oid` from the first pack that holds it, or `null`
    /// when none does; no loose copy is looked for, but where the entry or
    /// one it stands on is damaged, the object is read for its header, as
    /// `read` reads it.
    fn packedHeader(odb: *Odb, io: Io, oid: Oid) ErrorNamespace.Error!?object.Header {
        for (odb.backendData().sources.items) |source| {
            const located = (try source.findPack(oid, &odb.stats)) orelse continue;
            return source.packs.items[located.at].pack.headerAt(io, located.offset) catch |err| {
                if (!pack.isDamage(err)) return err;
                const followed = odb.pauseReplacements();
                defer odb.resumeReplacements(followed);
                const found = try odb.read(io, oid);
                defer odb.backendData().gpa.free(found.bytes);
                return .{ .type = found.type, .size = found.bytes.len };
            };
        }
        return null;
    }

    /// Where `oid`'s whole object is in the first pack that holds it, for
    /// `Pack.inflate`; `null` when no pack holds it, or it is a delta
    /// there or damaged, which `read` sees to.
    fn locateWhole(odb: *Odb, io: Io, oid: Oid) ErrorNamespace.Error!?PackedAt {
        for (odb.backendData().sources.items) |source| {
            const located = (try source.findPack(oid, &odb.stats)) orelse continue;
            const named = source.packs.items[located.at];
            const p = &named.pack;
            const entry = p.entryHeaderAt(io, located.offset) catch |err| {
                try named.passOver(odb.backendData().gpa, oid, err);
                return null;
            };
            return switch (entry.kind) {
                .object => |t| .{ .pack = p, .type = t, .at = entry.data_at, .size = entry.size },
                .ofs_delta, .ref_delta => null,
            };
        }
        return null;
    }

    const PackHeader = struct {
        header: object.Header,
        /// A loose body retained while reading its header, when it fit the
        /// caller's remaining cache budget.
        bytes: ?[]u8 = null,
        /// Whether the header came from a loose object, which is where its
        /// body is then read from too.
        loose: bool = false,
    };

    /// The pack ordering pass has already opened a loose object. When its
    /// body fits `cache_available`, finish that inflate and hand the body to
    /// the write pass rather than opening and inflating it again.
    fn readHeaderForPack(odb: *Odb, io: Io, oid: Oid, cache_available: usize) ErrorNamespace.Error!PackHeader {
        if (try odb.tryReadHeaderForPack(io, oid, cache_available)) |found| return found;
        try odb.refresh(io);
        if (try odb.tryReadHeaderForPack(io, oid, cache_available)) |found| return found;
        if (odb.lazy != null) {
            try odb.fetchAbsent(io, oid);
            if (try odb.tryReadHeaderForPack(io, oid, cache_available)) |found| return found;
        }
        return odb.absence(oid);
    }

    /// The packs first, then the loose objects, as `findOnce` looks: a
    /// packed object costs no failed `open`.
    fn tryReadHeaderForPack(odb: *Odb, io: Io, oid: Oid, cache_available: usize) ErrorNamespace.Error!?PackHeader {
        if (try odb.packedHeader(io, oid)) |header| return .{ .header = header };
        const want: LooseWant = if (cache_available == 0) .header else .{ .cache = cache_available };
        const found = (try odb.readLooseFor(io, oid, want)) orelse return null;
        return .{ .header = found.header, .bytes = found.bytes, .loose = true };
    }

    /// What `readLooseFor` reads besides the header.
    const LooseWant = union(enum) {
        /// Nothing.
        header,
        /// The body, into this buffer, which is exactly its size. A body
        /// of any other size is `error.CorruptLooseObject`.
        into: []u8,
        /// The body, allocated, when it is at most this many bytes.
        cache: usize,
        /// The body, into this list, cleared and grown as needed.
        list: *std.ArrayList(u8),
    };

    const LooseFound = struct {
        header: object.Header,
        /// The allocated body, for `.cache`.
        bytes: ?[]u8 = null,
    };

    /// The loose object `oid`'s header, and its body as `want` says, or
    /// `null` when no source holds it loose. One in memory (`holdWrites`)
    /// is as good as loose: no pack holds it.
    ///
    /// With `.header` and `.into` this allocates nothing and touches nothing
    /// of the database but its sources' directory handles, so pack-writing
    /// tasks call it concurrently; `.cache` and `.list` allocate, and are
    /// the calling task's.
    fn readLooseFor(odb: *const Odb, io: Io, oid: Oid, want: LooseWant) ErrorNamespace.Error!?LooseFound {
        if (odb.heldObject(oid)) |found| return try odb.readHeldFor(found, want);
        var file = (try odb.openLoose(io, oid)) orelse return null;
        defer file.deinit(io);
        return try odb.readLooseFrom(io, file.borrow().*, want);
    }

    /// `readLooseFor` of an object in memory.
    fn readHeldFor(odb: *const Odb, found: Held.Object, want: LooseWant) ErrorNamespace.Error!LooseFound {
        const gpa = odb.backendData().gpa;
        const header: object.Header = .{ .type = found.type, .size = found.bytes.len };
        switch (want) {
            .header => {},
            .cache => |available| if (available != 0 and found.bytes.len <= available) {
                return .{ .header = header, .bytes = try gpa.dupe(u8, found.bytes) };
            },
            .into => |buffer| {
                if (buffer.len != found.bytes.len) return error.CorruptLooseObject;
                @memcpy(buffer, found.bytes);
            },
            .list => |list| {
                list.clearRetainingCapacity();
                try list.appendSlice(gpa, found.bytes);
            },
        }
        return .{ .header = header };
    }

    /// `readLooseFor` of the loose file `file`.
    fn readLooseFrom(odb: *const Odb, io: Io, file: Io.File, want: LooseWant) ErrorNamespace.Error!LooseFound {
        // Both buffers live on the stack: a pack write asks for tens of
        // thousands of headers in a row, and an allocation for each was a
        // measurable share of it.
        var input_buffer: [loose_input_bytes]u8 = undefined;
        if (want == .header) {
            // The zlib header, the first block's and the object's own fit a
            // kilobyte whatever the object's size.
            var header_reader = store_input.objectFile(io, file, input_buffer[0..1024]);
            return .{ .header = try looseHeader(&header_reader) };
        }
        var window: [inflate_window_bytes]u8 = undefined;
        var inflating: LooseInflate = undefined;
        try inflating.start(io, file, &input_buffer, &window);
        const header = inflating.header;
        const gpa = odb.backendData().gpa;
        const body: []u8 = switch (want) {
            .header => unreachable,
            .cache => |available| blk: {
                if (available == 0 or header.size > available) return .{ .header = header };
                break :blk try gpa.alloc(u8, @intCast(header.size));
            },
            .into => |buffer| blk: {
                if (header.size != buffer.len) return error.CorruptLooseObject;
                break :blk buffer;
            },
            .list => |list| blk: {
                const len = try odb.wholeLength(header.size);
                list.clearRetainingCapacity();
                try list.resize(gpa, len);
                break :blk list.items;
            },
        };
        errdefer if (want == .cache) gpa.free(body);
        try inflating.body(body);
        return .{ .header = header, .bytes = if (want == .cache) body else null };
    }

    /// A loose object's header, with no more of it inflated than the
    /// header's own bytes and what decodes with them: the decoder writes
    /// straight into a buffer the size of the longest header, rather than
    /// filling its window.
    fn looseHeader(file_reader: *Io.File.Reader) ErrorNamespace.Error!object.Header {
        var decoder: warp.Decompressor = .init;
        var head: [64]u8 = undefined;
        const result = decoder.inflateReader(&file_reader.interface, &head, .{ .partial = true }) catch |err| return switch (err) {
            error.ReadFailed => looseInflateError(file_reader),
            else => error.CorruptLooseObject,
        };
        const parsed = object.parseHeader(head[0..result.out_len]) catch return error.CorruptLooseObject;
        return parsed.header;
    }

    /// Whether the database holds `oid`, without reading it.
    ///
    /// Does not refresh: a caller asking whether an object is present before
    /// writing it wants an answer, not a directory scan. The empty tree is
    /// there, as `read` reads it.
    pub fn exists(odb: *Odb, io: Io, oid: Oid) ErrorNamespace.Error!bool {
        if (odb.isEmptyTree(oid) or odb.heldObject(oid) != null) return true;
        var path_buf: [hash.max_hex_len + 2]u8 = undefined;
        const path = odb.loosePath(oid, &path_buf);
        for (odb.backendData().sources.items) |source| {
            if (try opening.exists(io, source.directory(), path)) return true;
        }
        return odb.isPacked(oid);
    }

    /// Whether the database holds a copy of `oid`, be it one whose entry in
    /// a pack is known damaged, which `exists` counts for none: for a
    /// caller that lets go what is not there, and is to be told of the
    /// damage as it reads the object.
    pub fn holds(odb: *Odb, io: Io, oid: Oid) ErrorNamespace.Error!bool {
        return try odb.exists(io, oid) or odb.absence(oid) != error.ObjectNotFound;
    }

    /// What every write asks, git's `odb_freshen_object`: whether a file of
    /// the database holds `oid`, its time set to now, so that a prune by age
    /// leaves the object a caller is about to name. A file whose time cannot
    /// be set holds nothing for a write -- one another process removed, or
    /// an alternate's that is not this user's -- and neither does a cruft
    /// pack, which gives each object a time of its own: the object is then
    /// written. A pack a fetch or a push under way holds counts, as whoever
    /// unpacks it leaves the object in the database. A loose file of this
    /// database's own is noted for `syncBatch` as one written is: whoever
    /// put it there may not have synced its name.
    fn freshen(odb: *Odb, io: Io, oid: Oid) ErrorNamespace.Error!bool {
        return odb.freshenIn(io, oid, .standing);
    }

    /// `freshen`, by the `counted` packs.
    fn freshenIn(odb: *Odb, io: Io, oid: Oid, counted: Counted) ErrorNamespace.Error!bool {
        for (odb.backendData().sources.items) |source| {
            for (source.packs.items) |named| {
                if (named.cruft) continue;
                if ((try named.find(oid)) == null) continue;
                if (!try odb.counts(io, source, named, counted)) continue;
                var name_buf: [Io.Dir.max_name_bytes]u8 = undefined;
                const name = disk_names.beside(&name_buf, named.name, ".pack") orelse continue;
                if (try touch(io, source.packDirectory().?, name)) return true;
            }
        }
        var path_buf: [hash.max_hex_len + 2]u8 = undefined;
        const path = odb.loosePath(oid, &path_buf);
        for (odb.backendData().sources.items) |source| {
            const stat = source.directory().statFile(io, path, .{}) catch |err| switch (err) {
                error.FileNotFound, error.NotDir => continue,
                else => |e| return e,
            };
            if (stat.kind != .file or !try touch(io, source.directory(), path)) continue;
            if (source.writable) odb.noteLooseName(oid);
            return true;
        }
        return false;
    }

    /// Set the time of the file at `path` to now; whether it could be.
    fn touch(io: Io, dir: Io.Dir, path: []const u8) Io.Cancelable!bool {
        fs.setTimestamps(io, dir, path, .{ .access_timestamp = .now, .modify_timestamp = .now }) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => return false,
        };
        return true;
    }

    /// Errors from resolving an abbreviated name.
    pub const PrefixError = error{
        /// Two or more objects begin with those digits.
        AmbiguousPrefix,
        /// None do.
        ObjectNotFound,
    } || ErrorNamespace.Error;

    /// The one object whose name begins with `prefix`.
    ///
    /// Loose objects and every pack are searched. This is what turns a short
    /// name a person typed into a name, its digits in either case; nothing
    /// else in the package accepts an abbreviation. On a miss the pack
    /// directories are scanned again once, as `read` scans them.
    pub fn findPrefix(odb: *Odb, io: Io, prefix: []const u8) PrefixError!Oid {
        if (!odb.isPrefix(prefix)) return error.ObjectNotFound;
        // What another program wrote since the directory was listed counts.
        odb.backendData().loose_list.forget(fanOf(prefix));
        return odb.findPrefixOpen(io, prefix) catch |err| switch (err) {
            error.ObjectNotFound => {
                try odb.refresh(io);
                return odb.findPrefixOpen(io, prefix);
            },
            else => |e| return e,
        };
    }

    /// Whether `prefix` is two digits of an object's name or more.
    fn isPrefix(odb: *const Odb, prefix: []const u8) bool {
        if (prefix.len < 2 or prefix.len > odb.backendData().kind.hexLen()) return false;
        for (prefix) |c| if (!std.ascii.isHex(c)) return false;
        return true;
    }

    /// The fan-out directory of the names `prefix`, two digits or more,
    /// begins.
    fn fanOf(prefix: []const u8) u8 {
        return percent.hexPair(prefix[0], prefix[1]) orelse aegis.assert.never("isPrefix found two hex digits");
    }

    /// `findPrefix` among the loose objects and the packs known here, with
    /// no other scan on a miss: for a caller shortening the names of
    /// objects it may not hold, for whom a miss is an answer. Each fan-out
    /// directory is listed once between two scans of the packs, as git
    /// lists it.
    pub fn findPrefixOpen(odb: *Odb, io: Io, prefix: []const u8) PrefixError!Oid {
        if (!odb.isPrefix(prefix)) return error.ObjectNotFound;
        var found: ?Oid = null;
        for (try odb.looseIn(io, fanOf(prefix))) |oid| {
            if (!oid.startsWithHex(prefix)) continue;
            if (found) |f| {
                if (!f.eql(oid)) return error.AmbiguousPrefix;
            } else found = oid;
        }
        for (odb.heldIn(fanOf(prefix))) |oid| {
            if (!oid.startsWithHex(prefix)) continue;
            if (found) |f| {
                if (!f.eql(oid)) return error.AmbiguousPrefix;
            } else found = oid;
        }
        for (odb.backendData().sources.items) |source| {
            for (source.packs.items) |named| {
                const p = &named.pack;
                const hit = p.index.findPrefix(prefix) catch |err| switch (err) {
                    error.AmbiguousPrefix => return error.AmbiguousPrefix,
                    else => |e| return e,
                };
                if (hit) |oid| {
                    if (found) |f| {
                        if (!f.eql(oid)) return error.AmbiguousPrefix;
                    } else found = oid;
                }
            }
        }
        return found orelse error.ObjectNotFound;
    }

    /// The loose objects in the fan-out directory `fan` of every source,
    /// listed when it has not been. Lent until one is written or the packs
    /// are scanned.
    fn looseIn(odb: *Odb, io: Io, fan: u8) ErrorNamespace.Error![]const Oid {
        const data = odb.backendData();
        const list = &data.loose_list;
        const names = &list.names[fan];
        if (list.listed.isSet(fan)) return names.items;
        errdefer names.clearRetainingCapacity();
        const dir_name = std.fmt.hex(fan);
        for (data.sources.items) |source| {
            var sub = (try opening.openDirectory(io, source.directory(), &dir_name)) orelse continue;
            defer sub.deinit(io);
            var it = sub.borrow().*.iterate();
            while (try it.next(io)) |entry| {
                if (entry.kind == .directory) continue;
                const oid = looseFileOid(data.kind, &dir_name, entry.name) orelse continue;
                try names.append(data.gpa, oid);
            }
        }
        list.listed.set(fan);
        return names.items;
    }

    /// Every object whose name begins with `prefix`, two digits or more, as
    /// a set the caller owns: what `findPrefix` finds ambiguous.
    pub fn listPrefix(odb: *Odb, io: Io, prefix: []const u8) ErrorNamespace.Error!Oid.Set {
        const data = odb.backendData();
        var set: Oid.Set = .empty;
        errdefer set.deinit(data.gpa);
        if (!odb.isPrefix(prefix)) return set;
        // What another program wrote since the directory was listed counts.
        data.loose_list.forget(fanOf(prefix));
        for (try odb.looseIn(io, fanOf(prefix))) |oid| {
            if (oid.startsWithHex(prefix)) try set.put(data.gpa, oid, {});
        }
        for (odb.heldIn(fanOf(prefix))) |oid| {
            if (oid.startsWithHex(prefix)) try set.put(data.gpa, oid, {});
        }
        for (data.sources.items) |source| {
            for (source.packs.items) |named| {
                var it = (try named.pack.index.iteratePrefix(prefix)) orelse continue;
                while (try it.next()) |found| {
                    if (!found.oid.startsWithHex(prefix)) break;
                    try set.put(data.gpa, found.oid, {});
                }
            }
        }
        return set;
    }

    /// Write a loose object and return its name.
    ///
    /// An object already in the database is not written again, which is what
    /// git does and what keeps `addAll` from rewriting a tree every frame:
    /// the file that holds it has its time set to now, as git's has. While
    /// `holdWrites` holds writes back the object is kept in memory instead.
    pub fn write(odb: *Odb, io: Io, t: object.Type, bytes: []const u8) ErrorNamespace.Error!Oid {
        const named = hash.Hasher.nameObject(odb.backendData().kind, odb.hashOptions(), t.name(), bytes);
        if (named.collision_attack) return error.CollisionAttack;
        const oid = named.oid;
        if (try odb.present(io, oid)) return oid;
        const data = odb.backendData();
        if (data.held) |*held| {
            const kept = try data.gpa.dupe(u8, bytes);
            errdefer data.gpa.free(kept);
            try held.add(data.gpa, oid, .{ .type = t, .bytes = kept });
            return oid;
        }
        try odb.writeLoose(io, t, bytes, oid, null);
        return oid;
    }

    /// Whether `oid` need not be written: it is in memory already, or a file
    /// holds it (`freshen`).
    fn present(odb: *Odb, io: Io, oid: Oid) ErrorNamespace.Error!bool {
        if (odb.heldObject(oid) == null and !try odb.freshen(io, oid)) return false;
        odb.stats.loose_present += 1;
        return true;
    }

    /// The object `oid` that `holdWrites` keeps in memory, lent.
    fn heldObject(odb: *const Odb, oid: Oid) ?Held.Object {
        const held = if (odb.backendData().held) |*held| held else return null;
        return held.objects.get(oid);
    }

    /// The names in memory whose first byte is `fan`, lent.
    fn heldIn(odb: *const Odb, fan: u8) []const Oid {
        return if (odb.backendData().held) |*held| held.names[fan].items else &.{};
    }

    /// Keep what is written from here on in memory: every reader of this
    /// database finds it, and nothing of it is on the disk until `writeHeld`
    /// puts it there, or ever, where `dropHeld` lets it go. A merge or a
    /// rebase may be tried so and its result read, and many small objects
    /// written so become one pack.
    ///
    /// This is each object of `write`, `writeStream` and of a pack begun with
    /// `beginPack` from here on, up to `Options.max_object_bytes` long. One a
    /// file holds already is not kept a second time. A pack received
    /// (`receivePack`) goes to the disk all the same, and so does what `own`
    /// and `makeDurable` are asked for by name.
    ///
    /// No ref and no index names an object that is in memory alone: while
    /// some are, `syncBatch`, which comes before either is written, is
    /// `error.ObjectsHeld`. Other programs, the filters and hooks this one
    /// runs among them, do not see them.
    ///
    /// Called again while writes are held, it changes nothing.
    pub fn holdWrites(odb: *Odb) void {
        const data = odb.backendData();
        if (data.held == null) data.held = .{};
    }

    /// How many objects are in memory alone, and how long their bodies are
    /// together: for a caller that writes them out by the megabyte.
    pub const HeldSize = struct { objects: usize = 0, bytes: u64 = 0 };

    /// What `holdWrites` keeps in memory now.
    pub fn heldSize(odb: *const Odb) HeldSize {
        const held = if (odb.backendData().held) |*held| held else return .{};
        return .{ .objects = held.objects.count(), .bytes = held.bytes };
    }

    /// Forget what is in memory alone, and hold no write back any more. An
    /// object read from there stays its reader's, and a stream open on one
    /// reads on.
    pub fn dropHeld(odb: *Odb) void {
        const data = odb.backendData();
        if (data.held) |*held| held.deinit(data.gpa);
        data.held = null;
    }

    /// How `writeHeld` puts objects on the disk.
    pub const HeldAs = enum {
        /// All in one pack, whose report comes back.
        pack,
        /// Each in a file of its own, as `write` leaves one.
        loose,
    };

    /// Put what `holdWrites` keeps in memory on the disk, and hold no write
    /// back any more. An object a file has come to hold since is left out;
    /// `null` when that is every one, or `as` is `.loose`. After an error
    /// everything is in memory still, and this may be called again. For the
    /// objects some commits reach and no others, `makeDurable` those commits,
    /// then `dropHeld`.
    pub fn writeHeld(odb: *Odb, io: Io, as: HeldAs) ErrorNamespace.Error!?pack.WriteReport {
        const data = odb.backendData();
        const held = if (data.held) |*held| held else return null;
        var arena_instance: std.heap.ArenaAllocator = .init(data.gpa);
        defer arena_instance.deinit();
        const arena = arena_instance.allocator();
        var entries: std.ArrayList(PackEntry) = .empty;
        for (&held.names) |*names| for (names.items) |oid| {
            if (!try odb.freshen(io, oid)) try entries.append(arena, .{ .oid = oid });
        };
        var report: ?pack.WriteReport = null;
        switch (as) {
            .loose => for (entries.items) |entry| {
                const found = held.objects.get(entry.oid) orelse aegis.assert.never("each name held has its object");
                try odb.writeLoose(io, found.type, found.bytes, entry.oid, null);
            },
            .pack => if (entries.items.len != 0) {
                const hints = try heldHints(arena, data.kind, held);
                for (entries.items) |*entry| entry.hint_hash = hints.get(entry.oid);
                var dir = try odb.openPackDirectory(io);
                defer dir.deinit(io);
                report = try odb.writePack(io, dir.borrow().*, entries.items, odb.packOptions());
                odb.stats.packed_written += entries.items.len;
                try odb.refresh(io);
            },
        }
        odb.dropHeld();
        return report;
    }

    /// Under which name each object is in a tree that is held too, as a hint
    /// of what it is a version of (`PackEntry.hint_hash`). A tree that does
    /// not parse gives those before the fault.
    fn heldHints(arena: Allocator, kind: Kind, held: *const Held) Allocator.Error!Oid.Map(u32) {
        var hints: Oid.Map(u32) = .empty;
        for (&held.names) |*names| for (names.items) |name| {
            const tree = held.objects.get(name) orelse continue;
            if (tree.type != .tree) continue;
            var entries = object.Tree.parse(kind, tree.bytes).iterate();
            while (entries.next() catch null) |entry| {
                if (!held.objects.contains(entry.oid)) continue;
                const slot = try hints.getOrPut(arena, entry.oid);
                if (!slot.found_existing) slot.value_ptr.* = nameHash(entry.name);
            }
        };
        return hints;
    }

    /// Whether `oid` is in this database's own objects, loose or packed,
    /// and not only in an alternate.
    pub fn existsOwn(odb: *Odb, io: Io, oid: Oid) ErrorNamespace.Error!bool {
        return odb.existsOwnIn(io, oid, .standing);
    }

    /// `existsOwn`, by the `counted` packs.
    fn existsOwnIn(odb: *Odb, io: Io, oid: Oid, counted: Counted) ErrorNamespace.Error!bool {
        const source = odb.writableSource();
        for (source.packs.items) |named| {
            if ((try named.find(oid)) == null) continue;
            if (try odb.counts(io, source, named, counted)) return true;
        }
        return odb.isLooseOwn(io, oid);
    }

    /// `existsOwn` as of the last scan of the packs, so that a packed object
    /// costs no call to the disk: for a caller that has just scanned them
    /// and asks of every object there is. One whose entry is damaged is held:
    /// a caller that goes on to read it is told.
    pub fn holdsOwn(odb: *Odb, io: Io, oid: Oid) ErrorNamespace.Error!bool {
        const source = odb.writableSource();
        if ((try source.findPack(oid, &odb.stats)) != null) return true;
        for (source.packs.items) |named| if (named.damaged.contains(oid)) return true;
        return odb.isLooseOwn(io, oid);
    }

    /// Whether a loose file of this database's own holds `oid`.
    fn isLooseOwn(odb: *Odb, io: Io, oid: Oid) ErrorNamespace.Error!bool {
        var path_buf: [hash.max_hex_len + 2]u8 = undefined;
        return opening.exists(io, odb.writableSource().directory(), odb.loosePath(oid, &path_buf));
    }

    /// Take `oid` into this database's own objects when only an alternate
    /// holds it, so that it stays readable here whatever becomes of the
    /// alternate: a repository that borrows another's objects owns what it
    /// cannot afford to lose. An object already here is left as it is.
    pub fn own(odb: *Odb, io: Io, oid: Oid) ErrorNamespace.Error!void {
        // A pack unpacked leaves an object an alternate holds to it.
        if (try odb.existsOwnIn(io, oid, .staying)) return;
        try odb.copyLoose(io, oid, null);
    }

    /// git's `force_object_loose`: `oid`, held in a pack, written as a loose
    /// object of this database's own directory with its file time set to
    /// `time`, as `repack -A` turns an unreachable object loose, or left at
    /// now when `null`, as `unpack-objects` writes one; `false` when a loose
    /// copy is there already, which is left as it is.
    pub fn loosen(odb: *Odb, io: Io, oid: Oid, time: ?i64) ErrorNamespace.Error!bool {
        var path_buf: [hash.max_hex_len + 2]u8 = undefined;
        odb.writableSource().directory().access(io, odb.loosePath(oid, &path_buf), .{}) catch |err| switch (err) {
            error.FileNotFound => {
                try odb.copyLoose(io, oid, time);
                return true;
            },
            else => |e| return e,
        };
        odb.noteLooseName(oid);
        return false;
    }

    /// `oid`, from wherever this database holds it, written as a loose
    /// object of its own directory with its file time set to `time`, or
    /// left at now when `null`: read whole, or past `core.bigFileThreshold`
    /// read from `stream` and deflated as it comes, never held, as git's
    /// unpack-objects writes a large blob.
    fn copyLoose(odb: *Odb, io: Io, oid: Oid, time: ?i64) ErrorNamespace.Error!void {
        // What is copied or kept is the object of its name.
        const followed = odb.pauseReplacements();
        defer odb.resumeReplacements(followed);
        const header = try odb.readHeader(io, oid);
        if (header.size <= odb.backendData().options.packing.big_file_bytes) {
            const found = try odb.read(io, oid);
            defer odb.backendData().gpa.free(found.bytes);
            return odb.writeLoose(io, found.type, found.bytes, oid, time);
        }
        const from = try odb.stream(io, oid);
        defer from.close(io);
        var to: ObjectStream = undefined;
        try odb.openStream(io, from.type, from.size, &to);
        defer to.deinit(io);
        to.time = time;
        to.copy = true;
        from.reader().streamExact64(to.writer(), from.size) catch |err| return switch (err) {
            error.ReadFailed => from.err() orelse error.ReadFailed,
            error.EndOfStream => error.CorruptLooseObject,
            error.WriteFailed => to.failure orelse error.WriteFailed,
        };
        // Bytes that hash to another name were not the object asked for.
        if (!(try to.finish(io)).eql(oid)) return error.ObjectNameMismatch;
    }

    /// What `unpackPack` is told beside the pack's name.
    pub const UnpackOptions = struct {
        /// The caller's tokens over the pack, which hold it until every
        /// object of it is stored, and hold nothing after. With none it
        /// takes one of its own.
        held: []retention.Token = &.{},
        /// Where a token that could not be released is noted; the pack then
        /// stays.
        warnings: ?*warning.Warnings = null,
    };

    /// The pack `pack-<name>` of this database's own, stored as git's
    /// `unpack-objects` stores what it receives: each object no loose file
    /// and no pack that stays (`Counted.staying`) holds, here or in an alternate,
    /// written loose -- what `unpack-objects` writes, its object store
    /// freshening what it has -- then the pack taken away. The pack is held
    /// by a token throughout, so that nobody counts on it, and of two
    /// unpacked at once each stores what only they hold. A pack another
    /// process has taken away holds nothing. A failure part way leaves the
    /// pack, every object still in it, as another's `.keep` beside it does.
    pub fn unpackPack(odb: *Odb, io: Io, name: Oid, options: UnpackOptions) ErrorNamespace.Error!void {
        const gpa = odb.backendData().gpa;
        const source = odb.writableSource();
        var base_buf: PackBaseName = undefined;
        const base = packBaseName(&base_buf, "pack", name);
        const p = for (source.packs.items) |named| {
            if (std.mem.eql(u8, named.name, base)) break &named.pack;
        } else return;
        const pack_dir = source.packDirectory() orelse return;
        var own_token: ?retention.Token = if (options.held.len == 0) try retention.Token.open(gpa, io, pack_dir, name) else null;
        defer if (own_token) |*token| token.deinit(io);
        for (0..p.index.count) |i| {
            const oid = try p.index.nameAt(@intCast(i));
            if (try odb.freshenIn(io, oid, .staying)) continue;
            _ = try odb.loosen(io, oid, null);
        }
        if (own_token) |*token| try token.finish(io, options.warnings);
        for (options.held) |*token| try token.finish(io, options.warnings);
        _ = try odb.removePacks(io, &.{base});
    }

    /// Writes `bytes`, named `oid`, as a loose object in this database's own
    /// objects, whatever an alternate holds.
    fn writeLoose(odb: *Odb, io: Io, t: object.Type, bytes: []const u8, oid: Oid, time: ?i64) ErrorNamespace.Error!void {
        const source = odb.writableSource();
        var hex: [hash.max_hex_len]u8 = undefined;
        const text = oid.hex(&hex);

        // The temporary and the object it becomes are both named relative to
        // the `objects` directory, so the fan-out directory is never opened
        // and never closed. What the old shape paid per object -- a `mkdir`
        // that almost always answers that the directory is already there, an
        // `opendir` and a `close` -- a batch now pays once per fan-out
        // directory: the create that lands in one that is not there yet is
        // the signal to make it.
        var name_buf: [hash.max_hex_len + 32]u8 = undefined;
        const temp = tempObjectName(io, &name_buf, text[0..2]);
        var final_buf: [hash.max_hex_len + 2]u8 = undefined;
        const final = looseName(oid, &final_buf);

        const shared = odb.backendData().options.shared;
        var file = source.directory().createFile(io, temp, .{ .exclusive = true, .permissions = object_permissions }) catch |err| switch (err) {
            error.FileNotFound => blk: {
                if (source.directory().createDir(io, text[0..2], .default_dir)) |_| {
                    try fs.adjustShared(io, source.directory(), text[0..2], shared);
                } else |e| switch (e) {
                    error.PathAlreadyExists => {},
                    else => |other| return other,
                }
                odb.stats.fan_out_created += 1;
                break :blk try source.directory().createFile(io, temp, .{ .exclusive = true, .permissions = object_permissions });
            },
            else => |e| return e,
        };
        var failed = true;
        defer if (failed) {
            file.close(io);
            // The write's error is the one to report; a temporary object left behind is what git gc prunes.
            fs.removeLeftover(io, source.directory(), temp);
        };
        try fs.adjustShared(io, source.directory(), temp, shared);

        // The reusable Warp state and both writer buffers belong to the
        // database. Each loose object starts a fresh independent stream.
        const state = try odb.deflateState();
        var file_writer = file.writer(io, state.buffer);
        // Level 1, which is what git's own `core.looseCompression` defaults
        // to. The library default is level 6: three times the processor time
        // for twenty per cent smaller objects, paid on every blob written.
        const compress = state.compress;
        compress.reset(.nothing);
        var writer = warp.Deflate.Writer.init(compress, &file_writer.interface, state.input) catch aegis.assert.never("the 4 KiB stage is the writer's least");
        var header_buf: [64]u8 = undefined;
        const header = std.mem.print(&header_buf, "{s} {d}\x00", .{ t.name(), bytes.len }) catch aegis.assert.never("a type name is at most six bytes and a usize at most twenty digits");
        // A writer says only that it failed; the file's writer keeps why.
        writeDeflated(&writer, &file_writer, header, bytes) catch return file_writer.err orelse error.WriteFailed;
        // Batch and per-file both flush the object's own descriptor; the
        // difference is the single barrier `syncBatch` puts at the end.
        try fs.syncFile(io, file, .{ .policy = odb.looseSync() });
        file.close(io);
        failed = false;
        // The time before the name, as git's `write_loose_object` sets it.
        if (time) |seconds| fs.setTimestamps(io, source.directory(), temp, .{ .modify_timestamp = .{ .new = date.timestamp(seconds) } }) catch |err| {
            // The error is the one to report; a temporary object left behind is what `git gc` prunes.
            fs.removeLeftover(io, source.directory(), temp);
            return err;
        };

        // Before the call that a cancel may end with the object in place.
        odb.noteLooseName(oid);
        finalizeLoose(io, source.directory(), temp, final, odb.backendData().options.create_object) catch |err| {
            // git leaves the file of one that failed for `gc`; a cancel is no failure.
            if (err == error.Canceled) fs.removeLeftover(io, source.directory(), temp);
            return err;
        };
        odb.listLooseObject(oid);
        odb.stats.loose_written += 1;
    }

    /// What git creates a loose object with: read-only to everyone, less
    /// the umask.
    const object_permissions: Io.File.Permissions = if (Io.File.Permissions.has_executable_bit) @fromBackingInt(@intCast(@as(std.posix.mode_t, 0o444))) else .default_file;

    /// What `core.sharedRepository` asks of the permissions of what this
    /// database writes.
    /// Whether a commit is a shallow boundary of this database.
    pub fn isShallow(db: *const Odb, oid: Oid) bool {
        return db.shallow.contains(oid);
    }

    pub const ReceiveOptions = indexpack_mod.Options;
    pub const ReceiveError = indexpack_mod.Error;
    pub const ReceivedPack = indexpack_mod.Result;

    /// Publish a received pack under objects/pack. The returned retention
    /// token must outlive the ref transaction: deinit it only after commit
    /// or rollback. Concurrent collectors honour that token's keep marker.
    pub fn receivePack(db: *Odb, io: Io, input: *Io.Reader, options: ReceiveOptions) ReceiveError!ReceivedPack {
        // Opened for reading, as a directory to be synced is (`fs.syncDirectory`):
        // the pack's names are synced in it once it is published.
        var opened_dir = try db.openPackDirectory(io);
        defer opened_dir.deinit(io);
        const dir = opened_dir.borrow().*;
        var receiving = options;
        receiving.keep = true;
        return indexpack_mod.receive(db.allocator(), io, db, .{ .pack_dir = .of(dir), .in = input }, receiving);
    }

    /// The commit-graph of this database's objects, or null where it must
    /// not be believed, as git's `prepare_commit_graph` decides it:
    /// `Options.use_commit_graph` is off, the repository is shallow, or
    /// replace refs are in force. Also null where there is none it can use:
    /// one that cannot be read or does not read as a graph is passed over,
    /// as git's readers pass over it (`Graph.openUsable`), and
    /// `commitGraphStatus` says why. The database reads it once and holds
    /// it, and reads it again when its files are others. The caller deinits
    /// what it gets, which stays readable until then whatever the database
    /// does. For the task that owns the database, as its other reads are.
    pub fn commitGraph(db: *Odb, io: Io) ErrorNamespace.Error!?commit_graph_mod.Graph {
        switch (try db.commitGraphStatus(io)) {
            .turned_off, .shallow, .replaced => return null,
            .used, .absent, .unreadable, .damaged => {},
        }
        return if (db.backendData().commit_graph) |*held| commit_graph_mod.Graph.lend(held) else null;
    }

    /// Whether `commitGraph` gives a graph now, and why not where it does
    /// not. A file of it that cannot be read or is damaged is told here and
    /// is no error of any walk; `Odb.verify` checks them all. For the task
    /// that owns the database, as its other reads are.
    pub fn commitGraphStatus(db: *Odb, io: Io) ErrorNamespace.Error!commit_graph_mod.Status {
        const data = db.backendData();
        // git's `commit_graph_compatible`: the graph records the parents
        // the commits carry, which a shallow repository does not have and
        // replacements may not.
        if (!data.options.use_commit_graph) return .turned_off;
        if (db.shallow.count() != 0) return .shallow;
        if (try db.replacing(io)) return .replaced;
        const dir = db.objectsDirectory();
        // Taken before the read: a graph put in place since is another one
        // to the next call.
        var found: [3]storage.Seen = .{
            try storage.Seen.look(io, dir, commit_graph_mod.single_path),
            try storage.Seen.look(io, dir, commit_graph_mod.chain_path),
            try db.lookAtLayer(io, data.commit_graph_status),
        };
        if (!std.meta.eql(found, data.commit_graph_seen)) {
            db.dropCommitGraph();
            var status: commit_graph_mod.Status = .absent;
            const dirs = try db.objectsDirectories(data.gpa);
            defer data.gpa.free(dirs);
            if (try commit_graph_mod.Graph.openUsable(data.gpa, io, dirs, data.kind, &status)) |read_now| {
                var graph = read_now;
                errdefer graph.deinit();
                data.commit_graph = try commit_graph_mod.Held.create(data.gpa, graph);
            }
            errdefer db.dropCommitGraph();
            // The list names its layers by what is in them, so one made
            // readable again changes neither file above.
            found[2] = try db.lookAtLayer(io, status);
            data.commit_graph_status = status;
            data.commit_graph_seen = found;
        }
        return data.commit_graph_status;
    }

    /// The layer of the split graph that `status` says is at fault, as it
    /// is now, where `openUsable` finds it.
    fn lookAtLayer(db: *Odb, io: Io, status: commit_graph_mod.Status) Io.Cancelable!storage.Seen {
        const layer = switch (status) {
            .unreadable, .damaged => |fault| fault.layer orelse return .absent,
            .used, .absent, .turned_off, .shallow, .replaced => return .absent,
        };
        var path: commit_graph_mod.LayerPath = undefined;
        const sub_path = commit_graph_mod.layerPath(&path, layer);
        const holder = try db.layerSource(io, db.writableSource(), sub_path);
        return storage.Seen.look(io, holder.directory(), sub_path);
    }

    /// Let the commit-graph go, which the next `commitGraph` then reads.
    fn dropCommitGraph(db: *Odb) void {
        const data = db.backendData();
        if (data.commit_graph) |*held| held.release();
        data.commit_graph = null;
        data.commit_graph_status = .absent;
        data.commit_graph_seen = @splat(.absent);
    }

    /// The writable pack directory, made with the shared mode when it is
    /// missing and opened for iteration, the caller's. Every pack and
    /// companion this database writes is in it. Where packs are synced, the
    /// name of one made here is durable before a pack is put in it.
    pub fn openPackDirectory(db: *const Odb, io: Io) (Io.Dir.CreateDirPathError || Io.Dir.OpenError || fs.SyncError)!fs.OwnedDir {
        const data = db.backendData();
        const objects = db.objectsDirectory();
        if (objects.createDir(io, "pack", .default_dir)) |_| {
            data.unsynced_pack_dir = true;
            try fs.adjustShared(io, objects, "pack", data.options.shared);
        } else |err| switch (err) {
            error.PathAlreadyExists => {},
            else => |e| return e,
        }
        if (data.unsynced_pack_dir and data.options.fsync.sync(.pack) != .none) {
            try fs.syncDirectory(io, objects, ".");
            data.unsynced_pack_dir = false;
        }
        return fs.OwnedDir.init(try objects.openDir(io, "pack", .{ .iterate = true }));
    }

    /// Errors from `writePromisor`.
    pub const WritePromisorError = Io.Dir.CreateDirPathError || Io.Dir.OpenError || Io.File.OpenError || Io.File.WritePositionalError || fs.SyncError;

    /// How `writePromisor` treats a `.promisor` already there.
    pub const PromisorExisting = enum {
        /// Write over it, as a fetch records its refs again.
        replace,
        /// Keep it, as unbundling a pack already marked keeps the mark.
        keep,
    };

    /// Mark the pack `name` as one a promisor remote sent: `pack-<name>.promisor`
    /// beside it, holding `contents` (the refs a fetch asked for, one
    /// `<oid> <name>` a line, nothing for a lazy fetch), with the shared mode.
    /// The one writer of `.promisor` files.
    pub fn writePromisor(db: *const Odb, io: Io, name: Oid, contents: []const u8, existing: PromisorExisting) WritePromisorError!void {
        var hex: [hash.max_hex_len]u8 = undefined;
        var name_buf: [96]u8 = undefined;
        const file_name = std.mem.print(&name_buf, "pack-{s}.promisor", .{name.hex(&hex)}) catch aegis.assert.never("the longest hex name is 64 digits, 78 bytes with the words around it");
        var opened_dir = try db.openPackDirectory(io);
        defer opened_dir.deinit(io);
        const dir = opened_dir.borrow().*;
        const file = dir.createFile(io, file_name, .{ .exclusive = existing == .keep }) catch |err| switch (err) {
            error.PathAlreadyExists => return,
            else => |e| return e,
        };
        defer file.close(io);
        try file.writePositionalAll(io, contents, 0);
        try fs.adjustShared(io, dir, file_name, db.sharedPermissions());
    }

    pub fn sharedPermissions(odb: *const Odb) fs.Shared {
        return odb.backendData().options.shared;
    }

    /// `<xx>/tmp_obj_<random>`, written into `buf`.
    ///
    /// The temporary lies beside the object it becomes, so the rename that
    /// finishes it stays inside one directory and needs no handle on it.
    fn tempObjectName(io: Io, buf: *[hash.max_hex_len + 32]u8, fan_out: *const [2]u8) []const u8 {
        var raw: [12]u8 = undefined;
        io.random(&raw);
        return std.mem.print(buf, "{s}/tmp_obj_{x}", .{ fan_out, &raw }) catch aegis.assert.never("two digits, nine bytes and twenty-four hex digits fit");
    }

    /// The deflate state, allocated on the first object this database writes.
    ///
    /// A database that is only read never pays for it; one that writes pays
    /// once rather than once per object.
    fn deflateState(odb: *Odb) Allocator.Error!DeflateState {
        if (odb.backendData().deflate_state) |state| return state;
        const gpa = odb.allocator();
        const compress = try gpa.create(warp.Deflate);
        errdefer gpa.destroy(compress);
        compress.* = warp.Deflate.init(gpa, .{ .level = odb.backendData().options.packing.loose_compression.level() }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidOptions => aegis.assert.never("the default window and hash bits are valid"),
        };
        errdefer compress.deinit();
        const buffer = try gpa.alloc(u8, deflate_output_buffer_len);
        errdefer gpa.free(buffer);
        const input = try gpa.alloc(u8, 4096);
        odb.backendData().deflate_state = .{ .compress = compress, .buffer = buffer, .input = input };
        return odb.backendData().deflate_state.?;
    }

    /// The naming options every name this database takes is given.
    fn hashOptions(odb: *const Odb) hash.Hasher.Options {
        return .{ .detect_collisions = odb.backendData().options.detect_sha1_collisions };
    }

    /// A loose object's header and bytes through `writer`'s compression,
    /// out to `file_writer`.
    fn writeDeflated(writer: *warp.Deflate.Writer, file_writer: *Io.File.Writer, header: []const u8, bytes: []const u8) !void {
        try writer.interface.writeAll(header);
        try writer.interface.writeAll(bytes);
        try writer.finish();
        try file_writer.interface.flush();
    }

    fn writableSource(odb: *Odb) *Source {
        for (odb.backendData().sources.items) |s| {
            if (s.writable) return s;
        }
        return odb.backendData().sources.items[0];
    }

    /// `ObjectStream`, which `writeStream` begins.
    /// Begin writing an object of `size` bytes. The result must be `finish`ed
    /// or `abort`ed, and lives at a stable address until then. While
    /// `holdWrites` holds writes back its bytes are kept in memory, and one
    /// longer than `Options.max_object_bytes` is `error.ObjectTooLarge`.
    pub fn writeStream(odb: *Odb, io: Io, t: object.Type, size: u64, out: *ObjectStream) ErrorNamespace.Error!void {
        const data = odb.backendData();
        if (data.held == null) return odb.openStream(io, t, size, out);
        const bytes = try data.gpa.alloc(u8, try odb.wholeLength(size));
        out.* = .{
            .odb = odb,
            .dir = .of(odb.objectsDirectory()),
            .temp = undefined,
            .temp_len = 0,
            .file = null,
            .file_writer = undefined,
            .compress = undefined,
            .compressed_writer = undefined,
            .input_writer = .{ .vtable = &.{ .drain = ObjectStream.drain }, .buffer = &.{} },
            .hasher = .initOptions(data.kind, odb.hashOptions()),
            .window = &.{},
            .out_buffer = &.{},
            .remaining = size,
            .in_memory = .{ .type = t, .bytes = bytes },
        };
        out.hasher.updateHeader(t.name(), size);
    }

    /// `writeStream` of an object that goes to the disk.
    fn openStream(odb: *Odb, io: Io, t: object.Type, size: u64, out: *ObjectStream) ErrorNamespace.Error!void {
        const source = odb.writableSource();
        var name_buf: [128]u8 = undefined;
        const temp = fs.tempName(io, &name_buf, "tmp_obj_");
        // What fails before `out` holds it all is undone here; after, by
        // `out.abort`.
        out.* = begun: {
            const file = try source.directory().createFile(io, temp, .{ .exclusive = true, .permissions = object_permissions });
            errdefer {
                file.close(io);
                // The write's error is the one to report; a temporary object left behind is what git gc prunes.
                fs.removeLeftover(io, source.directory(), temp);
            }
            try fs.adjustShared(io, source.directory(), temp, odb.backendData().options.shared);
            const window = try odb.allocator().alloc(u8, 4096);
            errdefer odb.allocator().free(window);
            var compress = warp.Deflate.init(odb.allocator(), .{ .level = odb.backendData().options.packing.loose_compression.level() }) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.InvalidOptions => aegis.assert.never("the default window and hash bits are valid"),
            };
            errdefer compress.deinit();
            const out_buffer = try odb.backendData().gpa.alloc(u8, 16 * 1024);
            break :begun .{
                .odb = odb,
                .dir = .of(source.directory()),
                .temp = undefined,
                .temp_len = temp.len,
                .file = fs.OwnedFile.init(file),
                .file_writer = undefined,
                .compress = compress,
                .compressed_writer = undefined,
                .input_writer = .{ .vtable = &.{ .drain = ObjectStream.drain }, .buffer = &.{} },
                .hasher = .initOptions(odb.backendData().kind, odb.hashOptions()),
                .window = window,
                .out_buffer = out_buffer,
                .remaining = size,
            };
        };
        @memcpy(out.temp[0..temp.len], temp);
        out.file_writer = out.file.?.borrow().*.writer(io, out.out_buffer);
        out.compressed_writer = warp.Deflate.Writer.init(&out.compress, &out.file_writer.interface, out.window) catch aegis.assert.never("the 4 KiB stage is the writer's least");
        out.hasher.updateHeader(t.name(), size);
        var digits: [20]u8 = undefined;
        const size_text = digits[0..std.fmt.printInt(&digits, size, 10, .lower, .{})];
        for ([_][]const u8{ t.name(), " ", size_text, "\x00" }) |part| out.compressed_writer.interface.writeAll(part) catch |err| {
            out.abort(io);
            return err;
        };
    }

    /// What `verify` found. Release it with `deinit`.
    pub const Report = struct {
        pub const Error = ErrorNamespace.Error;

        loose: u32 = 0,
        packed_objects: u32 = 0,
        packs: u32 = 0,
        bytes: u64 = 0,
        /// What is at fault, in the order it was checked: each object and
        /// pack, and each file that only makes reads faster.
        findings: []const Finding = &.{},
        /// Whether an object or a pack is among `findings`. A file that only
        /// makes reads faster loses no object.
        damaged: bool = false,
        /// Private: what holds the findings.
        arena: std.heap.ArenaAllocator,

        pub fn deinit(report: *Report) void {
            report.arena.deinit();
            report.* = undefined;
        }
    };

    /// An object or a pack that cannot be read or is damaged; or a file that
    /// only makes reads faster and cannot be read, is damaged, or says
    /// something other than the objects do. Reads that can tell pass over
    /// one that only makes them faster; it may be removed or written again.
    pub const Finding = struct {
        pub const Error = commit_graph_mod.Error || midx.Error || reachability.Error || rev_index_mod.CheckError || ErrorNamespace.Error;

        /// What a file is for.
        pub const File = enum {
            loose_object,
            /// A pack, or its index.
            pack,
            commit_graph,
            multi_pack_index,
            bitmap,
            reverse_index,

            /// Whether it holds objects; the others only make reads faster.
            pub fn holdsObjects(file: File) bool {
                return switch (file) {
                    .loose_object, .pack => true,
                    .commit_graph, .multi_pack_index, .bitmap, .reverse_index => false,
                };
            }
        };

        file: File,
        /// Where the file is, its objects directory with every link
        /// resolved; from the objects directory on where the platform
        /// cannot say.
        path: []const u8,
        /// The object at fault: a loose one, or one in the pack. `null`
        /// where the pack itself is, and for a file that holds none.
        object: ?Oid = null,
        /// The layer, where the file is one of a split commit-graph.
        layer: ?Oid = null,
        /// The first thing wrong with it.
        err: Finding.Error,
    };

    /// Rehash every object the database holds against its own name.
    ///
    /// Loose objects are inflated and named; every pack is checked against
    /// its trailing checksum, every entry against the CRC a version 2 index
    /// carries, and every object against the name the index gives it. With
    /// `Options.detect_sha1_collisions` an object that carries the signature
    /// of a collision is `error.CollisionAttack`, loose or packed. The check
    /// goes on past each one at fault.
    ///
    /// Then the files that only make reads faster, of this database and of
    /// its alternates, as `git fsck` checks them: each pack's reverse index
    /// and bitmap, the multi-pack index against the packs it names, its
    /// bitmap, and the commit-graph, single and split, against the commits.
    /// The multi-pack index is left out where it is
    /// turned off (`Packing.multi_pack_index`), and so is the commit-graph
    /// (`Options.use_commit_graph`). Each file is read once, but a layer in
    /// an alternate once for each commit-graph that lists it, and one commit
    /// for each commit a commit-graph holds; no promisor is asked for any.
    ///
    /// What is at fault is in `Report.findings`, and `Report.damaged` says
    /// whether objects are. An error is what ends the check itself: a
    /// cancel, no memory or file handle left, or a directory of objects or
    /// packs that cannot be listed.
    pub fn verify(odb: *Odb, io: Io) ErrorNamespace.Error!Report {
        var report: Report = .{ .arena = .init(odb.backendData().gpa) };
        errdefer report.deinit();
        var found: Findings = .{ .arena = report.arena.allocator() };
        for (odb.backendData().sources.items) |source| {
            var top = source.directory().iterate();
            while (try top.next(io)) |entry| {
                if (entry.name.len != 2) continue;
                if (hexPair(entry.name) == null) continue;
                var opened_sub = (try opening.openDirectory(io, source.directory(), entry.name)) orelse continue;
                defer opened_sub.deinit(io);
                const sub = opened_sub.borrow().*;
                var it = sub.iterate();
                while (try it.next(io)) |file_entry| {
                    if (file_entry.kind == .directory) continue;
                    const oid = looseFileOid(odb.backendData().kind, entry.name, file_entry.name) orelse continue;
                    if (odb.verifyLoose(io, sub, file_entry.name, oid)) |size| {
                        report.loose += @intFromBool(size != null);
                        report.bytes +|= size orelse 0;
                    } else |err| {
                        var path: [hash.max_hex_len + 2]u8 = undefined;
                        try found.take(source, .{ .file = .loose_object, .path = odb.loosePath(oid, &path), .object = oid }, err);
                    }
                }
            }
        }
        for (odb.backendData().sources.items) |source| {
            try odb.verifyUnopened(io, source, &found);
            for (source.packs.items) |named| {
                const pack_report = try odb.verifyPack(io, source, named, &found);
                report.packs += 1;
                report.packed_objects +|= pack_report.objects;
                report.bytes +|= pack_report.bytes;
            }
        }
        for (odb.backendData().sources.items) |source| try odb.verifyPackCompanions(io, source, &found);
        if (odb.backendData().options.use_commit_graph) {
            // A graph holds the commits as stored, and what a row lacks its
            // object for is told, not fetched.
            const followed = odb.pauseReplacements();
            defer odb.resumeReplacements(followed);
            const lazy = odb.lazy;
            odb.lazy = null;
            defer odb.lazy = lazy;
            for (odb.backendData().sources.items) |source| try odb.verifyCommitGraphs(io, source, &found);
        }
        report.findings = found.list.items;
        report.damaged = found.damaged;
        return report;
    }

    /// Check the loose object `oid` in the file `name` of its directory
    /// `sub`, this copy of it whatever another source holds; how many bytes
    /// it has, or `null` where the file is gone.
    fn verifyLoose(odb: *Odb, io: Io, sub: Io.Dir, name: []const u8, oid: Oid) ErrorNamespace.Error!?u64 {
        var file: fs.OwnedFile = .init(sub.openFile(io, name, .{}) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => return null,
            else => |e| return e,
        });
        defer file.deinit(io);
        const header = (try odb.readLooseFrom(io, file.borrow().*, .header)).header;
        if (header.size <= odb.backendData().options.packing.big_file_bytes and !odb.tooLarge(header.size)) {
            const whole = try odb.readLooseFile(io, file.borrow().*);
            defer odb.backendData().gpa.free(whole.bytes);
            const named = hash.Hasher.nameObject(odb.backendData().kind, odb.hashOptions(), whole.type.name(), whole.bytes);
            if (named.collision_attack) return error.CollisionAttack;
            if (!named.oid.eql(oid)) return error.ObjectNameMismatch;
            return whole.bytes.len;
        }
        // Past the threshold: named as it is read.
        var input: [loose_input_bytes]u8 = undefined;
        var window: [inflate_window_bytes]u8 = undefined;
        var inflating: LooseInflate = undefined;
        try inflating.start(io, file.borrow().*, &input, &window);
        var hasher: hash.Hasher = .initOptions(odb.backendData().kind, odb.hashOptions());
        hasher.updateHeader(inflating.header.type.name(), inflating.header.size);
        var chunk: [16 * 1024]u8 = undefined;
        var left = inflating.header.size;
        while (left != 0) {
            try io.checkCancel();
            const n: usize = @intCast(@min(@as(u64, chunk.len), left));
            inflating.inflate.interface.readSliceAll(chunk[0..n]) catch |err| return switch (err) {
                error.ReadFailed => looseInflateError(&inflating.file_reader),
                error.EndOfStream => error.CorruptLooseObject,
            };
            hasher.update(chunk[0..n]);
            left = std.math.sub(u64, left, n) catch return error.CorruptLooseObject;
        }
        try inflating.end();
        const named = hasher.final();
        if (hasher.collisionAttack()) return error.CollisionAttack;
        if (!named.eql(oid)) return error.ObjectNameMismatch;
        return inflating.header.size;
    }

    /// What `verify` gathers `Report.findings` in.
    const Findings = struct {
        arena: Allocator,
        list: std.ArrayList(Finding) = .empty,
        /// `Report.damaged`, and the objects named so far.
        damaged: bool = false,
        objects: Oid.Set = .empty,

        /// A file as it was checked: what it is, where in its objects
        /// directory, and the object it was checked for.
        const Place = struct {
            file: Finding.File,
            path: []const u8,
            object: ?Oid = null,
            layer: ?Oid = null,
        };

        /// Keep what a check of the file at `place` in `source` ended with,
        /// the first of each file that only makes reads faster. What says
        /// nothing about the file is returned.
        fn take(found: *Findings, source: *const Source, place: Place, checked: Finding.Error!void) ErrorNamespace.Error!void {
            const err = if (checked) |_| return else |err| err;
            switch (err) {
                error.OutOfMemory, error.Canceled, error.ProcessFdQuotaExceeded, error.SystemFdQuotaExceeded, error.SystemResources => |ends| return ends,
                else => {},
            }
            const path = try found.arena.print("{s}{s}{s}", .{ source.real_path, if (source.real_path.len == 0) "" else "/", place.path });
            if (place.file.holdsObjects()) {
                found.damaged = true;
                if (place.object) |oid| try found.objects.put(found.arena, oid, {});
            } else for (found.list.items) |before| if (std.mem.eql(u8, before.path, path)) return;
            try found.list.append(found.arena, .{ .file = place.file, .path = path, .object = place.object, .layer = place.layer, .err = err });
        }
    };

    /// Check what is beside `source`'s packs: the reverse index and the
    /// bitmap of each, the multi-pack index and its bitmap.
    fn verifyPackCompanions(odb: *Odb, io: Io, source: *Source, found: *Findings) ErrorNamespace.Error!void {
        const gpa = odb.backendData().gpa;
        const kind = odb.backendData().kind;
        const dir = source.directory();
        for (source.packs.items) |named| {
            const rev_path = try gpa.print("pack/{s}.rev", .{named.name});
            defer gpa.free(rev_path);
            try found.take(source, .{ .file = .reverse_index, .path = rev_path }, odb.checkReverseIndex(io, dir, rev_path, &named.pack));
            // A name past the longest a file can have names none.
            var name_buf: [Io.Dir.max_name_bytes]u8 = undefined;
            const bitmap_name = disk_names.beside(&name_buf, named.name, ".bitmap") orelse continue;
            const bitmap_path = try gpa.print("pack/{s}", .{bitmap_name});
            defer gpa.free(bitmap_path);
            const owner: reachability.Owner = .{ .checksum = named.pack.index.pack_checksum, .count = named.pack.index.count };
            try found.take(source, .{ .file = .bitmap, .path = bitmap_path }, reachability.check(gpa, io, dir, bitmap_path, kind, owner));
        }
        if (!odb.backendData().options.packing.multi_pack_index) return;
        const pack_dir = source.packDirectory() orelse return;
        const place: Findings.Place = .{ .file = .multi_pack_index, .path = "pack/multi-pack-index" };
        const opened = midx.Index.open(gpa, io, pack_dir, kind) catch |err| {
            try found.take(source, place, err);
            // Which bitmap is its own it cannot say: each there is checked
            // by itself.
            var it = pack_dir.iterate();
            while (try it.next(io)) |entry| {
                if (!std.mem.startsWith(u8, entry.name, "multi-pack-index-") or !std.mem.endsWith(u8, entry.name, ".bitmap")) continue;
                const path = try gpa.print("pack/{s}", .{entry.name});
                defer gpa.free(path);
                try found.take(source, .{ .file = .bitmap, .path = path }, reachability.check(gpa, io, dir, path, kind, null));
            }
            return;
        };
        var index = opened orelse return;
        defer index.deinit();
        try found.take(source, place, odb.checkMidxPacks(io, source, pack_dir, &index));
        var hex: [hash.max_hex_len]u8 = undefined;
        const path = try gpa.print("pack/multi-pack-index-{s}.bitmap", .{index.checksum().hex(&hex)});
        defer gpa.free(path);
        try found.take(source, .{ .file = .bitmap, .path = path }, reachability.check(gpa, io, dir, path, kind, .{ .checksum = index.checksum(), .count = index.count }));
    }

    /// Check the reverse index `path` of the pack `p`, where there is one,
    /// against the order `p`'s own index gives.
    fn checkReverseIndex(odb: *Odb, io: Io, dir: Io.Dir, path: []const u8, p: *const pack.Pack) Finding.Error!void {
        const gpa = odb.backendData().gpa;
        const bytes = (try fs.readFileAlloc(gpa, io, dir, path, std.math.maxInt(usize))) orelse return;
        defer gpa.free(bytes);
        var order: storage.EntryOrder = try .init(gpa, p);
        defer order.deinit(gpa);
        try rev_index_mod.check(bytes, .{ .kind = p.kind, .positions = order.positions, .pack_checksum = p.index.pack_checksum });
    }

    /// Check a multi-pack index that reads against its packs, as `git
    /// multi-pack-index verify` does: it names an object, each pack it names
    /// is there, and each object is where that pack's own index has it.
    fn checkMidxPacks(odb: *Odb, io: Io, source: *Source, pack_dir: Io.Dir, index: *const midx.Index) Finding.Error!void {
        const gpa = odb.backendData().gpa;
        if (index.count == 0) return error.CorruptMultiPackIndex;
        // A pack that came since the last scan is opened for the check.
        const opened = try gpa.alloc(?pack.Pack, index.pack_count);
        @memset(opened, null);
        defer {
            for (opened) |*slot| if (slot.*) |*p| p.deinit(io);
            gpa.free(opened);
        }
        const indexes = try gpa.alloc(*const pack.Index, index.pack_count);
        defer gpa.free(indexes);
        var names = index.packNames();
        for (indexes, opened) |*held, *slot| {
            const name = names.next() orelse return error.CorruptMultiPackIndex;
            held.* = for (source.packs.items) |named| {
                if (std.mem.eql(u8, named.name, name)) break &named.pack.index;
            } else there: {
                slot.* = (try odb.openPack(io, pack_dir, name)) orelse return error.CorruptMultiPackIndex;
                break :there &slot.*.?.index;
            };
        }
        for (0..index.count) |i| {
            if (i % 4096 == 0) try io.checkCancel();
            const located = try index.locate(@intCast(i));
            const held = (try indexes[located.pack].find(try index.nameAt(@intCast(i)))) orelse return error.CorruptMultiPackIndex;
            if (held.offset != located.offset) return error.CorruptMultiPackIndex;
        }
    }

    /// Check `source`'s commit-graph: the single file, then the split one,
    /// each layer that opens against the commits and one above a layer that
    /// does not by itself.
    fn verifyCommitGraphs(odb: *Odb, io: Io, source: *Source, found: *Findings) ErrorNamespace.Error!void {
        const Graph = commit_graph_mod.Graph;
        const gpa = odb.backendData().gpa;
        const kind = odb.backendData().kind;
        const single: Findings.Place = .{ .file = .commit_graph, .path = commit_graph_mod.single_path };
        if (Graph.openSingle(gpa, io, source.directory(), kind)) |opened| {
            if (opened) |read_now| {
                var graph = read_now;
                defer graph.deinit();
                try found.take(source, single, odb.checkGraph(io, .{ .graph = &graph, .corrected = graph.hasGenerations(), .damaged = &found.objects }));
            }
        } else |err| try found.take(source, single, err);

        const list_place: Findings.Place = .{ .file = .commit_graph, .path = commit_graph_mod.chain_path };
        const list = (Graph.readChain(gpa, io, source.directory(), kind) catch |err| return found.take(source, list_place, err)) orelse return;
        defer gpa.free(list);
        var top: ?*Graph = null;
        defer if (top) |graph| {
            graph.deinit();
            gpa.destroy(graph);
        };
        // Where each layer of `top` was found.
        var holders: std.ArrayList(*Source) = .empty;
        defer holders.deinit(gpa);
        var lines = std.mem.tokenizeScalar(u8, list, '\n');
        if (lines.peek() == null) try found.take(source, list_place, error.CorruptCommitGraph);
        var depth: usize = 0;
        while (lines.next()) |line| : (depth += 1) {
            const layer = Oid.parse(kind, line) catch {
                try found.take(source, list_place, error.CorruptCommitGraph);
                continue;
            };
            var path: commit_graph_mod.LayerPath = undefined;
            const place: Findings.Place = .{ .file = .commit_graph, .path = commit_graph_mod.layerPath(&path, layer), .layer = layer };
            const holder = try odb.layerSource(io, source, place.path);
            // Fewer than `depth` layers below it opened: it has no base.
            if (holders.items.len != depth) {
                try found.take(holder, place, Graph.checkLayer(gpa, io, holder.directory(), layer));
                continue;
            }
            try holders.ensureUnusedCapacity(gpa, 1);
            top = Graph.openLayer(gpa, io, &.{holder.directory()}, .{ .layer = layer, .base = top, .depth = depth }) catch |err| {
                try found.take(holder, place, err);
                continue;
            };
            holders.appendAssumeCapacity(holder);
        }
        const corrected = if (top) |graph| graph.hasGenerations() else return;
        var next = top;
        while (next) |graph| : (next = graph.base) {
            const holder = holders.pop().?;
            // One in another objects directory is checked with that one's.
            if (holder != source) continue;
            const layer = graph.checksum();
            var path: commit_graph_mod.LayerPath = undefined;
            try found.take(source, .{ .file = .commit_graph, .path = commit_graph_mod.layerPath(&path, layer), .layer = layer }, odb.checkGraph(io, .{ .graph = graph, .corrected = corrected, .damaged = &found.objects }));
        }
    }

    /// The source a layer `source`'s split commit-graph lists is in, its
    /// file at `path`: `source`, or another of the chain, since git leaves
    /// the layers an alternate holds there. `source` where none has it.
    fn layerSource(odb: *Odb, io: Io, source: *Source, path: []const u8) Io.Cancelable!*Source {
        for ([_][]const *Source{ &.{source}, odb.backendData().sources.items }) |sources| for (sources) |candidate| {
            candidate.directory().access(io, path, .{}) catch |err| switch (err) {
                error.FileNotFound => continue,
                error.Canceled => return error.Canceled,
                // Why it cannot be read is the read's to say.
                else => {},
            };
            return candidate;
        };
        return source;
    }

    /// Check one file of a commit-graph: its own numbers, and then each row
    /// against the commit it is of.
    fn checkGraph(odb: *Odb, io: Io, checked: CheckedGraph) Finding.Error!void {
        const gpa = odb.backendData().gpa;
        const graph = checked.graph;
        try graph.verifyLayer(checked.corrected);
        var buffer: std.ArrayList(u8) = .empty;
        defer buffer.deinit(gpa);
        for (0..graph.local_count) |i| {
            try io.checkCancel();
            const position = graph.base_count + @as(u32, @intCast(i));
            const name = try graph.nameAt(position);
            // The commit's damage is not the graph's.
            if (checked.damaged.contains(name)) continue;
            const stored = try odb.readInto(io, name, &buffer);
            if (stored.type != .commit) return error.UnexpectedObjectType;
            var commit = try object.Commit.parse(gpa, odb.backendData().kind, stored.bytes);
            defer commit.deinit();
            try graph.checkCommit(position, &commit);
        }
    }

    /// A commit-graph file `checkGraph` checks: `corrected` is
    /// `Graph.verifyLayer`'s, `damaged` the objects already found damaged.
    const CheckedGraph = struct {
        graph: *const commit_graph_mod.Graph,
        corrected: bool,
        damaged: *const Oid.Set,
    };

    /// Check the pack `named` of `source`, each object of it. One at fault
    /// is checked once more, an entry after the other, so that every object
    /// at fault is named.
    fn verifyPack(odb: *Odb, io: Io, source: *const Source, named: *storage.NamedPack, found: *Findings) ErrorNamespace.Error!pack.Pack.Report {
        const p = &named.pack;
        const first = if (odb.checkPack(io, p, named.id)) |report| return report else |err| err;
        switch (first) {
            error.Canceled, error.OutOfMemory => return first,
            else => {},
        }
        var failures: std.ArrayList(pack.Pack.Failure) = .empty;
        defer failures.deinit(p.gpa);
        var options = odb.packVerifyOptions(named.id);
        options.failures = &failures;
        const report = try p.verifyNaming(io, options, odb.hashOptions());
        const gpa = odb.backendData().gpa;
        const path = try gpa.print("pack/{s}.pack", .{named.name});
        defer gpa.free(path);
        // What only the first look finds, such as bytes before the first
        // entry.
        if (failures.items.len == 0) try found.take(source, .{ .file = .pack, .path = path }, first);
        for (failures.items) |failure| {
            const oid: ?Oid = if (failure.position) |position| p.index.nameAt(position) catch null else null;
            try found.take(source, .{ .file = .pack, .path = path, .object = oid }, failure.err);
        }
        return report;
    }

    fn packVerifyOptions(odb: *Odb, pack_id: u32) pack.Pack.VerifyOptions {
        return .{ .cache = &odb.backendData().cache, .pack_id = pack_id, .stream_past = odb.backendData().options.packing.big_file_bytes };
    }

    /// What `checkPack` holds at once besides one object: half of it the
    /// entries' stored bytes, half the whole objects they inflate to. Tests
    /// hold less, so that a small pack takes several batches.
    const verify_held_bytes: usize = if (builtin.is_test) 1 << 20 else 64 << 20;

    /// `pack.Pack.verify`, on tasks of `io`. The pack is read forward a
    /// span at a time, one read each, into a buffer this task allocates,
    /// and a span's entries are checked in batches whose whole objects'
    /// buffers it allocates too; the tasks check each entry's CRC and the
    /// whole objects' names from those bytes, and one of them runs the
    /// pack's checksum on through the span meanwhile. The deltas are
    /// resolved here afterwards, through the delta-base cache, as `verify`
    /// resolves them. The first failure of a batch in file order is the one
    /// returned.
    fn checkPack(odb: *Odb, io: Io, p: *pack.Pack, pack_id: u32) ErrorNamespace.Error!pack.Pack.Report {
        const gpa = odb.backendData().gpa;
        const workers = taskCount(0);
        const big = odb.backendData().options.packing.big_file_bytes;
        const serial = odb.packVerifyOptions(pack_id);
        if (workers == 1 or p.count != p.index.count) return p.verifyNaming(io, serial, odb.hashOptions());

        if (p.size >= 1 << 32) return p.verifyNaming(io, serial, odb.hashOptions());
        const items = try verifyItems(gpa, p);
        defer gpa.free(items);
        const readers = try gpa.alloc(pack.Pack.EntryReader, workers);
        defer gpa.free(readers);
        for (readers) |*r| r.* = .{};

        var check: PackCheck = .{ .odb = odb, .p = p, .pack_id = pack_id, .readers = readers, .checksum = .init(p.kind) };
        defer check.failures.deinit(gpa);
        defer check.span.deinit(gpa);
        // The pack's own checksum, over the header and then each span.
        var head: [12]u8 = undefined;
        try p.readStored(io, 0, &head);
        check.checksum.update(&head);

        var start: usize = 0;
        while (start < items.len) {
            if (items[start].storedLen() > big) {
                try check.checkAlone(io, &items[start]);
                start += 1;
                continue;
            }
            // A span: entries while their stored bytes fit, and always one;
            // the last runs to the trailer.
            var end = start;
            var held: u64 = 0;
            while (end < items.len) : (end += 1) {
                const len = items[end].storedLen();
                if (len > big or (end > start and held +| len > verify_held_bytes / 2)) break;
                held +|= len;
            }
            try check.checkSpan(io, items[start..end]);
            start = end;
        }
        try verifyTrailer(io, p, &check.checksum);
        return check.report;
    }

    /// What one `checkPack` carries from span to span.
    const PackCheck = struct {
        odb: *Odb,
        p: *pack.Pack,
        pack_id: u32,
        /// One for each task.
        readers: []pack.Pack.EntryReader,
        /// The pack's own checksum, run on as its bytes are read.
        checksum: hash.Hasher,
        failures: std.ArrayList(?ErrorNamespace.Error) = .empty,
        span: std.ArrayList(u8) = .empty,
        report: pack.Pack.Report = .{},

        /// An entry stored past the threshold is checked alone, in blocks,
        /// the pack's checksum running on through it.
        fn checkAlone(c: *PackCheck, io: Io, item: *const VerifyItem) ErrorNamespace.Error!void {
            var crc: warp.Crc32 = .init;
            try c.p.sumStored(io, item.offset, item.end, .{ .crc = &crc, .checksum = &c.checksum });
            if (try c.p.index.crcAt(item.position)) |want| if (crc.final() != want) return error.ChecksumMismatch;
            const header = try c.p.entryHeaderAt(io, item.offset);
            if (header.kind == .object) return c.checkStreamed(io, item, header.size);
            try c.checkDelta(io, item);
        }

        /// The entries `items`, whose stored bytes are read whole, in
        /// batches: entries while their whole objects fit, and always one.
        fn checkSpan(c: *PackCheck, io: Io, items: []VerifyItem) ErrorNamespace.Error!void {
            const at = items[0].offset;
            const len = std.math.cast(usize, std.math.sub(u64, items[items.len - 1].end, at) catch return error.TruncatedPack) orelse return error.StreamTooLong;
            try c.span.resize(c.odb.backendData().gpa, len);
            try c.p.readStored(io, at, c.span.items);
            var start: usize = 0;
            while (start < items.len) {
                var end = start;
                var held: usize = 0;
                while (end < items.len) : (end += 1) {
                    try c.cutItem(&items[end], at);
                    if (end > start and held +| items[end].len > verify_held_bytes / 2) break;
                    held +|= items[end].len;
                }
                // The checksum runs through the span once, beside its first
                // batch.
                try c.checkBatch(io, items[start..end], if (start == 0) c.span.items else null);
                start = end;
            }
        }

        /// Cut `item` out of the span, which begins at `at`, and read its
        /// header.
        fn cutItem(c: *PackCheck, item: *VerifyItem, at: u64) ErrorNamespace.Error!void {
            item.stored = within(c.span.items, at, item.offset, item.end) orelse return error.TruncatedPack;
            item.header = (try c.p.parseEntryHeader(item.offset, item.stored)) orelse return error.TruncatedPack;
            item.data = within(item.stored, item.offset, item.header.data_at, item.end) orelse return error.TruncatedPack;
            if (item.header.kind != .object) return;
            // Small stored, large inflated, or said to be larger than its
            // bytes can come to: named as it is read, after.
            if (item.header.size > c.odb.backendData().options.packing.big_file_bytes or item.header.size > claimed.mostInflated(item.data.len)) {
                item.streamed = true;
                return;
            }
            const len = std.math.cast(usize, item.header.size) orelse return error.StreamTooLong;
            if (len > delta.max_result_bytes) return error.StreamTooLong;
            item.len = len;
        }

        /// The entries `batch` on the tasks, with the pack's checksum over
        /// `summed` as the last item, then the deltas and the streamed ones
        /// here.
        fn checkBatch(c: *PackCheck, io: Io, batch: []VerifyItem, summed: ?[]const u8) ErrorNamespace.Error!void {
            const gpa = c.odb.backendData().gpa;
            defer for (batch) |*item| if (item.body.len != 0) {
                gpa.free(item.body);
                item.body = &.{};
            };
            for (batch) |*item| {
                if (item.header.kind == .object and !item.streamed) item.body = try gpa.alloc(u8, item.len +| pack.Pack.inflate_slack);
            }
            try c.failures.resize(gpa, batch.len + @intFromBool(summed != null));
            try runTasks(VerifyBatch, VerifyBatch.work, io, c.readers.len, c.failures.items, .{
                .p = c.p,
                .items = batch,
                .span = summed orelse &.{},
                .checksum = &c.checksum,
                .naming = c.odb.hashOptions(),
                .readers = c.readers,
            });
            for (batch) |*item| {
                if (item.body.len != 0) {
                    c.report.objects += 1;
                    c.report.bytes +|= item.header.size;
                } else if (item.streamed) {
                    try c.checkStreamed(io, item, item.header.size);
                } else try c.checkDelta(io, item);
            }
        }

        /// A whole object past the threshold, named as it is read.
        fn checkStreamed(c: *PackCheck, io: Io, item: *const VerifyItem, size: u64) ErrorNamespace.Error!void {
            try c.p.checkName(item.position, try c.p.nameStreamedAs(io, item.offset, c.odb.hashOptions()));
            c.report.objects += 1;
            c.report.bytes +|= size;
        }

        /// A delta, resolved through the delta-base cache.
        fn checkDelta(c: *PackCheck, io: Io, item: *const VerifyItem) ErrorNamespace.Error!void {
            const obj = try c.p.readAt(io, item.offset, .{ .cache = &c.odb.backendData().cache, .pack_id = c.pack_id });
            defer c.p.gpa.free(obj.bytes);
            try c.p.checkName(item.position, hash.Hasher.nameObject(c.p.kind, c.odb.hashOptions(), obj.type.name(), obj.bytes));
            c.report.objects += 1;
            c.report.bytes +|= obj.bytes.len;
        }
    };

    /// The bytes `from..to` of a file, out of `bytes`, which hold the file
    /// from `at`: `null` where they are not all there.
    fn within(bytes: []const u8, at: u64, from: u64, to: u64) ?[]const u8 {
        const start: usize = std.math.cast(usize, std.math.sub(u64, from, at) catch return null) orelse return null;
        const end: usize = std.math.cast(usize, std.math.sub(u64, to, at) catch return null) orelse return null;
        if (end > bytes.len) return null;
        const through = bytes[0..end];
        if (start > through.len) return null;
        return through[start..];
    }

    /// One entry of a pack `checkPack` checks: where its bytes lie, and
    /// the buffer a whole object's body inflates into.
    const VerifyItem = struct {
        position: u32,
        offset: u64,
        end: u64,
        header: pack.EntryHeader = undefined,
        /// Its stored bytes in the batch's span, and their compressed data
        /// after the header.
        stored: []const u8 = &.{},
        data: []const u8 = &.{},
        body: []u8 = &.{},
        /// The whole object's length at the front of `body`.
        len: usize = 0,
        /// Whether the whole object is past the threshold, and so named as
        /// it is read rather than inflated into `body`.
        streamed: bool = false,

        fn storedLen(item: *const VerifyItem) u64 {
            return item.end -| item.offset;
        }
    };

    /// The tasks of one `checkPack` batch: an entry each, and, with a
    /// span's first batch, the pack's checksum on through the span as the
    /// last.
    const VerifyBatch = struct {
        p: *pack.Pack,
        items: []VerifyItem,
        span: []const u8,
        checksum: *hash.Hasher,
        /// How the database takes its objects' names.
        naming: hash.Hasher.Options,
        readers: []pack.Pack.EntryReader,

        fn work(_: Io, c: VerifyBatch, worker: usize, i: usize) ErrorNamespace.Error!void {
            if (i == c.items.len) return c.checksum.update(c.span);
            const item = &c.items[i];
            // A version 1 index has no CRC; the inflate and the name below
            // check the entry there, as git's verify does.
            if (try c.p.index.crcAt(item.position)) |crc| if (warp.Crc32.hash(item.stored) != crc) return error.ChecksumMismatch;
            if (item.body.len == 0) return;
            var entry_data: Io.Reader = .fixed(item.data);
            const got = c.readers[worker].decoder.inflateReader(&entry_data, item.body, .{}) catch return error.CorruptPackEntry;
            if (got.out_len != item.len) return error.CorruptPackEntry;
            if (item.len > item.body.len) return error.CorruptPackEntry;
            try c.p.checkName(item.position, hash.Hasher.nameObject(c.p.kind, c.naming, item.header.kind.object.name(), item.body[0..item.len]));
        }
    };

    /// The entries of `p` in file order, each running to the next or to the
    /// trailer, the first right after the header. The caller frees them.
    fn verifyItems(gpa: Allocator, p: *pack.Pack) ErrorNamespace.Error![]VerifyItem {
        aegis.assert.invariant(p.size < 1 << 32, "p.size < 1 << 32");
        const n = p.index.count;
        // Sorted as offsets and positions together, which move cheaply.
        const order = try gpa.alloc(u64, n);
        defer gpa.free(order);
        for (order, 0..) |*o, i| {
            // An offset past the pack -- a 64-bit one in a pack under 4 GiB
            // -- would lose its top half to the key, and be checked as
            // another entry's.
            const offset = try p.index.offsetAt(@intCast(i));
            if (offset >= p.bodyEnd()) return error.TruncatedPack;
            o.* = (offset << 32) | i;
        }
        std.mem.sortUnstable(u64, order, {}, std.sort.asc(u64));
        const items = try gpa.alloc(VerifyItem, n);
        errdefer gpa.free(items);
        for (items, order) |*item, o| item.* = .{ .position = @truncate(o), .offset = o >> 32, .end = 0 };
        for (items, 0..) |*item, rank| {
            item.end = if (rank + 1 < items.len) items[rank + 1].offset else p.bodyEnd();
            if (item.end < item.offset or item.end > p.bodyEnd()) return error.TruncatedPack;
        }
        if (n != 0 and items[0].offset != 12) return error.TruncatedPack;
        return items;
    }

    /// The pack's trailer is the checksum `checksum` ran to, and the one
    /// its index was made for.
    fn verifyTrailer(io: Io, p: *pack.Pack, checksum: *hash.Hasher) ErrorNamespace.Error!void {
        const computed = checksum.final();
        var trailer: [hash.max_raw_len]u8 = undefined;
        const raw_len = p.kind.rawLen();
        try p.readStored(io, p.bodyEnd(), trailer[0..raw_len]);
        // unreachable: the trailer is cut to the format's raw length
        const stored = Oid.fromCut(p.kind, trailer[0..raw_len]);
        if (!computed.eql(stored) or !stored.eql(p.index.pack_checksum)) return error.ChecksumMismatch;
    }

    /// Every object name the database holds, loose, packed and in memory, as
    /// a set the caller owns.
    ///
    /// This is what a fsck-shaped tool walks; nothing inside the package uses
    /// it, so a repository with a million objects pays for it only on demand.
    pub fn listObjects(odb: *Odb, io: Io) ErrorNamespace.Error!Oid.Set {
        var set: Oid.Set = .empty;
        errdefer set.deinit(odb.backendData().gpa);
        for (0..256) |fan| {
            for (odb.heldIn(@intCast(fan))) |oid| try set.put(odb.backendData().gpa, oid, {});
        }
        for (odb.backendData().sources.items) |source| {
            var top = source.directory().iterate();
            while (try top.next(io)) |entry| {
                if (entry.name.len != 2) continue;
                if (hexPair(entry.name) == null) continue;
                var opened_sub = (try opening.openDirectory(io, source.directory(), entry.name)) orelse continue;
                defer opened_sub.deinit(io);
                const sub = opened_sub.borrow().*;
                var it = sub.iterate();
                while (try it.next(io)) |file_entry| {
                    const oid = looseFileOid(odb.backendData().kind, entry.name, file_entry.name) orelse continue;
                    try set.put(odb.backendData().gpa, oid, {});
                }
            }
            for (source.packs.items) |named| {
                const p = &named.pack;
                var it = p.index.iterate();
                while (try it.next()) |found| try set.put(odb.backendData().gpa, found.oid, {});
            }
        }
        return set;
    }

    /// An object of this database's own directory, and the time `prune`
    /// and `repack --cruft` date it by.
    pub const Timed = struct {
        oid: Oid,
        /// Seconds since the epoch: a loose object's file time; a packed
        /// one's from its cruft pack's `.mtimes`, else its pack's file time,
        /// as git's `packed_object_info` gives it.
        time: i64,
        /// The pack it was found in, by the base name a directory listing
        /// gives -- `pack-<name>` -- borrowed from this database until it
        /// next re-scans; `null` for a loose object.
        pack: ?[]const u8 = null,
    };

    /// What `timedObjects` leaves out.
    pub const TimedOptions = struct {
        /// Packs, by base name, whose objects are not listed.
        exclude_packs: []const []const u8 = &.{},
    };

    /// How many loose objects this database's own directory holds, counted
    /// up to `limit`: git's `for_each_loose_file_in_source` as
    /// `maintenance` counts them.
    pub fn countLoose(odb: *Odb, io: Io, limit: usize) ErrorNamespace.Error!usize {
        var loose: LooseNames = .{ .odb = odb, .remove_empty = false };
        defer loose.deinit(io);
        var count: usize = 0;
        while (count < limit) {
            const found = (try loose.next(io)) orelse break;
            if (found.oid != null) count += 1;
        }
        return count;
    }

    /// Every object of this database's own directory -- not an alternate's
    /// -- with its time, in `gpa`: each loose one, then each packed one
    /// pack by pack, an object held twice listed twice. git's
    /// `odb_for_each_object` over the local source with the times asked
    /// for, which `prune` and `repack --cruft` keep recent objects by
    /// (`add_unseen_recent_objects_to_traversal`).
    pub fn timedObjects(odb: *Odb, gpa: Allocator, io: Io, options: TimedOptions) ErrorNamespace.Error![]Timed {
        var out: std.ArrayList(Timed) = .empty;
        errdefer out.deinit(gpa);
        const source = odb.writableSource();
        var loose: LooseNames = .{ .odb = odb, .remove_empty = false };
        defer loose.deinit(io);
        while (try loose.next(io)) |found| {
            const oid = found.oid orelse continue;
            const stat = found.dir.get().statFile(io, found.name, .{}) catch |err| switch (err) {
                error.FileNotFound => continue,
                else => |e| return e,
            };
            try out.append(gpa, .{ .oid = oid, .time = date.seconds(stat.mtime) });
        }
        if (source.packDirectory()) |lent_pack| packs: for (source.packs.items) |named| {
            for (options.exclude_packs) |name| if (std.mem.eql(u8, name, named.name)) continue :packs;
            var name_buf: [Io.Dir.max_name_bytes]u8 = undefined;
            const index = &named.pack.index;
            // A pack with an `.mtimes` beside it is a cruft pack, as git
            // reads it, and each of its objects has its own time.
            const times: ?[]u32 = if (disk_names.beside(&name_buf, named.name, ".mtimes")) |name| mtimes.read(gpa, io, lent_pack, name, index.count) catch |err| switch (err) {
                error.FileNotFound => null,
                else => |e| return e,
            } else null;
            defer if (times) |t| gpa.free(t);
            const pack_time = if (times != null) 0 else blk: {
                const file = disk_names.beside(&name_buf, named.name, ".pack") orelse continue;
                const stat = lent_pack.statFile(io, file, .{}) catch |err| switch (err) {
                    error.FileNotFound => continue,
                    else => |e| return e,
                };
                break :blk date.seconds(stat.mtime);
            };
            try out.ensureUnusedCapacity(gpa, index.count);
            for (0..index.count) |i| out.appendAssumeCapacity(.{
                .oid = try index.nameAt(@intCast(i)),
                .time = if (times) |t| t[i] else pack_time,
                .pack = named.name,
            });
        };
        return out.toOwnedSlice(gpa);
    }

    /// How `prune` treats the object directory.
    pub const PruneOptions = struct {
        /// The objects that stay whatever their time: what is reachable,
        /// and what the recent objects reach.
        keep: *const Oid.Set,
        /// An unkept loose object, or a temporary file, whose time is not
        /// after this goes: git's `--expire`. The greatest time takes
        /// every one.
        expire: date.Expiry,
        /// git's `-n`: count what would go and remove nothing.
        dry_run: bool = false,
    };

    /// What `prune` removed, or with `dry_run` would have.
    pub const PruneReport = struct {
        /// Loose objects neither kept nor newer than the expiry.
        pruned: u32 = 0,
        /// Loose objects a pack also holds: git's `prune-packed`.
        packed_removed: u32 = 0,
        /// Stale `tmp_obj_*` files beside the loose objects, and `tmp_*`
        /// files and directories in `objects/` and `objects/pack/`.
        temporary_removed: u32 = 0,
    };

    /// The removals of git's `prune` over this database's own directory,
    /// in its order: each loose object `keep` does not hold and whose time
    /// is not after `expire`, a `tmp_obj_*` file beside them no newer, the
    /// fan-out directories left empty; then `prune-packed`, every loose
    /// object a pack (an alternate's too) holds; then the `tmp_*` files
    /// and directories no newer than `expire` in `objects/` and
    /// `objects/pack/`, which failed writes leave. A file is only ever
    /// removed: nothing is written, so a crash leaves fewer files.
    pub fn prune(odb: *Odb, io: Io, options: PruneOptions) ErrorNamespace.Error!PruneReport {
        var report: PruneReport = .{};
        try odb.refresh(io);
        {
            var loose: LooseNames = .{ .odb = odb, .remove_empty = !options.dry_run };
            defer loose.deinit(io);
            while (try loose.next(io)) |found| {
                if (found.oid) |oid| {
                    if (options.keep.contains(oid)) continue;
                    if (!try notAfter(io, found.dir.get(), found.name, options.expire)) continue;
                    report.pruned += 1;
                    if (!options.dry_run) try deleteIfThere(io, found.dir.get(), found.name);
                } else if (std.mem.startsWith(u8, found.name, "tmp_obj_")) {
                    report.temporary_removed += try pruneTemporary(io, found.dir.get(), found.name, options);
                }
            }
        }
        report.packed_removed = try odb.prunePacked(io, options.dry_run);
        const source = odb.writableSource();
        report.temporary_removed += try pruneTemporaries(io, source.directory(), options);
        if (source.packDirectory()) |pack_dir| report.temporary_removed += try pruneTemporaries(io, pack_dir, options);
        return report;
    }

    /// git's `prune-packed`: every loose object of this database's own
    /// directory that a pack, an alternate's too, also holds goes, and each
    /// fan-out directory left empty; how many went, or with `dry_run` would
    /// have, removing nothing. A file is only removed, the pack already
    /// holding it: a pack that stays (`Counted.staying`).
    pub fn prunePacked(odb: *Odb, io: Io, dry_run: bool) ErrorNamespace.Error!u32 {
        try odb.refresh(io);
        var removed: u32 = 0;
        var loose: LooseNames = .{ .odb = odb, .remove_empty = !dry_run };
        defer loose.deinit(io);
        while (try loose.next(io)) |found| {
            const oid = found.oid orelse continue;
            if (!try odb.inStayingPack(io, oid)) continue;
            removed += 1;
            if (!dry_run) try deleteIfThere(io, found.dir.get(), found.name);
        }
        return removed;
    }

    /// Whether a pack that stays holds `oid`: what is asked before another
    /// copy of it is removed.
    fn inStayingPack(odb: *Odb, io: Io, oid: Oid) ErrorNamespace.Error!bool {
        for (odb.backendData().sources.items) |source| {
            const located = (try source.findPack(oid, &odb.stats)) orelse continue;
            const first = source.packs.items[located.at];
            if (try odb.counts(io, source, first, .staying)) return true;
            for (source.packs.items) |named| {
                if (named == first or (try named.find(oid)) == null) continue;
                if (try odb.counts(io, source, named, .staying)) return true;
            }
        }
        return false;
    }

    /// Whether `name`'s time is not after `expire`; a file already gone is
    /// not.
    fn notAfter(io: Io, dir: Io.Dir, name: []const u8, expire: date.Expiry) ErrorNamespace.Error!bool {
        const stat = dir.statFile(io, name, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => return false,
            else => |e| return e,
        };
        return date.instant(stat.mtime).compare(expire) != .gt;
    }

    fn deleteIfThere(io: Io, dir: Io.Dir, name: []const u8) ErrorNamespace.Error!void {
        dir.deleteFile(io, name) catch |err| switch (err) {
            error.FileNotFound => {},
            else => |e| return e,
        };
    }

    /// git's `prune_tmp_file`: `name` goes, a directory with all it holds,
    /// when its time is not after the expiry.
    fn pruneTemporary(io: Io, dir: Io.Dir, name: []const u8, options: PruneOptions) ErrorNamespace.Error!u32 {
        const stat = dir.statFile(io, name, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => return 0,
            else => |e| return e,
        };
        if (date.instant(stat.mtime).compare(options.expire) == .gt) return 0;
        if (!options.dry_run) {
            if (stat.kind == .directory) try dir.deleteTree(io, name) else try deleteIfThere(io, dir, name);
        }
        return 1;
    }

    /// git's `remove_temporary_files`: every `tmp_*` in `dir`.
    fn pruneTemporaries(io: Io, dir: Io.Dir, options: PruneOptions) ErrorNamespace.Error!u32 {
        var count: u32 = 0;
        var iterable = dir.openDir(io, ".", .{ .iterate = true }) catch |err| switch (err) {
            error.FileNotFound => return 0,
            else => |e| return e,
        };
        defer iterable.close(io);
        var it = iterable.iterate();
        while (try it.next(io)) |entry| {
            if (!std.mem.startsWith(u8, entry.name, "tmp_")) continue;
            count += try pruneTemporary(io, iterable, entry.name, options);
        }
        return count;
    }

    /// The files in this database's own fan-out directories, `00` to `ff`
    /// in order as git's `for_each_loose_file_in_source` takes them, each
    /// with the object it names when its name is one. The objects directory
    /// is listed once and only the fan-outs there are opened, where git
    /// tries all 256.
    const LooseNames = struct {
        odb: *Odb,
        /// git's `prune_subdir`: each directory, once listed, goes when it
        /// is empty, and stays otherwise.
        remove_empty: bool,
        fan: u16 = 0,
        /// Which two-digit names the objects directory holds, once listed.
        present: ?std.bit_set.Static(256) = null,
        /// The fan-out directory being listed.
        dir: ?fs.OwnedDir = null,
        it: ?Io.Dir.Iterator = null,
        hex: [2]u8 = undefined,
        name_buf: [Io.Dir.max_name_bytes]u8 = undefined,

        /// A name, and its directory lent until the next `next`.
        const Found = struct { dir: aegis.own.Unowned(Io.Dir), name: []const u8, oid: ?Oid };

        fn next(l: *LooseNames, io: Io) ErrorNamespace.Error!?Found {
            while (true) {
                if (l.it) |*it| {
                    if (try it.next(io)) |entry| {
                        @memcpy(l.name_buf[0..entry.name.len], entry.name);
                        const name = l.name_buf[0..entry.name.len];
                        return .{ .dir = .of(l.dir.?.borrow().*), .name = name, .oid = l.parse(name) };
                    }
                    l.dir.?.deinit(io);
                    l.dir = null;
                    l.it = null;
                    // git's `prune_subdir`: an rmdir whose failure, a directory still holding files, is the answer.
                    if (l.remove_empty) _ = try fs.removeIfEmpty(io, l.odb.writableSource().directory(), &l.hex);
                    continue;
                }
                if (l.present == null) l.present = try listFans(io, l.odb.writableSource().directory());
                while (l.fan <= 0xff and !l.present.?.isSet(l.fan)) l.fan += 1;
                if (l.fan > 0xff) return null;
                l.hex = std.fmt.hex(@as(u8, @intCast(l.fan)));
                l.fan += 1;
                l.dir = (try opening.openDirectory(io, l.odb.writableSource().directory(), &l.hex)) orelse continue;
                l.it = l.dir.?.borrow().*.iterate();
            }
        }

        fn parse(l: *const LooseNames, name: []const u8) ?Oid {
            return looseFileOid(l.odb.backendData().kind, &l.hex, name);
        }

        fn deinit(l: *LooseNames, io: Io) void {
            if (l.dir) |*d| d.deinit(io);
            l.* = undefined;
        }
    };

    /// Own and make every object reachable from `roots` durable before the
    /// caller records an intent using their IDs. Commits include parents, but
    /// those a shallow repository's boundary commit was cut from, and tags
    /// include targets; gitlinks and LFS payloads are separate stores.
    /// Existing objects are synced too, independent of `Options.sync`.
    /// This reads the closure, a blob's header alone, and opens/syncs each
    /// loose object or used pack and index, then their directories. The
    /// supplied store directory's own parent entry remains the caller's
    /// responsibility.
    pub fn makeDurable(odb: *Odb, io: Io, roots: []const Oid) ErrorNamespace.Error!void {
        // What is copied or kept is the object of its name.
        const followed = odb.pauseReplacements();
        defer odb.resumeReplacements(followed);
        var seen: Oid.Set = .empty;
        defer seen.deinit(odb.backendData().gpa);
        var pending: std.ArrayList(Oid) = .empty;
        defer pending.deinit(odb.backendData().gpa);
        try pending.appendSlice(odb.backendData().gpa, roots);
        while (pending.pop()) |oid| {
            if (oid.kind != odb.backendData().kind) return error.ObjectFormatMismatch;
            const slot = try seen.getOrPut(odb.backendData().gpa, oid);
            if (slot.found_existing) continue;
            try odb.own(io, oid);
            // A blob names no other object, and may be past what is read
            // whole.
            if ((try odb.readHeader(io, oid)).type == .blob) continue;
            const found = try odb.read(io, oid);
            defer odb.backendData().gpa.free(found.bytes);
            switch (found.type) {
                .blob => {},
                .tree => {
                    var tree = object.Tree.parse(odb.backendData().kind, found.bytes);
                    var entries = tree.iterate();
                    while (try entries.next()) |entry| {
                        if (entry.mode != .gitlink) try pending.append(odb.backendData().gpa, entry.oid);
                    }
                },
                .commit => {
                    var commit = try object.Commit.parse(odb.backendData().gpa, odb.backendData().kind, found.bytes);
                    defer commit.deinit();
                    try pending.append(odb.backendData().gpa, commit.tree);
                    if (!odb.isShallow(oid)) try pending.appendSlice(odb.backendData().gpa, commit.parents);
                },
                .tag => {
                    var tag = try object.Tag.parse(odb.backendData().gpa, odb.backendData().kind, found.bytes);
                    defer tag.deinit();
                    try pending.append(odb.backendData().gpa, tag.target);
                },
            }
        }
        // Each is in this directory now, in a pack or loose: the files to
        // sync are the ones there, not those of a pack that went.
        try odb.refresh(io);
        const source = odb.writableSource();
        var arena_instance: std.heap.ArenaAllocator = .init(odb.backendData().gpa);
        defer arena_instance.deinit();
        const arena = arena_instance.allocator();
        var files: std.ArrayList(fs.Named) = .empty;
        var directories: std.ArrayList(fs.Named) = .empty;
        var fanouts: [256]bool = @splat(false);
        // Each pack that holds one of them, by its name, and whether it
        // stays: one that does not is no place for the object to be, and
        // `own` made it a loose copy.
        var packs: std.StringHashMapUnmanaged(bool) = .empty;
        var packed_any = false;
        var it = seen.keyIterator();
        objects: while (it.next()) |oid| {
            for (source.packs.items) |named| {
                if ((try named.find(oid.*)) == null) continue;
                const stays = packs.get(named.name) orelse looked: {
                    const kept = try odb.counts(io, source, named, .staying);
                    try packs.put(arena, try arena.dupe(u8, named.name), kept);
                    if (!kept) break :looked false;
                    try files.append(arena, .{ .dir = .of(source.directory()), .sub_path = try arena.print("pack/{s}.pack", .{named.name}) });
                    try files.append(arena, .{ .dir = .of(source.directory()), .sub_path = try arena.print("pack/{s}.idx", .{named.name}) });
                    packed_any = true;
                    break :looked true;
                };
                if (stays) continue :objects;
            }
            var path_buf: [hash.max_hex_len + 2]u8 = undefined;
            try files.append(arena, .{ .dir = .of(source.directory()), .sub_path = try arena.dupe(u8, odb.loosePath(oid.*, &path_buf)) });
            fanouts[oid.raw()[0]] = true;
        }
        for (fanouts, 0..) |used, byte| if (used) {
            try directories.append(arena, .{ .dir = .of(source.directory()), .sub_path = try arena.print("{x:0>2}", .{byte}) });
        };
        if (packed_any) try directories.append(arena, .{ .dir = .of(source.directory()), .sub_path = "pack" });
        try directories.append(arena, .{ .dir = .of(source.directory()), .sub_path = "." });
        try fs.syncAll(odb.backendData().gpa, io, files.items, directories.items);
    }

    /// Make the loose objects written since the last call durable, with the
    /// directories that received them, and those a write found there: the
    /// writer that put one there may not have synced its name.
    ///
    /// Under `core.fsyncMethod = batch` each object's bytes were ordered before
    /// its name appeared; this is what then makes the names survive a power
    /// cut, for one flush per fan-out directory rather than one per object.
    /// Under `fsync` each object was durable before its name appeared, and
    /// the name is still its directory's: a crash may keep an index or a ref
    /// that names the object and lose the object's name, so this syncs those
    /// directories too, before whatever names the objects is published.
    /// With nothing written under either it does nothing, so a caller may
    /// always call it. While objects are in memory alone (`holdWrites`) it is
    /// `error.ObjectsHeld`, so that whatever it is called before names none.
    pub fn syncBatch(odb: *Odb, io: Io) ErrorNamespace.Error!void {
        return unsynced.sync(odb.backendData(), odb.objectsDirectory(), io);
    }

    /// Add a loose object that has its name to the names listed.
    fn listLooseObject(odb: *Odb, oid: Oid) void {
        const data = odb.backendData();
        data.loose_list.add(data.gpa, oid);
    }

    /// Note for `syncBatch` that `oid` is in its fan-out directory, or about
    /// to be, where `core.fsync` asks for a loose object's name as well. The
    /// fan-out directory's own name is noted with it: another writer may
    /// have made the directory, and not have synced it.
    fn noteLooseName(odb: *Odb, oid: Oid) void {
        switch (odb.looseSync()) {
            .batch, .per_file => {},
            .none, .ordered => return,
        }
        const data = odb.backendData();
        data.unsynced_fanouts.set(oid.raw()[0]);
        data.unsynced_objects_dir = true;
    }

    /// Write a pack holding exactly these objects, into `pack_dir`.
    ///
    /// The objects are ordered the way git's packer orders them -- type,
    /// then the tail of the path hint, then size descending -- and each is
    /// tried against a sliding window of the ones before it in its search
    /// group (`Build`). What is held at once is a window for each group
    /// being searched, which `PackOptions.window_bytes` bounds each, and,
    /// with `PackOptions.threads` one, the loose-body cache bounded by
    /// `PackOptions.loose_cache_bytes` and one object being written, or,
    /// with more, the batches `PackOptions.batch_bytes` bounds.
    ///
    /// `pack_dir` is where `pack-<name>.pack` and `pack-<name>.idx` land, and
    /// in a repository that is `objects/pack`. Nothing is visible under
    /// either name until both are written.
    ///
    /// This does not add the pack to this database; `refresh` does, and
    /// `repack` does both.
    pub fn writePack(
        odb: *Odb,
        io: Io,
        pack_dir: Io.Dir,
        entries: []const PackEntry,
        options: PackOptions,
    ) ErrorNamespace.Error!pack.WriteReport {
        return (try odb.writePackInto(io, .{ .dir = .{ .dir = &pack_dir } }, entries, options)) orelse aegis.assert.never("no pack is longer than the greatest length");
    }

    /// `writePack` under git's `--max-pack-size`: the entries, in their
    /// order, cut into packs of at most `max_bytes` each, unless one object
    /// alone is larger. The cut goes by
    /// what each object takes here -- its entry in the pack that holds it,
    /// else its loose file -- and a pack that still comes out larger is
    /// given up before it has a name, and written as two: a pack of that
    /// name is another's, and stays. Each pack is whole, as git's
    /// are: a delta's base is in the same pack. The reports are the
    /// caller's, in the database's allocator. `PackOptions.keep` is not for
    /// this.
    pub fn writePacks(
        odb: *Odb,
        io: Io,
        pack_dir: Io.Dir,
        entries: []const PackEntry,
        options: SplitOptions,
    ) ErrorNamespace.Error![]pack.WriteReport {
        // What is copied or kept is the object of its name.
        const followed = odb.pauseReplacements();
        defer odb.resumeReplacements(followed);
        aegis.assert.invariant(!options.pack.keep, "writePacks writes several packs, and a keep marker is one pack's");
        const gpa = odb.backendData().gpa;
        var reports: std.ArrayList(pack.WriteReport) = .empty;
        errdefer reports.deinit(gpa);
        const sizes = try odb.storedSizes(io, entries);
        defer gpa.free(sizes);
        const bounded: Bounded = .{ .pack_dir = .of(pack_dir), .options = options, .reports = &reports };
        var start: usize = 0;
        while (start < entries.len) {
            var end = start;
            var total: u64 = 0;
            while (end < entries.len and (end == start or total + sizes[end] <= options.max_bytes)) : (end += 1) total += sizes[end];
            try odb.writeBounded(io, entries[start..end], bounded);
            start = end;
        }
        return reports.toOwnedSlice(gpa);
    }

    /// How `writePacks` cuts and builds its packs.
    pub const SplitOptions = struct {
        pack: PackOptions = .{},
        /// The largest pack, in bytes.
        max_bytes: u64,
    };

    /// What one `writePacks` writes every pack with.
    const Bounded = struct {
        pack_dir: aegis.own.Unowned(Io.Dir),
        options: SplitOptions,
        reports: *std.ArrayList(pack.WriteReport),
    };

    fn writeBounded(odb: *Odb, io: Io, entries: []const PackEntry, bounded: Bounded) ErrorNamespace.Error!void {
        const pack_dir = bounded.pack_dir.get();
        const limit: u64 = if (entries.len < 2) std.math.maxInt(u64) else bounded.options.max_bytes;
        if (try odb.writePackInto(io, .{ .dir = .{ .dir = &pack_dir, .max_bytes = limit } }, entries, bounded.options.pack)) |report|
            return bounded.reports.append(odb.backendData().gpa, report);
        const half = entries.len / 2;
        try odb.writeBounded(io, entries[0..half], bounded);
        try odb.writeBounded(io, entries[half..], bounded);
    }

    /// What each of `entries` takes in this database: its entry in the
    /// pack that holds it, else its loose file, else its length in memory,
    /// else nothing.
    fn storedSizes(odb: *Odb, io: Io, entries: []const PackEntry) ErrorNamespace.Error![]u64 {
        const gpa = odb.backendData().gpa;
        const sizes = try gpa.alloc(u64, entries.len);
        errdefer gpa.free(sizes);
        for (entries, sizes) |entry, *size| {
            if (try odb.locatePacked(entry.oid)) |at| {
                const order = try at.named.entryOrder(gpa);
                size.* = std.math.sub(u64, order.endOf(at.offset), at.offset) catch return error.TruncatedPack;
                continue;
            }
            var path_buf: [hash.max_hex_len + 2]u8 = undefined;
            const stat = odb.writableSource().directory().statFile(io, odb.loosePath(entry.oid, &path_buf), .{}) catch |err| switch (err) {
                error.FileNotFound => {
                    size.* = if (odb.heldObject(entry.oid)) |found| found.bytes.len else 0;
                    continue;
                },
                else => |e| return e,
            };
            size.* = stat.size;
        }
        return sizes;
    }

    /// `writePack`, with the pack written to `out` as it is made rather
    /// than to a file: what a push sends. No index is written; `out` is not
    /// flushed.
    pub fn writePackTo(
        odb: *Odb,
        io: Io,
        out: *Io.Writer,
        entries: []const PackEntry,
        options: PackOptions,
    ) ErrorNamespace.Error!pack.WriteReport {
        return (try odb.writePackInto(io, .{ .stream = out }, entries, options)) orelse aegis.assert.never("only a pack written to a directory has a greatest length");
    }

    const PackTarget = union(enum) {
        dir: struct {
            /// The caller's pack directory, borrowed for the write.
            dir: *const Io.Dir,
            /// The longest pack that is given its name there.
            max_bytes: u64 = std.math.maxInt(u64),
        },
        stream: *Io.Writer,
    };

    /// Writes `entries` to `target`; `null`, and nothing under any name,
    /// where the pack comes out longer than the target takes.
    fn writePackInto(
        odb: *Odb,
        io: Io,
        target: PackTarget,
        entries: []const PackEntry,
        options: PackOptions,
    ) ErrorNamespace.Error!?pack.WriteReport {
        // What is copied or kept is the object of its name.
        const followed = odb.pauseReplacements();
        defer odb.resumeReplacements(followed);
        const gpa = odb.backendData().gpa;
        // No more tasks than objects: a task with nothing to take still
        // costs the Io one, and its deflate state.
        const workers = @min(taskCount(options.threads), @max(entries.len, 1));
        const ordered = try odb.orderForPack(io, entries, options, workers);
        defer {
            for (ordered) |item| if (item.cached) |bytes| gpa.free(bytes);
            gpa.free(ordered);
        }

        const write_options: pack.WriteOptions = .{
            .keep = options.keep,
            // A pack written into the database is synced as `core.fsync`
            // says; one streamed to a caller is the caller's.
            .fsync = switch (target) {
                .dir => (options.into orelse odb).backendData().options.fsync,
                .stream => .off,
            },
            .compression = options.compression,
            .reverse_index = options.reverse_index,
            .shared = (options.into orelse odb).backendData().options.shared,
            .mtimes = switch (target) {
                .dir => options.mtimes,
                .stream => null,
            },
            .prefix = options.prefix,
            .index_version = options.index_version,
        };
        var writer = switch (target) {
            .dir => |to| try pack.Writer.open(gpa, io, to.dir.*, .{ .kind = odb.backendData().kind, .object_count = @intCast(entries.len) }, write_options),
            .stream => |out| try pack.Writer.openStream(gpa, out, .{ .kind = odb.backendData().kind, .object_count = @intCast(entries.len) }, write_options),
        };
        defer writer.deinit(io);

        var build: Build = blk: {
            // The reuse first: it may move a delta after its base.
            var reuse = try odb.planReuse(io, ordered, options);
            errdefer reuse.deinit(gpa);
            const group_starts = try groupStarts(gpa, ordered);
            errdefer gpa.free(group_starts);
            break :blk .{
                .odb = odb,
                .gpa = gpa,
                .options = options,
                .ordered = ordered,
                .offsets = try gpa.alloc(u64, ordered.len),
                .writer = writer,
                .group_starts = group_starts,
                .reuse = reuse,
            };
        };
        defer build.deinit();
        if (workers > 1) {
            try build.writeConcurrently(io, workers);
        } else {
            try build.writeSerially(io);
        }
        switch (target) {
            // The bytes written and the trailer to come.
            .dir => |to| if (writer.offset() + odb.backendData().kind.rawLen() > to.max_bytes) return null,
            .stream => {},
        }
        return try writer.finish(io);
    }

    /// `entries` in the order a pack holds them, as git's packer orders
    /// them: type, then the tail of the path hint, then size descending.
    /// Every object's type and length is what the order is by, and a header
    /// is all that needs, which for a packed object is no inflation at all.
    /// With one task, a loose object's body is kept as well while
    /// `PackOptions.loose_cache_bytes` has room. The caller frees each
    /// `cached` and the slice.
    fn orderForPack(odb: *Odb, io: Io, entries: []const PackEntry, options: PackOptions, workers: usize) ErrorNamespace.Error![]Ordered {
        const gpa = odb.backendData().gpa;
        const ordered = try gpa.alloc(Ordered, entries.len);
        var ordered_filled: usize = 0;
        errdefer {
            for (ordered[0..ordered_filled]) |item| if (item.cached) |bytes| gpa.free(bytes);
            gpa.free(ordered);
        }
        if (workers > 1) {
            for (ordered, entries) |*item, entry| item.* = .{
                .oid = entry.oid,
                .type = if (entry.header) |h| h.type else undefined,
                .size = if (entry.header) |h| h.size else undefined,
                .name_hash = entry.hint_hash orelse nameHash(entry.hint),
                .cached = null,
                .known = entry.header != null,
                .loose = entry.header != null and !entry.in_pack,
            };
            ordered_filled = entries.len;
            try odb.readHeadersConcurrently(io, workers, ordered);
        } else {
            var cached_bytes: usize = 0;
            for (entries, 0..) |entry, i| {
                if (entry.header) |header| {
                    // Known already; the body is read from the loose file
                    // unless the header came from a pack.
                    ordered[i] = .{
                        .oid = entry.oid,
                        .type = header.type,
                        .size = header.size,
                        .name_hash = entry.hint_hash orelse nameHash(entry.hint),
                        .cached = null,
                        .loose = !entry.in_pack,
                    };
                    ordered_filled += 1;
                    continue;
                }
                // An object past the threshold is written streamed, so no
                // body of one is held here either.
                const big = std.math.cast(usize, options.big_file_bytes.raw()) orelse std.math.maxInt(usize);
                // What the budget leaves once the bodies held are counted:
                // nothing once they reach it.
                const left = options.loose_cache_bytes.sub(.fromRaw(cached_bytes)) catch |err| switch (err) {
                    error.Underflow => aegis.units.Bytes(usize).fromRaw(0),
                    error.Overflow => aegis.assert.never("an unsigned size less another goes below zero, never past the top"),
                };
                const available = @min(left.raw(), big);
                const found = try odb.readHeaderForPack(io, entry.oid, available);
                if (found.bytes) |bytes| cached_bytes += bytes.len;
                ordered[i] = .{
                    .oid = entry.oid,
                    .type = found.header.type,
                    .size = found.header.size,
                    .name_hash = entry.hint_hash orelse nameHash(entry.hint),
                    .cached = found.bytes,
                    .loose = found.loose,
                };
                ordered_filled += 1;
            }
        }
        try sorting.stable(Ordered, gpa, ordered, {}, beforeInPackOrder);
        return ordered;
    }

    /// What of `ordered`'s objects is written as their packs store it, as
    /// git's pack-objects reuses it. An object a pack stores as a delta
    /// whose base is in the pack being written, and whose chain of such
    /// deltas stays within `PackOptions.depth`, is written as that delta:
    /// neither read, searched nor deflated. One whose base the order puts
    /// later is moved to just after it, as git's `write_one` writes a base
    /// before the delta on it; one of a loop of such deltas is not reused,
    /// as git breaks the loop. An object
    /// a pack stores whole, and written whole, is written as stored rather
    /// than deflated again. Stored bytes are checked against the CRC the
    /// pack's index gives. The choices depend on the objects and the packs
    /// alone, and are made here on the calling task, so every task count
    /// makes the same.
    fn planReuse(odb: *Odb, io: Io, ordered: []Ordered, options: PackOptions) ErrorNamespace.Error!Reuse {
        const gpa = odb.backendData().gpa;
        if (!options.reuse_packed) return .{};
        for (ordered) |item| {
            if (!item.loose) break;
        } else return .{};

        var positions: hash.Oid.Map(u32) = .empty;
        defer positions.deinit(gpa);
        if (options.delta != .none) {
            try positions.ensureTotalCapacity(gpa, @intCast(ordered.len));
            for (ordered, 0..) |item, pos| positions.putAssumeCapacity(item.oid, @intCast(pos));
        }

        var reuse: Reuse = .{};
        errdefer reuse.deinit(gpa);
        reuse.reused = try gpa.alloc(?Reused, ordered.len);
        @memset(reuse.reused, null);
        reuse.whole = try gpa.alloc(?Stored, ordered.len);
        @memset(reuse.whole, null);
        reuse.depth_left = try gpa.alloc(u32, ordered.len);
        // The reused deltas below each object, then how many it may take.
        const chain = reuse.depth_left;
        @memset(chain, 0);
        for (ordered, 0..) |item, pos| {
            if (item.loose) continue;
            const at = (try odb.locatePacked(item.oid)) orelse continue;
            // An entry with no CRC to check it by (a version 1 index) is
            // written from its object, as git reuses one only once it has
            // inflated it; nothing unchecked is copied.
            const crc = at.crc orelse continue;
            const entry = at.named.pack.entryHeaderAt(io, at.offset) catch |err| {
                try at.named.passOver(gpa, item.oid, err);
                continue;
            };
            const order = try at.named.entryOrder(gpa);
            const end = order.endOf(at.offset);
            // An entry that does not end, or whose data does not start,
            // past its own start is no entry to copy: it is written from
            // its object.
            if (end < at.offset or entry.data_at < at.offset) continue;
            const stored: Stored = .{
                .pack = &at.named.pack,
                .entry_at = at.offset,
                .len = std.math.cast(usize, end - at.offset) orelse continue,
                .data_from = std.math.cast(u8, entry.data_at - at.offset) orelse continue,
                .size = entry.size,
                .crc = crc,
            };
            const base_oid = switch (entry.kind) {
                .object => {
                    reuse.whole[pos] = stored;
                    continue;
                },
                .ref_delta => |oid| oid,
                .ofs_delta => |back| (try at.named.nameAt(gpa, at.offset -| back)) orelse continue,
            };
            // A delta its pack holds is reused whatever the object's size,
            // as git's `check_object` reuses it.
            if (options.delta == .none) continue;
            if (options.islands) |islands| if (!islands.allows(item.oid, base_oid)) continue;
            const base = positions.get(base_oid) orelse continue;
            reuse.reused[pos] = .{ .base = base, .size = entry.size, .stored = stored };
        }
        try moveDeltasAfterBases(gpa, ordered, &reuse);
        // A delta still ahead of its base is one of a loop, which git's
        // `write_one` breaks by writing it whole; one past the depth is
        // written as the search makes it.
        for (reuse.reused, 0..) |*slot, pos| {
            const r = slot.* orelse continue;
            const length = (if (r.base < pos and reuse.reused[r.base] != null) chain[r.base] else 0) + 1;
            if (r.base >= pos or length > options.depth) {
                slot.* = null;
                continue;
            }
            chain[pos] = length;
        }
        // How tall the reused chains resting on each object are, the last
        // first, and so how deep a delta the search may make it.
        @memset(chain, 0);
        var pos = ordered.len;
        while (pos > 0) {
            pos -= 1;
            const r = reuse.reused[pos] orelse continue;
            chain[r.base] = @max(chain[r.base], chain[pos] + 1);
        }
        for (chain) |*left| left.* = options.depth -| left.*;
        return reuse;
    }

    /// Where `oid` is in this database's packs, with its CRC.
    fn locatePacked(odb: *Odb, oid: Oid) ErrorNamespace.Error!?struct { named: *storage.NamedPack, offset: u64, crc: ?u32 } {
        for (odb.backendData().sources.items) |source| {
            const located = (try source.findPack(oid, &odb.stats)) orelse continue;
            const named = source.packs.items[located.at];
            const found = (try named.find(oid)) orelse continue;
            return .{ .named = named, .offset = found.offset, .crc = found.crc };
        }
        return null;
    }

    /// The headers of `ordered`'s objects: the packed ones on this task,
    /// which opens no file for one; the loose ones on `workers` tasks; the
    /// rest -- in neither when the database last looked, or fetched from a
    /// promisor, which may re-scan the pack directories -- on this task once
    /// the others are done.
    fn readHeadersConcurrently(odb: *Odb, io: Io, workers: usize, ordered: []Ordered) ErrorNamespace.Error!void {
        const gpa = odb.backendData().gpa;
        const failures = try gpa.alloc(?ErrorNamespace.Error, ordered.len);
        defer gpa.free(failures);
        const found = try gpa.alloc(bool, ordered.len);
        defer gpa.free(found);
        for (ordered, found) |*item, *known| {
            known.* = item.known;
            if (item.known) continue;
            const header = (try odb.packedHeader(io, item.oid)) orelse continue;
            item.type = header.type;
            item.size = header.size;
            item.loose = false;
            known.* = true;
        }
        if (std.mem.findScalar(bool, found, false) == null) return;
        const Context = struct {
            const Self = @This();
            odb: *const Odb,
            ordered: []Ordered,
            found: []bool,
            fn work(task_io: Io, c: Self, _: usize, i: usize) ErrorNamespace.Error!void {
                if (c.found[i]) return;
                const item = &c.ordered[i];
                const loose = (try c.odb.readLooseFor(task_io, item.oid, .header)) orelse return;
                item.type = loose.header.type;
                item.size = loose.header.size;
                item.loose = true;
                c.found[i] = true;
            }
        };
        try runTasks(Context, Context.work, io, readTaskCount(workers), failures, .{ .odb = odb, .ordered = ordered, .found = found });
        for (ordered, found) |*item, known| {
            if (known) continue;
            const header = try odb.readHeaderForPack(io, item.oid, 0);
            item.type = header.header.type;
            item.size = header.header.size;
            item.loose = header.loose;
        }
    }

    /// The body of an object to pack, from where its header was found: the
    /// loose file when it was loose, so that an object stored twice is
    /// always packed from the same copy, and `read` otherwise.
    fn readForPack(odb: *Odb, io: Io, item: *const Ordered) ErrorNamespace.Error!Read {
        if (item.loose) {
            if (try odb.readLoose(io, item.oid)) |found| return found;
        }
        return odb.read(io, item.oid);
    }

    /// What `collectReachable` and `collectLoose` leave out.
    pub const CollectOptions = struct {
        /// Names to leave out whatever else says they belong.
        exclude: []const Oid = &.{},
        /// Packs, by the base name a directory listing gives -- `pack-<name>`
        /// -- whose objects are left out. This is what makes a pack
        /// incremental: it names the packs it is being added to, and holds
        /// only what they do not.
        exclude_packs: []const []const u8 = &.{},
        /// Packs, by the same name, that `collectAll` does not go through:
        /// what one holds is left out only where no other holds it.
        pass_packs: []const []const u8 = &.{},
        /// How many tasks `collectLoose` and `collectAll` read the objects'
        /// headers and the loose trees with, through the caller's `std.Io`,
        /// as `PackOptions.threads` says. The tasks allocate nothing: the
        /// trees go into buffers sized from their headers, eight megabytes
        /// of them at a time.
        threads: u16 = 0,
    };

    /// A set of objects to pack, and the hints that came with them.
    ///
    /// Everything is owned by the arena, so releasing it is one call.
    pub const Collected = struct {
        pub const Error = ErrorNamespace.Error;

        arena: std.heap.ArenaAllocator,
        entries: []PackEntry,

        pub fn deinit(c: *Collected) void {
            c.arena.deinit();
            c.* = undefined;
        }
    };

    /// Every object reachable from `tips`: the commits behind them, the trees
    /// those name, and the blobs under the trees.
    ///
    /// Each object carries the path it was found at, which is the hint the
    /// delta search orders by. A commit or a tag carries none, because
    /// neither has a path.
    ///
    /// The result is closed, as git's pack-objects makes a pack: a tip, a
    /// commit, a tag or a tree that is not here is `error.ObjectNotFound`,
    /// unless `CollectOptions` leaves it out, and a tree's entry of another
    /// type `error.UnexpectedObjectType`. The parents a shallow repository's
    /// boundary commit was cut from are not looked for. A blob is named and
    /// not read.
    pub fn collectReachable(
        odb: *Odb,
        io: Io,
        tips: []const Oid,
        options: CollectOptions,
    ) ErrorNamespace.Error!Collected {
        // git's pack-objects and prune walk with replace refs off.
        const followed = odb.pauseReplacements();
        defer odb.resumeReplacements(followed);
        var collected: Collected = .{ .arena = .init(odb.backendData().gpa), .entries = &.{} };
        errdefer collected.arena.deinit();
        const arena = collected.arena.allocator();

        var skip: Oid.Set = .empty;
        defer skip.deinit(odb.backendData().gpa);
        for (options.exclude) |oid| try skip.put(odb.backendData().gpa, oid, {});
        for (options.exclude_packs) |base| {
            const p = odb.findPackByName(base) orelse continue;
            var it = p.index.iterate();
            while (try it.next()) |found| try skip.put(odb.backendData().gpa, found.oid, {});
        }

        var seen: Oid.Set = .empty;
        defer seen.deinit(odb.backendData().gpa);
        var entries: std.ArrayList(PackEntry) = .empty;
        defer entries.deinit(odb.backendData().gpa);

        // Commits and tags first, so that every tree is reached through the
        // commit that names it and a path is known by the time a blob is.
        var commits: std.ArrayList(Oid) = .empty;
        defer commits.deinit(odb.backendData().gpa);
        var trees: std.ArrayList(struct { oid: Oid, path: []const u8 }) = .empty;
        defer trees.deinit(odb.backendData().gpa);

        for (tips) |tip| try commits.append(odb.backendData().gpa, tip);
        var at: usize = 0;
        while (at < commits.items.len) : (at += 1) {
            const oid = commits.items[at];
            if ((try seen.fetchPut(odb.backendData().gpa, oid, {})) != null) continue;
            const found = odb.read(io, oid) catch |err| switch (err) {
                error.ObjectNotFound => if (skip.contains(oid)) continue else return err,
                else => |e| return e,
            };
            defer odb.backendData().gpa.free(found.bytes);
            switch (found.type) {
                .commit => {
                    var commit = try object.Commit.parse(odb.backendData().gpa, odb.backendData().kind, found.bytes);
                    defer commit.deinit();
                    if ((try seen.fetchPut(odb.backendData().gpa, commit.tree, {})) == null)
                        try trees.append(odb.backendData().gpa, .{ .oid = commit.tree, .path = "" });
                    if (!odb.isShallow(oid)) try commits.appendSlice(odb.backendData().gpa, commit.parents);
                    if (!skip.contains(oid)) try entries.append(odb.backendData().gpa, .{ .oid = oid });
                },
                .tag => {
                    var tag = try object.Tag.parse(odb.backendData().gpa, odb.backendData().kind, found.bytes);
                    defer tag.deinit();
                    try commits.append(odb.backendData().gpa, tag.target);
                    if (!skip.contains(oid)) try entries.append(odb.backendData().gpa, .{ .oid = oid });
                },
                .tree => try trees.append(odb.backendData().gpa, .{ .oid = oid, .path = "" }),
                .blob => if (!skip.contains(oid)) try entries.append(odb.backendData().gpa, .{ .oid = oid }),
            }
        }

        // Each tree is in the list once, `seen` when it was put there.
        var tree_at: usize = 0;
        while (tree_at < trees.items.len) : (tree_at += 1) {
            const node = trees.items[tree_at];
            const found = odb.read(io, node.oid) catch |err| switch (err) {
                error.ObjectNotFound => if (skip.contains(node.oid)) continue else return err,
                else => |e| return e,
            };
            defer odb.backendData().gpa.free(found.bytes);
            if (found.type != .tree) return error.UnexpectedObjectType;
            if (!skip.contains(node.oid)) {
                try entries.append(odb.backendData().gpa, .{ .oid = node.oid, .hint = node.path });
            }

            var it = object.Tree.parse(odb.backendData().kind, found.bytes).iterate();
            while (try it.next()) |entry| {
                // A gitlink names a commit in another repository, which
                // this one does not hold and must not be asked for.
                if (entry.mode == .gitlink) continue;
                // Most of a history's entries were met in an earlier tree:
                // only a new one is given a path.
                if ((try seen.fetchPut(odb.backendData().gpa, entry.oid, {})) != null) continue;
                if (entry.mode != .tree and skip.contains(entry.oid)) continue;
                const path = if (node.path.len == 0)
                    try arena.dupe(u8, entry.name)
                else
                    try arena.print("{s}/{s}", .{ node.path, entry.name });
                if (entry.mode == .tree)
                    try trees.append(odb.backendData().gpa, .{ .oid = entry.oid, .path = path })
                else
                    try entries.append(odb.backendData().gpa, .{ .oid = entry.oid, .hint = path });
            }
        }

        collected.entries = try arena.dupe(PackEntry, entries.items);
        return collected;
    }

    /// Every object that is loose in the writable object directory.
    ///
    /// No hints: a loose object on its own says nothing about where it came
    /// from. `collectReachable` is the one that knows.
    pub fn collectLoose(odb: *Odb, io: Io, options: CollectOptions) ErrorNamespace.Error!Collected {
        return odb.collectWritable(io, options, false);
    }

    /// Every object the writable object directory holds, loose and packed.
    ///
    /// An alternate's objects are not here: they belong to the repository
    /// that holds them, and packing them into this one would make a second
    /// copy rather than move anything.
    pub fn collectAll(odb: *Odb, io: Io, options: CollectOptions) ErrorNamespace.Error!Collected {
        return odb.collectWritable(io, options, true);
    }

    fn collectWritable(odb: *Odb, io: Io, options: CollectOptions, packed_too: bool) ErrorNamespace.Error!Collected {
        var collected: Collected = .{ .arena = .init(odb.backendData().gpa), .entries = &.{} };
        errdefer collected.arena.deinit();
        const arena = collected.arena.allocator();

        var skip: Oid.Set = .empty;
        defer skip.deinit(odb.backendData().gpa);
        for (options.exclude) |oid| try skip.put(odb.backendData().gpa, oid, {});
        for (options.exclude_packs) |base| {
            const p = odb.findPackByName(base) orelse continue;
            var it = p.index.iterate();
            while (try it.next()) |found| try skip.put(odb.backendData().gpa, found.oid, {});
        }

        var entries: std.ArrayList(PackEntry) = .empty;
        defer entries.deinit(odb.backendData().gpa);
        const source = odb.writableSource();
        var top = source.directory().iterate();
        while (try top.next(io)) |entry| {
            if (entry.name.len != 2) continue;
            if (hexPair(entry.name) == null) continue;
            var opened_sub = (try opening.openDirectory(io, source.directory(), entry.name)) orelse continue;
            defer opened_sub.deinit(io);
            const sub = opened_sub.borrow().*;
            var it = sub.iterate();
            while (try it.next(io)) |file| {
                const oid = looseFileOid(odb.backendData().kind, entry.name, file.name) orelse continue;
                if (skip.contains(oid)) continue;
                try entries.append(odb.backendData().gpa, .{ .oid = oid });
            }
        }
        if (packed_too) {
            var seen: Oid.Set = .empty;
            defer seen.deinit(odb.backendData().gpa);
            for (entries.items) |e| try seen.put(odb.backendData().gpa, e.oid, {});
            for (source.packs.items) |named| {
                if (isNamed(options.pass_packs, named.name)) continue;
                const p = &named.pack;
                // Every header of the pack at once, read forward through
                // it, rather than one lookup and chain walk per object.
                const headers = p.headers(odb.backendData().gpa, io) catch |err| {
                    if (opening.readRefusal(err)) return err;
                    var it = p.index.iterate();
                    while (try it.next()) |found| {
                        if (skip.contains(found.oid) or seen.contains(found.oid)) continue;
                        try seen.put(odb.backendData().gpa, found.oid, {});
                        try entries.append(odb.backendData().gpa, .{ .oid = found.oid, .in_pack = true });
                    }
                    continue;
                };
                defer odb.backendData().gpa.free(headers);
                for (headers, 0..) |header, position| {
                    const oid = try p.index.nameAt(@intCast(position));
                    if (skip.contains(oid) or seen.contains(oid)) continue;
                    try seen.put(odb.backendData().gpa, oid, {});
                    try entries.append(odb.backendData().gpa, .{ .oid = oid, .in_pack = true, .header = header });
                }
            }
        }
        try odb.assignHints(arena, io, entries.items, options.threads);
        collected.entries = try arena.dupe(PackEntry, entries.items);
        return collected;
    }

    /// Give every object a delta hint by reading the trees that name it.
    ///
    /// A loose object on its own says nothing about where it came from, and
    /// the delta search orders by exactly that: without a hint, two versions
    /// of one file sort next to two versions of a different file of the same
    /// length, and the window looks at the wrong base. One read per tree
    /// buys the whole ordering.
    fn assignHints(odb: *Odb, arena: Allocator, io: Io, entries: []PackEntry, threads: u16) ErrorNamespace.Error!void {
        const gpa = odb.backendData().gpa;
        const workers = taskCount(threads);
        try odb.assignHeaders(io, entries, workers);

        // The trees, which name everything else. The loose ones are read by
        // the tasks, a batch at a time, into buffers sized here from their
        // headers, and the rest here; every one is parsed here, in order, so
        // the first tree to name an object gives it its hint whatever the
        // tasks' timing.
        var hints: std.AutoHashMapUnmanaged(Oid, []const u8) = .empty;
        defer hints.deinit(gpa);
        var trees: std.ArrayList(TreeRead) = .empty;
        defer trees.deinit(gpa);
        defer for (trees.items) |t| if (t.bytes) |bytes| gpa.free(bytes);
        var failures: std.ArrayList(?ErrorNamespace.Error) = .empty;
        defer failures.deinit(gpa);
        var start: usize = 0;
        while (start < entries.len) {
            trees.clearRetainingCapacity();
            var held: usize = 0;
            var end = start;
            while (end < entries.len and held < hint_batch_bytes) : (end += 1) {
                const head = entries[end].header orelse continue;
                if (head.type != .tree) continue;
                try trees.append(gpa, .{ .oid = entries[end].oid });
                if (workers == 1 or entries[end].in_pack or odb.tooLarge(head.size)) continue;
                const len = std.math.cast(usize, head.size) orelse continue;
                trees.items[trees.items.len - 1].bytes = try gpa.alloc(u8, len);
                held +|= len;
            }
            start = end;
            if (workers > 1) {
                try failures.resize(gpa, trees.items.len);
                try runTasks(TreeReads, TreeReads.work, io, readTaskCount(workers), failures.items, .{ .odb = odb, .trees = trees.items });
            }
            for (trees.items) |*t| {
                // Parsed, a tree's bytes are done with: those read here are
                // held one at a time, whatever the batch has of them.
                defer if (t.bytes) |bytes| {
                    gpa.free(bytes);
                    t.bytes = null;
                };
                const tree_bytes = if (t.filled) t.bytes.? else blk: {
                    if (t.bytes) |unused| gpa.free(unused);
                    t.bytes = null;
                    const found = odb.read(io, t.oid) catch |err| {
                        if (opening.readRefusal(err)) return err;
                        continue;
                    };
                    if (found.type != .tree) {
                        odb.allocator().free(found.bytes);
                        continue;
                    }
                    t.bytes = found.bytes;
                    break :blk found.bytes;
                };
                var it = object.Tree.parse(odb.backendData().kind, tree_bytes).iterate();
                while (it.next() catch null) |child| {
                    if (hints.contains(child.oid)) continue;
                    try hints.put(gpa, child.oid, try arena.dupe(u8, child.name));
                }
            }
        }
        for (entries) |*entry| {
            if (hints.get(entry.oid)) |name| entry.hint = name;
        }
    }

    /// Every entry's header, which also goes with the entry to `writePack`:
    /// the loose ones on `workers` tasks, the rest here after them. A
    /// header that does not read leaves its entry without a hint, as
    /// before; only a refusal to read stops the collection.
    fn assignHeaders(odb: *Odb, io: Io, entries: []PackEntry, workers: usize) ErrorNamespace.Error!void {
        if (workers > 1) {
            const gpa = odb.backendData().gpa;
            const failures = try gpa.alloc(?ErrorNamespace.Error, entries.len);
            defer gpa.free(failures);
            try runTasks(HeaderReads, HeaderReads.work, io, readTaskCount(workers), failures, .{ .odb = odb, .entries = entries });
        }
        for (entries) |*entry| {
            if (entry.header != null) continue;
            // Found in a pack, so read there, not looked for loose first.
            if (entry.in_pack) if (odb.packedHeader(io, entry.oid) catch |err| {
                if (opening.readRefusal(err)) return err;
                continue;
            }) |header| {
                entry.header = header;
                continue;
            };
            entry.header = odb.readHeader(io, entry.oid) catch |err| {
                if (opening.readRefusal(err)) return err;
                continue;
            };
            entry.in_pack = false;
        }
    }

    /// The tasks reading loose entries' headers for `assignHeaders`.
    const HeaderReads = struct {
        odb: *const Odb,
        entries: []PackEntry,

        fn work(task_io: Io, c: HeaderReads, _: usize, i: usize) ErrorNamespace.Error!void {
            if (c.entries[i].in_pack) return;
            const found = (c.odb.readLooseFor(task_io, c.entries[i].oid, .header) catch |err| {
                if (opening.readRefusal(err)) return err;
                return;
            }) orelse return;
            c.entries[i].header = found.header;
        }
    };

    /// A tree `assignHints` reads, into a buffer sized from its header when
    /// it is loose.
    const TreeRead = struct {
        oid: Oid,
        bytes: ?[]u8 = null,
        filled: bool = false,
    };

    /// The tasks reading a batch of loose trees for `assignHints`.
    const TreeReads = struct {
        odb: *const Odb,
        trees: []TreeRead,

        fn work(task_io: Io, c: TreeReads, _: usize, i: usize) ErrorNamespace.Error!void {
            const t = &c.trees[i];
            const into = t.bytes orelse return;
            const found = (c.odb.readLooseFor(task_io, t.oid, .{ .into = into }) catch |err| {
                if (opening.readRefusal(err)) return err;
                return;
            }) orelse return;
            t.filled = found.header.type == .tree;
        }
    };

    /// One pack, as git's repack and gc sort them.
    pub const PackListing = struct {
        /// The base name, `pack-<name>`, borrowed from this database until
        /// it next re-scans.
        name: []const u8,
        /// A `.keep` beside it.
        kept: bool,
        /// That `.keep` a fetch's or a push's under way, which may yet
        /// unpack the pack and take it away: not to be removed, and not to
        /// be counted on for what it holds.
        under_way: bool,
        /// An `.mtimes` beside it: a cruft pack.
        cruft: bool,
        /// A `.promisor` beside it.
        promisor: bool,
        /// The `.pack`'s size and time, in seconds.
        size: u64,
        time: i64,
        objects: u32,
        /// In this database's own directory, not an alternate's: git's
        /// `pack_local`.
        local: bool,
        /// Its source's multi-pack index covers it: git's
        /// `p->multi_pack_index`.
        in_midx: bool,
    };

    /// Which packs `listPacks` lists.
    pub const PackScope = enum {
        /// This database's own directory's.
        own,
        /// Its own, then each alternate's, as git's `repo_for_each_pack`.
        all,
    };

    /// Every pack open in this database, as `scope` asks, in `gpa`, in the
    /// order it holds them; a pack whose `.pack` is gone is left out.
    pub fn listPacks(odb: *Odb, gpa: Allocator, io: Io, scope: PackScope) ErrorNamespace.Error![]PackListing {
        var out: std.ArrayList(PackListing) = .empty;
        errdefer out.deinit(gpa);
        const sources = odb.backendData().sources.items;
        for (sources[0..if (scope == .own) @min(sources.len, 1) else sources.len], 0..) |source, at| {
            const pack_dir = source.packDirectory() orelse continue;
            for (source.packs.items, 0..) |named, position| {
                var name_buf: [Io.Dir.max_name_bytes]u8 = undefined;
                const file = disk_names.beside(&name_buf, named.name, ".pack") orelse continue;
                const stat = pack_dir.statFile(io, file, .{}) catch |err| switch (err) {
                    error.FileNotFound => continue,
                    else => |e| return e,
                };
                const kept = try hasCompanion(io, pack_dir, named.name, ".keep");
                try out.append(gpa, .{
                    .name = named.name,
                    .kept = kept,
                    .under_way = kept and try retention.underWay(odb.backendData().gpa, io, pack_dir, named.name),
                    .cruft = try hasCompanion(io, pack_dir, named.name, ".mtimes"),
                    .promisor = try hasCompanion(io, pack_dir, named.name, ".promisor"),
                    .size = stat.size,
                    .time = date.seconds(stat.mtime),
                    .objects = named.pack.index.count,
                    .local = at == 0,
                    .in_midx = for (source.midx_packs.items) |covered| {
                        if (covered == @as(u32, @intCast(position))) break true;
                    } else false,
                });
            }
        }
        return out.toOwnedSlice(gpa);
    }

    /// Whether a pack, this database's own or an alternate's, holds `oid`:
    /// git's `has_object_pack`. A pack gone at the last scan holds nothing.
    pub fn isPacked(odb: *Odb, oid: Oid) ErrorNamespace.Error!bool {
        for (odb.backendData().sources.items) |source| {
            if ((try source.findPack(oid, &odb.stats)) != null) return true;
        }
        return false;
    }

    /// Whether this database borrows from alternates.
    pub fn hasAlternates(odb: *const Odb) bool {
        return odb.backendData().sources.items.len > 1;
    }

    /// The pack open here by the base name `pack-<name>`, any source's.
    pub fn packNamed(odb: *Odb, base: []const u8) ?*pack.Pack {
        return odb.findPackByName(base);
    }

    fn findPackByName(odb: *Odb, base: []const u8) ?*pack.Pack {
        for (odb.backendData().sources.items) |source| {
            for (source.packs.items) |named| {
                if (std.mem.eql(u8, named.name, base)) return &named.pack;
            }
        }
        return null;
    }

    /// How a repack behaves.
    pub const RepackOptions = struct {
        /// How the pack itself is built.
        pack: PackOptions = .{},
        /// Whether the loose objects the new pack now holds are removed.
        remove_loose: bool = true,
        /// Whether the packs the new one replaces are removed.
        ///
        /// Off, and not because it is hard: removing a pack a *second*
        /// process has open is safe on one platform and refused on another,
        /// and this package cannot tell whether one has. A caller that knows
        /// nothing else is reading the repository turns it on.
        remove_packs: bool = false,
    };

    /// What a repack did.
    pub const RepackReport = struct {
        /// The pack that was written, or `null` when there was nothing to
        /// write. Where `repack` wrote a promisor pack beside it, that one
        /// is reported only when it is the one pack written.
        written: ?pack.WriteReport = null,
        /// How many loose object files were removed.
        loose_removed: u32 = 0,
        /// How many packs the new one replaced and took away.
        packs_removed: u32 = 0,
    };

    /// Put every loose object into a pack and take the loose files away.
    ///
    /// The order is the one a running git has to survive: the pack is
    /// written and made durable, the index beside it likewise, this database
    /// re-scans so that it can read the new pack itself, and only then are
    /// the loose files removed -- and only the ones the new pack is confirmed
    /// to hold. At no point is an object in neither place.
    ///
    /// A reader that misses an object re-scans the pack directory once before
    /// it gives up, which is what closes the remaining window: a git that
    /// listed the packs before this ran and looked for a loose object after
    /// it finished finds the pack on its second look.
    pub fn packLoose(odb: *Odb, io: Io, options: RepackOptions) ErrorNamespace.Error!RepackReport {
        var collected = try odb.collectLoose(io, .{ .threads = options.pack.threads });
        defer collected.deinit();
        return odb.packCollected(io, collected.entries, options);
    }

    /// Put every object the writable directory holds, loose and packed, into
    /// one pack.
    ///
    /// The same order as `packLoose`, and the same rule: nothing is taken
    /// away until the new pack is written, durable and readable here. With
    /// `RepackOptions.remove_packs` the packs it replaces are the ones it
    /// collected from; one that comes while it runs stays.
    pub fn repack(odb: *Odb, io: Io, options: RepackOptions) ErrorNamespace.Error!RepackReport {
        const gpa = odb.backendData().gpa;
        // The packs in the directory now, not those there when it was last
        // read: what is collected is all that is replaced.
        try odb.refresh(io);
        // As git's `repack -a`: a pack with a `.keep` stays as it is and its
        // objects go into no new pack, and the objects of promisor packs go
        // into a promisor pack of their own, so a partial clone still knows
        // which objects a promisor remote can send again.
        var kept: std.ArrayList([]u8) = .empty;
        defer freeNames(gpa, &kept);
        var promised: std.ArrayList([]u8) = .empty;
        defer freeNames(gpa, &promised);
        var plain: std.ArrayList([]u8) = .empty;
        defer freeNames(gpa, &plain);
        // One a fetch or a push under way holds stays too, and what else is
        // to go keeps no object back because of it: it may go itself.
        var under_way: std.ArrayList([]u8) = .empty;
        defer freeNames(gpa, &under_way);
        {
            var opened_pack_dir = try odb.openPackDirectory(io);
            defer opened_pack_dir.deinit(io);
            const pack_dir = opened_pack_dir.borrow().*;
            for (odb.writableSource().packs.items) |named| {
                const list = if (try retention.underWay(gpa, io, pack_dir, named.name))
                    &under_way
                else if (try hasCompanion(io, pack_dir, named.name, ".keep"))
                    &kept
                else if (try hasCompanion(io, pack_dir, named.name, ".promisor"))
                    &promised
                else
                    &plain;
                try list.ensureUnusedCapacity(gpa, 1);
                list.appendAssumeCapacity(try gpa.dupe(u8, named.name));
            }
        }
        const set_aside = try std.mem.concat(gpa, []u8, &.{ kept.items, promised.items });
        defer gpa.free(set_aside);

        var collected = try odb.collectWritable(io, .{ .threads = options.pack.threads, .exclude_packs = set_aside, .pass_packs = under_way.items }, true);
        defer collected.deinit();

        // The promisor pack is written first, so the packs it replaces are
        // gone only once both new packs are in place.
        const promisor = try odb.packPromised(io, promised.items, kept.items, options.pack);
        var report = try odb.packCollected(io, collected.entries, options);
        if (options.remove_packs) {
            var name_bufs: [2]PackBaseName = undefined;
            var written: [2][]const u8 = undefined;
            var count: usize = 0;
            if (promisor) |made| {
                written[count] = packBaseName(&name_bufs[count], "pack", made.name);
                count += 1;
            }
            if (report.written) |made| {
                written[count] = packBaseName(&name_bufs[count], options.pack.prefix, made.name);
                count += 1;
            }
            const replaced = try std.mem.concat(gpa, []u8, &.{ plain.items, promised.items });
            defer gpa.free(replaced);
            report.packs_removed = try odb.removeReplaced(io, replaced, written[0..count]);
        }
        if (report.written == null) report.written = promisor;
        return report;
    }

    /// The objects of the promisor packs `promised` that no pack of `kept`
    /// holds, in one promisor pack; `null` when there are none.
    fn packPromised(odb: *Odb, io: Io, promised: []const []u8, kept: []const []u8, options: PackOptions) ErrorNamespace.Error!?pack.WriteReport {
        const gpa = odb.backendData().gpa;
        if (promised.len == 0) return null;
        var entries: std.ArrayList(PackEntry) = .empty;
        defer entries.deinit(gpa);
        var seen: Oid.Set = .empty;
        defer seen.deinit(gpa);
        // An object a kept pack holds stays there alone.
        for (kept) |base| {
            const p = odb.findPackByName(base) orelse continue;
            var it = p.index.iterate();
            while (try it.next()) |found| try seen.put(gpa, found.oid, {});
        }
        for (promised) |base| {
            const p = odb.findPackByName(base) orelse continue;
            var it = p.index.iterate();
            while (try it.next()) |found| {
                if ((try seen.fetchPut(gpa, found.oid, {})) != null) continue;
                try entries.append(gpa, .{ .oid = found.oid, .in_pack = true });
            }
        }
        if (entries.items.len == 0) return null;
        var opened_pack_dir = try odb.openPackDirectory(io);
        defer opened_pack_dir.deinit(io);
        // The prefix `writePromisor` marks a pack under.
        var named_so = options;
        named_so.prefix = "pack";
        const written = try odb.writePack(io, opened_pack_dir.borrow().*, entries.items, named_so);
        try odb.writePromisor(io, written.name, "", .replace);
        try odb.refresh(io);
        return written;
    }

    /// Remove the packs `replaced` names but those `written` names, as
    /// `removePacks` does, each only when a pack that stays holds every
    /// object of it; how many went.
    fn removeReplaced(odb: *Odb, io: Io, replaced: []const []u8, written: []const []const u8) ErrorNamespace.Error!u32 {
        const gpa = odb.backendData().gpa;
        const source = odb.writableSource();
        var staying: std.ArrayList(*const pack.Pack) = .empty;
        defer staying.deinit(gpa);
        // The new packs, opened last, hold nearly every object: they are
        // asked first.
        var at = source.packs.items.len;
        while (at > 0) {
            at -= 1;
            const named = source.packs.items[at];
            if (isNamed(replaced, named.name) and !isNamed(written, named.name)) continue;
            if (!try odb.counts(io, source, named, .staying)) continue;
            try staying.append(gpa, &named.pack);
        }
        var doomed: std.ArrayList([]const u8) = .empty;
        defer doomed.deinit(gpa);
        for (replaced) |base| {
            // A repack of the same objects with the same settings writes
            // the same bytes, which gives the same checksum and so the
            // same name: the new pack *is* the old one, and removing it
            // would remove the repository.
            if (isNamed(written, base)) continue;
            const old = for (source.packs.items) |named| {
                if (std.mem.eql(u8, named.name, base)) break &named.pack;
            } else continue;
            if (try heldByAll(staying.items, old)) try doomed.append(gpa, base);
        }
        return odb.removePacks(io, doomed.items);
    }

    /// Whether every object of `old` is in one of `staying`.
    fn heldByAll(staying: []const *const pack.Pack, old: *const pack.Pack) ErrorNamespace.Error!bool {
        var it = old.index.iterate();
        objects: while (try it.next()) |found| {
            for (staying) |p| if ((try p.index.find(found.oid)) != null) continue :objects;
            return false;
        }
        return true;
    }

    fn isNamed(names: []const []const u8, name: []const u8) bool {
        for (names) |one| if (std.mem.eql(u8, one, name)) return true;
        return false;
    }

    /// The longest name `packBaseName` makes.
    const PackBaseName = [pack.WriteOptions.max_prefix + 1 + hash.max_hex_len]u8;

    /// A written pack's base name, `<prefix>-<name>`, in `buf`.
    fn packBaseName(buf: *PackBaseName, prefix: []const u8, name: Oid) []const u8 {
        var hex: [hash.max_hex_len]u8 = undefined;
        return std.mem.print(buf, "{s}-{s}", .{ prefix, name.hex(&hex) }) catch aegis.assert.never("the writer held the prefix to max_prefix bytes, and a hex name is at most max_hex_len digits");
    }

    fn freeNames(gpa: Allocator, names: *std.ArrayList([]u8)) void {
        for (names.items) |name| gpa.free(name);
        names.deinit(gpa);
    }

    /// Whether `<base><extension>` is beside the pack.
    fn hasCompanion(io: Io, pack_dir: Io.Dir, base: []const u8, extension: []const u8) ErrorNamespace.Error!bool {
        // A name past the longest a file can have names none.
        var name_buf: [Io.Dir.max_name_bytes]u8 = undefined;
        const name = disk_names.beside(&name_buf, base, extension) orelse return false;
        disk_names.access(io, pack_dir, name) catch |err| switch (err) {
            error.FileNotFound => return false,
            else => |e| return e,
        };
        return true;
    }

    /// `entries` in one pack, read here, and then, as `options` says, the
    /// loose files of those it holds gone.
    fn packCollected(odb: *Odb, io: Io, entries: []const PackEntry, options: RepackOptions) ErrorNamespace.Error!RepackReport {
        if (entries.len == 0) return .{};
        const source = odb.writableSource();
        var pack_dir = try odb.openPackDirectory(io);
        defer pack_dir.deinit(io);

        const written = try odb.writePack(io, pack_dir.borrow().*, entries, options.pack);

        // The new pack has to be readable here before anything is taken
        // away, because it is this database that will be asked for those
        // objects next.
        try odb.refresh(io);

        var report: RepackReport = .{ .written = written };
        var base_buf: PackBaseName = undefined;
        const opened = odb.findPackByName(packBaseName(&base_buf, options.pack.prefix, written.name)) orelse return report;

        if (options.remove_loose) {
            var doomed: std.ArrayList(Oid) = .empty;
            defer doomed.deinit(odb.backendData().gpa);
            for (entries) |entry| {
                // Found only in packs: there is no loose file to remove.
                if (entry.in_pack) continue;
                // Never remove a loose object the pack does not hold. The
                // pack was written from this list, so this is a belt on top
                // of a brace -- and it is the one that makes a mistake here
                // a wasted syscall rather than a lost object.
                if ((try opened.index.find(entry.oid)) == null) continue;
                try doomed.append(odb.backendData().gpa, entry.oid);
            }
            // On the reading tasks: a removal waits on the file system, and
            // they wait together.
            const failures = try odb.backendData().gpa.alloc(?ErrorNamespace.Error, doomed.items.len);
            defer odb.backendData().gpa.free(failures);
            // How many loose objects the tasks removed.
            const Oids = aegis.units.Count(Oid, u32);
            const Removed = aegis.Atomic(Oids);
            var removed = Removed.init(Oids.fromRaw(0));
            const Remove = struct {
                const Self = @This();
                odb: *const Odb,
                dir: aegis.own.Unowned(Io.Dir),
                doomed: []const Oid,
                removed: *Removed,
                fn work(task_io: Io, c: Self, _: usize, i: usize) ErrorNamespace.Error!void {
                    var path_buf: [hash.max_hex_len + 2]u8 = undefined;
                    const path = c.odb.loosePath(c.doomed[i], &path_buf);
                    // A file not removed stays loose, which is no harm; a
                    // cancel is not that.
                    c.dir.get().deleteFile(task_io, path) catch |err| switch (err) {
                        error.Canceled => return error.Canceled,
                        else => return,
                    };
                    _ = c.removed.fetchAddWrapping(Oids.fromRaw(1), .monotonic);
                }
            };
            try runTasks(Remove, Remove.work, io, readTaskCount(taskCount(options.pack.threads)), failures, .{
                .odb = odb,
                .dir = .of(source.directory()),
                .doomed = doomed.items,
                .removed = &removed,
            });
            report.loose_removed = removed.load(.monotonic).raw();
        }

        return report;
    }

    /// git's `unlink_pack_path` without force: `base`'s files gone, in
    /// git's order -- the `.idx` first, so that a reader, which finds packs
    /// by their index, no longer finds it before its `.pack` goes -- unless
    /// a `.keep` is beside it; whether its `.pack` went.
    pub fn removePackFiles(io: Io, pack_dir: Io.Dir, base: []const u8) ErrorNamespace.Error!bool {
        if (try hasCompanion(io, pack_dir, base, ".keep")) return false;
        var name_buf: [Io.Dir.max_name_bytes]u8 = undefined;
        var removed = false;
        for ([_][]const u8{ ".idx", ".pack", ".rev", ".keep", ".bitmap", ".promisor", ".mtimes" }) |extension| {
            const name = disk_names.beside(&name_buf, base, extension) orelse continue;
            fs.deleteFile(io, pack_dir, name) catch |err| switch (err) {
                error.FileNotFound => continue,
                else => |e| return e,
            };
            if (std.mem.eql(u8, extension, ".pack")) removed = true;
        }
        return removed;
    }

    /// git's `gc` over what `prepare_packed_git_one` reports as garbage in
    /// this database's own pack directory: the files of each base name
    /// that has an `.idx` and no `.pack` (its `.rev`, `.bitmap`, `.keep`,
    /// `.promisor` and `.mtimes` with it); the multi-pack index's files and
    /// any other name are left. Every pack is closed first, and opened
    /// again after. How many files went.
    pub fn removePackGarbage(odb: *Odb, io: Io) ErrorNamespace.Error!u32 {
        const gpa = odb.backendData().gpa;
        const pack_dir = odb.writableSource().packDirectory() orelse return 0;
        var names: std.ArrayList([]u8) = .empty;
        defer freeNames(gpa, &names);
        var it = pack_dir.iterate();
        while (try it.next(io)) |entry| {
            if (std.mem.startsWith(u8, entry.name, "multi-pack-index")) continue;
            for ([_][]const u8{ ".idx", ".rev", ".pack", ".bitmap", ".keep", ".promisor", ".mtimes" }) |ext| {
                if (std.mem.endsWith(u8, entry.name, ext)) break;
            } else continue;
            try names.ensureUnusedCapacity(gpa, 1);
            names.appendAssumeCapacity(try gpa.dupe(u8, entry.name));
        }
        byte_order.bytes([]u8, names.items);
        var doomed: std.ArrayList([]const u8) = .empty;
        defer doomed.deinit(gpa);
        // `report_pack_garbage`: the names in order, each base up to its
        // last dot, a base whose files hold an `.idx` and no `.pack`.
        var first: usize = 0;
        while (first < names.items.len) {
            const base = names.items[first][0 .. std.mem.findScalarLast(u8, names.items[first], '.').? + 1];
            var last = first;
            var seen_pack = false;
            var seen_idx = false;
            while (last < names.items.len and std.mem.startsWith(u8, names.items[last], base)) : (last += 1) {
                const ext = names.items[last][base.len..];
                seen_pack = seen_pack or std.mem.eql(u8, ext, "pack");
                seen_idx = seen_idx or std.mem.eql(u8, ext, "idx");
            }
            if (seen_idx and !seen_pack) for (names.items[first..last]) |name| try doomed.append(gpa, name);
            first = last;
        }
        if (doomed.items.len == 0) return 0;
        odb.closePacks(0, io);
        // The removal's error is the one to report; a read that misses re-scans
        // the packs left. A cancel that lands in the scan is put back.
        errdefer odb.scanPacks(io, 0) catch |err| if (err == error.Canceled) io.recancel();
        for (doomed.items) |name| try deleteIfThere(io, pack_dir, name);
        try odb.scanPacks(io, 0);
        return @intCast(doomed.items.len);
    }

    /// The packs of this database's own directory that `names` names --
    /// base names, `pack-<name>` -- taken away as git's repack removes a
    /// redundant pack: each one's files in `unlink_pack_path`'s order, a
    /// pack with a `.keep` left; and when the multi-pack index names one of
    /// them, the index with its bitmaps and reverse indexes too, as git's
    /// `clear_midx_file`. The loose objects written since the last
    /// `syncBatch` are made durable before any goes. Every pack is closed
    /// first, as Windows will not remove a file held open, and opened again
    /// after. How many went.
    pub fn removePacks(odb: *Odb, io: Io, names: []const []const u8) ErrorNamespace.Error!u32 {
        if (names.len == 0) return 0;
        const source = odb.writableSource();
        const pack_dir = source.packDirectory() orelse return 0;
        // An object loosened out of one of them has its name in the pack
        // alone until its fan-out directory is synced.
        try odb.syncBatch(io);
        var in_midx = false;
        if (source.midx) |*m| for (names) |name| {
            var listed = m.packNames();
            while (listed.next()) |text| if (std.mem.eql(u8, text, name)) {
                in_midx = true;
            };
        };
        odb.closePacks(0, io);
        // The removal's error is the one to report; a read that misses re-scans
        // the packs left. A cancel that lands in the scan is put back.
        errdefer odb.scanPacks(io, 0) catch |err| if (err == error.Canceled) io.recancel();
        if (in_midx) {
            var it = pack_dir.iterate();
            var doomed: std.ArrayList([]u8) = .empty;
            defer freeNames(odb.backendData().gpa, &doomed);
            while (try it.next(io)) |entry| {
                if (!std.mem.startsWith(u8, entry.name, "multi-pack-index")) continue;
                if (!std.mem.eql(u8, entry.name, "multi-pack-index") and !std.mem.endsWith(u8, entry.name, ".bitmap") and !std.mem.endsWith(u8, entry.name, ".rev")) continue;
                try doomed.append(odb.backendData().gpa, try odb.backendData().gpa.dupe(u8, entry.name));
            }
            for (doomed.items) |name| try deleteIfThere(io, pack_dir, name);
        }
        var count: u32 = 0;
        for (names) |name| {
            if (try removePackFiles(io, pack_dir, name)) count += 1;
        }
        try odb.scanPacks(io, 0);
        return count;
    }

    /// Close every pack of one source, and its multi-pack index, until the
    /// next scan.
    fn closePacks(odb: *Odb, source_index: usize, io: Io) void {
        const gpa = odb.backendData().gpa;
        const source = odb.backendData().sources.items[source_index];
        for ([_][]const *storage.NamedPack{ source.packs.items, source.retired.items }) |list| for (list) |named| {
            named.deinit(gpa, io);
            gpa.destroy(named);
        };
        source.packs.clearRetainingCapacity();
        source.retired.clearRetainingCapacity();
        source.packsChanged();
        source.dropMidx();
        // The delta base cache is keyed on which pack an offset was in, and
        // the packs are about to be renumbered.
        odb.backendData().cache.clear();
        odb.backendData().generation +%= 1;
    }

    /// A pack this database is filling, from `beginPack` until
    /// `finishPack` or `abortPack` releases it.
    pub const OpenPack = *Filling;

    /// What an `OpenPack` holds.
    pub const Filling = struct {
        /// The pack's file; `null` for one begun while `holdWrites` held
        /// writes back, whose objects go where `write` puts them.
        file: ?struct {
            writer: *pack.Writer,
            /// The directory the pack is in, whose one owner this is.
            dir: fs.OwnedDir,
        },
    };

    /// Begin a pack in this database's own `objects/pack`, for a caller
    /// about to write many objects at once.
    ///
    /// The count is not stated, because the caller that wants this -- one
    /// staging a working tree -- does not know it until the walk is over.
    /// `finishPack` is what closes it; `abortPack` leaves nothing behind.
    pub fn beginPack(odb: *Odb, io: Io, options: PackOptions) ErrorNamespace.Error!OpenPack {
        const gpa = odb.backendData().gpa;
        const filling = try gpa.create(Filling);
        errdefer gpa.destroy(filling);
        if (odb.backendData().held != null) {
            filling.* = .{ .file = null };
            return filling;
        }
        var dir = try odb.openPackDirectory(io);
        errdefer dir.deinit(io);
        const writer = try pack.Writer.open(gpa, io, dir.borrow().*, .{ .kind = odb.backendData().kind }, .{
            .fsync = odb.backendData().options.fsync,
            .compression = options.compression,
            .shared = odb.backendData().options.shared,
        });
        filling.* = .{ .file = .{ .writer = writer, .dir = dir.move() } };
        return filling;
    }

    /// Write an object into an open pack rather than as a loose file.
    ///
    /// An object the database already holds, or that this pack already
    /// holds, is not written again -- which is the same rule `write`
    /// follows, and what keeps a tree staged twice from being two entries.
    pub fn writeInto(odb: *Odb, io: Io, filling: OpenPack, t: object.Type, bytes: []const u8) ErrorNamespace.Error!Oid {
        const writer = if (filling.file) |file| file.writer else return odb.write(io, t, bytes);
        const named = hash.Hasher.nameObject(odb.backendData().kind, odb.hashOptions(), t.name(), bytes);
        if (named.collision_attack) return error.CollisionAttack;
        const oid = named.oid;
        if (writer.holds(oid) or try odb.freshen(io, oid)) {
            odb.stats.loose_present += 1;
            return oid;
        }
        _ = try writer.add(oid, t, bytes);
        odb.stats.packed_written += 1;
        return oid;
    }

    /// `writeInto` of an object read from `in`, `from.size` bytes, never
    /// held: hashed into its name and deflated into the pack as it is read,
    /// as git's bulk-checkin writes a large blob (`index_blob_bulk_checkin`),
    /// and taken back out of the pack where it or the database holds the
    /// object already (git's `already_written`). `from.hash` is this
    /// database's. A reader that fails is `error.ReadFailed`, its own error
    /// saying why, and one that ends early `error.ShortRead`: either leaves
    /// the pack to be aborted.
    pub fn writeIntoFrom(odb: *Odb, io: Io, filling: OpenPack, in: *Io.Reader, from: pack.Writer.From) ErrorNamespace.Error!Oid {
        const writer = if (filling.file) |file| file.writer else return odb.writeRead(io, in, from);
        var options = from;
        options.hash = odb.hashOptions();
        const added = try writer.addFrom(io, in, options);
        if (!added.new) {
            odb.stats.loose_present += 1;
            return added.oid;
        }
        if (try odb.freshen(io, added.oid)) {
            try writer.dropLast(io);
            odb.stats.loose_present += 1;
            return added.oid;
        }
        odb.stats.packed_written += 1;
        return added.oid;
    }

    /// `write` of an object read from `in`, held whole.
    fn writeRead(odb: *Odb, io: Io, in: *Io.Reader, from: pack.Writer.From) ErrorNamespace.Error!Oid {
        const gpa = odb.backendData().gpa;
        const bytes = try gpa.alloc(u8, try odb.wholeLength(from.size));
        defer gpa.free(bytes);
        in.readSliceAll(bytes) catch |err| return switch (err) {
            error.ReadFailed => error.ReadFailed,
            error.EndOfStream => error.ShortRead,
        };
        if (from.expect) |expected| {
            const named = hash.Hasher.nameObject(odb.backendData().kind, odb.hashOptions(), from.type.name(), bytes);
            if (!named.oid.eql(expected)) return error.ObjectNameMismatch;
        }
        return odb.write(io, from.type, bytes);
    }

    /// Close a pack begun with `beginPack` and make this database able to
    /// read it.
    ///
    /// A pack with nothing in it is not written at all: `null` comes back
    /// and the directory is as it was. So it is with one whose objects are
    /// in memory (`holdWrites`).
    pub fn finishPack(odb: *Odb, io: Io, filling: OpenPack) ErrorNamespace.Error!?pack.WriteReport {
        defer odb.releasePack(io, filling);
        const writer = if (filling.file) |file| file.writer else return null;
        if (writer.count() == 0) {
            writer.abort(io);
            return null;
        }
        const report = try writer.finish(io);
        try odb.refresh(io);
        return report;
    }

    /// Give up on a pack begun with `beginPack`, leaving nothing behind but
    /// what went to memory (`holdWrites`).
    pub fn abortPack(odb: *Odb, io: Io, filling: OpenPack) void {
        if (filling.file) |file| file.writer.abort(io);
        odb.releasePack(io, filling);
    }

    fn releasePack(odb: *Odb, io: Io, filling: OpenPack) void {
        if (filling.file) |*file| {
            file.writer.deinit(io);
            file.dir.deinit(io);
        }
        odb.backendData().gpa.destroy(filling);
    }

    /// How many packs are open. A caller measuring a repository asks here.
    pub fn packCount(odb: *const Odb) usize {
        var n: usize = 0;
        for (odb.backendData().sources.items) |s| n += s.packs.items.len;
        return n;
    }

    /// How many of this database's object directories have a multi-pack
    /// index that parsed.
    pub fn multiPackIndexCount(odb: *const Odb) usize {
        var n: usize = 0;
        for (odb.backendData().sources.items) |s| n += @intFromBool(s.midx != null);
        return n;
    }
};

/// A writer for an object too large to hold in memory.
///
/// Bytes go through it, `finish` names the object and puts it in the
/// database, and `abort` leaves the database as it was. The stated size
/// must be right: it goes into the header the name is taken over.
pub const ObjectStream = struct {
    pub const Error = ErrorNamespace.Error;

    odb: *Odb,
    /// The objects directory, lent by the database.
    dir: aegis.own.Unowned(Io.Dir),
    temp: [128]u8,
    temp_len: usize,
    /// The temporary file, open until the object is finished or abandoned.
    file: ?fs.OwnedFile,
    file_writer: Io.File.Writer,
    compress: warp.Deflate,
    compressed_writer: warp.Deflate.Writer,
    input_writer: Io.Writer,
    hasher: hash.Hasher,
    window: []u8,
    out_buffer: []u8,
    remaining: u64,
    /// The file time the object is given, seconds past the epoch, or
    /// `null` for now, as `Odb.loosen` sets one.
    time: ?i64 = null,
    /// The name the object must have, as a download is named before it
    /// comes: another is `ObjectNameMismatch`, and nothing is written.
    expected: ?Oid = null,
    /// Whether the object is written loose here whatever else holds it, as
    /// `Odb.own` and `Odb.loosen` copy one out of a pack or an alternate.
    copy: bool = false,
    /// Its bytes, while they are kept in memory (`Odb.holdWrites`) rather
    /// than written to `file`; `bytes` is `null` once the database has them.
    in_memory: ?struct { type: object.Type, bytes: ?[]u8 } = null,
    finished: bool = false,
    /// Why `writer` last failed: `error.CorruptLooseObject` for more
    /// bytes than the stated size, else the write's own error.
    failure: ?ErrorNamespace.Error = null,

    /// Where the object's bytes go; `failure` names a `WriteFailed`.
    pub fn writer(s: *ObjectStream) *Io.Writer {
        return &s.input_writer;
    }

    fn drain(w: *Io.Writer, data: []const []const u8, splat: usize) Io.Writer.Error!usize {
        const s: *ObjectStream = @alignCast(@fieldParentPtr("input_writer", w)); // this function is installed only on a Stream's input_writer
        var total: usize = 0;
        for (data[0 .. data.len - 1]) |slice| {
            total = std.math.add(usize, total, slice.len) catch return error.WriteFailed;
        }
        const pattern = data[data.len - 1];
        const repeated = std.math.mul(usize, pattern.len, splat) catch return error.WriteFailed;
        total = std.math.add(usize, total, repeated) catch return error.WriteFailed;
        if (total > s.remaining) {
            s.failure = error.CorruptLooseObject;
            return error.WriteFailed;
        }

        for (data[0 .. data.len - 1]) |slice| s.write(slice) catch |err| {
            s.failure = err;
            return error.WriteFailed;
        };
        for (0..splat) |_| s.write(pattern) catch |err| {
            s.failure = err;
            return error.WriteFailed;
        };
        return total;
    }

    /// Feed bytes, hashing as they go.
    pub fn write(s: *ObjectStream, bytes: []const u8) ErrorNamespace.Error!void {
        aegis.assert.invariant(!s.finished, "a finished or aborted stream takes no more bytes");
        if (bytes.len > s.remaining) return error.CorruptLooseObject;
        s.hasher.update(bytes);
        const left = s.remaining;
        s.remaining -= bytes.len;
        if (s.in_memory) |body| {
            const all = body.bytes orelse aegis.assert.never("the bytes are the stream's until it is finished");
            @memcpy(all[all.len - @as(usize, @intCast(left)) ..][0..bytes.len], bytes);
            return;
        }
        // A writer says only that it failed; the file's writer keeps why.
        s.compressed_writer.interface.writeAll(bytes) catch return s.file_writer.err orelse error.WriteFailed;
    }

    /// Close the object and put it in the database, unless a file of the
    /// database holds it already (`Odb.write`). Returns its name.
    pub fn finish(s: *ObjectStream, io: Io) ErrorNamespace.Error!Oid {
        aegis.assert.invariant(!s.finished, "a stream is finished once, and never after it is aborted");
        if (s.remaining != 0) return error.CorruptLooseObject;
        if (s.in_memory != null) return s.finishInMemory(io);
        s.compressed_writer.finish() catch return s.file_writer.err orelse error.WriteFailed;
        s.file_writer.interface.flush() catch return s.file_writer.err orelse error.WriteFailed;

        const oid = s.hasher.final();
        if (s.hasher.collisionAttack()) return error.CollisionAttack;
        if (s.expected) |want| if (!want.eql(oid)) {
            s.discard(io);
            return error.ObjectNameMismatch;
        };
        // One the database holds is kept as it is, however it is stored and
        // compressed, as git's `stream_loose_object` keeps it.
        if (!s.copy and try s.odb.freshen(io, oid)) {
            s.discard(io);
            s.finished = true;
            s.odb.stats.loose_present += 1;
            return oid;
        }
        try fs.syncFile(io, s.file.?.borrow().*, .{ .policy = s.odb.looseSync() });
        s.file.?.deinit(io);
        s.file = null;
        var hex: [hash.max_hex_len]u8 = undefined;
        const text = oid.hex(&hex);
        if (s.dir.get().createDir(io, text[0..2], .default_dir)) |_| {
            try fs.adjustShared(io, s.dir.get(), text[0..2], s.odb.backendData().options.shared);
        } else |err| switch (err) {
            error.PathAlreadyExists => {},
            else => |e| return e,
        }
        var final_buf: [hash.max_hex_len + 2]u8 = undefined;
        const final_path = looseName(oid, &final_buf);
        const temp = s.temp[0..s.temp_len];
        // The time before the name, as `writeLoose` sets it.
        if (s.time) |seconds| fs.setTimestamps(io, s.dir.get(), temp, .{ .modify_timestamp = .{ .new = date.timestamp(seconds) } }) catch |err| {
            // The error is the one to report; a temporary object left behind is what `git gc` prunes.
            fs.removeLeftover(io, s.dir.get(), temp);
            return err;
        };
        // Before the call that a cancel may end with the object in place.
        s.odb.noteLooseName(oid);
        finalizeLoose(io, s.dir.get(), temp, final_path, s.odb.backendData().options.create_object) catch |err| {
            // The error is the one to report; a temporary object left behind is what `git gc` prunes.
            fs.removeLeftover(io, s.dir.get(), temp);
            return err;
        };
        s.finished = true;
        s.odb.listLooseObject(oid);
        return oid;
    }

    /// `finish` of an object kept in memory. Where its database holds no
    /// writes back any more it is written like any other.
    fn finishInMemory(s: *ObjectStream, io: Io) ErrorNamespace.Error!Oid {
        const body = &s.in_memory.?;
        const bytes = body.bytes orelse aegis.assert.never("the bytes are the stream's until it is finished");
        const oid = s.hasher.final();
        if (s.hasher.collisionAttack()) return error.CollisionAttack;
        if (s.expected) |want| if (!want.eql(oid)) return error.ObjectNameMismatch;
        const data = s.odb.backendData();
        if (!try s.odb.present(io, oid)) {
            if (data.held) |*held| {
                try held.add(data.gpa, oid, .{ .type = body.type, .bytes = bytes });
                body.bytes = null;
            } else try s.odb.writeLoose(io, body.type, bytes, oid, null);
        }
        s.finished = true;
        return oid;
    }

    /// Give up, leaving the database as it was.
    pub fn abort(s: *ObjectStream, io: Io) void {
        if (!s.finished) {
            s.discard(io);
            s.finished = true;
        }
        s.release();
    }

    fn release(s: *ObjectStream) void {
        const gpa = s.odb.backendData().gpa;
        if (s.in_memory) |*body| {
            if (body.bytes) |bytes| gpa.free(bytes);
            body.bytes = null;
            return;
        }
        s.compress.deinit();
        gpa.free(s.window);
        gpa.free(s.out_buffer);
    }

    /// Close the temporary file and remove it.
    fn discard(s: *ObjectStream, io: Io) void {
        if (s.in_memory != null) return;
        if (s.file) |*file| file.deinit(io);
        s.file = null;
        // Abandoning cannot fail; a temporary object left behind is what `git gc` prunes.
        fs.removeLeftover(io, s.dir.get(), s.temp[0..s.temp_len]);
    }

    /// Release the stream's buffers after a successful `finish`.
    pub fn deinit(s: *ObjectStream, io: Io) void {
        if (!s.finished) {
            s.abort(io);
        } else s.release();
        s.* = undefined;
    }
};

/// One object to put in a pack.
pub const PackEntry = struct {
    oid: Oid,
    /// The path the object was found at, or empty where there is none.
    ///
    /// It is a hint for the delta search and nothing else: objects whose
    /// paths end the same way are usually versions of one file and so delta
    /// well against each other, which is the whole of git's ordering
    /// heuristic. A wrong hint costs compression and nothing else.
    hint: []const u8 = &.{},
    /// A bitmap hash cache supplies the same hint without its path string.
    hint_hash: ?u32 = null,
    /// The object's type and size, when the caller has already read them,
    /// as `collectLoose` and `collectAll` have; `writePack` then does not
    /// read them again. The pack is written from the object itself, so a
    /// wrong header costs a second read and the order, never the pack.
    header: ?object.Header = null,
    /// Whether `header` was read from a pack, and no loose copy was found,
    /// as `collectAll` says of what it found only in packs: `writePack`
    /// then reads the object from the packs without looking for a loose
    /// copy first.
    in_pack: bool = false,
};

/// Which delta encoding a pack is written with.
pub const DeltaEncoding = enum {
    /// A delta against an entry earlier in the same pack, named by how far
    /// back it is. Smaller, and what git writes by default.
    offset,
    /// A delta against a name. Larger by the width of a hash, and readable
    /// by a reader that cannot seek within the pack.
    reference,
    /// No deltas. Every object is written whole.
    none,
};

/// How a pack is built out of a set of objects.
pub const PackOptions = struct {
    /// Retain the result until its ref transaction finishes.
    keep: bool = false,
    /// The database the pack is written into, whose `core.fsync` and
    /// `core.sharedRepository` its files follow: another repository's, when
    /// its directory is what `writePack` is given. `null` is this one.
    into: ?*const Odb = null,
    /// How many tasks build the pack, through the caller's `std.Io`
    /// (`Io.Group.async`): zero for one per processor the machine has, one
    /// for none at all — the writer then runs on the calling task alone,
    /// with the loose-body cache below. Above one, the tasks read loose
    /// objects, inflate the whole objects of packs, search for deltas and
    /// deflate entries ahead of the writer, while the deltas packs hold and
    /// the writing stay on the calling task in pack order. The search is cut
    /// into groups of objects that depend on the objects alone (`Build`), so
    /// every value writes the same bytes. An Io that cannot run a task in
    /// parallel runs it inline. Reading and deflating tasks never allocate:
    /// the calling task sizes and allocates everything they fill, and, when
    /// objects come from packs, a decoder and a 64 KiB read buffer for each
    /// task. Searching tasks allocate their delta indexes and candidates
    /// from the database's allocator one call at a time, under a lock of
    /// this write's, so it need not be thread-safe. A `-fsingle-threaded`
    /// build always uses one.
    threads: u16 = 0,
    /// How many objects already written each new one is tried against.
    /// git's default is ten. Zero writes no deltas.
    window: u32 = 10,
    /// How long a delta chain may get. git's default is fifty.
    depth: u32 = 50,
    /// Which delta encoding to write.
    delta: DeltaEncoding = .offset, // an option
    /// How many bytes of window objects to hold at once. The window is
    /// emptied from the oldest end until it fits, so this is the bound on
    /// what building a pack costs in memory whatever the objects are.
    window_bytes: aegis.units.Bytes(usize) = .fromRaw(32 << 20),
    /// How many bytes of loose-object bodies the ordering pass may retain for
    /// the write pass, when `threads` is one. A retained object is opened
    /// and inflated once instead of twice. Objects that do not fit the
    /// remaining budget take the old two-read path; there is no eviction.
    /// Zero disables the cache.
    loose_cache_bytes: aegis.units.Bytes(usize) = .fromRaw(64 << 20),
    /// How many bytes the tasks may hold ahead of the writer, when `threads`
    /// is not one. Objects go through in batches, three under way at once:
    /// the tasks read one and deflate another while the calling task
    /// searches the one between for deltas. Each object is charged its size
    /// for its body and `pack.Deflater.room(size)` for its deflated entry,
    /// and a batch takes objects while their charges fit a third of this,
    /// and always at least one. An object whose charge alone is larger is
    /// read and deflated straight into the pack, on the calling task, one
    /// such object at a time.
    batch_bytes: aegis.units.Bytes(usize) = .fromRaw(64 << 20),
    /// An object larger than this is never searched for a delta nor kept
    /// in the window as a base, as git's `no_try_delta`; a delta a pack
    /// already holds for it is still reused. git's `core.bigFileThreshold`,
    /// which `Odb.packOptions` reads, and the same default.
    big_file_bytes: aegis.units.Bytes(u64) = .fromRaw(policy_mod.default_big_file_bytes),
    /// How hard the entries are compressed.
    compression: pack.Compression = .default,
    /// Write the pack's reverse index too: `pack.WriteOptions.reverse_index`.
    reverse_index: bool = false,
    /// Write objects that come from packs as their packs store them, as git
    /// does unless told `--no-reuse-delta` and `--no-reuse-object`: a delta
    /// whose base is written before it is copied rather than searched for,
    /// and an object written whole is copied rather than deflated again, at
    /// the compression its pack has. Each copy is checked against the CRC
    /// in its pack's index. Off, every object is read, searched and
    /// deflated as if it were loose.
    reuse_packed: bool = true,
    /// Write a cruft pack: each object's time, looked up here, goes into
    /// the `.mtimes` beside the pack (`pack.WriteOptions.mtimes`). Ignored
    /// for a pack streamed to a caller. Borrowed for the write.
    mtimes: ?*const Oid.Map(u32) = null,
    /// `pack.indexVersion`: `pack.WriteOptions.index_version`.
    index_version: u2 = 2,
    /// `pack-objects --delta-islands`: no object written as a delta of one
    /// in fewer islands; a stored delta that would be is written again.
    /// Borrowed for the write.
    islands: ?*const islands_mod.Islands = null,
    /// The files' names before `-<name>`: `pack.WriteOptions.prefix`. The
    /// database finds a pack by any name; what it reports and removes by
    /// name assumes `pack`.
    prefix: []const u8 = "pack",
};

/// How many tasks `threads` asks for.
fn taskCount(threads: u16) usize {
    if (builtin.single_threaded) return 1;
    if (threads != 0) return threads;
    return std.Thread.getCpuCount() catch 1;
}

/// The most tasks that read loose objects at once. Each read opens and
/// closes a file, and beyond a few at a time those contend in the kernel on
/// the process's descriptor table. Measured on macOS: opening and reading
/// 35,512 warm loose objects took 203 ms on four tasks, 240 on six, 425 on
/// eight and 1,267 on sixteen, against 541 on one; the whole bench pack,
/// from a fresh copy, took 2.3 s with four reading, 2.0 with six or eight
/// and 3.3 with sixteen. Deflating has no such limit and uses every task.
const read_task_limit = 6;

/// How many bytes of trees `collectLoose` and `collectAll` read ahead of
/// parsing them, when tasks read them.
const hint_batch_bytes = 8 << 20;

fn readTaskCount(workers: usize) usize {
    return @min(workers, read_task_limit);
}

/// Items shared out among tasks of `io`, each calling `work(context, io,
/// worker, item)` for the items it takes. Tasks go through `Io.Group.async`,
/// so an Io that cannot run one in parallel runs it inline, and a cancel
/// reaches every task at its next item. A failed item stops the items after
/// it from starting; `finish` returns the failure of the first item in
/// order, whatever the order the tasks met them in.
///
/// The items from `limited_from` on open files, and only workers below
/// `limited_workers` take them, those first: opening files contends in the
/// kernel (`read_task_limit`). The others are anyone's.
fn TaskSet(comptime Context: type, comptime work: fn (Io, Context, usize, usize) Error!void) type {
    return struct {
        io: Io,
        failures: []?Error,
        context: Context,
        limited_from: usize,
        limited_workers: usize,
        /// The next item before `limited_from`, and from it, a worker takes:
        /// each claims it by its index.
        next_open: Claimed = Claimed.init(Claims.fromRaw(0)),
        next_limited: Claimed = Claimed.init(Claims.fromRaw(0)),
        /// The first item in order that failed, past every item while none has.
        lowest_failed: aegis.Atomic(Item) = aegis.Atomic(Item).init(Item.fromRaw(std.math.maxInt(usize))),
        /// Whether a task met a cancelation. Meeting one consumes the
        /// request, and a task the Io ran inline may have met the calling
        /// task's, so the others are then canceled explicitly.
        canceled: aegis.Atomic(Cancel) = aegis.Atomic(Cancel).init(.running),
        group: Io.Group = .init,

        const Self = @This();
        const Item = aegis.id.Id(Self, usize);
        const Claims = aegis.units.Count(Self, usize);
        const Claimed = aegis.Atomic(Claims);
        const Cancel = enum(u8) { running, canceled };

        fn take(set: *Self, worker: usize) ?usize {
            if (worker < set.limited_workers) {
                const limited = set.next_limited.fetchAddWrapping(Claims.fromRaw(1), .monotonic);
                if (limited.compare(.fromRaw(set.failures.len)) == .lt) return limited.raw();
            }
            const open = set.next_open.fetchAddWrapping(Claims.fromRaw(1), .monotonic);
            if (open.compare(.fromRaw(set.limited_from)) == .lt) return open.raw();
            return null;
        }

        fn run(set: *Self, worker: usize) void {
            while (set.take(worker)) |i| {
                if (Item.fromRaw(i).compare(set.lowest_failed.load(.monotonic)) == .gt) continue;
                const outcome: Error!void = if (set.io.checkCancel()) |_|
                    work(set.io, set.context, worker, i)
                else |err|
                    err;
                outcome catch |err| {
                    if (err == error.Canceled) set.canceled.store(.canceled, .monotonic);
                    set.failures[i] = err;
                    _ = set.lowest_failed.fetchMin(Item.fromRaw(i), .monotonic);
                };
            }
        }

        /// Start `tasks` tasks, workers `1` to `tasks`, and never more than
        /// there are items; the calling task is free until `finish`.
        fn start(set: *Self, tasks: usize) void {
            @memset(set.failures, null);
            set.next_limited.store(Claims.fromRaw(set.limited_from), .monotonic);
            for (0..@min(tasks, set.failures.len)) |t| set.group.async(set.io, run, .{ set, t + 1 });
        }

        /// Take what is left as worker `0`, then wait for the others.
        fn finish(set: *Self) Error!void {
            set.run(0);
            if (set.canceled.load(.monotonic) == .canceled) {
                set.group.cancel(set.io);
                return error.Canceled;
            }
            try set.group.await(set.io);
            for (set.failures) |failure| if (failure) |err| return err;
        }
    };
}

/// Share `failures.len` items out among `workers` tasks of `io`, the calling
/// task one of them, and never more tasks than items: a `TaskSet` whose
/// items are anyone's, run to its end.
fn runTasks(
    comptime Context: type,
    comptime work: fn (Io, Context, usize, usize) Error!void,
    io: Io,
    workers: usize,
    failures: []?Error,
    context: Context,
) Error!void {
    var set: TaskSet(Context, work) = .{
        .io = io,
        .failures = failures,
        .context = context,
        .limited_from = failures.len,
        .limited_workers = 0,
    };
    // The calling task takes items too, so one item needs no other task.
    set.start(@min(workers, failures.len) -| 1);
    return set.finish();
}

/// One object held in the delta window.
const WindowSlot = struct {
    /// Where the object is in pack order, which says where it was written.
    pos: usize,
    oid: Oid,
    type: object.Type,
    bytes: []u8,
    depth: u32,
    /// Built on the first candidate search that survives the cheap size and
    /// depth filters, then reused for the rest of this slot's window life.
    encoder: ?delta.Encoder,

    fn getEncoder(slot: *WindowSlot, gpa: Allocator) Allocator.Error!*delta.Encoder {
        if (slot.encoder == null) slot.encoder = try .init(gpa, slot.bytes);
        return &slot.encoder.?;
    }
};

/// One search group's delta window: the objects chosen for before the next,
/// newest last, which it is tried against.
const Window = struct {
    slots: std.ArrayList(WindowSlot) = .empty,
    /// The bytes of the bodies in `slots`.
    bytes: usize = 0,
    /// Bodies let go of while objects that may be written from them still
    /// wait, when the choosing runs ahead of the writing.
    retired: std.ArrayList([]u8) = .empty,
    /// What `findDelta` encodes candidates into.
    scratch: [2]std.ArrayList(u8) = .{ .empty, .empty },

    fn deinit(w: *Window, gpa: Allocator) void {
        w.clear(gpa);
        for (&w.scratch) |*buffer| buffer.deinit(gpa);
        w.slots.deinit(gpa);
        for (w.retired.items) |bytes| gpa.free(bytes);
        w.retired.deinit(gpa);
        w.* = undefined;
    }

    /// Let go of every slot, its body freed: the serial writer has written
    /// them all.
    fn clear(w: *Window, gpa: Allocator) void {
        for (w.slots.items) |*slot| {
            if (slot.encoder) |*encoder| encoder.deinit(gpa);
            gpa.free(slot.bytes);
        }
        w.slots.clearRetainingCapacity();
        w.bytes = 0;
    }

    /// Choose how object `pos`, whose bytes are `bytes`, is written, and
    /// put it in the window when it may be a base. On success the bytes are
    /// the window's when `kept`, and the caller's otherwise. A body the
    /// window lets go of is freed, or, with `keep_retired`, kept readable
    /// in `retired`.
    fn choose(
        w: *Window,
        gpa: Allocator,
        pack_options: PackOptions,
        max_depth: u32,
        raw_len: usize,
        at: struct { pos: usize, oid: Oid },
        t: object.Type,
        bytes: []u8,
        keep_retired: bool,
    ) Error!Build.Choice {
        const pos = at.pos;
        var options = pack_options;
        options.depth = max_depth;
        const deltifiable = options.delta != .none and options.window != 0 and
            aegis.units.Bytes(u64).fromRaw(bytes.len).compare(options.big_file_bytes) != .gt;
        var choice: Build.Choice = .{};
        var depth: u32 = 0;
        if (deltifiable) {
            // git's rule for what is worth writing: a delta must be at
            // most half the object it stands in for, and each one after
            // the first must beat the one before it.
            var limit: usize = bytes.len / 2;
            if (limit > raw_len) limit -= raw_len else limit = 0;
            if (try findDelta(gpa, w.slots.items, .{ .type = t, .oid = at.oid, .bytes = bytes }, options, limit, &w.scratch)) |chosen| {
                const slot = w.slots.items[chosen.slot];
                depth = slot.depth + 1;
                choice = .{ .base = slot.pos, .delta = chosen.bytes };
            }
            errdefer if (choice.delta) |d| gpa.free(d);
            try w.slots.ensureUnusedCapacity(gpa, 1);
            if (keep_retired) try w.retired.ensureUnusedCapacity(gpa, w.slots.items.len + 1);
            w.slots.appendAssumeCapacity(.{ .pos = pos, .oid = at.oid, .type = t, .bytes = bytes, .depth = depth, .encoder = null });
            choice.kept = true;
            w.bytes += bytes.len;
            // The oldest go first, by count and then by weight, so the
            // window is a bound on memory and not only on work.
            while (w.slots.items.len > options.window or
                (w.slots.items.len > 1 and aegis.units.Bytes(usize).fromRaw(w.bytes).compare(options.window_bytes) == .gt))
            {
                var oldest = w.slots.orderedRemove(0);
                w.bytes -= oldest.bytes.len;
                if (oldest.encoder) |*encoder| encoder.deinit(gpa);
                if (keep_retired) w.retired.appendAssumeCapacity(oldest.bytes) else gpa.free(oldest.bytes);
            }
        }
        return choice;
    }
};

/// How many objects a search group takes before it may end. It then ends
/// where the name hash changes, as git cuts its threads' segments, so that
/// versions of one file stay together. Measured on a repack of ghostty
/// (115,981 objects, 91.25 MB with one group): groups of 4,096, 1,024, 512,
/// 256 and 128 objects cost 0.002%, 0.017%, 0.036%, 0.077% and 0.16% more
/// bytes; groups cut at 16, 4 and 1 MiB instead cost 0.07%, 3.7% and 4.8%,
/// so bytes do not cut them. Tests use smaller groups, so that small
/// corpora have several.
pub const search_group_objects = if (builtin.is_test) 64 else 512;

/// Where the search groups of `ordered` start. Each object is tried only
/// against the window of its own group, and the groups depend on the
/// objects alone, so they are searched on any number of tasks and give the
/// same pack.
fn groupStarts(gpa: Allocator, ordered: []const Ordered) Allocator.Error![]bool {
    const starts = try gpa.alloc(bool, ordered.len);
    var objects: usize = 0;
    for (ordered, 0..) |item, i| {
        const run = i > 0 and item.name_hash != 0 and item.name_hash == ordered[i - 1].name_hash;
        starts[i] = i == 0 or (objects >= search_group_objects and !run);
        if (starts[i]) objects = 0;
        objects += 1;
    }
    return starts;
}

/// A pack being built: the windows, the delta choice for each object in
/// pack order, and where each object was written.
///
/// The objects in pack order are cut into search groups (`groupStarts`),
/// and each object is tried only against the window of its own group,
/// which starts empty. git cuts its order into one segment per thread
/// (`ll_find_deltas`) and moves the cuts as threads steal work, so its
/// deltas change with `pack.threads` and from run to run; here the cuts
/// depend on the objects alone, so the groups are searched on any number of
/// tasks, in any order, and the pack is the same.
const Build = struct {
    odb: *Odb,
    gpa: Allocator,
    options: PackOptions,
    ordered: []Ordered,
    /// Where each object of `ordered` was written, once it was.
    offsets: []u64,
    writer: *pack.Writer,
    /// Whether each object of `ordered` begins a search group
    /// (`groupStarts`).
    group_starts: []bool,
    /// The window of the group being searched, serially, or of the group a
    /// batch ended inside, carried into the next.
    window: Window = .{},
    /// The deltas written as their packs hold them.
    reuse: Reuse = .{},

    fn deinit(b: *Build) void {
        b.window.deinit(b.gpa);
        b.reuse.deinit(b.gpa);
        b.gpa.free(b.group_starts);
        b.gpa.free(b.offsets);
        b.* = undefined;
    }

    /// How object `pos` is written, by git's rules against the window: the
    /// delta and its base, or whole.
    const Choice = struct {
        /// The base's position in pack order, for a delta.
        base: ?usize = null,
        /// The delta's bytes, the caller's.
        delta: ?[]u8 = null,
        /// Whether `bytes` went into the window, which now owns them.
        kept: bool = false,
    };

    /// Choose how object `pos`, whose bytes are `bytes`, is written: the
    /// serial writer's `Window.choose`.
    fn choose(b: *Build, pos: usize, t: object.Type, bytes: []u8) Error!Choice {
        return b.window.choose(b.gpa, b.options, b.depthFor(pos), b.odb.backendData().kind.rawLen(), .{ .pos = pos, .oid = b.ordered[pos].oid }, t, bytes, false);
    }

    /// How deep a delta the search may make object `pos`.
    fn depthFor(b: *const Build, pos: usize) u32 {
        return if (b.reuse.depth_left.len != 0) b.reuse.depth_left[pos] else b.options.depth;
    }

    /// Whether object `pos` is past `PackOptions.big_file_bytes`, and so
    /// written without being held: `writeStreamed`.
    fn streamed(b: *const Build, pos: usize) bool {
        return aegis.units.Bytes(u64).fromRaw(b.ordered[pos].size).compare(b.options.big_file_bytes) == .gt;
    }

    /// Write object `pos`, past `PackOptions.big_file_bytes`, never holding
    /// it, as git's pack-objects writes a large blob: the entry its pack
    /// stores copied in blocks when that is reused, else its bytes read from
    /// `Odb.stream` and deflated as they come. It was never searched for a
    /// delta nor kept as a base.
    fn writeStreamed(b: *Build, io: Io, pos: usize) Error!void {
        const item = &b.ordered[pos];
        if (item.cached) |bytes| b.gpa.free(bytes);
        item.cached = null;
        if (b.reusedAt(pos)) |r| {
            const payload: pack.Writer.Payload = switch (b.options.delta) {
                .offset => .{ .ofs_delta = b.offsets[r.base] },
                .reference => .{ .ref_delta = b.ordered[r.base].oid },
                .none => unreachable,
            };
            b.offsets[pos] = r.stored.copy(io, b.writer, item.oid, payload) catch |err| return b.failCopied(pos, r.stored, err);
            return;
        }
        if (b.storedWhole(pos, .{})) |st| {
            b.offsets[pos] = st.copy(io, b.writer, item.oid, .{ .object = item.type }) catch |err| return b.failCopied(pos, st, err);
            return;
        }
        const opened = try b.odb.stream(io, item.oid);
        defer opened.close(io);
        const added = b.writer.addFrom(io, opened.reader(), .{ .type = opened.type, .size = opened.size, .expect = item.oid }) catch |err| return switch (err) {
            error.ReadFailed => opened.err() orelse error.ReadFailed,
            else => |e| e,
        };
        b.offsets[pos] = added.offset;
    }

    /// `err`, met copying object `pos` from `st`: half of the entry is in
    /// the pack being written, which fails, and the next one is written from
    /// another copy.
    fn failCopied(b: *Build, pos: usize, st: Stored, err: Error) Error {
        st.named().passOver(b.gpa, b.ordered[pos].oid, err) catch |why| return why;
        return err;
    }

    /// Write object `pos` whole from another copy than `st`, its entry in a
    /// pack, which is not what the pack's index says it is: git's
    /// `write_no_reuse_object`. On the calling task, as every read of the
    /// database is.
    fn writeElsewhere(b: *Build, io: Io, pos: usize, st: Stored) Error!void {
        const item = &b.ordered[pos];
        try st.named().passOver(b.gpa, item.oid, error.CorruptPackEntry);
        const found = try b.odb.readForPack(io, item);
        defer b.gpa.free(found.bytes);
        b.offsets[pos] = try b.writer.add(item.oid, found.type, found.bytes);
    }

    fn reusedAt(b: *const Build, pos: usize) ?Reused {
        return if (b.reuse.reused.len != 0) b.reuse.reused[pos] else null;
    }

    /// Where object `pos` is stored whole when it is written whole, which
    /// is then how it is written.
    fn storedWhole(b: *const Build, pos: usize, choice: Choice) ?Stored {
        if (choice.base != null or b.reuse.whole.len == 0) return null;
        return b.reuse.whole[pos];
    }

    /// Write object `pos` as the delta its pack holds, from `stored`, its
    /// entry as the pack has it.
    fn writeReused(b: *Build, pos: usize, r: Reused, stored: []const u8) Error!void {
        const payload: pack.Writer.Payload = switch (b.options.delta) {
            .offset => .{ .ofs_delta = b.offsets[r.base] },
            .reference => .{ .ref_delta = b.ordered[r.base].oid },
            .none => unreachable,
        };
        b.offsets[pos] = try b.writer.addDeflated(b.ordered[pos].oid, payload, r.size, try r.stored.data(stored));
    }

    /// Write object `pos`, `len` bytes of type `t`, whole, from `stored`,
    /// its entry as its pack has it.
    fn writeStoredWhole(b: *Build, pos: usize, t: object.Type, len: usize, st: Stored, stored: []const u8) Error!void {
        b.offsets[pos] = try b.writer.addDeflated(b.ordered[pos].oid, .{ .object = t }, len, try st.data(stored));
    }

    /// Write object `pos` the way `choice` says, deflating it here.
    fn writeDirect(b: *Build, io: Io, pos: usize, t: object.Type, bytes: []const u8, choice: Choice) Error!void {
        if (b.storedWhole(pos, choice)) |st| {
            const stored = try b.gpa.alloc(u8, st.len);
            defer b.gpa.free(stored);
            if (!try st.read(io, stored)) return b.writeElsewhere(io, pos, st);
            return b.writeStoredWhole(pos, t, bytes.len, st, stored);
        }
        const item = &b.ordered[pos];
        b.offsets[pos] = if (choice.base) |base| switch (b.options.delta) {
            .offset => try b.writer.addOfsDelta(item.oid, b.offsets[base], choice.delta.?),
            .reference => try b.writer.addRefDelta(item.oid, b.ordered[base].oid, choice.delta.?),
            .none => unreachable,
        } else try b.writer.add(item.oid, t, bytes);
    }

    /// Every object in pack order on this task alone: the serial writer.
    fn writeSerially(b: *Build, io: Io) Error!void {
        for (b.ordered, 0..) |*item, pos| {
            try io.checkCancel();
            if (b.group_starts[pos]) b.window.clear(b.gpa);
            if (b.streamed(pos)) {
                try b.writeStreamed(io, pos);
                continue;
            }
            if (b.reusedAt(pos)) |r| {
                if (item.cached) |bytes| b.gpa.free(bytes);
                item.cached = null;
                const stored = try b.gpa.alloc(u8, r.stored.len);
                defer b.gpa.free(stored);
                if (try r.stored.read(io, stored)) {
                    try b.writeReused(pos, r, stored);
                } else {
                    try b.writeElsewhere(io, pos, r.stored);
                }
                continue;
            }
            const found = if (item.cached) |bytes| blk: {
                item.cached = null;
                break :blk Odb.Read{ .type = item.type, .bytes = bytes };
            } else try b.odb.readForPack(io, item);
            var owned = true;
            defer if (owned) b.gpa.free(found.bytes);
            const choice = try b.choose(pos, found.type, found.bytes);
            owned = !choice.kept;
            defer if (choice.delta) |d| b.gpa.free(d);
            try b.writeDirect(io, pos, found.type, found.bytes, choice);
        }
    }

    /// One object of a batch.
    const Pending = struct {
        type: object.Type,
        /// The body, once read; allocated here for a loose object and a
        /// whole packed one, by `read` for the rest.
        bytes: ?[]u8 = null,
        filled: bool = false,
        /// Where a packed whole object is, for a task to inflate it.
        packed_at: ?PackedAt = null,
        choice: Choice = .{},
        /// Room for the deflated entry, and how much of it was used, or
        /// `null` when the entry overflowed or has no room and is deflated
        /// when written.
        room: []u8 = &.{},
        deflated: ?usize = null,
        /// The stored entry of a reused delta, read by a task.
        stored: []u8 = &.{},
        /// Whether `stored` is not what the pack's index says it is.
        damaged: bool = false,

        fn payload(p: *const Pending) []const u8 {
            return p.choice.delta orelse p.bytes.?;
        }
    };

    /// Objects `start..end` of pack order, all of one search group.
    const Part = struct {
        start: usize,
        end: usize,
        window: Window = .{},
    };

    /// Every object in pack order, with tasks reading bodies, searching and
    /// deflating entries ahead of this one, batch by batch. While the tasks
    /// search one batch for deltas, a group on each, they also deflate the
    /// batch before it and read the batch after it, so three batches are
    /// under way at once, each within a third of `batch_bytes`.
    fn writeConcurrently(b: *Build, io: Io, workers: usize) Error!void {
        const gpa = b.gpa;
        const deflaters = try gpa.alloc(pack.Deflater, workers);
        var made: usize = 0;
        defer {
            for (deflaters[0..made]) |*d| d.deinit(gpa);
            gpa.free(deflaters);
        }
        while (made < workers) : (made += 1) deflaters[made] = try .init(gpa);
        // A decoder and a read buffer for each task, when some objects come
        // from packs.
        var readers: []pack.Pack.EntryReader = &.{};
        defer gpa.free(readers);
        for (b.ordered) |item| {
            if (item.loose) continue;
            readers = try gpa.alloc(pack.Pack.EntryReader, workers);
            for (readers) |*r| r.* = .{};
            break;
        }
        var failures: std.ArrayList(?Error) = .empty;
        defer failures.deinit(gpa);
        var slots: [3]PackBatch = @splat(.{});
        defer for (&slots) |*slot| slot.deinit(gpa);
        var locked: LockedAllocator = .{ .child = .init(gpa), .io = io };
        const stage: Stage = .{ .workers = workers, .deflaters = deflaters, .readers = readers, .failures = &failures, .search_gpa = locked.allocator() };

        // The first batch read, then each searched while the one before is
        // deflated and the one after read, then the last deflated.
        var turn: usize = 0;
        var prev: ?*PackBatch = null;
        var cur: ?*PackBatch = &slots[0];
        b.plan(cur.?, 0);
        try b.prepareReads(io, cur.?);
        try b.overlap(io, stage, null, cur, null);
        try b.finishReads(io, cur.?);
        while (cur) |searching| {
            turn += 1;
            const next: ?*PackBatch = if (searching.end < b.ordered.len) &slots[turn % 3] else null;
            if (next) |n| {
                b.plan(n, searching.end);
                try b.prepareReads(io, n);
            }
            if (prev) |p| if (p.alone) {
                // Nothing for the tasks to deflate: written now, so that
                // one object too large for a batch is held at a time.
                try b.writeBatch(io, p);
                p.release(gpa);
                prev = null;
            };
            if (searching.alone) try b.readAlone(io, searching);
            if (prev) |p| try b.prepareDeflate(p);
            try b.overlap(io, stage, prev, next, searching);
            if (prev) |p| {
                try b.writeBatch(io, p);
                p.release(gpa);
            }
            if (next) |n| try b.finishReads(io, n);
            prev = searching;
            cur = next;
        }
        if (prev) |p| {
            try b.prepareDeflate(p);
            try b.overlap(io, stage, p, null, null);
            try b.writeBatch(io, p);
            p.release(gpa);
        }
    }

    /// What every stage of `writeConcurrently` shares.
    const Stage = struct {
        workers: usize,
        deflaters: []pack.Deflater,
        readers: []pack.Pack.EntryReader,
        failures: *std.ArrayList(?Error),
        /// What the searching tasks allocate with: the database's
        /// allocator, one call at a time.
        search_gpa: Allocator,
    };

    /// The batch from `start`: objects while their charges fit a third of
    /// the budget, and always one. Each is charged its body, the slack a
    /// packed one is inflated with, and its deflated entry's room.
    fn plan(b: *Build, batch: *PackBatch, start: usize) void {
        // a third of the batch budget, rounded down
        const share = b.options.batch_bytes.divTrunc(3) catch |err| switch (err) {
            error.DivisionByZero, error.Overflow => aegis.assert.never("a third of an unsigned size is a size"),
        };
        var end = start;
        var charged: usize = 0;
        while (end < b.ordered.len) {
            // An object written streamed is a batch of its own, held by no
            // stage.
            if (b.streamed(end)) {
                if (end == start) {
                    end += 1;
                    charged = std.math.maxInt(usize);
                }
                break;
            }
            const size = std.math.cast(usize, b.ordered[end].size) orelse std.math.maxInt(usize);
            const slack: usize = if (b.ordered[end].loose) 0 else pack.Pack.inflate_slack;
            const charge = if (b.reusedAt(end)) |r| r.stored.len else size +| slack +| pack.Deflater.room(size);
            if (end > start and share.compare(.fromRaw(charged +| charge)) == .lt) break;
            charged +|= charge;
            end += 1;
        }
        batch.* = .{
            .start = start,
            .end = end,
            .alone = end == start + 1 and share.compare(.fromRaw(charged)) == .lt,
            .pending = batch.pending,
            .parts = batch.parts,
            .retired = batch.retired,
        };
    }

    /// Size the bodies the tasks read: the loose ones, and the whole
    /// packed ones, which are looked for here, since looking in the packs
    /// changes them.
    fn prepareReads(b: *Build, io: Io, batch: *PackBatch) Error!void {
        const gpa = b.gpa;
        const items = b.ordered[batch.start..batch.end];
        try batch.pending.ensureTotalCapacity(gpa, items.len);
        for (items) |item| batch.pending.appendAssumeCapacity(.{ .type = item.type });
        if (batch.alone) return;
        for (items, batch.pending.items, batch.start..) |item, *p, pos| {
            if (b.reusedAt(pos)) |r| {
                p.stored = try gpa.alloc(u8, r.stored.len);
                continue;
            }
            if (item.loose) {
                p.bytes = try gpa.alloc(u8, std.math.cast(usize, item.size) orelse return error.ObjectTooLarge);
                batch.opens = true;
                continue;
            }
            const at = (try b.odb.locateWhole(io, item.oid)) orelse continue;
            // A size other than the header's is read again, whole, after.
            if (at.size != item.size) continue;
            p.bytes = try gpa.alloc(u8, (std.math.cast(usize, item.size) orelse return error.ObjectTooLarge) +| pack.Pack.inflate_slack);
            p.packed_at = at;
        }
    }

    /// The bodies the tasks did not read, read here: deltas and what else
    /// is not loose, and a loose object that went away since its header was
    /// read. An object too large to batch is read just before it is
    /// searched, by `readAlone`.
    fn finishReads(b: *Build, io: Io, batch: *PackBatch) Error!void {
        const gpa = b.gpa;
        if (batch.alone) return;
        for (b.ordered[batch.start..batch.end], batch.pending.items) |*item, *p| {
            if (p.stored.len != 0) continue;
            if (p.filled) {
                if (p.packed_at != null) p.bytes = try gpa.realloc(p.bytes.?, std.math.cast(usize, item.size) orelse return error.ObjectTooLarge);
                continue;
            }
            if (p.bytes) |unused| gpa.free(unused);
            p.bytes = null;
            const found = try b.odb.readForPack(io, item);
            p.bytes = found.bytes;
            p.type = found.type;
        }
    }

    /// The body of an object too large to batch, read here while no task
    /// runs, since a read may re-scan the pack directories. One written
    /// streamed is read as it is written.
    fn readAlone(b: *Build, io: Io, batch: *PackBatch) Error!void {
        if (b.streamed(batch.start)) return;
        const p = &batch.pending.items[0];
        if (b.reusedAt(batch.start)) |r| {
            p.stored = try b.gpa.alloc(u8, r.stored.len);
            p.damaged = !try r.stored.read(io, p.stored);
            return;
        }
        const found = try b.odb.readForPack(io, &b.ordered[batch.start]);
        p.bytes = found.bytes;
        p.type = found.type;
    }

    /// Cut `batch` into its search groups' parts, the first taking the
    /// window the batch before it ended with when no group starts here.
    fn prepareSearch(b: *Build, batch: *PackBatch) Error!void {
        const gpa = b.gpa;
        var start = batch.start;
        while (start < batch.end) {
            var end = start + 1;
            while (end < batch.end and !b.group_starts[end]) end += 1;
            try batch.parts.append(gpa, .{ .start = start, .end = end });
            start = end;
        }
        if (!b.group_starts[batch.start]) {
            batch.parts.items[0].window = b.window;
            b.window = .{};
        }
    }

    /// One part's delta search, in pack order, exactly as the serial writer
    /// makes it for its group.
    fn searchPart(b: *const Build, io: Io, gpa: Allocator, batch: *PackBatch, part: *Part) Error!void {
        const raw_len = b.odb.backendData().kind.rawLen();
        for (part.start..part.end) |pos| {
            try io.checkCancel();
            if (b.reusedAt(pos) != null or b.streamed(pos)) continue;
            const p = &batch.pending.items[pos - batch.start];
            p.choice = try part.window.choose(gpa, b.options, b.depthFor(pos), raw_len, .{ .pos = pos, .oid = b.ordered[pos].oid }, p.type, p.bytes.?, true);
        }
    }

    /// After the search: the window of a group that goes on past the batch
    /// is carried to the next, and every other part's window let go of. The
    /// bodies they held stay the batch's until it is written.
    fn finishSearch(b: *Build, batch: *PackBatch) Error!void {
        const gpa = b.gpa;
        const parts = batch.parts.items;
        const continues = batch.end < b.ordered.len and !b.group_starts[batch.end];
        for (parts, 0..) |*part, i| {
            try batch.retired.appendSlice(gpa, part.window.retired.items);
            part.window.retired.clearRetainingCapacity();
            if (continues and i == parts.len - 1) {
                b.window = part.window;
                part.window = .{};
                continue;
            }
            try batch.retired.ensureUnusedCapacity(gpa, part.window.slots.items.len);
            for (part.window.slots.items) |*slot| {
                if (slot.encoder) |*encoder| encoder.deinit(gpa);
                batch.retired.appendAssumeCapacity(slot.bytes);
            }
            part.window.slots.clearRetainingCapacity();
            part.window.bytes = 0;
        }
    }

    /// Room for each entry the tasks deflate.
    fn prepareDeflate(b: *Build, batch: *PackBatch) Error!void {
        if (batch.alone) return;
        for (batch.pending.items, batch.start..) |*p, pos| {
            if (p.stored.len != 0) continue;
            if (b.storedWhole(pos, p.choice)) |st| {
                p.stored = try b.gpa.alloc(u8, st.len);
                continue;
            }
            p.room = try b.gpa.alloc(u8, pack.Deflater.room(p.payload().len));
        }
    }

    /// The tasks, this one among them, search the parts of `searching`,
    /// deflate `deflating` and read `reading`, any of them absent.
    fn overlap(b: *Build, io: Io, stage: Stage, deflating: ?*PackBatch, reading: ?*PackBatch, searching: ?*PackBatch) Error!void {
        const deflates: []Pending = if (deflating) |d| (if (d.alone) &.{} else d.pending.items) else &.{};
        const reads: []Pending = if (reading) |r| (if (r.alone) &.{} else r.pending.items) else &.{};
        if (searching) |s| try b.prepareSearch(s);
        const parts: []Part = if (searching) |s| s.parts.items else &.{};
        try stage.failures.resize(b.gpa, parts.len + deflates.len + reads.len);
        const Work = struct {
            const Self = @This();
            build: *const Build,
            search_gpa: Allocator,
            searching: ?*PackBatch,
            parts: []Part,
            odb: *const Odb,
            deflates: []Pending,
            deflating_start: usize,
            reads: []Pending,
            reading_start: usize,
            read_items: []const Ordered,
            deflaters: []pack.Deflater,
            readers: []pack.Pack.EntryReader,
            compression: pack.Compression,

            fn work(task_io: Io, c: Self, worker: usize, i: usize) Error!void {
                // The parts first: they are the longest items.
                if (i < c.parts.len) return c.build.searchPart(task_io, c.search_gpa, c.searching.?, &c.parts[i]);
                const d = i - c.parts.len;
                if (d < c.deflates.len) {
                    const p = &c.deflates[d];
                    if (p.stored.len == 0) return c.deflate(worker, p);
                    // Reused deltas were read with their batch; an object
                    // written whole as stored is read now.
                    const pos = c.deflating_start + d;
                    if (c.build.reusedAt(pos) != null) return;
                    p.damaged = !try c.build.storedWhole(pos, p.choice).?.read(task_io, p.stored);
                    return;
                }
                const at = d - c.deflates.len;
                if (c.reads[at].stored.len != 0) {
                    const r = c.build.reusedAt(c.reading_start + at).?;
                    c.reads[at].damaged = !try r.stored.read(task_io, c.reads[at].stored);
                    return;
                }
                return c.read(task_io, worker, c.read_items[at].oid, &c.reads[at]);
            }

            fn deflate(c: Self, worker: usize, p: *Pending) Error!void {
                if (p.stored.len != 0) return;
                var out: Io.Writer = .fixed(p.room);
                // An entry with no room is left `null`: deflated again when
                // it is written.
                p.deflated = if (c.deflaters[worker].deflate(&out, p.payload(), c.compression)) |_| out.end else |err| switch (err) {
                    error.WriteFailed => null,
                };
            }

            fn read(c: Self, task_io: Io, worker: usize, oid: Oid, p: *Pending) Error!void {
                const into = p.bytes orelse return;
                if (p.packed_at) |at| {
                    at.pack.inflate(task_io, .{ .reader = &c.readers[worker], .at = at.at, .size = at.size }, into) catch |err| switch (err) {
                        // Read again on the calling task, which says why.
                        error.CorruptPackEntry => return,
                        else => |e| return e,
                    };
                    p.type = at.type;
                    p.filled = true;
                    return;
                }
                const found = (c.odb.readLooseFor(task_io, oid, .{ .into = into }) catch |err| switch (err) {
                    // Not the size its header said: read it again, whole,
                    // on the calling task.
                    error.CorruptLooseObject => return,
                    else => |e| return e,
                }) orelse return;
                p.type = found.header.type;
                p.filled = true;
            }
        };
        const opens = if (reading) |r| r.opens else false;
        var set: TaskSet(Work, Work.work) = .{
            .io = io,
            .failures = stage.failures.items,
            .context = .{
                .build = b,
                .search_gpa = stage.search_gpa,
                .searching = searching,
                .parts = parts,
                .odb = b.odb,
                .deflates = deflates,
                .reads = reads,
                .deflating_start = if (deflating) |d| d.start else 0,
                .reading_start = if (reading) |r| r.start else 0,
                .read_items = if (reading) |r| b.ordered[r.start..r.end] else &.{},
                .deflaters = stage.deflaters,
                .readers = stage.readers,
                .compression = b.options.compression,
            },
            // The reads come after the searching and the deflating in item
            // order; opening files is for a few workers only.
            .limited_from = parts.len + deflates.len,
            .limited_workers = if (opens) readTaskCount(stage.workers) else stage.workers,
        };
        // The workers with something to take, this task one of them.
        const busy = if (parts.len + deflates.len != 0) stage.workers else @min(stage.workers, set.limited_workers);
        const items = parts.len + deflates.len + reads.len;
        set.start(@min(busy, items) -| 1);
        try set.finish();
        if (searching) |s| try b.finishSearch(s);
    }

    /// A batch's entries, in pack order.
    fn writeBatch(b: *Build, io: Io, batch: *PackBatch) Error!void {
        for (batch.pending.items, batch.start..) |*p, pos| {
            if (b.streamed(pos)) {
                try b.writeStreamed(io, pos);
                continue;
            }
            if (p.stored.len != 0) {
                if (p.damaged) {
                    try b.writeElsewhere(io, pos, if (b.reusedAt(pos)) |r| r.stored else b.storedWhole(pos, p.choice).?);
                } else if (b.reusedAt(pos)) |r| {
                    try b.writeReused(pos, r, p.stored);
                } else {
                    try b.writeStoredWhole(pos, p.type, p.bytes.?.len, b.storedWhole(pos, p.choice).?, p.stored);
                }
                continue;
            }
            const deflated_len = p.deflated orelse {
                try b.writeDirect(io, pos, p.type, p.bytes.?, p.choice);
                continue;
            };
            const item = &b.ordered[pos];
            const payload: pack.Writer.Payload = if (p.choice.base) |base| switch (b.options.delta) {
                .offset => .{ .ofs_delta = b.offsets[base] },
                .reference => .{ .ref_delta = b.ordered[base].oid },
                .none => unreachable,
            } else .{ .object = p.type };
            b.offsets[pos] = try b.writer.addDeflated(item.oid, payload, p.payload().len, p.room[0..deflated_len]);
        }
    }
};

/// Objects `start..end` of pack order, on their way through the tasks.
const PackBatch = struct {
    start: usize = 0,
    end: usize = 0,
    /// One object too large for a batch's share of the budget: read and
    /// deflated on the calling task, straight into the pack.
    alone: bool = false,
    /// Whether the tasks open files for it, which caps how many read.
    opens: bool = false,
    pending: std.ArrayList(Build.Pending) = .empty,
    /// The batch cut at its search groups' starts, each part searched
    /// by a task against its own group's window. The first continues
    /// the window the batch before ended with, unless a group starts
    /// with the batch.
    parts: std.ArrayList(Build.Part) = .empty,
    /// Bodies the windows let go of during this batch's search, which
    /// this batch or the one before it may still be written from.
    retired: std.ArrayList([]u8) = .empty,

    fn items(batch: *const PackBatch) usize {
        return batch.end - batch.start;
    }

    /// Free what the batch holds, keeping its lists' room.
    fn release(batch: *PackBatch, gpa: Allocator) void {
        for (batch.pending.items) |*p| {
            if (!p.choice.kept) if (p.bytes) |bytes| gpa.free(bytes);
            if (p.choice.delta) |d| gpa.free(d);
            if (p.room.len != 0) gpa.free(p.room);
            if (p.stored.len != 0) gpa.free(p.stored);
        }
        batch.pending.clearRetainingCapacity();
        for (batch.parts.items) |*part| part.window.deinit(gpa);
        batch.parts.clearRetainingCapacity();
        for (batch.retired.items) |bytes| gpa.free(bytes);
        batch.retired.clearRetainingCapacity();
    }

    fn deinit(batch: *PackBatch, gpa: Allocator) void {
        batch.release(gpa);
        batch.pending.deinit(gpa);
        batch.parts.deinit(gpa);
        batch.retired.deinit(gpa);
        batch.* = undefined;
    }
};

const ChosenDelta = struct { slot: usize, bytes: []u8 };

/// git's delta search for one object against the window, newest first.
///
/// The candidates are encoded into `scratch`, the best so far kept in the
/// first buffer, so that a search allocates only the delta it returns.
fn findDelta(
    gpa: Allocator,
    window: []WindowSlot,
    of: struct { type: object.Type, oid: Oid, bytes: []const u8 },
    options: PackOptions,
    initial_limit: usize,
    scratch: *[2]std.ArrayList(u8),
) Error!?ChosenDelta {
    const object_type = of.type;
    const target = of.bytes;
    var chosen: ?ChosenDelta = null;
    var at = window.len;
    while (at != 0) {
        at -= 1;
        const slot = &window[at];
        // Types are contiguous in pack order, so the first mismatch also
        // means every older window entry is the wrong type.
        if (slot.type != object_type) break;
        if (options.islands) |islands| if (!islands.allows(of.oid, slot.oid)) continue;
        const limit = deltaCandidateLimit(initial_limit, options.depth, slot.depth, chosen, window);
        if (!worthTryingDelta(slot, target.len, options.depth, limit)) continue;
        const encoder = try slot.getEncoder(gpa);
        if (!try encoder.encodeInto(gpa, target, .{ .max_bytes = limit }, &scratch[1])) continue;
        const candidate = scratch[1].items;
        if (chosen) |c| {
            const chosen_depth = window[c.slot].depth + 1;
            if (candidate.len == c.bytes.len and slot.depth + 1 >= chosen_depth) continue;
        }
        std.mem.swap(std.ArrayList(u8), &scratch[0], &scratch[1]);
        chosen = .{ .slot = at, .bytes = scratch[0].items };
    }
    const c = chosen orelse return null;
    return .{ .slot = c.slot, .bytes = try gpa.dupe(u8, c.bytes) };
}

/// The maximum delta worth asking the encoder for against one base. Besides
/// tightening to the best delta so far, the bound prices in how much chain
/// depth that base consumes: a shallower base may replace a same-sized deep
/// delta, while a nearly exhausted chain must save more.
fn deltaCandidateLimit(
    initial_limit: usize,
    max_depth: u32,
    base_depth: u32,
    chosen: ?ChosenDelta,
    window: []const WindowSlot,
) usize {
    if (base_depth >= max_depth) return 0;
    const best_size = if (chosen) |c| c.bytes.len else initial_limit;
    const reference_depth = if (chosen) |c| window[c.slot].depth + 1 else 1;
    if (reference_depth > max_depth) return 0;
    const numerator = @as(u128, best_size) * (max_depth - base_depth);
    const denominator = max_depth - reference_depth + 1;
    const depth_limit: usize = @intCast(numerator / denominator);
    return @min(best_size, depth_limit);
}

/// Filters whose answer needs only the sizes and chain depth, before a base
/// is indexed or either byte slice is searched.
fn worthTryingDelta(slot: *const WindowSlot, target_len: usize, max_depth: u32, limit: usize) bool {
    if (slot.depth >= max_depth or limit == 0) return false;
    const size_difference = if (slot.bytes.len < target_len) target_len - slot.bytes.len else 0;
    if (size_difference >= limit) return false;
    if (target_len < slot.bytes.len / 32) return false;
    return true;
}

/// An entry as a pack stores it.
const Stored = struct {
    pack: *pack.Pack,
    /// Where the entry begins, and how long it is, header and all.
    entry_at: u64,
    len: usize,
    /// Where in the entry its zlib stream begins: after a header of a few
    /// bytes, and a base's name for a reference delta.
    data_from: u8,
    /// How long what the entry holds is inflated: the object, or the delta.
    size: u64,
    /// The entry's CRC, from the pack's index.
    crc: u32,

    /// The entry, into `out`, `len` bytes; whether it is all there and as
    /// its CRC says.
    fn read(st: Stored, io: Io, out: []u8) Error!bool {
        st.pack.readStored(io, st.entry_at, out) catch |err| switch (err) {
            error.TruncatedPack => return false,
            else => |e| return e,
        };
        return warp.Crc32.hash(out) == st.crc;
    }

    /// The pack with its name and what is known of it: `planReuse` takes
    /// entries of the database's own packs alone.
    fn named(st: Stored) *storage.NamedPack {
        return @fieldParentPtr("pack", st.pack);
    }

    /// The entry's zlib stream, from `entry`, the entry as `read` gives it.
    fn data(st: Stored, entry: []const u8) Error![]const u8 {
        if (st.data_from > entry.len) return error.TruncatedPack;
        return entry[st.data_from..];
    }

    /// The entry's zlib stream added to `w` as `payload`, copied in blocks
    /// and never held, its CRC checked as the bytes go: a mismatch is found
    /// once they are written, and fails the pack. Returns where the entry
    /// begins in `w`.
    fn copy(st: Stored, io: Io, w: *pack.Writer, oid: Oid, payload: pack.Writer.Payload) Error!u64 {
        var buffer: [64 * 1024]u8 = undefined;
        var at = try st.pack.readerAt(io, st.entry_at, &buffer);
        // No buffer of its own, so it reads, and sums, exactly what is
        // taken from it: the entry and nothing past it.
        var summed = at.reader().hashed(warp.Crc32.init, &.{});
        summed.reader.discardAll(st.data_from) catch |err| return switch (err) {
            error.ReadFailed => at.err() orelse error.ReadFailed,
            error.EndOfStream => error.TruncatedPack,
        };
        const offset = w.addDeflatedFrom(&summed.reader, .{ .oid = oid, .payload = payload, .payload_len = st.size, .deflated_len = std.math.sub(usize, st.len, st.data_from) catch return error.TruncatedPack }) catch |err| return switch (err) {
            error.ReadFailed => at.err() orelse error.ReadFailed,
            error.ShortRead => error.TruncatedPack,
            else => |e| e,
        };
        if (summed.hasher.final() != st.crc) return error.CorruptPackEntry;
        return offset;
    }
};

/// An object written as the delta its pack holds: `planReuse`.
const Reused = struct {
    /// The base's position in pack order, always before this one.
    base: usize,
    /// The delta's length, inflated.
    size: u64,
    stored: Stored,
};

/// Move each delta of `reuse` whose base `ordered` puts after it to just
/// after the base, its own such deltas after it in turn, everything else
/// in its order; a loop of them stays in its order. `reuse` is moved with
/// `ordered`, its bases renumbered.
fn moveDeltasAfterBases(gpa: Allocator, ordered: []Ordered, reuse: *Reuse) Allocator.Error!void {
    const n = ordered.len;
    for (reuse.reused, 0..) |slot, pos| {
        if (slot) |r| if (r.base > pos) break;
    } else return;
    // `order[new] = old`, and `placed_at[old] = new`.
    const order = try gpa.alloc(usize, n);
    defer gpa.free(order);
    const placed_at = try gpa.alloc(?usize, n);
    defer gpa.free(placed_at);
    @memset(placed_at, null);
    // The deltas waiting for each base, in their order, as lists.
    const first = try gpa.alloc(?usize, n);
    defer gpa.free(first);
    const last = try gpa.alloc(?usize, n);
    defer gpa.free(last);
    const next = try gpa.alloc(?usize, n);
    defer gpa.free(next);
    @memset(first, null);
    @memset(last, null);
    @memset(next, null);
    var stack: std.ArrayList(usize) = .empty;
    defer stack.deinit(gpa);
    var filled: usize = 0;
    for (0..n) |pos| {
        if (reuse.reused[pos]) |r| if (placed_at[r.base] == null) {
            if (last[r.base]) |l| next[l] = pos else first[r.base] = pos;
            last[r.base] = pos;
            continue;
        };
        try stack.append(gpa, pos);
        while (stack.pop()) |p| {
            placed_at[p] = filled;
            order[filled] = p;
            filled += 1;
            // the waiting deltas next, the first of them first
            const mark = stack.items.len;
            var child = first[p];
            while (child) |c| : (child = next[c]) try stack.append(gpa, c);
            std.mem.reverse(usize, stack.items[mark..]);
        }
    }
    for (0..n) |pos| if (placed_at[pos] == null) {
        placed_at[pos] = filled;
        order[filled] = pos;
        filled += 1;
    };
    aegis.assert.invariant(filled == n, "every entry is placed once: by its own turn, or after the base it waits on");
    const moved_items = try gpa.alloc(Ordered, n);
    defer gpa.free(moved_items);
    const moved_reused = try gpa.alloc(?Reused, n);
    defer gpa.free(moved_reused);
    const moved_whole = try gpa.alloc(?Stored, n);
    defer gpa.free(moved_whole);
    for (order, 0..) |old, new| {
        moved_items[new] = ordered[old];
        moved_whole[new] = reuse.whole[old];
        moved_reused[new] = reuse.reused[old];
        if (moved_reused[new]) |*r| r.base = placed_at[r.base].?;
    }
    @memcpy(ordered, moved_items);
    @memcpy(reuse.reused, moved_reused);
    @memcpy(reuse.whole, moved_whole);
}

/// What `planReuse` decided, by position in pack order: empty when nothing
/// comes from a pack.
const Reuse = struct {
    reused: []?Reused = &.{},
    /// Where an object a pack stores whole is stored.
    whole: []?Stored = &.{},
    /// How deep a delta the search may make each object: `depth`, less the
    /// tallest chain of reused deltas resting on it.
    depth_left: []u32 = &.{},

    fn deinit(r: *Reuse, gpa: Allocator) void {
        gpa.free(r.reused);
        gpa.free(r.whole);
        gpa.free(r.depth_left);
        r.* = undefined;
    }
};

/// A whole object's entry in a pack, which a task may inflate.
const PackedAt = struct {
    pack: *pack.Pack,
    type: object.Type,
    /// Where the entry's zlib stream begins.
    at: u64,
    size: u64,
};

/// What a sort puts the objects in order by.
const Ordered = struct {
    oid: Oid,
    type: object.Type,
    size: u64,
    name_hash: u32,
    cached: ?[]u8,
    /// Whether the header came from a loose object, which is where the body
    /// is read from too, or was given and the body is looked for loose
    /// first.
    loose: bool = false,
    /// Whether the header was given with the entry.
    known: bool = false,
};

/// git's own name hash: the last sixteen non-blank characters of a path,
/// weighted so that the last ones count most, which makes paths that end the
/// same way sort together.
fn nameHash(name: []const u8) u32 {
    var value: u32 = 0;
    for (name) |c| {
        if (ctype.isSpace(c)) continue;
        value = (value >> 2) +% (@as(u32, c) << 24);
    }
    return value;
}

/// git's delta-search order: type descending, then the name hash
/// descending, then size descending. Objects of one type end up together,
/// files with the same ending next to each other, and the largest first, so
/// that what follows is a delta against something at least as big.
fn beforeInPackOrder(_: void, a: Ordered, b: Ordered) bool {
    const at = @backingInt(a.type);
    const bt = @backingInt(b.type);
    if (at != bt) return at > bt;
    if (a.name_hash != b.name_hash) return a.name_hash > b.name_hash;
    if (a.size != b.size) return a.size > b.size;
    return std.mem.order(u8, a.oid.raw(), b.oid.raw()) == .lt;
}

test "search groups end after enough objects, and never inside one name's run" {
    const gpa = std.testing.allocator;
    var ordered: [3 * search_group_objects]Ordered = undefined;
    for (&ordered, 0..) |*item, i| item.* = .{
        .oid = undefined,
        .type = .blob,
        .size = 100,
        // Runs of ten objects with one name each, past the first group's
        // end too.
        .name_hash = @intCast(i / 10 + 1),
        .cached = null,
    };
    const starts = try groupStarts(gpa, &ordered);
    defer gpa.free(starts);
    var groups: usize = 0;
    for (starts, 0..) |start, i| {
        if (!start) continue;
        groups += 1;
        try std.testing.expect(i == 0 or ordered[i].name_hash != ordered[i - 1].name_hash);
    }
    try expect.equal(@as(usize, 3), groups);
    // The first group ends at the first name change after its objects.
    const second = std.mem.findScalarPos(bool, starts, 1, true).?;
    try expect.equal((search_group_objects + 9) / 10 * 10, second);

    // Objects with no name end a full group where they stand, whatever
    // their sizes.
    for (&ordered, 0..) |*item, i| item.* = .{ .oid = undefined, .type = .blob, .size = i * 1000, .name_hash = 0, .cached = null };
    const unnamed = try groupStarts(gpa, &ordered);
    defer gpa.free(unnamed);
    for (unnamed, 0..) |start, i| try expect.equal(i % search_group_objects == 0, start);
}

test "delta candidate bounds account for chain depth" {
    const no_window: []const WindowSlot = &.{};
    try expect.equal(@as(usize, 100), deltaCandidateLimit(100, 50, 0, null, no_window));
    try expect.equal(@as(usize, 50), deltaCandidateLimit(100, 50, 25, null, no_window));
    try expect.equal(@as(usize, 0), deltaCandidateLimit(100, 50, 50, null, no_window));
}

fn hexPair(name: []const u8) ?u8 {
    if (name.len != 2) return null;
    var value: u8 = 0;
    for (name) |c| {
        const digit: u8 = switch (c) {
            '0'...'9' => c - '0',
            'a'...'f' => c - 'a' + 10,
            else => return null,
        };
        value = (value << 4) | digit;
    }
    return value;
}

test "a loose object written is a loose object read" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "objects/pack");
    const objects = try tmp.dir.openDir(io, "objects", .{ .iterate = true });
    defer objects.close(io);

    var odb = try Odb.openAt(gpa, io, objects, .sha1, .{});
    defer odb.deinit(io);

    const oid = try odb.write(io, .blob, "hello\n");
    var hex: [hash.max_hex_len]u8 = undefined;
    // git hash-object of "hello\n"
    try std.testing.expectEqualStrings("ce013625030ba8dba906f756967f9e9ca394464a", oid.hex(&hex));
    try std.testing.expect(try odb.exists(io, oid));

    const found = try odb.read(io, oid);
    defer odb.allocator().free(found.bytes);
    try expect.equal(object.Type.blob, found.type);
    try std.testing.expectEqualStrings("hello\n", found.bytes);

    const header = try odb.readHeader(io, oid);
    try expect.equal(object.Type.blob, header.type);
    try expect.equal(@as(u64, 6), header.size);

    const cached = try odb.readHeaderForPack(io, oid, 6);
    defer gpa.free(cached.bytes.?);
    try std.testing.expectEqualStrings("hello\n", cached.bytes.?);
    const too_large = try odb.readHeaderForPack(io, oid, 5);
    try std.testing.expect(too_large.bytes == null);

    // Writing the same bytes again is the same name and no second file.
    const again = try odb.write(io, .blob, "hello\n");
    try std.testing.expect(again.eql(oid));

    var report = try odb.verify(io);
    defer report.deinit();
    try expect.equal(@as(usize, 0), report.findings.len);
    try expect.equal(@as(u32, 1), report.loose);

    try expect.failure(
        error.ObjectNotFound,
        odb.read(io, try Oid.parse(.sha1, &@as([40]u8, @splat('1')))),
    );
}

test "an object an alternate holds is borrowed, and owned once asked for" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "theirs/pack");
    try tmp.dir.createDirPath(io, "ours/pack");
    try tmp.dir.createDirPath(io, "ours/info");
    try tmp.dir.writeFile(io, .{ .sub_path = "ours/info/alternates", .data = "../theirs\n" });

    const oid = blk: {
        const theirs_dir = try tmp.dir.openDir(io, "theirs", .{ .iterate = true });
        defer theirs_dir.close(io);
        var theirs = try Odb.openAt(gpa, io, theirs_dir, .sha1, .{});
        defer theirs.deinit(io);
        break :blk try theirs.write(io, .blob, "borrowed\n");
    };
    {
        const ours_dir = try tmp.dir.openDir(io, "ours", .{ .iterate = true });
        defer ours_dir.close(io);
        var ours = try Odb.openAt(gpa, io, ours_dir, .sha1, .{});
        defer ours.deinit(io);
        // read through the alternate, written nowhere here
        try std.testing.expect(try ours.exists(io, oid));
        try std.testing.expect(!try ours.existsOwn(io, oid));
        try std.testing.expect((try ours.write(io, .blob, "borrowed\n")).eql(oid));
        try std.testing.expect(!try ours.existsOwn(io, oid));
        // owned: here whatever becomes of the alternate
        try ours.own(io, oid);
        try std.testing.expect(try ours.existsOwn(io, oid));
        try ours.own(io, oid);
    }
    try tmp.dir.deleteTree(io, "theirs");
    try tmp.dir.createDirPath(io, "theirs/pack");
    const ours_dir = try tmp.dir.openDir(io, "ours", .{ .iterate = true });
    defer ours_dir.close(io);
    var ours = try Odb.openAt(gpa, io, ours_dir, .sha1, .{});
    defer ours.deinit(io);
    const found = try ours.read(io, oid);
    defer ours.allocator().free(found.bytes);
    try std.testing.expectEqualStrings("borrowed\n", found.bytes);
}

test "alternates API reads a relative chain, preserves comments, and updates open lookups" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    for ([_][]const u8{ "a/pack", "b/pack", "c/pack", "a/info" }) |dir| try tmp.dir.createDirPath(io, dir);
    const oid = blk: {
        const c_dir = try tmp.dir.openDir(io, "c", .{ .iterate = true });
        defer c_dir.close(io);
        var c = try Odb.openAt(gpa, io, c_dir, .sha1, .{});
        defer c.deinit(io);
        break :blk try c.write(io, .blob, "through two alternates\n");
    };
    const b_dir = try tmp.dir.openDir(io, "b", .{ .iterate = true });
    defer b_dir.close(io);
    var b = try Odb.openAt(gpa, io, b_dir, .sha1, .{});
    defer b.deinit(io);
    try b.addAlternate(io, "../c");
    try tmp.dir.writeFile(io, .{ .sub_path = "b/info/alternates", .data = "\"../c\"\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "a/info/alternates", .data = "# keep this comment\n" });
    const a_dir = try tmp.dir.openDir(io, "a", .{ .iterate = true });
    defer a_dir.close(io);
    var a = try Odb.openAt(gpa, io, a_dir, .sha1, .{});
    defer a.deinit(io);
    try std.testing.expect(!try a.exists(io, oid));
    try a.addAlternate(io, "../b");
    try a.addAlternate(io, "../b");
    var listed = try a.listAlternates(gpa, io);
    defer listed.deinit();
    try expect.equal(@as(usize, 1), listed.paths.len);
    try std.testing.expectEqualStrings("../b", listed.paths[0]);
    try std.testing.expect(std.mem.startsWith(u8, listed.text, "# keep this comment\n"));
    const found = try a.read(io, oid);
    defer a.allocator().free(found.bytes);
    try std.testing.expectEqualStrings("through two alternates\n", found.bytes);
    var hex: [hash.max_hex_len]u8 = undefined;
    const short = oid.hex(&hex)[0..12];
    try std.testing.expect((try a.findPrefixOpen(io, short)).eql(oid));
    try a.removeAlternate(io, "../b");
    try expect.failure(error.ObjectNotFound, a.findPrefixOpen(io, short));
    try std.testing.expect(!try a.exists(io, oid));
    var after = try a.listAlternates(gpa, io);
    defer after.deinit();
    try std.testing.expectEqualStrings("# keep this comment\n", after.text);
    // The file gone, an object the alternate holds is written here.
    try a.addAlternate(io, "../b");
    try std.testing.expect(try a.exists(io, oid));
    try a.removeAlternates(io);
    try a.removeAlternates(io);
    try std.testing.expect(!try a.exists(io, oid));
    try std.testing.expect(oid.eql(try a.write(io, .blob, "through two alternates\n")));
    try std.testing.expect(try a.existsOwn(io, oid));
    try expect.failure(error.InvalidAlternatePath, a.addAlternate(io, "bad\x00path"));
}

test "alternate path quoting round trips comment prefixes and control bytes" {
    const gpa = std.testing.allocator;
    var encoded: std.ArrayList(u8) = .empty;
    defer encoded.deinit(gpa);
    const path = "#quoted\\name\n\x01";
    try appendAlternatePath(gpa, &encoded, path);
    var cursor: usize = 0;
    const decoded = (try nextAlternate(gpa, encoded.items, &cursor)).?.path.?;
    defer gpa.free(decoded);
    try std.testing.expectEqualStrings(path, decoded);
}

test "an alternates file is cut as git's parse_alt_odb_entries cuts it" {
    const gpa = std.testing.allocator;
    const text = "# c\n../plain\r\n\"a\"xb\n\"quo\\\\ted\"\n\n\"\"\n\"bad\\q\"\n\"multi\nline\"\n\"unclosed";
    var cursor: usize = 0;
    var got: std.ArrayList(u8) = .empty;
    defer got.deinit(gpa);
    while (try nextAlternate(gpa, text, &cursor)) |entry| if (entry.path) |p| {
        defer gpa.free(p);
        try got.print(gpa, "[{s}]", .{p});
    };
    // A CR stays in the path; the byte after a closing quote is passed
    // over, whatever it is; broken quoting reads the line as it is; a
    // quoted name may hold a newline, the file being one string to git.
    try std.testing.expectEqualStrings("[../plain\r][a][b][quo\\ted][\"bad\\q\"][multi\nline][\"unclosed]", got.items);
}

test "git reads an alternate relic wrote and relic reads one git wrote" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var source = try testgit.Repo.init(gpa, io, &.{});
    defer source.deinit();
    var borrower = try testgit.Repo.init(gpa, io, &.{});
    defer borrower.deinit();
    try source.writeFile(io, "blob", "shared by git and relic\n");
    const oid_text = try source.run(io, &.{ "hash-object", "-w", "blob" });
    defer gpa.free(oid_text);
    const oid = try Oid.parse(.sha1, std.mem.trim(u8, oid_text, "\r\n"));
    try source.exec(io, &.{ "add", "blob" });
    try source.exec(io, &.{ "commit", "-qm", "source" });
    const source_objects = try source.dir.realPathFileAlloc(io, ".git/objects", gpa);
    defer gpa.free(source_objects);
    const borrower_git_dir = try borrower.dir.openDir(io, ".git", .{});
    defer borrower_git_dir.close(io);
    var db = try Odb.open(gpa, io, borrower_git_dir, .sha1, .{});
    defer db.deinit(io);
    try db.addAlternate(io, source_objects);
    const from_git = try borrower.run(io, &.{ "cat-file", "-p", std.mem.trim(u8, oid_text, "\r\n") });
    defer gpa.free(from_git);
    try std.testing.expectEqualStrings("shared by git and relic\n", from_git);
    try db.removeAlternate(io, source_objects);
    try std.testing.expect(!try db.exists(io, oid));
    borrower.report_failures = false;
    try expect.failure(error.GitFailed, borrower.run(io, &.{ "cat-file", "-e", std.mem.trim(u8, oid_text, "\r\n") }));
    if (builtin.target.os.tag != .windows) {
        const quoted_line = try gpa.print("\"{s}\"\n", .{source_objects});
        defer gpa.free(quoted_line);
        try borrower.dir.writeFile(io, .{ .sub_path = ".git/objects/info/alternates", .data = quoted_line });
        const quoted_from_git = try borrower.run(io, &.{ "cat-file", "-p", std.mem.trim(u8, oid_text, "\r\n") });
        defer gpa.free(quoted_from_git);
        try std.testing.expectEqualStrings("shared by git and relic\n", quoted_from_git);
        var quoted_db = try Odb.open(gpa, io, borrower_git_dir, .sha1, .{});
        defer quoted_db.deinit(io);
        try std.testing.expect(try quoted_db.exists(io, oid));
    }
    const source_root = try source.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(source_root);
    const clone_root = try borrower.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(clone_root);
    const clone_path = try std.Io.Dir.path.join(gpa, &.{ clone_root, "shared" });
    defer gpa.free(clone_path);
    try source.exec(io, &.{ "clone", "-q", "--shared", source_root, clone_path });
    const clone_git_dir = try borrower.dir.openDir(io, "shared/.git", .{});
    defer clone_git_dir.close(io);
    var reopened = try Odb.open(gpa, io, clone_git_dir, .sha1, .{});
    defer reopened.deinit(io);
    const from_relic = try reopened.read(io, oid);
    defer gpa.free(from_relic.bytes);
    try std.testing.expectEqualStrings("shared by git and relic\n", from_relic.bytes);
}

test "alternates are read as git reads them: each once, never the database's own, and no deeper than git goes" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    const levels = 9;
    var repos: [levels]testgit.Repo = undefined;
    var made: usize = 0;
    defer for (repos[0..made]) |*r| r.deinit();
    var paths: [levels][:0]u8 = undefined;
    defer for (paths[0..made]) |p| gpa.free(p);
    var names: [levels][hash.max_hex_len]u8 = undefined;
    while (made < levels) : (made += 1) {
        repos[made] = try testgit.Repo.init(gpa, io, &.{});
        paths[made] = repos[made].dir.realPathFileAlloc(io, ".git/objects", gpa) catch |err| {
            repos[made].deinit();
            return err;
        };
        const content = try gpa.print("level {d}\n", .{made});
        defer gpa.free(content);
        try repos[made].writeFile(io, "blob", content);
        const out = try repos[made].run(io, &.{ "hash-object", "-w", "blob" });
        defer gpa.free(out);
        @memcpy(names[made][0..40], out[0..40]);
    }
    // The first names itself, the second and the third; the second names
    // the third again; from the third on each names the next.
    for (0..levels - 1) |i| {
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(gpa);
        if (i == 0) try text.print(gpa, "{s}\n{s}\n{s}\n", .{ paths[0], paths[1], paths[2] }) else try text.print(gpa, "{s}\n", .{paths[i + 1]});
        try repos[i].writeFile(io, ".git/objects/info/alternates", text.items);
    }

    const git_dir = try repos[0].gitDir(io);
    defer git_dir.close(io);
    var db = try Odb.open(gpa, io, git_dir, .sha1, .{});
    defer db.deinit(io);
    repos[0].report_failures = false;
    for (names) |name| {
        const theirs = if (repos[0].run(io, &.{ "cat-file", "-e", name[0..40] })) |out| blk: {
            gpa.free(out);
            break :blk true;
        } else |_| false;
        try expect.equal(theirs, try db.exists(io, try Oid.parse(.sha1, name[0..40])));
    }
    // The deepest are past git's reach, and so past this one's.
    try std.testing.expect(!try db.exists(io, try Oid.parse(.sha1, names[levels - 1][0..40])));
}

test "a pack and an index that are not a pair are refused, as git refuses them" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var repo = try testgit.Repo.init(gpa, io, &.{});
    defer repo.deinit();
    try repo.exec(io, &.{ "commit", "-q", "--allow-empty", "-m", "one" });
    try repo.exec(io, &.{ "repack", "-q", "-a", "-d" });
    try repo.exec(io, &.{ "commit", "-q", "--allow-empty", "-m", "two" });
    try repo.exec(io, &.{ "repack", "-q", "-a", "-d" });
    try repo.exec(io, &.{ "commit", "-q", "--allow-empty", "-m", "three" });
    try repo.exec(io, &.{ "repack", "-q", "-d" });
    var pack_dir = try repo.dir.openDir(io, ".git/objects/pack", .{ .iterate = true });
    defer pack_dir.close(io);
    var bases: std.ArrayList([]u8) = .empty;
    defer {
        for (bases.items) |b| gpa.free(b);
        bases.deinit(gpa);
    }
    var it = pack_dir.iterate();
    while (try it.next(io)) |entry| if (std.mem.endsWith(u8, entry.name, ".idx")) {
        try bases.append(gpa, try gpa.dupe(u8, entry.name[0 .. entry.name.len - 4]));
    };
    try expect.equal(@as(usize, 2), bases.items.len);
    // Each index beside the other's pack.
    for (bases.items, 0..) |base, i| {
        const other = bases.items[1 - i];
        const pack_name = try gpa.print("{s}.pack", .{other});
        defer gpa.free(pack_name);
        const idx_name = try gpa.print("{s}.idx", .{base});
        defer gpa.free(idx_name);
        try pack_dir.copyFile(pack_name, pack_dir, "mixed.pack", io, .{});
        // The copies are scratch for this test; a leftover goes with the temporary repository.
        defer fs.removeLeftover(io, pack_dir, "mixed.pack");
        try pack_dir.copyFile(idx_name, pack_dir, "mixed.idx", io, .{});
        // The copies are scratch for this test; a leftover goes with the temporary repository.
        defer fs.removeLeftover(io, pack_dir, "mixed.idx");
        try expect.failure(error.PackIndexMismatch, pack.Pack.open(gpa, io, pack_dir, .{ .base = "mixed", .kind = .sha1 }, .{}));
    }
}

test "an index offset past its pack is refused by verify, not read as another entry" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var repo = try testgit.Repo.init(gpa, io, &.{});
    defer repo.deinit();
    for (0..4) |i| {
        const content = try gpa.print("file {d}\n", .{i});
        defer gpa.free(content);
        try repo.writeFile(io, "f", content);
        try repo.exec(io, &.{ "add", "f" });
        try repo.exec(io, &.{ "commit", "-q", "-m", "c" });
    }
    try repo.exec(io, &.{ "repack", "-q", "-a", "-d" });
    var pack_dir = try repo.dir.openDir(io, ".git/objects/pack", .{ .iterate = true });
    defer pack_dir.close(io);
    var base: ?[]u8 = null;
    defer if (base) |b| gpa.free(b);
    var it = pack_dir.iterate();
    while (try it.next(io)) |entry| if (std.mem.endsWith(u8, entry.name, ".idx")) {
        base = try gpa.dupe(u8, entry.name[0 .. entry.name.len - 4]);
    };
    const idx_name = try gpa.print("{s}.idx", .{base.?});
    defer gpa.free(idx_name);
    const pack_name = try gpa.print("{s}.pack", .{base.?});
    defer gpa.free(pack_name);
    var index = try pack.Index.open(gpa, io, pack_dir, idx_name, .{ .kind = .sha1, .max_bytes = 1 << 20 });
    defer index.deinit();
    const entries = try gpa.alloc(pack.IndexEntry, index.count);
    defer gpa.free(entries);
    for (entries, 0..) |*e, i| e.* = .{ .oid = try index.nameAt(@intCast(i)), .offset = try index.offsetAt(@intCast(i)), .crc = (try index.crcAt(@intCast(i))).? };
    // The entry at the pack's first offset, said to be 4 GiB further on:
    // a 64-bit offset in a pack far smaller.
    for (entries) |*e| if (e.offset == 12) {
        e.offset += 1 << 32;
    };
    try pack_dir.copyFile(pack_name, pack_dir, "pack-far.pack", io, .{});
    _ = try pack.writeIndexFile(gpa, io, pack_dir, "pack-far.idx", .{ .kind = .sha1, .entries = entries, .pack_checksum = index.pack_checksum, .sync = .none });
    try pack_dir.deleteFile(io, idx_name);
    try pack_dir.deleteFile(io, pack_name);

    const git_dir = try repo.gitDir(io);
    defer git_dir.close(io);
    var db = try Odb.open(gpa, io, git_dir, .sha1, .{});
    defer db.deinit(io);
    try expect.equal(@as(usize, 1), db.packCount());
    // That object is named, and none of the others.
    var report = try db.verify(io);
    defer report.deinit();
    try std.testing.expect(report.damaged);
    try expect.equal(@as(usize, 1), report.findings.len);
    try expect.equal(@as(anyerror, error.TruncatedPack), @as(anyerror, report.findings[0].err));
    try expect.equal(Odb.Finding.File.pack, report.findings[0].file);
    const far = for (entries) |e| {
        if (e.offset > 1 << 32) break e.oid;
    } else unreachable;
    try std.testing.expect(far.eql(report.findings[0].object.?));
}

test "a pack with a version 1 index reads and verifies, as git's does" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var repo = try testgit.Repo.init(gpa, io, &.{});
    defer repo.deinit();
    for (0..4) |i| {
        const content = try gpa.print("file {d}\n", .{i});
        defer gpa.free(content);
        try repo.writeFile(io, "f", content);
        try repo.exec(io, &.{ "add", "f" });
        try repo.exec(io, &.{ "commit", "-q", "-m", "c" });
    }
    try repo.exec(io, &.{ "-c", "pack.indexVersion=1", "repack", "-q", "-a", "-d" });
    const head = try repo.line(io, &.{ "rev-parse", "HEAD" });
    defer gpa.free(head);
    const blob = try repo.line(io, &.{ "rev-parse", "HEAD:f" });
    defer gpa.free(blob);

    const git_dir = try repo.gitDir(io);
    defer git_dir.close(io);
    var db = try Odb.open(gpa, io, git_dir, .sha1, .{});
    defer db.deinit(io);
    try expect.equal(@as(usize, 1), db.packCount());
    const found = try db.read(io, try Oid.parse(.sha1, blob));
    defer db.allocator().free(found.bytes);
    try std.testing.expectEqualStrings("file 3\n", found.bytes);
    var report = try db.verify(io);
    defer report.deinit();
    try expect.equal(@as(usize, 0), report.findings.len);
    try expect.equal(@as(u32, 12), report.packed_objects);
    const commit = try db.read(io, try Oid.parse(.sha1, head));
    defer gpa.free(commit.bytes);
    try expect.equal(object.Type.commit, commit.type);
}

test "bytes after a loose object's stream are refused, as git refuses them" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var repo = try testgit.Repo.init(gpa, io, &.{});
    defer repo.deinit();
    // A commit: git streams a blob without the check, and reads a commit
    // whole, with it.
    try repo.exec(io, &.{ "commit", "-q", "--allow-empty", "-m", "one" });
    const out = try repo.run(io, &.{ "rev-parse", "HEAD" });
    defer gpa.free(out);
    const hex = out[0..40];
    const path = try gpa.print(".git/objects/{s}/{s}", .{ hex[0..2], hex[2..] });
    defer gpa.free(path);
    const stored = try repo.readFile(io, path);
    defer gpa.free(stored);
    const damaged = try std.mem.concat(gpa, u8, &.{ stored, "garbage" });
    defer gpa.free(damaged);
    try repo.dir.deleteFile(io, path);
    try repo.writeFile(io, path, damaged);

    repo.report_failures = false;
    try expect.failure(error.GitFailed, repo.run(io, &.{ "cat-file", "commit", hex }));
    const git_dir = try repo.gitDir(io);
    defer git_dir.close(io);
    var db = try Odb.open(gpa, io, git_dir, .sha1, .{});
    defer db.deinit(io);
    const oid = try Oid.parse(.sha1, hex);
    try expect.failure(error.CorruptLooseObject, db.read(io, oid));
    var list: std.ArrayList(u8) = .empty;
    defer list.deinit(gpa);
    try expect.failure(error.CorruptLooseObject, db.readInto(io, oid, &list));
}

test "a loose object or a pack's that states more than its bytes can inflate to is refused before it has memory" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "objects/pack");
    try tmp.dir.createDirPath(io, "objects/11");
    const objects = try tmp.dir.openDir(io, "objects", .{ .iterate = true });
    defer objects.close(io);
    const stated: u64 = 1 << 30;
    var deflater = try pack.Deflater.init(gpa);
    defer deflater.deinit(gpa);
    const loose = try Oid.parse(.sha1, &@as([40]u8, @splat('1')));
    {
        var stored: Io.Writer.Allocating = .init(gpa);
        defer stored.deinit();
        try deflater.deflate(&stored.writer, "tree 1073741824\x00short", .fast);
        try objects.writeFile(io, .{ .sub_path = "11/" ++ @as([38]u8, @splat('1')), .data = stored.written() });
    }
    const packed_oid = try Oid.parse(.sha1, &@as([40]u8, @splat('2')));
    {
        var stored: Io.Writer.Allocating = .init(gpa);
        defer stored.deinit();
        const w = &stored.writer;
        // One tree that states 1 GiB, and the five bytes it has.
        try w.writeAll("PACK\x00\x00\x00\x02\x00\x00\x00\x01" ++ "\xa0\x80\x80\x80\x20");
        try deflater.deflate(w, "short", .fast);
        const crc = warp.Crc32.hash(stored.written()[12..]);
        var hasher: hash.Hasher = .init(.sha1);
        hasher.update(stored.written());
        const checksum = hasher.final();
        try w.writeAll(checksum.raw());
        try objects.writeFile(io, .{ .sub_path = "pack/pack-stated.pack", .data = stored.written() });
        const pack_dir = try objects.openDir(io, "pack", .{});
        defer pack_dir.close(io);
        var entries = [_]pack.IndexEntry{.{ .oid = packed_oid, .offset = 12, .crc = crc }};
        _ = try pack.writeIndexFile(gpa, io, pack_dir, "pack-stated.idx", .{ .kind = .sha1, .entries = &entries, .pack_checksum = checksum });
    }
    // The threshold past what is stated, so that neither is streamed for its
    // size.
    for ([_]bool{ true, false }) |map_packs| {
        var counted: std.testing.FailingAllocator = .init(gpa, .{});
        var db = try Odb.openAt(counted.allocator(), io, objects, .sha1, .{ .map_packs = map_packs, .packing = .{ .big_file_bytes = 2 * stated } });
        defer db.deinit(io);
        for ([_]Oid{ loose, packed_oid }) |oid| {
            const refusal: Odb.Error = if (oid.eql(loose)) error.CorruptLooseObject else error.CorruptPackEntry;
            try expect.equal(stated, (try db.readHeader(io, oid)).size);
            try expect.failure(refusal, db.read(io, oid));
            var list: std.ArrayList(u8) = .empty;
            defer list.deinit(counted.allocator());
            try expect.failure(refusal, db.readInto(io, oid, &list));
            try expect.failure(refusal, db.readOrStream(io, oid, 2 * stated));
        }
        try expect.failure(error.CorruptLooseObject, db.readHeaderForPack(io, loose, std.math.maxInt(usize)));
        var report = try db.verify(io);
        defer report.deinit();
        try expect.equal(@as(usize, 2), report.findings.len);
        try std.testing.expect(counted.allocated_bytes < 4 * claimed.first_room);
    }
}

test "an abbreviated name resolves, and an ambiguous one is named" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "objects/pack");
    const objects = try tmp.dir.openDir(io, "objects", .{ .iterate = true });
    defer objects.close(io);
    var odb = try Odb.openAt(gpa, io, objects, .sha1, .{});
    defer odb.deinit(io);

    const oid = try odb.write(io, .blob, "hello\n");
    var hex: [hash.max_hex_len]u8 = undefined;
    const text = oid.hex(&hex);
    const resolved = try odb.findPrefix(io, text[0..8]);
    try std.testing.expect(resolved.eql(oid));
    try expect.failure(error.ObjectNotFound, odb.findPrefix(io, "ffffffff"));
}

test "a streamed object is the same object" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "objects/pack");
    const objects = try tmp.dir.openDir(io, "objects", .{ .iterate = true });
    defer objects.close(io);
    var odb = try Odb.openAt(gpa, io, objects, .sha1, .{});
    defer odb.deinit(io);

    var stream: ObjectStream = undefined;
    try odb.writeStream(io, .blob, 6, &stream);
    try stream.writer().writeAll("hel");
    try stream.writer().writeAll("lo\n");
    const oid = try stream.finish(io);
    stream.deinit(io);

    var hex: [hash.max_hex_len]u8 = undefined;
    try std.testing.expectEqualStrings("ce013625030ba8dba906f756967f9e9ca394464a", oid.hex(&hex));
    const found = try odb.read(io, oid);
    defer odb.allocator().free(found.bytes);
    try std.testing.expectEqualStrings("hello\n", found.bytes);
}

test "a stream whose installation fails remains abortable" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "objects/pack");
    const objects = try tmp.dir.openDir(io, "objects", .{ .iterate = true });
    defer objects.close(io);
    var odb = try Odb.openAt(gpa, io, objects, .sha1, .{});
    defer odb.deinit(io);

    // A directory where the object `hello\n` (ce0136...) has to land. The
    // rename that installs it then fails for every user on every platform:
    // a read-only objects directory would not stop root, and CI runs the
    // oldest git in a container as root. (A file in the fan-out directory's
    // place is not an option: the Windows rename reports that as a
    // programmer bug rather than an error.)
    try tmp.dir.createDirPath(io, "objects/ce/013625030ba8dba906f756967f9e9ca394464a");

    var stream: ObjectStream = undefined;
    try odb.writeStream(io, .blob, 6, &stream);
    // Released on every path: a stream that was installed after all must
    // not leak its buffers on the way to the failure report.
    defer stream.deinit(io);
    try stream.write("hello\n");
    if (stream.finish(io)) |_| return error.TestExpectedError else |err| switch (err) {
        error.IsDir, error.PathAlreadyExists, error.AccessDenied, error.PermissionDenied => {},
        else => return err,
    }

    var it = odb.backendData().sources.items[0].directory().iterate();
    while (try it.next(io)) |entry| {
        try std.testing.expect(!std.mem.startsWith(u8, entry.name, "tmp_obj_"));
    }
}

test "a cancel at any step of a loose object's write leaves no temporary file" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // Its fan-out directory, by the name git gives `blob 5\0hello`.
    try tmp.dir.createDirPath(io, "objects/b6");
    const objects = try tmp.dir.openDir(io, "objects", .{});
    defer objects.close(io);
    const fan_out = try objects.openDir(io, "b6", .{ .iterate = true });
    defer fan_out.close(io);
    const Write = struct {
        objects: Io.Dir,
        fan_out: Io.Dir,
        pub fn setUp(_: *@This(), _: *shakedown.FaultIo) !void {}
        pub fn run(w: *@This(), task_io: Io) !void {
            var odb = try Odb.openAt(std.testing.allocator, std.testing.io, w.objects, .sha1, .{});
            defer odb.deinit(std.testing.io);
            _ = try odb.write(task_io, .blob, "hello");
        }
        pub fn check(w: *@This(), task_io: Io, result: anyerror!void, injected: ?shakedown.Injected) !void {
            try io_mod.cancelKept(task_io, result, injected);
            var it = w.fan_out.iterate();
            while (try it.next(std.testing.io)) |entry| try std.testing.expectEqualStrings(object_name, entry.name);
        }
        pub fn tearDown(w: *@This()) void {
            fs.removeLeftover(std.testing.io, w.fan_out, object_name);
        }
        const object_name = "fc4c620b67d95f953a5c1c1230aaab5db5a1b0";
    };
    var write: Write = .{ .objects = objects, .fan_out = fan_out };
    try io_mod.everyCancel(gpa, io, &write);
}

test "a cancel that lands in a streamed object's file writes is returned, not taken for a failed write" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "objects/pack");
    const objects = try tmp.dir.openDir(io, "objects", .{ .iterate = true });
    defer objects.close(io);
    // Bytes that do not compress, past the stream's 16 KiB file buffer: the
    // file is written while they are fed, and again at the finish.
    var bytes: [64 * 1024]u8 = undefined;
    var prng: std.Random.DefaultPrng = .init(1);
    prng.random().bytes(&bytes);
    const Write = struct {
        objects: Io.Dir,
        bytes: []const u8,
        pub fn setUp(_: *@This(), _: *shakedown.FaultIo) !void {}
        pub fn run(w: *@This(), task_io: Io) !void {
            // Shared, so that the temporary's permissions are set as it is
            // begun.
            var odb = try Odb.openAt(std.testing.allocator, std.testing.io, w.objects, .sha1, .{ .shared = .group });
            defer odb.deinit(std.testing.io);
            var stream: ObjectStream = undefined;
            try odb.writeStream(task_io, .blob, w.bytes.len, &stream);
            defer stream.deinit(task_io);
            stream.writer().writeAll(w.bytes) catch return stream.failure orelse error.WriteFailed;
            _ = try stream.finish(task_io);
        }
        pub fn check(w: *@This(), task_io: Io, result: anyerror!void, injected: ?shakedown.Injected) !void {
            try io_mod.cancelKept(task_io, result, injected);
            var it = w.objects.iterate();
            while (try it.next(std.testing.io)) |entry| {
                try std.testing.expect(!std.mem.startsWith(u8, entry.name, "tmp_obj_"));
            }
        }
        /// The object and its fan-out directory go, so each run writes it
        /// afresh.
        pub fn tearDown(w: *@This()) void {
            var names: [8][64]u8 = undefined;
            var lens: [8]usize = undefined;
            var n: usize = 0;
            var it = w.objects.iterate();
            while (it.next(std.testing.io) catch null) |entry| {
                if (std.mem.eql(u8, entry.name, "pack") or n == names.len) continue;
                @memcpy(names[n][0..entry.name.len], entry.name);
                lens[n] = entry.name.len;
                n += 1;
            }
            for (names[0..n], lens[0..n]) |*name, len| w.objects.deleteTree(std.testing.io, name[0..len]) catch {};
        }
    };
    var write: Write = .{ .objects = objects, .bytes = &bytes };
    try io_mod.everyCancel(gpa, io, &write);
}

test "a cancel that lands in removing a packed loose object is returned, not taken for a file left" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "objects/pack");
    const objects = try tmp.dir.openDir(io, "objects", .{ .iterate = true });
    defer objects.close(io);
    const Pack = struct {
        objects: Io.Dir,
        pub fn run(p: *@This(), task_io: Io) !void {
            // A database of three loose objects and no pack, each run.
            try p.objects.deleteTree(std.testing.io, "pack");
            try p.objects.createDir(std.testing.io, "pack", .default_dir);
            var odb = try Odb.openAt(std.testing.allocator, std.testing.io, p.objects, .sha1, .{});
            defer odb.deinit(std.testing.io);
            for ([_][]const u8{ "one\n", "two\n", "three\n" }) |text| _ = try odb.write(std.testing.io, .blob, text);
            _ = try odb.packLoose(task_io, .{ .pack = .{ .threads = 1 } });
        }
    };
    var p: Pack = .{ .objects = objects };
    try io_mod.eachCallCanceled(gpa, io, &p, .dirDeleteFile);
}

test "loose inflate preserves allocation resource failures" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "objects/pack");
    const objects = try tmp.dir.openDir(io, "objects", .{ .iterate = true });
    defer objects.close(io);
    var odb = try Odb.openAt(gpa, io, objects, .sha1, .{});
    defer odb.deinit(io);
    const oid = try odb.write(io, .blob, "hello\n");
    var path_buf: [hash.max_hex_len + 2]u8 = undefined;
    const file = try objects.openFile(io, odb.loosePath(oid, &path_buf), .{});
    defer file.close(io);
    const Check = struct {
        fn run(allocator: Allocator, original: *const Odb, input: Io.File) !void {
            var data_copy = original.backendData().*;
            data_copy.gpa = allocator;
            var copy = original.*;
            copy.state = &data_copy;
            const found = try copy.readLooseFile(std.testing.io, input);
            defer allocator.free(found.bytes);
            try expect.equal(object.Type.blob, found.type);
            try std.testing.expectEqualStrings("hello\n", found.bytes);
        }
    };
    {
        var no_resize = shakedown.alloc.NoResize.init(std.testing.allocator);
        try std.testing.checkAllAllocationFailures(no_resize.allocator(), Check.run, .{ &odb, file });
    }
}

test "loose inflate distinguishes policy resource failures from corruption" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "objects/pack");
    const objects = try tmp.dir.openDir(io, "objects", .{ .iterate = true });
    defer objects.close(io);
    var odb = try Odb.openAt(gpa, io, objects, .sha1, .{});
    defer odb.deinit(io);
    const oid = try odb.write(io, .blob, "hello\n");
    odb.backendData().options.max_object_bytes = .fromRaw(1);
    try expect.failure(error.ObjectTooLarge, odb.read(io, oid));
    odb.backendData().options.max_object_bytes = .fromRaw(100);
    var path_buf: [hash.max_hex_len + 2]u8 = undefined;
    // a loose object is read-only, as git's are
    try objects.deleteFile(io, odb.loosePath(oid, &path_buf));
    try objects.writeFile(io, .{ .sub_path = odb.loosePath(oid, &path_buf), .data = "bad zlib" });
    try expect.failure(error.CorruptLooseObject, odb.read(io, oid));
}

test "loose reads preserve I/O and cancellation resource failures" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "objects/pack");
    const objects = try tmp.dir.openDir(io, "objects", .{ .iterate = true });
    defer objects.close(io);
    var odb = try Odb.openAt(gpa, io, objects, .sha1, .{});
    defer odb.deinit(io);
    const oid = try odb.write(io, .blob, "hello\n");
    const faults = try shakedown.FaultIo.init(gpa, io, .{});
    defer faults.deinit();
    const failing_io = faults.io();
    for ([_]Io.File.ReadPositionalError{ error.InputOutput, error.Canceled }) |failure| {
        const plan = [_]shakedown.IoPlan.Entry{.{ .at = .{ .nth = .{ .call = .fileReadPositional, .n = 1 } }, .fault = .{ .fail = failure }, .times = 0 }};
        try faults.setPlan(&plan);
        try expect.failure(failure, odb.read(failing_io, oid));
        try expect.failure(failure, odb.readHeader(failing_io, oid));
        try expect.failure(failure, odb.readHeaderForPack(failing_io, oid, 100));
    }
}

test "a loose object's header is read without inflating its body" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "objects/pack");
    const objects = try tmp.dir.openDir(io, "objects", .{ .iterate = true });
    defer objects.close(io);
    var odb = try Odb.openAt(gpa, io, objects, .sha1, .{});
    defer odb.deinit(io);
    // Bytes that do not compress, so every byte inflated is a byte read.
    const body = try gpa.alloc(u8, 1 << 20);
    defer gpa.free(body);
    var prng: std.Random.DefaultPrng = .init(0x5eed);
    prng.random().bytes(body);
    const oid = try odb.write(io, .blob, body);

    // What the file reads return, from the trace: a loose object is read
    // positionally.
    const faults = try shakedown.FaultIo.init(gpa, io, .{ .trace = .all });
    defer faults.deinit();
    const header = try odb.readHeader(faults.io(), oid);
    try expect.equal(object.Header{ .type = .blob, .size = body.len }, header);
    const bytes = io_mod.moved(faults, .fileReadPositional);
    // The zlib header, the first block's and the object's own: well under
    // a kilobyte, against the whole inflate window a full read fills.
    try std.testing.expect(bytes != 0);
    if (bytes > 1024) {
        std.debug.print("a header read read {d} bytes of a {d}-byte object\n", .{ bytes, body.len });
        return error.TestUnexpectedResult;
    }
}

test "packed source registration owns its files and names when allocation stops" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var source = try testgit.Repo.init(gpa, io, &.{});
    defer source.deinit();
    try source.writeFile(io, "file", "packed\n");
    try source.exec(io, &.{ "add", "." });
    try source.exec(io, &.{ "commit", "-qm", "base" });
    try source.exec(io, &.{ "repack", "-ad" });
    const dir = try source.gitDir(io);
    defer dir.close(io);
    const Case = struct {
        fn run(allocator: Allocator, git_dir: Io.Dir) !void {
            var db = try Odb.open(allocator, std.testing.io, git_dir, .sha1, .{});
            defer db.deinit(std.testing.io);
            try expect.equal(@as(usize, 1), db.packCount());
        }
    };
    {
        var no_resize = shakedown.alloc.NoResize.init(std.testing.allocator);
        try std.testing.checkAllAllocationFailures(no_resize.allocator(), Case.run, .{dir});
    }
}

test "openAt borrows its directory on success and every allocation failure" {
    const Check = struct {
        /// Whether the directory handed in was closed: a close of it is
        /// noted and not made, every other made.
        const Borrow = shakedown.Layer(struct { original: Io.Dir, closed: bool = false }, .{ .dirClose = close });
        fn close(userdata: ?*anyopaque, dirs: []const Io.Dir) void {
            const l = Borrow.of(userdata);
            for (dirs) |dir| {
                if (dir.handle == l.state.original.handle) l.state.closed = true else dir.close(l.base);
            }
        }
        fn run(gpa: Allocator) !void {
            const base = std.testing.io;
            var tmp = std.testing.tmpDir(.{ .iterate = true });
            defer tmp.cleanup();
            try tmp.dir.createDirPath(base, "pack");
            var borrow: Borrow = .init(base, .{ .original = tmp.dir });
            const io = borrow.io();
            var db = Odb.openAt(gpa, io, tmp.dir, .sha1, .{}) catch |err| {
                try std.testing.expect(!borrow.state.closed);
                return err;
            };
            db.deinit(io);
            try std.testing.expect(!borrow.state.closed);
            try tmp.dir.access(base, "pack", .{});
        }
    };
    {
        var no_resize = shakedown.alloc.NoResize.init(std.testing.allocator);
        try std.testing.checkAllAllocationFailures(no_resize.allocator(), Check.run, .{});
    }
}

test "selected object durability names a foreign object format" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var db = try Odb.openAt(std.testing.allocator, io, tmp.dir, .sha1, .{});
    defer db.deinit(io);
    try expect.failure(error.ObjectFormatMismatch, db.makeDurable(io, &.{hash.Hasher.object(.sha256, "blob", "a")}));
}

test "object discovery refuses unreadable loose state instead of partial answers" {
    const gpa = std.testing.allocator;
    const base = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var db = try Odb.openAt(gpa, base, tmp.dir, .sha1, .{});
    defer db.deinit(base);
    const oid = try db.write(base, .blob, "a");
    var hex: [hash.max_hex_len]u8 = undefined;
    const fan_out = oid.hex(&hex)[0..2].*;
    // The paths as the calls name them, relative to the objects directory.
    const faults = try shakedown.FaultIo.init(gpa, base, .{ .track_paths = false });
    defer faults.deinit();
    const io = faults.io();
    for ([_]Io.Dir.OpenError{ error.AccessDenied, error.ProcessFdQuotaExceeded, error.Canceled }) |err| {
        const plan = [_]shakedown.IoPlan.Entry{.{ .at = .{ .nth = .{ .call = .dirOpenDir, .n = 1, .path = .{ .exact = &fan_out } } }, .fault = .{ .fail = err }, .times = 0 }};
        try faults.setPlan(&plan);
        try expect.failure(err, db.verify(io));
        try expect.failure(err, db.listObjects(io));
        try expect.failure(err, db.collectLoose(io, .{}));
        try expect.failure(err, db.collectAll(io, .{}));
        try expect.failure(err, db.findPrefix(io, oid.hex(&hex)[0..8]));
    }
    const refused_access = [_]shakedown.IoPlan.Entry{.{ .at = .{ .nth = .{ .call = .dirAccess, .n = 1 } }, .fault = .{ .fail = error.InputOutput }, .times = 0 }};
    try faults.setPlan(&refused_access);
    try expect.failure(error.InputOutput, db.exists(io, oid));
    try expect.failure(error.InputOutput, db.existsOwn(io, oid));
    // Iteration itself must not turn a failed prefix search into a miss.
    const refused_read = [_]shakedown.IoPlan.Entry{.{ .at = .{ .nth = .{ .call = .dirRead, .n = 1 } }, .fault = .{ .fail = error.Canceled }, .times = 0 }};
    try faults.setPlan(&refused_read);
    try expect.failure(error.Canceled, db.findPrefix(io, oid.hex(&hex)[0..8]));
}

test "loose objects are listed, packed and verified where the filesystem gives no entry its kind" {
    const gpa = std.testing.allocator;
    const base = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var unknown: io_mod.UnknownKinds = .init(base, .{});
    const io = unknown.io();
    var db = try Odb.openAt(gpa, io, tmp.dir, .sha1, .{});
    defer db.deinit(io);
    const oid = try db.write(io, .blob, "a");
    // A file under a fan-out directory's name is none.
    try tmp.dir.writeFile(base, .{ .sub_path = "00", .data = "" });
    var listed = try db.listObjects(io);
    defer listed.deinit(gpa);
    try expect.equal(@as(usize, 1), listed.count());
    try std.testing.expect(listed.contains(oid));
    var collected = try db.collectLoose(io, .{});
    defer collected.deinit();
    try expect.equal(@as(usize, 1), collected.entries.len);
    var report = try db.verify(io);
    defer report.deinit();
    try expect.equal(@as(usize, 0), report.findings.len);
    try expect.equal(@as(u32, 1), report.loose);
    try std.testing.expect(unknown.state.hidden != 0);
}

test "object source discovery keeps alternate and pack read refusals" {
    const gpa = std.testing.allocator;
    const base = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(base, "objects/info");
    try tmp.dir.createDirPath(base, "objects/pack");
    try tmp.dir.writeFile(base, .{ .sub_path = "objects/info/alternates", .data = "../other\n" });
    const plan = [_]shakedown.IoPlan.Entry{.{ .at = .{ .nth = .{ .call = .dirOpenDir, .n = 1, .path = .{ .exact = "../other" } } }, .fault = .{ .fail = error.ProcessFdQuotaExceeded }, .times = 0 }};
    const faults = try shakedown.FaultIo.init(gpa, base, .{ .plan = &plan, .track_paths = false });
    defer faults.deinit();
    const io = faults.io();
    if (Odb.open(gpa, io, tmp.dir, .sha1, .{})) |value| {
        var unexpected = value;
        unexpected.deinit(base);
        return error.TestUnexpectedResult;
    } else |err| try expect.equal(error.ProcessFdQuotaExceeded, err);
    try tmp.dir.deleteFile(base, "objects/info/alternates");
    // An index with no pack beside it is one being written, and is not
    // listed; one beside a pack that does not read as an index is left out
    // of the database, as git warns and leaves it out, and `verify` names
    // it.
    try tmp.dir.writeFile(base, .{ .sub_path = "objects/pack/pack-invalid.idx", .data = "x" });
    var without_pack = try Odb.open(gpa, base, tmp.dir, .sha1, .{});
    defer without_pack.deinit(base);
    try expect.equal(@as(usize, 0), without_pack.packCount());
    var verified = try without_pack.verify(base);
    defer verified.deinit();
    try expect.equal(@as(usize, 0), verified.findings.len);
    try tmp.dir.writeFile(base, .{ .sub_path = "objects/pack/pack-invalid.pack", .data = "PACK" });
    var beside_pack = try Odb.open(gpa, base, tmp.dir, .sha1, .{});
    defer beside_pack.deinit(base);
    try expect.equal(@as(usize, 0), beside_pack.packCount());
    var refused = try beside_pack.verify(base);
    defer refused.deinit();
    try std.testing.expect(refused.damaged);
    try expect.equal(@as(usize, 1), refused.findings.len);
    try expect.equal(@as(anyerror, error.TruncatedIndex), @as(anyerror, refused.findings[0].err));
    try std.testing.expect(std.mem.endsWith(u8, refused.findings[0].path, "pack/pack-invalid.pack"));
}

test "running out of system resources passes over a multi-pack index, and not a loose object" {
    const Probe = struct {
        fn open(io: Io, dir: Io.Dir) !void {
            var db = try Odb.openAt(std.testing.allocator, io, dir, .sha1, .{});
            defer db.deinit(std.testing.io);
        }
        fn collect(db: *Odb, io: Io) !void {
            var found = try db.collectLoose(io, .{});
            defer found.deinit();
        }
    };
    const base = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(base, "pack");
    // One that does not parse, passed over once it is read.
    try tmp.dir.writeFile(base, .{ .sub_path = "pack/multi-pack-index", .data = "nope" });
    const faults = try shakedown.FaultIo.init(std.testing.allocator, base, .{ .track_paths = false });
    defer faults.deinit();
    const io = faults.io();
    const no_index = [_]shakedown.IoPlan.Entry{.{ .at = .{ .nth = .{ .call = .dirOpenFile, .n = 1, .path = .{ .exact = "multi-pack-index" } } }, .fault = .{ .fail = error.SystemResources }, .times = 0 }};
    try faults.setPlan(&no_index);
    // An accelerator, which git passes over whatever keeps it from opening.
    try Probe.open(io, tmp.dir);
    try std.testing.expect(faults.fired().len != 0);
    var db = try Odb.openAt(std.testing.allocator, base, tmp.dir, .sha1, .{});
    defer db.deinit(base);
    const tree = try db.write(base, .tree, "");
    // The loose object's own file, `<fan-out>/<rest>`.
    var hex: [hash.max_hex_len]u8 = undefined;
    var loose_buf: [4]u8 = undefined;
    const loose = try std.mem.print(&loose_buf, "{s}/", .{tree.hex(&hex)[0..2]});
    const no_loose = [_]shakedown.IoPlan.Entry{.{ .at = .{ .nth = .{ .call = .dirOpenFile, .n = 1, .path = .{ .prefix = loose } } }, .fault = .{ .fail = error.SystemResources }, .times = 0 }};
    try faults.setPlan(&no_loose);
    try expect.failure(error.SystemResources, Probe.collect(&db, io));
}

test "a cached loose body fits one buffered read and an end check" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "objects/pack");
    const objects = try tmp.dir.openDir(io, "objects", .{ .iterate = true });
    defer objects.close(io);
    var odb = try Odb.openAt(gpa, io, objects, .sha1, .{});
    defer odb.deinit(io);
    var bytes: [12000]u8 = undefined;
    var prng: std.Random.DefaultPrng = .init(1950);
    prng.random().bytes(&bytes);
    const oid = try odb.write(io, .blob, &bytes);
    const faults = try shakedown.FaultIo.init(gpa, io, .{});
    defer faults.deinit();
    const found = try odb.readHeaderForPack(faults.io(), oid, bytes.len);
    defer gpa.free(found.bytes.?);
    try expect.equal(object.Type.blob, found.header.type);
    try expect.equalSlices(u8, &bytes, found.bytes.?);
    try std.testing.expect(faults.count(.fileReadPositional) >= 1 and faults.count(.fileReadPositional) <= 2);
}

test "an object read into a kept buffer is the object read, and borrows the buffer" {
    const io = std.testing.io;
    const Counting = struct {
        const Self = @This();
        child: Allocator,
        allocations: usize = 0,
        fn allocator(c: *Self) Allocator {
            return .{ .ptr = c, .vtable = &.{ .alloc = alloc, .resize = Allocator.noResize, .remap = Allocator.noRemap, .free = free } };
        }
        fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret: usize) ?[*]u8 {
            const c: *Self = @ptrCast(@alignCast(ctx));
            c.allocations += 1;
            return c.child.rawAlloc(len, alignment, ret);
        }
        fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret: usize) void {
            const c: *Self = @ptrCast(@alignCast(ctx));
            c.child.rawFree(memory, alignment, ret);
        }
    };
    var counting: Counting = .{ .child = std.testing.allocator };
    const gpa = counting.allocator();
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "objects/pack");
    const objects = try tmp.dir.openDir(io, "objects", .{ .iterate = true });
    defer objects.close(io);
    var odb = try Odb.openAt(gpa, io, objects, .sha1, .{});
    defer odb.deinit(io);

    // Versions of one file, which pack as a whole object and deltas, and a
    // loose object the pack does not hold.
    var names: std.ArrayList(Oid) = .empty;
    defer names.deinit(std.testing.allocator);
    var entries: std.ArrayList(PackEntry) = .empty;
    defer entries.deinit(std.testing.allocator);
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(std.testing.allocator);
    for (0..12) |v| {
        for (0..200) |line| try body.print(std.testing.allocator, "version {d} line {d}\n", .{ v, line });
        const oid = try odb.write(io, .blob, body.items);
        try names.append(std.testing.allocator, oid);
        try entries.append(std.testing.allocator, .{ .oid = oid, .hint = "file" });
    }
    var pack_dir = try objects.openDir(io, "pack", .{ .iterate = true });
    defer pack_dir.close(io);
    const written = try odb.writePack(io, pack_dir, entries.items, .{ .threads = 1 });
    try std.testing.expect(written.deltas > 0);
    try odb.refresh(io);
    try names.append(std.testing.allocator, try odb.write(io, .blob, "loose only\n"));

    var buffer: std.ArrayList(u8) = .empty;
    defer buffer.deinit(gpa);
    for (names.items) |oid| {
        const expected = try odb.read(io, oid);
        defer gpa.free(expected.bytes);
        const got = try odb.readInto(io, oid, &buffer);
        try expect.equal(expected.type, got.type);
        try expect.equalSlices(u8, expected.bytes, got.bytes);
        // Borrowed: the bytes are the buffer's.
        try expect.equal(buffer.items.ptr, got.bytes.ptr);
        try expect.equal(buffer.items.len, got.bytes.len);
    }

    // The pack's whole object, read again into a buffer already large
    // enough, allocates nothing and lands where the last one did.
    const whole = names.items[names.items.len - 2];
    const before_ptr = buffer.items.ptr;
    _ = try odb.readInto(io, whole, &buffer);
    const allocations = counting.allocations;
    const again = try odb.readInto(io, whole, &buffer);
    try expect.equal(allocations, counting.allocations);
    try expect.equal(before_ptr, again.bytes.ptr);

    // A miss is the miss `read` gives, and leaves the buffer the caller's.
    try expect.failure(error.ObjectNotFound, odb.readInto(io, try Oid.parse(.sha1, &@as([40]u8, @splat('1'))), &buffer));
    _ = try odb.readInto(io, names.items[0], &buffer);
}

test "a batch of loose objects is made durable by one flush of each directory that received one" {
    const gpa = std.testing.allocator;
    const base = std.testing.io;
    var repo = try testgit.Repo.init(gpa, base, &.{});
    defer repo.deinit();
    const git_dir = try repo.gitDir(base);
    defer git_dir.close(base);
    const seam = try airlock_testing.Seam.create(gpa, base, .{});
    defer seam.destroy();
    const io = seam.io();
    var odb = try Odb.open(gpa, io, git_dir, .sha1, .{ .fsync = .{ .components = .initOne(.loose_object), .method = .batch } });
    defer odb.deinit(io);
    // Objects whose names begin with different bytes land in different fan-out directories.
    var fanouts: std.bit_set.Static(256) = .empty;
    for (0..40) |i| {
        var body: [16]u8 = undefined;
        const oid = try odb.write(io, .blob, std.mem.print(&body, "object {d}\n", .{i}) catch unreachable);
        fanouts.set(oid.raw()[0]);
    }
    // Each object was ordered before its name appeared, and no directory was flushed.
    try expect.equal(@as(u32, 0), seam.count(.sync_dir));
    seam.reset();
    try odb.syncBatch(io);
    // The directories that received an object, and `objects`, which received them.
    // Linux hands airlock a handle it cannot sync and airlock syncs one it reopens, so the refused call is counted too.
    const reopened: u32 = if (builtin.target.os.tag == .linux) seam.count(.getfl) else 0;
    try expect.equal(@as(u32, @intCast(fanouts.count())) + 1 + reopened, seam.count(.sync_dir));
    // Nothing is left to flush.
    seam.reset();
    try odb.syncBatch(io);
    try expect.equal(@as(u32, 0), seam.count(.sync_dir));
}

/// Which fan-out directories the objects directory `dir` holds, by the byte
/// that names each.
fn listFans(io: Io, dir: Io.Dir) Error!database.Fans {
    var present: database.Fans = .empty;
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.name.len != 2) continue;
        // git opens the lowercase spelling alone.
        const hi = lowerHex(entry.name[0]) orelse continue;
        const lo = lowerHex(entry.name[1]) orelse continue;
        present.set(@as(usize, hi) * 16 + lo);
    }
    return present;
}

fn lowerHex(c: u8) ?u8 {
    return switch (c) {
        '0'...'9' => c - '0',
        'a'...'f' => c - 'a' + 10,
        else => null,
    };
}

/// The object a loose file names, from its fan-out directory's two digits
/// and its own name; `null` for a file whose name is no object's of `kind`,
/// which git passes over too.
fn looseFileOid(kind: Kind, fan_out: []const u8, name: []const u8) ?Oid {
    if (fan_out.len != 2 or name.len != kind.hexLen() - 2) return null;
    var full: [hash.max_hex_len]u8 = undefined;
    @memcpy(full[0..2], fan_out);
    @memcpy(full[2..][0..name.len], name);
    return Oid.parse(kind, full[0 .. 2 + name.len]) catch |err| switch (err) {
        error.InvalidCharacter => null,
        error.InvalidLength => aegis.assert.never("the two digits and the name are the format's length, as checked above"),
    };
}

/// The loose object `oid`'s path under `objects`, `xx/` and the rest of its
/// hex name, written into `buf`, which holds the longest.
fn looseName(oid: Oid, buf: *[hash.max_hex_len + 2]u8) []const u8 {
    var hex: [hash.max_hex_len]u8 = undefined;
    const text = oid.hex(&hex);
    buf[0..2].* = text[0..2].*;
    buf[2] = '/';
    @memcpy(buf[3..][0 .. text.len - 2], text[2..]);
    return buf[0 .. text.len + 1];
}

/// The rename of git's `finalize_object_file`: none when `final` is there
/// already, which is then compared. `temp` goes when the rename fails.
fn renameUnlessThere(io: Io, dir: Io.Dir, temp: []const u8, final: []const u8) Error!bool {
    if (try fs.statAt(io, dir, final) != null) return false;
    fs.rename(io, dir, temp, final) catch |err| {
        unlinkTemp(io, dir, temp);
        return err;
    };
    return true;
}

/// git's `check_collision`: whether two loose object files hold the same
/// object, or the second went while they were read. The same bytes are; so
/// are two compressions of one object, which a name says nothing about.
fn sameObjectFile(io: Io, dir: Io.Dir, a: []const u8, b: []const u8) Error!enum { same, differs, vanished } {
    var first = try dir.openFile(io, a, .{});
    defer first.close(io);
    var second = dir.openFile(io, b, .{}) catch |err| switch (err) {
        error.FileNotFound => return .vanished,
        else => |e| return e,
    };
    defer second.close(io);
    var buf_a: [4096]u8 = undefined;
    var buf_b: [4096]u8 = undefined;
    var reader_a = store_input.objectFile(io, first, &.{});
    var reader_b = store_input.objectFile(io, second, &.{});
    while (true) {
        // A read's failure is the file reader's to name: a directory in
        // the object's place is `error.IsDir`.
        try io.checkCancel();
        const n_a = reader_a.interface.readSliceShort(&buf_a) catch return reader_a.err orelse error.ReadFailed;
        const n_b = reader_b.interface.readSliceShort(&buf_b) catch return reader_b.err orelse error.ReadFailed;
        if (n_a != n_b or !std.mem.eql(u8, buf_a[0..n_a], buf_b[0..n_b])) break;
        if (n_a < buf_a.len) return .same;
    }
    const same = sameContent(io, first, second) catch |err| switch (err) {
        // A file that is no object holds none of any name.
        error.CorruptLooseObject => false,
        else => |e| return e,
    };
    return if (same) .same else .differs;
}

/// Whether two loose object files hold one object, read as it inflates.
fn sameContent(io: Io, a: Io.File, b: Io.File) Error!bool {
    var inputs: [2][Odb.loose_input_bytes]u8 = undefined;
    var windows: [2][Odb.inflate_window_bytes]u8 = undefined;
    var objects: [2]Odb.LooseInflate = undefined;
    for (&objects, [_]Io.File{ a, b }, &inputs, &windows) |*one, file, *input, *window| try one.start(io, file, input, window);
    if (objects[0].header.type != objects[1].header.type or objects[0].header.size != objects[1].header.size) return false;
    var bodies: [2][4096]u8 = undefined;
    var left = objects[0].header.size;
    while (left != 0) {
        try io.checkCancel();
        const n: usize = @intCast(@min(left, bodies[0].len));
        for (&objects, &bodies) |*one, *body| one.inflate.interface.readSliceAll(body[0..n]) catch |err| return switch (err) {
            error.ReadFailed => Odb.looseInflateError(&one.file_reader),
            error.EndOfStream => error.CorruptLooseObject,
        };
        if (!std.mem.eql(u8, bodies[0][0..n], bodies[1][0..n])) return false;
        left -= n;
    }
    for (&objects) |*one| try one.end();
    return true;
}

/// Remove `temp`, a loose object's temporary file, whether or not the task
/// is canceled: a cancel waits for its next cancelation point. A failure is
/// git's warning ("unable to unlink"), and the file is left for `gc`.
fn unlinkTemp(io: Io, dir: Io.Dir, temp: []const u8) void {
    const protection = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(protection);
    dir.deleteFile(io, temp) catch |err| std.log.warn("unable to unlink '{s}': {t}", .{ temp, err });
}

/// git's `finalize_object_file`: `temp` given the name `final` as
/// `core.createObject` says -- linked, or where no link can be made renamed,
/// or renamed -- and where an object is there already, kept: the two files
/// compared, `temp` removed when they are the same and
/// `error.LooseObjectDiffers` when not, `temp` left for `gc`.
fn finalizeLoose(io: Io, dir: Io.Dir, temp: []const u8, final: []const u8, mode: policy_mod.CreateObject) Error!void {
    var retries: u8 = 0;
    while (true) : (retries += 1) {
        const placed = switch (mode) {
            .link => if (fs.hardLink(io, dir, temp, final)) |_| blk: {
                unlinkTemp(io, dir, temp);
                break :blk true;
            } else |err| switch (err) {
                error.PathAlreadyExists => false,
                error.Canceled => return error.Canceled,
                // git's fallback for a filesystem with no links.
                else => try renameUnlessThere(io, dir, temp, final),
            },
            .rename => try renameUnlessThere(io, dir, temp, final),
        };
        if (placed) return;
        switch (try sameObjectFile(io, dir, temp, final)) {
            .same => return unlinkTemp(io, dir, temp),
            .vanished => if (retries >= 5) return error.LooseObjectVanishing,
            .differs => return error.LooseObjectDiffers,
        }
    }
}

test "a loose object takes its name as core.createObject says, and one already there is kept and compared" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_]policy_mod.CreateObject{ .link, .rename }) |mode| {
        // New: in place, the temporary gone.
        try tmp.dir.writeFile(io, .{ .sub_path = "tmp", .data = "bytes" });
        try finalizeLoose(io, tmp.dir, "tmp", "obj", mode);
        var buf: [32]u8 = undefined;
        try std.testing.expectEqualStrings("bytes", try tmp.dir.readFile(io, "obj", &buf));
        try expect.failure(error.FileNotFound, tmp.dir.access(io, "tmp", .{}));
        // There already with the same bytes: kept, the temporary gone.
        try tmp.dir.writeFile(io, .{ .sub_path = "tmp", .data = "bytes" });
        try finalizeLoose(io, tmp.dir, "tmp", "obj", mode);
        try expect.failure(error.FileNotFound, tmp.dir.access(io, "tmp", .{}));
        // There already with other bytes: kept, and refused.
        try tmp.dir.writeFile(io, .{ .sub_path = "tmp", .data = "other" });
        try expect.failure(error.LooseObjectDiffers, finalizeLoose(io, tmp.dir, "tmp", "obj", mode));
        try std.testing.expectEqualStrings("bytes", try tmp.dir.readFile(io, "obj", &buf));
        try tmp.dir.deleteFile(io, "tmp");
        try tmp.dir.deleteFile(io, "obj");
    }
}

test "a loose object linked into place leaves no temporary file though the task is canceled" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const Place = struct {
        dir: Io.Dir,
        pub fn setUp(p: *@This(), _: *shakedown.FaultIo) !void {
            try p.dir.writeFile(std.testing.io, .{ .sub_path = "tmp", .data = "bytes" });
        }
        pub fn run(p: *@This(), run_io: Io) !void {
            try finalizeLoose(run_io, p.dir, "tmp", "obj", .link);
        }
        pub fn check(p: *@This(), check_io: Io, result: anyerror!void, injected: ?shakedown.Injected) !void {
            try io_mod.cancelKept(check_io, result, injected);
            p.dir.access(std.testing.io, "obj", .{}) catch return;
            try expect.failure(error.FileNotFound, p.dir.access(std.testing.io, "tmp", .{}));
        }
        pub fn tearDown(p: *@This()) void {
            for ([_][]const u8{ "tmp", "obj" }) |name| fs.removeLeftover(std.testing.io, p.dir, name);
        }
    };
    var place: Place = .{ .dir = tmp.dir };
    try io_mod.everyCancel(std.testing.allocator, io, &place);
}
