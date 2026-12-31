//! The objects nothing in the repository reaches, as `git fsck` lists them:
//! what a dropped branch, an amended commit or an unstaged file left behind,
//! and where to look for work that was lost.

const Self = @This();
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const hash = @import("../hash/hash.zig");
const Oid = hash.Oid;
const odb_mod = @import("../odb/odb.zig");
const object = @import("../object/object.zig");
const repo_mod = @import("../repo/repo.zig");
const rev_walk = @import("../walk/walk.zig");
const reach = @import("reach.zig");

/// Errors from `unreached`.
pub const Error = reach.Error;

pub const Options = struct {
    /// Start from these alone, as `git fsck <object>...` does, and not from
    /// what the repository names.
    from: ?[]const Oid = null,
    /// Whether an object a reflog entry names is reached: `--no-reflogs`
    /// when not, which finds what was lost from a branch lately.
    reflogs: bool = true,
};

/// What `unreached` found.
pub const Unreached = struct {
    pub const Error = Self.Error;

    gpa: Allocator,
    /// The objects nothing reaches, by name: `git fsck --unreachable`.
    objects: []const Object,
    /// The objects reached that are missing or cannot be read, by name. What
    /// they reach is not known, and may be among `objects`; so may what a
    /// damaged one of `objects` names, and be `dangling`.
    broken: []const Broken,

    pub const Object = struct {
        oid: Oid,
        /// `null` for one that cannot be read; `odb.Odb.verify` says why.
        type: ?object.Type,
        /// No other object names it: `git fsck`'s "dangling", the tip of what
        /// was lost.
        dangling: bool,
    };

    pub const Broken = struct {
        oid: Oid,
        /// `error.ObjectNotFound` for a missing one.
        err: odb_mod.Error,
    };

    pub fn deinit(u: *Unreached) void {
        u.gpa.free(u.objects);
        u.gpa.free(u.broken);
        u.* = undefined;
    }
};

/// Every object of the database, alternates' included, that no ref, no
/// worktree's `HEAD` or index and no reflog reaches: `git fsck
/// --unreachable`, whose dangling ones are those `git fsck` lists. The
/// repository is only read, and in a partial clone no missing object is
/// asked for.
///
/// Two answers differ from git's. A missing or damaged object does not end
/// the list. And in a partial clone what a promised object reaches is reached,
/// where `git fsck --unreachable`, which looks no further than one, lists it.
pub fn unreached(gpa: Allocator, io: Io, repo: *repo_mod.Repository, options: Options) Self.Error!Unreached {
    const db = repo.objectDatabase();
    // As stored, whatever replaces an object, and with nothing fetched.
    const followed = db.pauseReplacements();
    defer db.resumeReplacements(followed);
    const lazy = db.lazy;
    db.lazy = null;
    defer db.lazy = lazy;

    var arena_instance: std.heap.ArenaAllocator = .init(gpa);
    defer arena_instance.deinit();
    const arena = arena_instance.allocator();
    // The names before the objects, as git takes them: what a writer adds
    // meanwhile is not called lost.
    const starts: reach.Starts = if (options.from) |from|
        .{ .roots = from, .blobs = &.{} }
    else
        try reach.collectStarts(gpa, arena, io, repo, .{ .rebase_state = false, .reflogs = options.reflogs });
    const promised = try reach.promisedObjects(gpa, arena, io, repo);
    try db.refresh(io);
    var walk: Walk = .{ .gpa = gpa, .io = io, .db = db, .all = try db.listObjects(io) };
    defer walk.deinit();

    var reached: Oid.Set = .empty;
    defer reached.deinit(gpa);
    var broken: std.ArrayList(Unreached.Broken) = .empty;
    errdefer broken.deinit(gpa);
    for (starts.blobs) |blob| try walk.links.append(gpa, .{ .oid = blob.oid, .blob = true });
    for (starts.roots) |oid| try walk.links.append(gpa, .{ .oid = oid });
    while (walk.links.pop()) |link| {
        if ((try reached.getOrPut(gpa, link.oid)).found_existing) continue;
        // One written since the list was made is there all the same.
        if (!walk.all.contains(link.oid) and !try db.exists(io, link.oid)) {
            if (promised) |*set| if (set.contains(link.oid)) continue;
            try broken.append(gpa, .{ .oid = link.oid, .err = error.ObjectNotFound });
            continue;
        }
        if (link.blob) continue;
        if (walk.follow(link.oid)) |_| {} else |err| {
            if (!isOfTheObject(err)) return err;
            try broken.append(gpa, .{ .oid = link.oid, .err = err });
        }
    }

    var objects: std.ArrayList(Unreached.Object) = .empty;
    errdefer objects.deinit(gpa);
    var used: Oid.Set = .empty;
    defer used.deinit(gpa);
    var names = walk.all.keyIterator();
    while (names.next()) |oid| {
        if (reached.contains(oid.*)) continue;
        const found: ?object.Type = walk.follow(oid.*) catch |err| if (isOfTheObject(err)) null else return err;
        while (walk.links.pop()) |link| try used.put(gpa, link.oid, {});
        try objects.append(gpa, .{ .oid = oid.*, .type = found, .dangling = false });
    }
    for (objects.items) |*one| one.dangling = !used.contains(one.oid);
    // Unique: each list has an object once.
    std.mem.sortUnstable(Unreached.Object, objects.items, {}, byName(Unreached.Object));
    std.mem.sortUnstable(Unreached.Broken, broken.items, {}, byName(Unreached.Broken));
    const listed = try objects.toOwnedSlice(gpa);
    errdefer gpa.free(listed);
    return .{ .gpa = gpa, .objects = listed, .broken = try broken.toOwnedSlice(gpa) };
}

fn byName(comptime T: type) fn (void, T, T) bool {
    return struct {
        fn before(_: void, a: T, b: T) bool {
            return a.oid.order(b.oid) == .lt;
        }
    }.before;
}

/// Whether `err` says something of the object that was read; otherwise it is
/// the machine's or the caller's, and says nothing of it.
fn isOfTheObject(err: odb_mod.Error) bool {
    return switch (err) {
        error.OutOfMemory, error.Canceled, error.ProcessFdQuotaExceeded, error.SystemFdQuotaExceeded, error.SystemResources => false,
        else => true,
    };
}

const Walk = struct {
    gpa: Allocator,
    io: Io,
    db: *odb_mod.Odb,
    /// Every object there is.
    all: Oid.Set,
    bytes: std.ArrayList(u8) = .empty,
    /// What the objects read name, until it is taken.
    links: std.ArrayList(Link) = .empty,

    /// `blob` where what names it says that it is one, so that it need not
    /// be read.
    const Link = struct { oid: Oid, blob: bool = false };

    fn deinit(w: *Walk) void {
        w.all.deinit(w.db.allocator());
        w.bytes.deinit(w.db.allocator());
        w.links.deinit(w.gpa);
        w.* = undefined;
    }

    /// Add what `oid` names to `links`, all of it or on an error none, and
    /// return its type.
    fn follow(w: *Walk, oid: Oid) odb_mod.Error!object.Type {
        try w.io.checkCancel();
        const had = w.links.items.len;
        errdefer w.links.shrinkRetainingCapacity(had);
        const header = try w.db.readHeader(w.io, oid);
        if (header.type == .blob) return .blob;
        const found = try w.db.readInto(w.io, oid, &w.bytes);
        const kind = w.db.objectFormat();
        switch (found.type) {
            .blob => {},
            .commit => {
                var commit = try object.Commit.parse(w.gpa, kind, found.bytes);
                defer commit.deinit();
                try w.links.append(w.gpa, .{ .oid = commit.tree });
                for (rev_walk.parentsOf(w.db, oid, commit.parents)) |parent| try w.links.append(w.gpa, .{ .oid = parent });
            },
            .tag => {
                var tag = try object.Tag.parse(w.gpa, kind, found.bytes);
                defer tag.deinit();
                try w.links.append(w.gpa, .{ .oid = tag.target });
            },
            .tree => {
                var entries = object.Tree.parse(kind, found.bytes).iterate();
                while (try entries.next()) |entry| switch (entry.mode) {
                    // A submodule's commit is in its own repository.
                    .gitlink => {},
                    .tree => try w.links.append(w.gpa, .{ .oid = entry.oid }),
                    else => try w.links.append(w.gpa, .{ .oid = entry.oid, .blob = true }),
                };
            },
        }
        return found.type;
    }
};
