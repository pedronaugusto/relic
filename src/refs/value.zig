const ErrorNamespace = @This();
const std = @import("std");
const aegis = @import("aegis");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const hash = @import("../hash/hash.zig");
const Oid = hash.Oid;
const object = @import("../object/object.zig");
const fs = @import("../fs/fs.zig");
const reftable = @import("reftable/table.zig");
const reflog = @import("reflog.zig");
const names = @import("../names.zig").ref;
const hooks = @import("../hooks.zig");
const policy = @import("reftable/stack/policy.zig");
/// The header `packed-refs` carries, with the space before the newline that
/// is in git's source and in no document.
pub const packed_header = "# pack-refs with: peeled fully-peeled sorted \n";

/// How deep a chain of symbolic refs may go. git's own cap.
pub const max_symbolic_depth: u8 = 5;

/// Errors from reading refs.
pub const ReadError = error{
    /// A loose ref file that is neither an object name nor `ref: <name>`.
    MalformedRef,
    /// A `packed-refs` line that is neither a ref nor a peel nor a comment.
    MalformedPackedRefs,
    /// A symbolic ref chain longer than `max_symbolic_depth`, or one that
    /// came back to a name it had already been through.
    SymbolicRefLoop,
    /// A ref name git would not accept — including one ending in `.lock`,
    /// which is the name of the file that blocks every update to the ref
    /// without it.
    InvalidRefName,
} || Allocator.Error || aegis.own.ReadFileError || Io.Dir.OpenError || Io.Dir.Iterator.Error ||
    policy.Error;

/// Errors from a transaction.
pub const TransactionError = error{
    /// The ref's current value is not the one the edit expected. Nothing has
    /// changed.
    ExpectedValueMismatch,
    /// The ref exists and the edit required that it did not.
    RefAlreadyExists,
    /// The ref does not exist and the edit required that it did.
    RefNotFound,
    /// Another writer holds `<ref>.lock`. Nothing has changed and the lock
    /// is exactly as it was found.
    LockHeld,
    /// The same ref was named twice in one transaction.
    DuplicateEdit,
    /// A ref name and a directory of refs cannot both exist:
    /// `refs/heads/a` and `refs/heads/a/b` are the same path.
    RefNameConflict,
    /// A name that reaches another worktree's own refs,
    /// `main-worktree/<name>` or `worktrees/<id>/<name>`: they are read
    /// from any worktree, and written by a store opened in that one.
    OtherWorktreeRef,
    /// The repository's database keeps objects in memory alone
    /// (`Odb.holdWrites`), one of which the ref may name. Nothing has
    /// changed.
    ObjectsHeld,
    /// Every ref has moved and every log has its line; the directory of a
    /// reftable could not be synced after it, so only whether that outlasts
    /// a power cut is not known. The operation is done: what follows it is
    /// still to be done, and nothing is to be taken back or tried again.
    /// A command of several steps goes on past it and returns it last, with
    /// everything done and what it would have returned released.
    PublishedNotDurable,
} || ReadError || fs.CommitError || fs.LockError || reflog.AppendError ||
    Io.Dir.DeleteFileError || Io.Dir.CreateDirPathError || hooks.Error || Io.Dir.WriteFileError;

/// Errors from laying down a new ref store's directories.
pub const CreateError = Io.Dir.CreateDirPathError || Io.Dir.WriteFileError;

/// Where a repository's refs are kept.
pub const Format = enum {
    /// Loose files under `refs/` and `packed-refs`.
    files,
    /// A reftable stack under `reftable/`, which `extensions.refStorage`
    /// names.
    reftable,

    /// The format's name in `extensions.refStorage`.
    pub fn name(format: Format) []const u8 {
        return switch (format) {
            .files => "files",
            .reftable => "reftable",
        };
    }

    /// The format `extensions.refStorage` names, exactly as git's
    /// `ref_storage_format_by_name` matches it, or `null`.
    pub fn parse(text: []const u8) ?Format {
        inline for (comptime std.enums.values(Format)) |format| {
            if (std.mem.eql(u8, text, format.name())) return format;
        }
        return null;
    }
};

/// What a ref store asks of the objects its refs name: what an annotated
/// tag peels to, for a reftable to record beside it as git's does, whether
/// an object is there, and that those written are durable before a ref
/// names one. A repository's own store has its repository's
/// (`Store.Options.objects`): a node its owner embeds, found again from
/// the node by `@fieldParentPtr`.
pub const Peeler = struct {
    vtable: *const VTable,

    pub const VTable = struct {
        /// The object `oid` peels to when it is an annotated tag, or
        /// `null` when it is not one or cannot be read. A cancel and a want
        /// of memory are the caller's.
        peel: *const fn (peeler: *Peeler, io: Io, oid: Oid) (Io.Cancelable || Allocator.Error)!?Oid,
        /// Whether the database holds `oid`; `null` takes every object as
        /// held. `Store.pack` leaves a ref whose object is missing loose,
        /// as git's `ref_resolves_to_object` does. A cancel and a want of
        /// memory are the caller's.
        exists: ?*const fn (peeler: *Peeler, io: Io, oid: Oid) (Io.Cancelable || Allocator.Error)!bool = null,
        /// Make the objects written so far durable, names included, as far
        /// as `core.fsync` asks for them; `null` where nothing is owed. A
        /// ref names an object only after this.
        sync: ?*const fn (peeler: *Peeler, io: Io) TransactionError!void = null,
    };

    pub fn peel(p: *Peeler, io: Io, oid: Oid) (Io.Cancelable || Allocator.Error)!?Oid {
        return p.vtable.peel(p, io, oid);
    }

    pub fn exists(p: *Peeler, io: Io, oid: Oid) (Io.Cancelable || Allocator.Error)!bool {
        const held = p.vtable.exists orelse return true;
        return held(p, io, oid);
    }

    pub fn sync(p: *Peeler, io: Io) TransactionError!void {
        const make = p.vtable.sync orelse return;
        return make(p, io);
    }
};

/// Which refs `Store.pack` packs, and what becomes of their loose files:
/// git's `pack-refs` options.
pub const PackOptions = struct {
    /// The refs to pack, as wildmatch patterns over the whole name, `*`
    /// crossing `/`: git's `--include`, `refs/tags/*` when none is given,
    /// and `*` for `--all`.
    include: []const []const u8 = &.{"refs/tags/*"},
    /// The refs to leave loose however `include` reads: `--exclude`.
    exclude: []const []const u8 = &.{},
    /// Remove each packed ref's loose file, when it still holds what was
    /// packed: git's `--prune`, its default.
    prune: bool = true,
    /// `--auto`: in the files format only when the loose refs to pack
    /// outnumber git's measure of the packed file, in a reftable stack as
    /// git's geometric rule asks.
    auto: bool = false,
    /// Peels what a packed tag points at, and says which objects exist.
    objects: *Peeler,
    /// Told by `reference-transaction` what git tells it of a packing in
    /// the files format, or `null` for no hook: one transaction for what
    /// `packed-refs` gains, then one for each loose file that goes.
    hooks: ?*hooks.Runner,
};

/// What a ref points at.
pub const Ref = union(enum) {
    /// An object name.
    direct: Oid,
    /// Another ref's name, which is what `HEAD` usually holds. Owned by
    /// whatever produced it.
    symbolic: []const u8,
};

/// A ref with its name, as `list` hands them back.
pub const Named = struct {
    /// Owned by the listing.
    name: []const u8,
    target: Ref,
    /// The object an annotated tag points at, when `packed-refs` carried a
    /// peel line for it.
    peeled: ?Oid = null,
    /// Whether the ref was found loose rather than in `packed-refs`.
    loose: bool,
};

/// A fully resolved ref: the name it ended at and the object it points to.
pub const Resolved = struct {
    /// The last name in the chain. Owned by the caller.
    name: []const u8,
    oid: Oid,
    /// Whether that last name was read from `packed-refs`, git's
    /// `REF_ISPACKED`. Never set in a reftable repository.
    from_packed: bool,
};

/// What an edit requires the ref's current value to be.
pub const Expected = union(enum) {
    /// Whatever it is.
    any,
    /// It must not exist.
    must_not_exist,
    /// It must exist, with any value.
    must_exist,
    /// It must be exactly this.
    matches: Oid,
};

/// What a log entry a transaction writes says.
pub const LogMessage = struct {
    who: object.Signature,
    /// The text after the tab, which the transaction collapses as git
    /// does: every run of whitespace one space, none at either end. Empty
    /// writes no tab.
    message: []const u8 = "",
    policy: reflog.Policy = .standard,
};

/// A ref a listing found and could not take as one: git's
/// `REF_ISBROKEN`. It is not in `entries`, and no read gives it a value;
/// one whose name is still safe can be deleted by that name.
pub const Broken = struct {
    /// Owned by the listing.
    name: []const u8,
    why: Why,

    pub const Why = enum {
        /// A name `names.checkFormat` refuses and `names.isSafe` takes:
        /// listed, never read, and deletable.
        bad_name,
        /// A name that reaches out of the ref directories, on which git
        /// dies: listed, and neither read nor deleted.
        unsafe_name,
        /// A file whose content is no ref, which shadows anything packed
        /// under its name.
        bad_content,
    };
};

/// A list of refs, loose entries shadowing packed ones.
pub const Listing = struct {
    pub const Error = ErrorNamespace.Error;

    gpa: Allocator,
    arena: std.heap.ArenaAllocator.State,
    entries: []Named,
    /// What was found and is not a ref git would read, sorted by name.
    broken: []Broken = &.{},

    /// Release the listing and everything in it.
    pub fn deinit(listing: *Listing) void {
        var arena = listing.arena.promote(listing.gpa);
        arena.deinit();
        listing.* = undefined;
    }

    /// The entry named `name`, or `null`. A linear walk over a sorted
    /// list; the lists are small enough that a bisection would only make
    /// the code longer.
    pub fn find(listing: *const Listing, name: []const u8) ?Named {
        for (listing.entries) |entry| {
            if (std.mem.eql(u8, entry.name, name)) return entry;
        }
        return null;
    }
};

/// How many refs a transaction over loose files changes with each one's lock
/// left open, two descriptors to a lock. A larger one closes every lock once
/// the new value is in it, as git does. One this small, a branch and the
/// `HEAD` on it, is spared the calls that find a closed lock again.
pub const max_open_locks = 4;

/// One ref's change.
pub const Edit = struct {
    /// Owned by the transaction.
    name: []const u8,
    /// `name` as the store reaches it on the disk, checked where the edit
    /// was added.
    ref: names.Checked,
    /// `null` deletes the ref.
    new: ?Ref,
    expected: Expected,
    /// Filled in by `prepare`.
    old: ?Oid = null,
    lock: ?fs.LockFile = null,
    lock_buffer: []u8 = &.{},
    /// Whether a deleted ref is in `packed-refs`, read under its lock,
    /// whether or not it is loose too: what decides whether the packed
    /// file has to be rewritten.
    was_packed: bool = false,
    /// Set by the files format's `prepare` on a deletion that stands: git's
    /// `packed-refs` step, which the hook is told of, has a line for it.
    in_packed_step: bool = false,
    /// Whether to go through the ref to the one it names, when it is
    /// symbolic.
    deref: bool = true,
    /// `EditOptions.untold_old`.
    untold_old: bool = false,
    /// Set by `prepare` on a symbolic ref an update went through, and on
    /// `HEAD` when the branch it names moves: the ref is locked and its
    /// log gains the line, and its own value is left alone. The line's
    /// values are those of the edit at `via`.
    via: ?usize = null,
    /// The new value goes over a ref that git deletes first, as its rename
    /// does with a ref at the new name: the hook is told of the deletion,
    /// and a value in `packed-refs` goes once the new one is in place. The
    /// ref is there throughout.
    replaces: bool = false,
    /// Set by `prepare` with `via` on a `HEAD` that is there only because it
    /// names the branch at `via`: one that names another by the time its
    /// lock is held is left out, where a symbolic ref the caller's edit went
    /// through refuses the transaction.
    follows: bool = false,
    /// Set by `prepare` when the ref is not symbolic and already holds the
    /// new value: git's no-op update, which writes neither the ref nor a
    /// log line for it (a ref logged through it still gains its line).
    unchanged: bool = false,
    /// Set by `commit` once the new value is in the ref's place.
    installed: bool = false,
    /// This edit's own log text, owned: `EditOptions.message`.
    message: ?[]const u8 = null,
    /// Set by `prepare` on the ref at the end of a symbolic chain: the
    /// edit it was split from, whose name git's messages give.
    origin: ?usize = null,
    /// Set by `prepare` when a transaction that allows failure refused
    /// this edit, or its ref no longer `follows` the one at `via`: it is
    /// left out of the commit, and so is every ref logged through it.
    rejected: bool = false,

    /// Whether `packed-refs` is to have no value of this ref once the
    /// transaction is made, which is git's step of a deletion.
    pub fn unpacks(edit: Edit) bool {
        return edit.via == null and !edit.rejected and (edit.new == null or edit.replaces);
    }
};

/// Why a transaction that allows failure refused one edit: git's
/// `ref_transaction_error`, short of its generic one, which fails the
/// whole transaction.
pub const Rejection = enum {
    name_conflict,
    create_exists,
    nonexistent_ref,
    incorrect_old_value,

    /// git's `ref_transaction_error_msg`, which a push reports.
    pub fn message(r: Rejection) []const u8 {
        return switch (r) {
            .name_conflict => "refname conflict",
            .create_exists => "reference already exists",
            .nonexistent_ref => "reference does not exist",
            .incorrect_old_value => "incorrect old value provided",
        };
    }

    /// The error a transaction that does not allow failure gives up with,
    /// for an edit that expected `expected`: a ref missing where a value
    /// was expected is that value not matching.
    pub fn err(r: Rejection, expected: Expected) TransactionError {
        return switch (r) {
            .name_conflict => error.RefNameConflict,
            .create_exists => error.RefAlreadyExists,
            .nonexistent_ref => if (expected == .matches) error.ExpectedValueMismatch else error.RefNotFound,
            .incorrect_old_value => error.ExpectedValueMismatch,
        };
    }
};

/// An edit a transaction that allows failure refused.
pub const Rejected = struct {
    /// The name the edit was given, of a symbolic ref too when it is the
    /// ref that one names that was refused. Borrowed from the transaction.
    name: []const u8,
    reason: Rejection,
    /// git's words for it, owned by the transaction.
    detail: []const u8,
};

/// Refuse the edit at `index` of `tx` for `reason`, in git's words: with
/// `allow_failure` it is recorded and left out, and without it the whole
/// transaction fails with `reason`'s error, as git's
/// `ref_transaction_maybe_set_rejected` decides. For each backend's
/// `prepare`.
pub fn reject(tx: anytype, index: usize, reason: Rejection, comptime format: []const u8, args: anytype) TransactionError!void {
    if (!tx.allow_failure) return reason.err(tx.edits.items[index].expected);
    const detail = try tx.gpa.print(format, args);
    errdefer tx.gpa.free(detail);
    const edit = &tx.edits.items[index];
    try tx.rejected.append(tx.gpa, .{ .name = originalName(tx, index), .reason = reason, .detail = detail });
    edit.rejected = true;
}

/// The edit at `index` of `tx` held to the value it expected, the ref
/// there now `exists` and resolving to `current`: whether it stands,
/// refused in git's words when it does not (`check_old_oid`, and the
/// missing ref of `lock_raw_ref`).
pub fn checkExpected(tx: anytype, index: usize, exists: bool, current: ?Oid) TransactionError!bool {
    const edit = tx.edits.items[index];
    const name = originalName(tx, index);
    switch (edit.expected) {
        .any => return true,
        .must_not_exist => if (exists) {
            try reject(tx, index, .create_exists, "cannot lock ref '{s}': reference already exists", .{name});
            return false;
        },
        .must_exist => if (!exists) {
            try reject(tx, index, .nonexistent_ref, "cannot lock ref '{s}': unable to resolve reference '{s}'", .{ name, edit.name });
            return false;
        },
        .matches => |want| {
            if (!exists) {
                try reject(tx, index, .nonexistent_ref, "cannot lock ref '{s}': unable to resolve reference '{s}'", .{ name, edit.name });
                return false;
            }
            const have = current orelse {
                try reject(tx, index, .nonexistent_ref, "cannot lock ref '{s}': reference is missing but expected {f}", .{ name, want });
                return false;
            };
            if (!have.eql(want)) {
                try reject(tx, index, .incorrect_old_value, "cannot lock ref '{s}': is at {f} but expected {f}", .{ name, have, want });
                return false;
            }
        },
    }
    return true;
}

/// The name git's messages give the edit at `index`: the one it was split
/// from, when it is the end of a symbolic chain.
pub fn originalName(tx: anytype, index: usize) []const u8 {
    var at = index;
    while (tx.edits.items[at].origin) |from| at = from;
    return tx.edits.items[at].name;
}

/// Whether `edit` changes nothing: refused, or only logged through a ref
/// that was refused.
/// Whether a ref whose value is `current` already holds `new`: both
/// direct and equal, git's no-op update. A symbolic ref is always written.
pub fn isUnchanged(current: ?Ref, new: ?Ref) bool {
    const now = current orelse return false;
    const want = new orelse return false;
    if (now != .direct or want != .direct) return false;
    return now.direct.eql(want.direct);
}

pub fn leftOut(edits: []const Edit, edit: Edit) bool {
    if (edit.rejected) return true;
    const at = edit.via orelse return false;
    return edits[at].rejected;
}

/// The other names a transaction writes that git's name check holds
/// `index`'s against: every edit's own, short of those refused. The
/// one at `name` exactly, when `below` is false; the least one under
/// `name/`, when it is true. Found through the transaction's `by_name` and
/// `sorted`, so a check costs no more in a large transaction than a few
/// comparisons.
pub fn otherEdit(tx: anytype, index: usize, name: []const u8, below: bool) ?[]const u8 {
    const edits = tx.edits.items;
    if (!below) {
        tx.compared += 1;
        const at = tx.by_name.get(name) orelse return null;
        return if (at != index and edits[at].via == null and !edits[at].rejected) edits[at].name else null;
    }
    const folder: Folder = .{ .name = name, .edits = edits, .compared = &tx.compared };
    const from = std.sort.lowerBound(usize, tx.sorted.items, folder, Folder.order);
    for (tx.sorted.items[from..]) |at| {
        if (folder.order(at) != .eq) return null;
        if (at != index and edits[at].via == null and !edits[at].rejected) return edits[at].name;
    }
    return null;
}

/// `<name>/` against the edits' names.
const Folder = struct {
    name: []const u8,
    edits: []const Edit,
    compared: *usize,

    /// `.eq` for an edit's name that begins with it.
    fn order(f: Folder, at: usize) std.math.Order {
        f.compared.* += 1;
        const other = f.edits[at].name;
        const shared = @min(f.name.len, other.len);
        const leading = std.mem.order(u8, f.name[0..shared], other[0..shared]);
        if (leading != .eq) return leading;
        // One that ends within `<name>/` comes before it.
        if (other.len <= f.name.len) return .gt;
        return std.math.order(@as(u8, '/'), other[f.name.len]);
    }
};

/// All errors reported by this namespace.
pub const Error = ReadError || TransactionError || CreateError;

/// One ref-log entry's name and old/new object names, borrowed for the write.
pub const AppendInputs = struct { name: []const u8, old: Oid, new: Oid };

/// How a caller-owned keeper filters a named ref log.
pub const ExpireOptions = struct {
    /// The ref whose log is filtered by the supplied keeper.
    name: []const u8,
    /// git's `--rewrite`: each kept entry's old value becomes the new
    /// value of the entry kept before it, so the log still reads as a
    /// chain once entries between them are gone.
    rewrite: bool = false,
    /// git's `--updateref`: the ref is set to the newest kept entry's
    /// new value. A symbolic ref, a log nothing of which is kept, or a
    /// newest kept entry that is the ref's deletion leaves the ref as it
    /// is.
    update_ref: bool = false,
};
