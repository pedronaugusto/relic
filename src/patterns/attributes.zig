//! `.gitattributes`, and the line-ending conversion it drives.
//!
//! Only the attributes that change the bytes of a blob are interpreted here:
//! `text`, `eol`, the `crlf` that came before `text`, and the two that are
//! not line endings — `working-tree-encoding`, a named refusal, and
//! `filter`, which `convert.zig` runs. Every other
//! attribute is read, stored and handed back, so a caller may act on `diff`,
//! `merge` or one of its own without this package having an opinion.
//!
//! The conversion decision uses git's *check-in* binary rule and not the diff
//! one. They are different rules and using the diff rule here would normalise
//! a file git leaves alone, which produces a different blob and therefore a
//! different tree.

const ErrorNamespace = @This();
const c_quote = @import("../text.zig").c_quote;
const Self = @This();

const std = @import("std");
const expect = @import("shakedown").expect;
const aegis = @import("aegis");
const shakedown_mod = @import("shakedown");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const sets = @import("set.zig");
const sweep = @import("sweep");
const Kind = sweep.Kind;
const encoding = @import("../text.zig").encoding;
const decimal = @import("../text.zig").decimal;
const fs = @import("../fs/fs.zig");
const sorting = @import("../sorting.zig");
const Oid = @import("../hash/hash.zig").Oid;

/// Errors from loading attributes.
pub const Error = Allocator.Error || aegis.own.ReadFileError || CopyError;

/// The index's copy of a `.gitattributes` or a `.gitignore` (`Behind`) could
/// not be read, by the names the object database gives.
pub const CopyError = error{
    CorruptLooseObject,
    CorruptPackEntry,
    ObjectNameMismatch,
    ObjectTooLarge,
    PromisorFetchFailed,
    /// Any other damage: of a pack's own tables, of the tree a sparse
    /// directory stands for, or of the replace refs.
    MalformedObject,
};

/// Where a directory's `.gitattributes` and `.gitignore` are read.
pub const From = struct {
    /// The working tree, which its caller keeps and closes.
    wt: aegis.own.Unowned(Io.Dir),
    /// The index behind the working tree, for what is not there; `null`
    /// where git's command reads no index: one that goes through commits, a
    /// merge's own reading, and a checkout, which has the tree's files
    /// first (`worktree.engine.addTreeAttributes`).
    behind: ?Behind,
};

/// The index's copies of `.gitattributes` and `.gitignore`, which git reads
/// where the working tree's cannot be opened: a `.gitattributes` always
/// (`GIT_ATTR_CHECKIN`), a `.gitignore` where its entry is skip-worktree.
/// `index.behind` makes one of an index and its objects, which outlive it.
pub const Behind = struct {
    pub const Error = ErrorNamespace.Error;

    index: *const anyopaque,
    /// The objects the index names.
    objects: *anyopaque,
    vtable: *const VTable,
    /// What the operation is making of the index, where that is not in
    /// `index` yet.
    changes: ?*const Changes = null,

    pub const VTable = struct {
        /// The index's copy at `path`: the entry's, our side's of a
        /// conflict, or the one in the sparse directory that stands for it.
        /// `null` for none.
        find: *const fn (index: *const anyopaque, objects: *anyopaque, io: Io, path: []const u8) ErrorNamespace.Error!?Copy,
        /// The bytes of `copy`, in `gpa`. `null` where it is no blob, or not
        /// in the database, which git passes over too; a damaged one is an
        /// error, as git stops there.
        read: *const fn (objects: *anyopaque, gpa: Allocator, io: Io, copy: Copy) ErrorNamespace.Error!?[]u8,
    };

    /// The entries an operation is changing, by the caller's own record of
    /// them: a node in what holds it.
    pub const Changes = struct {
        /// What becomes of the entry at `path`; `null` where it stays.
        find: *const fn (node: *const Changes, io: Io, path: []const u8) ErrorNamespace.Error!?Change,
    };
    /// What becomes of one entry.
    pub const Change = union(enum) { gone, blob: Oid };

    /// The index's copy of one file.
    pub const Copy = struct {
        oid: Oid,
        /// The entry is skip-worktree, as every file of a sparse directory
        /// is.
        skip_worktree: bool,
    };

    /// The same index, with `changes` being made of it.
    pub fn changedBy(b: Behind, changes: *const Changes) Behind {
        var out = b;
        out.changes = changes;
        return out;
    }

    /// The copy at `path`, as the operation's changes leave it, or as the
    /// index has it (`VTable.find`).
    pub fn find(b: Behind, io: Io, path: []const u8) Self.Error!?Copy {
        if (b.changes) |changes| if (try changes.find(changes, io, path)) |change| return switch (change) {
            .gone => null,
            .blob => |oid| .{ .oid = oid, .skip_worktree = false },
        };
        return b.vtable.find(b.index, b.objects, io, path);
    }

    /// The bytes of `copy`, in `gpa` (`VTable.read`).
    pub fn read(b: Behind, gpa: Allocator, io: Io, copy: Copy) Self.Error!?[]u8 {
        return b.vtable.read(b.objects, gpa, io, copy);
    }
};

/// A file read as absent, and why (`Attrs.skipped`).
pub const Skipped = struct {
    /// Borrowed from the attributes.
    source: []const u8,
    /// Closed to this process, a link that leads round to itself,
    /// `error.StreamTooLong` past `Attrs.max_file_size`, or
    /// `error.ObjectNotFound` for the index's copy of one, which is not in
    /// the database.
    reason: Reason,

    /// What a file is passed over for.
    pub const Reason = Self.Error || fs.StatError || error{ObjectNotFound};
};

/// What one attribute is set to.
pub const State = union(enum) {
    /// `attr` — set.
    set,
    /// `-attr` — unset.
    unset,
    /// `!attr` — explicitly unspecified, which stops a lower-precedence
    /// file from setting it.
    unspecified,
    /// `attr=value`.
    value: []const u8,

    /// Whether the attribute is set, either bare or to a value.
    pub fn isSet(s: State) bool {
        return switch (s) {
            .set, .value => true,
            .unset, .unspecified => false,
        };
    }
};

/// One `name=state` pair on one line.
pub const Assignment = struct {
    name: []const u8,
    state: State,
};

const builtin_binary = [_]Assignment{
    .{ .name = "diff", .state = .unset },
    .{ .name = "merge", .state = .unset },
    .{ .name = "text", .state = .unset },
};

/// One line of an attributes file.
pub const Rule = struct {
    /// The pattern as the line has it, unquoted.
    text: []const u8,
    /// The glob, with a leading `/` removed.
    glob: []const u8,
    /// The directory the rule is relative to, `/`-separated, empty at the
    /// root.
    base: []const u8,
    anchored: bool,
    dir_only: bool,
    assignments: []Assignment,
    source: []const u8,
    line: u32,
};

/// One file's rules, at one level of precedence.
pub const Level = struct {
    base: []const u8,
    rules: []Rule,
    /// Private: the compiled set, owned by the attributes.
    compiled: *anyopaque,
    /// Higher wins. `info/attributes` is highest, then the deepest
    /// `.gitattributes`, down to the global file.
    precedence: u32,
    /// Loaded by `enter` rather than by the caller, so `leave` takes it
    /// away again.
    entered: bool = false,
    /// How many levels the attributes were given before this one, those
    /// gone since among them.
    number: usize,
    /// Private: the level's rules, macros and names, and the text where the
    /// attributes read it themselves. Goes with the level.
    storage: std.heap.ArenaAllocator.State,
};

/// The precedence `info/attributes` is given, above every `.gitattributes`.
///
/// git reads attributes in the opposite order from ignore rules:
/// `info/attributes` wins over a file in the working tree, where
/// `info/exclude` loses to one.
pub const info_precedence: u32 = 1_000_000;

/// The precedence the global and system files are given, below everything.
pub const global_precedence: u32 = 0;

/// The attributes that apply to one path.
pub const Attributes = struct {
    /// Every assignment that applied, most significant first. All of it is
    /// the allocator's the lookup was given, and outlives the levels it came
    /// from.
    items: []const Assignment,

    /// The state of `name`, or `null` when nothing set it.
    pub fn get(a: Attributes, name: []const u8) ?State {
        for (a.items) |item| {
            if (std.mem.eql(u8, item.name, name)) return item.state;
        }
        return null;
    }

    /// Whether `name` is set.
    pub fn isSet(a: Attributes, name: []const u8) bool {
        const state = a.get(name) orelse return false;
        return state.isSet();
    }

    /// Whether `name` is set and nothing more, git's `ATTR_TRUE`: a value
    /// is not true.
    pub fn isTrue(a: Attributes, name: []const u8) bool {
        const state = a.get(name) orelse return false;
        return state == .set;
    }

    /// The value of `name`, or `null` when it is unset or has no value.
    pub fn value(a: Attributes, name: []const u8) ?[]const u8 {
        const state = a.get(name) orelse return null;
        return switch (state) {
            .value => |v| v,
            else => null,
        };
    }

    /// How many characters a conflict marker of the file has: the number
    /// the value of `conflict-marker-size` starts with, as git's `atoi`
    /// reads it, or seven.
    pub fn conflictMarkerSize(a: Attributes) u32 {
        const text = a.value("conflict-marker-size") orelse return 7;
        const size = std.math.cast(i32, decimal.strtol(text, 10, 32).value) orelse return 7;
        return if (size > 0) @intCast(size) else 7;
    }
};

/// The loaded attributes for a working tree. Each level holds the cache its
/// lookups run on, so one thread at a time looks up.
pub const Attrs = struct {
    pub const Error = ErrorNamespace.Error;

    gpa: Allocator,
    arena: *std.heap.ArenaAllocator,
    levels: std.ArrayList(Level),
    macros: std.ArrayList(Macro),
    /// Where in `macros` the definition of each name that holds is.
    macros_by_name: std.StringHashMapUnmanaged(usize) = .empty,
    /// How many levels were ever added.
    added: usize = 0,
    case_fold: bool,
    /// The directory `enter` last loaded the levels down to, and whether it
    /// has loaded any.
    entered_dir: std.ArrayList(u8) = .empty,
    entered_any: bool = false,
    /// Every `.gitattributes` came from one tree, `attr.tree`'s: `enter` and
    /// `addDirectory` read no file, `popTo` takes none away, and a tree's
    /// own attributes are not added (`addTreeAttributes`), as git reads none
    /// but that tree's.
    from_tree: bool = false,
    /// Private: what `skipped` gives, in `arena`, each source once.
    skips: std.ArrayList(Skipped) = .empty,

    /// An `[attr]name …` line: a name that expands to a list of
    /// assignments.
    pub const Macro = struct {
        name: []const u8,
        assignments: []const Assignment,
        /// The precedence of the file that defined it: of two definitions
        /// the higher file's holds, and within a file the later line's, as
        /// git's `determine_macros` picks.
        precedence: u32 = global_precedence,
        /// The `number` of the level it was defined in, which it goes with;
        /// `null` for git's own.
        level: ?usize = null,
    };

    /// Empty attributes, plus git's one built-in macro.
    ///
    /// `binary` is `-diff -merge -text`, which git defines itself; a
    /// repository that never writes a `[attr]binary` line still has it.
    pub const InitOptions = struct { case_fold: bool = false };

    pub fn init(gpa: Allocator, options: InitOptions) Allocator.Error!Attrs {
        const arena = try gpa.create(std.heap.ArenaAllocator);
        arena.* = .init(gpa);
        errdefer {
            arena.deinit();
            gpa.destroy(arena);
        }
        var attrs: Attrs = .{
            .gpa = gpa,
            .arena = arena,
            .levels = .empty,
            .macros = .empty,
            .case_fold = options.case_fold,
        };
        const a = arena.allocator();
        try attrs.macros.append(a, .{ .name = "binary", .assignments = &builtin_binary });
        try attrs.macros_by_name.put(gpa, "binary", 0);
        return attrs;
    }

    /// Release everything.
    pub fn deinit(attrs: *Attrs) void {
        for (attrs.levels.items) |level| attrs.release(level);
        attrs.macros_by_name.deinit(attrs.gpa);
        attrs.arena.deinit();
        attrs.gpa.destroy(attrs.arena);
        attrs.entered_dir.deinit(attrs.gpa);
        attrs.* = undefined;
    }

    /// Position before an operation adds transient tree attributes: how many
    /// levels were ever added by then, and how many macros there were.
    pub const Checkpoint = struct { levels: usize, macros: usize };
    pub fn checkpoint(attrs: *const Attrs) Checkpoint {
        return .{ .levels = attrs.added, .macros = attrs.macros.items.len };
    }
    /// Drop every level added since the checkpoint, whatever became of those
    /// from before it.
    pub fn restore(attrs: *Attrs, before: Checkpoint) void {
        var i: usize = 0;
        while (i < attrs.levels.items.len) {
            if (attrs.levels.items[i].number >= before.levels) attrs.drop(i) else i += 1;
        }
    }

    /// Take the level at `at` out, with its macros and all it holds.
    fn drop(attrs: *Attrs, at: usize) void {
        const level = attrs.levels.orderedRemove(at);
        // What `enter` loaded is no longer all there, so the next `enter`
        // starts again.
        if (level.entered) {
            attrs.entered_any = false;
            attrs.entered_dir.clearRetainingCapacity();
        }
        var kept: usize = 0;
        for (attrs.macros.items) |macro| {
            if (macro.level == level.number) continue;
            attrs.macros.items[kept] = macro;
            kept += 1;
        }
        if (kept != attrs.macros.items.len) {
            attrs.macros.shrinkRetainingCapacity(kept);
            attrs.macros_by_name.clearRetainingCapacity();
            for (0..kept) |i| attrs.nameMacro(i);
        }
        attrs.release(level);
    }

    fn release(attrs: *const Attrs, level: Level) void {
        levelMatcher(level).deinit();
        level.storage.promote(attrs.gpa).deinit();
    }

    /// The files that are there and count as absent, for a caller to warn of
    /// as git warns and goes on: each once, the first found first.
    pub fn skipped(attrs: *const Attrs) []const Skipped {
        return attrs.skips.items;
    }

    fn skip(attrs: *Attrs, source: []const u8, reason: Skipped.Reason) Allocator.Error!void {
        for (attrs.skips.items) |*known| {
            if (!std.mem.eql(u8, known.source, source)) continue;
            known.reason = reason;
            return;
        }
        const a = attrs.arena.allocator();
        try attrs.skips.ensureUnusedCapacity(a, 1);
        attrs.skips.appendAssumeCapacity(.{ .source = try a.dupe(u8, source), .reason = reason });
    }

    /// Let the macro at `at` hold for its name, over one defined before it
    /// in a file no higher. `macros_by_name` has room for it.
    fn nameMacro(attrs: *Attrs, at: usize) void {
        const macro = attrs.macros.items[at];
        const held = attrs.macros_by_name.getOrPutAssumeCapacity(macro.name);
        if (held.found_existing and macro.precedence < attrs.macros.items[held.value_ptr.*].precedence) return;
        held.value_ptr.* = at;
    }

    /// Load the `.gitattributes` of every directory from the root of the
    /// working tree down to the one holding `path`, the index's where the
    /// working tree has none (`From.behind`), so that a lookup of
    /// `path` sees every file git would consult. This is for a caller that
    /// is not walking the tree — a checkout goes path by path — and is
    /// cheapest over paths in sorted order: only the directories that
    /// differ from the last call's are read. A directory whose file the
    /// caller loaded itself is not read again. `leave` gives back what this
    /// loaded; until then a file read once is not read again, so a caller
    /// that keeps `attrs` past an operation leaves before the next.
    pub fn enter(attrs: *Attrs, io: Io, from: From, path: []const u8) Self.Error!void {
        if (attrs.from_tree) return;
        const dir = std.Io.Dir.path.dirnamePosix(path) orelse "";
        if (attrs.entered_any and std.mem.eql(u8, attrs.entered_dir.items, dir)) return;
        // How many leading directories this shares with the last one, and
        // how long they are.
        var common: u32 = 0;
        var kept_len: usize = 0;
        if (attrs.entered_any) {
            var a = std.mem.splitScalar(u8, attrs.entered_dir.items, '/');
            var b = std.mem.splitScalar(u8, dir, '/');
            while (true) {
                const x = a.next() orelse break;
                const y = b.next() orelse break;
                if (x.len == 0 or !std.mem.eql(u8, x, y)) break;
                kept_len += x.len + @intFromBool(common != 0);
                common += 1;
            }
            // The root is precedence one and the directory `d` deep is
            // `d + 1`; the shared ones stay.
            attrs.dropEntered(common + 2);
        } else {
            try attrs.enterOne(io, from, "", 0);
        }
        var depth: u32 = common;
        var at: usize = kept_len;
        while (at < dir.len) {
            if (at != 0 and dir[at] == '/') at += 1;
            const end = std.mem.findScalarPos(u8, dir, at, '/') orelse dir.len;
            depth += 1;
            try attrs.enterOne(io, from, dir[0..end], depth);
            at = end;
        }
        attrs.entered_dir.clearRetainingCapacity();
        try attrs.entered_dir.appendSlice(attrs.gpa, dir);
        attrs.entered_any = true;
    }

    /// Give back every level `enter` loaded, leaving what the caller loaded.
    pub fn leave(attrs: *Attrs) void {
        attrs.dropEntered(0);
        attrs.entered_dir.clearRetainingCapacity();
        attrs.entered_any = false;
    }

    /// Tell the attributes a file was just written at `path`. A
    /// `.gitattributes` there changes what `enter` loaded, so the next
    /// `enter` reads the directories again.
    pub fn written(attrs: *Attrs, path: []const u8) void {
        const name = if (std.mem.findScalarLast(u8, path, '/')) |slash| path[slash + 1 ..] else path;
        if (std.mem.eql(u8, name, ".gitattributes")) attrs.leave();
    }

    fn enterOne(attrs: *Attrs, io: Io, from: From, base: []const u8, depth: u32) ErrorNamespace.Error!void {
        for (attrs.levels.items) |level| {
            if (level.precedence == depth + 1 and std.mem.eql(u8, level.base, base)) return;
        }
        const before = attrs.levels.items.len;
        try attrs.loadDirectory(io, from, base, depth);
        if (attrs.levels.items.len > before) attrs.levels.items[before].entered = true;
    }

    fn dropEntered(attrs: *Attrs, precedence: u32) void {
        var i: usize = 0;
        while (i < attrs.levels.items.len) {
            const level = attrs.levels.items[i];
            if (level.entered and level.precedence >= precedence) attrs.drop(i) else i += 1;
        }
    }

    /// Load `info/attributes` from the common directory, at the highest
    /// precedence, and the global file at the lowest. As with every file
    /// here, one this process may not read counts as absent, as git counts
    /// it, and `skipped` lists it.
    pub fn loadGlobal(
        attrs: *Attrs,
        io: Io,
        common_dir: Io.Dir,
        attributes_file: ?[]const u8,
        attributes_dir: ?Io.Dir,
    ) Self.Error!void {
        if (attributes_file) |path| {
            if (attributes_dir) |dir| {
                _ = try attrs.addFileIfPresent(io, dir, path, "", path, global_precedence, .follow);
            }
        }
        _ = try attrs.addFileIfPresent(io, common_dir, "info/attributes", "", "info/attributes", info_precedence, .follow);
    }

    /// Load `<base>/.gitattributes`, if it is there, or the index's
    /// (`From.behind`), for a caller walking
    /// the working tree, which gives it back with `popTo`. What `enter`
    /// loaded for paths asked about before goes (`leave`): it may be older
    /// than the files the walk reads. Nothing is read where every
    /// `.gitattributes` came from one tree (`from_tree`).
    ///
    /// `depth` is how far `base` is below the root of the working tree;
    /// deeper wins, so the precedence rises with it.
    pub fn addDirectory(attrs: *Attrs, io: Io, from: From, base: []const u8, depth: u32) Self.Error!void {
        if (attrs.from_tree) return;
        attrs.leave();
        try attrs.loadDirectory(io, from, base, depth);
    }

    fn loadDirectory(attrs: *Attrs, io: Io, from: From, base: []const u8, depth: u32) ErrorNamespace.Error!void {
        const name = ".gitattributes";
        const joined: ?[]u8 = if (base.len == 0) null else try attrs.gpa.print("{s}/" ++ name, .{base});
        defer if (joined) |path| attrs.gpa.free(path);
        const path = joined orelse name;
        if (try attrs.addFileIfPresent(io, from.wt.get(), path, base, path, depth + 1, .no_follow)) return;
        const behind = from.behind orelse return;
        const copy = (try behind.find(io, path)) orelse return;
        var storage: std.heap.ArenaAllocator = .init(attrs.gpa);
        errdefer storage.deinit();
        const bytes = (try behind.read(storage.allocator(), io, copy)) orelse {
            try attrs.skip(path, error.ObjectNotFound);
            return storage.deinit();
        };
        if (bytes.len >= max_file_size) {
            try attrs.skip(path, error.StreamTooLong);
            return storage.deinit();
        }
        try attrs.addLevel(&storage, bytes, .{ .base = base, .source = path, .precedence = depth + 1, .form = .blob });
    }

    /// git's `ATTR_MAX_FILE_SIZE`: a larger attributes file is passed over,
    /// as git passes it over with a warning.
    pub const max_file_size = 100 * 1024 * 1024;

    /// git's `ATTR_MAX_LINE_LENGTH`: a line this long or longer is passed
    /// over whole, as git passes it over with a warning, rather than read
    /// in part or broken in two.
    pub const max_line_length = 2048;

    /// Whether the file was opened, whatever it says: one that is not
    /// there, cannot be read or is too large was not, as git's
    /// `read_attr_from_file` counts them; a directory was.
    fn addFileIfPresent(
        attrs: *Attrs,
        io: Io,
        dir: Io.Dir,
        path: []const u8,
        base: []const u8,
        source: []const u8,
        precedence: u32,
        links: enum { follow, no_follow },
    ) ErrorNamespace.Error!bool {
        // A `.gitattributes` in the working tree is read only as a file,
        // never through a symbolic link, as git's `READ_ATTR_NOFOLLOW` reads
        // it: a link would have the tree's attributes come from anywhere.
        if (links == .no_follow) {
            const found = (fs.statAt(io, dir, path) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                else => {
                    try attrs.skip(source, err);
                    return false;
                },
            }) orelse return false;
            if (found.kind != .file) return found.kind != .sym_link;
        }
        var storage: std.heap.ArenaAllocator = .init(attrs.gpa);
        errdefer storage.deinit();
        const read = fs.readFileAlloc(storage.allocator(), io, dir, path, max_file_size) catch |err| switch (err) {
            error.StreamTooLong, error.AccessDenied, error.PermissionDenied, error.SymLinkLoop => blk: {
                try attrs.skip(source, err);
                break :blk null;
            },
            else => |e| return e,
        };
        const bytes = read orelse {
            storage.deinit();
            return false;
        };
        try attrs.addLevel(&storage, bytes, .{ .base = base, .source = source, .precedence = precedence });
        return true;
    }

    /// How git reads an attributes text: a file line by line (a UTF-8 BOM
    /// before the first line passed over, each line ending at a NUL in it),
    /// or a blob from the index or a tree as one C string (ending at its
    /// first NUL, no BOM passed over).
    pub const Form = enum { file, blob };

    /// Where a text sits: the directory it applies under (`""` for the
    /// top), what to call it, its precedence, and how git reads it.
    pub const TextOptions = struct {
        base: []const u8,
        source: []const u8,
        precedence: u32,
        form: Form = .file,
    };

    /// Add a level from text already in memory, which must outlive the
    /// level.
    pub fn addText(attrs: *Attrs, text: []const u8, options: TextOptions) Self.Error!void {
        var storage: std.heap.ArenaAllocator = .init(attrs.gpa);
        errdefer storage.deinit();
        try attrs.addLevel(&storage, text, options);
    }

    /// Add the level `text` makes, which holds what is in `storage` from
    /// then on; a text that says nothing makes none, and `storage` goes. On
    /// an error nothing is added and `storage` is still the caller's.
    fn addLevel(attrs: *Attrs, storage: *std.heap.ArenaAllocator, text: []const u8, options: TextOptions) Self.Error!void {
        const precedence = options.precedence;
        const form = options.form;
        const a = storage.allocator();
        // The rules name both for as long as they live.
        const base = try a.dupe(u8, options.base);
        const source = try a.dupe(u8, options.source);
        const number = attrs.added;
        var rules: std.ArrayList(Rule) = .empty;
        var macros: std.ArrayList(Macro) = .empty;
        var builder: sets.Builder = try .init(attrs.gpa);
        defer builder.deinit();
        var line_number: u32 = 0;
        const read = switch (form) {
            .file => text,
            .blob => text[0 .. std.mem.findScalar(u8, text, 0) orelse text.len],
        };
        var lines = std.mem.splitScalar(u8, read, '\n');
        while (lines.next()) |whole_line| {
            line_number += 1;
            var raw_line = whole_line;
            if (form == .file) {
                if (line_number == 1) raw_line = std.mem.cutPrefix(u8, raw_line, "\xef\xbb\xbf") orelse raw_line;
                raw_line = raw_line[0 .. std.mem.findScalar(u8, raw_line, 0) orelse raw_line.len];
            }
            const line = (try parseLine(a, raw_line, base.len == 0)) orelse continue;
            switch (line) {
                .macro => |macro| {
                    try macros.append(a, .{ .name = macro.name, .assignments = macro.assignments, .precedence = precedence, .level = number });
                    continue;
                },
                .rule => {},
            }
            const parsed = line.rule.pattern;
            const assignments = line.rule.assignments;
            if (assignments.len == 0) continue;
            if (!try sets.add(&builder, parsed.glob, parsed.anchored, parsed.dir_only, attrs.case_fold)) continue;
            try rules.append(a, .{
                .text = line.rule.text,
                .glob = parsed.glob,
                .base = base,
                .anchored = parsed.anchored,
                .dir_only = parsed.dir_only,
                .assignments = assignments,
                .source = source,
                .line = line_number,
            });
        }
        if (rules.items.len == 0 and macros.items.len == 0) return storage.deinit();
        const lists = attrs.arena.allocator();
        try attrs.levels.ensureUnusedCapacity(lists, 1);
        try attrs.macros.ensureUnusedCapacity(lists, macros.items.len);
        const names = std.math.cast(u32, attrs.macros.items.len + macros.items.len) orelse return error.OutOfMemory;
        try attrs.macros_by_name.ensureTotalCapacity(attrs.gpa, names);
        const compiled = try sets.Matcher.build(&builder);
        for (macros.items) |macro| {
            attrs.macros.appendAssumeCapacity(macro);
            attrs.nameMacro(attrs.macros.items.len - 1);
        }
        attrs.levels.appendAssumeCapacity(.{
            .base = base,
            .rules = rules.items,
            .compiled = compiled,
            .precedence = precedence,
            .number = number,
            .storage = storage.state,
        });
        attrs.added += 1;
    }

    /// Drop every level whose precedence is at or above `precedence` and
    /// below `info_precedence`, which is what a walk does on its way back
    /// out of a directory. The levels of one tree (`from_tree`) stay: no
    /// walk loaded them.
    pub fn popTo(attrs: *Attrs, precedence: u32) void {
        if (attrs.from_tree) return;
        var i: usize = 0;
        while (i < attrs.levels.items.len) {
            const level = attrs.levels.items[i];
            if (level.precedence >= precedence and level.precedence != info_precedence) attrs.drop(i) else i += 1;
        }
    }

    /// The attributes that apply to `path`.
    ///
    /// The result borrows the allocator passed in, which is usually an arena
    /// the caller resets per path, and nothing of the levels, which may go
    /// before it.
    pub fn lookup(attrs: *const Attrs, a: Allocator, path: []const u8, kind: Kind) Allocator.Error!Attributes {
        var decided = try attrs.decide(a, path, kind);
        defer decided.names.deinit(a);
        errdefer decided.items.deinit(a);
        var size: usize = 0;
        for (decided.items.items) |assignment| {
            size += assignment.name.len;
            if (assignment.state == .value) size += assignment.state.value.len;
        }
        var held: std.ArrayList(u8) = try .initCapacity(a, size);
        for (decided.items.items) |*assignment| {
            const name_at = held.items.len;
            held.appendSliceAssumeCapacity(assignment.name);
            assignment.name = held.items[name_at..];
            if (assignment.state != .value) continue;
            const value_at = held.items.len;
            held.appendSliceAssumeCapacity(assignment.state.value);
            assignment.state = .{ .value = held.items[value_at..] };
        }
        return .{ .items = decided.items.items };
    }

    /// What `assignments`, one line's, come to by themselves, the macros
    /// known here expanded, as `lookup` gives them. Borrows them and the
    /// levels.
    pub fn expand(attrs: *const Attrs, a: Allocator, assignments: []const Assignment) Allocator.Error!Attributes {
        var decided: Decided = .{};
        defer decided.names.deinit(a);
        errdefer decided.items.deinit(a);
        try attrs.fill(a, &decided, assignments);
        return .{ .items = decided.items.items };
    }

    /// What a lookup has decided so far, most significant first; each
    /// attribute is decided once.
    const Decided = struct {
        items: std.ArrayList(Assignment) = .empty,
        /// The names in `items`, once there are more than `few`.
        names: std.StringHashMapUnmanaged(void) = .empty,
        /// How many names were compared one by one.
        compared: usize = 0,

        /// Up to this many are looked through one by one, which costs less
        /// than a table of them.
        const few = 16;

        /// Add `assignment` where nothing decided its attribute already, and
        /// return whether it was added.
        fn add(d: *Decided, a: Allocator, assignment: Assignment) Allocator.Error!bool {
            if (d.items.items.len < few) {
                for (d.items.items) |existing| {
                    d.compared += 1;
                    if (std.mem.eql(u8, existing.name, assignment.name)) return false;
                }
            } else {
                if (d.names.count() == 0) for (d.items.items) |existing| try d.names.put(a, existing.name, {});
                if ((try d.names.getOrPut(a, assignment.name)).found_existing) return false;
            }
            try d.items.append(a, assignment);
            return true;
        }
    };

    fn decide(attrs: *const Attrs, a: Allocator, path: []const u8, kind: Kind) Allocator.Error!Decided {
        var out: Decided = .{};
        errdefer {
            out.items.deinit(a);
            out.names.deinit(a);
        }

        // Highest precedence first, and within a file the last line first:
        // the first assignment found for an attribute is the one that holds,
        // which is how git resolves it.
        var order_buffer: [16]*const Level = undefined;
        const order = if (attrs.levels.items.len <= order_buffer.len)
            order_buffer[0..attrs.levels.items.len]
        else
            try a.alloc(*const Level, attrs.levels.items.len);
        defer if (order.ptr != &order_buffer) a.free(order);
        for (attrs.levels.items, 0..) |*level, i| order[i] = level;
        try sorting.stable(*const Level, a, order, {}, higherPrecedenceFirst);

        for (order) |level| {
            if (level.rules.len == 0) continue;
            const relative = relativeTo(level.base, path) orelse continue;
            var hit_buffer: [16]sweep.Set.Index = undefined;
            var hit_scratch: std.heap.BufferFirstAllocator = .init(std.mem.asBytes(&hit_buffer), a);
            const hit_allocator = hit_scratch.allocator();
            var hits: std.ArrayList(sweep.Set.Index) = .empty;
            defer hits.deinit(hit_allocator);
            try levelMatcher(level.*).all(hit_allocator, relative, kind, &hits);
            var i = hits.items.len;
            while (i > 0) {
                i -= 1;
                try attrs.fill(a, &out, level.rules[hits.items[i].raw()].assignments);
            }
        }
        return out;
    }

    /// git's `fill_one` and `macroexpand_one`: a line's assignments last
    /// first, each only where nothing decided the attribute already, and a
    /// macro just set -- to set, not to a value -- expanded into its own
    /// assignments the same way. An attribute is decided once, so each
    /// macro is expanded at most once per lookup however its definitions
    /// name each other; the expansion keeps its own stack, so a chain of
    /// macros as long as a file can hold runs no recursion off the stack.
    fn fill(attrs: *const Attrs, a: Allocator, out: *Decided, assignments: []const Assignment) Allocator.Error!void {
        var pending: std.ArrayList([]const Assignment) = .empty;
        defer pending.deinit(a);
        var current = assignments;
        while (true) {
            if (current.len == 0) {
                current = pending.pop() orelse break;
                continue;
            }
            const assignment = current[current.len - 1];
            current = current[0 .. current.len - 1];
            if (!try out.add(a, assignment)) continue;
            if (assignment.state != .set) continue;
            if (attrs.macros_by_name.get(assignment.name)) |at| {
                if (current.len != 0) try pending.append(a, current);
                current = attrs.macros.items[at].assignments;
            }
        }
    }

    fn higherPrecedenceFirst(_: void, a: *const Level, b: *const Level) bool {
        return a.precedence > b.precedence;
    }
};

fn levelMatcher(level: Level) *sets.Matcher {
    return @ptrCast(@alignCast(level.compiled)); // a Level's matcher is allocated as a sets.Matcher and never changes type
}

fn relativeTo(base: []const u8, path: []const u8) ?[]const u8 {
    if (base.len == 0) return path;
    if (!std.mem.startsWith(u8, path, base)) return null;
    if (path.len <= base.len or path[base.len] != '/') return null;
    return path[base.len + 1 ..];
}

/// What the pattern of an attributes line matches.
pub const Pattern = struct {
    /// Without a leading or a trailing `/`.
    glob: []const u8,
    anchored: bool,
    dir_only: bool,
};

/// git's `blank` in `attr.c`: a carriage return is as blank as a space.
const blank = " \t\r\n";

/// One line of an attributes file, as git's `parse_attr_line` reads it.
pub const Line = union(enum) {
    rule: struct {
        /// The pattern as the line has it, unquoted.
        text: []const u8,
        pattern: Pattern,
        assignments: []Assignment,
    },
    /// `[attr]name ...`.
    macro: struct { name: []const u8, assignments: []Assignment },

    /// The line `raw` is, without its ending; `null` where it says nothing
    /// or git passes it over. `macro_ok`: a macro may be defined here, at
    /// the top of the tree and in the files outside it. What it returns
    /// borrows `raw` and `a`.
    pub fn parse(a: Allocator, raw: []const u8, macro_ok: bool) Allocator.Error!?Line {
        return parseLine(a, raw, macro_ok);
    }
};

/// git's `parse_attr_line`: `null` for a blank line, a comment, and every
/// line git passes over with a warning -- one `max_line_length` long or
/// longer, a macro where none may be defined, a name no attribute may have
/// (or `builtin_`, git's own), a negative pattern.
fn parseLine(a: Allocator, raw: []const u8, macro_ok: bool) Allocator.Error!?Line {
    if (raw.len >= Attrs.max_line_length) return null;
    const cp = std.mem.trimStart(u8, raw, blank);
    if (cp.len == 0 or cp[0] == '#') return null;
    var name: []const u8 = undefined;
    var states: []const u8 = undefined;
    const quoted = if (cp[0] == '"') try c_quote.unquote(a, cp) else null;
    if (quoted) |q| {
        name = q.name;
        states = cp[q.consumed..];
    } else {
        const len = std.mem.findAny(u8, cp, blank) orelse cp.len;
        name = cp[0..len];
        states = cp[len..];
    }
    const macro_prefix = "[attr]";
    const is_macro = name.len > macro_prefix.len and std.mem.startsWith(u8, name, macro_prefix);
    if (is_macro) {
        if (!macro_ok) return null;
        const rest = std.mem.trimStart(u8, name[macro_prefix.len..], blank);
        name = rest[0 .. std.mem.findAny(u8, rest, blank) orelse rest.len];
        if (!attrNameValid(name)) return null;
    }
    states = std.mem.trimStart(u8, states, blank);
    const assignments = (try parseAssignments(a, states)) orelse return null;
    if (is_macro) return .{ .macro = .{ .name = name, .assignments = assignments } };
    // "Negative patterns are ignored in git attributes".
    if (name.len > 0 and name[0] == '!') return null;
    const pattern = parsePattern(name) orelse return null;
    return .{ .rule = .{ .text = name, .pattern = pattern, .assignments = assignments } };
}

fn parsePattern(name: []const u8) ?Pattern {
    var glob = name;
    var anchored = false;
    var dir_only = false;
    if (glob.len > 0 and glob[glob.len - 1] == '/') {
        dir_only = true;
        glob = glob[0 .. glob.len - 1];
    }
    if (glob.len > 0 and glob[0] == '/') {
        anchored = true;
        glob = glob[1..];
    } else if (std.mem.findScalar(u8, glob, '/') != null) {
        anchored = true;
    }
    if (glob.len == 0) return null;
    return .{ .glob = glob, .anchored = anchored, .dir_only = dir_only };
}

/// git's `parse_attr`, over a line's states: `name`, `-name`, `!name` and
/// `name=value`, a `-` or `!` taking the name before any `=`. `null` when a
/// name is not one an attribute may have, which refuses the whole line.
fn parseAssignments(a: Allocator, text: []const u8) Allocator.Error!?[]Assignment {
    var out: std.ArrayList(Assignment) = .empty;
    var cp = text;
    while (cp.len != 0) {
        const ep = std.mem.findAny(u8, cp, blank) orelse cp.len;
        const word = cp[0..ep];
        const equals = std.mem.findScalar(u8, word, '=');
        const len = equals orelse ep;
        const negated = word[0] == '-' or word[0] == '!';
        const attr_name = if (negated) word[1..len] else word[0..len];
        if (!attrNameValid(attr_name) or std.mem.startsWith(u8, attr_name, "builtin_")) return null;
        try out.append(a, if (word[0] == '-')
            .{ .name = attr_name, .state = .unset }
        else if (word[0] == '!')
            .{ .name = attr_name, .state = .unspecified }
        else if (equals) |eq|
            .{ .name = attr_name, .state = .{ .value = word[eq + 1 ..] } }
        else
            .{ .name = attr_name, .state = .set });
        cp = std.mem.trimStart(u8, cp[ep..], blank);
    }
    return try out.toOwnedSlice(a);
}

/// git's `attr_name_valid`: letters, digits, `-`, `.` and `_`, not empty
/// and not beginning with `-`.
fn attrNameValid(name: []const u8) bool {
    if (name.len == 0 or name[0] == '-') return false;
    for (name) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '.' and c != '_') return false;
    }
    return true;
}

/// The settings from `core` that take part in line-ending conversion.
pub const CoreSettings = struct {
    /// `core.autocrlf`: `false`, `true` or `input`.
    autocrlf: AutoCrlf = .false,
    /// `core.eol`: what a checked-out text file ends its lines with when no
    /// `eol` attribute says.
    eol: Eol = .native,
    /// `core.safecrlf`: whether an irreversible conversion is reported.
    safecrlf: SafeCrlf = .false,
    /// `core.checkRoundtripEncoding`: the `working-tree-encoding`s a file
    /// stored in is converted back from UTF-8 and compared, comma or space
    /// separated. Borrowed from the configuration.
    check_roundtrip_encoding: []const u8 = "SHIFT-JIS",

    /// What `core.autocrlf` may be: carriage returns removed on the way in
    /// and put back on the way out, removed on the way in only, or neither.
    pub const AutoCrlf = enum { false, true, input };
    /// What `core.eol` and the `eol` attribute may be: the line ending a
    /// text file is written with in the working tree.
    pub const Eol = enum { native, lf, crlf };
    /// What `core.safecrlf` may be: what happens when a conversion would not
    /// round-trip.
    pub const SafeCrlf = enum { false, true, warn };

    /// The native line ending, which is CRLF on Windows and LF elsewhere.
    pub const native_is_crlf = builtin.target.os.tag == .windows;
};

/// A setting this release does not implement, named so the caller is refused
/// rather than handed a blob git would not write.
pub const Unsupported = union(enum) {
    /// `working-tree-encoding=<name>` for a character set other than
    /// UTF-8, UTF-16 and UTF-32, which this package does not convert.
    working_tree_encoding: []const u8,
    /// `filter=<name>` where `filter.<name>.required` is true. Running a
    /// filter means running a program, which this package never does.
    required_filter: []const u8,

    /// The name of the setting, for a message.
    pub fn settingName(u: Unsupported) []const u8 {
        return switch (u) {
            .working_tree_encoding => "working-tree-encoding",
            .required_filter => "filter",
        };
    }

    /// The value that was asked for.
    pub fn settingValue(u: Unsupported) []const u8 {
        return switch (u) {
            .working_tree_encoding => |name| name,
            .required_filter => |name| name,
        };
    }
};

/// Whether `attrs` name a setting this release cannot honour.
///
/// `required_filters` is the set of filter names whose `filter.<name>.required`
/// is true; a filter that is not required is not a refusal, because git
/// itself uses the bytes unfiltered when a non-required filter is missing.
pub fn unsupported(a: Attributes, required_filters: []const []const u8) ?Unsupported {
    if (a.value("working-tree-encoding")) |name| {
        if (name.len != 0 and !encoding.isUtf8(name) and encoding.Encoding.fromName(name) == null) {
            return .{ .working_tree_encoding = name };
        }
    }
    if (a.value("filter")) |name| {
        for (required_filters) |required| {
            if (std.mem.eql(u8, required, name)) return .{ .required_filter = name };
        }
    }
    return null;
}

/// git's *diff* binary rule: a NUL in the first 8000 bytes.
///
/// This decides whether a diff prints `Binary files differ`. It is not the
/// rule that decides whether a file is normalised on check-in.
pub fn isBinaryForDiff(bytes: []const u8) bool {
    const window = bytes[0..@min(bytes.len, first_few_bytes)];
    return std.mem.findScalar(u8, window, 0) != null;
}

/// How many bytes the diff rule looks at.
pub const first_few_bytes = 8000;

/// What `gatherStats` counted.
pub const TextStat = struct {
    crlf: usize = 0,
    lonecr: usize = 0,
    lonelf: usize = 0,
    printable: usize = 0,
    nonprintable: usize = 0,
    nul: bool = false,
};

/// Count the things git's check-in rule looks at, over the whole content:
/// unlike the diff rule, this one has no window, and a NUL or a lone
/// carriage return anywhere makes a file binary.
pub fn gatherStats(bytes: []const u8) TextStat {
    var stat: TextStat = .{};
    var i: usize = 0;
    while (i < bytes.len) : (i += 1) {
        const c = bytes[i];
        switch (c) {
            '\r' => {
                if (i + 1 < bytes.len and bytes[i + 1] == '\n') {
                    stat.crlf += 1;
                    i += 1;
                } else {
                    stat.lonecr += 1;
                }
            },
            '\n' => stat.lonelf += 1,
            127 => stat.nonprintable += 1,
            0 => {
                stat.nul = true;
                stat.nonprintable += 1;
            },
            // Backspace, tab, form feed and escape read as text; every
            // other control byte does not. Carriage return and line feed
            // are counted above and take part in neither total.
            8, '\t', 0o14, 0o33 => stat.printable += 1,
            1...7, 11, 14...26, 28...31 => stat.nonprintable += 1,
            else => stat.printable += 1,
        }
    }
    // A ^Z ending the file is the end-of-file mark some editors write, and
    // git does not count it against the file.
    if (bytes.len > 0 and bytes[bytes.len - 1] == 0x1a) stat.nonprintable -= 1;
    return stat;
}

/// git's *check-in* binary rule: a lone carriage return, or a NUL, or more
/// than one non-printable byte per 128 printable ones.
///
/// This is the rule `text=auto` and `core.autocrlf` consult. It is stricter
/// than the diff rule in one direction and looser in another, and using the
/// wrong one writes a blob git would not write.
pub fn isBinaryForCheckIn(bytes: []const u8) bool {
    return statsAreBinary(gatherStats(bytes));
}

fn statsAreBinary(stat: TextStat) bool {
    if (stat.lonecr != 0) return true;
    if (stat.nul) return true;
    if ((stat.printable >> 7) < stat.nonprintable) return true;
    return false;
}

/// What a conversion decided.
pub const Conversion = struct {
    pub const Error = ErrorNamespace.Error;

    /// The converted bytes, or the original slice when nothing changed.
    bytes: []const u8,
    /// Whether `bytes` was allocated and must be freed by the caller.
    owned: bool,
    /// Whether a checkout of what is stored would not give the bytes back:
    /// CRLF endings of which it would write none, or lone LF ones of which
    /// it would leave none, which is what `core.safecrlf` reports. Bytes
    /// stored as they are may be so too: an LF file that a checkout writes
    /// with CRLF.
    irreversible: bool = false,

    /// Release the bytes if they were allocated.
    pub fn deinit(c: Conversion, gpa: Allocator) void {
        if (c.owned) gpa.free(c.bytes);
    }
};

/// What the attributes and `core` settings decide about a path's line
/// endings: git's `crlf_action`, worked out the way `convert_attrs` works
/// it out.
///
/// `text` is read first and the legacy `crlf` attribute only when `text`
/// says nothing, each as `text` is read: set, unset, `input` or `auto`,
/// any other value meaning nothing was said. An `eol` attribute makes a
/// path text, and says which ending it is written with. What is still
/// undecided after that is `core.autocrlf`'s.
pub const CrlfAction = enum {
    /// Left exactly as it is, both ways.
    binary,
    /// Text, stored with LF and written with LF.
    text_input,
    /// Text, stored with LF and written with CRLF.
    text_crlf,
    /// Text if it looks like text, written as `core.eol` and
    /// `core.autocrlf` say.
    auto,
    /// Text if it looks like text, written with LF.
    auto_input,
    /// Text if it looks like text, written with CRLF.
    auto_crlf,

    /// Whether the content decides: a file that looks binary is left alone.
    pub fn isAuto(action: CrlfAction) bool {
        return switch (action) {
            .auto, .auto_input, .auto_crlf => true,
            else => false,
        };
    }

    /// Whether a checkout writes CRLF endings.
    pub fn writesCrlf(action: CrlfAction, core: CoreSettings) bool {
        return switch (action) {
            .binary, .text_input, .auto_input => false,
            .text_crlf, .auto_crlf => true,
            .auto => textEolIsCrlf(core),
        };
    }
};

/// The action for a path with these attributes, under these settings.
pub fn crlfAction(a: Attributes, core: CoreSettings) CrlfAction {
    var said = textSaid(a.get("text"));
    if (said == .nothing) said = textSaid(a.get("crlf"));
    if (said != .binary) {
        const eol = a.value("eol") orelse "";
        const lf = std.mem.eql(u8, eol, "lf");
        const crlf = std.mem.eql(u8, eol, "crlf");
        if (said == .auto and lf) {
            return .auto_input;
        } else if (said == .auto and crlf) {
            return .auto_crlf;
        } else if (lf) {
            return .text_input;
        } else if (crlf) {
            return .text_crlf;
        }
    }
    return switch (said) {
        .binary => .binary,
        .text => if (textEolIsCrlf(core)) .text_crlf else .text_input,
        .input => .text_input,
        .auto => .auto,
        .nothing => switch (core.autocrlf) {
            .false => .binary,
            .true => .auto_crlf,
            .input => .auto_input,
        },
    };
}

/// What one of `text` and `crlf` says.
const TextSaid = enum { nothing, text, binary, input, auto };

fn textSaid(state: ?State) TextSaid {
    return switch (state orelse return .nothing) {
        .set => .text,
        .unset => .binary,
        .unspecified => .nothing,
        .value => |v| if (std.mem.eql(u8, v, "input"))
            .input
        else if (std.mem.eql(u8, v, "auto"))
            .auto
        else
            .nothing,
    };
}

/// Whether a text file with nothing more specific to go by is written with
/// CRLF: `core.autocrlf` first, then `core.eol`, then the platform.
fn textEolIsCrlf(core: CoreSettings) bool {
    return switch (core.autocrlf) {
        .true => true,
        .input => false,
        .false => switch (core.eol) {
            .crlf => true,
            .lf => false,
            .native => CoreSettings.native_is_crlf,
        },
    };
}

/// What check-in knows about the version of a file the index already has.
pub const Stored = struct {
    /// The index's blob for the path is text with CRLF endings, which
    /// `hasCrlfText` says. Where the content decides whether a file is text,
    /// git leaves such a file's endings alone rather than change every line
    /// of it on the next commit.
    has_crlf: bool = false,
};

/// Whether a blob is text with at least one CRLF in it, by the check-in
/// rule: git's `has_crlf_in_index`, asked of the index's version of a path.
pub fn hasCrlfText(blob: []const u8) bool {
    if (std.mem.findScalar(u8, blob, '\r') == null) return false;
    return !isBinaryForCheckIn(blob) and gatherStats(blob).crlf != 0;
}

/// Normalise for storage: CRLF becomes LF where the attributes and the
/// configuration say the file is text.
///
/// This is the call that decides a blob's name. Getting it wrong produces a
/// tree git disagrees with, which is the one thing this package is for.
pub fn toGit(gpa: Allocator, bytes: []const u8, a: Attributes, core: CoreSettings) Allocator.Error!Conversion {
    return toGitStored(gpa, bytes, a, core, .{});
}

/// `toGit`, knowing what the index already holds for the path.
pub fn toGitStored(gpa: Allocator, bytes: []const u8, a: Attributes, core: CoreSettings, stored: Stored) Allocator.Error!Conversion {
    const action = crlfAction(a, core);
    if (action == .binary) return .{ .bytes = bytes, .owned = false };
    if (!action.isAuto() and std.mem.findScalar(u8, bytes, '\r') == null) {
        const irreversible = action.writesCrlf(core) and std.mem.findScalar(u8, bytes, '\n') != null;
        return .{ .bytes = bytes, .owned = false, .irreversible = irreversible };
    }
    const stat = gatherStats(bytes);
    if (action.isAuto() and statsAreBinary(stat)) return .{ .bytes = bytes, .owned = false };
    const converts = stat.crlf != 0 and !(action.isAuto() and stored.has_crlf);
    const irreversible = !survivesRoundTrip(stat, converts, action, core);
    if (!converts) return .{ .bytes = bytes, .owned = false, .irreversible = irreversible };

    var out = try std.ArrayList(u8).initCapacity(gpa, bytes.len);
    errdefer out.deinit(gpa);
    for (bytes, 0..) |c, i| {
        if (c == '\r' and i + 1 < bytes.len and bytes[i + 1] == '\n') continue;
        out.appendAssumeCapacity(c);
    }
    return .{ .bytes = try out.toOwnedSlice(gpa), .owned = true, .irreversible = irreversible };
}

/// git's `check_global_conv_flags_eol`: whether the endings `stat` counted
/// come through being stored, their CRLFs `converts`ed or not, and checked
/// out again. A kind of ending that is in the file and would not be in what
/// comes back does not.
fn survivesRoundTrip(stat: TextStat, converts: bool, action: CrlfAction, core: CoreSettings) bool {
    var back = stat;
    if (converts) {
        back.lonelf += back.crlf;
        back.crlf = 0;
    }
    if (writesEveryLf(back, action, core)) {
        back.crlf += back.lonelf;
        back.lonelf = 0;
    }
    if (stat.crlf != 0 and back.crlf == 0) return false;
    return stat.lonelf == 0 or back.lonelf != 0;
}

/// git's `will_convert_lf_to_crlf`: whether a checkout of a blob with these
/// endings writes its lone LFs as CRLF. Where the content decides, one that
/// already has a carriage return in it is left as it is, CRLF or not: the
/// content deciding means not guessing twice.
fn writesEveryLf(stat: TextStat, action: CrlfAction, core: CoreSettings) bool {
    if (!action.writesCrlf(core) or stat.lonelf == 0) return false;
    if (!action.isAuto()) return true;
    return stat.lonecr == 0 and stat.crlf == 0 and !statsAreBinary(stat);
}

/// Whether `toWorktree` writes the lone LFs of `bytes` as CRLF, `null` where
/// there are none.
pub fn writesLfAsCrlf(bytes: []const u8, a: Attributes, core: CoreSettings) ?bool {
    const stat = gatherStats(bytes);
    return if (stat.lonelf == 0) null else writesEveryLf(stat, crlfAction(a, core), core);
}

/// Convert for the working tree: LF becomes CRLF where the attributes and
/// the configuration ask for it.
pub fn toWorktree(gpa: Allocator, bytes: []const u8, a: Attributes, core: CoreSettings) Allocator.Error!Conversion {
    const action = crlfAction(a, core);
    if (!action.writesCrlf(core)) return .{ .bytes = bytes, .owned = false };
    if (action.isAuto() and !writesEveryLf(gatherStats(bytes), action, core)) return .{ .bytes = bytes, .owned = false };
    if (std.mem.findScalar(u8, bytes, '\n') == null) return .{ .bytes = bytes, .owned = false };

    var out = try std.ArrayList(u8).initCapacity(gpa, bytes.len + bytes.len / 16 + 8);
    errdefer out.deinit(gpa);
    var i: usize = 0;
    while (i < bytes.len) : (i += 1) {
        const c = bytes[i];
        if (c == '\n' and (i == 0 or bytes[i - 1] != '\r')) {
            try out.append(gpa, '\r');
        }
        try out.append(gpa, c);
    }
    return .{ .bytes = try out.toOwnedSlice(gpa), .owned = true };
}

test "a conflict marker is as long as the number its attribute starts with, or seven" {
    for ([_]struct { State, u32 }{
        .{ .{ .value = "10" }, 10 },
        .{ .{ .value = "12px" }, 12 },
        .{ .{ .value = "0" }, 7 },
        .{ .{ .value = "-3" }, 7 },
        .{ .{ .value = "wide" }, 7 },
        .{ .set, 7 },
    }) |case| {
        const applied: Attributes = .{ .items = &.{.{ .name = "conflict-marker-size", .state = case[0] }} };
        try expect.equal(case[1], applied.conflictMarkerSize());
    }
    try expect.equal(@as(u32, 7), (Attributes{ .items = &.{} }).conflictMarkerSize());
}

test "text=auto normalises a text file and leaves a binary one" {
    const gpa = std.testing.allocator;
    var attrs: Attrs = try .init(gpa, .{ .case_fold = false });
    defer attrs.deinit();
    try attrs.addText("* text=auto\n", .{ .base = "", .source = ".gitattributes", .precedence = 1 });

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = try attrs.lookup(arena.allocator(), "a.txt", .file);

    const text = try toGit(gpa, "one\r\ntwo\r\n", a, .{});
    defer text.deinit(gpa);
    try std.testing.expectEqualStrings("one\ntwo\n", text.bytes);
    try std.testing.expect(text.owned);

    // A lone carriage return makes the check-in rule call it binary, so it
    // is stored exactly as it is.
    const binary = try toGit(gpa, "one\rtwo\r\n", a, .{});
    defer binary.deinit(gpa);
    try std.testing.expectEqualStrings("one\rtwo\r\n", binary.bytes);
    try std.testing.expect(!binary.owned);
}

test "a conversion is irreversible where git's core.safecrlf says so" {
    const testgit = @import("../testing/git.zig");
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    try testgit.requireGit(gpa, io);
    var repo = try testgit.Repo.init(gpa, io, &.{});
    defer repo.deinit();
    const names = [_][]const u8{ "every-lf", "every-crlf", "mixed", "lone-cr", "one-line", "empty" };
    const contents = [names.len][]const u8{ "a\nb\n", "a\r\nb\r\n", "a\r\nb\n", "a\rb\r\n", "a", "" };
    for (names, contents) |name, bytes| try repo.writeFile(io, name, bytes);
    for ([_][]const u8{ "", "* text\n", "* text=auto\n", "* text eol=lf\n", "* text eol=crlf\n", "* -text\n" }) |rules| {
        try repo.writeFile(io, ".gitattributes", rules);
        var attrs: Attrs = try .init(gpa, .{});
        defer attrs.deinit();
        try attrs.addText(rules, .{ .base = "", .source = ".gitattributes", .precedence = 1 });
        inline for (.{ "false", "true", "input" }) |autocrlf| {
            // It writes each blob, as an add does, and warns of the file.
            var said = try repo.capture(io, &([_][]const u8{ "-c", "core.autocrlf=" ++ autocrlf, "-c", "core.safecrlf=warn", "hash-object", "-w", "--" } ++ names));
            defer said.deinit(gpa);
            try expect.equal(@as(u8, 0), said.code);
            for (names, contents) |name, bytes| {
                errdefer std.debug.print("{s} under \"{s}\", core.autocrlf={s}\n", .{ name, rules, autocrlf });
                var arena: std.heap.ArenaAllocator = .init(gpa);
                defer arena.deinit();
                const applied = try attrs.lookup(arena.allocator(), name, .file);
                const converted = try toGit(gpa, bytes, applied, .{ .autocrlf = @field(CoreSettings.AutoCrlf, autocrlf) });
                defer converted.deinit(gpa);
                try expect.equal(std.mem.find(u8, said.stderr, name) != null, converted.irreversible);
            }
        }
    }
}

test "the two binary rules disagree, and each is used where it belongs" {
    // A lone carriage return: text to the diff rule, binary to check-in.
    try std.testing.expect(!isBinaryForDiff("a\rb"));
    try std.testing.expect(isBinaryForCheckIn("a\rb"));
    // A NUL: binary to both.
    try std.testing.expect(isBinaryForDiff("a\x00b"));
    try std.testing.expect(isBinaryForCheckIn("a\x00b"));
    // Plain text: neither.
    try std.testing.expect(!isBinaryForDiff("hello\n"));
    try std.testing.expect(!isBinaryForCheckIn("hello\n"));
    // Mostly control bytes with no NUL: text to the diff rule, binary to
    // check-in.
    const noisy = "\x01\x02\x03\x04\x05\x06\x07\x0e\x0f\x10abc";
    try std.testing.expect(!isBinaryForDiff(noisy));
    try std.testing.expect(isBinaryForCheckIn(noisy));
}

test "core.autocrlf without an attribute" {
    const gpa = std.testing.allocator;
    var attrs: Attrs = try .init(gpa, .{ .case_fold = false });
    defer attrs.deinit();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = try attrs.lookup(arena.allocator(), "a.txt", .file);

    const off = try toGit(gpa, "one\r\n", a, .{ .autocrlf = .false });
    defer off.deinit(gpa);
    try std.testing.expectEqualStrings("one\r\n", off.bytes);

    const input = try toGit(gpa, "one\r\n", a, .{ .autocrlf = .input });
    defer input.deinit(gpa);
    try std.testing.expectEqualStrings("one\n", input.bytes);

    const out = try toWorktree(gpa, "one\n", a, .{ .autocrlf = .true });
    defer out.deinit(gpa);
    try std.testing.expectEqualStrings("one\r\n", out.bytes);

    const not_out = try toWorktree(gpa, "one\n", a, .{ .autocrlf = .input });
    defer not_out.deinit(gpa);
    try std.testing.expectEqualStrings("one\n", not_out.bytes);
}

test "-text turns conversion off whatever the configuration says" {
    const gpa = std.testing.allocator;
    var attrs: Attrs = try .init(gpa, .{ .case_fold = false });
    defer attrs.deinit();
    try attrs.addText("*.bin -text\n", .{ .base = "", .source = ".gitattributes", .precedence = 1 });
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = try attrs.lookup(arena.allocator(), "x.bin", .file);
    const kept = try toGit(gpa, "one\r\n", a, .{ .autocrlf = .true });
    defer kept.deinit(gpa);
    try std.testing.expectEqualStrings("one\r\n", kept.bytes);
}

test "the eol attribute beats core.eol" {
    const gpa = std.testing.allocator;
    var attrs: Attrs = try .init(gpa, .{ .case_fold = false });
    defer attrs.deinit();
    try attrs.addText("*.txt text eol=crlf\n*.sh text eol=lf\n", .{ .base = "", .source = ".gitattributes", .precedence = 1 });
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();

    const txt = try attrs.lookup(arena.allocator(), "a.txt", .file);
    const crlf = try toWorktree(gpa, "one\n", txt, .{ .eol = .lf });
    defer crlf.deinit(gpa);
    try std.testing.expectEqualStrings("one\r\n", crlf.bytes);

    const sh = try attrs.lookup(arena.allocator(), "a.sh", .file);
    const lf = try toWorktree(gpa, "one\n", sh, .{ .eol = .crlf });
    defer lf.deinit(gpa);
    try std.testing.expectEqualStrings("one\n", lf.bytes);
}

test "a macro expands, and the built-in binary macro is there" {
    const gpa = std.testing.allocator;
    var attrs: Attrs = try .init(gpa, .{ .case_fold = false });
    defer attrs.deinit();
    try attrs.addText("[attr]mine -text diff=zig\n*.zz mine\n*.png binary\n", .{ .base = "", .source = ".gitattributes", .precedence = 1 });
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();

    const zz = try attrs.lookup(arena.allocator(), "a.zz", .file);
    try expect.equal(State.unset, zz.get("text").?);
    try std.testing.expectEqualStrings("zig", zz.value("diff").?);

    const png = try attrs.lookup(arena.allocator(), "a.png", .file);
    try expect.equal(State.unset, png.get("text").?);
    try expect.equal(State.unset, png.get("diff").?);
}

test "macros naming each other many times over expand once each, where each expansion used to repeat" {
    const gpa = std.testing.allocator;
    var attrs: Attrs = try .init(gpa, .{ .case_fold = false });
    defer attrs.deinit();
    // Nine macros, each naming the next twelve times: expanded again at
    // every mention that is twelve to the eighth expansions per lookup.
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(gpa);
    for (0..8) |i| {
        try text.print(gpa, "[attr]m{d}", .{i});
        for (0..12) |_| try text.print(gpa, " m{d}", .{i + 1});
        try text.append(gpa, '\n');
    }
    try text.appendSlice(gpa, "[attr]m8 leaf\n* m0\n");
    try attrs.addText(text.items, .{ .base = "", .source = ".gitattributes", .precedence = 1 });
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const found = try attrs.lookup(arena.allocator(), "f", .file);
    try std.testing.expect(found.isSet("leaf"));
    try expect.equal(@as(usize, 10), found.items.len);
}

test "deciding an attribute is not a look through all the others, however many a file names" {
    const gpa = std.testing.allocator;
    for ([_]usize{ 1000, 4000 }) |n| {
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(gpa);
        for (0..n) |i| {
            if (i % 100 == 0) try text.appendSlice(gpa, if (i == 0) "*" else "\n*");
            try text.print(gpa, " a{d}=v{d}", .{ i, i });
        }
        // Two are named twice, and decided once, by the last line.
        try text.appendSlice(gpa, "\n* a0=last a1=last\n");
        var attrs: Attrs = try .init(gpa, .{});
        defer attrs.deinit();
        try attrs.addText(text.items, .{ .base = "", .source = ".gitattributes", .precedence = 1 });
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const decided = try attrs.decide(arena.allocator(), "f", .file);
        try expect.equal(n, decided.items.items.len);
        try std.testing.expect(decided.compared <= Attrs.Decided.few * Attrs.Decided.few);
        const found = try attrs.lookup(arena.allocator(), "f", .file);
        try std.testing.expectEqualStrings("last", found.value("a1").?);
        try std.testing.expectEqualStrings("v999", found.value("a999").?);
    }
}

test "a level takes its macros and its storage with it, and a lookup keeps what it found" {
    const testgit = @import("../testing/git.zig");
    const io = std.testing.io;
    const outer = std.testing.allocator;
    try testgit.requireGit(outer, io);
    var repo = try testgit.Repo.init(outer, io, &.{});
    defer repo.deinit();
    try repo.writeFile(io, "sub/.gitattributes", "*.txt bin\n");
    var counting: shakedown_mod.alloc.Counting = .init(outer);
    const gpa = counting.allocator();
    var attrs: Attrs = try .init(gpa, .{});
    defer attrs.deinit();
    var arena: std.heap.ArenaAllocator = .init(outer);
    defer arena.deinit();
    var settled: usize = 0;
    // With the macro, and without the line that defines it.
    for ([_][]const u8{ "[attr]bin -text diff=raw\n*.dat bin\n", "[attr]bin -text diff=raw\n", "*.dat bin\n" }) |root| {
        try repo.writeFile(io, ".gitattributes", root);
        for (0..50) |round| {
            // As a caller going path by path loads them, and as a walk does.
            const walks = round % 2 == 1;
            if (walks) {
                try attrs.addDirectory(io, .{ .wt = .of(repo.dir), .behind = null }, "", 0);
                try attrs.addDirectory(io, .{ .wt = .of(repo.dir), .behind = null }, "sub", 1);
            } else try attrs.enter(io, .{ .wt = .of(repo.dir), .behind = null }, "sub/f");
            _ = arena.reset(.retain_capacity);
            const names = [_][]const u8{ "a.dat", "sub/a.dat", "sub/a.txt" };
            var applied: [names.len]Attributes = undefined;
            for (names, &applied) |name, *found| found.* = try attrs.lookup(arena.allocator(), name, .file);
            if (walks) attrs.popTo(1) else attrs.leave();
            try expect.equal(@as(usize, 1), attrs.macros.items.len);
            try expect.equal(@as(usize, 0), attrs.levels.items.len);
            // The lists have grown to what two directories take by now.
            if (settled == 0 and round == 9) settled = counting.live_bytes;
            if (settled != 0) try std.testing.expect(counting.live_bytes <= settled);
            if (round != 0) continue;
            for (names, applied) |name, found| {
                const theirs = try repo.run(io, &.{ "check-attr", "text", "diff", "--", name });
                defer outer.free(theirs);
                var ours: std.ArrayList(u8) = .empty;
                defer ours.deinit(outer);
                for ([_][]const u8{ "text", "diff" }) |attribute| {
                    const state = found.get(attribute) orelse .unspecified;
                    const said: []const u8 = if (state == .value) state.value else @tagName(state);
                    try ours.print(outer, "{s}: {s}: {s}\n", .{ name, attribute, said });
                }
                try std.testing.expectEqualStrings(theirs, ours.items);
            }
        }
    }
}

test "an attributes file closed to the process counts as absent, and is named once" {
    // A mode that refuses reading is POSIX's, and refuses no one as root.
    if (builtin.target.os.tag == .windows or std.c.getuid() == 0) return error.SkipZigTest;
    const testgit = @import("../testing/git.zig");
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    try testgit.requireGit(gpa, io);
    var repo = try testgit.Repo.init(gpa, io, &.{});
    defer repo.deinit();
    const sources = [_][]const u8{ "own", ".git/info/attributes", ".gitattributes", "sub/.gitattributes" };
    try repo.dir.createDirPath(io, ".git/info");
    for (sources, 0..) |path, i| {
        const text = try gpa.print("*.txt a{d}\n", .{i});
        defer gpa.free(text);
        try repo.writeFile(io, path, text);
    }
    try repo.setConfig(io, "core.attributesFile", "own");
    var common = try repo.gitDir(io);
    defer common.close(io);
    for (sources) |path| {
        errdefer std.debug.print("closed: {s}\n", .{path});
        try repo.dir.setFilePermissions(io, path, @fromBackingInt(@as(std.posix.mode_t, 0)), .{});
        defer repo.dir.setFilePermissions(io, path, .default_file, .{}) catch {};
        // git warns "unable to access '<path>': Permission denied".
        const theirs = try repo.run(io, &.{ "check-attr", "a0", "a1", "a2", "a3", "--", "sub/x.txt" });
        defer gpa.free(theirs);
        var attrs: Attrs = try .init(gpa, .{});
        defer attrs.deinit();
        try attrs.loadGlobal(io, common, "own", repo.dir);
        try attrs.enter(io, .{ .wt = .of(repo.dir), .behind = null }, "sub/x.txt");
        // Read again, as each operation reads them, it is still one file.
        try attrs.addDirectory(io, .{ .wt = .of(repo.dir), .behind = null }, "", 0);
        try attrs.addDirectory(io, .{ .wt = .of(repo.dir), .behind = null }, "sub", 1);
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const found = try attrs.lookup(arena.allocator(), "sub/x.txt", .file);
        var ours: std.ArrayList(u8) = .empty;
        defer ours.deinit(gpa);
        for ([_][]const u8{ "a0", "a1", "a2", "a3" }) |name| {
            try ours.print(gpa, "sub/x.txt: {s}: {s}\n", .{ name, if (found.isSet(name)) "set" else "unspecified" });
        }
        try std.testing.expectEqualStrings(theirs, ours.items);
        try expect.equal(1, attrs.skipped().len);
        try std.testing.expect(std.mem.endsWith(u8, path, attrs.skipped()[0].source));
        try expect.equal(error.AccessDenied, attrs.skipped()[0].reason);
    }
}

test "a checkpoint restored drops what was added after it, though levels from before it are gone" {
    const testgit = @import("../testing/git.zig");
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    try testgit.requireGit(gpa, io);
    var repo = try testgit.Repo.init(gpa, io, &.{});
    defer repo.deinit();
    try repo.writeFile(io, "one/.gitattributes", "* from=one\n");
    try repo.writeFile(io, "two/.gitattributes", "* from=two\n");
    var attrs: Attrs = try .init(gpa, .{});
    defer attrs.deinit();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    try attrs.enter(io, .{ .wt = .of(repo.dir), .behind = null }, "one/f");
    const before = attrs.checkpoint();
    try attrs.addText("[attr]mine from=tree\n* mine\n", .{ .base = "", .source = ".gitattributes", .precedence = 1, .form = .blob });
    try attrs.enter(io, .{ .wt = .of(repo.dir), .behind = null }, "two/f");
    attrs.restore(before);
    try expect.equal(@as(usize, 1), attrs.macros.items.len);
    try std.testing.expect((try attrs.lookup(arena.allocator(), "f", .file)).get("from") == null);
    for ([_][]const u8{ "two", "one" }) |dir| {
        const path = try arena.allocator().print("{s}/f", .{dir});
        try attrs.enter(io, .{ .wt = .of(repo.dir), .behind = null }, path);
        try std.testing.expectEqualStrings(dir, (try attrs.lookup(arena.allocator(), path, .file)).value("from").?);
    }
}

test "a deeper file wins, and info/attributes wins over both" {
    const gpa = std.testing.allocator;
    var attrs: Attrs = try .init(gpa, .{ .case_fold = false });
    defer attrs.deinit();
    try attrs.addText("* text\n", .{ .base = "", .source = ".gitattributes", .precedence = 1 });
    try attrs.addText("* -text\n", .{ .base = "sub", .source = "sub/.gitattributes", .precedence = 2 });
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const deep = try attrs.lookup(arena.allocator(), "sub/a.txt", .file);
    try expect.equal(State.unset, deep.get("text").?);

    try attrs.addText("* text=auto\n", .{ .base = "", .source = "info/attributes", .precedence = info_precedence });
    const highest = try attrs.lookup(arena.allocator(), "sub/a.txt", .file);
    try std.testing.expectEqualStrings("auto", highest.value("text").?);
}

test "an unimplemented setting is named" {
    const gpa = std.testing.allocator;
    var attrs: Attrs = try .init(gpa, .{ .case_fold = false });
    defer attrs.deinit();
    try attrs.addText("*.po working-tree-encoding=SHIFT-JIS\n*.txt working-tree-encoding=UTF-16\n*.lfs filter=lfs\n", .{ .base = "", .source = ".gitattributes", .precedence = 1 });
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();

    const po = try attrs.lookup(arena.allocator(), "a.po", .file);
    const refused = unsupported(po, &.{}).?;
    try std.testing.expectEqualStrings("working-tree-encoding", refused.settingName());
    try std.testing.expectEqualStrings("SHIFT-JIS", refused.settingValue());
    try std.testing.expect(unsupported(try attrs.lookup(arena.allocator(), "a.txt", .file), &.{}) == null);

    const lfs = try attrs.lookup(arena.allocator(), "a.lfs", .file);
    try std.testing.expect(unsupported(lfs, &.{}) == null);
    const required = unsupported(lfs, &.{"lfs"}).?;
    try std.testing.expectEqualStrings("filter", required.settingName());
    try std.testing.expectEqualStrings("lfs", required.settingValue());
}

test "fuzz: any attributes file answers without a crash" {
    try shakedown_mod.check(std.testing.allocator, {}, fuzzAttrs, .{});
}

fn fuzzAttrs(_: void, case: *shakedown_mod.Case) anyerror!void {
    const gpa = std.testing.allocator;
    var text_buf: [1024]u8 = undefined;
    var path_buf: [128]u8 = undefined;
    const text = text_buf[0..shakedown_mod.gen.intRange(case.source, usize, 0, text_buf.len)];
    case.source.bytes(text);
    const path = path_buf[0..shakedown_mod.gen.intRange(case.source, usize, 0, path_buf.len)];
    case.source.bytes(path);
    var attrs: Attrs = try .init(gpa, .{ .case_fold = false });
    defer attrs.deinit();
    try attrs.addText(text, .{ .base = "", .source = "fuzz", .precedence = 1 });
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = try attrs.lookup(arena.allocator(), path, .file);
    _ = unsupported(a, &.{"lfs"});
    const converted = try toGit(gpa, text, a, .{ .autocrlf = .true });
    converted.deinit(gpa);
}

test "quoted attributes decode C escapes once" {
    const gpa = std.testing.allocator;
    var attrs = try Attrs.init(gpa, .{ .case_fold = false });
    defer attrs.deinit();
    try attrs.addText("\"tab\\tname\" diff=tab\n\"quote\\\"name\" diff=quote\n\"octal\\040name\" diff=octal\n", .{ .base = "", .source = ".gitattributes", .precedence = 1 });
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const cases = .{ .{ "tab\tname", "tab" }, .{ "quote\"name", "quote" }, .{ "octal name", "octal" } };
    inline for (cases) |case| {
        const found = try attrs.lookup(arena.allocator(), case[0], .file);
        try std.testing.expectEqualStrings(case[1], found.value("diff") orelse "missing");
    }
}

test "attribute sets survive every allocation failure and keep precedence" {
    var no_resize = shakedown_mod.alloc.NoResize.init(std.testing.allocator);
    try std.testing.checkAllAllocationFailures(no_resize.allocator(), struct {
        fn exercise(gpa: Allocator) !void {
            var attrs = try Attrs.init(gpa, .{ .case_fold = true });
            defer attrs.deinit();
            try attrs.addText("[attr]source text diff=zig\n*.zig source\n*.bin binary\n", .{ .base = "", .source = ".gitattributes", .precedence = 1 });
            try attrs.addText("*.ZIG diff=deep\n", .{ .base = "src", .source = "src/.gitattributes", .precedence = 2 });
            var arena = std.heap.ArenaAllocator.init(gpa);
            defer arena.deinit();
            const found = try attrs.lookup(arena.allocator(), "src/main.Zig", .file);
            try std.testing.expectEqualStrings("deep", found.value("diff").?);
            try std.testing.expect(found.isSet("text"));
            const binary = try attrs.lookup(arena.allocator(), "src/data.BIN", .file);
            try expect.equal(State.unset, binary.get("diff").?);
        }
    }.exercise, .{});
}

test "attribute queries release their scratch on every allocation failure" {
    const gpa = std.testing.allocator;
    var attrs = try Attrs.init(gpa, .{});
    defer attrs.deinit();
    const pattern = &@as([1800]u8, @splat('?'));
    try attrs.addText(pattern ++ " text\n" ++ pattern ++ " diff=long\n", .{ .base = "", .source = ".gitattributes", .precedence = 1 });
    var no_resize = shakedown_mod.alloc.NoResize.init(gpa);
    try std.testing.checkAllAllocationFailures(no_resize.allocator(), struct {
        fn query(a: Allocator, loaded: *const Attrs) !void {
            var arena = std.heap.ArenaAllocator.init(a);
            defer arena.deinit();
            const result = try loaded.lookup(arena.allocator(), &@as([1800]u8, @splat('a')), .file);
            try std.testing.expect(result.isSet("text"));
            try std.testing.expectEqualStrings("long", result.value("diff").?);
        }
    }.query, .{&attrs});
}

test "an attributes file is read as git check-attr reads it, line for line" {
    const testgit = @import("../testing/git.zig");
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    try testgit.requireGit(gpa, io);
    var repo = try testgit.Repo.init(gpa, io, &.{});
    defer repo.deinit();
    const text = "*.a foo\n" ++
        "*.b -foo bar=1\n" ++
        "*.c foo\r\n" ++
        "  *.d   foo\t bar  \n" ++
        "*.e -foo=x\n" ++
        "*.f !foo\n" ++
        "*.g foo bad!name\n" ++
        "*.h builtin_x foo\n" ++
        "!*.i foo\n" ++
        "\"*.j\" foo\n" ++
        "[attr]m foo -bar\n" ++
        "*.k m\n" ++
        "[attr] n foo\n" ++
        "*.l n\n" ++
        "*.m x.y=z -bar\n" ++
        "*.n foo\x00bar\n*.o foo\n";
    try repo.writeFile(io, ".gitattributes", text);
    var attrs: Attrs = try .init(gpa, .{ .case_fold = false });
    defer attrs.deinit();
    try attrs.addText(text, .{ .base = "", .source = ".gitattributes", .precedence = 1 });
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const names = [_][]const u8{ "foo", "bar", "m", "n", "x.y" };
    for ([_][]const u8{ "x.a", "x.b", "x.c", "x.d", "x.e", "x.f", "x.g", "x.h", "x.i", "x.j", "x.k", "x.l", "x.m", "x.n", "x.o" }) |path| {
        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(gpa);
        try argv.append(gpa, "check-attr");
        try argv.appendSlice(gpa, &names);
        try argv.appendSlice(gpa, &.{ "--", path });
        const theirs = try repo.run(io, argv.items);
        defer gpa.free(theirs);
        const found = try attrs.lookup(arena.allocator(), path, .file);
        var ours: std.ArrayList(u8) = .empty;
        defer ours.deinit(gpa);
        for (names) |name| {
            const said: []const u8 = if (found.get(name)) |state| switch (state) {
                .set => "set",
                .unset => "unset",
                .unspecified => "unspecified",
                .value => |v| v,
            } else "unspecified";
            try ours.print(gpa, "{s}: {s}: {s}\n", .{ path, name, said });
        }
        try std.testing.expectEqualStrings(theirs, ours.items);
    }
}
