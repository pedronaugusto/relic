//! A tree changed by paths, without an index: files put, replaced and
//! removed at any depth, and the trees above them written anew.
//!
//! An index holds every path of a tree. This reads only the trees the paths
//! go through and writes only those that changed, so one file put into a
//! large tree costs its own directories. What a path does to a tree is what
//! it does in `git fast-import`: a directory is made where one is needed, in
//! a file's place too, and one that loses its last entry goes.
//!
//!     var editor: relic.odb.tree_editor.Editor = .init(gpa, db, tree, .{});
//!     defer editor.deinit();
//!     try editor.put(io, "docs/api/index.md", .{ .mode = .file, .oid = blob });
//!     try editor.remove(io, "docs/old.md");
//!     const new_tree = try editor.write(io);

const ErrorNamespace = @This();
const Self = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const hash = @import("../hash/hash.zig");
const object = @import("../object/object.zig");
const odb_mod = @import("odb.zig");
const safe_path = @import("../names.zig").path;

const Oid = hash.Oid;

/// Errors from editing a tree.
pub const Error = error{
    /// A path git's `verify_path` refuses: empty, absolute, with an empty,
    /// `.` or `..` part, or one that is `.git` where a file system opens it
    /// as that. `Options.refusal` says which part and why.
    UnsafePath,
    /// A tree a path goes through is an object of another type.
    NotATree,
    /// A path has more parts, or the trees written nest deeper, than
    /// `core.maxTreeDepth`.
    TreeTooDeep,
} || odb_mod.TreeEntryError || object.Tree.Builder.AddError;

/// How paths are taken.
pub const Options = struct {
    /// `core.protectNTFS` and `core.protectHFS`: `Repository.settings` has
    /// the repository's.
    protect: safe_path.Protect = .{},
    /// Where an `error.UnsafePath` says which rule and which part decided.
    refusal: ?*safe_path.Refusal = null,
};

/// The tree being changed. What it reads is kept, so a path near one before
/// it reads nothing again.
pub const Editor = struct {
    pub const Error = ErrorNamespace.Error;

    gpa: Allocator,
    db: *odb_mod.Odb,
    options: Options,
    arena: std.heap.ArenaAllocator.State = .init,
    /// `null` until the first path is taken.
    root: ?*Dir = null,
    base: ?Oid,

    /// A directory whose entries are held.
    const Dir = struct {
        entries: std.array_hash_map.String(Entry) = .empty,
        /// Whether the tree it was read from, or last written as, is not it
        /// any more.
        changed: bool,
    };

    const Entry = struct {
        mode: object.Mode,
        /// As the tree it was read from has it, `object.Tree.Entry.raw_mode`:
        /// an entry no path named keeps it, as in `git fast-import`.
        raw_mode: ?u32 = null,
        /// Behind the entries where `dir` is changed.
        oid: Oid,
        /// A tree's entries, once a path went through it.
        dir: ?*Dir = null,
    };

    /// Change the tree `base`, or an empty one. `db` is borrowed.
    pub fn init(gpa: Allocator, db: *odb_mod.Odb, base: ?Oid, options: Options) Editor {
        return .{ .gpa = gpa, .db = db, .base = base, .options = options };
    }

    /// Release everything. What was not written is dropped.
    pub fn deinit(e: *Editor) void {
        if (e.root) |dir| e.free(dir);
        var arena = e.arena.promote(e.gpa);
        arena.deinit();
        e.* = undefined;
    }

    /// Put `entry` at `path`, over whatever is there: a file in a
    /// directory's place takes all that was in it with it, and a part of
    /// the path that is a file becomes a directory. A `.tree` entry puts a
    /// whole tree there; the empty tree is `remove`. Whether the object is
    /// in the database is not asked.
    pub fn put(e: *Editor, io: Io, path: []const u8, entry: odb_mod.TreeEntry) Self.Error!void {
        const kind = e.db.objectFormat();
        if (entry.oid.kind != kind) return error.ObjectFormatMismatch;
        try e.check(path, entry.mode == .symlink);
        if (entry.mode.isTree() and entry.oid.eql(kind.emptyTree())) return e.removeChecked(io, path);
        var dir = try e.opened(io);
        // Down to the last directory that is there, and the changes made
        // only once nothing more can fail.
        var above: std.ArrayList(*Dir) = .empty;
        defer above.deinit(e.gpa);
        var rest = path;
        while (true) {
            try above.append(e.gpa, dir);
            const slash = std.mem.findScalar(u8, rest, '/') orelse break;
            const held = dir.entries.getPtr(rest[0..slash]) orelse break;
            if (!held.mode.isTree()) break;
            dir = try e.enter(io, held);
            rest = rest[slash + 1 ..];
        }
        // What is missing of the path, made from its end.
        var new: Entry = .{ .mode = entry.mode, .oid = entry.oid };
        errdefer if (new.dir) |made| e.free(made);
        while (std.mem.findScalarLast(u8, rest, '/')) |slash| {
            const made = try e.gpa.create(Dir);
            made.* = .{ .changed = true };
            errdefer {
                made.entries.deinit(e.gpa);
                e.gpa.destroy(made);
            }
            try made.entries.put(e.gpa, try e.keep(rest[slash + 1 ..]), new);
            new = .{ .mode = .tree, .oid = kind.emptyTree(), .dir = made };
            rest = rest[0..slash];
        }
        if (dir.entries.getPtr(rest)) |held| {
            if (held.dir) |old| e.free(old);
            held.* = new;
        } else try dir.entries.put(e.gpa, try e.keep(rest), new);
        for (above.items) |changed| changed.changed = true;
    }

    /// Take `path` out: a file, or a directory with everything in it, and
    /// each directory above it that has nothing left. Nothing at `path` is
    /// nothing to do.
    pub fn remove(e: *Editor, io: Io, path: []const u8) Self.Error!void {
        try e.check(path, false);
        return e.removeChecked(io, path);
    }

    fn removeChecked(e: *Editor, io: Io, path: []const u8) Self.Error!void {
        var dir = try e.opened(io);
        var above: std.ArrayList(*Dir) = .empty;
        defer above.deinit(e.gpa);
        var rest = path;
        while (std.mem.findScalar(u8, rest, '/')) |slash| {
            try above.append(e.gpa, dir);
            const held = dir.entries.getPtr(rest[0..slash]) orelse return;
            if (!held.mode.isTree()) return;
            dir = try e.enter(io, held);
            rest = rest[slash + 1 ..];
        }
        const gone = dir.entries.fetchSwapRemove(rest) orelse return;
        if (gone.value.dir) |old| e.free(old);
        dir.changed = true;
        // A directory left empty goes when it is written.
        for (above.items) |changed| changed.changed = true;
    }

    /// Write every tree that changed as a loose object, the deepest first,
    /// and return the whole tree's name: the empty tree's where nothing is
    /// left. The editor may go on from there.
    pub fn write(e: *Editor, io: Io) Self.Error!Oid {
        if (e.root == null) if (e.base) |base| return base;
        const root = try e.opened(io);
        // Only a tree read or written is not changed.
        if (!root.changed) return e.base.?;
        const oid = try e.writeDir(io, root, 0) orelse try e.db.write(io, .tree, "");
        root.changed = false;
        e.base = oid;
        return oid;
    }

    /// `dir` written, or `null` where nothing is in it, which no tree above
    /// it names.
    fn writeDir(e: *Editor, io: Io, dir: *Dir, depth: u32) Self.Error!?Oid {
        if (depth > e.db.maxTreeDepth()) return error.TreeTooDeep;
        try io.checkCancel();
        var at = dir.entries.count();
        while (at != 0) {
            at -= 1;
            const entry = &dir.entries.values()[at];
            const below = entry.dir orelse continue;
            if (!below.changed) continue;
            if (try e.writeDir(io, below, depth + 1)) |oid| {
                entry.oid = oid;
                below.changed = false;
            } else {
                dir.entries.swapRemoveAt(at);
                e.free(below);
            }
        }
        if (dir.entries.count() == 0) return null;
        var builder: object.Tree.Builder = .init(e.gpa, e.db.objectFormat());
        defer builder.deinit();
        var it = dir.entries.iterator();
        while (it.next()) |entry| try builder.addEntry(.{ .mode = entry.value_ptr.mode, .name = entry.key_ptr.*, .oid = entry.value_ptr.oid, .raw_mode = entry.value_ptr.raw_mode });
        const bytes = try builder.build();
        defer e.gpa.free(bytes);
        return try e.db.write(io, .tree, bytes);
    }

    fn check(e: *const Editor, path: []const u8, symlink: bool) Self.Error!void {
        _ = try safe_path.checked(path, .{ .use = .stored, .protect = e.options.protect, .symlink = symlink, .refusal = e.options.refusal });
        if (std.mem.countScalar(u8, path, '/') >= e.db.maxTreeDepth()) return error.TreeTooDeep;
    }

    /// The root's entries, read on the first path.
    fn opened(e: *Editor, io: Io) Self.Error!*Dir {
        if (e.root) |root| return root;
        const root = if (e.base) |base| try e.read(io, base) else made: {
            const empty = try e.gpa.create(Dir);
            empty.* = .{ .changed = true };
            break :made empty;
        };
        e.root = root;
        return root;
    }

    /// The entries of the tree `entry` names, read on the first path
    /// through it.
    fn enter(e: *Editor, io: Io, entry: *Entry) Self.Error!*Dir {
        if (entry.dir) |dir| return dir;
        const dir = try e.read(io, entry.oid);
        entry.dir = dir;
        return dir;
    }

    fn read(e: *Editor, io: Io, oid: Oid) Self.Error!*Dir {
        const found = try e.db.read(io, oid);
        defer e.db.allocator().free(found.bytes);
        if (found.type != .tree) return error.NotATree;
        const dir = try e.gpa.create(Dir);
        dir.* = .{ .changed = false };
        errdefer e.free(dir);
        var it = object.Tree.parse(e.db.objectFormat(), found.bytes).iterate();
        while (try it.next()) |entry| {
            // Only a damaged tree names a thing twice, and one written from
            // it would lose one of the two.
            if (dir.entries.contains(entry.name)) return error.DuplicateEntry;
            try dir.entries.put(e.gpa, try e.keep(entry.name), .{ .mode = entry.mode, .oid = entry.oid, .raw_mode = entry.raw_mode });
        }
        return dir;
    }

    /// `name`, kept for as long as the editor.
    fn keep(e: *Editor, name: []const u8) Allocator.Error![]const u8 {
        var arena = e.arena.promote(e.gpa);
        defer e.arena = arena.state;
        return arena.allocator().dupe(u8, name);
    }

    /// Release a directory's entries and those under it. No deeper than a
    /// path may be.
    fn free(e: *Editor, dir: *Dir) void {
        for (dir.entries.values()) |entry| if (entry.dir) |below| e.free(below);
        dir.entries.deinit(e.gpa);
        e.gpa.destroy(dir);
    }
};
