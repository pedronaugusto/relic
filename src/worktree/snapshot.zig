//! Working trees recorded in a private object store.
//!
//! A snapshot is a tree, without parents or refs. Every tree and blob it
//! reaches belongs to this store before capture or adoption returns. The source's
//! index supplies tracked paths, including ignored ones; its files supply
//! the contents. No source index, ref or object is written. Gitlinks name
//! another repository's commit, and LFS pointers name separate LFS data;
//! neither is an edge in the Git object closure.

const ErrorNamespace = @This();
const Self = @This();

const std = @import("std");
const aegis = @import("aegis");
const ignore_mod = @import("../patterns.zig").ignore;
const attributes_mod = @import("../patterns.zig").attributes;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const hash = @import("../hash/hash.zig");
const object = @import("../object/object.zig");
const odb = @import("../odb/odb.zig");
const index = @import("../index/index.zig");
const sparse_index = @import("../index/sparse_index.zig");
const repo = @import("../repo/repo.zig");
const worktree = @import("../checkout/checkout.zig");
const diff_mod = @import("../diff/diff.zig");
const filter = @import("../checkout/filter.zig");
const program = @import("../process.zig").program;
const fs = @import("../fs/fs.zig");
const opening = @import("../odb/open.zig");

pub const Error = worktree.Error || repo.Error || repo.Repository.LoadFiltersError ||
    diff_mod.Error || error{ BareRepository, ObjectFormatMismatch, TreeTooDeep };

/// A retained tree ID is all that is needed to reopen a snapshot. The
/// caller keeps its IDs and decides their order and when to prune objects.
pub const Snapshot = struct { tree: hash.Oid };

/// Borrowed for one capture. A folder reads its own `.gitignore` and
/// `.gitattributes`, with no repository configuration or tracked paths.
pub const Source = union(enum) {
    repository: *repo.Repository,
    /// A directory the caller keeps open and closes: `.of(dir)`.
    folder: aegis.own.Unowned(Io.Dir),
};

pub const OpenOptions = struct {
    /// Durable capture syncs the owned closure before returning its ID;
    /// restore syncs file bytes and directories before success. Off by
    /// default because each barrier waits on storage: nothing is synced
    /// then, on any system.
    durability: fs.Durability = .none,
    kind: hash.Kind = .sha1,
    /// How the store's database behaves. Its `fsync` is not read:
    /// `core.fsync` is a repository's setting, for what git shares, and
    /// nothing but its caller's reads this store.
    odb: odb.Options = .{},
};

pub const CaptureOptions = struct {
    /// Permission to run the source's configured filter programs. `null`
    /// passes over those that are not required.
    programs: ?program.Programs,
    filter_report: ?*filter.Report = null,
    native_provider: ?*const filter.native.Provider = null,
    refusal: ?*worktree.Refusal = null,
};

pub const Captured = struct {
    snapshot: Snapshot,
    staged: worktree.AddOutcome,
};

pub const RestoreOptions = struct {
    /// The tree previously written to this destination. Its paths absent
    /// from the new snapshot are removed. With null, other paths remain.
    from: ?Snapshot = null,
    /// Write over a file already in the way, which is refused otherwise:
    /// `worktree.CheckoutMode.force`.
    force: bool = false,
    /// Checkout's conversion rules and diagnostics.
    checkout: worktree.CheckoutOptions,
};

/// One owner for the private database and its completed-subtree cache.
/// The caller serializes operations and keeps the directory's objects
/// until every retained snapshot that needs them has been released. Close
/// the store before pruning its objects, and reopen it afterwards.
pub const Store = struct {
    pub const Error = ErrorNamespace.Error;

    gpa: Allocator,
    dir: fs.OwnedDir,
    db: odb.Odb,
    durability: fs.Durability,
    /// Only inserted after the entire subtree has been taken into db.
    /// It is a shortcut, not persistent state: reopening walks once again.
    complete: std.AutoHashMapUnmanaged(hash.Oid, void) = .empty,

    /// Open or create a private store in `dir`. Its own handle is retained;
    /// the caller may close the supplied handle. No Git repository is needed.
    pub fn open(gpa: Allocator, io: Io, dir: Io.Dir, options: OpenOptions) Self.Error!Store {
        var owned: fs.OwnedDir = .init(try dir.openDir(io, ".", .{ .iterate = true }));
        errdefer owned.deinit(io);
        const own_dir = owned.borrow().*;
        try own_dir.createDirPath(io, "objects/pack");
        try own_dir.createDirPath(io, "objects/info");
        var own_options = options.odb;
        own_options.fsync = .off;
        var db = try opening.openOwn(odb.Odb, gpa, io, own_dir, options.kind, own_options);
        errdefer db.deinit(io);
        return .{ .gpa = gpa, .dir = owned.move(), .db = db, .durability = options.durability };
    }

    pub fn deinit(store: *Store, io: Io) void {
        store.complete.deinit(store.gpa);
        store.db.deinit(io);
        store.dir.deinit(io);
        store.* = undefined;
    }

    /// Record tracked and untracked-not-ignored files under the source's
    /// ignore, attribute and filter rules. Its index supplies membership,
    /// never cached file contents: every file is checked afresh, including
    /// assume-unchanged and skip-worktree entries present on disk.
    /// A failed capture returns no snapshot; objects already copied are
    /// harmless and reusable by the next capture.
    pub fn capture(store: *Store, io: Io, source: Source, options: CaptureOptions) Self.Error!Captured {
        const source_repo: ?*repo.Repository = switch (source) {
            .repository => |r| r,
            .folder => null,
        };
        if (source_repo) |r| {
            if (r.objectFormat() != store.db.objectFormat()) return error.ObjectFormatMismatch;
        }
        const wt = switch (source) {
            .repository => |r| r.workDirectory() orelse return error.BareRepository,
            .folder => |dir| dir.get(),
        };
        var drivers: ?filter.Drivers = null;
        defer if (drivers) |*d| d.deinit(io);
        if (source_repo) |r| {
            const lfsconfig = try r.lfsconfigText(io);
            defer if (lfsconfig) |text| r.allocator().free(text);
            // Native LFS writes to the private store, never to the source.
            drivers = try filter.Drivers.load(store.gpa, io, r.configuration(), .{ .common = .of(store.dir.borrow().*), .work = .of(wt), .shared = r.sharedPermissions() }, .{ .config_text = lfsconfig, .native_provider = options.native_provider });
            // lfs.storage belongs to the source's storage policy. Its rules
            // still apply, but even an absolute storage path cannot redirect
            // a snapshot write out of the private store.
            if (drivers.?.native_driver) |implementation| implementation.retarget(store.dir.borrow().*);
        }
        var state: ?repo.Repository.WorktreeState = if (source_repo) |r| try r.loadWorktree(io, .{ .filters = .{ .drivers = &drivers.? } }) else null;
        defer if (state) |*s| s.deinit(io);
        var folder_ignore = ignore_mod.init(store.gpa, .{});
        defer folder_ignore.deinit();
        var folder_attrs = try attributes_mod.Attrs.init(store.gpa, .{ .case_fold = false });
        defer folder_attrs.deinit();
        const rules: worktree.Rules = if (state) |*s| s.rules() else .folder(&folder_ignore, &folder_attrs, .{ .without = &.{} });
        var staged = if (source_repo) |r|
            try index.Index.read(store.gpa, io, r.gitDirectory(), "index", .{ .git_dir = .of(r.gitDirectory()), .kind = r.objectFormat(), .timestamp_resolution = try r.timestampResolution(io) })
        else
            index.Index.initEmpty(store.gpa, store.db.objectFormat());
        defer staged.deinit();
        // The source index is a membership list, not a cache for this store.
        // Sparse directories keep their indexed contents from the source.
        const source_db: ?*odb.Odb = if (source_repo) |r| r.objectDatabase() else null;
        try sparse_index.expand(store.gpa, io, &staged, source_db orelse &store.db, null);
        for (staged.entries.items) |*entry| {
            entry.stat = .none;
            entry.assume_valid = false;
            // A sparse path absent by policy still has its indexed content.
            // A present one must be read, even when Git marked it skipped.
            if (entry.skip_worktree and try fs.statAt(io, wt, entry.path) != null) entry.skip_worktree = false;
        }
        // The first capture of a large tree writes every blob in it, and
        // as loose objects that is a create and a rename each: past git's
        // unpack limit the rest go into one pack, and the trees after them.
        const outcome = try worktree.addAll(store.gpa, io, wt, .{ .index = &staged, .db = &store.db }, .{
            .rules = rules,
            .new_blobs = .auto,
            .indexed_db = source_db,
            // A snapshot is of what is there.
            .sparse = true,
            .programs = options.programs,
            .filter_report = options.filter_report,
            .refusal = options.refusal,
        });
        const tree = if (outcome.pack != null) try store.writeEveryTree(io, &staged) else try worktree.writeTree(store.gpa, io, &staged, &store.db);
        const recorded = try store.recordTree(io, tree, source_db);
        return .{ .snapshot = recorded, .staged = outcome };
    }

    /// Write every tree the index describes into one pack, rather than only
    /// the ones its cache tree says changed: the rest would otherwise be
    /// borrowed from the source, and read from it to be copied in.
    fn writeEveryTree(store: *Store, io: Io, staged: *index.Index) ErrorNamespace.Error!hash.Oid {
        (try staged.cacheTree()).invalidateAll();
        const filling = try store.db.beginPack(io, .{ .delta = .none });
        const tree = worktree.writeTreeInto(store.gpa, io, staged, &store.db, filling) catch |err| {
            store.db.abortPack(io, filling);
            return err;
        };
        // Closing it releases it whether it succeeds or not.
        _ = try store.db.finishPack(io, filling);
        return tree;
    }

    /// Take an existing tree and every reachable tree and blob into this
    /// store without reading a working tree. Objects may already be split
    /// between the store and source; the source is borrowed for this call.
    /// Migrate retained IDs while their old objects still exist. Gitlinks
    /// and LFS payloads keep their separate owners, as with capture.
    /// Past git's unpack limit what is copied goes into one pack, and a blob
    /// past the source's `core.bigFileThreshold` is copied as it is read,
    /// never held. A failed adoption leaves no pack; the objects it copied
    /// loose are harmless and reusable by the next.
    pub fn adoptTree(store: *Store, io: Io, source: *odb.Odb, tree: hash.Oid) Self.Error!Snapshot {
        if (source.objectFormat() != store.db.objectFormat() or tree.kind != store.db.objectFormat()) return error.ObjectFormatMismatch;
        return store.recordTree(io, tree, source);
    }

    fn recordTree(store: *Store, io: Io, tree: hash.Oid, source: ?*odb.Odb) ErrorNamespace.Error!Snapshot {
        var adoption: Adoption = .{ .store = store, .io = io, .source = source };
        defer adoption.deinit();
        try adoption.takeTree(tree, 0);
        try adoption.finish();
        try store.db.syncBatch(io);
        if (store.durability == .durable) {
            try store.db.makeDurable(io, &.{tree});
            try fs.syncDirectory(io, store.dir.borrow().*, ".");
        }
        return .{ .tree = tree };
    }

    /// Materialize a snapshot using checkout's path checks and overwrite
    /// policy. Tree attributes apply even in an empty destination; callers
    /// may supply core settings and filter drivers through `checkout.rules`.
    /// Its `ignore` is not read: a file in the way is refused whether or not
    /// it is ignored.
    pub fn restore(store: *Store, io: Io, snapshot: Snapshot, wt: Io.Dir, options: RestoreOptions) Self.Error!worktree.CheckoutOutcome {
        if (snapshot.tree.kind != store.db.objectFormat()) return error.ObjectFormatMismatch;
        if (options.from) |before| if (before.tree.kind != store.db.objectFormat()) return error.ObjectFormatMismatch;
        var staged: index.Index = .initEmpty(store.gpa, store.db.objectFormat());
        defer staged.deinit();
        if (options.from) |before| _ = try worktree.resetIndex(store.gpa, io, .{ .index = &staged, .db = &store.db, .tree = before.tree, .patterns = null });
        var attrs = try attributes_mod.Attrs.init(store.gpa, .{ .case_fold = options.checkout.rules.ignore_case });
        defer attrs.deinit();
        var checkout = options.checkout;
        if (store.durability == .durable) checkout.durability = .durable;
        checkout.rules.ignore = null;
        if (checkout.rules.attrs == null) checkout.rules.attrs = &attrs;
        // The index was made here, and stages nothing that could be lost.
        const mode: worktree.CheckoutMode = if (options.force) .force else .replace_staged;
        return worktree.checkout(store.gpa, io, wt, .{ .index = &staged, .db = &store.db, .tree = snapshot.tree, .mode = mode }, checkout);
    }

    /// Compare snapshot trees; null names an empty tree. The returned
    /// changes belong to the caller and use the ordinary diff API.
    pub fn diff(store: *Store, io: Io, before: ?Snapshot, after: ?Snapshot, options: diff_mod.TreeOptions) Self.Error!diff_mod.Changes {
        if (before) |s| if (s.tree.kind != store.db.objectFormat()) return error.ObjectFormatMismatch;
        if (after) |s| if (s.tree.kind != store.db.objectFormat()) return error.ObjectFormatMismatch;
        return diff_mod.tree(store.gpa, io, &store.db, .{ .old = if (before) |s| s.tree else null, .new = if (after) |s| s.tree else null }, options);
    }
};

/// One tree's closure being taken into a store. The source is a reader for
/// this alone. Attaching it to the store's database would let a live restore
/// prefer a source pack over the store's own loose copy.
const Adoption = struct {
    store: *Store,
    io: Io,
    source: ?*odb.Odb,
    /// Objects copied as loose files. At `NewBlobs.unpack_limit` the rest go
    /// into `filling`.
    loose: usize = 0,
    filling: ?odb.Odb.OpenPack = null,
    /// What `filling` holds, which the store cannot read before `finish`.
    held: std.AutoHashMapUnmanaged(hash.Oid, object.Type) = .empty,

    /// Without `finish`, the pack is given up, and what the store counted
    /// complete by it.
    fn deinit(a: *Adoption) void {
        if (a.filling) |open| {
            a.store.db.abortPack(a.io, open);
            a.store.complete.clearRetainingCapacity();
        }
        a.held.deinit(a.store.gpa);
    }

    fn finish(a: *Adoption) Error!void {
        const open = a.filling orelse return;
        errdefer a.store.complete.clearRetainingCapacity();
        // Closing it releases it whether it succeeds or not.
        a.filling = null;
        _ = try a.store.db.finishPack(a.io, open);
    }

    // A tree being present is not a certificate for its descendants: writeTree
    // can have just written it while its unchanged children remain borrowed.
    // Only a completed walk may put a tree in the shortcut cache.
    fn takeTree(a: *Adoption, oid: hash.Oid, depth: u32) Error!void {
        const store = a.store;
        if (store.complete.contains(oid)) return;
        // The source's setting rules what is taken from it.
        if (depth > (a.source orelse &store.db).maxTreeDepth()) return error.TreeTooDeep;
        // One in the pack was walked when it was put there.
        if (try a.holds(oid, .tree)) return;
        const present = try store.db.existsOwn(a.io, oid);
        const from: *odb.Odb = if (present) &store.db else a.source orelse return error.ObjectNotFound;
        const found = try from.read(a.io, oid);
        defer from.allocator().free(found.bytes);
        if (found.type != .tree) return error.UnexpectedObjectType;
        if (!present) try a.put(oid, .tree, found.bytes);
        var entries = object.Tree.parse(store.db.objectFormat(), found.bytes).iterate();
        while (try entries.next()) |entry| switch (entry.mode) {
            .tree => try a.takeTree(entry.oid, depth + 1),
            .gitlink => {},
            .file, .exec, .symlink => try a.takeBlob(entry.oid),
        };
        // A cache must not turn the caller's retained history into an
        // unbounded amount of live memory. Missing entries only cost a walk.
        if (store.complete.count() < 4096) try store.complete.put(store.gpa, oid, {});
    }

    fn takeBlob(a: *Adoption, oid: hash.Oid) Error!void {
        const db = &a.store.db;
        if (try a.holds(oid, .blob)) return;
        if (try db.existsOwn(a.io, oid)) {
            if ((try db.readHeader(a.io, oid)).type != .blob) return error.UnexpectedObjectType;
            return;
        }
        const source = a.source orelse return error.ObjectNotFound;
        switch (try source.readOrStream(a.io, oid, source.packOptions().big_file_bytes.raw())) {
            .whole => |found| {
                defer source.allocator().free(found.bytes);
                if (found.type != .blob) return error.UnexpectedObjectType;
                try a.put(oid, .blob, found.bytes);
            },
            .stream => |from| {
                defer from.close(a.io);
                if (from.type != .blob) return error.UnexpectedObjectType;
                const open = try a.pack();
                _ = db.writeIntoFrom(a.io, open, from.reader(), .{ .type = .blob, .size = from.size, .expect = oid }) catch |err| return switch (err) {
                    error.ReadFailed => from.err() orelse error.ReadFailed,
                    else => |e| e,
                };
                try a.held.put(a.store.gpa, oid, .blob);
            },
        }
    }

    /// Whether the pack holds `oid`, which is then to be an `expected`.
    fn holds(a: *const Adoption, oid: hash.Oid, expected: object.Type) error{UnexpectedObjectType}!bool {
        const held = a.held.get(oid) orelse return false;
        return if (held == expected) true else error.UnexpectedObjectType;
    }

    fn put(a: *Adoption, oid: hash.Oid, t: object.Type, bytes: []const u8) Error!void {
        const db = &a.store.db;
        if (a.filling == null and a.loose < worktree.NewBlobs.unpack_limit) {
            if (!(try db.write(a.io, t, bytes)).eql(oid)) return error.ObjectNameMismatch;
            a.loose += 1;
            return;
        }
        const open = try a.pack();
        if (!(try db.writeInto(a.io, open, t, bytes)).eql(oid)) return error.ObjectNameMismatch;
        try a.held.put(a.store.gpa, oid, t);
    }

    fn pack(a: *Adoption) Error!odb.Odb.OpenPack {
        if (a.filling) |open| return open;
        const open = try a.store.db.beginPack(a.io, .{ .delta = .none });
        a.filling = open;
        return open;
    }
};
