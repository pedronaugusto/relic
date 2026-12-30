//! Loose refs and `packed-refs`, with transactions.
//!
//! A transaction takes every `<ref>.lock` in its prepare step and rolls back
//! completely if any one of them is held. Once `commit` starts, loose refs
//! are installed with separate renames and reflogs with separate appends, as
//! they are in git: an I/O error can leave a committed prefix and the caller
//! must reread the refs before deciding what happened.
//!
//! A repository whose refs are a reftable stack is read and written through
//! the same `Store` and `Transaction`; `format` says which, and
//! `reftable_stack` is the other side. There a transaction is one table added
//! under one lock, so its commit is all or nothing.

const ErrorNamespace = @This();
// The modules relic's API puts under this one, as `relic.refs.<name>`.
const reftable = @import("reftable/table.zig");
/// What a ref may be named, and the names git treats apart.
const names = @import("../names.zig").ref;
const builtin = @import("builtin");
const stack_engine = @import("reftable/stack/transaction.zig");

const std = @import("std");
const expect = @import("shakedown").expect;
const aegis = @import("aegis");
const ctype = @import("../text.zig").ctype;
const glob = @import("../text.zig").glob;
const shakedown = @import("shakedown");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const hash = @import("../hash/hash.zig");
const object = @import("../object/object.zig");
const fs = @import("../fs/fs.zig");
const hooks = @import("../hooks.zig");
const testgit = @import("../testing/git.zig");
const testing_io = @import("../testing/io.zig");

const Oid = hash.Oid;
const Kind = hash.Kind;
const state_mod = @import("state.zig");
const input = @import("input.zig");
const undo = @import("undo.zig");
const durability = @import("durability.zig");
/// How a store's locks behave: see `state.Locks`.
pub const Locks = state_mod.Locks;
const packed_cache = @import("packed.zig");
const value_mod = @import("value.zig");
// The files backend's logs, private to this namespace: every log is read
// and written through `Store`, which knows where the format keeps it.
const reflog = @import("reflog.zig");

/// The header `packed-refs` carries, with the space before the newline that
/// is in git's source and in no document.
pub const packed_header = @import("value.zig").packed_header;

/// How deep a chain of symbolic refs may go. git's own cap.
pub const max_symbolic_depth = @import("value.zig").max_symbolic_depth;

/// Errors from reading refs.
pub const ReadError = @import("value.zig").ReadError;

/// Errors from a transaction.
pub const TransactionError = @import("value.zig").TransactionError;

/// Where a repository's refs are kept.
pub const Format = @import("value.zig").Format;

/// What a store asks of the objects its refs name: what an annotated tag
/// peels to, whether one is there, and that those written are durable
/// before a ref names one. A repository's own store has one.
pub const Peeler = @import("value.zig").Peeler;

/// What a ref points at.
pub const Ref = @import("value.zig").Ref;

/// A ref with its name, as `list` hands them back.
pub const Named = @import("value.zig").Named;

/// What a listing found that is not a ref git would read.
pub const Broken = @import("value.zig").Broken;

/// A fully resolved ref: the name it ended at and the object it points to.
pub const Resolved = @import("value.zig").Resolved;

/// What an edit requires the ref's current value to be.
pub const Expected = @import("value.zig").Expected;
const order = @import("../text.zig").order;
const sorting = @import("../sorting.zig");

/// Why a transaction that allows failure refused one of its edits.
pub const Rejection = value_mod.Rejection;

/// An edit a transaction that allows failure refused.
pub const Rejected = value_mod.Rejected;

/// A ref's log, oldest first, as `Store.readLog` returns it.
pub const Log = reflog.Log;

/// One entry of a log.
pub const LogEntry = reflog.Entry;

/// When a ref update writes a log entry: `core.logAllRefUpdates`.
pub const LogPolicy = reflog.Policy;

/// Errors from reading a log, beyond those of reading a ref.
pub const LogReadError = reflog.ReadError;

/// One folder `Store.watchScopes` names.
pub const WatchScope = struct {
    /// The per-worktree directory or the shared one, as the store was
    /// opened with them (`Store.gitDir`, `Store.commonDir`).
    dir: enum { git, common },
    /// The folder below it, `/`-separated; `""` the directory itself.
    sub_path: []const u8,
    /// Everything below the folder, at any depth; otherwise only the
    /// entries directly in it.
    recursive: bool = false,
    /// When not empty, the only entries directly in the folder whose
    /// change matters; otherwise every one.
    names: []const []const u8 = &.{},
};

/// The folders `Store.watchScopes` names, at most four.
pub const WatchScopes = struct {
    buffer: [4]WatchScope = undefined,
    len: usize = 0,

    pub fn slice(scopes: *const WatchScopes) []const WatchScope {
        return scopes.buffer[0..scopes.len];
    }

    fn add(scopes: *WatchScopes, scope: WatchScope) void {
        scopes.buffer[scopes.len] = scope;
        scopes.len += 1;
    }
};

/// Loose refs and `packed-refs` behind one reader.
///
/// `git_dir` is the per-worktree directory and `common_dir` the shared one;
/// they are the same in a repository with no linked worktrees. `HEAD`,
/// `refs/bisect`, `refs/worktree` and `refs/rewritten` are per-worktree and
/// everything else is shared, which is the fixed list git uses.
///
/// Over reftable, the `Io` a call is given may be kept with the tables it
/// reads, which are closed through it at a later read or at `deinit`: it
/// outlives the store.
pub const Store = struct {
    pub const Error = ErrorNamespace.Error;

    /// Private: the store's format, directories and caches.
    state: *state_mod.State,
    /// Open over an already-opened pair of directories, which the store borrows.
    /// The returned owner must be released with `deinit`.
    pub fn init(gpa: Allocator, kind: Kind, git_dir: Io.Dir, common_dir: Io.Dir, options: Options) Allocator.Error!Store {
        const state = try state_mod.create(gpa, kind, options.format, options.reftable, git_dir, common_dir);
        state.shared = options.shared;
        state.fsync = options.fsync;
        state.options.fsync = options.fsync;
        state.locks = options.locks;
        state.precompose = options.precompose_unicode;
        state.symlink_refs = options.prefer_symlink_refs;
        state.objects = options.objects;
        return .{ .state = state };
    }

    pub const Options = struct {
        format: Format = .files,
        reftable: stack_engine.Options = .{},
        /// What `core.sharedRepository` asks of the permissions of the
        /// refs, logs and directories written.
        shared: fs.Shared = .umask,
        /// `core.fsync`: which writes are synced; refs, `packed-refs`, logs
        /// and reftable tables are its `reference`.
        fsync: fs.Fsync = .default,
        /// How the store's locks wait and say who holds them.
        locks: Locks = .{},
        /// `core.precomposeUnicode`, acted on on macOS: a loose ref whose
        /// file name is spelled decomposed is listed under its composed
        /// name, as git's `readdir` gives it.
        precompose_unicode: bool = false,
        /// `core.preferSymlinkRefs`, which git 2.55 keeps for the files
        /// format and means to remove: a symbolic ref is written as a
        /// symbolic link to its target's name, where the platform makes one
        /// (not Windows), and read as one either way.
        prefer_symlink_refs: bool = false,
        /// The objects the refs name, which every transaction peels a tag
        /// through and makes durable before a ref names one. It outlives the
        /// store. `null` records a tag alone and syncs no object.
        objects: ?*Peeler = null,
    };

    /// Choose the backend and its cache once, before the store is published.
    /// Changing the backend or object format requires opening another store.
    /// What `core.sharedRepository` asks of what this store writes.
    pub fn sharedPermissions(store: *const Store) fs.Shared {
        return store.state.shared;
    }

    /// The directories `init` was lent, lent on: their owner is the caller
    /// of `init`.
    pub fn gitDir(store: *const Store) Io.Dir {
        return store.state.git_dir.get();
    }
    pub fn commonDir(store: *const Store) Io.Dir {
        return store.state.common_dir.get();
    }

    pub fn objectFormat(store: *const Store) Kind {
        return store.state.kind;
    }

    pub fn refFormat(store: *const Store) Format {
        return store.state.format;
    }

    /// The current write policy, returned by value.
    pub fn reftableOptions(store: *const Store) stack_engine.Options {
        return store.state.options;
    }

    /// Replace write policy without changing the backend, hash or read cache.
    /// The permissions and syncs it carries are the store's, which
    /// `configureWrites` sets.
    pub fn configureReftable(store: *Store, options: stack_engine.Options) void {
        const data = store.state;
        data.options = options;
        data.options.shared = data.shared;
        data.options.fsync = data.fsync;
    }

    /// How a reference this store writes is synced.
    pub fn referenceSync(store: *const Store) fs.Sync {
        return store.state.fsync.sync(.reference);
    }

    /// Change the permissions and syncs of what this store writes, as a
    /// refreshed configuration's `core.sharedRepository` and `core.fsync` say.
    pub fn configureWrites(store: *Store, shared: fs.Shared, fsync: fs.Fsync) void {
        const data = store.state;
        data.shared = shared;
        data.fsync = fsync;
        data.options.shared = shared;
        data.options.fsync = fsync;
    }

    /// Take `locks` for every lock from here on, as a refreshed
    /// configuration says.
    pub fn configureLocks(store: *Store, wanted: Locks) void {
        store.state.locks = wanted;
        store.state.options.pid_file = wanted.pid_file;
    }

    /// How the store's locks behave (`configureLocks`).
    pub fn locks(store: *const Store) Locks {
        return store.state.locks;
    }

    /// Read the names of loose refs composed or not, as a newly published
    /// `core.precomposeUnicode` says.
    pub fn configureNames(store: *Store, precompose_unicode: bool) void {
        store.state.precompose = precompose_unicode;
    }

    /// Write symbolic refs as symbolic links from here on, or not, as a
    /// refreshed configuration's `core.preferSymlinkRefs` says.
    pub fn configureSymlinkRefs(store: *Store, prefer: bool) void {
        store.state.symlink_refs = prefer;
    }

    /// Whether loose ref names are read composed (`configureNames`).
    pub fn precomposeUnicode(store: *const Store) bool {
        return store.state.precompose;
    }

    /// Release the backend and every cached stack together.
    /// A store over another worktree of this repository, with this one's
    /// options: `git_dir` is that worktree's administrative directory,
    /// `worktrees/<id>`, or the common directory for the main worktree.
    /// It writes that worktree's own refs and logs, which this store
    /// refuses. The directory is borrowed; release with `deinit`, before
    /// this store.
    pub fn sibling(store: *const Store, git_dir: Io.Dir) Allocator.Error!Store {
        const d = store.state;
        const made = try Store.init(d.gpa, d.kind, git_dir, d.common_dir.get(), .{
            .format = d.format,
            .reftable = d.options,
            .shared = d.shared,
            .fsync = d.fsync,
            .locks = d.locks,
            .precompose_unicode = d.precompose,
            .prefer_symlink_refs = d.symlink_refs,
            .objects = d.objects,
        });
        made.state.debt = d.debt;
        return made;
    }

    pub fn deinit(store: *Store) void {
        state_mod.destroy(store.state.gpa, store.state);
        store.* = undefined;
    }

    /// Where on the disk a change to `HEAD` or to a ref under `refs/`
    /// lands, for a caller that watches the folders rather than reading
    /// every ref again: the loose files and `packed-refs`, or each reftable
    /// stack. In a linked worktree that is both directories — its own
    /// `HEAD` and per-worktree refs, and the branches and `packed-refs` it
    /// shares. Pseudo-refs other than `HEAD`, such as `FETCH_HEAD`, are not
    /// covered. A folder in the list need not exist yet.
    pub fn watchScopes(store: *const Store) WatchScopes {
        const linked = store.gitDir().handle != store.commonDir().handle;
        var scopes: WatchScopes = .{};
        if (store.refFormat() == .reftable) {
            // every ref is in a stack, `HEAD` too: the shared stack, and a
            // linked worktree's own for its `HEAD` and per-worktree refs
            scopes.add(.{ .dir = .common, .sub_path = "reftable" });
            if (linked) scopes.add(.{ .dir = .git, .sub_path = "reftable" });
            return scopes;
        }
        if (linked) {
            scopes.add(.{ .dir = .git, .sub_path = "", .names = &.{"HEAD"} });
            scopes.add(.{ .dir = .git, .sub_path = "refs", .recursive = true });
            scopes.add(.{ .dir = .common, .sub_path = "", .names = &.{"packed-refs"} });
        } else {
            scopes.add(.{ .dir = .git, .sub_path = "", .names = &.{ "HEAD", "packed-refs" } });
        }
        scopes.add(.{ .dir = .common, .sub_path = "refs", .recursive = true });
        return scopes;
    }

    /// Which directory a ref lives in: the worktree's own for a name each
    /// worktree keeps for itself (`names.isCurrentWorktree`: `HEAD`, the
    /// root refs, `refs/bisect/`, `refs/worktree/`, `refs/rewritten/`), the
    /// shared one otherwise. Private to the store: a caller reads and
    /// writes refs and their logs through it, never the files.
    fn dirFor(store: *const Store, name: []const u8) Io.Dir {
        if (names.isCurrentWorktree(name)) return store.gitDir();
        return store.commonDir();
    }

    /// Read one ref, loose first and then `packed-refs`, or `null`.
    ///
    /// A symbolic ref comes back as `.symbolic` without being followed; use
    /// `resolve` for the object. The returned name, when symbolic, is the
    /// caller's.
    pub fn read(store: *const Store, gpa: Allocator, io: Io, name: []const u8) ReadError!?Ref {
        const found = (try store.readFrom(gpa, io, name)) orelse return null;
        return found.value;
    }

    /// A ref's value, and whether it came from `packed-refs`.
    const Found = struct { value: Ref, from_packed: bool };

    /// `read`, saying whether the value came from `packed-refs`.
    fn readFrom(store: *const Store, gpa: Allocator, io: Io, name: []const u8) ReadError!?Found {
        const ref = names.checked(name, .ref) catch return error.InvalidRefName;
        return store.readUnchecked(gpa, io, ref);
    }

    /// A ref's own value, symbolic or not, where a symbolic one can be:
    /// the loose file, or the reftable stack.
    fn readOwnValue(store: *const Store, gpa: Allocator, io: Io, name: names.Checked) ReadError!?Ref {
        if (store.refFormat() == .reftable) {
            const found = (try store.readUnchecked(gpa, io, name)) orelse return null;
            return found.value;
        }
        return store.readLoose(gpa, io, name);
    }

    fn readLoose(store: *const Store, gpa: Allocator, io: Io, name: names.Checked) ReadError!?Ref {
        return store.readLooseAt(gpa, io, store.dirFor(name.bytes), name);
    }

    /// The loose ref at `path` under `dir`, or `null`.
    fn readLooseAt(store: *const Store, gpa: Allocator, io: Io, dir: Io.Dir, ref: names.Checked) ReadError!?Ref {
        const path = ref.bytes;
        // A ref is an object name or `ref: <name>`, and git reads no more of
        // the file than that: `FETCH_HEAD` and a merge's `MERGE_HEAD` carry
        // further lines, of any length, after the first object name. One
        // byte past the limit says whether a symbolic ref was cut short.
        var buffer: [max_loose_ref + 1]u8 = undefined;
        // git's `files_read_raw_ref`: a symbolic link naming a ref is that
        // symbolic ref, as `core.preferSymlinkRefs` writes one; one that
        // names anything else is followed.
        if (builtin.target.os.tag != .wasi) if (input.link(io, dir, path, &buffer)) |len| {
            const target = buffer[0..len];
            if (std.mem.startsWith(u8, target, "refs/") and names.checkFormat(target, .{})) return .{ .symbolic = try gpa.dupe(u8, target) };
        } else |err| switch (err) {
            // A file that is no link is read as one below.
            error.Canceled => return error.Canceled,
            else => {},
        };
        const bytes = input.into(io, dir, path, &buffer) catch |err| switch (err) {
            error.FileNotFound, error.NotDir, error.IsDir => return null,
            else => |e| return e,
        };
        const value = try parseLoose(gpa, store.objectFormat(), bytes);
        return value;
    }

    /// git's `parse_loose_ref_contents`: `ref:` and a name, or an object
    /// name followed by whitespace or nothing.
    fn parseLoose(gpa: Allocator, kind: Kind, bytes: []const u8) ReadError!Ref {
        if (std.mem.startsWith(u8, bytes, "ref:")) {
            if (bytes.len > max_loose_ref) return error.MalformedRef;
            const target = std.mem.trim(u8, bytes[4..], " \t\r\n");
            if (target.len == 0) return error.MalformedRef;
            return .{ .symbolic = try gpa.dupe(u8, target) };
        }
        const hex_len = kind.hexLen();
        if (bytes.len < hex_len) return error.MalformedRef;
        if (bytes.len > hex_len and !ctype.isSpace(bytes[hex_len])) return error.MalformedRef;
        const oid = Oid.parse(kind, bytes[0..hex_len]) catch return error.MalformedRef;
        return .{ .direct = oid };
    }

    /// The first ref of `names.rev_parse_rules` that `name` names, followed
    /// to an object: git's `repo_dwim_ref` without its branch substitution
    /// and ambiguity count, which are the revision parser's.
    pub fn resolveShort(store: *const Store, gpa: Allocator, io: Io, name: []const u8) ReadError!?Resolved {
        for (names.rev_parse_rules) |rule| {
            const full = try names.expandRule(gpa, rule, name);
            defer gpa.free(full);
            if (try store.resolve(gpa, io, full)) |found| return found;
        }
        return null;
    }

    /// Follow a ref until it points at an object.
    ///
    /// Returns `null` when the chain ends at a name that does not exist,
    /// which is what an unborn branch looks like: `HEAD` is
    /// `ref: refs/heads/main` and `refs/heads/main` is not there.
    pub fn resolve(store: *const Store, gpa: Allocator, io: Io, name: []const u8) ReadError!?Resolved {
        var current: []const u8 = try gpa.dupe(u8, name);
        errdefer gpa.free(current);
        var depth: u8 = 0;
        while (true) : (depth += 1) {
            // `current` is freed on the way out, as on any error.
            if (depth > max_symbolic_depth) return error.SymbolicRefLoop;
            const found = (try store.readFrom(gpa, io, current)) orelse {
                gpa.free(current);
                return null;
            };
            switch (found.value) {
                .direct => |oid| return .{ .name = current, .oid = oid, .from_packed = found.from_packed },
                .symbolic => |target| {
                    gpa.free(current);
                    current = target;
                },
            }
        }
    }

    /// `resolve`, with `null` too for a ref that is broken: a file on the
    /// way that holds no ref, a chain that goes round, or one to a name no
    /// ref has or the file system cannot hold. git leaves such a ref out of
    /// what it lists and decorates. A ref that could not be read is an
    /// error still.
    pub fn resolveUnbroken(store: *const Store, gpa: Allocator, io: Io, name: []const u8) ReadError!?Resolved {
        return store.resolve(gpa, io, name) catch |err| switch (err) {
            error.MalformedRef, error.SymbolicRefLoop, error.InvalidRefName, error.NameTooLong, error.BadPathName => null,
            else => |e| return e,
        };
    }

    /// The object `name` resolves to, or `null` when the chain ends at a
    /// name that is not there: git's `refs_read_ref`.
    pub fn readOid(store: *const Store, gpa: Allocator, io: Io, name: []const u8) ReadError!?Oid {
        const resolved = (try store.resolve(gpa, io, name)) orelse return null;
        gpa.free(resolved.name);
        return resolved.oid;
    }

    /// What `HEAD` points at, resolved.
    pub fn head(store: *const Store, gpa: Allocator, io: Io) ReadError!?Resolved {
        return store.resolve(gpa, io, "HEAD");
    }

    /// The branch `HEAD` is on, without `refs/heads/`, or `null` when `HEAD`
    /// is detached. The result is the caller's.
    pub fn currentBranch(store: *const Store, gpa: Allocator, io: Io) ReadError!?[]u8 {
        const found = (if (store.refFormat() == .reftable)
            try store.read(gpa, io, "HEAD")
        else
            try store.readLoose(gpa, io, names.head)) orelse return null;
        switch (found) {
            .direct => return null,
            .symbolic => |target| {
                defer gpa.free(target);
                if (!std.mem.startsWith(u8, target, "refs/heads/")) return null;
                return try gpa.dupe(u8, target["refs/heads/".len..]);
            },
        }
    }

    /// A list of refs, loose entries shadowing packed ones.
    pub const Listing = value_mod.Listing;

    /// Every ref whose name begins with `prefix`, sorted by name.
    ///
    /// A loose ref shadows a packed one of the same name, which is what git
    /// does and what makes a `pack-refs` that has not yet removed the loose
    /// file harmless. What is found and is no ref git would read -- a name
    /// no ref may have, a file that holds no ref -- is in `broken`, as git's
    /// listing marks it `REF_ISBROKEN`, and shadows a packed ref of its
    /// name just the same.
    pub fn list(store: *const Store, gpa: Allocator, io: Io, prefix: []const u8) ReadError!Listing {
        if (store.refFormat() == .reftable) return stack_engine.list(gpa, io, store, prefix);
        var arena_instance: std.heap.ArenaAllocator = .init(gpa);
        errdefer arena_instance.deinit();
        const arena = arena_instance.allocator();

        var entries: std.ArrayList(Named) = .empty;
        var broken: std.ArrayList(Broken) = .empty;

        // The loose refs first: a pack puts a ref in `packed-refs` before it
        // removes the ref's file, so one that is in neither for the length
        // of this call was never there.
        try store.walkLoose(arena, io, &entries, &broken, prefix);

        {
            var held = try store.acquirePacked(io);
            defer held.release(io);
            const packed_listing = held.listing;
            // Sorted, so the names under `prefix` are one run.
            const from = std.sort.lowerBound(PackedEntry, packed_listing.entries, prefix, orderPrefix);
            for (packed_listing.entries[from..]) |entry| {
                if (!std.mem.startsWith(u8, entry.name, prefix)) break;
                if (entry.broken) {
                    try broken.append(arena, .{ .name = try arena.dupe(u8, entry.name), .why = badName(entry.name) });
                    continue;
                }
                try entries.append(arena, .{
                    .name = try arena.dupe(u8, entry.name),
                    .target = .{ .direct = entry.oid },
                    .peeled = entry.peeled,
                    .loose = false,
                });
            }
        }

        try sorting.stable(Named, gpa, entries.items, {}, lessThanNamed);
        try sorting.stable(Broken, gpa, broken.items, {}, lessThanBroken);
        // A loose entry shadows the packed one beside it, and a broken one
        // shadows either.
        var deduped: std.ArrayList(Named) = .empty;
        var at_broken: usize = 0;
        for (entries.items) |entry| {
            while (at_broken < broken.items.len and std.mem.order(u8, broken.items[at_broken].name, entry.name) == .lt) at_broken += 1;
            if (at_broken < broken.items.len and std.mem.eql(u8, broken.items[at_broken].name, entry.name)) continue;
            if (deduped.items.len != 0) {
                const last = &deduped.items[deduped.items.len - 1];
                if (std.mem.eql(u8, last.name, entry.name)) {
                    if (entry.loose) last.* = entry;
                    continue;
                }
            }
            try deduped.append(arena, entry);
        }
        // A packed entry under a bad name and a loose file of that name are
        // one broken ref.
        var kept: usize = 0;
        for (broken.items) |item| {
            if (kept != 0 and std.mem.eql(u8, broken.items[kept - 1].name, item.name)) continue;
            broken.items[kept] = item;
            kept += 1;
        }

        return .{
            .gpa = gpa,
            .arena = arena_instance.state,
            .entries = deduped.items,
            .broken = broken.items[0..kept],
        };
    }

    fn orderPrefix(prefix: []const u8, entry: PackedEntry) std.math.Order {
        return std.mem.order(u8, prefix, entry.name);
    }

    fn lessThanNamed(_: void, a: Named, b: Named) bool {
        const by_name = std.mem.order(u8, a.name, b.name);
        if (by_name != .eq) return by_name == .lt;
        // A loose entry sorts after the packed one of the same name so the
        // deduplication above keeps the loose one.
        return !a.loose and b.loose;
    }

    /// The loose refs under `refs/`. In a linked worktree that is the
    /// shared directory's, less the per-worktree refs there, which are the
    /// main worktree's, and this worktree's own per-worktree refs from its
    /// directory: where git's files backend finds each.
    fn walkLoose(
        store: *const Store,
        arena: Allocator,
        io: Io,
        out: *std.ArrayList(Named),
        broken: *std.ArrayList(Broken),
        prefix: []const u8,
    ) ReadError!void {
        const linked = store.gitDir().handle != store.commonDir().handle;
        try store.walkLooseIn(arena, io, store.commonDir(), "refs", out, broken, prefix, linked);
        if (!linked) return;
        for (per_worktree_folders) |folder| {
            try store.walkLooseIn(arena, io, store.gitDir(), folder, out, broken, prefix, false);
        }
    }

    /// The folders under `refs/` each worktree keeps for itself.
    const per_worktree_folders = [_][]const u8{ "refs/bisect", "refs/worktree", "refs/rewritten" };

    fn walkLooseIn(
        store: *const Store,
        arena: Allocator,
        io: Io,
        dir: Io.Dir,
        folder: []const u8,
        out: *std.ArrayList(Named),
        broken: *std.ArrayList(Broken),
        prefix: []const u8,
        skip_per_worktree: bool,
    ) ReadError!void {
        if (!overlaps(folder, prefix)) return;
        // The directories left to read, by their paths under `dir`: a ref is
        // as deep as its name says.
        var pending: std.ArrayList([]const u8) = .empty;
        try pending.append(arena, folder);
        while (pending.pop()) |path| {
            var sub = dir.openDir(io, path, .{ .iterate = true }) catch |err| switch (err) {
                error.FileNotFound, error.NotDir => continue,
                else => |e| return e,
            };
            defer sub.close(io);
            try store.walkLooseDir(arena, io, sub, path, &pending, out, broken, prefix, skip_per_worktree and path.len == folder.len);
        }
    }

    /// Whether the refs under `folder` can begin with `prefix`: one of the
    /// two leads to the other.
    fn overlaps(folder: []const u8, prefix: []const u8) bool {
        if (std.mem.startsWith(u8, prefix, folder)) {
            return prefix.len == folder.len or prefix[folder.len] == '/';
        }
        return std.mem.startsWith(u8, folder, prefix);
    }

    /// The refs in `dir`, which is at `path`, and into `pending` the paths of
    /// the directories in it that `prefix` takes.
    fn walkLooseDir(
        store: *const Store,
        arena: Allocator,
        io: Io,
        dir: Io.Dir,
        path: []const u8,
        pending: *std.ArrayList([]const u8),
        out: *std.ArrayList(Named),
        broken: *std.ArrayList(Broken),
        prefix: []const u8,
        skip_per_worktree: bool,
    ) ReadError!void {
        var it: fs.Names = .init(dir, store.precomposeUnicode());
        while (try it.next(io)) |entry| {
            // `<ref>.lock` is a lock file, not a ref. It is skipped rather
            // than read, and a caller that wants to know one is there asks
            // `fs.staleReport`.
            if (std.mem.endsWith(u8, entry.name, ".lock")) continue;
            // Nor is a name that begins with a dot, a file manager's
            // `.DS_Store` among them, which git's listing passes over too.
            if (std.mem.startsWith(u8, entry.name, ".")) continue;
            const child_path = try arena.print("{s}/{s}", .{ path, entry.name });
            if (entry.kind == .directory) {
                if (skip_per_worktree and isPerWorktreeFolder(child_path)) continue;
                if (overlaps(child_path, prefix)) try pending.append(arena, child_path);
                continue;
            }
            if (!std.mem.startsWith(u8, child_path, prefix)) continue;
            const ref = names.checked(child_path, .ref) catch {
                try broken.append(arena, .{ .name = child_path, .why = badName(child_path) });
                continue;
            };
            const target = (store.readLooseAt(arena, io, dir, names.fileOf(ref)) catch |err| switch (err) {
                error.MalformedRef => {
                    try broken.append(arena, .{ .name = child_path, .why = .bad_content });
                    continue;
                },
                else => |e| return e,
            }) orelse continue;
            // An object name of zeros is no object, which git takes for a
            // damaged ref.
            if (target == .direct and target.direct.isZero()) {
                try broken.append(arena, .{ .name = child_path, .why = .bad_content });
                continue;
            }
            try out.append(arena, .{ .name = child_path, .target = target, .loose = true });
        }
    }

    fn isPerWorktreeFolder(path: []const u8) bool {
        for (per_worktree_folders) |folder| {
            if (std.mem.eql(u8, path, folder)) return true;
        }
        return false;
    }

    /// One line of `packed-refs`.
    pub const PackedEntry = packed_cache.Entry;

    /// Everything `packed-refs` holds, sorted by name.
    pub const PackedListing = packed_cache.Listing;

    /// Read `packed-refs` now, into a listing the caller owns. An absent
    /// file is an empty listing. `read` and `list` go through the store's
    /// snapshot of the file instead, which they check with a stat.
    pub fn readPacked(store: *const Store, gpa: Allocator, io: Io) ReadError!PackedListing {
        return packed_cache.read(gpa, io, store.commonDir(), store.objectFormat());
    }

    /// Parse `packed-refs` bytes this takes ownership of, including on error.
    pub fn parsePacked(gpa: Allocator, kind: Kind, bytes: []u8) ReadError!PackedListing {
        return packed_cache.parse(gpa, kind, bytes);
    }

    /// The store's snapshot of `packed-refs`, brought up to date, with its
    /// lock held: give it back with `release`.
    fn acquirePacked(store: *const Store, io: Io) ReadError!packed_cache.Cache.Snapshot {
        return store.state.packed_refs.?.snapshot(io, store.commonDir(), store.objectFormat());
    }

    /// The object `packed-refs` names for `name`, or `null`.
    fn readPackedOne(store: *const Store, io: Io, name: []const u8) ReadError!?Oid {
        var held = try store.acquirePacked(io);
        defer held.release(io);
        const entry = held.listing.find(name) orelse return null;
        return entry.oid;
    }

    /// Write `packed-refs` from `entries`, which must be sorted by name.
    ///
    /// The header is exact, including the space before its newline, because
    /// git compares it when it decides whether every tag in the file is
    /// already peeled.
    pub fn writePacked(store: *const Store, io: Io, entries: []const PackedEntry) TransactionError!void {
        var buffer: [64 * 1024]u8 = undefined;
        var lock = try store.lockPacked(io, &buffer, .configured);
        defer lock.deinit(io);
        try store.writePackedLocked(io, &lock, entries);
    }

    /// Take `packed-refs.lock`, waiting as `core.packedRefsTimeout` and
    /// `waits` say.
    /// When references are synced, the new file's name is too: `pack`
    /// removes loose files after it, and a crash must not keep their
    /// removal and lose the name that holds them now.
    fn lockPacked(store: *const Store, io: Io, buffer: []u8, waits: undo.Waits) TransactionError!fs.LockFile {
        const data = store.state;
        return fs.LockFile.open(data.gpa, io, store.commonDir(), .{ .sub_path = "packed-refs", .buffer = buffer }, .{
            .shared = store.sharedPermissions(),
            .sync = store.referenceSync(),
            .sync_directory = store.referenceSync() != .none,
            .on_contention = waits.within(data.locks.packed_refs, (Locks{}).packed_refs),
            .write_pid = data.locks.pid_file,
        });
    }

    /// Write `entries` through a `packed-refs.lock` already held, and
    /// install it.
    fn writePackedLocked(store: *const Store, io: Io, lock: *fs.LockFile, entries: []const PackedEntry) TransactionError!void {
        const w = lock;
        try w.writeAll(packed_header);
        var hex: [hash.max_hex_len]u8 = undefined;
        for (entries) |entry| {
            try w.print("{s} {s}\n", .{ entry.oid.hex(&hex), entry.name });
            if (entry.peeled) |peeled| {
                try w.print("^{s}\n", .{peeled.hex(&hex)});
            }
        }
        try lock.commit(io);
        // The stat would tell the next lookup as much; this is cheaper.
        if (store.state.packed_refs) |c| c.forget(io);
    }

    /// Which refs `pack` packs, and what becomes of their loose files.
    pub const PackOptions = value_mod.PackOptions;

    /// git's `pack-refs`. In the files format: under `packed-refs.lock`,
    /// every loose ref `options` names that is shared by the worktrees,
    /// not symbolic and names an object that exists goes into
    /// `packed-refs`, peeled when it is an annotated tag, beside what the
    /// file held; then each one's loose file goes when it still holds what
    /// was packed, as git's pruning transaction checks, under the ref's
    /// own lock, and the directories that leaves empty with it. Every
    /// deletion holds `packed-refs.lock` too, so a ref being deleted is
    /// never packed again.
    ///
    /// In a reftable stack: the stack compacted, see `reftable.stack`.
    pub fn pack(store: *Store, gpa: Allocator, io: Io, options: PackOptions) TransactionError!void {
        if (store.refFormat() == .reftable) return stack_engine.pack(gpa, io, store, options.auto);
        var arena_instance: std.heap.ArenaAllocator = .init(gpa);
        defer arena_instance.deinit();
        const arena = arena_instance.allocator();
        if (options.auto and !try store.packingDue(arena, io, options)) return;

        const buffer = try gpa.alloc(u8, 64 * 1024);
        defer gpa.free(buffer);
        var lock = try store.lockPacked(io, buffer, .configured);
        defer lock.deinit(io);
        // Read under the lock, as git's iteration of the loose refs is.
        var listing = try store.readPacked(gpa, io);
        defer listing.deinit();
        const loose = try store.packable(arena, io, options);

        var merged: std.ArrayList(PackedEntry) = .empty;
        try merged.ensureTotalCapacity(arena, listing.entries.len + loose.len);
        var at: usize = 0;
        for (loose) |ref| {
            while (at < listing.entries.len and std.mem.order(u8, listing.entries[at].name, ref.name) == .lt) : (at += 1) {
                merged.appendAssumeCapacity(listing.entries[at]);
            }
            if (at < listing.entries.len and std.mem.eql(u8, listing.entries[at].name, ref.name)) at += 1;
            const oid = ref.target.direct;
            merged.appendAssumeCapacity(.{ .name = ref.name, .oid = oid, .peeled = try options.objects.peel(io, oid) });
        }
        merged.appendSliceAssumeCapacity(listing.entries[at..]);
        try store.packLocked(arena, io, &lock, .{ .entries = merged.items, .gained = loose }, options.hooks);
        if (!options.prune) return;
        // The last first, as git's list of them runs.
        for (0..loose.len) |i| {
            const ref = loose[loose.len - 1 - i];
            try store.pruneLoose(io, ref.name, ref.target.direct, options.hooks);
        }
    }

    /// What `packed-refs` is to hold, and which of its entries it gains.
    const Packing = struct { entries: []const PackedEntry, gained: []const Named };

    /// Write `packed-refs` through its lock as git's transaction over it
    /// does, which tells the hook: a line for each ref packed, whatever
    /// value the file had for it.
    fn packLocked(store: *Store, arena: Allocator, io: Io, lock: *fs.LockFile, packing: Packing, runner: ?*hooks.Runner) TransactionError!void {
        const lines = try arena.alloc(hooks.Runner.RefUpdate, if (runner == null) 0 else packing.gained.len);
        for (lines, packing.gained[0..lines.len]) |*line, ref| line.* = .{ .old = null, .new = .{ .oid = ref.target.direct }, .name = ref.name };
        const told: Told = .{ .runner = runner, .kind = store.objectFormat(), .lines = lines };
        try told.ask(io, .preparing);
        try told.ask(io, .prepared);
        try store.writePackedLocked(io, lock, packing.entries);
        told.settle(io, .committed);
    }

    /// A change git makes in a ref transaction and this store by hand: what
    /// the hook is told of it.
    const Told = struct {
        runner: ?*hooks.Runner,
        kind: hash.Kind,
        lines: []const hooks.Runner.RefUpdate,

        /// Ask the hook at `state`; one that refuses is told `aborted`.
        fn ask(told: Told, io: Io, state: hooks.Runner.TransactionState) hooks.Error!void {
            const runner = told.runner orelse return;
            errdefer told.settle(io, .aborted);
            _ = try runner.referenceTransaction(io, told.kind, state, told.lines);
        }

        /// Tell the hook how it ended, which its failure does not change; a
        /// cancel that lands there is put back for the task.
        fn settle(told: Told, io: Io, state: hooks.Runner.TransactionState) void {
            const runner = told.runner orelse return;
            _ = runner.referenceTransaction(io, told.kind, state, told.lines) catch |err| switch (err) {
                error.Canceled => io.recancel(),
                else => {},
            };
        }
    };

    /// The loose refs `pack` packs, sorted by name: git's `should_pack_ref`.
    fn packable(store: *const Store, arena: Allocator, io: Io, options: PackOptions) TransactionError![]Named {
        var found: std.ArrayList(Named) = .empty;
        var broken: std.ArrayList(Broken) = .empty;
        try store.walkLoose(arena, io, &found, &broken, "refs/");
        var kept: std.ArrayList(Named) = .empty;
        for (found.items) |ref| {
            if (names.parseWorktreeRef(ref.name).owner != .shared) continue;
            const oid = switch (ref.target) {
                .direct => |oid| oid,
                .symbolic => continue,
            };
            if (!try options.objects.exists(io, oid)) continue;
            if (try anyMatches(arena, options.exclude, ref.name)) continue;
            if (!try anyMatches(arena, options.include, ref.name)) continue;
            try kept.append(arena, ref);
        }
        try sorting.stable(Named, arena, kept.items, {}, lessThanNamed);
        return kept.items;
    }

    fn anyMatches(arena: Allocator, patterns: []const []const u8, name: []const u8) Allocator.Error!bool {
        for (patterns) |pattern| {
            if (try glob.matches(arena, pattern, name, .{ .pathname = false })) return true;
        }
        return false;
    }

    /// git's `refs_optimize_required`: whether `pack` would do anything.
    /// For loose refs, `should_pack_refs`: always without `auto`, else
    /// when enough are loose; in a reftable stack whether it would be
    /// compacted.
    pub fn packRequired(store: *Store, gpa: Allocator, io: Io, options: PackOptions) TransactionError!bool {
        if (store.refFormat() == .reftable) return stack_engine.compactionRequired(gpa, io, store, options.auto);
        if (!options.auto) return true;
        var arena_instance: std.heap.ArenaAllocator = .init(gpa);
        defer arena_instance.deinit();
        return store.packingDue(arena_instance.allocator(), io, options);
    }

    /// git's `should_pack_refs` for `--auto`: whether the loose refs to
    /// pack reach `log2(size of packed-refs / 100) * 5`, at least 16.
    fn packingDue(store: *const Store, arena: Allocator, io: Io, options: PackOptions) TransactionError!bool {
        const size: u64 = if (store.commonDir().statFile(io, "packed-refs", .{})) |stat| stat.size else |err| switch (err) {
            error.FileNotFound => 0,
            else => |e| return e,
        };
        const limit = @max(16, @as(u64, std.math.log2_int(u64, @max(1, size / 100))) * 5);
        return (try store.packable(arena, io, options)).len >= limit;
    }

    /// git's pruning transaction for one packed ref: under the loose
    /// file's lock, the file goes if it still holds `oid`, and so do the
    /// directories that leaves empty; the packed entry and the log stay. A
    /// hook that refuses leaves the file, packed as it is, and is no error,
    /// as git goes on to the next.
    fn pruneLoose(store: *const Store, io: Io, name: []const u8, oid: Oid, runner: ?*hooks.Runner) TransactionError!void {
        const ref = names.checked(name, .ref) catch return error.InvalidRefName;
        const told: Told = .{ .runner = runner, .kind = store.objectFormat(), .lines = &.{.{ .old = .{ .oid = oid }, .new = null, .name = name }} };
        told.ask(io, .preparing) catch |err| switch (err) {
            error.HookRejected => return,
            else => |e| return e,
        };
        const removed = store.removeLooseHolding(io, ref, oid, told) catch |err| switch (err) {
            error.HookRejected => return,
            else => |e| return e,
        };
        removeEmptyParents(io, store.dirFor(name), ref);
        if (removed) told.settle(io, .committed);
    }

    /// `<name>.lock`, taken as the configuration and `waits` say, with the directories
    /// above it made, and made again when another writer takes them away as
    /// empty before the lock is in them: git's `raceproof_create_file`. A
    /// ref that is a symbolic link is itself replaced, not the ref it names.
    /// `buffer` is the lock's until it is let go.
    fn lockRef(store: *const Store, gpa: Allocator, io: Io, name: []const u8, buffer: []u8, waits: undo.Waits) TransactionError!fs.LockFile {
        const dir = store.dirFor(name);
        const now = store.locks();
        var tries: usize = 0;
        while (true) : (tries += 1) {
            if (std.Io.Dir.path.dirnamePosix(name)) |parent| {
                fs.makeDirs(io, dir, parent, store.sharedPermissions()) catch |err| switch (err) {
                    error.PathAlreadyExists => {},
                    else => |e| return e,
                };
            }
            return fs.LockFile.open(gpa, io, dir, .{ .sub_path = name, .buffer = buffer }, .{ .shared = store.sharedPermissions(), .sync = store.referenceSync(), .on_contention = waits.within(now.loose, (Locks{}).loose), .write_pid = now.pid_file, .follow_links = false }) catch |err| switch (err) {
                error.FileNotFound => if (tries == 3) return error.FileNotFound else continue,
                else => |e| return e,
            };
        }
    }

    /// Remove `name`'s loose file under its lock when it holds `oid`, and
    /// say whether it did.
    fn removeLooseHolding(store: *const Store, io: Io, ref: names.Checked, oid: Oid, told: Told) TransactionError!bool {
        const data = store.state;
        const dir = store.dirFor(ref.bytes);
        var buffer: [max_loose_ref]u8 = undefined;
        var lock = store.lockRef(data.gpa, io, ref.bytes, &buffer, .configured) catch |err| switch (err) {
            // Another writer has it: the ref is its to change, as git's
            // pruning gives up on it.
            error.LockHeld => return false,
            else => |e| return e,
        };
        defer lock.deinit(io);
        const own = (try store.readLoose(data.gpa, io, ref)) orelse return false;
        switch (own) {
            .symbolic => |target| {
                data.gpa.free(target);
                return false;
            },
            .direct => |have| if (!have.eql(oid)) return false,
        }
        try told.ask(io, .prepared);
        dir.deleteFile(io, ref.bytes) catch |err| switch (err) {
            error.FileNotFound => return true,
            else => |e| return e,
        };
        return true;
    }

    /// The objects this store's refs name (`Options.objects`).
    pub fn objects(store: *const Store) ?*Peeler {
        return store.state.objects;
    }

    /// Begin a transaction over this store, which tells `runner`'s
    /// `reference-transaction` hook what git tells it, or no hook when it
    /// is `null`.
    pub fn begin(store: *Store, gpa: Allocator, runner: ?*hooks.Runner) Transaction {
        return .{ .store = store, .gpa = gpa, .edits = .empty, .peeler = store.objects(), .hooks = runner };
    }

    /// Whether `name` has a log, in whichever format the refs are kept.
    pub fn logExists(store: *const Store, gpa: Allocator, io: Io, name: []const u8) ReadError!bool {
        // A name that would leave the ref directories reaches no log.
        const ref = names.checked(name, .ref) catch return error.InvalidRefName;
        if (store.refFormat() == .reftable) return stack_engine.logExists(gpa, io, store, name);
        const where = names.parseWorktreeRef(name);
        if (where.owner == .other) {
            var admin = (try store.openWorktree(io, ref, where)) orelse return false;
            defer admin.deinit(io);
            return reflog.exists(gpa, io, admin.borrow().*, where.bare);
        }
        return reflog.exists(gpa, io, store.logDir(name, where), where.bare);
    }

    /// The directory whose `logs/` holds the log of `name`, a ref of this
    /// worktree's, a shared one or the main worktree's.
    fn logDir(store: *const Store, name: []const u8, where: names.WorktreeRef) Io.Dir {
        return if (where.owner == .main) store.commonDir() else store.dirFor(name);
    }

    /// The administrative directory of the linked worktree `name` reaches,
    /// `worktrees/<id>`, opened, or `null` when there is no such worktree.
    fn openWorktree(store: *const Store, io: Io, ref: names.Checked, where: names.WorktreeRef) Io.Dir.OpenError!?fs.OwnedDir {
        const name = ref.bytes;
        return fs.OwnedDir.init(store.commonDir().openDir(io, name[0 .. name.len - where.bare.len], .{}) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => return null,
            else => |e| return e,
        });
    }

    pub const AppendInputs = value_mod.AppendInputs;

    /// Append one entry to a ref's log without moving the ref, where
    /// `log.policy` asks for one: a line of `logs/<ref>`, or in a reftable
    /// repository a table of its own, which is where git would look for
    /// it. The message is collapsed as a transaction's is. The line is
    /// written under the ref's lock, as every line and every rewrite of a
    /// log is, so another writer's is neither lost nor written over.
    pub fn appendLog(store: *const Store, gpa: Allocator, io: Io, inputs: AppendInputs, log: LogMessage) TransactionError!void {
        const name = inputs.name;
        const old = inputs.old;
        const new = inputs.new;
        if (!isRefName(name)) return error.InvalidRefName;
        try ownWorktree(name);
        if (!(reflog.settled(log.policy, name) orelse try store.logExists(gpa, io, name))) return;
        if (store.refFormat() == .reftable) return durability.settled(store, stack_engine.appendLog(gpa, io, store, .{ .name = name, .old = old, .new = new }, .{ .who = log.who, .message = log.message }));
        // The message a transaction would write: collapsed as git collapses it.
        const text = try reflog.normalizeMessage(gpa, log.message);
        defer gpa.free(text);
        const dir = store.dirFor(name);
        const ref = names.checked(name, .ref) catch return error.InvalidRefName;
        // The directories made for the lock of a packed ref go with it.
        defer removeEmptyParents(io, dir, ref);
        var buffer: [max_loose_ref]u8 = undefined;
        var lock = try store.lockRef(gpa, io, name, &buffer, .configured);
        defer lock.deinit(io);
        return reflog.append(gpa, io, dir, .{ .ref = name, .old = old, .new = new, .who = log.who, .message = text, .shared = store.sharedPermissions(), .sync = store.referenceSync() });
    }

    /// Errors from `readLog`.
    pub const ReadLogError = ReadError || LogReadError;

    /// A ref's log, oldest first, from `logs/<ref>` or from the reftable
    /// stack as the format says. An absent log is an empty one.
    pub fn readLog(store: *const Store, gpa: Allocator, io: Io, name: []const u8) ReadLogError!Log {
        // A name that would leave the ref directories reaches no log.
        const ref = names.checked(name, .ref) catch return error.InvalidRefName;
        if (store.refFormat() == .reftable) return stack_engine.readLog(gpa, io, store, name);
        const where = names.parseWorktreeRef(name);
        if (where.owner == .other) {
            // A worktree that is not there has no log, which is an empty one.
            var admin = (try store.openWorktree(io, ref, where)) orelse
                return .{ .gpa = gpa, .bytes = try gpa.alloc(u8, 0), .entries = try gpa.alloc(reflog.Entry, 0) };
            defer admin.deinit(io);
            return reflog.read(gpa, io, admin.borrow().*, where.bare, store.objectFormat());
        }
        return reflog.read(gpa, io, store.logDir(name, where), where.bare, store.objectFormat());
    }

    /// Which logs `logNames` lists.
    pub const LogNamesOptions = struct {
        /// Every worktree's, as git's `reflog expire --all` and the
        /// reachability `prune` walks take them: besides this worktree's,
        /// each other linked worktree's own logs as `worktrees/<id>/<name>`
        /// and, from a linked worktree, the main worktree's own as
        /// `main-worktree/<name>`. Off, git's `--single-worktree`.
        every_worktree: bool = false,
    };

    /// The refs that have a log, sorted, in `arena`: git's
    /// `refs_for_each_reflog` over this worktree's store -- in the files
    /// format each file under `logs/` named as a ref may be, in a linked
    /// worktree its own per-worktree logs and the shared ones of the
    /// common directory -- and with `every_worktree` the other worktrees'.
    pub fn logNames(store: *const Store, gpa: Allocator, arena: Allocator, io: Io, options: LogNamesOptions) ReadLogError![]const []const u8 {
        if (store.refFormat() == .reftable) return stack_engine.logNames(gpa, arena, io, store, options.every_worktree);
        var out: std.ArrayList([]const u8) = .empty;
        const linked = store.isLinked();
        try store.walkLogs(arena, io, store.commonDir(), &out, if (linked) .shared else null, "");
        if (linked) try store.walkLogs(arena, io, store.gitDir(), &out, .current, "");
        if (options.every_worktree) {
            if (linked) try store.walkLogs(arena, io, store.commonDir(), &out, .current, "main-worktree/");
            for (try store.otherWorktrees(arena, io)) |id| {
                const prefix = try arena.print("worktrees/{s}/", .{id});
                var admin = store.commonDir().openDir(io, prefix[0 .. prefix.len - 1], .{}) catch |err| switch (err) {
                    error.FileNotFound, error.NotDir => continue,
                    else => |e| return e,
                };
                defer admin.close(io);
                try store.walkLogs(arena, io, admin, &out, .current, prefix);
            }
        }
        order.bytes([]const u8, out.items);
        return out.items;
    }

    /// Whether this store is a linked worktree's.
    fn isLinked(store: *const Store) bool {
        return store.gitDir().handle != store.commonDir().handle;
    }

    /// The ids of the linked worktrees other than this one, in `arena`:
    /// the directories under `worktrees/`, as git's `get_worktrees` finds
    /// them, less the one this store was opened in.
    pub fn otherWorktrees(store: *const Store, arena: Allocator, io: Io) ReadLogError![]const []const u8 {
        var out: std.ArrayList([]const u8) = .empty;
        var dir = store.commonDir().openDir(io, "worktrees", .{ .iterate = true }) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => return out.items,
            else => |e| return e,
        };
        defer dir.close(io);
        const own = if (store.isLinked()) try store.gitDir().stat(io) else null;
        var it: fs.Names = .init(dir, store.precomposeUnicode());
        while (try it.next(io)) |entry| {
            if (entry.kind != .directory) continue;
            if (own) |self| {
                const other = dir.statFile(io, entry.name, .{}) catch |err| switch (err) {
                    error.Canceled => return error.Canceled,
                    else => continue,
                };
                if (other.inode == self.inode) continue;
            }
            try out.append(arena, try arena.dupe(u8, entry.name));
        }
        return out.items;
    }

    /// Every log file under `dir`'s `logs/` whose name is a ref name and,
    /// with `owner`, one that worktree keeps, each named with `prefix`.
    fn walkLogs(store: *const Store, arena: Allocator, io: Io, dir: Io.Dir, out: *std.ArrayList([]const u8), owner: ?names.WorktreeRef.Owner, prefix: []const u8) ReadLogError!void {
        var logs = dir.openDir(io, "logs", .{ .iterate = true }) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => return,
            else => |e| return e,
        };
        defer logs.close(io);
        // The directories left to read, by their paths under `logs`.
        var pending: std.ArrayList([]const u8) = .empty;
        try pending.append(arena, "");
        while (pending.pop()) |folder| {
            const sub = if (folder.len == 0) logs else logs.openDir(io, folder, .{ .iterate = true }) catch |err| switch (err) {
                error.FileNotFound, error.NotDir => continue,
                else => |e| return e,
            };
            defer if (folder.len != 0) sub.close(io);
            var it: fs.Names = .init(sub, store.precomposeUnicode());
            while (try it.next(io)) |entry| {
                const name = if (folder.len == 0) try arena.dupe(u8, entry.name) else try arena.print("{s}/{s}", .{ folder, entry.name });
                if (entry.kind == .directory) try pending.append(arena, name);
                if (entry.kind != .file or !isRefName(name)) continue;
                if (owner) |want| if (names.parseWorktreeRef(name).owner != want) continue;
                try out.append(arena, if (prefix.len == 0) name else try std.mem.concat(arena, u8, &.{ prefix, name }));
            }
        }
    }

    /// Start a log for `name` where it has none, so that its next update is
    /// logged under any policy, as git's `refs_create_reflog` does: an
    /// empty `logs/<ref>`, or in a reftable stack the entry git writes to
    /// say a log exists.
    pub fn createLog(store: *const Store, gpa: Allocator, io: Io, name: []const u8) TransactionError!void {
        if (!isRefName(name)) return error.InvalidRefName;
        try ownWorktree(name);
        if (store.refFormat() == .reftable) return durability.settled(store, stack_engine.createLog(gpa, io, store, name));
        return reflog.create(gpa, io, store.dirFor(name), name, store.sharedPermissions());
    }

    /// How `expireLog` treats the entries it keeps.
    pub const ExpireOptions = value_mod.ExpireOptions;

    /// Errors from `expireLog`.
    pub const ExpireLogError = TransactionError || LogReadError;

    /// Keep only the entries of `name`'s log that `keeper.keep(entry, nth)`
    /// says to, as git's `refs_reflog_expire` does for `git reflog expire`
    /// and `git reflog delete`; `nth` is how far back the entry is, `0` the
    /// newest, which is what `<ref>@{n}` counts. `keeper` is a pointer to
    /// anything with that method, which may keep what it learns, and
    /// `keep` returns `Io.Cancelable!bool`: a cancel it meets is returned
    /// before anything is written, the log and the ref as they were. A ref
    /// without a log is left alone.
    ///
    /// The log and the ref move together: under the ref's lock in the files
    /// format, as one table in a reftable stack. Like git's, it runs no
    /// `reference-transaction` hook and writes no log entry of its own.
    pub fn expireLog(
        store: *const Store,
        gpa: Allocator,
        io: Io,
        keeper: anytype,
        options: ExpireOptions,
    ) ExpireLogError!void {
        const name = options.name;
        const ref = names.checked(name, .ref) catch return error.InvalidRefName;
        try ownWorktree(name);
        if (store.refFormat() == .reftable) return durability.settled(store, stack_engine.expireLog(gpa, io, store, keeper, options));
        const dir = store.dirFor(name);
        // The directories made for the lock of a packed ref go with it.
        defer removeEmptyParents(io, dir, ref);
        // git's `files_reflog_expire` takes the ref's lock first, which every
        // transaction moving the ref or appending to its log also takes.
        var buffer: [max_loose_ref]u8 = undefined;
        var lock = try store.lockRef(gpa, io, name, &buffer, .configured);
        defer lock.deinit(io);
        const newest = try reflog.expire(gpa, io, dir, keeper, .{ .ref = name, .kind = store.objectFormat(), .shared = store.sharedPermissions(), .sync = store.referenceSync(), .rewrite = options.rewrite, .pid_file = store.locks().pid_file });
        if (!options.update_ref) return;
        const oid = newest orelse return;
        // The newest entry kept is of the ref's deletion: git's
        // `!is_null_oid(&cb.last_kept_oid)`.
        if (oid.isZero()) return;
        if (try store.readLoose(gpa, io, ref)) |own| switch (own) {
            .direct => {},
            .symbolic => |target| {
                gpa.free(target);
                return;
            },
        };
        var hex: [hash.max_hex_len]u8 = undefined;
        try lock.print("{s}\n", .{oid.hex(&hex)});
        if (!try fs.removeEmptyTree(io, dir, name)) return error.RefNameConflict;
        try lock.commit(io);
    }

    /// `core.preferSymlinkRefs` (`configureSymlinkRefs`), where a link can be
    /// made: not on Windows, where git has `NO_SYMLINK_HEAD`.
    pub fn preferSymlinkRefs(store: *const Store) bool {
        return builtin.target.os.tag != .windows and store.state.symlink_refs;
    }

    /// Remove `name`'s log and every entry in it, as git's
    /// `refs_delete_reflog` does, without touching the ref. A ref without a
    /// log is left alone.
    pub fn deleteLog(store: *const Store, gpa: Allocator, io: Io, name: []const u8) TransactionError!void {
        const ref = names.checked(name, .ref) catch return error.InvalidRefName;
        try ownWorktree(name);
        if (store.refFormat() == .reftable) return durability.settled(store, stack_engine.deleteLog(gpa, io, store, name));
        const dir = store.dirFor(name);
        try reflog.delete(gpa, io, dir, name);
        removeEmptyLogParents(io, dir, ref);
    }

    /// The root refs of the worktree this store was opened in:
    /// `ORIG_HEAD`, `CHERRY_PICK_HEAD` and the rest of `names.Root`.
    pub fn root(store: *Store) RootRefs {
        return .{ .store = store };
    }

    /// `FETCH_HEAD` and `MERGE_HEAD`: files in the worktree's git
    /// directory whatever the ref format.
    pub fn special(store: *Store) SpecialRefs {
        return .{ .store = store };
    }

    /// Delete every ref `refs` names in one transaction, as git's
    /// `refs_delete_refs` does: each name need only be one `names.isSafe`
    /// takes, which is how a ref listed with a bad name goes, and a name
    /// that is not refuses the whole transaction before anything moves.
    /// Each ref goes itself, not a ref it names. A ref that is not there
    /// is no error.
    pub fn deleteRefs(store: *Store, gpa: Allocator, io: Io, refs: []const []const u8, options: DeleteOptions) TransactionError!void {
        var tx = store.begin(gpa, options.hooks);
        defer tx.deinit(io);
        for (refs) |name| try tx.change(name, null, .any, .{ .no_deref = true });
        try tx.commit(io, options.log);
    }

    /// How `deleteRefs` deletes.
    pub const DeleteOptions = struct {
        /// The line `HEAD`'s log gets for a branch it names.
        log: ?LogMessage = null,
        /// Whose `reference-transaction` hook is told of the one
        /// transaction.
        hooks: ?*hooks.Runner,
    };

    /// Errors from `renameRef` and `copyRef`.
    pub const MoveError = TransactionError || fs.AtomicWriteError || aegis.own.ReadFileError || error{
        /// The ref to move is not there: git's "refname <name> not found".
        NoSuchRef,
        /// The ref to move is symbolic, which git neither renames nor
        /// copies: "refname <name> is a symbolic ref, renaming it is not
        /// supported".
        SymbolicRef,
        /// The files format's log of the ref is a symbolic link: git's
        /// "reflog for <name> is a symlink".
        LogIsSymlink,
    };

    /// git's `refs_rename_ref`: the ref `old`, which must point at an
    /// object, moved to `new` with its log, a ref already at `new` replaced.
    /// The files format deletes `old` with `HEAD`'s line of `log`, when
    /// `HEAD` names it, moves `logs/<old>` to `logs/<new>` with `log`'s line
    /// from the object to itself, and writes `new`. When a step fails or the
    /// task is canceled it takes back what it did: `old` is made again,
    /// unless another writer has made it meanwhile, whose ref stays, and its
    /// log is put back, before any line logged since. An `old` that moves
    /// before its lock is held fails the rename with
    /// `error.ExpectedValueMismatch` and nothing done. What cannot be put
    /// back is said in a warning. A reftable writes one table: the
    /// old ref and log deleted, the new ref with the old log's entries and
    /// two of its own, its deletion under the old name and its creation.
    /// Both names are ones every worktree shares. `HEAD` is not moved: that
    /// is the caller's, as it is git's `branch -m`. A ref already at `new`
    /// is there until the moved one takes its place, where git deletes it
    /// first.
    ///
    /// The `reference-transaction` hook is told what git tells it: in the
    /// files format of `old`'s deletion, then of the deletion of a ref
    /// already at `new`, and not of `new` being written; of a reftable,
    /// nothing. A hook that refuses either deletion is `HookRejected`: at
    /// the first nothing has moved, and at the second `old` and its log are
    /// put back.
    pub fn renameRef(store: *Store, gpa: Allocator, io: Io, which: MoveNames, options: MoveOptions) MoveError!void {
        return store.moveRef(gpa, io, .{ .old = which.old, .new = which.new, .how = .rename }, options);
    }

    /// git's `refs_copy_existing_ref`: `renameRef`, `old` and its log left
    /// as they are, whatever fails. git tells `reference-transaction`
    /// nothing of a copy in either format, so `hooks` starts nothing here.
    pub fn copyRef(store: *Store, gpa: Allocator, io: Io, which: MoveNames, options: MoveOptions) MoveError!void {
        return store.moveRef(gpa, io, .{ .old = which.old, .new = which.new, .how = .copy }, options);
    }

    /// The ref `renameRef` or `copyRef` moves, and where to.
    pub const MoveNames = struct { old: []const u8, new: []const u8 };

    /// How `renameRef` and `copyRef` move it.
    pub const MoveOptions = struct {
        /// The line the logs get.
        log: LogMessage,
        /// Whose `reference-transaction` hook is told.
        hooks: ?*hooks.Runner,
    };

    const Move = enum { rename, copy };
    const Asked = struct { old: []const u8, new: []const u8, how: Move };

    fn moveRef(store: *Store, gpa: Allocator, io: Io, asked: Asked, options: MoveOptions) MoveError!void {
        const log = options.log;
        const runner = options.hooks;
        const old = asked.old;
        const new = asked.new;
        const how = asked.how;
        for ([_][]const u8{ old, new }) |name| {
            if (!names.checkFormat(name, .{}) or names.parseWorktreeRef(name).owner != .shared) return error.InvalidRefName;
        }
        const orig = switch ((try store.read(gpa, io, old)) orelse return error.NoSuchRef) {
            .direct => |oid| oid,
            .symbolic => |target| {
                gpa.free(target);
                return error.SymbolicRef;
            },
        };
        // A reftable has nothing to do for a ref moved onto itself; the
        // files format moves it out and back, its log gaining the line.
        if (store.refFormat() == .reftable and std.mem.eql(u8, old, new)) return;
        // A copy leaves the old ref where it stands, in the way too.
        if (try store.nameTaken(gpa, io, new, if (how == .rename) old else null)) return error.RefNameConflict;
        // git writes the table of a rename or a copy outside any ref
        // transaction, so no hook hears of it.
        if (store.refFormat() == .reftable) return durability.settled(store, stack_engine.copyRef(gpa, io, store, .{ .old = old, .new = new, .delete_old = how == .rename }, log));
        return store.moveLoose(gpa, io, .{ .old = old, .new = new, .oid = orig, .how = how }, log, runner);
    }

    /// git's `files_copy_or_rename_ref`.
    fn moveLoose(store: *Store, gpa: Allocator, io: Io, asked: Moving, log: LogMessage, runner: ?*hooks.Runner) MoveError!void {
        const old_log = try reflog.pathFor(gpa, asked.old);
        defer gpa.free(old_log);
        var moving = asked;
        if (fs.statAt(io, store.commonDir(), old_log)) |found| {
            if (found) |st| switch (st.kind) {
                .sym_link => return error.LogIsSymlink,
                .file => moving.old_log = old_log,
                else => {},
            };
        } else |err| switch (err) {
            error.Canceled => return error.Canceled,
            // git's `lstat` failing: no log to move.
            else => {},
        }
        if (moving.how == .copy) return store.placeNew(gpa, io, moving, log, null);
        var rollback: Rollback = .{ .store = store, .gpa = gpa, .moving = moving };
        // git tells no hook of it either.
        errdefer if (rollback.begun) undo.takeBack(io, null, &rollback) catch |err| std.log.warn("could not take back the rename of '{s}': {t}", .{ asked.old, err });
        try takeOld(&rollback, io, log, runner);
        try store.placeNew(gpa, io, moving, log, runner);
    }

    /// The first half of a rename: the old ref deleted, its log set aside
    /// under its lock. A failure before `begun` has changed nothing.
    fn takeOld(rollback: *Rollback, io: Io, log: LogMessage, runner: ?*hooks.Runner) MoveError!void {
        const moving = rollback.moving;
        const store = rollback.store;
        var tx = store.begin(rollback.gpa, runner);
        defer tx.deinit(io);
        try tx.change(moving.old, null, .{ .matches = moving.oid }, .{ .no_deref = true });
        try tx.prepare(io);
        if (moving.old_log) |path| try fs.rename(io, store.commonDir(), path, renamed_log);
        rollback.begun = true;
        try tx.commit(io, log);
    }

    /// What a rename that fails puts back: the old ref, made again where
    /// none is there now, and its log. A ref another writer has made there
    /// since stays, and so do the lines it logged, after the old ones: only
    /// what the rename did is taken back.
    const Rollback = struct {
        store: *Store,
        gpa: Allocator,
        moving: Moving,
        /// Whether the log is set aside and the old ref on its way out.
        begun: bool = false,

        pub fn run(r: *const Rollback, io: Io, pass: undo.Pass) (Allocator.Error || Io.Cancelable)!void {
            r.putRef(io, pass) catch |err| switch (err) {
                error.Canceled, error.OutOfMemory => |e| return e,
                error.RefAlreadyExists => try r.putLogOf(io, pass),
                else => {
                    var hex: [hash.max_hex_len]u8 = undefined;
                    std.log.warn("could not put '{s}' back at {s}: {t}", .{ r.moving.old, r.moving.oid.hex(&hex), err });
                    r.putLogAlone(io);
                },
            };
        }

        /// The old ref made again, its log in place before it is.
        fn putRef(r: *const Rollback, io: Io, pass: undo.Pass) TransactionError!void {
            var tx = r.store.begin(r.gpa, pass.hooks);
            defer tx.deinit(io);
            tx.waits = pass.waits;
            try tx.change(r.moving.old, .{ .direct = r.moving.oid }, .must_not_exist, .{ .no_deref = true });
            try tx.prepare(io);
            r.putLog(io);
            try tx.commit(io, null);
        }

        /// The log put back for a ref that is there, under its lock.
        fn putLogOf(r: *const Rollback, io: Io, pass: undo.Pass) (Allocator.Error || Io.Cancelable)!void {
            if (r.moving.old_log == null) return;
            var buffer: [max_loose_ref]u8 = undefined;
            var lock = r.store.lockRef(r.gpa, io, r.moving.old, &buffer, pass.waits) catch |err| switch (err) {
                error.Canceled, error.OutOfMemory => |e| return e,
                else => return r.putLogAlone(io),
            };
            defer lock.deinit(io);
            r.putLog(io);
        }

        /// The log put back by one who holds the ref's lock.
        fn putLog(r: *const Rollback, io: Io) void {
            const old_log = r.moving.old_log orelse return;
            const protection = io.swapCancelProtection(.blocked);
            defer _ = io.swapCancelProtection(protection);
            r.joinLog(io, old_log) catch |err| r.warnOfLog(err);
        }

        fn joinLog(r: *const Rollback, io: Io, old_log: []const u8) MoveError!void {
            const logs = r.store.commonDir();
            const most = std.math.maxInt(usize);
            const since = (try fs.readFileAlloc(r.gpa, io, logs, old_log, most)) orelse {
                try r.store.makeLogRoom(io, old_log);
                return fs.rename(io, logs, renamed_log, old_log) catch |err| switch (err) {
                    // An earlier pass put it back, and it is gone since.
                    error.FileNotFound => {},
                    else => |e| return e,
                };
            };
            defer r.gpa.free(since);
            // Put back by an earlier pass where it is not there.
            const kept = (try fs.readFileAlloc(r.gpa, io, logs, renamed_log, most)) orelse return;
            defer r.gpa.free(kept);
            const whole = try std.mem.concat(r.gpa, u8, &.{ kept, fs.missingNewline(kept), since });
            defer r.gpa.free(whole);
            try r.store.writeLog(io, old_log, whole);
            fs.removeLeftover(io, logs, renamed_log);
        }

        /// The log put back without the ref's lock, which another writer
        /// keeps: only where there is none, so none of its lines is lost.
        fn putLogAlone(r: *const Rollback, io: Io) void {
            const old_log = r.moving.old_log orelse return;
            const protection = io.swapCancelProtection(.blocked);
            defer _ = io.swapCancelProtection(protection);
            const logs = r.store.commonDir();
            r.store.makeLogRoom(io, old_log) catch |err| return r.warnOfLog(err);
            Io.Dir.renamePreserve(logs, renamed_log, logs, old_log, io) catch |err| switch (err) {
                // It is back already.
                error.FileNotFound => {},
                else => r.warnOfLog(err),
            };
        }

        fn warnOfLog(r: *const Rollback, err: anyerror) void {
            std.log.warn("the log of '{s}' is left at '{s}': {t}", .{ r.moving.old, renamed_log, err });
        }
    };

    /// Where the files format keeps a log on its way to its new name, as
    /// git's `TMP_RENAMED_LOG`.
    const renamed_log = "logs/refs/.tmp-renamed-log";

    /// A ref on its way: from `old` to `new`, the object it points at, and
    /// the path of the log that goes with it, `null` for a ref with none.
    const Moving = struct { old: []const u8, new: []const u8, oid: Oid, how: Move, old_log: ?[]const u8 = null };

    /// The second half of a rename, and all of a copy: the new ref written,
    /// over any ref there, its log whole before it under the one lock. A
    /// failure leaves what was at the new name, the ref and the log.
    fn placeNew(store: *Store, gpa: Allocator, io: Io, p: Moving, log: LogMessage, runner: ?*hooks.Runner) MoveError!void {
        const there = try store.readOid(gpa, io, p.new) != null;
        // git's rename deletes a ref at the new name, which its hook is told
        // where it reads one, and writes the new ref through its lock alone,
        // of which no hook hears. Here the one stands until the other is in
        // its place.
        const replaces = p.how == .rename and there;
        var tx = store.begin(gpa, if (replaces) runner else null);
        defer tx.deinit(io);
        try tx.change(p.new, .{ .direct = p.oid }, .any, .{ .no_deref = true });
        tx.edits.items[0].replaces = replaces;
        try tx.prepare(io);

        // A cancel waits from here until the log and the ref are in place.
        const protection = io.swapCancelProtection(.blocked);
        defer _ = io.swapCancelProtection(protection);
        const logs = store.commonDir();
        const new_log = try reflog.pathFor(gpa, p.new);
        defer gpa.free(new_log);
        const before = try fs.readFileAlloc(gpa, io, logs, new_log, std.math.maxInt(usize));
        defer if (before) |bytes| gpa.free(bytes);
        errdefer store.putLogBefore(io, new_log, before, tx.edits.items[0].ref);
        try store.placeLog(gpa, io, p, .{ .path = new_log, .before = before }, log);
        // git locks the new ref with the old one's object as its old value,
        // so its line goes from the object to itself, and `HEAD`'s too when
        // `HEAD` names a new ref that was there already, a copy onto a
        // branch. The transaction holds `HEAD`'s lock then.
        if (p.how == .copy and there) if (tx.by_name.get("HEAD")) |at| if (!tx.edits.items[at].rejected) try store.logMoved(gpa, io, p.oid, log);
        tx.commit(io, null) catch |err| {
            if (!tx.edits.items[0].installed) return err;
            // A loose ref goes before a packed one.
            std.log.warn("'{s}' is written, and its old value may be left in packed-refs: {t}", .{ p.new, err });
        };
        if (p.how == .rename and p.old_log != null) fs.removeLeftover(io, logs, renamed_log);
    }

    /// The path of the log at a move's new name, and what stood there,
    /// `null` for none.
    const NewLog = struct { path: []const u8, before: ?[]const u8 };

    /// The log of the ref at its new name, in one write: the old ref's, or
    /// for a copy of a ref that has none the one that is there, and the
    /// line of the move where the policy asks for one. A rename leaves
    /// nothing of the log of a ref it replaces.
    fn placeLog(store: *Store, gpa: Allocator, io: Io, p: Moving, at: NewLog, log: LogMessage) MoveError!void {
        const logs = store.commonDir();
        const moved = if (p.old_log) |path| try fs.readFileAlloc(gpa, io, logs, if (p.how == .rename) renamed_log else path, std.math.maxInt(usize)) else null;
        defer if (moved) |bytes| gpa.free(bytes);
        const from = moved orelse if (p.how == .copy) at.before else null;
        if (reflog.shouldLog(log.policy, p.new, from != null)) {
            const bytes = try reflog.withEntry(gpa, from orelse "", .{ .old = p.oid, .new = p.oid, .who = log.who, .message = log.message });
            defer gpa.free(bytes);
            try store.makeLogRoom(io, at.path);
            return store.writeLog(io, at.path, bytes);
        }
        if (moved) |bytes| {
            try store.makeLogRoom(io, at.path);
            return store.writeLog(io, at.path, bytes);
        }
        if (from == null and at.before != null) try fs.deleteFile(io, logs, at.path);
    }

    /// `HEAD`'s line of a move of the branch it names, `HEAD`'s lock held.
    fn logMoved(store: *Store, gpa: Allocator, io: Io, oid: Oid, log: LogMessage) MoveError!void {
        const dir = store.dirFor("HEAD");
        if (!reflog.shouldLog(log.policy, "HEAD", try reflog.exists(gpa, io, dir, "HEAD"))) return;
        const text = try reflog.normalizeMessage(gpa, log.message);
        defer gpa.free(text);
        try reflog.append(gpa, io, dir, .{ .ref = "HEAD", .old = oid, .new = oid, .who = log.who, .message = text, .shared = store.sharedPermissions(), .sync = store.referenceSync() });
    }

    /// The log a move that failed found at the new name put back, or with
    /// none the move's own taken away.
    fn putLogBefore(store: *Store, io: Io, path: []const u8, before: ?[]const u8, ref: names.Checked) void {
        const logs = store.commonDir();
        if (before) |bytes| {
            store.writeLog(io, path, bytes) catch |err| std.log.warn("could not put the log of '{s}' back: {t}", .{ ref.bytes, err });
            return;
        }
        fs.deleteFile(io, logs, path) catch |err| switch (err) {
            error.FileNotFound, error.NotDir, error.IsDir => {},
            else => std.log.warn("could not remove the log of '{s}': {t}", .{ ref.bytes, err }),
        };
        removeEmptyLogParents(io, logs, ref);
    }

    /// The directories the log at `path` goes in, and those the logs of
    /// refs since gone left empty out of its place.
    fn makeLogRoom(store: *Store, io: Io, path: []const u8) MoveError!void {
        const logs = store.commonDir();
        if (std.Io.Dir.path.dirnamePosix(path)) |parent| fs.makeDirs(io, logs, parent, store.sharedPermissions()) catch |err| switch (err) {
            error.PathAlreadyExists => {},
            else => |e| return e,
        };
        if (!try fs.removeEmptyTree(io, logs, path)) return error.RefNameConflict;
    }

    /// The log at `path` replaced whole, its ref's lock held.
    fn writeLog(store: *Store, io: Io, path: []const u8, bytes: []const u8) MoveError!void {
        try fs.atomicWrite(io, store.commonDir(), path, bytes, .{ .prefix = ".tmp-moved-log-", .sync = store.referenceSync() });
        try fs.adjustShared(io, store.commonDir(), path, store.sharedPermissions());
    }

    /// git's `refs_verify_refname_available`, with one name passed over: a
    /// ref other than `skip` stands where `name` would go, at a leading
    /// part of it or under it.
    fn nameTaken(store: *const Store, gpa: Allocator, io: Io, name: []const u8, skip: ?[]const u8) ReadError!bool {
        const passed = skip orelse "";
        var end: usize = 0;
        while (std.mem.findScalarPos(u8, name, end + 1, '/')) |slash| : (end = slash) {
            const parent = name[0..slash];
            if (std.mem.findScalar(u8, parent, '/') == null or std.mem.eql(u8, parent, passed)) continue;
            const found = (try store.read(gpa, io, parent)) orelse continue;
            switch (found) {
                .direct => {},
                .symbolic => |target| gpa.free(target),
            }
            return true;
        }
        const folder = try gpa.print("{s}/", .{name});
        defer gpa.free(folder);
        var listing = try store.list(gpa, io, folder);
        defer listing.deinit();
        for (listing.entries) |entry| {
            if (!std.mem.eql(u8, entry.name, passed)) return true;
        }
        for (listing.broken) |broken| {
            if (!std.mem.eql(u8, broken.name, passed)) return true;
        }
        return false;
    }

    /// One of a new repository's first refs: a full name under `refs/`,
    /// the object, and what it peels to when it is an annotated tag.
    pub const Initial = struct {
        name: []const u8,
        oid: Oid,
        peeled: ?Oid = null,
    };

    /// Write `refs`, none of which the store has yet, in one step and with
    /// no logs: git's initial ref transaction, which a clone makes of the
    /// refs it fetched. The files format writes them into `packed-refs`
    /// under its lock, as git does, beside any packed ref already there;
    /// a reftable writes them as one table. A name the store already has,
    /// loose or packed or in a table, is `RefAlreadyExists`, and a name
    /// twice `DuplicateEdit`; either way nothing is written. A name beside
    /// one under it, `refs/heads/a` and `refs/heads/a/b`, is
    /// `RefNameConflict` in a reftable, and `packed-refs` takes both, as
    /// git's clone has it in each format. Every name is one the worktrees
    /// share.
    ///
    /// `runner`'s `reference-transaction` is told `preparing` and
    /// `prepared`, and in the files format both again for the transaction
    /// git makes over `packed-refs`; never `committed`, which git does not
    /// tell it of an initial transaction. One that refuses leaves the store
    /// as it was.
    pub fn writeInitial(store: *Store, gpa: Allocator, io: Io, refs: []const Initial, runner: ?*hooks.Runner) TransactionError!void {
        if (refs.len == 0) return;
        for (refs) |ref| {
            if (!names.checkFormat(ref.name, .{}) or names.parseWorktreeRef(ref.name).owner != .shared) return error.InvalidRefName;
        }
        const sorted = try gpa.dupe(Initial, refs);
        defer gpa.free(sorted);
        try sorting.stable(Initial, gpa, sorted, {}, lessThanInitial);
        for (1..sorted.len) |i| {
            if (std.mem.eql(u8, sorted[i - 1].name, sorted[i].name)) return error.DuplicateEdit;
        }
        if (runner != null) {
            const lines = try gpa.alloc(hooks.Runner.RefUpdate, refs.len);
            defer gpa.free(lines);
            for (lines, refs) |*line, ref| line.* = .{ .old = null, .new = .{ .oid = ref.oid }, .name = ref.name };
            const told: Told = .{ .runner = runner, .kind = store.objectFormat(), .lines = lines };
            const transactions: usize = if (store.refFormat() == .files) 2 else 1;
            for (0..transactions) |_| {
                try told.ask(io, .preparing);
                try told.ask(io, .prepared);
            }
        }
        // As a transaction does: no ref names an object a crash can take.
        if (store.objects()) |written| try written.sync(io);
        if (store.refFormat() == .reftable) return durability.settled(store, stack_engine.writeInitial(gpa, io, store, sorted));

        var buffer: [64 * 1024]u8 = undefined;
        var lock = try store.lockPacked(io, &buffer, .configured);
        defer lock.deinit(io);
        var existing = try store.readPacked(gpa, io);
        defer existing.deinit();
        for (sorted) |ref| {
            if (existing.find(ref.name) != null) return error.RefAlreadyExists;
            const checked = names.checked(ref.name, .ref) catch return error.InvalidRefName;
            const loose = (try store.readLoose(gpa, io, checked)) orelse continue;
            if (loose == .symbolic) gpa.free(loose.symbolic);
            return error.RefAlreadyExists;
        }
        // Both sorted: one merge.
        const merged = try gpa.alloc(PackedEntry, existing.entries.len + sorted.len);
        defer gpa.free(merged);
        var i: usize = 0;
        var j: usize = 0;
        for (merged) |*slot| {
            const take_new = j < sorted.len and (i == existing.entries.len or std.mem.order(u8, sorted[j].name, existing.entries[i].name) == .lt);
            if (take_new) {
                slot.* = .{ .name = sorted[j].name, .oid = sorted[j].oid, .peeled = sorted[j].peeled };
                j += 1;
            } else {
                slot.* = existing.entries[i];
                i += 1;
            }
        }
        try store.writePackedLocked(io, &lock, merged);
    }

    /// A ref's whole log, oldest entry first: `Log.entries`, or none for a
    /// log that is there and empty.
    pub const InitialLog = struct { name: []const u8, entries: []const reflog.Entry };

    /// Write `logs`, none of which the store has yet, each entry's who,
    /// when and what as given: the logs of a store made from another's.
    /// The files format writes and syncs each `logs/<ref>` once, and a
    /// reftable writes them all as one table, however many entries they
    /// have. A log that is there already is `PathAlreadyExists`, and a name
    /// twice `DuplicateEdit`.
    pub fn writeInitialLogs(store: *Store, gpa: Allocator, io: Io, logs: []const InitialLog) TransactionError!void {
        for (logs) |log| {
            if (!isRefName(log.name)) return error.InvalidRefName;
            try ownWorktree(log.name);
        }
        const sorted = try gpa.dupe(InitialLog, logs);
        defer gpa.free(sorted);
        try sorting.stable(InitialLog, gpa, sorted, {}, struct {
            fn less(_: void, a: InitialLog, b: InitialLog) bool {
                return std.mem.order(u8, a.name, b.name) == .lt;
            }
        }.less);
        for (sorted, 0..) |log, i| {
            if (i != 0 and std.mem.eql(u8, sorted[i - 1].name, log.name)) return error.DuplicateEdit;
        }
        if (store.refFormat() == .reftable) return durability.settled(store, stack_engine.writeInitialLogs(gpa, io, store, sorted));
        for (sorted) |log| {
            try reflog.writeWhole(gpa, io, store.dirFor(log.name), .{ .ref = log.name, .entries = log.entries, .shared = store.sharedPermissions(), .sync = store.referenceSync() });
        }
    }

    fn lessThanInitial(_: void, a: Initial, b: Initial) bool {
        return std.mem.order(u8, a.name, b.name) == .lt;
    }

    /// A ref's own value and whether it came from `packed-refs`, with no
    /// check of its name: what a transaction reads of a ref it deletes,
    /// whose name need only be safe.
    fn readUnchecked(store: *const Store, gpa: Allocator, io: Io, ref: names.Checked) ReadError!?Found {
        const name = ref.bytes;
        const where = names.parseWorktreeRef(name);
        const own = switch (where.owner) {
            .current, .shared => if (store.refFormat() == .reftable)
                if (names.isSpecial(name))
                    try store.readLoose(gpa, io, ref)
                else
                    try stack_engine.read(gpa, io, store, name)
            else
                try store.readLoose(gpa, io, ref),
            // What another worktree keeps for itself, which the files
            // format never packs: its `HEAD` and root refs, its
            // per-worktree refs.
            .main, .other => if (where.bare.len == 0)
                null
            else if (store.refFormat() == .reftable)
                try stack_engine.readOtherWorktree(gpa, io, store, where)
            else
                // `worktrees/<id>/<name>` is that worktree's file under the
                // shared directory, path for path.
                try store.readLooseAt(gpa, io, store.commonDir(), if (where.owner == .main) names.checked(where.bare, .file) catch return error.InvalidRefName else ref),
        };
        if (own) |value| return .{ .value = value, .from_packed = false };
        if (store.refFormat() == .files and (where.owner == .current or where.owner == .shared)) {
            if (try store.readPackedOne(io, name)) |oid| return .{ .value = .{ .direct = oid }, .from_packed = true };
        }
        return null;
    }
};

/// The root refs of one worktree, as git's commands keep them: each
/// written, read and removed as itself, never through a symbolic ref it
/// might be (git's `REF_NO_DEREF`), and with no log. Through the store,
/// so a reftable repository keeps them in its tables.
pub const RootRefs = struct {
    store: *Store,

    /// The object `ref` points at, or `null` when it is not there.
    pub fn read(r: RootRefs, gpa: Allocator, io: Io, ref: names.Root) ReadError!?Oid {
        return r.store.readOid(gpa, io, ref.name());
    }

    /// Whether `ref` is there, as git's `ref_exists` asks: one that
    /// cannot be read is not. A cancel is returned, and so is
    /// `error.OutOfMemory`: neither says that it is not there.
    pub fn exists(r: RootRefs, gpa: Allocator, io: Io, ref: names.Root) (Allocator.Error || Io.Cancelable)!bool {
        return (r.read(gpa, io, ref) catch |err| return switch (err) {
            error.Canceled, error.OutOfMemory => |e| e,
            else => false,
        }) != null;
    }

    /// Point `ref` at `oid`, whatever it was: a transaction of its own,
    /// which tells the `reference-transaction` hook.
    pub fn write(r: RootRefs, gpa: Allocator, io: Io, ref: names.Root, value: Value) TransactionError!void {
        try r.set(gpa, io, .{ .ref = ref, .new = value.oid, .expected = .any }, value.hooks);
    }

    /// What `write` and `replace` point a ref at, and whose hook is told.
    pub const Value = struct { oid: Oid, hooks: ?*hooks.Runner };

    /// `write` as git's `reset` and `rebase` write `ORIG_HEAD`: they read
    /// the value it has and expect it, which the hook's line then shows.
    pub fn replace(r: RootRefs, gpa: Allocator, io: Io, ref: names.Root, value: Value) TransactionError!void {
        // Only the hook can tell the two apart.
        const current: ?Oid = if (value.hooks == null) null else r.read(gpa, io, ref) catch |err| switch (err) {
            error.Canceled, error.OutOfMemory => |e| return e,
            // git's `repo_get_oid` failing: no value to expect.
            else => null,
        };
        try r.set(gpa, io, .{ .ref = ref, .new = value.oid, .expected = if (current) |held| .{ .matches = held } else .any }, value.hooks);
    }

    /// Remove `ref`, which need not be there: a transaction of its own,
    /// which tells `runner`'s `reference-transaction` hook whether or not
    /// it is, as git's `refs_delete_ref` does.
    pub fn delete(r: RootRefs, gpa: Allocator, io: Io, ref: names.Root, runner: ?*hooks.Runner) TransactionError!void {
        try r.set(gpa, io, .{ .ref = ref, .new = null, .expected = .any }, runner);
    }

    /// `delete` where git first asks whether the ref is there: a hook is
    /// told only when it is.
    pub fn deleteExisting(r: RootRefs, gpa: Allocator, io: Io, ref: names.Root, runner: ?*hooks.Runner) TransactionError!void {
        const there = runner != null and try r.exists(gpa, io, ref);
        try r.delete(gpa, io, ref, if (there) runner else null);
    }

    /// One root ref's change.
    const Change = struct { ref: names.Root, new: ?Oid, expected: Expected };

    fn set(r: RootRefs, gpa: Allocator, io: Io, wanted: Change, runner: ?*hooks.Runner) TransactionError!void {
        var tx = r.store.begin(gpa, runner);
        defer tx.deinit(io);
        try tx.change(wanted.ref.name(), if (wanted.new) |oid| .{ .direct = oid } else null, wanted.expected, .{ .no_deref = true });
        try tx.commit(io, null);
    }

    /// Every root ref of the worktree, `HEAD` among them, sorted by name:
    /// what git's `--include-root-refs` adds to a listing. The files
    /// format finds them as files in the git directory, and reftable in
    /// the worktree's stack. One that cannot be read is in `broken`.
    pub fn list(r: RootRefs, gpa: Allocator, io: Io) ReadError!Store.Listing {
        const store = r.store;
        if (store.refFormat() == .reftable) {
            var all = try stack_engine.list(gpa, io, store, "");
            errdefer all.deinit();
            var kept: usize = 0;
            for (all.entries) |entry| {
                if (!names.isRootRef(entry.name)) continue;
                all.entries[kept] = entry;
                kept += 1;
            }
            all.entries = all.entries[0..kept];
            // Every name a root ref has is one a ref may have.
            all.broken = all.broken[0..0];
            return all;
        }
        var arena_instance: std.heap.ArenaAllocator = .init(gpa);
        errdefer arena_instance.deinit();
        const arena = arena_instance.allocator();
        var entries: std.ArrayList(Named) = .empty;
        var broken: std.ArrayList(Broken) = .empty;
        var it: fs.Names = .init(store.gitDir(), store.precomposeUnicode());
        while (try it.next(io)) |entry| {
            // A link too, as `core.preferSymlinkRefs` writes `HEAD`: read as
            // any other loose ref, whether or not its branch is born.
            if (entry.kind != .file and entry.kind != .sym_link) continue;
            const ref = names.rootRef(entry.name) orelse continue;
            const name = try arena.dupe(u8, entry.name);
            const target = (store.readLoose(arena, io, ref) catch |err| switch (err) {
                error.MalformedRef => {
                    try broken.append(arena, .{ .name = name, .why = .bad_content });
                    continue;
                },
                else => |e| return e,
            }) orelse continue;
            try entries.append(arena, .{ .name = name, .target = target, .loose = true });
        }
        try sorting.stable(Named, gpa, entries.items, {}, Store.lessThanNamed);
        try sorting.stable(Broken, gpa, broken.items, {}, lessThanBroken);
        return .{ .gpa = gpa, .arena = arena_instance.state, .entries = entries.items, .broken = broken.items };
    }
};

/// The special refs of one worktree, `FETCH_HEAD` and `MERGE_HEAD`: files
/// in its git directory in either ref format, which hold a line for each
/// object they name and which no transaction writes (git's
/// `is_special_ref`).
pub const SpecialRefs = struct {
    store: *Store,

    /// The largest special ref read whole.
    pub const max_bytes = 1 << 26;

    /// The first object `ref` names, which is what reading it as a ref
    /// gives (git's `refs_read_special_head`), or `null`.
    pub fn read(s: SpecialRefs, gpa: Allocator, io: Io, ref: names.Special) ReadError!?Oid {
        return s.store.readOid(gpa, io, ref.name());
    }

    /// Everything `ref` holds, every line, or `null` when it is not
    /// there. The bytes are the caller's.
    pub fn readAll(s: SpecialRefs, gpa: Allocator, io: Io, ref: names.Special) aegis.own.ReadFileError!?[]u8 {
        return fs.readFileAlloc(gpa, io, s.store.gitDir(), ref.name(), max_bytes);
    }

    /// Whether `ref` is there, as git's `file_exists` asks; a cancel is
    /// returned.
    pub fn exists(s: SpecialRefs, io: Io, ref: names.Special) Io.Cancelable!bool {
        s.store.gitDir().access(io, ref.name(), .{}) catch |err| return switch (err) {
            error.Canceled => error.Canceled,
            else => false,
        };
        return true;
    }

    /// Replace `ref` with `bytes` whole, through `<ref>.lock`, so a reader
    /// sees the old file or the new one; with the permissions
    /// `core.sharedRepository` asks for, and no sync, as git writes it. The
    /// objects written before it are durable first, as before a ref.
    pub fn write(s: SpecialRefs, gpa: Allocator, io: Io, ref: names.Special, bytes: []const u8) TransactionError!void {
        try s.syncObjects(io, bytes);
        var buffer: [4096]u8 = undefined;
        var lock = try s.takeLock(gpa, io, ref, &buffer);
        defer lock.deinit(io);
        try lock.writeAll(bytes);
        try lock.commit(io);
    }

    /// Add `bytes` after what `ref` holds, read under the same lock the
    /// whole is then replaced through, so two writers appending at once
    /// each keep the other's lines, and after the newline a last line cut
    /// short lacks: `git fetch --append`.
    pub fn append(s: SpecialRefs, gpa: Allocator, io: Io, ref: names.Special, bytes: []const u8) TransactionError!void {
        try s.syncObjects(io, bytes);
        var buffer: [4096]u8 = undefined;
        var lock = try s.takeLock(gpa, io, ref, &buffer);
        defer lock.deinit(io);
        if (try s.readAll(gpa, io, ref)) |existing| {
            defer gpa.free(existing);
            try lock.writeAll(existing);
            try lock.writeAll(fs.missingNewline(existing));
        }
        try lock.writeAll(bytes);
        try lock.commit(io);
    }

    /// The objects written so far, durable before `bytes` name one; no
    /// bytes name none.
    fn syncObjects(s: SpecialRefs, io: Io, bytes: []const u8) TransactionError!void {
        if (bytes.len == 0) return;
        if (s.store.objects()) |written| try written.sync(io);
    }

    /// `<ref>.lock`, waiting as long as git waits on a ref's lock.
    fn takeLock(s: SpecialRefs, gpa: Allocator, io: Io, ref: names.Special, buffer: []u8) TransactionError!fs.LockFile {
        const locks_now = s.store.locks();
        return fs.LockFile.open(gpa, io, s.store.gitDir(), .{ .sub_path = ref.name(), .buffer = buffer }, .{
            .on_contention = locks_now.loose,
            .sync = .none,
            .shared = s.store.sharedPermissions(),
            .write_pid = locks_now.pid_file,
        });
    }

    /// Remove `ref`, which need not be there.
    pub fn delete(s: SpecialRefs, io: Io, ref: names.Special) Io.Dir.DeleteFileError!void {
        s.store.gitDir().deleteFile(io, ref.name()) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => {},
            else => |e| return e,
        };
    }
};

fn lessThanBroken(_: void, a: Broken, b: Broken) bool {
    return std.mem.order(u8, a.name, b.name) == .lt;
}

/// The longest loose ref file read whole: a symbolic one, `ref: <name>`.
const max_loose_ref = 4096;

/// What `create` lays down.
pub const CreateOptions = struct {
    /// The directory is a linked worktree's, whose shared refs are the
    /// repository's: it gets no `refs/heads` or `refs/tags` of its own.
    worktree: bool = false,
    /// What `core.sharedRepository` asks of the permissions of what is
    /// made.
    shared: fs.Shared = .umask,
};

/// Errors from `create`.
pub const CreateError = @import("value.zig").CreateError;

/// Lay down what a ref store in `format` needs in a new git directory
/// before its first ref, as git's `ref_store_create_on_disk` does. The
/// files format makes `refs/`, and outside a linked worktree `refs/heads`
/// and `refs/tags`. A reftable makes its `reftable/` directory and, so
/// that a reader of the files format stops rather than misreads, a `HEAD`
/// naming a branch no one can create and a file `refs/heads` saying why.
/// The first ref, `HEAD`, is then a transaction's to write, through a
/// store opened over the directory.
pub fn create(io: Io, git_dir: Io.Dir, format: Format, options: CreateOptions) CreateError!void {
    switch (format) {
        .files => {
            try makeDir(io, git_dir, "refs", options.shared);
            if (options.worktree) return;
            try makeDir(io, git_dir, "refs/heads", options.shared);
            try makeDir(io, git_dir, "refs/tags", options.shared);
        },
        .reftable => {
            try makeDir(io, git_dir, "reftable", options.shared);
            try git_dir.writeFile(io, .{ .sub_path = "HEAD", .data = "ref: refs/heads/.invalid\n" });
            try fs.adjustShared(io, git_dir, "HEAD", options.shared);
            try makeDir(io, git_dir, "refs", options.shared);
            try git_dir.writeFile(io, .{ .sub_path = "refs/heads", .data = "this repository uses the reftable format\n" });
            try fs.adjustShared(io, git_dir, "refs/heads", options.shared);
        },
    }
}

/// Errors from `removeOnDisk`.
pub const RemoveError = ReadError || Io.Dir.DeleteTreeError || Io.Dir.DeleteFileError || Io.Dir.DeleteDirError;

/// git's `ref_store_remove_on_disk`: what `store` keeps in its git
/// directory taken away, as `refs migrate` does before it moves another
/// store in. The files format's `refs/`, `logs/`, root refs and
/// `packed-refs`; a reftable's `reftable/` and the `HEAD` and
/// `refs/heads` stubs beside it. `FETCH_HEAD` and the other special refs,
/// files in either format, stay.
pub fn removeOnDisk(gpa: Allocator, io: Io, store: *Store) RemoveError!void {
    const dir = store.gitDir();
    switch (store.refFormat()) {
        .files => {
            var roots = try store.root().list(gpa, io);
            defer roots.deinit();
            try dir.deleteTree(io, "refs");
            try dir.deleteTree(io, "logs");
            // Every name `list` gives is a root ref's, found as one.
            for (roots.entries) |entry| try deleteIfPresent(io, dir, names.rootRef(entry.name) orelse continue);
            for (roots.broken) |entry| try deleteIfPresent(io, dir, names.rootRef(entry.name) orelse continue);
            try deleteIfPresent(io, dir, names.literal("packed-refs", .ref));
        },
        .reftable => {
            try dir.deleteTree(io, "reftable");
            try deleteIfPresent(io, dir, names.head);
            try deleteIfPresent(io, dir, names.literal("refs/heads", .ref));
            dir.deleteDir(io, "refs") catch |err| switch (err) {
                error.FileNotFound => {},
                else => |e| return e,
            };
        },
    }
}

fn deleteIfPresent(io: Io, dir: Io.Dir, name: names.Checked) Io.Dir.DeleteFileError!void {
    dir.deleteFile(io, name.bytes) catch |err| switch (err) {
        error.FileNotFound => {},
        else => |e| return e,
    };
}

fn makeDir(io: Io, dir: Io.Dir, sub_path: []const u8, shared: fs.Shared) Io.Dir.CreateDirPathError!void {
    fs.makeDirs(io, dir, sub_path, shared) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => |e| return e,
    };
}

/// Whether a transaction may change `name`: git's
/// `transaction_refname_valid`. Never a special ref, which is a file no
/// transaction owns. A new value only under a name `names.checkFormat`
/// takes, and beyond git a name of one level only when it is spelled as a
/// root ref: git writes `index`, `config` or `shallow` as a ref when a
/// stream names it, over the files of those names. A deletion under any
/// name `names.isSafe` takes, which is how a ref listed with a bad name is
/// removed.
fn isChangeableName(name: []const u8, deleting: bool) bool {
    if (names.isSpecial(name)) return false;
    if (deleting) return names.isSafe(name);
    if (!names.checkFormat(name, .{ .allow_onelevel = true })) return false;
    return std.mem.findScalar(u8, name, '/') != null or names.isRootRefSyntax(name);
}

/// Why a name found on the disk is no ref's: one git's
/// `refname_is_safe` still takes, or one that reaches out of the ref
/// directories.
fn badName(name: []const u8) Broken.Why {
    return if (names.isSafe(name)) .bad_name else .unsafe_name;
}

/// A name a ref can be read or written under: git's
/// `check_refname_format` with `REFNAME_ALLOW_ONELEVEL`.
/// Refuse a name that reaches another worktree's own refs,
/// `main-worktree/<name>` or `worktrees/<id>/<name>`: read from any
/// worktree, and written, ref or log, by a store opened in that one.
fn ownWorktree(name: []const u8) error{OtherWorktreeRef}!void {
    switch (names.parseWorktreeRef(name).owner) {
        .current, .shared => {},
        .main, .other => return error.OtherWorktreeRef,
    }
}

fn isRefName(name: []const u8) bool {
    return names.checkFormat(name, .{ .allow_onelevel = true });
}

/// What a log entry a transaction writes says.
pub const LogMessage = @import("value.zig").LogMessage;
const config_mod = @import("../config/config.zig");

/// A set of ref updates applied together.
///
/// `prepare` takes every lock and puts each new value in its lock, synced as
/// `core.fsync` asks; if any of that fails the whole thing rolls back and
/// nothing on the disk has changed. `commit` then installs each new value and
/// appends each log line. Those renames and appends are separate filesystem
/// operations, so a commit-time error is indeterminate and may have installed
/// a prefix; reread the affected refs before retrying. It holds a few
/// descriptors however many refs it changes: when they are more than a few, a
/// loose ref's lock is held by its file alone.
///
/// An update or a deletion goes through a symbolic ref to the ref at the end
/// of it, as git's does unless told `--no-deref`: moving `HEAD` while it
/// names `refs/heads/main` moves `refs/heads/main`, and both logs record it.
/// Moving the branch `HEAD` names, by its own name, records it in `HEAD`'s
/// log as well, because that is also what `HEAD` did. `EditOptions.no_deref`
/// changes the named ref itself, which is how `HEAD` is detached. A symbolic
/// new value always changes the named ref, as `git symbolic-ref` does.
///
/// Begun with a runner, it tells `reference-transaction` what git tells it:
/// `preparing` before any lock is taken, `prepared` once every lock is held
/// and checked, then `committed`. A hook that fails in either of the first
/// two refuses the transaction, which rolls back as it would for a held
/// lock, tells the hook `aborted` and is `HookRejected`. `abort` tells
/// `aborted` too, and so does a prepared transaction released before its
/// commit. A transaction that fails on its own account, a lock held or an
/// expected value not met, tells the hook no more.
///
/// With `allow_failure`, git's `REF_TRANSACTION_ALLOW_FAILURE`, an edit
/// refused for what it asks -- its expected value not met, its name in
/// conflict with a ref or with another edit, its loose ref's lock held by
/// another writer -- is left out and listed in `rejected`, in git's words,
/// and the rest go ahead; `reference-transaction` is still shown it, as git
/// shows it. A failure that is not the edit's own (a write failing, a
/// reftable stack's one lock held) still fails them all.
pub const Transaction = struct {
    pub const Error = ErrorNamespace.Error;

    store: *Store,
    gpa: Allocator,
    edits: std.ArrayList(Edit),
    /// Each edit's place in `edits`, by its name, which is in one alone.
    by_name: std.StringHashMapUnmanaged(usize) = .empty,
    /// The edits' places in the order of their names, once `prepare` has
    /// them all.
    sorted: std.ArrayList(usize) = .empty,
    /// How many edits the checks of their names have looked at, for a test
    /// that wants to see it grow with the transaction and no faster.
    compared: usize = 0,
    prepared: bool = false,
    finished: bool = false,
    /// The hooks to run, or `null` to run none: `Store.begin`'s.
    hooks: ?*hooks.Runner,
    /// Whether giving up now tells the hook `aborted`: while it is asked,
    /// and once the transaction is prepared.
    announced: bool = false,
    /// Whether the deletions' `packed-refs` step has a deletion and is owed
    /// its end.
    packed_announced: bool = false,
    /// The store's `objects`: peels a new value that is an annotated tag,
    /// for a reftable to record beside it, and makes what was written
    /// durable before a ref names it. `null` records the tag alone, which
    /// git reads as well, and syncs no object.
    peeler: ?*Peeler = null,
    /// What `prepare` took in a reftable repository.
    reftable: ?*stack_engine.Pending = null,
    /// `packed-refs.lock`, held from `prepare` to the end when a deletion
    /// removes a packed ref, as git holds it, and `packed-refs` as read
    /// under it: a concurrent `pack-refs` cannot slip a ref in between the
    /// read and the write.
    packed_lock: ?fs.LockFile = null,
    packed_lock_buffer: []u8 = &.{},
    packed_listing: ?Store.PackedListing = null,
    /// Whether a deleted ref is in `packed-refs`, which is then rewritten
    /// without it.
    packed_rewrite: bool = false,
    /// Refuse an edit alone for what it asks, rather than the whole
    /// transaction: git's `REF_TRANSACTION_ALLOW_FAILURE`.
    allow_failure: bool = false,
    /// How long `prepare` waits for a lock another writer holds.
    waits: undo.Waits = .configured,
    /// The edits `prepare` refused, in the order it refused them, when
    /// `allow_failure` is set.
    rejected: std.ArrayList(Rejected) = .empty,

    /// One ref's change.
    pub const Edit = value_mod.Edit;

    /// How one edit treats a symbolic ref.
    pub const EditOptions = struct {
        /// Change the named ref itself even when it is symbolic, rather than
        /// the ref it names: git's `--no-deref`.
        no_deref: bool = false,
        /// The text of this edit's log line, in place of the message
        /// `commit` is given, whose `who` and `policy` still apply: how one
        /// transaction logs each ref in its own words, as git's atomic
        /// fetch does. Collapsed as `commit`'s is.
        message: ?[]const u8 = null,
        /// Leave the expected value off the line `reference-transaction` is
        /// told, for an update git makes without expecting one: the edit is
        /// checked, and the hook reads what it reads from git.
        untold_old: bool = false,
    };

    /// Release the transaction, rolling back anything `prepare` took.
    pub fn deinit(tx: *Transaction, io: Io) void {
        tx.rollBack(io);
        for (tx.edits.items) |edit| {
            tx.gpa.free(edit.name);
            if (edit.message) |m| tx.gpa.free(m);
            if (edit.new) |new| switch (new) {
                .symbolic => |target| tx.gpa.free(target),
                .direct => {},
            };
        }
        tx.edits.deinit(tx.gpa);
        tx.by_name.deinit(tx.gpa);
        tx.sorted.deinit(tx.gpa);
        for (tx.rejected.items) |r| tx.gpa.free(r.detail);
        tx.rejected.deinit(tx.gpa);
        tx.* = undefined;
    }

    /// Point `name` at `new`, whatever it is now.
    pub fn update(tx: *Transaction, name: []const u8, new: Ref, expected: Expected) TransactionError!void {
        try tx.change(name, new, expected, .{});
    }

    /// Create `name`, which must not exist.
    pub fn create(tx: *Transaction, name: []const u8, new: Ref) TransactionError!void {
        try tx.change(name, new, .must_not_exist, .{});
    }

    /// Remove `name`.
    pub fn delete(tx: *Transaction, name: []const u8, expected: Expected) TransactionError!void {
        try tx.change(name, null, expected, .{});
    }

    /// Point `name` at `new`, or remove it when `new` is `null`, with the
    /// choice of whether a symbolic `name` is gone through.
    pub fn change(tx: *Transaction, name: []const u8, new: ?Ref, expected: Expected, options: EditOptions) TransactionError!void {
        try tx.add(name, new, expected);
        const added = &tx.edits.items[tx.edits.items.len - 1];
        added.deref = !options.no_deref;
        added.untold_old = options.untold_old;
        if (options.message) |m| added.message = try tx.gpa.dupe(u8, m);
    }

    /// A copy of `name`, a ref a symbolic chain reached, for an edit of its
    /// own, and the copy checked.
    fn ownName(tx: *Transaction, name: []const u8) TransactionError!struct { name: []const u8, ref: names.Checked } {
        const owned = try tx.gpa.dupe(u8, name);
        const ref = names.checked(owned, .ref) catch {
            tx.gpa.free(owned);
            return error.InvalidRefName;
        };
        return .{ .name = owned, .ref = ref };
    }

    fn add(tx: *Transaction, name: []const u8, new: ?Ref, expected: Expected) TransactionError!void {
        if (!isChangeableName(name, new == null)) return error.InvalidRefName;
        // The name as the store reaches it on the disk: `isChangeableName`
        // took it under the rule its use asks for.
        const use: names.Use = if (new == null) .file else .ref;
        try ownWorktree(name);
        tx.compared += 1;
        if (tx.by_name.contains(name)) return error.DuplicateEdit;
        const owned = try tx.gpa.dupe(u8, name);
        errdefer tx.gpa.free(owned);
        if (new) |value| if (value == .symbolic) {
            // git's `check_refname_format` on the target, and its rule that
            // `HEAD` names a ref under `refs/`: a repository whose `HEAD`
            // does not is one git no longer recognises.
            const target = value.symbolic;
            if (!isRefName(target)) return error.InvalidRefName;
            if (std.mem.eql(u8, name, "HEAD") and !std.mem.startsWith(u8, target, "refs/")) return error.InvalidRefName;
        };
        var stored_new: ?Ref = null;
        if (new) |value| {
            stored_new = switch (value) {
                .direct => |oid| .{ .direct = oid },
                .symbolic => |target| .{ .symbolic = try tx.gpa.dupe(u8, target) },
            };
        }
        errdefer if (stored_new) |value| if (value == .symbolic) tx.gpa.free(value.symbolic);
        const ref = names.checked(owned, use) catch return error.InvalidRefName;
        try tx.reserve(1);
        tx.place(.{ .name = owned, .ref = ref, .new = stored_new, .expected = expected });
    }

    /// Room for `count` more edits, so that `place` cannot fail.
    fn reserve(tx: *Transaction, count: usize) Allocator.Error!void {
        try tx.edits.ensureUnusedCapacity(tx.gpa, count);
        try tx.by_name.ensureUnusedCapacity(tx.gpa, std.math.cast(u32, count) orelse return error.OutOfMemory);
    }

    /// Add `edit`, whose name no edit has, in the room `reserve` made.
    fn place(tx: *Transaction, edit: Edit) void {
        tx.by_name.putAssumeCapacityNoClobber(edit.name, tx.edits.items.len);
        tx.edits.appendAssumeCapacity(edit);
    }

    fn orderPlaces(edits: []const Edit, a: usize, b: usize) bool {
        return std.mem.order(u8, edits[a].name, edits[b].name) == .lt;
    }

    /// Take every lock, check every expected value and write every new one
    /// into its lock.
    ///
    /// On any failure every lock taken so far is given up and the
    /// repository is exactly as it was.
    pub fn prepare(tx: *Transaction, io: Io) TransactionError!void {
        aegis.assert.invariant(!tx.prepared, "a transaction is prepared once");
        errdefer tx.rollBack(io);

        if (tx.hooks != null) {
            tx.announced = true;
            try tx.announce(io, .preparing);
            // A failure from here to `prepared` is the transaction's own,
            // of which git's `ref_transaction_prepare` tells the hook
            // nothing.
            tx.announced = false;
        }

        try tx.splitSymbolic(io);
        try tx.sorted.ensureTotalCapacity(tx.gpa, tx.edits.items.len);
        for (0..tx.edits.items.len) |at| tx.sorted.appendAssumeCapacity(at);
        try sorting.stable(usize, tx.gpa, tx.sorted.items, @as([]const Edit, tx.edits.items), orderPlaces);
        try tx.lockAndCheck(io);
    }

    /// `prepare` after the edits through symbolic refs are split: every
    /// lock taken and every expected value checked, then every name, in
    /// git's order -- what a lock meets on the disk, loose refs in the way
    /// or another edit's directory, as each lock is taken, and `packed-refs`
    /// and the other edits once all are held.
    fn lockAndCheck(tx: *Transaction, io: Io) TransactionError!void {
        errdefer tx.rollBack(io);
        if (tx.store.refFormat() == .reftable) {
            // One table under one lock: no `packed-refs` step to announce.
            try stack_engine.prepare(io, tx);
            try tx.checkSplitUnchanged(io);
            if (tx.hooks != null) {
                tx.announced = true;
                try tx.announce(io, .prepared);
            }
            tx.prepared = true;
            return;
        }

        // The edits creating a ref, checked against `packed-refs` and the
        // other edits once every lock is held: git's `refnames_to_check`.
        var to_check: std.ArrayList(usize) = .empty;
        defer to_check.deinit(tx.gpa);
        // What one of many refs holds open does not grow with it: each lock
        // is closed as soon as its value is in it.
        const closing = tx.edits.items.len > value_mod.max_open_locks;
        for (0..tx.edits.items.len) |i| {
            try tx.lockEdit(io, i, &to_check);
            if (closing) if (tx.edits.items[i].lock) |*lock| try lock.close(io);
        }
        for (to_check.items) |i| {
            const detail = try tx.conflict(io, i, .packed_only) orelse continue;
            defer tx.gpa.free(detail);
            try value_mod.reject(tx, i, .name_conflict, "{s}", .{detail});
        }
        try tx.checkSplitUnchanged(io);
        try tx.lockPackedForDeletions(io);
        if (tx.hooks != null) {
            // git's files backend removes deleted refs from `packed-refs` in
            // a transaction of its own, which the hook hears about too: it
            // is prepared, and later committed, when a deleted ref is
            // packed, and given up at once when none is. A hook that refuses
            // it is told of that one's end alone.
            if (tx.packed_announced) {
                if (tx.packed_rewrite) {
                    try tx.announceAs(io, .preparing, true);
                    try tx.announceAs(io, .prepared, true);
                } else {
                    tx.packed_announced = false;
                    tx.announceSettled(io, .aborted, true);
                }
            }
            tx.announced = true;
            try tx.announce(io, .prepared);
        }
        tx.prepared = true;
    }

    /// The edit at `i`, locked, checked, and its new value in its lock: git's
    /// `lock_ref_for_update`. One refused alone is left out, and one creating
    /// a ref goes into `to_check`.
    fn lockEdit(tx: *Transaction, io: Io, i: usize, to_check: *std.ArrayList(usize)) TransactionError!void {
        const edit = &tx.edits.items[i];
        const dir = tx.store.dirFor(edit.name);
        const own = edit.via == null;
        if (own and edit.new != null) {
            // A loose ref where a directory of this one would be, or
            // a directory where this one would be that holds anything:
            // git's `lock_raw_ref` failing to make the directory, or
            // finding one in the ref's place that is not empty; an
            // empty one, which refs since gone were in, it removes.
            const in_way = try looseParent(io, dir, edit.name) or !try fs.removeEmptyTree(io, dir, edit.name);
            if (in_way) {
                const detail = try tx.conflict(io, i, .loose_and_packed) orelse return error.RefNameConflict;
                defer tx.gpa.free(detail);
                try value_mod.reject(tx, i, .name_conflict, "cannot lock ref '{s}': {s}", .{ value_mod.originalName(tx, i), detail });
                return;
            }
        }
        edit.lock_buffer = try tx.gpa.alloc(u8, 4096);
        edit.lock = tx.store.lockRef(tx.gpa, io, edit.name, edit.lock_buffer, tx.waits) catch |err| {
            // git's `lock_raw_ref`: a lock file that is there is one
            // ref's refusal.
            if (err != error.LockHeld or !own or !tx.allow_failure) return err;
            try value_mod.reject(tx, i, .create_exists, "cannot lock ref '{s}': another writer holds its lock", .{value_mod.originalName(tx, i)});
            return;
        };
        // A ref only logged through is held, not checked.
        if (!own) return;

        // Read without a check of the name, which a deletion need only
        // have safe.
        const current = if (try tx.store.readUnchecked(tx.gpa, io, edit.ref)) |found| found.value else null;
        var current_oid: ?Oid = null;
        if (current) |value| {
            switch (value) {
                .direct => |oid| current_oid = oid,
                .symbolic => |target| {
                    defer tx.gpa.free(target);
                    // A symbolic ref's own value is not an object name;
                    // an expected-value check on it is a check on what
                    // it resolves to: nothing, where that ref is broken,
                    // which keeps no one from giving this one another
                    // target or from deleting it.
                    if (try tx.store.resolveUnbroken(tx.gpa, io, target)) |resolved| {
                        tx.gpa.free(resolved.name);
                        current_oid = resolved.oid;
                    }
                },
            }
        }
        edit.old = current_oid;
        // One that replaces a packed ref takes its value away, the same or
        // not.
        edit.unchanged = !edit.replaces and value_mod.isUnchanged(current, edit.new);
        if (!try value_mod.checkExpected(tx, i, current != null, current_oid)) return;
        if (edit.new != null and current == null) try to_check.append(tx.gpa, i);
        if (edit.unpacks()) {
            edit.in_packed_step = true;
            tx.packed_announced = tx.hooks != null;
        }
        try writeValue(edit, io);
    }

    /// The symbolic refs `splitSymbolic` went through, read again now that
    /// their locks are held: each still names the next ref of its chain,
    /// and the ref at the end is still not symbolic. git reads them under
    /// their locks; a `HEAD` a concurrent checkout retargeted in between
    /// would otherwise have the branch it left moved. A `HEAD` that only
    /// `follows` a branch moved by its own name is no part of what the
    /// caller asked: once it names another, the move is not `HEAD`'s to log.
    fn checkSplitUnchanged(tx: *Transaction, io: Io) TransactionError!void {
        for (tx.edits.items) |*e| {
            const own_new_symbolic = if (e.new) |n| n == .symbolic else false;
            if (e.via == null and (!e.deref or own_new_symbolic)) continue;
            const own = try tx.store.readOwnValue(tx.gpa, io, e.ref);
            const target = if (own) |value| switch (value) {
                .symbolic => |t| t,
                .direct => null,
            } else null;
            defer if (target) |t| tx.gpa.free(t);
            const at = e.via orelse {
                if (target != null) return error.ExpectedValueMismatch;
                continue;
            };
            if (e.follows) {
                e.rejected = target == null or !std.mem.eql(u8, target.?, tx.edits.items[at].name);
                continue;
            }
            const next = target orelse return error.ExpectedValueMismatch;
            // The end of the chain, or another ref on the way to it.
            const met = tx.by_name.get(next) orelse return error.ExpectedValueMismatch;
            if (met != at and tx.edits.items[met].via != at) return error.ExpectedValueMismatch;
        }
    }

    /// git's `files_transaction_prepare`: a deletion takes
    /// `packed-refs.lock` and reads the file under it, and whether each
    /// deleted ref is in it decides whether the file is rewritten -- a ref
    /// that is loose and packed at once is deleted from both, or the packed
    /// value comes back. When no deleted ref is packed the file is left as
    /// it is and the lock is still held to the end, as git holds it, so a
    /// `pack-refs` cannot pack a ref this is deleting.
    fn lockPackedForDeletions(tx: *Transaction, io: Io) TransactionError!void {
        if (!tx.hasDeletions()) return;
        tx.packed_lock_buffer = try tx.gpa.alloc(u8, 64 * 1024);
        tx.packed_lock = try tx.store.lockPacked(io, tx.packed_lock_buffer, tx.waits);
        tx.packed_listing = try tx.store.readPacked(tx.gpa, io);
        for (tx.edits.items) |*edit| {
            if (!edit.unpacks()) continue;
            edit.was_packed = tx.packed_listing.?.find(edit.name) != null;
            tx.packed_rewrite = tx.packed_rewrite or edit.was_packed;
        }
    }

    fn releasePackedLock(tx: *Transaction, io: Io) void {
        if (tx.packed_lock) |*lock| {
            lock.deinit(io);
            tx.packed_lock = null;
        }
        if (tx.packed_listing) |*listing| {
            listing.deinit();
            tx.packed_listing = null;
        }
        if (tx.packed_lock_buffer.len != 0) {
            tx.gpa.free(tx.packed_lock_buffer);
            tx.packed_lock_buffer = &.{};
        }
    }

    /// Which refs `conflict` holds an edit's name against.
    const Existing = enum { loose_and_packed, packed_only };

    /// git's `refs_verify_refname_available` for the edit at `index`: its
    /// name cannot be written while a ref exists at one of its parents
    /// (`refs/heads/a` for `refs/heads/a/b`) or below it (`refs/heads/c/d`
    /// for `refs/heads/c`), or while another edit of this transaction,
    /// short of those refused, is to write one there. git's words for the
    /// first conflict found, owned, or `null` when there is none.
    fn conflict(tx: *Transaction, io: Io, index: usize, existing: Existing) TransactionError!?[]u8 {
        const name = tx.edits.items[index].name;
        const dir = tx.store.dirFor(name);
        var end: usize = 0;
        while (std.mem.findScalarPos(u8, name, end + 1, '/')) |slash| : (end = slash) {
            const parent = name[0..slash];
            if (std.mem.findScalar(u8, parent, '/') == null) continue;
            const found = switch (existing) {
                .loose_and_packed => try isLooseFile(io, dir, parent),
                .packed_only => false,
            } or try tx.store.readPackedOne(io, parent) != null;
            if (found) return try tx.gpa.print("'{s}' exists; cannot create '{s}'", .{ parent, name });
            if (value_mod.otherEdit(tx, index, parent, false)) |other| return try tx.gpa.print("cannot process '{s}' and '{s}' at the same time", .{ name, other });
        }
        const folder = try tx.gpa.print("{s}/", .{name});
        defer tx.gpa.free(folder);
        switch (existing) {
            .loose_and_packed => {
                var listing = try tx.store.list(tx.gpa, io, folder);
                defer listing.deinit();
                var first: ?[]const u8 = if (listing.entries.len != 0) listing.entries[0].name else null;
                if (listing.broken.len != 0 and (first == null or std.mem.order(u8, listing.broken[0].name, first.?) == .lt)) first = listing.broken[0].name;
                if (first) |found| return try tx.gpa.print("'{s}' exists; cannot create '{s}'", .{ found, name });
            },
            .packed_only => {
                var held = try tx.store.acquirePacked(io);
                defer held.release(io);
                const listing = held.listing;
                const from = std.sort.lowerBound(Store.PackedEntry, listing.entries, folder, Store.orderPrefix);
                if (from < listing.entries.len and std.mem.startsWith(u8, listing.entries[from].name, folder))
                    return try tx.gpa.print("'{s}' exists; cannot create '{s}'", .{ listing.entries[from].name, name });
            },
        }
        if (value_mod.otherEdit(tx, index, name, true)) |other| return try tx.gpa.print("cannot process '{s}' and '{s}' at the same time", .{ name, other });
        return null;
    }

    fn hasDeletions(tx: *const Transaction) bool {
        for (tx.edits.items) |e| {
            if (e.unpacks()) return true;
        }
        return false;
    }

    /// git's `split_symref_update` and `split_head_update`. An edit through
    /// a symbolic ref moves to the ref at the end of the chain, and every
    /// symbolic ref on the way keeps only its log line; a branch `HEAD`
    /// names, moved by its own name, gives `HEAD` a log line too.
    fn splitSymbolic(tx: *Transaction, io: Io) TransactionError!void {
        const given = tx.edits.items.len;
        for (0..given) |i| {
            const e = tx.edits.items[i];
            if (!e.deref) continue;
            if (e.new) |n| if (n == .symbolic) continue;

            // The edit's own name, then each target read, which the chain
            // owns.
            var chain: std.ArrayList([]const u8) = .empty;
            defer {
                for (chain.items, 0..) |name, at| if (at != 0) tx.gpa.free(name);
                chain.deinit(tx.gpa);
            }
            try chain.append(tx.gpa, e.name);
            while (true) {
                if (chain.items.len > max_symbolic_depth + 1) return error.SymbolicRefLoop;
                const at = chain.items[chain.items.len - 1];
                // The edit's own name was checked for its use as it was
                // added: a deletion's need only be safe. A target read from
                // a file is checked before it is followed.
                const at_ref = if (chain.items.len == 1) e.ref else names.checked(at, .ref) catch return error.InvalidRefName;
                const found = (try tx.store.readOwnValue(tx.gpa, io, at_ref)) orelse break;
                switch (found) {
                    .direct => break,
                    .symbolic => |target| {
                        errdefer tx.gpa.free(target);
                        if (!isRefName(target)) return error.InvalidRefName;
                        for (chain.items) |seen| {
                            if (std.mem.eql(u8, seen, target)) return error.SymbolicRefLoop;
                        }
                        try chain.append(tx.gpa, target);
                    },
                }
            }
            if (chain.items.len == 1) continue;

            const final = chain.items[chain.items.len - 1];
            if (tx.by_name.contains(final)) return error.DuplicateEdit;
            // Room first: a copied name is the edit's as soon as it is made.
            try tx.reserve(chain.items.len - 1);
            const target_at = tx.edits.items.len;
            const final_name = try tx.ownName(final);
            // Its words go with the edit, which every log line on the way
            // takes them from.
            tx.edits.items[i].message = null;
            tx.place(.{
                .name = final_name.name,
                .ref = final_name.ref,
                .new = e.new,
                .expected = e.expected,
                .message = e.message,
                .untold_old = e.untold_old,
                .origin = i,
            });
            tx.edits.items[i].via = target_at;
            tx.edits.items[i].expected = .any;
            for (chain.items[1 .. chain.items.len - 1]) |middle| {
                if (tx.by_name.contains(middle)) return error.DuplicateEdit;
                const middle_name = try tx.ownName(middle);
                tx.place(.{
                    .name = middle_name.name,
                    .ref = middle_name.ref,
                    .new = e.new,
                    .expected = .any,
                    .via = target_at,
                });
            }
        }

        // The branch `HEAD` names, moved by its own name.
        if (tx.by_name.contains("HEAD")) return;
        const head = (try tx.store.readOwnValue(tx.gpa, io, names.head)) orelse return;
        const branch = switch (head) {
            .direct => return,
            .symbolic => |target| target,
        };
        defer tx.gpa.free(branch);
        const at = tx.by_name.get(branch) orelse return;
        const e = tx.edits.items[at];
        if (e.via != null) return;
        if (e.new) |n| if (n == .symbolic) return;
        try tx.reserve(1);
        tx.place(.{
            .name = try tx.gpa.dupe(u8, "HEAD"),
            .ref = names.head,
            .new = e.new,
            .expected = .any,
            .via = at,
            .follows = true,
        });
    }

    /// Tell `reference-transaction` where the transaction is. The old value
    /// on each line is the one the edit expected, or zero when it expected
    /// none or any or asked to leave it off, which is what git writes.
    fn announce(tx: *Transaction, io: Io, state: hooks.Runner.TransactionState) hooks.Error!void {
        return tx.announceAs(io, state, false);
    }

    /// Tell the hook a transaction is settled, `committed` or `aborted`, with
    /// the lines `announceAs` writes. As git's `run_transaction_hook` for a
    /// settled state, the hook's failure changes nothing: the refs moved, or
    /// stayed. A cancel that lands in the hook is put back for the task's
    /// next cancelation point rather than lost.
    fn announceSettled(tx: *Transaction, io: Io, state: hooks.Runner.TransactionState, packed_step: bool) void {
        tx.announceAs(io, state, packed_step) catch |err| switch (err) {
            error.Canceled => io.recancel(),
            else => {},
        };
    }

    /// With `packed`, the lines of the `packed-refs` step: one per deleted
    /// ref, with no old value and no new one.
    fn announceAs(tx: *Transaction, io: Io, state: hooks.Runner.TransactionState, packed_step: bool) hooks.Error!void {
        const runner = tx.hooks orelse return;
        var lines: std.ArrayList(hooks.Runner.RefUpdate) = .empty;
        defer lines.deinit(tx.gpa);
        for (tx.edits.items) |edit| {
            // A ref only logged through is not an update of its own, and git
            // leaves it off the hook's lines.
            if (edit.via != null) continue;
            if (packed_step) {
                if (edit.in_packed_step) try lines.append(tx.gpa, .{ .old = null, .new = null, .name = edit.name });
                continue;
            }
            try lines.append(tx.gpa, .{
                .old = switch (edit.expected) {
                    .matches => |oid| if (edit.untold_old) null else .{ .oid = oid },
                    else => null,
                },
                .new = if (edit.replaces) null else if (edit.new) |new| switch (new) {
                    .direct => |oid| .{ .oid = oid },
                    .symbolic => |target| .{ .symbolic = target },
                } else null,
                .name = edit.name,
            });
        }
        _ = try runner.referenceTransaction(io, tx.store.objectFormat(), state, lines.items);
    }

    /// Write every new value, and append a log line for each where the
    /// policy asks for one. After a power cut a reftable has the new values
    /// once this has returned, where `core.fsync` covers references; a ref in
    /// a file of its own may be the old one, since its bytes are synced and
    /// its name is not, as git leaves it.
    ///
    /// A cancel ends it, and `prepare`, which waits for the locks and runs
    /// the hook, before any ref has moved. From the first one's move until
    /// the last one's a cancel waits, and is kept for the task's next
    /// cancelation point: `error.Canceled` says that nothing has moved.
    ///
    /// Another error after installation begins may leave a committed prefix;
    /// callers must reread every affected ref. `PublishedNotDurable` is
    /// none of those: every ref has moved, the hook has heard `committed`,
    /// and only whether the move outlasts a power cut is not known. While a
    /// command of several steps runs over this store, or over one it is a
    /// `sibling` of, the command returns that error in place of this, last;
    /// of commands beside each other the last to end does. In a
    /// reftable every ref of a stack moves at once, when its list is
    /// replaced, and a compaction after it that fails is no error of the
    /// transaction's.
    ///
    /// A deletion also removes the ref from `packed-refs`, because a packed
    /// entry left behind is a ref that comes back, and removes the ref's
    /// log, as git's files backend does: a log with no ref is one a later
    /// ref of the same name would inherit. Directories left empty under
    /// `refs/<kind>/` and `logs/refs/<kind>/` go too.
    pub fn commit(tx: *Transaction, io: Io, log: ?LogMessage) TransactionError!void {
        if (!tx.prepared) try tx.prepare(io);
        aegis.assert.invariant(!tx.finished, "a finished transaction is not committed again");
        try tx.syncObjects(io);
        // Of a commit that fails once it is under way git tells the hook
        // nothing, neither end being true of it.
        tx.announced = false;

        if (tx.store.refFormat() == .reftable) {
            const moved = stack_engine.commit(io, tx, log);
            moved catch |err| if (err != error.PublishedNotDurable) return err;
            tx.finished = true;
            tx.releaseLocks(io);
            if (tx.hooks != null) tx.announceSettled(io, .committed, false);
            return durability.settled(tx.store, moved);
        }

        // git's `files_transaction_finish`: updates first, so what they
        // reference stays referenced; then each deleted ref's log, then its
        // packed entry, then its loose file, each while its lock is held,
        // so a writer waiting on a lock never has its ref removed after it.
        // A hook between or after them can be canceled: `announceSettled`
        // puts the cancel back.
        try tx.moveRefs(io, log);
        if (tx.packed_announced) {
            tx.packed_announced = false;
            tx.announceSettled(io, .committed, true);
        }
        try tx.removeLoose(io);

        tx.finished = true;
        tx.releaseLocks(io);
        // With the locks gone, the directories the deleted logs were in go,
        // as git's cleanup removes them.
        for (tx.edits.items) |edit| {
            if (edit.via != null or edit.new != null or edit.rejected) continue;
            removeEmptyLogParents(io, tx.store.dirFor(edit.name), edit.ref);
        }
        // The refs have moved; a hook failing now changes nothing, and its
        // status is not an error of the transaction's.
        if (tx.hooks != null) tx.announceSettled(io, .committed, false);
    }

    /// Every update in place, and the logs and packed entries of the deleted
    /// refs gone, with cancels held off.
    fn moveRefs(tx: *Transaction, io: Io, log: ?LogMessage) TransactionError!void {
        const protection = io.swapCancelProtection(.blocked);
        defer _ = io.swapCancelProtection(protection);
        try tx.install(io, log);
        for (tx.edits.items) |edit| {
            if (edit.via != null or edit.new != null or edit.rejected) continue;
            try reflog.delete(tx.gpa, io, tx.store.dirFor(edit.name), edit.name);
        }
        if (tx.packed_rewrite) try tx.removeFromPacked(io);
    }

    /// The loose files of the deleted refs gone, with cancels held off.
    fn removeLoose(tx: *Transaction, io: Io) TransactionError!void {
        const protection = io.swapCancelProtection(.blocked);
        defer _ = io.swapCancelProtection(protection);
        for (tx.edits.items) |edit| {
            if (edit.via != null or edit.new != null or edit.rejected) continue;
            tx.store.dirFor(edit.name).deleteFile(io, edit.name) catch |err| switch (err) {
                // Packed alone, a directory of other refs, or one they were
                // in, at its name.
                error.FileNotFound, error.IsDir => {},
                else => |e| return e,
            };
        }
    }

    /// The objects written before this transaction, durable before the first
    /// ref that could name one is: a crash keeps a ref only with what it
    /// names. A transaction that names no object owes them nothing.
    fn syncObjects(tx: *Transaction, io: Io) TransactionError!void {
        const written = tx.peeler orelse return;
        for (tx.edits.items) |edit| {
            if (edit.rejected) continue;
            const new = edit.new orelse continue;
            if (new == .direct) return written.sync(io);
        }
    }

    /// Put `edit`'s new value into its ref's lock, synced as `core.fsync`
    /// asks, as git's `write_ref_to_lockfile` does, so a disk that cannot
    /// take one says so before any ref has moved.
    fn writeValue(edit: *Edit, io: Io) TransactionError!void {
        // Its lock is given up with the rest, the file as it was.
        if (edit.unchanged) return;
        const new = edit.new orelse return;
        const lock = &edit.lock.?;
        var hex: [hash.max_hex_len]u8 = undefined;
        switch (new) {
            .direct => |oid| try lock.print("{s}\n", .{oid.hex(&hex)}),
            .symbolic => |target| try lock.print("ref: {s}\n", .{target}),
        }
        try lock.settle(io);
    }

    /// Each update in order: its log line, then its value in the ref's
    /// place, which lets its lock go. git writes a log only under its ref's
    /// lock, and rewrites one under it too, so no other writer's line comes
    /// between the two and none is written over; a ref only logged through
    /// has its lock until the end.
    fn install(tx: *Transaction, io: Io, log: ?LogMessage) TransactionError!void {
        const shared = if (log) |message| try reflog.normalizeMessage(tx.gpa, message.message) else null;
        defer if (shared) |text| tx.gpa.free(text);
        for (tx.edits.items) |*edit| {
            if (value_mod.leftOut(tx.edits.items, edit.*)) continue;
            // A deleted ref's log goes with it, and one that already held
            // the value gains no line.
            if (edit.via == null and (edit.new == null or edit.unchanged)) continue;
            const dir = tx.store.dirFor(edit.name);
            // A directory another writer's lock made at the ref's name since
            // `prepare`, as git's `commit_ref` looks again.
            if (edit.via == null and !try fs.removeEmptyTree(io, dir, edit.name)) return error.RefNameConflict;
            if (log) |message| try tx.logEdit(io, edit, message, shared.?);
            if (edit.via != null) continue;
            if (edit.new.? == .symbolic and tx.store.preferSymlinkRefs()) try installLink(edit, io, dir) else try edit.lock.?.commit(io);
            edit.installed = true;
        }
    }

    /// The symbolic ref of `edit` made a link to its target's name, its lock
    /// given up with the rest; where no link can be made, the text after all.
    /// The ref is removed before the link is made: a cancel, which waits
    /// here, never leaves it gone.
    fn installLink(edit: *Edit, io: Io, dir: Io.Dir) TransactionError!void {
        if (!symlinkRef(io, dir, edit.name, edit.new.?.symbolic)) try edit.lock.?.commit(io);
    }

    /// The line `edit` adds to its ref's log where the policy asks for one,
    /// `shared` the transaction's own words, collapsed.
    fn logEdit(tx: *Transaction, io: Io, edit: *const Edit, message: LogMessage, shared: []const u8) TransactionError!void {
        const dir = tx.store.dirFor(edit.name);
        if (!reflog.shouldLog(message.policy, edit.name, try reflog.exists(tx.gpa, io, dir, edit.name))) return;
        const zero = Oid.zero(tx.store.objectFormat());
        // A ref logged through records what the ref at the end of it did.
        const source = if (edit.via) |at| &tx.edits.items[at] else edit;
        const new = switch (source.new orelse Ref{ .direct = zero }) {
            .direct => |oid| oid,
            // A symbolic ref's log records what it resolves to, and git
            // writes no line where that is nothing, an unborn branch.
            .symbolic => |target| try tx.resolveNew(io, target) orelse return,
        };
        // An edit's own words, or the transaction's.
        const own = if (source.message) |m| try reflog.normalizeMessage(tx.gpa, m) else null;
        defer if (own) |text| tx.gpa.free(text);
        try reflog.append(tx.gpa, io, dir, .{ .ref = edit.name, .old = source.old orelse zero, .new = new, .who = message.who, .message = own orelse shared, .shared = tx.store.sharedPermissions(), .sync = tx.store.referenceSync() });
    }

    /// The object `name` resolves to once the transaction is in place, its
    /// own new values before what the store holds; `null` where git's
    /// `refs_resolve_ref_unsafe` finds none, a chain that ends at no ref,
    /// comes back to itself or meets one that cannot be read.
    fn resolveNew(tx: *Transaction, io: Io, name: []const u8) TransactionError!?Oid {
        var owned: ?[]const u8 = null;
        defer if (owned) |text| tx.gpa.free(text);
        var current = name;
        for (0..max_symbolic_depth + 1) |_| {
            const pending: ?Ref = if (tx.by_name.get(current)) |at| own: {
                const e = &tx.edits.items[at];
                if (e.via != null or e.rejected) break :own null;
                break :own e.new orelse return null;
            } else null;
            const found = pending orelse (tx.store.read(tx.gpa, io, current) catch |err| switch (err) {
                error.InvalidRefName, error.MalformedRef => return null,
                else => |e| return e,
            }) orelse return null;
            switch (found) {
                .direct => |oid| return oid,
                .symbolic => |target| {
                    if (pending == null) {
                        if (owned) |text| tx.gpa.free(text);
                        owned = target;
                    }
                    current = target;
                },
            }
        }
        return null;
    }

    /// Rewrite `packed-refs` without the deleted refs, from the file as it
    /// was read under the lock `prepare` took, through that lock.
    fn removeFromPacked(tx: *Transaction, io: Io) TransactionError!void {
        const listing = &tx.packed_listing.?;
        var deleted: std.ArrayList([]const u8) = .empty;
        defer deleted.deinit(tx.gpa);
        for (tx.edits.items) |e| {
            if (e.unpacks()) try deleted.append(tx.gpa, e.name);
        }
        order.bytes([]const u8, deleted.items);
        var kept: std.ArrayList(Store.PackedEntry) = .empty;
        defer kept.deinit(tx.gpa);
        try kept.ensureTotalCapacity(tx.gpa, listing.entries.len);
        for (listing.entries) |entry| {
            const at = std.sort.lowerBound([]const u8, deleted.items, entry.name, orderName);
            if (at < deleted.items.len and std.mem.eql(u8, deleted.items[at], entry.name)) continue;
            kept.appendAssumeCapacity(entry);
        }
        try tx.store.writePackedLocked(io, &tx.packed_lock.?, kept.items);
    }

    fn orderName(name: []const u8, item: []const u8) std.math.Order {
        return std.mem.order(u8, name, item);
    }

    /// Give up, leaving the repository exactly as it was, and tell
    /// `reference-transaction` `aborted`, of a transaction not yet prepared
    /// as of one that is: git's `ref_transaction_abort`. `deinit` gives up
    /// one not yet prepared without a word, as git frees one.
    pub fn abort(tx: *Transaction, io: Io) void {
        if (tx.hooks != null and !tx.finished) tx.announced = true;
        tx.rollBack(io);
    }

    /// Give up what is held, and tell the hook of the end it is owed.
    fn rollBack(tx: *Transaction, io: Io) void {
        // Each lock is an optional owner that its release clears, so what is
        // still held is given up here whether or not the transaction
        // finished: nothing rests on `finished` meaning the locks are gone.
        tx.releaseLocks(io);
        if (tx.finished) return;
        tx.finished = true;
        if (tx.packed_announced) {
            tx.packed_announced = false;
            tx.announceSettled(io, .aborted, true);
        }
        if (tx.announced) tx.announceSettled(io, .aborted, false);
    }

    /// Every lock let go, then the directories they were in where that
    /// leaves them empty: above a deleted ref, and above one that was
    /// locked and never written.
    fn releaseLocks(tx: *Transaction, io: Io) void {
        stack_engine.releasePending(io, tx);
        tx.releasePackedLock(io);
        for (tx.edits.items) |*edit| {
            if (edit.lock) |*lock| {
                lock.deinit(io);
                edit.lock = null;
            }
        }
        for (tx.edits.items) |*edit| {
            if (edit.lock_buffer.len == 0) continue;
            tx.gpa.free(edit.lock_buffer);
            edit.lock_buffer = &.{};
            if (!edit.installed) removeEmptyParents(io, tx.store.dirFor(edit.name), edit.ref);
        }
    }
};

/// Whether `path` in `dir` is a file: a loose ref, which no ref below it
/// can share a path with.
fn isLooseFile(io: Io, dir: Io.Dir, path: []const u8) TransactionError!bool {
    const stat = fs.statFollowing(io, dir, path) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return false,
        else => |e| return e,
    };
    return stat.kind != .directory;
}

/// Whether a loose ref is where a directory of `name`'s would be: a file
/// at one of its parents.
fn looseParent(io: Io, dir: Io.Dir, name: []const u8) TransactionError!bool {
    var parent = std.Io.Dir.path.dirnamePosix(name);
    while (parent) |p| : (parent = std.Io.Dir.path.dirnamePosix(p)) {
        if (std.mem.findScalar(u8, p, '/') == null) break;
        if (try isLooseFile(io, dir, p)) return true;
    }
    return false;
}

/// Remove the directories above `ref` in `dir` that are left empty, down
/// to but not including `refs/<kind>/`, which git keeps. The first that
/// will not go, not empty or not there, ends it; a cancel that lands is put
/// back for the task's next cancelation point.
fn removeEmptyParents(io: Io, dir: Io.Dir, ref: names.Checked) void {
    var current = ref.bytes;
    while (std.Io.Dir.path.dirnamePosix(current)) |parent| {
        if (std.mem.count(u8, parent, "/") < 2) return;
        dir.deleteDir(io, parent) catch |err| switch (err) {
            error.Canceled => return io.recancel(),
            else => return,
        };
        current = parent;
    }
}

/// `removeEmptyParents` for `ref`'s log, under `logs/` in `dir`, down to
/// but not including `logs/refs/<kind>/`.
fn removeEmptyLogParents(io: Io, dir: Io.Dir, ref: names.Checked) void {
    var logs = dir.openDir(io, "logs", .{}) catch |err| switch (err) {
        error.Canceled => return io.recancel(),
        else => return,
    };
    defer logs.close(io);
    removeEmptyParents(io, logs, ref);
}

test "a loose ref is written, read and resolved" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var held_store = fs.OwnedDir.init(try tmp.dir.openDir(io, ".", .{ .iterate = true }));
    defer held_store.deinit(io);
    var store: Store = try .init(gpa, .sha1, held_store.borrow().*, held_store.borrow().*, .{});
    defer store.deinit();
    const oid = try Oid.parse(.sha1, &@as([40]u8, @splat('1')));

    var tx = store.begin(gpa, null);
    defer tx.deinit(io);
    try tx.create("refs/heads/main", .{ .direct = oid });
    try tx.update("HEAD", .{ .symbolic = "refs/heads/main" }, .any);
    try tx.commit(io, .{
        .who = .{ .name = "Ada", .email = "a@b", .when_secs = 1, .offset_minutes = 0 },
        .message = "commit: first",
    });

    const found = (try store.read(gpa, io, "refs/heads/main")).?;
    try std.testing.expect(found.direct.eql(oid));

    const resolved = (try store.head(gpa, io)).?;
    defer gpa.free(resolved.name);
    try std.testing.expectEqualStrings("refs/heads/main", resolved.name);
    try std.testing.expect(resolved.oid.eql(oid));

    const branch = (try store.currentBranch(gpa, io)).?;
    defer gpa.free(branch);
    try std.testing.expectEqualStrings("main", branch);

    // Both refs got a log: git writes HEAD's as well as the branch's.
    var log = try reflog.read(gpa, io, tmp.dir, "refs/heads/main", .sha1);
    defer log.deinit();
    try expect.equal(@as(usize, 1), log.entries.len);
    var head_log = try reflog.read(gpa, io, tmp.dir, "HEAD", .sha1);
    defer head_log.deinit();
    try expect.equal(@as(usize, 1), head_log.entries.len);
}

test "loose refs, root refs and logs are listed where the filesystem gives no entry its kind" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try create(io, tmp.dir, .files, .{});
    var held_store = fs.OwnedDir.init(try tmp.dir.openDir(io, ".", .{ .iterate = true }));
    defer held_store.deinit(io);
    var store: Store = try .init(gpa, .sha1, held_store.borrow().*, held_store.borrow().*, .{});
    defer store.deinit();
    const oid = try Oid.parse(.sha1, &@as([40]u8, @splat('1')));
    var tx = store.begin(gpa, null);
    defer tx.deinit(io);
    try tx.update("HEAD", .{ .symbolic = "refs/heads/main" }, .any);
    try tx.create("refs/heads/main", .{ .direct = oid });
    try tx.create("refs/heads/topic/deep", .{ .direct = oid });
    try tx.commit(io, .{ .who = .{ .name = "Ada", .email = "a@b", .when_secs = 1, .offset_minutes = 0 }, .message = "first" });

    var unknown: testing_io.UnknownKinds = .init(io, .{});
    var listing = try store.list(gpa, unknown.io(), "refs/");
    defer listing.deinit();
    try expect.equal(@as(usize, 2), listing.entries.len);
    try std.testing.expectEqualStrings("refs/heads/main", listing.entries[0].name);
    try std.testing.expectEqualStrings("refs/heads/topic/deep", listing.entries[1].name);
    var roots = try store.root().list(gpa, unknown.io());
    defer roots.deinit();
    try expect.equal(@as(usize, 1), roots.entries.len);
    try std.testing.expectEqualStrings("HEAD", roots.entries[0].name);
    var arena_instance: std.heap.ArenaAllocator = .init(gpa);
    defer arena_instance.deinit();
    const logged = try store.logNames(gpa, arena_instance.allocator(), unknown.io(), .{});
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{ "HEAD", "refs/heads/main", "refs/heads/topic/deep" }), logged);
}

test "a log is reached only under a ref's name, never a path out of the ref directories" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var held_store = fs.OwnedDir.init(try tmp.dir.openDir(io, ".", .{ .iterate = true }));
    defer held_store.deinit(io);
    var store: Store = try .init(gpa, .sha1, held_store.borrow().*, held_store.borrow().*, .{});
    defer store.deinit();
    for ([_][]const u8{ "worktrees/../../HEAD", "worktrees/x/../../../HEAD", "refs/heads/../../config", "/etc/passwd" }) |name| {
        try expect.failure(error.InvalidRefName, store.readLog(gpa, io, name));
        try expect.failure(error.InvalidRefName, store.logExists(gpa, io, name));
    }
}

test "preparing an existing symbolic ref releases every parsed target" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "refs/heads");
    try tmp.dir.writeFile(io, .{ .sub_path = "HEAD", .data = "ref: refs/heads/main\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "refs/heads/main", .data = @as([40]u8, @splat('1')) ++ "\n" });

    var safe_allocator: std.heap.SafeAllocator = .init(std.heap.page_allocator, .{});
    const gpa = safe_allocator.allocator();
    {
        var held_store = fs.OwnedDir.init(try tmp.dir.openDir(io, ".", .{ .iterate = true }));
        defer held_store.deinit(io);
        var store: Store = try .init(gpa, .sha1, held_store.borrow().*, held_store.borrow().*, .{});
        defer store.deinit();
        var tx = store.begin(gpa, null);
        defer tx.deinit(io);
        try tx.update("HEAD", .{ .symbolic = "refs/heads/next" }, .any);
        try tx.prepare(io);
    }
    try expect.equal(0, safe_allocator.deinit());
}

test "a transaction short of memory at any allocation fails by name and lets go of everything it took" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const one = try Oid.parse(.sha1, &@as([40]u8, @splat('1')));
    try tmp.dir.createDirPath(io, "refs/heads");
    try tmp.dir.writeFile(io, .{ .sub_path = "HEAD", .data = "ref: refs/heads/alias\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "refs/heads/alias", .data = "ref: refs/heads/main\n" });
    // Through one name and through a chain of them, and by the name `HEAD`
    // is on.
    for ([_][]const u8{ "refs/heads/other", "HEAD", "refs/heads/alias" }) |name| {
        try std.testing.checkAllAllocationFailures(gpa, prepareOne, .{ tmp.dir, name, one });
        try std.testing.expect(!try fs.lockHeld(io, tmp.dir, "HEAD"));
        try std.testing.expect(!try fs.lockHeld(io, tmp.dir, "refs/heads/main"));
    }
}

fn prepareOne(gpa: Allocator, dir: Io.Dir, name: []const u8, oid: Oid) !void {
    const io = std.testing.io;
    var store: Store = try .init(gpa, .sha1, dir, dir, .{});
    defer store.deinit();
    var tx = store.begin(gpa, null);
    defer tx.deinit(io);
    try tx.update(name, .{ .direct = oid }, .any);
    try tx.prepare(io);
}

test "an expected value that does not hold changes nothing" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var held_store = fs.OwnedDir.init(try tmp.dir.openDir(io, ".", .{ .iterate = true }));
    defer held_store.deinit(io);
    var store: Store = try .init(gpa, .sha1, held_store.borrow().*, held_store.borrow().*, .{});
    defer store.deinit();
    const one = try Oid.parse(.sha1, &@as([40]u8, @splat('1')));
    const two = try Oid.parse(.sha1, &@as([40]u8, @splat('2')));
    const three = try Oid.parse(.sha1, &@as([40]u8, @splat('3')));

    {
        var tx = store.begin(gpa, null);
        defer tx.deinit(io);
        try tx.create("refs/heads/main", .{ .direct = one });
        try tx.commit(io, null);
    }
    {
        var tx = store.begin(gpa, null);
        defer tx.deinit(io);
        try tx.update("refs/heads/main", .{ .direct = three }, .{ .matches = two });
        try expect.failure(error.ExpectedValueMismatch, tx.commit(io, null));
    }
    const found = (try store.read(gpa, io, "refs/heads/main")).?;
    try std.testing.expect(found.direct.eql(one));
    try std.testing.expect(!try fs.lockHeld(io, tmp.dir, "refs/heads/main"));

    {
        var tx = store.begin(gpa, null);
        defer tx.deinit(io);
        try tx.create("refs/heads/main", .{ .direct = three });
        try expect.failure(error.RefAlreadyExists, tx.commit(io, null));
    }
}

test "a whole transaction rolls back when one lock is held" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var held_store = fs.OwnedDir.init(try tmp.dir.openDir(io, ".", .{ .iterate = true }));
    defer held_store.deinit(io);
    var store: Store = try .init(gpa, .sha1, held_store.borrow().*, held_store.borrow().*, .{});
    defer store.deinit();
    const one = try Oid.parse(.sha1, &@as([40]u8, @splat('1')));

    try tmp.dir.createDirPath(io, "refs/heads");
    // A lock exactly where a running git would leave one.
    const blocker = try tmp.dir.createFile(io, "refs/heads/b.lock", .{ .exclusive = true });
    blocker.close(io);

    var tx = store.begin(gpa, null);
    defer tx.deinit(io);
    try tx.create("refs/heads/a", .{ .direct = one });
    try tx.create("refs/heads/b", .{ .direct = one });
    try expect.failure(error.LockHeld, tx.commit(io, null));

    // Neither ref moved, and the lock this did not take is untouched.
    try std.testing.expect((try store.read(gpa, io, "refs/heads/a")) == null);
    try std.testing.expect((try store.read(gpa, io, "refs/heads/b")) == null);
    try tmp.dir.access(io, "refs/heads/b.lock", .{});
    try std.testing.expect(!try fs.lockHeld(io, tmp.dir, "refs/heads/a"));
}

test "packed refs read, shadow and write" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var held_store = fs.OwnedDir.init(try tmp.dir.openDir(io, ".", .{ .iterate = true }));
    defer held_store.deinit(io);
    var store: Store = try .init(gpa, .sha1, held_store.borrow().*, held_store.borrow().*, .{});
    defer store.deinit();

    const one = try Oid.parse(.sha1, &@as([40]u8, @splat('1')));
    const two = try Oid.parse(.sha1, &@as([40]u8, @splat('2')));
    const peeled = try Oid.parse(.sha1, &@as([40]u8, @splat('3')));
    try store.writePacked(io, &.{
        .{ .name = "refs/heads/main", .oid = one, .peeled = null },
        .{ .name = "refs/tags/v1", .oid = two, .peeled = peeled },
    });

    var raw: [512]u8 = undefined;
    const text = try tmp.dir.readFile(io, "packed-refs", &raw);
    try std.testing.expect(std.mem.startsWith(u8, text, packed_header));
    try std.testing.expect(std.mem.find(u8, text, "^3333") != null);

    const found = (try store.read(gpa, io, "refs/tags/v1")).?;
    try std.testing.expect(found.direct.eql(two));

    // A loose ref of the same name wins.
    const three = try Oid.parse(.sha1, &@as([40]u8, @splat('4')));
    {
        var tx = store.begin(gpa, null);
        defer tx.deinit(io);
        try tx.update("refs/heads/main", .{ .direct = three }, .any);
        try tx.commit(io, null);
    }
    var listing = try store.list(gpa, io, "refs/");
    defer listing.deinit();
    try expect.equal(@as(usize, 2), listing.entries.len);
    const main = listing.find("refs/heads/main").?;
    try std.testing.expect(main.loose);
    try std.testing.expect(main.target.direct.eql(three));
    const tag = listing.find("refs/tags/v1").?;
    try std.testing.expect(!tag.loose);
    try std.testing.expect(tag.peeled.?.eql(peeled));
}

test "a store parses packed-refs once, and again when the file is replaced" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var held_store = fs.OwnedDir.init(try tmp.dir.openDir(io, ".", .{ .iterate = true }));
    defer held_store.deinit(io);
    var store: Store = try .init(gpa, .sha1, held_store.borrow().*, held_store.borrow().*, .{});
    defer store.deinit();
    // Another writer: a store of its own over the same directory.
    var held_other = fs.OwnedDir.init(try tmp.dir.openDir(io, ".", .{ .iterate = true }));
    defer held_other.deinit(io);
    var other: Store = try .init(gpa, .sha1, held_other.borrow().*, held_other.borrow().*, .{});
    defer other.deinit();
    const cache = store.state.packed_refs.?;

    const one = try Oid.parse(.sha1, &@as([40]u8, @splat('1')));
    const two = try Oid.parse(.sha1, &@as([40]u8, @splat('2')));
    try std.testing.expect((try store.read(gpa, io, "refs/tags/v1")) == null);
    try other.writePacked(io, &.{
        .{ .name = "refs/heads/main", .oid = one, .peeled = null },
        .{ .name = "refs/tags/v1", .oid = one, .peeled = null },
    });
    for (0..1000) |_| {
        try std.testing.expect((try store.read(gpa, io, "refs/tags/v1")).?.direct.eql(one));
        try std.testing.expect((try store.read(gpa, io, "refs/tags/v2")) == null);
    }
    var listing = try store.list(gpa, io, "refs/tags/");
    listing.deinit();
    try expect.equal(@as(u64, 2), cache.loads(io));

    // The same size, other contents: the new file is another file.
    try other.writePacked(io, &.{
        .{ .name = "refs/heads/main", .oid = one, .peeled = null },
        .{ .name = "refs/tags/v1", .oid = two, .peeled = null },
    });
    try std.testing.expect((try store.read(gpa, io, "refs/tags/v1")).?.direct.eql(two));
    try expect.equal(@as(u64, 3), cache.loads(io));

    // Gone is empty.
    try tmp.dir.deleteFile(io, "packed-refs");
    try std.testing.expect((try store.read(gpa, io, "refs/tags/v1")) == null);
    var none = try store.list(gpa, io, "refs/");
    defer none.deinit();
    try expect.equal(@as(usize, 0), none.entries.len);
}

test "a listing takes the packed refs under its prefix and no others" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var held_store = fs.OwnedDir.init(try tmp.dir.openDir(io, ".", .{ .iterate = true }));
    defer held_store.deinit(io);
    var store: Store = try .init(gpa, .sha1, held_store.borrow().*, held_store.borrow().*, .{});
    defer store.deinit();
    // Out of order, as a hand-written file may be: the snapshot sorts it.
    try tmp.dir.writeFile(io, .{ .sub_path = "packed-refs", .data = "2222222222222222222222222222222222222222 refs/tags/b\n" ++
        "1111111111111111111111111111111111111111 refs/heads/a\n" ++
        "3333333333333333333333333333333333333333 refs/tags/a\n" ++
        "4444444444444444444444444444444444444444 refs/tagsx\n" });
    var tags = try store.list(gpa, io, "refs/tags/");
    defer tags.deinit();
    try expect.equal(@as(usize, 2), tags.entries.len);
    try std.testing.expectEqualStrings("refs/tags/a", tags.entries[0].name);
    try std.testing.expectEqualStrings("refs/tags/b", tags.entries[1].name);
    var all = try store.list(gpa, io, "");
    defer all.deinit();
    try expect.equal(@as(usize, 4), all.entries.len);
    try std.testing.expect((try store.read(gpa, io, "refs/tagsx")).?.direct.eql(try Oid.parse(.sha1, &@as([40]u8, @splat('4')))));
}

test "deleting a packed ref removes it from the packed file" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var held_store = fs.OwnedDir.init(try tmp.dir.openDir(io, ".", .{ .iterate = true }));
    defer held_store.deinit(io);
    var store: Store = try .init(gpa, .sha1, held_store.borrow().*, held_store.borrow().*, .{});
    defer store.deinit();

    const one = try Oid.parse(.sha1, &@as([40]u8, @splat('1')));
    const two = try Oid.parse(.sha1, &@as([40]u8, @splat('2')));
    try store.writePacked(io, &.{
        .{ .name = "refs/heads/keep", .oid = one, .peeled = null },
        .{ .name = "refs/heads/gone", .oid = two, .peeled = null },
    });

    var tx = store.begin(gpa, null);
    defer tx.deinit(io);
    try tx.delete("refs/heads/gone", .must_exist);
    try tx.commit(io, null);

    try std.testing.expect((try store.read(gpa, io, "refs/heads/gone")) == null);
    try std.testing.expect((try store.read(gpa, io, "refs/heads/keep")) != null);
}

test "packing refs with no memory to read an object packs nothing and leaves each ref loose" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    const NoMemory = struct {
        fn peel(_: *Peeler, _: Io, _: Oid) (Io.Cancelable || Allocator.Error)!?Oid {
            return error.OutOfMemory;
        }

        fn exists(_: *Peeler, _: Io, _: Oid) (Io.Cancelable || Allocator.Error)!bool {
            return error.OutOfMemory;
        }
    };
    for ([_]Peeler.VTable{ .{ .peel = NoMemory.peel }, .{ .peel = NoMemory.peel, .exists = NoMemory.exists } }) |vtable| {
        var tmp = std.testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        try tmp.dir.createDirPath(io, "refs/heads");
        const line = @as([40]u8, @splat('1')) ++ "\n";
        try tmp.dir.writeFile(io, .{ .sub_path = "refs/heads/main", .data = line });
        var held_store = fs.OwnedDir.init(try tmp.dir.openDir(io, ".", .{ .iterate = true }));
        defer held_store.deinit(io);
        var store: Store = try .init(gpa, .sha1, held_store.borrow().*, held_store.borrow().*, .{});
        defer store.deinit();
        var objects: Peeler = .{ .vtable = &vtable };
        try expect.failure(error.OutOfMemory, store.pack(gpa, io, .{ .include = &.{"*"}, .objects = &objects, .hooks = null }));
        try expect.failure(error.FileNotFound, tmp.dir.access(io, "packed-refs", .{}));
        var buf: [64]u8 = undefined;
        try std.testing.expectEqualStrings(line, try tmp.dir.readFile(io, "refs/heads/main", &buf));
    }
}

test "deleting a ref that is loose and packed at once removes both, as git does" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var repo = try testgit.Repo.init(gpa, io, &.{});
    defer repo.deinit();
    try repo.exec(io, &.{ "commit", "-q", "--allow-empty", "-m", "one" });
    try repo.exec(io, &.{ "branch", "x" });
    try repo.exec(io, &.{ "pack-refs", "--all" });
    try repo.exec(io, &.{ "commit", "-q", "--allow-empty", "-m", "two" });
    try repo.exec(io, &.{ "branch", "-f", "x", "HEAD" });

    var git_dir = fs.OwnedDir.init(try repo.gitDir(io));
    defer git_dir.deinit(io);
    var store: Store = try .init(gpa, .sha1, git_dir.borrow().*, git_dir.borrow().*, .{});
    defer store.deinit();
    var tx = store.begin(gpa, null);
    defer tx.deinit(io);
    try tx.delete("refs/heads/x", .must_exist);
    try tx.commit(io, null);

    try std.testing.expect((try store.read(gpa, io, "refs/heads/x")) == null);
    repo.report_failures = false;
    try expect.failure(error.GitFailed, repo.run(io, &.{ "rev-parse", "--verify", "-q", "refs/heads/x" }));
}

test "a deletion holds packed-refs.lock from prepare, so git cannot pack a ref in between" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var repo = try testgit.Repo.init(gpa, io, &.{});
    defer repo.deinit();
    try repo.exec(io, &.{ "commit", "-q", "--allow-empty", "-m", "one" });
    try repo.exec(io, &.{ "branch", "a" });
    try repo.exec(io, &.{ "pack-refs", "--all" });
    try repo.exec(io, &.{ "branch", "b" });

    var git_dir = fs.OwnedDir.init(try repo.gitDir(io));
    defer git_dir.deinit(io);
    var store: Store = try .init(gpa, .sha1, git_dir.borrow().*, git_dir.borrow().*, .{ .locks = .{ .packed_refs = .fail } });
    defer store.deinit();
    var tx = store.begin(gpa, null);
    defer tx.deinit(io);
    try tx.delete("refs/heads/a", .must_exist);
    try tx.prepare(io);
    // git's pack-refs waits for the lock this transaction holds, and gives
    // up rather than write a file the deletion would then overwrite.
    repo.report_failures = false;
    try expect.failure(error.GitFailed, repo.run(io, &.{ "-c", "core.packedRefsTimeout=0", "pack-refs", "--all" }));
    repo.report_failures = true;
    try tx.commit(io, null);
    try repo.exec(io, &.{ "pack-refs", "--all" });
    const listed = try repo.run(io, &.{ "for-each-ref", "--format=%(refname)" });
    defer gpa.free(listed);
    try std.testing.expectEqualStrings("refs/heads/b\nrefs/heads/main\n", listed);

    // A lock another writer holds is waited for as long as the store says,
    // then refused with nothing changed.
    try git_dir.borrow().*.writeFile(io, .{ .sub_path = "packed-refs.lock", .data = "" });
    var held = store.begin(gpa, null);
    defer held.deinit(io);
    try held.delete("refs/heads/b", .must_exist);
    try expect.failure(error.LockHeld, held.commit(io, null));
    try std.testing.expect((try store.read(gpa, io, "refs/heads/b")) != null);
}

test "a name that shares a path with an existing ref is refused, loose or packed, as git refuses it" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var repo = try testgit.Repo.init(gpa, io, &.{});
    defer repo.deinit();
    try repo.exec(io, &.{ "commit", "-q", "--allow-empty", "-m", "one" });
    try repo.exec(io, &.{ "branch", "a" });
    try repo.exec(io, &.{ "branch", "c/d" });
    try repo.exec(io, &.{ "pack-refs", "--all" });
    try repo.exec(io, &.{ "branch", "e/f" });
    const head_text = try repo.run(io, &.{ "rev-parse", "HEAD" });
    defer gpa.free(head_text);
    const head = try Oid.parse(.sha1, std.mem.trim(u8, head_text, "\r\n"));

    var git_dir = fs.OwnedDir.init(try repo.gitDir(io));
    defer git_dir.deinit(io);
    var store: Store = try .init(gpa, .sha1, git_dir.borrow().*, git_dir.borrow().*, .{});
    defer store.deinit();
    repo.report_failures = false;
    for ([_][]const u8{ "refs/heads/a/b", "refs/heads/c", "refs/heads/e" }) |name| {
        try expect.failure(error.GitFailed, repo.run(io, &.{ "update-ref", name, "HEAD" }));
        var tx = store.begin(gpa, null);
        defer tx.deinit(io);
        // The first edit is not installed when the second is refused.
        try tx.create("refs/heads/first", .{ .direct = head });
        try tx.create(name, .{ .direct = head });
        try expect.failure(error.RefNameConflict, tx.commit(io, null));
        try std.testing.expect((try store.read(gpa, io, "refs/heads/first")) == null);
    }
    // A ref beside them, sharing only a prefix of its name, is no conflict.
    var tx = store.begin(gpa, null);
    defer tx.deinit(io);
    try tx.create("refs/heads/ab", .{ .direct = head });
    try tx.create("refs/heads/c-d", .{ .direct = head });
    try tx.commit(io, null);
}

test "an empty directory at a ref's name is no conflict, and a refused ref leaves none, as git has it" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var repo = try testgit.Repo.init(gpa, io, &.{});
    defer repo.deinit();
    try repo.exec(io, &.{ "commit", "-q", "--allow-empty", "-m", "one" });
    try repo.exec(io, &.{ "branch", "a" });
    try repo.exec(io, &.{ "pack-refs", "--all" });
    const head_text = try repo.line(io, &.{ "rev-parse", "HEAD" });
    defer gpa.free(head_text);
    const head = try Oid.parse(.sha1, head_text);
    const log: LogMessage = .{ .who = .{ .name = "Ada", .email = "a@b", .when_secs = 1, .offset_minutes = 0 }, .message = "made" };

    var git_dir = fs.OwnedDir.init(try repo.gitDir(io));
    defer git_dir.deinit(io);
    const dir = git_dir.borrow().*;
    var store: Store = try .init(gpa, .sha1, dir, dir, .{});
    defer store.deinit();
    {
        var tx = store.begin(gpa, null);
        defer tx.deinit(io);
        try tx.create("refs/heads/a/b/c", .{ .direct = head });
        try expect.failure(error.RefNameConflict, tx.commit(io, log));
        try expect.failure(error.FileNotFound, dir.access(io, "refs/heads/a", .{}));
    }
    // Directories other refs and their logs were in, at the names of a
    // packed ref, of one there is none of, and of one made after its lock.
    for ([_][]const u8{ "refs/heads/a/x/y", "refs/heads/new/x/y", "logs/refs/heads/new/x/y" }) |left| try dir.createDirPath(io, left);
    try std.testing.expect(!try store.logExists(gpa, io, "refs/heads/new"));
    var none = try store.readLog(gpa, io, "refs/heads/new");
    defer none.deinit();
    try expect.equal(@as(usize, 0), none.entries.len);
    {
        var tx = store.begin(gpa, null);
        defer tx.deinit(io);
        try tx.update("refs/heads/a", .{ .symbolic = "refs/heads/main" }, .must_exist);
        try tx.create("refs/heads/new", .{ .direct = head });
        try tx.create("refs/heads/late", .{ .direct = head });
        try tx.prepare(io);
        try dir.createDirPath(io, "refs/heads/late/x");
        try tx.commit(io, log);
    }
    const logged = try repo.line(io, &.{ "reflog", "show", "--format=%gs", "new" });
    defer gpa.free(logged);
    try std.testing.expectEqualStrings("made", logged);
    const names_now = try repo.run(io, &.{ "for-each-ref", "--format=%(refname) %(objectname) %(symref)" });
    defer gpa.free(names_now);
    var want_buffer: [1024]u8 = undefined;
    try std.testing.expectEqualStrings(try std.mem.print(&want_buffer, "refs/heads/a {0s} refs/heads/main\nrefs/heads/late {0s} \nrefs/heads/main {0s} \nrefs/heads/new {0s} \n", .{head_text}), names_now);
    // Packed, and a directory where its loose file and its log would be.
    try repo.exec(io, &.{ "pack-refs", "--all" });
    try dir.deleteFile(io, "logs/refs/heads/new");
    for ([_][]const u8{ "refs/heads/new/x", "logs/refs/heads/new/x" }) |left| try dir.createDirPath(io, left);
    var tx = store.begin(gpa, null);
    defer tx.deinit(io);
    try tx.delete("refs/heads/new", .must_exist);
    try tx.commit(io, log);
    repo.report_failures = false;
    try expect.failure(error.GitFailed, repo.exec(io, &.{ "show-ref", "--verify", "refs/heads/new" }));
}

test "FETCH_HEAD and a merge's MERGE_HEAD read as their first object name, as git reads them" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var source = try testgit.Repo.init(gpa, io, &.{});
    defer source.deinit();
    try source.exec(io, &.{ "commit", "-q", "--allow-empty", "-m", "one" });
    try source.exec(io, &.{ "branch", "other" });
    const source_path = try source.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(source_path);
    var repo = try testgit.Repo.init(gpa, io, &.{});
    defer repo.deinit();
    try repo.exec(io, &.{ "fetch", "-q", source_path, "main", "other" });
    try repo.writeFile(io, ".git/MERGE_HEAD", @as([40]u8, @splat('1')) ++ "\n" ++ @as([40]u8, @splat('2')) ++ "\n");

    var git_dir = fs.OwnedDir.init(try repo.gitDir(io));
    defer git_dir.deinit(io);
    var store: Store = try .init(gpa, .sha1, git_dir.borrow().*, git_dir.borrow().*, .{});
    defer store.deinit();
    inline for (comptime std.enums.values(names.Special)) |special| {
        const theirs = try repo.run(io, &.{ "rev-parse", special.name() });
        defer gpa.free(theirs);
        var hex: [hash.max_hex_len]u8 = undefined;
        // as a ref, and as the special ref it is
        const ours = (try store.read(gpa, io, special.name())).?;
        try std.testing.expectEqualStrings(std.mem.trim(u8, theirs, "\r\n"), ours.direct.hex(&hex));
        const first = (try store.special().read(gpa, io, special)).?;
        try std.testing.expectEqualStrings(std.mem.trim(u8, theirs, "\r\n"), first.hex(&hex));
    }
    // An object name run into more text is not one.
    try repo.writeFile(io, ".git/ORIG_HEAD", @as([41]u8, @splat('1')) ++ "\n");
    try expect.failure(error.MalformedRef, store.read(gpa, io, names.Root.orig_head.name()));
}

test "a symbolic ref's target is checked as git checks it" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var held_store = fs.OwnedDir.init(try tmp.dir.openDir(io, ".", .{ .iterate = true }));
    defer held_store.deinit(io);
    var store: Store = try .init(gpa, .sha1, held_store.borrow().*, held_store.borrow().*, .{});
    defer store.deinit();
    var tx = store.begin(gpa, null);
    defer tx.deinit(io);
    try expect.failure(error.InvalidRefName, tx.update("HEAD", .{ .symbolic = "../x\nfoo" }, .any));
    try expect.failure(error.InvalidRefName, tx.update("refs/heads/s", .{ .symbolic = "refs/heads/a..b" }, .any));
    try expect.failure(error.InvalidRefName, tx.update("HEAD", .{ .symbolic = names.Root.orig_head.name() }, .any));
    try tx.update("refs/heads/s", .{ .symbolic = names.Root.orig_head.name() }, .any);
    try tx.update("HEAD", .{ .symbolic = "refs/heads/main" }, .any);
}

test "an update through HEAD is refused when HEAD moves between the split and the locks" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "refs/heads");
    try tmp.dir.writeFile(io, .{ .sub_path = "HEAD", .data = "ref: refs/heads/main\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "refs/heads/main", .data = @as([40]u8, @splat('1')) ++ "\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "refs/heads/other", .data = @as([40]u8, @splat('1')) ++ "\n" });
    var held_store = fs.OwnedDir.init(try tmp.dir.openDir(io, ".", .{ .iterate = true }));
    defer held_store.deinit(io);
    var store: Store = try .init(gpa, .sha1, held_store.borrow().*, held_store.borrow().*, .{});
    defer store.deinit();
    var tx = store.begin(gpa, null);
    defer tx.deinit(io);
    try tx.update("HEAD", .{ .direct = try Oid.parse(.sha1, &@as([40]u8, @splat('2'))) }, .any);
    try tx.splitSymbolic(io);
    // A checkout elsewhere moves HEAD to another branch.
    try tmp.dir.writeFile(io, .{ .sub_path = "HEAD", .data = "ref: refs/heads/other\n" });
    try expect.failure(error.ExpectedValueMismatch, tx.lockAndCheck(io));
    const main = (try store.read(gpa, io, "refs/heads/main")).?;
    try std.testing.expect(main.direct.eql(try Oid.parse(.sha1, &@as([40]u8, @splat('1')))));
}

test "a branch moved by its own name moves while HEAD goes to another branch, and HEAD's log says nothing of it" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    const one = try Oid.parse(.sha1, &@as([40]u8, @splat('1')));
    const two = try Oid.parse(.sha1, &@as([40]u8, @splat('2')));
    const log: LogMessage = .{ .who = .{ .name = "Fixture", .email = "fixture@example.com", .when_secs = 1_700_000_000, .offset_minutes = 0 }, .message = "moved" };
    for ([_]Format{ .files, .reftable }) |format| for ([_]bool{ false, true }) |leaves| {
        errdefer std.log.err("{t}, HEAD leaves: {}", .{ format, leaves });
        var tmp = std.testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        try create(io, tmp.dir, format, .{});
        var store: Store = try .init(gpa, .sha1, tmp.dir, tmp.dir, .{ .format = format });
        defer store.deinit();
        for ([_][]const u8{ "refs/heads/main", "refs/heads/other" }) |name| {
            var made = store.begin(gpa, null);
            defer made.deinit(io);
            try made.create(name, .{ .direct = one });
            try made.commit(io, null);
        }
        var attached = store.begin(gpa, null);
        defer attached.deinit(io);
        try attached.change("HEAD", .{ .symbolic = "refs/heads/main" }, .any, .{ .no_deref = true });
        try attached.commit(io, null);

        var tx = store.begin(gpa, null);
        defer tx.deinit(io);
        try tx.update("refs/heads/main", .{ .direct = two }, .{ .matches = one });
        try tx.splitSymbolic(io);
        // A checkout elsewhere moves HEAD to another branch.
        if (leaves) {
            var elsewhere = store.begin(gpa, null);
            defer elsewhere.deinit(io);
            try elsewhere.change("HEAD", .{ .symbolic = "refs/heads/other" }, .any, .{ .no_deref = true });
            try elsewhere.commit(io, null);
        }
        try tx.lockAndCheck(io);
        try tx.commit(io, log);
        try std.testing.expect((try store.read(gpa, io, "refs/heads/main")).?.direct.eql(two));
        for ([_][]const u8{ "refs/heads/main", "HEAD" }, [_]usize{ 1, if (leaves) 0 else 1 }) |name, count| {
            var entries = try store.readLog(gpa, io, name);
            defer entries.deinit();
            try expect.equal(count, entries.entries.len);
        }
    };
}

test "a ref name ending in .lock is refused" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var held_store = fs.OwnedDir.init(try tmp.dir.openDir(io, ".", .{ .iterate = true }));
    defer held_store.deinit(io);
    var store: Store = try .init(gpa, .sha1, held_store.borrow().*, held_store.borrow().*, .{});
    defer store.deinit();
    var tx = store.begin(gpa, null);
    defer tx.deinit(io);
    try expect.failure(
        error.InvalidRefName,
        tx.create("refs/heads/main.lock", .{ .direct = Oid.zero(.sha1) }),
    );
}

test "checking the names of a transaction grows with it, not with its square" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    const oid = try Oid.parse(.sha1, &@as([40]u8, @splat('1')));
    var compared: [2]usize = undefined;
    for ([_]usize{ 400, 4000 }, &compared) |count, *out| {
        var tmp = std.testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        // One table under one lock, so no limit on open files is met.
        try create(io, tmp.dir, .reftable, .{});
        var store: Store = try .init(gpa, .sha1, tmp.dir, tmp.dir, .{ .format = .reftable });
        defer store.deinit();
        var tx = store.begin(gpa, null);
        defer tx.deinit(io);
        var name: [32]u8 = undefined;
        for (0..count) |i| try tx.create(try std.mem.print(&name, "refs/tags/v{d}", .{i}), .{ .direct = oid });
        try expect.failure(error.DuplicateEdit, tx.create("refs/tags/v0", .{ .direct = oid }));
        try tx.prepare(io);
        out.* = tx.compared;
    }
    // Ten times the refs, and a bisection's few steps more for each.
    try std.testing.expect(compared[1] < compared[0] * 20);
}

test "nesting names in one transaction is refused" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var held_store = fs.OwnedDir.init(try tmp.dir.openDir(io, ".", .{ .iterate = true }));
    defer held_store.deinit(io);
    var store: Store = try .init(gpa, .sha1, held_store.borrow().*, held_store.borrow().*, .{});
    defer store.deinit();
    var tx = store.begin(gpa, null);
    defer tx.deinit(io);
    const one = try Oid.parse(.sha1, &@as([40]u8, @splat('1')));
    try tx.create("refs/heads/a", .{ .direct = one });
    try tx.create("refs/heads/a/b", .{ .direct = one });
    try expect.failure(error.RefNameConflict, tx.commit(io, null));
}

/// Two repositories holding the same commit, made by git with a fixed date,
/// each with a `reference-transaction` hook that appends its state and its
/// input to `.git/rt.log`.
const HookTwin = struct {
    git: testgit.Repo,
    relic: testgit.Repo,
    environ: std.process.Environ.Map,

    fn init(gpa: Allocator, io: Io, hook_action: []const u8, hook_data: []const u8) !HookTwin {
        var t: HookTwin = .{
            .git = try testgit.Repo.init(gpa, io, &.{}),
            .relic = undefined,
            .environ = undefined,
        };
        errdefer t.git.deinit();
        t.relic = try testgit.Repo.init(gpa, io, &.{});
        errdefer t.relic.deinit();
        t.environ = try testgit.programEnviron(gpa);
        errdefer t.environ.deinit();
        try t.environ.put("GIT_AUTHOR_DATE", "@1700000000 +0000");
        try t.environ.put("GIT_COMMITTER_DATE", "@1700000000 +0000");
        inline for (.{ &t.git, &t.relic }) |r| {
            // The same dates, so both twins hold the same commits.
            r.environ = &t.environ;
            defer r.environ = null;
            try r.writeFile(io, "a.txt", "a\n");
            try r.exec(io, &.{ "add", "a.txt" });
            try r.exec(io, &.{ "commit", "-q", "-m", "one" });
            try r.exec(io, &.{ "commit", "-q", "--allow-empty", "-m", "two" });
            try testgit.fixtureHook(gpa, io, r.dir, ".git/hooks/reference-transaction", hook_action, hook_data);
        }
        return t;
    }

    fn deinit(t: *HookTwin) void {
        t.environ.deinit();
        t.git.deinit();
        t.relic.deinit();
        t.* = undefined;
    }

    fn gitWithHooks(t: *HookTwin, io: Io, args: []const []const u8) !void {
        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(t.git.gpa);
        try argv.appendSlice(t.git.gpa, &.{ "-c", "core.hooksPath=.git/hooks" });
        try argv.appendSlice(t.git.gpa, args);
        t.git.environ = &t.environ;
        defer t.git.environ = null;
        try t.git.exec(io, argv.items);
    }

    fn expectSameLog(t: *HookTwin, io: Io) !void {
        const a = try t.git.readFile(io, ".git/rt.log");
        defer t.git.gpa.free(a);
        const b = try t.relic.readFile(io, ".git/rt.log");
        defer t.relic.gpa.free(b);
        try std.testing.expectEqualStrings(a, b);
    }
};

const logging_hook = ".git/rt.log\n";

test "reference-transaction hears from a transaction what git's hears" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    // What the reference-transaction hook hears is git 2.54's: a
    // "preparing" state, and a symbolic ref's updates among the others.
    var twin = try HookTwin.init(gpa, io, "record_stdin", logging_hook);
    defer twin.deinit();

    const first_text = try twin.git.line(io, &.{ "rev-parse", "HEAD~1" });
    defer gpa.free(first_text);
    const second_text = try twin.git.line(io, &.{ "rev-parse", "HEAD" });
    defer gpa.free(second_text);
    const first = try Oid.parse(.sha1, first_text);
    const second = try Oid.parse(.sha1, second_text);

    try twin.gitWithHooks(io, &.{ "update-ref", "refs/heads/topic", first_text });
    try twin.gitWithHooks(io, &.{ "update-ref", "refs/heads/topic", second_text, first_text });
    try twin.gitWithHooks(io, &.{ "symbolic-ref", "HEAD", "refs/heads/topic" });

    var git_dir = fs.OwnedDir.init(try twin.relic.gitDir(io));
    defer git_dir.deinit(io);
    var config = try config_mod.Config.parseText(gpa, "", .local);
    defer config.deinit();
    var work = fs.OwnedDir.init(try twin.relic.dir.openDir(io, ".", .{ .iterate = true }));
    defer work.deinit(io);
    var runner = try hooks.Runner.init(gpa, io, .{
        .config = &config,
        .git_dir = .of(git_dir.borrow().*),
        .common_dir = .of(git_dir.borrow().*),
        .work_dir = .of(work.borrow().*),
    }, .{ .environ = &twin.environ }, .{ .output = .ignore });
    defer runner.deinit();
    var store: Store = try .init(gpa, .sha1, git_dir.borrow().*, git_dir.borrow().*, .{});
    defer store.deinit();
    {
        var tx = store.begin(gpa, &runner);
        defer tx.deinit(io);
        try tx.update("refs/heads/topic", .{ .direct = first }, .any);
        try tx.commit(io, null);
    }
    {
        var tx = store.begin(gpa, &runner);
        defer tx.deinit(io);
        try tx.update("refs/heads/topic", .{ .direct = second }, .{ .matches = first });
        try tx.commit(io, null);
    }
    {
        var tx = store.begin(gpa, &runner);
        defer tx.deinit(io);
        try tx.update("HEAD", .{ .symbolic = "refs/heads/topic" }, .any);
        try tx.commit(io, null);
    }
    try twin.expectSameLog(io);
}

test "a cancel that lands in reading a loose ref's link is returned, where the ref was read on as a file" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    try git.exec(io, &.{ "commit", "-q", "--allow-empty", "-m", "one" });
    var git_dir = fs.OwnedDir.init(try git.gitDir(io));
    defer git_dir.deinit(io);
    var store: Store = try .init(gpa, .sha1, git_dir.borrow().*, git_dir.borrow().*, .{});
    defer store.deinit();
    const plan = [_]shakedown.IoPlan.Entry{.{ .at = .{ .nth = .{ .call = .dirReadLink, .n = 1 } }, .fault = .cancel, .times = 1 }};
    const faults = try shakedown.FaultIo.init(gpa, io, .{ .plan = &plan });
    defer faults.deinit();
    try expect.failure(error.Canceled, store.read(gpa, faults.io(), "refs/heads/main"));
}

test "a cancel that lands in telling another worktree from this one is returned, not taken for a worktree" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    try git.exec(io, &.{ "commit", "-q", "--allow-empty", "-m", "one" });
    try git.exec(io, &.{ "worktree", "add", "-q", "-b", "side", ".git/linked-tree" });
    try git.exec(io, &.{ "worktree", "add", "-q", "-b", "other", ".git/other-tree" });
    var work = try git.dir.openDir(io, ".git/linked-tree", .{});
    defer work.close(io);
    var linked = fs.OwnedDir.init(try work.openDir(io, "../worktrees/linked-tree", .{}));
    defer linked.deinit(io);
    var common = fs.OwnedDir.init(try git.gitDir(io));
    defer common.deinit(io);
    var store: Store = try .init(gpa, .sha1, linked.borrow().*, common.borrow().*, .{});
    defer store.deinit();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    try expect.equal(@as(usize, 1), (try store.otherWorktrees(arena.allocator(), io)).len);
    const plan = [_]shakedown.IoPlan.Entry{.{ .at = .{ .nth = .{ .call = .dirStatFile, .n = 1, .path = .{ .suffix = "-tree" } } }, .fault = .cancel, .times = 1 }};
    const faults = try shakedown.FaultIo.init(gpa, io, .{ .plan = &plan });
    defer faults.deinit();
    try expect.failure(error.Canceled, store.otherWorktrees(arena.allocator(), faults.io()));
}

test "a cancel that lands in removing a deleted ref's emptied directories is put back for the task, not lost" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    try git.exec(io, &.{ "commit", "-q", "--allow-empty", "-m", "one" });
    for ([_][]const u8{ "refs/heads/a/b/c", "logs/refs/heads/a/b/c" }) |left| {
        try git.exec(io, &.{ "update-ref", "--create-reflog", "refs/heads/a/b/c", "HEAD" });
        var git_dir = fs.OwnedDir.init(try git.gitDir(io));
        defer git_dir.deinit(io);
        var store: Store = try .init(gpa, .sha1, git_dir.borrow().*, git_dir.borrow().*, .{});
        defer store.deinit();
        // The ref's parents, then its log's.
        const parent = std.Io.Dir.path.dirnamePosix(left).?;
        const plan = [_]shakedown.IoPlan.Entry{.{ .at = .{ .nth = .{ .call = .dirDeleteDir, .n = 1, .path = .{ .suffix = parent } } }, .fault = .cancel, .times = 1 }};
        const faults = try shakedown.FaultIo.init(gpa, io, .{ .plan = &plan });
        defer faults.deinit();
        const canceled = faults.io();
        var tx = store.begin(gpa, null);
        defer tx.deinit(canceled);
        try tx.delete("refs/heads/a/b/c", .any);
        try tx.commit(canceled, null);
        // The ref is gone; the cancel is still the task's.
        try expect.failure(error.Canceled, canceled.checkCancel());
        try expect.equal(@as(?Ref, null), try store.read(gpa, io, "refs/heads/a/b/c"));
    }
}

test "a cancel that lands in the hook a committed transaction runs is put back for the task, not lost" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var twin = try HookTwin.init(gpa, io, "block_on", "committed\n.git/hook-started\n.git/hook-release\n");
    defer twin.deinit();
    const first_text = try twin.relic.line(io, &.{ "rev-parse", "HEAD~1" });
    defer gpa.free(first_text);
    const first = try Oid.parse(.sha1, first_text);
    var git_dir = fs.OwnedDir.init(try twin.relic.gitDir(io));
    defer git_dir.deinit(io);
    var config = try config_mod.Config.parseText(gpa, "", .local);
    defer config.deinit();
    var work = fs.OwnedDir.init(try twin.relic.dir.openDir(io, ".", .{ .iterate = true }));
    defer work.deinit(io);
    var runner = try hooks.Runner.init(gpa, io, .{
        .config = &config,
        .git_dir = .of(git_dir.borrow().*),
        .common_dir = .of(git_dir.borrow().*),
        .work_dir = .of(work.borrow().*),
    }, .{ .environ = &twin.environ }, .{ .output = .ignore });
    defer runner.deinit();
    var store: Store = try .init(gpa, .sha1, git_dir.borrow().*, git_dir.borrow().*, .{});
    defer store.deinit();
    const Commit = struct {
        fn run(task_io: Io, s: *Store, r: *hooks.Runner, oid: Oid) !void {
            var tx = s.begin(std.testing.allocator, r);
            defer tx.deinit(task_io);
            try tx.update("refs/heads/topic", .{ .direct = oid }, .any);
            try tx.commit(task_io, null);
            // The refs moved; a cancel that landed in the hook is still the task's.
            try task_io.checkCancel();
        }
        fn release(task_io: Io, dir: Io.Dir) !void {
            try task_io.sleep(.fromMilliseconds(200), .awake);
            try dir.writeFile(task_io, .{ .sub_path = ".git/hook-release", .data = "" });
        }
    };
    var task = io.concurrent(Commit.run, .{ io, &store, &runner, first }) catch return error.SkipZigTest;
    while (true) {
        if (twin.relic.dir.access(io, ".git/hook-started", .{})) |_| break else |_| {}
        try io.sleep(.fromMilliseconds(5), .awake);
    }
    // Lets the hook go however its run ends, whether the cancel stops the
    // wait for it or not.
    var releaser = try io.concurrent(Commit.release, .{ io, twin.relic.dir });
    const outcome = task.cancel(io);
    try releaser.await(io);
    try expect.failure(error.Canceled, outcome);
    try std.testing.expect((try store.read(gpa, io, "refs/heads/topic")).?.direct.eql(first));
}

test "an update goes through HEAD to its branch, and both logs record it, as git's does" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    // What the reference-transaction hook hears is git 2.54's: a
    // "preparing" state, and a symbolic ref's updates among the others.
    var twin = try HookTwin.init(gpa, io, "record_stdin", logging_hook);
    defer twin.deinit();
    const first_text = try twin.git.line(io, &.{ "rev-parse", "HEAD~1" });
    defer gpa.free(first_text);
    const second_text = try twin.git.line(io, &.{ "rev-parse", "HEAD" });
    defer gpa.free(second_text);
    const first = try Oid.parse(.sha1, first_text);
    const second = try Oid.parse(.sha1, second_text);

    try twin.gitWithHooks(io, &.{ "update-ref", "-m", "through HEAD", "HEAD", first_text, second_text });
    try twin.gitWithHooks(io, &.{ "update-ref", "-m", "the branch by name", "refs/heads/main", second_text });
    try twin.gitWithHooks(io, &.{ "update-ref", "--no-deref", "-m", "detached", "HEAD", first_text });
    try twin.gitWithHooks(io, &.{ "update-ref", "--no-deref", "-m", "attached", "HEAD", second_text });
    try twin.gitWithHooks(io, &.{ "symbolic-ref", "HEAD", "refs/heads/main" });
    try twin.gitWithHooks(io, &.{ "update-ref", "-d", "-m", "deleted through HEAD", "HEAD" });

    var git_dir = fs.OwnedDir.init(try twin.relic.gitDir(io));
    defer git_dir.deinit(io);
    var config = try config_mod.Config.parseText(gpa, "", .local);
    defer config.deinit();
    var work = fs.OwnedDir.init(try twin.relic.dir.openDir(io, ".", .{ .iterate = true }));
    defer work.deinit(io);
    var runner = try hooks.Runner.init(gpa, io, .{
        .config = &config,
        .git_dir = .of(git_dir.borrow().*),
        .common_dir = .of(git_dir.borrow().*),
        .work_dir = .of(work.borrow().*),
    }, .{ .environ = &twin.environ }, .{ .output = .ignore });
    defer runner.deinit();
    var store: Store = try .init(gpa, .sha1, git_dir.borrow().*, git_dir.borrow().*, .{});
    defer store.deinit();
    const who: object.Signature = .{ .name = "Fixture", .email = "fixture@example.com", .when_secs = 1_700_000_000, .offset_minutes = 0 };
    const Step = struct { name: []const u8, new: ?Ref, expected: Expected, no_deref: bool = false, message: ?[]const u8 };
    const steps = [_]Step{
        .{ .name = "HEAD", .new = .{ .direct = first }, .expected = .{ .matches = second }, .message = "through HEAD" },
        .{ .name = "refs/heads/main", .new = .{ .direct = second }, .expected = .any, .message = "the branch by name" },
        .{ .name = "HEAD", .new = .{ .direct = first }, .expected = .any, .no_deref = true, .message = "detached" },
        .{ .name = "HEAD", .new = .{ .direct = second }, .expected = .any, .no_deref = true, .message = "attached" },
        .{ .name = "HEAD", .new = .{ .symbolic = "refs/heads/main" }, .expected = .any, .message = "" },
        .{ .name = "HEAD", .new = null, .expected = .any, .message = "deleted through HEAD" },
    };
    for (steps) |step| {
        var tx = store.begin(gpa, &runner);
        defer tx.deinit(io);
        try tx.change(step.name, step.new, step.expected, .{ .no_deref = step.no_deref });
        try tx.commit(io, if (step.message) |m| .{ .who = who, .message = m } else null);
    }

    try twin.expectSameLog(io);
    for ([_][]const u8{ ".git/HEAD", ".git/logs/HEAD" }) |path| {
        const a = try twin.git.readFile(io, path);
        defer gpa.free(a);
        const b = try twin.relic.readFile(io, path);
        defer gpa.free(b);
        try std.testing.expectEqualStrings(a, b);
    }
    const listing_a = try listTree(gpa, io, twin.git.dir);
    defer gpa.free(listing_a);
    const listing_b = try listTree(gpa, io, twin.relic.dir);
    defer gpa.free(listing_b);
    try std.testing.expectEqualStrings(listing_a, listing_b);
}

test "a log line is written while its ref is locked, by a transaction and by itself, so an expiry cannot come between" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var held_store = fs.OwnedDir.init(try tmp.dir.openDir(io, ".", .{ .iterate = true }));
    defer held_store.deinit(io);
    var store: Store = try .init(gpa, .sha1, held_store.borrow().*, held_store.borrow().*, .{ .locks = .{ .loose = .fail } });
    defer store.deinit();
    const one = try Oid.parse(.sha1, &@as([40]u8, @splat('1')));
    const two = try Oid.parse(.sha1, &@as([40]u8, @splat('2')));
    const log: LogMessage = .{ .who = .{ .name = "Ada", .email = "a@b", .when_secs = 1, .offset_minutes = 0 }, .message = "moved" };

    var watch: LogWatch = .init(io, .{ .store = &store });
    const watched = watch.io();
    {
        var tx = store.begin(gpa, null);
        defer tx.deinit(watched);
        // `HEAD` first, whose line says what `main` is about to hold.
        try tx.update("HEAD", .{ .symbolic = "refs/heads/main" }, .any);
        try tx.create("refs/heads/main", .{ .direct = one });
        try tx.commit(watched, log);
    }
    try expect.equal(@as(usize, 2), watch.state.refused);
    {
        var tx = store.begin(gpa, null);
        defer tx.deinit(watched);
        try tx.update("HEAD", .{ .direct = two }, .{ .matches = one });
        try tx.commit(watched, log);
    }
    try expect.equal(@as(usize, 4), watch.state.refused);
    try store.appendLog(gpa, watched, .{ .name = "refs/heads/main", .old = two, .new = two }, log);
    try expect.equal(@as(usize, 5), watch.state.refused);
    try expect.equal(@as(usize, 0), watch.state.let_in);

    for ([_][]const u8{ "HEAD", "refs/heads/main" }, [_]usize{ 2, 3 }) |name, count| {
        var read = try store.readLog(gpa, io, name);
        defer read.deinit();
        try expect.equal(count, read.entries.len);
        try std.testing.expect(read.entries[0].old.isZero() and read.entries[0].new.eql(one));
        try std.testing.expect(read.entries[1].old.eql(one) and read.entries[1].new.eql(two));
    }
    try std.testing.expect(!try fs.lockHeld(io, tmp.dir, "refs/heads/main"));
}

/// Another process's `reflog expire`, tried each time a log is opened to be
/// written: how often the ref's lock refused it.
const LogWatch = shakedown.Layer(struct { store: *const Store, refused: usize = 0, let_in: usize = 0 }, .{ .dirOpenFile = expireOnOpen });

fn expireOnOpen(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, options: Io.Dir.OpenFileOptions) Io.File.OpenError!Io.File {
    const l = LogWatch.of(userdata);
    if (options.mode == .read_write) if (std.mem.cutPrefix(u8, path, "logs/")) |name| {
        var keeper: struct {
            pub fn keep(_: *@This(), _: LogEntry, _: usize) Io.Cancelable!bool {
                return true;
            }
        } = .{};
        if (l.state.store.expireLog(std.testing.allocator, l.base, &keeper, .{ .name = name })) |_| {
            l.state.let_in += 1;
        } else |err| if (err == error.LockHeld) {
            l.state.refused += 1;
        }
    };
    return l.base.vtable.dirOpenFile(l.base.userdata, dir, path, options);
}

test "a log message is collapsed in the transaction as git collapses it" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var twin = try HookTwin.init(gpa, io, "status", "0\n");
    defer twin.deinit();
    const head_text = try twin.relic.line(io, &.{ "rev-parse", "HEAD" });
    defer gpa.free(head_text);
    const message = "  commit:\tsubject  line\n\n  body \r\n";
    try twin.gitWithHooks(io, &.{ "update-ref", "-m", message, "refs/heads/topic", head_text });

    var git_dir = fs.OwnedDir.init(try twin.relic.gitDir(io));
    defer git_dir.deinit(io);
    var store: Store = try .init(gpa, .sha1, git_dir.borrow().*, git_dir.borrow().*, .{});
    defer store.deinit();
    var tx = store.begin(gpa, null);
    defer tx.deinit(io);
    try tx.update("refs/heads/topic", .{ .direct = try Oid.parse(.sha1, head_text) }, .any);
    try tx.commit(io, .{
        .who = .{ .name = "Fixture", .email = "fixture@example.com", .when_secs = 1_700_000_000, .offset_minutes = 0 },
        .message = message,
    });
    const a = try twin.git.readFile(io, ".git/logs/refs/heads/topic");
    defer gpa.free(a);
    const b = try twin.relic.readFile(io, ".git/logs/refs/heads/topic");
    defer gpa.free(b);
    try std.testing.expectEqualStrings(a, b);
    try std.testing.expect(std.mem.endsWith(u8, b, "\tcommit: subject line body\n"));
}

test "an edit named twice, once through HEAD, is refused before anything moves" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "refs/heads");
    try tmp.dir.writeFile(io, .{ .sub_path = "HEAD", .data = "ref: refs/heads/main\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "refs/heads/main", .data = @as([40]u8, @splat('1')) ++ "\n" });
    var held_store = fs.OwnedDir.init(try tmp.dir.openDir(io, ".", .{ .iterate = true }));
    defer held_store.deinit(io);
    var store: Store = try .init(gpa, .sha1, held_store.borrow().*, held_store.borrow().*, .{});
    defer store.deinit();
    var tx = store.begin(gpa, null);
    defer tx.deinit(io);
    try tx.update("HEAD", .{ .direct = try Oid.parse(.sha1, &@as([40]u8, @splat('2'))) }, .any);
    try tx.update("refs/heads/main", .{ .direct = try Oid.parse(.sha1, &@as([40]u8, @splat('3'))) }, .any);
    try expect.failure(error.DuplicateEdit, tx.commit(io, null));
    const main = (try store.read(gpa, io, "refs/heads/main")).?;
    try std.testing.expect(main.direct.eql(try Oid.parse(.sha1, &@as([40]u8, @splat('1')))));
    try std.testing.expect(!try fs.lockHeld(io, tmp.dir, "HEAD"));
}

test "a reference-transaction hook refusing a transaction leaves every ref as it was" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    // What the reference-transaction hook hears is git 2.54's: a
    // "preparing" state, and a symbolic ref's updates among the others.
    for ([_][]const u8{ "preparing", "prepared" }) |state| {
        var body_buf: [160]u8 = undefined;
        const body = try std.mem.print(&body_buf, ".git/rt.log\n{s}", .{state});
        var twin = try HookTwin.init(gpa, io, "record_stdin", body);
        defer twin.deinit();
        const head_text = try twin.git.line(io, &.{ "rev-parse", "HEAD" });
        defer gpa.free(head_text);
        const head = try Oid.parse(.sha1, head_text);

        twin.git.report_failures = false;
        try expect.failure(error.GitFailed, twin.gitWithHooks(io, &.{ "update-ref", "refs/heads/topic", head_text }));

        var git_dir = fs.OwnedDir.init(try twin.relic.gitDir(io));
        defer git_dir.deinit(io);
        var config = try config_mod.Config.parseText(gpa, "", .local);
        defer config.deinit();
        var work = fs.OwnedDir.init(try twin.relic.dir.openDir(io, ".", .{ .iterate = true }));
        defer work.deinit(io);
        var runner = try hooks.Runner.init(gpa, io, .{
            .config = &config,
            .git_dir = .of(git_dir.borrow().*),
            .common_dir = .of(git_dir.borrow().*),
            .work_dir = .of(work.borrow().*),
        }, .{ .environ = &twin.environ }, .{ .output = .ignore });
        defer runner.deinit();
        var store: Store = try .init(gpa, .sha1, git_dir.borrow().*, git_dir.borrow().*, .{});
        defer store.deinit();
        {
            var tx = store.begin(gpa, &runner);
            defer tx.deinit(io);
            try tx.update("refs/heads/topic", .{ .direct = head }, .any);
            try expect.failure(error.HookRejected, tx.commit(io, null));
        }
        try std.testing.expectEqualStrings("reference-transaction", runner.failure.event());
        try std.testing.expect((try store.read(gpa, io, "refs/heads/topic")) == null);
        try std.testing.expect(!try fs.lockHeld(io, git_dir.borrow().*, "refs/heads/topic"));
        try twin.expectSameLog(io);
    }
}

test "a deletion is announced as git announces it, packed or loose" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    // What the reference-transaction hook hears is git 2.54's: a
    // "preparing" state, and a symbolic ref's updates among the others.
    var twin = try HookTwin.init(gpa, io, "record_stdin", logging_hook);
    defer twin.deinit();
    const head_text = try twin.relic.line(io, &.{ "rev-parse", "HEAD" });
    defer gpa.free(head_text);
    const head = try Oid.parse(.sha1, head_text);
    inline for (.{ &twin.git, &twin.relic }) |r| {
        try r.exec(io, &.{ "-c", "core.hooksPath=none", "branch", "packed" });
        try r.exec(io, &.{ "-c", "core.hooksPath=none", "pack-refs", "--all" });
        try r.exec(io, &.{ "-c", "core.hooksPath=none", "branch", "loose" });
    }
    // One loose ref, then a packed and a loose one together.
    try twin.gitWithHooks(io, &.{ "update-ref", "-d", "refs/heads/loose", head_text });
    try twin.gitWithHooks(io, &.{ "branch", "loose" });
    try twin.gitWithHooks(io, &.{ "branch", "-D", "-q", "packed", "loose" });

    var git_dir = fs.OwnedDir.init(try twin.relic.gitDir(io));
    defer git_dir.deinit(io);
    var config = try config_mod.Config.parseText(gpa, "", .local);
    defer config.deinit();
    var work = fs.OwnedDir.init(try twin.relic.dir.openDir(io, ".", .{ .iterate = true }));
    defer work.deinit(io);
    var runner = try hooks.Runner.init(gpa, io, .{
        .config = &config,
        .git_dir = .of(git_dir.borrow().*),
        .common_dir = .of(git_dir.borrow().*),
        .work_dir = .of(work.borrow().*),
    }, .{ .environ = &twin.environ }, .{ .output = .ignore });
    defer runner.deinit();
    var store: Store = try .init(gpa, .sha1, git_dir.borrow().*, git_dir.borrow().*, .{});
    defer store.deinit();
    {
        var tx = store.begin(gpa, &runner);
        defer tx.deinit(io);
        try tx.delete("refs/heads/loose", .{ .matches = head });
        try tx.commit(io, null);
    }
    {
        var tx = store.begin(gpa, &runner);
        defer tx.deinit(io);
        try tx.create("refs/heads/loose", .{ .direct = head });
        try tx.commit(io, null);
    }
    {
        var tx = store.begin(gpa, &runner);
        defer tx.deinit(io);
        // `git branch -D` expects no value.
        try tx.delete("refs/heads/packed", .any);
        try tx.delete("refs/heads/loose", .any);
        try tx.commit(io, null);
    }
    try twin.expectSameLog(io);
}

test "deleting a ref takes its log and its empty directories with it, as git does" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var git = try testgit.Repo.init(gpa, io, &.{});
    defer git.deinit();
    var here = try testgit.Repo.init(gpa, io, &.{});
    defer here.deinit();
    // One date for both, so both commits have one name however long the
    // two setups take between them.
    var environ = try testgit.programEnviron(gpa);
    defer environ.deinit();
    try environ.put("GIT_AUTHOR_DATE", "@1700000000 +0000");
    try environ.put("GIT_COMMITTER_DATE", "@1700000000 +0000");
    inline for (.{ &git, &here }) |r| {
        r.environ = &environ;
        defer r.environ = null;
        try r.exec(io, &.{ "commit", "-q", "--allow-empty", "-m", "one" });
        try r.exec(io, &.{ "branch", "a/b/c" });
        try r.exec(io, &.{ "branch", "d" });
        try r.exec(io, &.{ "branch", "e" });
        try r.exec(io, &.{ "pack-refs", "--all" });
        try r.exec(io, &.{ "branch", "-f", "e", "HEAD" });
    }
    try git.exec(io, &.{ "branch", "-q", "-D", "a/b/c", "d", "e" });

    var git_dir = fs.OwnedDir.init(try here.gitDir(io));
    defer git_dir.deinit(io);
    var store: Store = try .init(gpa, .sha1, git_dir.borrow().*, git_dir.borrow().*, .{});
    defer store.deinit();
    var tx = store.begin(gpa, null);
    defer tx.deinit(io);
    try tx.delete("refs/heads/a/b/c", .must_exist);
    try tx.delete("refs/heads/d", .must_exist);
    try tx.delete("refs/heads/e", .must_exist);
    try tx.commit(io, null);

    const refs_a = try git.run(io, &.{"for-each-ref"});
    defer gpa.free(refs_a);
    const refs_b = try here.run(io, &.{"for-each-ref"});
    defer gpa.free(refs_b);
    try std.testing.expectEqualStrings(refs_a, refs_b);
    const packed_a = try git.readFile(io, ".git/packed-refs");
    defer gpa.free(packed_a);
    const packed_b = try here.readFile(io, ".git/packed-refs");
    defer gpa.free(packed_b);
    try std.testing.expectEqualStrings(packed_a, packed_b);
    const listing_a = try listTree(gpa, io, git.dir);
    defer gpa.free(listing_a);
    const listing_b = try listTree(gpa, io, here.dir);
    defer gpa.free(listing_b);
    try std.testing.expectEqualStrings(listing_a, listing_b);
    try std.testing.expect(std.mem.find(u8, listing_b, "heads/a") == null);
}

/// Every path under `.git/refs` and `.git/logs`, sorted, one per line.
fn listTree(gpa: Allocator, io: Io, top: Io.Dir) ![]u8 {
    var paths: std.ArrayList([]u8) = .empty;
    defer {
        for (paths.items) |p| gpa.free(p);
        paths.deinit(gpa);
    }
    for ([_][]const u8{ ".git/refs", ".git/logs" }) |root| {
        var dir = top.openDir(io, root, .{ .iterate = true }) catch |err| switch (err) {
            // A store that has no logs yet lists nothing under them.
            error.FileNotFound => continue,
            else => |e| return e,
        };
        defer dir.close(io);
        var walker = try dir.walk(gpa);
        defer walker.deinit();
        while (try walker.next(io)) |entry| {
            try paths.append(gpa, try gpa.print("{s}/{s}", .{ root, entry.path }));
        }
    }
    order.bytes([]u8, paths.items);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    for (paths.items) |p| {
        try out.appendSlice(gpa, p);
        try out.append(gpa, '\n');
    }
    return out.toOwnedSlice(gpa);
}

test "fuzz: any packed-refs bytes are a listing or a named error" {
    try shakedown.check(std.testing.allocator, {}, fuzzPacked, .{});
}

fn fuzzPacked(_: void, case: *shakedown.Case) anyerror!void {
    const gpa = std.testing.allocator;
    var scratch: [2048]u8 = undefined;
    const n = shakedown.gen.intRange(case.source, usize, 0, scratch.len);
    case.source.bytes(scratch[0..n]);
    const bytes = try gpa.dupe(u8, scratch[0..n]);
    var listing = Store.parsePacked(gpa, .sha1, bytes) catch |err| switch (err) {
        // A listing or a named error is what any bytes are; memory running
        // out is neither.
        error.OutOfMemory => return error.OutOfMemory,
        else => return,
    };
    defer listing.deinit();
    _ = listing.find("refs/heads/main");
}

test "reading packed refs has one owner when parsing stops" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var held_store = fs.OwnedDir.init(try tmp.dir.openDir(io, ".", .{ .iterate = true }));
    defer held_store.deinit(io);
    var store: Store = try .init(gpa, .sha1, held_store.borrow().*, held_store.borrow().*, .{});
    defer store.deinit();
    try tmp.dir.writeFile(io, .{ .sub_path = "packed-refs", .data = packed_header ++ @as([40]u8, @splat('1')) ++ " refs/heads/main\n" });
    {
        var no_resize = shakedown.alloc.NoResize.init(std.testing.allocator);
        try std.testing.checkAllAllocationFailures(no_resize.allocator(), readPackedForAllocation, .{ io, tmp.dir });
    }
    try tmp.dir.writeFile(io, .{ .sub_path = "packed-refs", .data = "not a ref\n" });
    try expect.failure(error.MalformedPackedRefs, store.readPacked(gpa, io));
}

fn readPackedForAllocation(gpa: Allocator, io: Io, dir: Io.Dir) !void {
    var held_store = fs.OwnedDir.init(try dir.openDir(io, ".", .{ .iterate = true }));
    defer held_store.deinit(io);
    var store: Store = try .init(gpa, .sha1, held_store.borrow().*, held_store.borrow().*, .{});
    defer store.deinit();
    var listed = try store.readPacked(gpa, io);
    defer listed.deinit();
    try expect.equal(@as(usize, 1), listed.entries.len);
    try std.testing.expectEqualStrings("refs/heads/main", listed.entries[0].name);
}

test "listing loose refs preserves allocation resource failures" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "refs/heads");
    // A packed ref stays present when an unreadable loose shadow is skipped.
    try tmp.dir.writeFile(io, .{ .sub_path = "packed-refs", .data = packed_header ++ @as([40]u8, @splat('1')) ++ " refs/heads/main\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "refs/heads/main", .data = "ref: refs/heads/" ++ @as([2000]u8, @splat('a')) ++ "\n" });
    {
        var no_resize = shakedown.alloc.NoResize.init(std.testing.allocator);
        try std.testing.checkAllAllocationFailures(no_resize.allocator(), listLooseRefsForAllocation, .{ io, tmp.dir });
    }
    // A resize or remap that succeeds in one run and not in the next changes how
    // many allocations the listing makes, and an index counted in one run may
    // not be reached in another: every allocator below refuses them.
    var counted_base = shakedown.alloc.NoResize.init(gpa);
    var counting = std.testing.FailingAllocator.init(counted_base.allocator(), .{});
    try listLooseRefsForAllocation(counting.allocator(), io, tmp.dir);
    for (0..counting.alloc_index) |fail_index| {
        var failing_base = shakedown.alloc.NoResize.init(gpa);
        var failing = std.testing.FailingAllocator.init(failing_base.allocator(), .{ .fail_index = fail_index });
        var vtable = failing.allocator().vtable.*;
        vtable.alloc = struct {
            fn alloc(context: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
                const f: *std.testing.FailingAllocator = @ptrCast(@alignCast(context));
                const result = f.allocator().rawAlloc(len, alignment, ra);
                // Fail once, so a swallowed error cannot hide behind a later one.
                if (result == null and f.has_induced_failure) f.fail_index = std.math.maxInt(usize);
                return result;
            }
        }.alloc;
        const recovering: Allocator = .{ .ptr = &failing, .vtable = &vtable };
        try expect.failure(error.OutOfMemory, listLooseRefsForAllocation(recovering, io, tmp.dir));
    }
}

fn listLooseRefsForAllocation(gpa: Allocator, io: Io, dir: Io.Dir) !void {
    var held_store = fs.OwnedDir.init(try dir.openDir(io, ".", .{ .iterate = true }));
    defer held_store.deinit(io);
    var store: Store = try .init(gpa, .sha1, held_store.borrow().*, held_store.borrow().*, .{});
    defer store.deinit();
    var listed = try store.list(gpa, io, "refs/heads/");
    defer listed.deinit();
    try expect.equal(@as(usize, 1), listed.entries.len);
    try std.testing.expect(listed.entries[0].loose);
    try std.testing.expectEqualStrings("refs/heads/" ++ @as([2000]u8, @splat('a')), listed.entries[0].target.symbolic);
}

/// Every file below `dir` but objects and logs, by its `/`-separated path,
/// with its bytes: a before and after of what an operation wrote.
fn refFilesSnapshot(gpa: Allocator, io: Io, dir: Io.Dir) !std.array_hash_map.String([]u8) {
    var out: std.array_hash_map.String([]u8) = .empty;
    errdefer freeRefFilesSnapshot(gpa, &out);
    var walker = try dir.walk(gpa);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (entry.kind == .directory) {
            if (entry.depth() == 1 and (std.mem.eql(u8, entry.basename, "objects") or std.mem.eql(u8, entry.basename, "logs"))) walker.leave(io);
            continue;
        }
        if (entry.kind != .file) continue;
        const path = try gpa.dupe(u8, entry.path);
        errdefer gpa.free(path);
        std.mem.replaceScalar(u8, path, '\\', '/');
        const bytes = try input.whole(io, entry.dir, entry.basename, gpa, .store_file);
        errdefer gpa.free(bytes);
        try out.put(gpa, path, bytes);
    }
    return out;
}

fn freeRefFilesSnapshot(gpa: Allocator, snapshot: *std.array_hash_map.String([]u8)) void {
    var it = snapshot.iterator();
    while (it.next()) |entry| {
        gpa.free(entry.key_ptr.*);
        gpa.free(entry.value_ptr.*);
    }
    snapshot.deinit(gpa);
}

/// Whether one of `scopes` covers `path`, below the common directory;
/// `git_prefix` is the per-worktree directory's place there.
fn scopesCover(scopes: []const WatchScope, git_prefix: []const u8, path: []const u8) bool {
    for (scopes) |scope| {
        const base = if (scope.dir == .git) git_prefix else "";
        const in_base = below(path, base) orelse continue;
        const rest = below(in_base, scope.sub_path) orelse continue;
        if (!scope.recursive and std.mem.findScalar(u8, rest, '/') != null) continue;
        if (scope.names.len == 0) return true;
        for (scope.names) |name| if (std.mem.eql(u8, name, rest)) return true;
    }
    return false;
}

/// What of `path` lies below `folder`, the whole of it when `folder` is
/// empty, or null when it lies elsewhere.
fn below(path: []const u8, folder: []const u8) ?[]const u8 {
    if (folder.len == 0) return path;
    if (path.len <= folder.len or path[folder.len] != '/' or !std.mem.startsWith(u8, path, folder)) return null;
    return path[folder.len + 1 ..];
}

test "the watch scopes cover every ref and HEAD move, in a linked worktree too" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    for ([_]Format{ .files, .reftable }) |format| {
        // `--ref-format=reftable` arrived in 2.45.
        var git = try testgit.Repo.init(gpa, io, if (format == .reftable) &.{"--ref-format=reftable"} else &.{});
        defer git.deinit();
        try git.exec(io, &.{ "commit", "-q", "--allow-empty", "-m", "first" });
        try git.exec(io, &.{ "branch", "gone" });
        try git.exec(io, &.{ "pack-refs", "--all" });
        try git.exec(io, &.{ "worktree", "add", "-q", "-b", "side", "linked" });
        var common = fs.OwnedDir.init(try git.dir.openDir(io, ".git", .{ .iterate = true }));
        defer common.deinit(io);
        var admin = fs.OwnedDir.init(try common.borrow().*.openDir(io, "worktrees/linked", .{}));
        defer admin.deinit(io);
        var main_store: Store = try .init(gpa, .sha1, common.borrow().*, common.borrow().*, .{ .format = format });
        defer main_store.deinit();
        var linked_store: Store = try .init(gpa, .sha1, admin.borrow().*, common.borrow().*, .{ .format = format });
        defer linked_store.deinit();
        const main_scopes = main_store.watchScopes();
        const linked_scopes = linked_store.watchScopes();

        const Step = struct { args: []const []const u8, linked: bool, shared: bool };
        for ([_]Step{
            .{ .args = &.{ "commit", "-q", "--allow-empty", "-m", "main moves" }, .linked = false, .shared = true },
            .{ .args = &.{ "checkout", "-q", "-b", "topic" }, .linked = false, .shared = false },
            .{ .args = &.{ "-C", "linked", "commit", "-q", "--allow-empty", "-m", "side moves" }, .linked = true, .shared = true },
            .{ .args = &.{ "-C", "linked", "checkout", "-q", "-b", "other" }, .linked = true, .shared = false },
            // a branch only `packed-refs` holds: the file in the shared
            // directory is all that changes
            .{ .args = &.{ "-C", "linked", "branch", "-q", "-D", "gone" }, .linked = true, .shared = true },
            .{ .args = &.{ "-C", "linked", "checkout", "-q", "--detach" }, .linked = true, .shared = false },
        }) |step| {
            var before = try refFilesSnapshot(gpa, io, common.borrow().*);
            defer freeRefFilesSnapshot(gpa, &before);
            try git.exec(io, step.args);
            var after = try refFilesSnapshot(gpa, io, common.borrow().*);
            defer freeRefFilesSnapshot(gpa, &after);
            var own = false;
            var other = false;
            for ([_]*const std.array_hash_map.String([]u8){ &before, &after }, [_]*const std.array_hash_map.String([]u8){ &after, &before }) |one, two| {
                var it = one.iterator();
                while (it.next()) |entry| {
                    const same = if (two.get(entry.key_ptr.*)) |bytes| std.mem.eql(u8, bytes, entry.value_ptr.*) else false;
                    if (same) continue;
                    const path = entry.key_ptr.*;
                    if (scopesCover((if (step.linked) linked_scopes else main_scopes).slice(), if (step.linked) "worktrees/linked" else "", path)) own = true;
                    if (scopesCover((if (step.linked) main_scopes else linked_scopes).slice(), if (step.linked) "" else "worktrees/linked", path)) other = true;
                }
            }
            std.testing.expect(own and (!step.shared or other)) catch |err| {
                std.debug.print("{t}: {s} not seen (own {}, other {})\n", .{ format, step.args[step.args.len - 1], own, other });
                return err;
            };
        }
    }
}

/// All errors reported by this namespace.
pub const Error = ReadError || TransactionError || LogReadError || Store.ReadLogError || Store.ExpireLogError || CreateError || Allocator.Error || aegis.own.ReadFileError || Io.Dir.DeleteFileError;

/// git's `create_ref_symlink`: `name` in `dir` replaced by a symbolic link
/// to `target`. Whether it was; where it was not, git falls back to the text.
fn symlinkRef(io: Io, dir: Io.Dir, name: []const u8, target: []const u8) bool {
    fs.deleteFile(io, dir, name) catch |err| switch (err) {
        error.FileNotFound => {},
        else => return false,
    };
    dir.symLink(io, target, name, .{}) catch return false;
    return true;
}
