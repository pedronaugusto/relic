//! Differences: tree against tree, tree against the index, blob against
//! blob, and the unified text git prints.
//!
//! The line diff is parallax's; this is what turns it into the shapes a
//! caller wants — a name-status list, added and removed line counts, and a
//! patch with git's own headers.

const ErrorNamespace = @This();
const Self = @This();

// The modules relic's API puts under this one, as `relic.diff.<name>`.
const rename = @import("rename.zig");
const similarity = @import("similarity.zig");

const std = @import("std");
const expect = @import("shakedown").expect;
const aegis = @import("aegis");
const input = @import("input.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const parallax = @import("parallax");
const words = @import("words.zig");
const ere = @import("../text.zig").ere;
const hash = @import("../hash/hash.zig");
const object = @import("../object/object.zig");
const odb_mod = @import("../odb/odb.zig");
const index_mod = @import("../index/index.zig");
const attributes = @import("../patterns.zig").attributes;
const driver_mod = @import("driver.zig");
const textconv_mod = @import("textconv.zig");
const external_mod = @import("external.zig");
const config_mod = @import("../config/config.zig");
const glob = @import("../text.zig").glob;
const pathspec = @import("../patterns.zig").pathspec;
const whitespace = @import("../text.zig").whitespace;
const paint = @import("paint.zig");
const color_mod = @import("../config/color.zig");
const sorting = @import("../sorting.zig");
const moved = @import("moved.zig");
const binarypatch = @import("binary.zig");
const labels = @import("labels.zig");
const clipped = @import("clipped.zig");
const common_tail = @import("common_tail.zig");
const LineRange = @import("line_range.zig").LineRange;

const Oid = hash.Oid;

/// The colours a patch is written in, as `color.diff.<slot>` sets them.
pub const Colors = paint.Colors;
/// Which lines a coloured patch marks whitespace errors on.
pub const WsErrorHighlight = paint.WsErrorHighlight;
/// How range-diff writes the diff of two patches.
pub const DiffOfPatches = paint.DiffOfPatches;
/// How moved lines are shown in a coloured patch.
pub const ColorMoved = moved.ColorMoved;
/// What whitespace moved lines may differ in.
pub const ColorMovedWs = moved.ColorMovedWs;

/// Which algorithm produces the edit script: parallax's.
pub const Algorithm = parallax.Algorithm;

/// Git's common algorithm grammar, shared by configuration and merge options.
pub const LineDiff = struct {
    algorithm: Algorithm,
    minimal: bool = false,

    pub fn parse(text: []const u8) ?LineDiff {
        if (std.ascii.eqlIgnoreCase(text, "myers") or std.ascii.eqlIgnoreCase(text, "default")) return .{ .algorithm = .myers };
        if (std.ascii.eqlIgnoreCase(text, "minimal")) return .{ .algorithm = .myers, .minimal = true };
        if (std.ascii.eqlIgnoreCase(text, "patience")) return .{ .algorithm = .patience };
        if (std.ascii.eqlIgnoreCase(text, "histogram")) return .{ .algorithm = .histogram };
        return null;
    }
};

/// Git's `MAX_XDIFF_SIZE`: the most of a side its lines are looked for in.
/// A binary side is not held to it.
pub const max_text_bytes: usize = 1023 * 1024 * 1024;

fn checkTextSize(old: []const u8, new: []const u8) TextError!void {
    if (old.len > max_text_bytes or new.len > max_text_bytes) return error.InputTooLarge;
}

/// Errors from diffing two texts.
pub const TextError = Allocator.Error || Io.Cancelable || error{
    /// A side exceeds Git's 1023 MiB limit, or the two hold 2^32 lines or more
    /// between them: more than a line diff numbers.
    InputTooLarge,
    /// An expression of `Options.ignored_lines` took more work on a line
    /// than a search may.
    PatternTooComplex,
};

/// Errors from a diff.
pub const Error = error{
    /// A tree entry pointed at something that is not a tree.
    NotATree,
    /// The trees nest deeper than `Odb.maxTreeDepth`.
    TreeTooDeep,
} || rename.Error || Allocator.Error || odb_mod.Error || object.TreeParseError || pathspec.MatchError;

/// What happened to a path.
pub const Status = enum {
    added,
    modified,
    deleted,
    /// A file became a symlink, a symlink a gitlink, and so on.
    type_changed,
    renamed,
    copied,
    /// The index holds the path's conflict stages and no one version of it:
    /// git's `U`, which only a comparison with the index (`index`) finds.
    unmerged,
};

/// One side of a change.
pub const Entry = struct {
    /// Owned by the `Changes` that produced it.
    path: []const u8,
    mode: object.Mode,
    oid: Oid,
};

/// One path's change.
pub const Change = struct {
    status: Status,
    /// Absent for an addition. For an unmerged path, the tree's side where
    /// it has one.
    old: ?Entry,
    /// Absent for a deletion and for an unmerged path.
    new: ?Entry,
    /// For a rename or a copy, how alike the two sides are, as a percentage.
    similarity: u8 = 0,
    /// For an unmerged path, the path.
    unmerged_path: []const u8 = "",

    /// The path a caller should show: the new one where there is one.
    pub fn path(c: Change) []const u8 {
        if (c.status == .unmerged) return c.unmerged_path;
        if (c.new) |e| return e.path;
        return c.old.?.path;
    }

    /// Whether either side is a directory's own entry, as `TreeOptions.trees`
    /// and `TreeOptions.max_depth` list them: git writes no patch and counts
    /// no lines for one, only its `--raw` and `--summary` lines.
    pub fn isDirectory(c: Change) bool {
        return (c.old != null and c.old.?.mode.isTree()) or (c.new != null and c.new.?.mode.isTree());
    }

    /// git's single letter for the status, for a caller that wants one.
    /// Presentation stays the caller's; this is only the letter.
    pub fn letter(c: Change) u8 {
        return switch (c.status) {
            .added => 'A',
            .modified => 'M',
            .deleted => 'D',
            .type_changed => 'T',
            .renamed => 'R',
            .copied => 'C',
            .unmerged => 'U',
        };
    }
};

/// The result of a tree comparison.
pub const Changes = struct {
    pub const Error = ErrorNamespace.Error;

    gpa: Allocator,
    arena: std.heap.ArenaAllocator.State,
    items: []Change,

    /// Release everything.
    pub fn deinit(c: *Changes) void {
        var arena = c.arena.promote(c.gpa);
        arena.deinit();
        c.* = undefined;
    }

    /// The change for `path`, or `null`.
    pub fn find(c: *const Changes, path: []const u8) ?Change {
        for (c.items) |change| {
            if (std.mem.eql(u8, change.path(), path)) return change;
        }
        return null;
    }
};

/// How rename and copy detection behaves: git's `-M`, `-C` and
/// `--find-copies-harder`, by git's own pairing (`rename.zig`).
///
/// Off by default, which is what `git diff-tree --name-status -r` does
/// without `-M`. It is a heuristic with a threshold and a limit, and
/// turning it on changes what a diff means, so it is the caller's decision.
pub const RenameOptions = struct {
    /// How alike two files must be, as a percentage, before a deletion and
    /// an addition become a rename: `-M<n>%`. git's own default.
    threshold: u8 = 50,
    /// The most sources times destinations scored, squared: git's
    /// `diff.renameLimit`. Exact matches are found whatever this says;
    /// zero is no limit.
    limit: usize = 1000,
    /// `-C`: an addition that matches a file this diff modified becomes a
    /// copy of it.
    detect_copies: bool = false,
    /// `--find-copies-harder`: an unmodified file is a copy source too.
    find_copies_harder: bool = false,
    /// git's `single_follow`: only this path may be the destination of a
    /// rename or a copy, as `git log --follow` asks.
    single_follow: ?[]const u8 = null,
    /// The diff drivers the files take, as git's attributes and
    /// configuration give them: a file one says is binary is scored with
    /// the carriage returns of its line ends, and one it says is text
    /// without. The zero value goes by the bytes.
    drivers: driver_mod.Drivers = .{},
};

/// How a tree comparison behaves.
pub const TreeOptions = struct {
    /// Rename and copy detection, or `null` for none.
    renames: ?RenameOptions = null,
    /// Only paths under this directory, `/`-separated; a trailing `/`, as
    /// git's prefix has, is the same directory.
    prefix: []const u8 = "",
    /// An order file's patterns (`-O`, `diff.orderFile`: `Order`): the
    /// changes come out in the order of the first pattern each path
    /// matches, the rest after them, otherwise as they were.
    order: Order = .{},
    /// `-- <paths>`: only the paths these name, and the subtrees on the
    /// way to them.
    paths: ?*const pathspec.Pathspec = null,
    /// `--max-depth=<n>`: a subtree below this many levels -- from the top,
    /// or from the pathspec item it lies in -- is listed as one change, its
    /// mode a tree's, and not entered. `null` enters every subtree. Never
    /// with a wildcard in `paths`, which git refuses.
    max_depth: ?u32 = null,
    /// `-t`: a subtree entered is listed too, ahead of what changed in it.
    trees: bool = false,
};

/// An order file, as git's `diffcore_order` reads and applies it: one
/// pattern a line, blank lines and lines beginning `#` passed over, the
/// rest kept whole. A path takes the first pattern that matches it or one
/// of its leading directories, as `wildmatch` with no flags matches (`*`
/// crosses `/`); a path matching none comes after all of them.
pub const Order = struct {
    patterns: []const []const u8 = &.{},

    /// The patterns of an order file's `text`, borrowing it; the list is
    /// `arena`'s.
    pub fn parse(arena: Allocator, text: []const u8) Allocator.Error!Order {
        var patterns: std.ArrayList([]const u8) = .empty;
        var at: usize = 0;
        while (at < text.len) {
            const end = std.mem.findScalarPos(u8, text, at, '\n') orelse text.len;
            const line = text[at..end];
            if (line.len != 0 and line[0] != '#') try patterns.append(arena, line);
            at = end + 1;
        }
        return .{ .patterns = patterns.items };
    }

    /// Which pattern `path` takes: its index, or the count for none.
    pub fn rank(o: Order, gpa: Allocator, path: []const u8) Allocator.Error!usize {
        for (o.patterns, 0..) |pattern, i| {
            var subject = path;
            while (subject.len != 0) {
                if (try glob.matches(gpa, pattern, subject, .{ .pathname = false })) return i;
                subject = subject[0 .. std.mem.findScalarLast(u8, subject, '/') orelse break];
            }
        }
        return o.patterns.len;
    }

    /// `changes` in the order's order, stable, as git's sort keeps equal
    /// ranks in their order.
    fn apply(o: Order, arena: Allocator, changes: []Change) Allocator.Error!void {
        if (o.patterns.len == 0 or changes.len < 2) return;
        const Ranked = struct { rank: usize, change: Change };
        const ranked = try arena.alloc(Ranked, changes.len);
        for (changes, ranked) |c, *r| r.* = .{ .rank = try o.rank(arena, c.path()), .change = c };
        try sorting.stable(Ranked, arena, ranked, {}, struct {
            fn less(_: void, a: Ranked, b: Ranked) bool {
                return a.rank < b.rank;
            }
        }.less);
        for (changes, ranked) |*c, r| c.* = r.change;
    }

    /// Errors from `configured`.
    pub const ConfiguredError = config_mod.PathSettingError || error{
        /// The order file named cannot be read, which git dies on.
        OrderFileUnreadable,
    };

    /// The order file `diff.orderFile` names, a path setting found from
    /// `base` (`Config.getPath`), read whole; none when it is not set.
    /// Everything is `arena`'s.
    pub fn configured(arena: Allocator, io: Io, base: Io.Dir, config: *const config_mod.Config) ConfiguredError!Order {
        const path = (try config.getPath(arena, io, base, "diff.orderfile")) orelse return .{};
        const text = input.file(io, base, path, arena, .order_file) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Canceled => return error.Canceled,
            else => return error.OrderFileUnreadable,
        };
        return parse(arena, text);
    }
};

const Flat = std.array_hash_map.String(Entry);

/// Compare two trees, path by path.
///
/// Either side may be `null`, which compares against the empty tree — what
/// the first commit's diff is.
pub const TreeInputs = struct { old: ?Oid = null, new: ?Oid = null };
pub fn tree(gpa: Allocator, io: Io, db: *odb_mod.Odb, inputs: TreeInputs, options: TreeOptions) Self.Error!Changes {
    const old = inputs.old;
    const new = inputs.new;

    var arena_instance: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena_instance.deinit();
    const arena = arena_instance.allocator();

    // git's `diff_setup_done` refuses the two together; its walk asserts it.
    if (options.max_depth != null) if (options.paths) |paths| aegis.assert.invariant(!paths.hasWildcard(), "a depth limit is never given with wildcard paths: git's diff_setup_done refuses the two together");
    var changes: std.ArrayList(Change) = .empty;
    const scope: Scope = .{ .prefix = options.prefix, .paths = options.paths };
    var walk: Walk = .{ .arena = arena, .io = io, .db = db, .scope = scope, .out = &changes, .max_depth = options.max_depth, .list_trees = options.trees };
    try walk.trees(old, new, "", 0);

    // `--find-copies-harder` offers every file of the old tree the diff is
    // over as a source.
    var old_files: TreeFiles = .{ .arena = arena, .io = io, .db = db, .scope = scope };
    const harder = if (options.renames) |r| r.detect_copies and r.find_copies_harder else false;
    if (harder) if (old) |oid| try old_files.add(oid, "", null, 0);

    try sorting.stable(Change, gpa, changes.items, {}, lessThanChange);

    if (options.renames) |rename_options| {
        try detectRenames(arena, io, db, &changes, &old_files.files, rename_options, null);
        try sorting.stable(Change, gpa, changes.items, {}, lessThanChange);
    }
    try options.order.apply(arena, changes.items);

    return .{ .gpa = gpa, .arena = arena_instance.state, .items = changes.items };
}

/// What `index` compares: a tree, the empty one for `null`, against an
/// index.
pub const IndexInputs = struct { tree: ?Oid = null, index: *const index_mod.Index };

/// How a comparison with the index behaves. git refuses `--max-depth` and
/// lists no subtrees for it, so neither is here.
pub const IndexOptions = struct {
    /// Rename and copy detection, or `null` for none.
    renames: ?RenameOptions = null,
    /// Only paths under this directory, as `TreeOptions.prefix`.
    prefix: []const u8 = "",
    /// An order file's patterns, as `TreeOptions.order`.
    order: Order = .{},
    /// `-- <paths>`: only the paths these name.
    paths: ?*const pathspec.Pathspec = null,
    /// git's `ita_invisible_in_index`, which `git diff --cached` sets and
    /// `git diff-index --cached` leaves off: an intent to add is not in
    /// the index, so its path is no change, or the tree's file deleted.
    /// Without it the entry is the empty file it records.
    hide_intent_to_add: bool = false,
};

/// Compare a tree with an index, path by path, as git's `diff-index
/// --cached` and `git diff --cached` do (`do_oneway_diff`): each merged
/// entry against the tree's file at its path, a sparse directory as the
/// files of its tree, and a path with conflict stages one `unmerged`
/// change, with the tree's side where it has one. Renames, the prefix,
/// the pathspec and the order as `tree` has them.
///
/// A directory the index's cache tree names by the tree's own object is
/// taken as unchanged and not read, as git takes it, so the cost follows
/// what is staged. The index's own methods tell its cache tree of what they
/// change; an entry changed in place is told to it by whoever changed it
/// (`CacheTree.invalidate`), as writing the index asks too.
pub fn index(gpa: Allocator, io: Io, db: *odb_mod.Odb, inputs: IndexInputs, options: IndexOptions) Self.Error!Changes {
    var arena_instance: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena_instance.deinit();
    const arena = arena_instance.allocator();

    const scope: Scope = .{ .prefix = options.prefix, .paths = options.paths };
    // Every unchanged file is a copy's source under `--find-copies-harder`,
    // for which git reads the whole tree too.
    const harder = if (options.renames) |r| r.detect_copies and r.find_copies_harder else false;
    var old_files: TreeFiles = .{ .arena = arena, .io = io, .db = db, .scope = scope, .beside = if (harder) null else inputs.index };
    if (inputs.tree) |oid| {
        const root = if (inputs.index.cache_tree) |*t| &t.root else null;
        if (!try old_files.unchanged(oid, "", root)) try old_files.add(oid, "", root, 0);
    }
    const staged = try stagedSide(&old_files, inputs.index, options.hide_intent_to_add);

    var changes: std.ArrayList(Change) = .empty;
    const old = old_files.files.values();
    var i: usize = 0;
    var j: usize = 0;
    while (i < old.len or j < staged.len) {
        const order: std.math.Order = if (i == old.len) .gt else if (j == staged.len) .lt else std.mem.order(u8, old[i].path, staged[j].path());
        const tree_side: ?Entry = if (order != .gt) old[i] else null;
        const index_side: ?Staged = if (order != .lt) staged[j] else null;
        if (order != .gt) i += 1;
        if (order != .lt) j += 1;
        const path = if (tree_side) |e| e.path else index_side.?.path();
        if (!try scope.wants(io, path, if (index_side) |s| s.mode() else tree_side.?.mode)) continue;
        var change = oneWay(tree_side, index_side) orelse continue;
        // The index's own path is borrowed from it, which may go first.
        if (index_side != null) {
            const kept = if (tree_side) |e| e.path else try arena.dupe(u8, path);
            if (change.new) |*e| e.path = kept else change.unmerged_path = kept;
        }
        try changes.append(arena, change);
    }

    try sorting.stable(Change, gpa, changes.items, {}, lessThanChange);
    if (options.renames) |rename_options| {
        try detectRenames(arena, io, db, &changes, if (harder) &old_files.files else &Flat.empty, rename_options, null);
        try sorting.stable(Change, gpa, changes.items, {}, lessThanChange);
    }
    try options.order.apply(arena, changes.items);

    return .{ .gpa = gpa, .arena = arena_instance.state, .items = changes.items };
}

/// One path of the index as a comparison with a tree takes it, the path
/// the index's own.
const Staged = union(enum) {
    entry: Entry,
    /// The path holds conflict stages.
    unmerged: struct { path: []const u8, mode: object.Mode },

    fn path(s: Staged) []const u8 {
        return switch (s) {
            .entry => |e| e.path,
            .unmerged => |u| u.path,
        };
    }

    fn mode(s: Staged) object.Mode {
        return switch (s) {
            .entry => |e| e.mode,
            .unmerged => |u| u.mode,
        };
    }
};

/// The index's paths in its order, which is the order of a flattened
/// tree's: an entry each, the files of a sparse directory's tree that
/// the comparison is over in its place, one item for a path's conflict
/// stages, and an intent to add left out when `hide_intent_to_add` asks.
/// The directories `old` passed over as unchanged are passed over here.
fn stagedSide(old: *const TreeFiles, ix: *const index_mod.Index, hide_intent_to_add: bool) Error![]Staged {
    const arena = old.arena;
    var out: std.ArrayList(Staged) = .empty;
    const entries = ix.entries.items;
    var same = old.same.items;
    var k: usize = 0;
    while (k < entries.len) : (k += 1) {
        if (same.len != 0 and same[0].start == k) {
            k = same[0].end - 1;
            same = same[1..];
            continue;
        }
        const e = entries[k];
        if (e.stage != 0) {
            try out.append(arena, .{ .unmerged = .{ .path = e.path, .mode = e.mode } });
            while (k + 1 < entries.len and std.mem.eql(u8, entries[k + 1].path, e.path)) k += 1;
            continue;
        }
        if (e.intent_to_add and hide_intent_to_add) continue;
        if (e.isSparseDirectory()) {
            const dir = e.path[0 .. e.path.len - 1];
            if (!try old.scope.wants(old.io, dir, .tree)) continue;
            var sparse: TreeFiles = .{ .arena = arena, .io = old.io, .db = old.db, .scope = old.scope };
            try sparse.add(e.oid, dir, null, 0);
            for (sparse.files.values()) |f| try out.append(arena, .{ .entry = f });
            continue;
        }
        try out.append(arena, .{ .entry = .{ .path = e.path, .mode = e.mode, .oid = e.oid } });
    }
    return out.items;
}

/// git's `do_oneway_diff` with `--cached`, for one path the tree, the
/// index or both hold: `null` where the two are the same.
fn oneWay(tree_side: ?Entry, index_side: ?Staged) ?Change {
    const staged = index_side orelse return .{ .status = .deleted, .old = tree_side, .new = null };
    const new = switch (staged) {
        .unmerged => |u| return .{ .status = .unmerged, .old = tree_side, .new = null, .unmerged_path = u.path },
        .entry => |e| e,
    };
    const old = tree_side orelse return .{ .status = .added, .old = null, .new = new };
    if (old.oid.eql(new.oid) and old.mode == new.mode) return null;
    return .{ .status = if (typeChanged(old.mode, new.mode)) .type_changed else .modified, .old = old, .new = new };
}

/// The paths a comparison is over.
const Scope = struct {
    prefix: []const u8 = "",
    paths: ?*const pathspec.Pathspec = null,

    /// Whether the prefix and the pathspec keep the entry at `path`: a file
    /// they name, or a subtree that lies inside them or holds what they
    /// name. A gitlink is named as a directory is, by `dir/` too.
    fn wants(s: Scope, io: Io, path: []const u8, mode: object.Mode) pathspec.MatchError!bool {
        const in_prefix = underPrefix(path, s.prefix) or
            (mode.isTree() and std.mem.startsWith(u8, s.prefix, path) and s.prefix[path.len] == '/');
        if (!in_prefix) return false;
        const paths = s.paths orelse return true;
        if (mode.isTree()) return paths.matchesDir(path) or paths.couldMatchUnder(path);
        return paths.matchesEntry(io, path, mode == .gitlink);
    }
};

/// Two trees walked side by side, as git's tree diff walks them: a subtree
/// both sides hold under the same name is passed over without being read,
/// so the cost is the part of the trees that differs and not their size.
const Walk = struct {
    arena: Allocator,
    io: Io,
    db: *odb_mod.Odb,
    scope: Scope,
    out: *std.ArrayList(Change),
    max_depth: ?u32 = null,
    list_trees: bool = false,

    fn trees(w: *Walk, old: ?Oid, new: ?Oid, base: []const u8, depth: u32) Error!void {
        if (depth > w.db.maxTreeDepth()) return error.TreeTooDeep;
        if (old != null and new != null and old.?.eql(new.?)) return;
        const old_bytes = if (old) |oid| try w.readTree(oid) else null;
        defer if (old_bytes) |b| w.db.allocator().free(b);
        const new_bytes = if (new) |oid| try w.readTree(oid) else null;
        defer if (new_bytes) |b| w.db.allocator().free(b);
        const kind = w.db.objectFormat();
        var old_it = object.Tree.parse(kind, old_bytes orelse "").iterate();
        var new_it = object.Tree.parse(kind, new_bytes orelse "").iterate();
        var a = try old_it.next();
        var b = try new_it.next();
        while (a != null or b != null) {
            const order: std.math.Order = if (a == null) .gt else if (b == null) .lt else treeOrder(a.?, b.?);
            switch (order) {
                .lt => {
                    try w.oneSide(a.?, base, .deleted, depth);
                    a = try old_it.next();
                },
                .gt => {
                    try w.oneSide(b.?, base, .added, depth);
                    b = try new_it.next();
                },
                .eq => {
                    try w.bothSides(a.?, b.?, base, depth);
                    a = try old_it.next();
                    b = try new_it.next();
                },
            }
        }
    }

    fn readTree(w: *Walk, oid: Oid) Error![]u8 {
        const found = try w.db.read(w.io, oid);
        if (found.type != .tree) {
            w.db.allocator().free(found.bytes);
            return error.NotATree;
        }
        return found.bytes;
    }

    /// An entry on one side only: a file added or deleted, or every file
    /// of a subtree.
    fn oneSide(w: *Walk, e: object.Tree.Entry, base: []const u8, status: Status, depth: u32) Error!void {
        const path = try w.pathOf(e, base);
        if (!try w.scope.wants(w.io, path, e.mode)) return;
        const entry: Entry = .{ .path = path, .mode = e.mode, .oid = e.oid };
        if (e.mode.isTree() and w.enters(path)) {
            if (w.list_trees) try w.out.append(w.arena, if (status == .deleted)
                .{ .status = .deleted, .old = entry, .new = null }
            else
                .{ .status = .added, .old = null, .new = entry });
            return if (status == .deleted) w.trees(e.oid, null, path, depth + 1) else w.trees(null, e.oid, path, depth + 1);
        }
        try w.out.append(w.arena, if (status == .deleted)
            .{ .status = .deleted, .old = entry, .new = null }
        else
            .{ .status = .added, .old = null, .new = entry });
    }

    /// One name on both sides, both subtrees or neither.
    fn bothSides(w: *Walk, a: object.Tree.Entry, b: object.Tree.Entry, base: []const u8, depth: u32) Error!void {
        if (a.oid.eql(b.oid) and a.mode == b.mode) return;
        const path = try w.pathOf(a, base);
        const old_wanted = try w.scope.wants(w.io, path, a.mode);
        const new_wanted = if (b.mode == a.mode) old_wanted else try w.scope.wants(w.io, path, b.mode);
        if (!old_wanted and !new_wanted) return;
        // `dir/` names a gitlink `dir` and no file of that name, so where
        // one became the other a side is there and the other is not.
        if (!new_wanted) return w.oneSide(a, base, .deleted, depth);
        if (!old_wanted) return w.oneSide(b, base, .added, depth);
        const entered = a.mode.isTree() and w.enters(path);
        if (entered and !w.list_trees) return w.trees(a.oid, b.oid, path, depth + 1);
        const status: Status = if (a.mode.isBlob() != b.mode.isBlob() or
            (a.mode == .symlink) != (b.mode == .symlink) or
            (a.mode == .gitlink) != (b.mode == .gitlink))
            .type_changed
        else
            .modified;
        try w.out.append(w.arena, .{
            .status = status,
            .old = .{ .path = path, .mode = a.mode, .oid = a.oid },
            .new = .{ .path = path, .mode = b.mode, .oid = b.oid },
        });
        if (entered) return w.trees(a.oid, b.oid, path, depth + 1);
    }

    /// git's `should_recurse`: whether the subtree at `path` is entered,
    /// or listed as one change.
    fn enters(w: *const Walk, path: []const u8) bool {
        const max = w.max_depth orelse return true;
        if (w.scope.paths) |paths| return paths.entersAt(path, max);
        return pathspec.entersTop(path, max);
    }

    fn pathOf(w: *Walk, e: object.Tree.Entry, base: []const u8) Allocator.Error![]const u8 {
        return if (base.len == 0) w.arena.dupe(u8, e.name) else w.arena.print("{s}/{s}", .{ base, e.name });
    }
};

/// git's order of tree entries: by name, a subtree's with `/` after it.
fn treeOrder(a: object.Tree.Entry, b: object.Tree.Entry) std.math.Order {
    const len = @min(a.name.len, b.name.len);
    switch (std.mem.order(u8, a.name[0..len], b.name[0..len])) {
        .eq => {},
        else => |o| return o,
    }
    const ca: u8 = if (a.name.len > len) a.name[len] else if (a.mode.isTree()) '/' else 0;
    const cb: u8 = if (b.name.len > len) b.name[len] else if (b.mode.isTree()) '/' else 0;
    return std.math.order(ca, cb);
}

fn underPrefix(path: []const u8, prefix: []const u8) bool {
    if (prefix.len == 0) return true;
    if (prefix[prefix.len - 1] == '/') return std.mem.startsWith(u8, path, prefix);
    if (!std.mem.startsWith(u8, path, prefix)) return false;
    return path.len == prefix.len or path[prefix.len] == '/';
}

/// By path, in git's tree order: a subtree's path with `/` after it, so
/// it comes where its contents do.
fn lessThanChange(_: void, a: Change, b: Change) bool {
    const pa = a.path();
    const pb = b.path();
    const la = pa.len + @intFromBool(isTreeChange(a));
    const lb = pb.len + @intFromBool(isTreeChange(b));
    for (0..@min(la, lb)) |i| {
        const ca: u8 = if (i < pa.len) pa[i] else '/';
        const cb: u8 = if (i < pb.len) pb[i] else '/';
        if (ca != cb) return ca < cb;
    }
    return la < lb;
}

fn isTreeChange(c: Change) bool {
    const e = c.new orelse c.old orelse return false;
    return e.mode.isTree();
}

/// The files of a tree that `scope` keeps, in the tree's order; a subtree
/// that holds none, or that the index `beside` holds unchanged, is not
/// read.
const TreeFiles = struct {
    arena: Allocator,
    io: Io,
    db: *odb_mod.Odb,
    scope: Scope,
    beside: ?*const index_mod.Index = null,
    files: Flat = .empty,
    /// The entries of `beside` under the directories passed over as
    /// unchanged, in its order.
    same: std.ArrayList(Span) = .empty,

    const Span = struct { start: usize, end: usize };

    /// Add the files of `tree_oid`, which stands at `base` and which `node`
    /// of the cache tree stands for.
    fn add(t: *TreeFiles, tree_oid: Oid, base: []const u8, node: ?*const index_mod.CacheTreeNode, depth: u32) Error!void {
        if (depth > t.db.maxTreeDepth()) return error.TreeTooDeep;
        const found = try t.db.read(t.io, tree_oid);
        defer t.db.allocator().free(found.bytes);
        if (found.type != .tree) return error.NotATree;
        const parsed: object.Tree = .parse(t.db.objectFormat(), found.bytes);
        var it = parsed.iterate();
        while (try it.next()) |entry| {
            const path = if (base.len == 0)
                try t.arena.dupe(u8, entry.name)
            else
                try t.arena.print("{s}/{s}", .{ base, entry.name });
            if (!try t.scope.wants(t.io, path, entry.mode)) continue;
            if (entry.mode == .tree) {
                const sub = if (node) |n| n.child(entry.name) else null;
                if (!try t.unchanged(entry.oid, path, sub)) try t.add(entry.oid, path, sub, depth + 1);
                continue;
            }
            try t.files.put(t.arena, path, .{ .path = path, .mode = entry.mode, .oid = entry.oid });
        }
    }

    /// Whether `beside` holds the directory `dir` as the tree `oid` itself,
    /// by its cache tree's `node` or as a sparse directory; its entries
    /// there are then noted in `same`. A node that does not cover just the
    /// merged entries under `dir` is not believed.
    fn unchanged(t: *TreeFiles, oid: Oid, dir: []const u8, node: ?*const index_mod.CacheTreeNode) Allocator.Error!bool {
        const ix = t.beside orelse return false;
        const entries = ix.entries.items;
        const named = if (node) |n| n.isValid() and n.oid.?.eql(oid) else false;
        if (!named and !ix.sparse) return false;
        const start = if (dir.len == 0) 0 else std.sort.lowerBound(index_mod.Entry, entries, dir, beforeEntry);
        if (start == entries.len) return false;
        const first = entries[start];
        const count: usize = if (named)
            std.math.cast(usize, node.?.entry_count) orelse return false
        else if (first.isSparseDirectory() and first.path.len == dir.len + 1 and isUnder(first.path, dir) and first.oid.eql(oid))
            1
        else
            return false;
        if (count == 0 or count > entries.len - start) return false;
        const end = start + count;
        for (entries[start..end]) |e| if (!isUnder(e.path, dir) or e.stage != 0 or e.intent_to_add) return false;
        if (end < entries.len and isUnder(entries[end].path, dir)) return false;
        try t.same.append(t.arena, .{ .start = start, .end = end });
        return true;
    }

    /// Where `dir/` stands to an entry's path in the index's order.
    fn beforeEntry(dir: []const u8, e: index_mod.Entry) std.math.Order {
        const shared = @min(dir.len, e.path.len);
        const order = std.mem.order(u8, dir[0..shared], e.path[0..shared]);
        if (order != .eq) return order;
        if (e.path.len == shared) return .gt;
        const next = std.math.order('/', e.path[shared]);
        return if (next == .eq and e.path.len > shared + 1) .lt else next;
    }

    /// Whether `path` is under the directory `dir`, the top for `""`.
    fn isUnder(path: []const u8, dir: []const u8) bool {
        return dir.len == 0 or (path.len > dir.len and path[dir.len] == '/' and std.mem.startsWith(u8, path, dir));
    }
};

/// Pair the deletions and additions among `changes` as `tree` pairs them,
/// git's `diffcore_rename`, writing the list back as git writes its queue:
/// a rename or copy where its destination stood, a deletion whose file
/// went somewhere gone. For changes made elsewhere than between two trees,
/// such as a status's, staged or in the working tree; their paths and
/// everything allocated are `arena`'s.
pub fn findRenames(arena: Allocator, io: Io, blobs: RenameBlobs, changes: *std.ArrayList(Change), options: RenameOptions) Self.Error!void {
    try sorting.stable(Change, arena, changes.items, {}, lessThanChange);
    try detectRenames(arena, io, blobs.db, changes, &Flat.empty, options, blobs.contents);
    try sorting.stable(Change, arena, changes.items, {}, lessThanChange);
}

fn detectRenames(
    arena: Allocator,
    io: Io,
    db: *odb_mod.Odb,
    changes: *std.ArrayList(Change),
    old_entries: *const Flat,
    options: RenameOptions,
    contents: ?*const std.AutoHashMapUnmanaged(Oid, []const u8),
) Error!void {
    // git's queue: every change in path order, and with
    // `--find-copies-harder` every unchanged file as well.
    var queue: std.ArrayList(*rename.Pair) = .empty;
    var unchanged: std.ArrayList(Change) = .empty;
    if (options.detect_copies and options.find_copies_harder) {
        var changed: std.StringHashMapUnmanaged(void) = .empty;
        for (changes.items) |c| {
            if (c.old) |o| try changed.put(arena, o.path, {});
        }
        for (old_entries.values()) |entry| {
            if (changed.contains(entry.path)) continue;
            try unchanged.append(arena, .{ .status = .modified, .old = entry, .new = entry });
        }
    }
    var all: std.ArrayList(Change) = .empty;
    try all.appendSlice(arena, changes.items);
    try all.appendSlice(arena, unchanged.items);
    try sorting.stable(Change, arena, all.items, {}, lessThanChange);
    for (all.items) |c| {
        const one = try arena.create(rename.Spec);
        const two = try arena.create(rename.Spec);
        one.* = specOf(c.old, c.path(), db.objectFormat());
        two.* = specOf(c.new, if (c.old) |o| o.path else c.path(), db.objectFormat());
        const pair = try arena.create(rename.Pair);
        pair.* = .{ .one = one, .two = two, .unmerged = c.status == .unmerged };
        try queue.append(arena, pair);
    }
    const minimum: u32 = @as(u32, options.threshold) * similarity.max_score / 100;
    _ = try rename.detect(arena, io, db, &queue, .{
        .copies = options.detect_copies,
        .single_follow = options.single_follow,
        .minimum_score = if (minimum == 0) 1 else minimum,
        .rename_limit = std.math.cast(i64, options.limit) orelse std.math.maxInt(i64),
        .rename_empty = true,
        .contents = contents,
        .drivers = options.drivers,
    });

    // `diff_resolve_rename_copy`: of the destinations sharing a source, all
    // but the last are copies, and all are when the source is still there.
    changes.clearRetainingCapacity();
    for (queue.items) |p| {
        const old: ?Entry = entryOf(p.one);
        const new: ?Entry = entryOf(p.two);
        if (p.unmerged) {
            try changes.append(arena, .{ .status = .unmerged, .old = old, .new = null, .unmerged_path = p.two.path });
            continue;
        }
        if (p.renamed) {
            p.one.rename_used -= 1;
            const status: Status = if (p.one.rename_used > 0) .copied else .renamed;
            try changes.append(arena, .{
                .status = status,
                .old = old,
                .new = new,
                .similarity = @intCast(@as(u64, p.score) * 100 / similarity.max_score),
            });
            continue;
        }
        if (old != null and new != null and old.?.mode == new.?.mode and old.?.oid.eql(new.?.oid)) continue;
        const status: Status = if (old == null) .added else if (new == null) .deleted else if (typeChanged(old.?.mode, new.?.mode)) .type_changed else .modified;
        try changes.append(arena, .{ .status = status, .old = old, .new = new });
    }
}

fn specOf(entry: ?Entry, path: []const u8, kind: hash.Kind) rename.Spec {
    const e = entry orelse return .{ .path = path, .oid = Oid.zero(kind) };
    return .{ .path = e.path, .mode = e.mode.raw(), .oid = e.oid };
}

fn entryOf(spec: *const rename.Spec) ?Entry {
    if (!spec.valid()) return null;
    return .{ .path = spec.path, .mode = object.Mode.fromRaw(spec.mode) catch .file, .oid = spec.oid };
}

fn typeChanged(a: object.Mode, b: object.Mode) bool {
    return a.isBlob() != b.isBlob() or (a == .symlink) != (b == .symlink) or (a == .gitlink) != (b == .gitlink);
}

/// Added and removed line counts for one change.
pub const NumStat = struct {
    plus: usize,
    minus: usize,
    /// git prints `-` for both counts when either side is binary; a caller
    /// that wants that text writes it from here.
    binary: bool,
};

/// How a content diff behaves.
pub const Options = struct {
    algorithm: Algorithm = .myers,
    /// Lines of context on each side of a hunk.
    context: u32 = 3,
    /// Unchanged lines between two hunks that are shown, joining them,
    /// rather than cut: `--inter-hunk-context`. Two hunks whose contexts
    /// meet are always joined.
    inter_hunk_context: u32 = 0,
    /// Whether to slide an ambiguous change group to the position with the
    /// best indentation. On by default, as it is in git since 2.14.
    indent_heuristic: bool = true,
    /// `diff.suppressBlankEmpty`: a context line that is a line ending
    /// alone is written without its space.
    suppress_blank_empty: bool = false,
    /// Whether to spend the time proving the script is minimal. git does
    /// not by default, and its output is what a fixture holds.
    minimal: bool = false,
    /// Whether a file whose driver has a `diff.<driver>.algorithm` is
    /// diffed with that in place of `algorithm` and `minimal`: git's way
    /// until its command names an algorithm, so a caller whose user named
    /// one sets this `false`. A driver's algorithm is its own files' alone,
    /// where git goes on with it for the files after them.
    driver_algorithm: bool = true,
    ignore_all_whitespace: bool = false,
    ignore_whitespace_change: bool = false,
    ignore_trailing_whitespace: bool = false,
    /// `--ignore-blank-lines`: a change of blank lines alone starts no
    /// hunk. It is shown where another change's hunk reaches it, and counted
    /// there.
    ignore_blank_lines: bool = false,
    /// `-I<regex>`: the same of a change whose every line one of these
    /// matches. A combined diff has no such option in git and does not read
    /// it.
    ignored_lines: ?*IgnoredLines = null,
    /// `-W`, `--function-context`: each hunk shows the whole function it
    /// changes. What starts one is `function_line`. It changes no count.
    function_context: bool = false,
    /// How many hexadecimal characters the `index` line carries. git's own
    /// default is seven in a small repository and grows with the object
    /// count; a caller that wants git's exact line passes what
    /// `core.abbrev` resolves to. A name is lengthened past it until no
    /// other object shares the prefix, as git's are.
    abbrev: usize = 7,
    /// `--full-index`: the `index` line names its objects in full.
    full_index: bool = false,
    /// `--binary`: a binary file's change is written as a `GIT binary
    /// patch`, its objects named in full, rather than as `Binary files
    /// ... differ`.
    binary_patches: bool = false,
    /// `--relative`: the directory, with its trailing slash, the headers
    /// name paths from; a path outside it keeps its whole name. Which
    /// changes are shown is the caller's: git shows only those under it.
    relative_to: []const u8 = "",
    /// Whether the `@@` line carries the enclosing function's text, which
    /// git does by default.
    function_context_names: bool = true,
    /// What starts a function, in place of git's default rule: a diff
    /// driver's `funcname`, as a caller decides it.
    function_line: ?FunctionLine = null,
    /// A cap on the algorithm's work before it falls back to a coarser but
    /// correct script.
    max_work: u32 = 0,
    /// Old-side lines beginning with one of these stay as context where
    /// they can, which is `git diff --anchored`. Read by the patience
    /// algorithm only, as in git, where `--anchored` also selects it.
    anchors: []const []const u8 = &.{},
    /// The colours a patch is written in, `null` for none: what
    /// `Colors.configured` gives where git colours.
    colors: ?*const Colors = null,
    /// The whitespace errors a coloured patch marks: `core.whitespace`,
    /// with the path's `whitespace` attribute applied as
    /// `WhitespaceRule.of` applies it. git's default is
    /// `blank-at-eol,space-before-tab,blank-at-eof`, tabs eight wide.
    whitespace_rule: u32 = whitespace.default_rule,
    /// Which lines a coloured patch marks whitespace errors on.
    ws_error_highlight: WsErrorHighlight = .{},
    /// How a coloured patch shows the lines that moved, found over every
    /// file `unified` is given: `diff.colorMoved`.
    color_moved: ColorMoved = .no,
    /// What whitespace a moved line may differ in: `diff.colorMovedWS`.
    color_moved_ws: ColorMovedWs = .{},
    /// range-diff's diff of two patches (`DiffOfPatches`), for
    /// `unifiedBody`; `null` for any other diff.
    diff_of_patches: ?DiffOfPatches = null,
    /// `core.quotePath`: whether a name's bytes above 0x7f are quoted
    /// in the headers, as well as its control characters, quotes and
    /// backslashes.
    quote_path: bool = true,
    /// `--word-diff` and `--color-words`: the changed lines written as the
    /// words that changed in them; `.none` writes the lines.
    word_diff: WordDiff = .none,
    /// `--word-diff-regex` and `--color-words=<regex>`: what a word is,
    /// over every driver's `wordRegex`. With none, the old side's driver's,
    /// else the new side's, else `configured_word_regex`, else runs of
    /// bytes that are no space.
    word_regex: ?[]const u8 = null,
    /// `diff.wordRegex`, as `configured` reads it.
    configured_word_regex: ?[]const u8 = null,
    /// What the headers put before each side's path: `--src-prefix` and
    /// `--dst-prefix`, which `Prefixes.configured` reads as git does.
    prefixes: Prefixes = .{},
    /// Whether the patch follows a stat of the same diff, as `git diff
    /// --stat -p` and format-patch write one: under `binary_patches` a
    /// file past `core.bigFileThreshold` is then binary for its size, as
    /// the stat decided it before the patch read the file.
    after_stat: bool = false,
    /// How a change between two commits of a submodule is written:
    /// `--submodule`, `diff.submodule`.
    submodule: SubmoduleFormat = .short,

    /// The line diff these options ask for, as parallax takes it, canceled
    /// with the task `io` runs.
    pub fn lines(options: Options, io: Io) parallax.Options {
        return .{
            .algorithm = options.algorithm,
            .minimal = options.minimal,
            .indent_heuristic = options.indent_heuristic,
            .compare = .{ .whitespace = .{
                .all = options.ignore_all_whitespace,
                .change = options.ignore_whitespace_change,
                .at_eol = options.ignore_trailing_whitespace,
            } },
            .max_work = .fromRaw(options.max_work),
            .anchors = options.anchors,
            .io = io,
        };
    }

    /// Which changes make a hunk and what it shows around them, as parallax
    /// takes it. `IgnoredLines` is the context's to ask.
    pub fn grouping(options: Options) parallax.HunkOptions {
        return .{
            .context = options.context,
            .inter_hunk_context = options.inter_hunk_context,
            .ignore_blank_lines = options.ignore_blank_lines,
            .function_context = options.function_context,
        };
    }

    /// The options `change`'s lines are compared with: with the algorithm
    /// of the driver its old path names, as git's `run_diff_cmd` and
    /// `run_diffstat` set it, a name git does not know changing nothing.
    /// `a` holds the lookup.
    pub fn ofDriver(options: Options, a: Allocator, io: Io, drivers: driver_mod.Drivers, change: Change) attributes.Error!Options {
        if (!options.driver_algorithm) return options;
        const path = if (change.old) |old| old.path else change.path();
        const named = try drivers.algorithm(a, io, path) orelse return options;
        const parsed = LineDiff.parse(named) orelse return options;
        var out = options;
        out.algorithm = parsed.algorithm;
        out.minimal = parsed.minimal;
        return out;
    }
};

/// The prefixes a patch's headers put before each side's path.
pub const Prefixes = struct {
    src: []const u8 = "a/",
    dst: []const u8 = "b/",

    /// What a diff compares, which `diff.mnemonicPrefix` names its sides by.
    pub const Compared = enum {
        /// Two commits or trees: `a/` and `b/` whatever the setting.
        commits,
        /// `git diff`: `i/` and `w/`.
        index_worktree,
        /// `git diff --cached`: `c/` and `i/`.
        commit_index,
        /// `git diff <commit>`: `c/` and `w/`.
        commit_worktree,
        /// `git diff <blob> <file>`: `o/` and `w/`.
        object_worktree,
        /// `git diff --no-index`: `1/` and `2/`.
        no_index,
        /// `git format-patch`, two commits, which passes `diff.noPrefix`
        /// over.
        patches,
    };

    /// The prefixes as git's `repo_diff_setup` and the commands set them:
    /// `diff.noPrefix` none at all; else without `diff.mnemonicPrefix`
    /// `diff.srcPrefix` and `diff.dstPrefix`, or `a/` and `b/`; else the
    /// letters for what is compared. The last of each setting decides, a
    /// value git dies on refused.
    pub fn configured(config: *const config_mod.Config, compared: Compared) ConfigError!Prefixes {
        var no_prefix = false;
        var mnemonic = false;
        var src: ?[]const u8 = null;
        var dst: ?[]const u8 = null;
        var it = config.iterate(&.{ "diff.noprefix", "diff.mnemonicprefix", "diff.srcprefix", "diff.dstprefix" });
        while (it.next()) |entry| {
            if (std.ascii.eqlIgnoreCase(entry.name, "noprefix")) {
                no_prefix = if (entry.value) |v| config_mod.parseBool(v) catch return error.InvalidDiffSetting else true;
            } else if (std.ascii.eqlIgnoreCase(entry.name, "mnemonicprefix")) {
                mnemonic = if (entry.value) |v| config_mod.parseBool(v) catch return error.InvalidDiffSetting else true;
            } else if (std.ascii.eqlIgnoreCase(entry.name, "srcprefix")) {
                src = entry.value orelse return error.InvalidDiffSetting;
            } else {
                dst = entry.value orelse return error.InvalidDiffSetting;
            }
        }
        if (no_prefix and compared != .patches) return .{ .src = "", .dst = "" };
        if (!mnemonic) return .{ .src = src orelse "a/", .dst = dst orelse "b/" };
        return switch (compared) {
            .commits, .patches => .{},
            .index_worktree => .{ .src = "i/", .dst = "w/" },
            .commit_index => .{ .src = "c/", .dst = "i/" },
            .commit_worktree => .{ .src = "c/", .dst = "w/" },
            .object_worktree => .{ .src = "o/", .dst = "w/" },
            .no_index => .{ .src = "1/", .dst = "2/" },
        };
    }
};

/// How a word diff shows the words that changed: `[-...-]{+...+}`
/// (`plain`), a line each after `-`, `+` or ` ` with `~` for a newline
/// (`porcelain`), or colour alone (`color`). git's `--word-diff=color` and
/// `--color-words` turn colour on as well, which is `Options.colors`.
pub const WordDiff = words.Style;

/// The expressions of `-I<regex>`, ready for any number of diffs, one at a
/// time: a search keeps its scratch space here.
pub const IgnoredLines = struct {
    gpa: Allocator,
    regexes: []ere.Regex,
    vm: ere.Vm,
    /// Why a search did not end, which the diff that asked returns.
    failed: ?ere.Regex.FindError = null,

    pub const Error = Allocator.Error || error{
        /// An expression that does not compile: git's "invalid regex given
        /// to -I".
        InvalidIgnorePattern,
    };

    /// `patterns` are extended expressions, each looked for in one line at
    /// a time, its newline with it, as git looks: `^` and `$` match after
    /// that newline too, so `^$` matches every line that ends in one, not
    /// the empty ones alone. `Options.ignore_blank_lines` is for those.
    pub fn init(gpa: Allocator, patterns: []const []const u8) IgnoredLines.Error!IgnoredLines {
        const regexes = try gpa.alloc(ere.Regex, patterns.len);
        errdefer gpa.free(regexes);
        var room: usize = 1;
        var made: usize = 0;
        errdefer for (regexes[0..made]) |*regex| regex.deinit();
        for (patterns, regexes) |pattern, *regex| {
            regex.* = ere.Regex.compile(gpa, pattern, .{ .syntax = .extended, .newline = true }) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.InvalidPattern, error.PatternTooComplex => return error.InvalidIgnorePattern,
            };
            made += 1;
            room = @max(room, regex.program.len);
        }
        return .{ .gpa = gpa, .regexes = regexes, .vm = try .init(gpa, room) };
    }

    pub fn deinit(ignored: *IgnoredLines) void {
        for (ignored.regexes) |*regex| regex.deinit();
        ignored.gpa.free(ignored.regexes);
        ignored.vm.deinit(ignored.gpa);
        ignored.* = undefined;
    }

    /// Whether one of the expressions matches `line`, which may end in a
    /// newline; `false` with no expressions. A search that fails says no,
    /// and `finish` reports it.
    pub fn matches(ignored: ?*IgnoredLines, line: []const u8) bool {
        const i = ignored orelse return false;
        for (i.regexes) |*regex| {
            const found = regex.findWith(&i.vm, line, false) catch |err| {
                i.failed = err;
                return false;
            };
            if (found != null) return true;
        }
        return false;
    }

    /// Whether every line since the last call was looked at to its end.
    pub fn finish(ignored: ?*IgnoredLines) ere.Regex.FindError!void {
        const i = ignored orelse return;
        defer i.failed = null;
        if (i.failed) |err| return err;
    }
};

/// A rule for the text after a hunk's `@@` in place of git's default: given
/// a line without its newline, the part to show when the line starts a
/// function, or `null`. git cuts what it gives at eighty bytes and drops
/// its trailing whitespace.
pub const FunctionLine = union(enum) {
    /// The pair's diff driver's `funcname` or `xfuncname` pattern, as
    /// `FilePair.functionLine` finds it, giving its first group.
    driver: *FilePair,
    /// git's `section_headers` driver, for the diff of two patches:
    /// ` ## <section> ##` and `@@ <hunk>`, with at most one character before
    /// the `@@`.
    section_headers,

    /// The text a hunk shows of the function `line` starts: by `rule`, asked
    /// of the line as git's `ff_regexp` asks a driver's pattern, without its
    /// ending, carriage return included; by git's default rule where it is
    /// `null`.
    pub fn heading(rule: ?FunctionLine, line: []const u8) ?[]const u8 {
        const r = rule orelse return parallax.cFunction(line);
        const bare = if (std.mem.endsWith(u8, line, "\r")) line[0 .. line.len - 1] else line;
        return r.find(bare);
    }

    pub fn find(rule: FunctionLine, line: []const u8) ?[]const u8 {
        return switch (rule) {
            .driver => |pair| pair.findFunction(line),
            .section_headers => sectionHeader(line),
        };
    }

    fn sectionHeader(line: []const u8) ?[]const u8 {
        if (line.len >= 7 and std.mem.startsWith(u8, line, " ## ") and std.mem.endsWith(u8, line, " ##")) return line[4 .. line.len - 3];
        if (std.mem.startsWith(u8, line, "@@ ")) return line[3..];
        if (line.len >= 4 and std.mem.startsWith(u8, line[1..], "@@ ")) return line[4..];
        return null;
    }
};

/// Errors from reading the diff settings out of a configuration.
pub const ConfigError = error{
    /// `diff.algorithm` names something other than `default`, `myers`,
    /// `minimal`, `patience` or `histogram`, or is a bare name, which git
    /// refuses too.
    UnknownDiffAlgorithm,
    /// A `diff.context` or `diff.interHunkContext` that is not an `int` of
    /// zero or more, a `diff.indentHeuristic` that is not a boolean, a
    /// rename setting that is neither a boolean nor `copies`, a rename
    /// limit that is not an `int`: values git dies on.
    InvalidDiffSetting,
    /// `core.whitespace` or a `whitespace` attribute names both
    /// `tab-in-indent` and `indent-with-non-tab`, which git refuses.
    ConflictingWhitespaceRules,
};

/// `options` with what the configuration says of the content diff `git
/// diff`, `git log -p`, `git show` and `format-patch` make when nothing is
/// asked: `diff.algorithm`, `diff.context`, `diff.interHunkContext`,
/// `diff.indentHeuristic` and `diff.suppressBlankEmpty`; and what a
/// coloured patch marks, `core.whitespace` and `diff.wsErrorHighlight`,
/// and how it shows moved lines, `diff.colorMoved` and `diff.colorMovedWS`;
/// and `core.quotePath`.
///
/// Every value is read in order, as git's callback reads it: one git dies
/// on is refused wherever it stands, and the last one decides. An
/// algorithm is named without regard to case; `minimal` is Myers made to
/// prove its script minimal, and `default` is Myers. A count is git's
/// `int`, unit suffixes included. A setting that is absent leaves `options`
/// as it was given.
pub fn configured(config: *const config_mod.Config, options: Options) ConfigError!Options {
    var out = options;
    var it = config.iterate(&.{ "diff.algorithm", "diff.context", "diff.interhunkcontext", "diff.indentheuristic", "diff.suppressblankempty", "diff.suppress-blank-empty", "diff.wserrorhighlight", "diff.colormoved", "diff.colormovedws", "diff.wordregex", "diff.submodule", "core.whitespace", "core.quotepath" });
    while (it.next()) |entry| {
        if (std.ascii.eqlIgnoreCase(entry.name, "wordregex")) {
            out.configured_word_regex = entry.value orelse return error.InvalidDiffSetting;
        } else if (std.ascii.eqlIgnoreCase(entry.name, "quotepath")) {
            out.quote_path = if (entry.value) |v| config_mod.parseBool(v) catch return error.InvalidDiffSetting else true;
        } else if (std.mem.eql(u8, entry.section, "core")) {
            out.whitespace_rule = whitespace.parse(entry.value orelse return error.InvalidDiffSetting) catch return error.ConflictingWhitespaceRules;
        } else if (std.ascii.eqlIgnoreCase(entry.name, "colormoved")) {
            out.color_moved = ColorMoved.parse(entry.value) orelse return error.InvalidDiffSetting;
        } else if (std.ascii.eqlIgnoreCase(entry.name, "colormovedws")) {
            out.color_moved_ws = ColorMovedWs.parse(entry.value orelse return error.InvalidDiffSetting) orelse return error.InvalidDiffSetting;
        } else if (std.ascii.eqlIgnoreCase(entry.name, "wserrorhighlight")) {
            out.ws_error_highlight = WsErrorHighlight.parse(entry.value orelse return error.InvalidDiffSetting) orelse return error.InvalidDiffSetting;
        } else if (std.ascii.eqlIgnoreCase(entry.name, "algorithm")) {
            const parsed = LineDiff.parse(entry.value orelse return error.UnknownDiffAlgorithm) orelse return error.UnknownDiffAlgorithm;
            out.algorithm = parsed.algorithm;
            out.minimal = parsed.minimal;
        } else if (std.ascii.eqlIgnoreCase(entry.name, "context")) {
            out.context = try configCount(entry.value);
        } else if (std.ascii.eqlIgnoreCase(entry.name, "interhunkcontext")) {
            out.inter_hunk_context = try configCount(entry.value);
        } else if (std.ascii.eqlIgnoreCase(entry.name, "submodule")) {
            // git warns of a format it does not know and keeps the last
            out.submodule = SubmoduleFormat.parse(entry.value orelse return error.InvalidDiffSetting) orelse out.submodule;
        } else if (std.ascii.eqlIgnoreCase(entry.name, "indentheuristic")) {
            out.indent_heuristic = if (entry.value) |v| config_mod.parseBool(v) catch return error.InvalidDiffSetting else true;
        } else {
            // `suppressBlankEmpty`, and its old name `suppress-blank-empty`.
            out.suppress_blank_empty = if (entry.value) |v| config_mod.parseBool(v) catch return error.InvalidDiffSetting else true;
        }
    }
    return out;
}

/// git's `git_config_int` refusing a negative, as `diff.context` and
/// `diff.interHunkContext` are read.
fn configCount(value: ?[]const u8) ConfigError!u32 {
    const n = config_mod.parseInteger(c_int, value orelse return error.InvalidDiffSetting) catch return error.InvalidDiffSetting;
    return std.math.cast(u32, n) orelse error.InvalidDiffSetting;
}

/// `diff.relative`, every value as git's callback reads it: whether a
/// diff made in a subdirectory shows only that directory, its paths
/// relative to it. Off when it is not there.
pub fn configuredRelative(config: *const config_mod.Config) ConfigError!bool {
    var out = false;
    var it = config.iterate(&.{"diff.relative"});
    while (it.next()) |entry| out = if (entry.value) |v| config_mod.parseBool(v) catch return error.InvalidDiffSetting else true;
    return out;
}

/// Where `findRenames` reads the blobs it scores: the database, and the
/// blobs that are not in it, the working tree's files as they would be
/// stored, under the names their bytes hash to (`rename.Options.contents`).
pub const RenameBlobs = struct {
    db: *odb_mod.Odb,
    contents: ?*const std.AutoHashMapUnmanaged(Oid, []const u8) = null,
};

/// Errors from `checkBasic`.
pub const BasicConfigError = error{InvalidDiffSetting} || color_mod.Error;

/// What git's `git_diff_basic_config` dies on, every value looked at
/// wherever it stands: `diff.renameLimit`; a driver's `diff.<driver>.*`
/// (`userdiff_config`: `funcname`, `xfuncname`, `command`, `textconv`,
/// `wordRegex` or `algorithm` with no value, a `binary` neither `auto` nor
/// a boolean, a `trustExitCode` or `cacheTextConv` not a boolean); a
/// `diff.color.<slot>` or `color.diff.<slot>` colour; `diff.wsErrorHighlight`;
/// `diff.suppressBlankEmpty`; `diff.dirstat` with no value (its parts
/// only warn); `diff.indentHeuristic`. A command that reads it refuses
/// these before anything else, whether or not it writes a diff: git's
/// sequencer does (`sequencer.initConfig`).
pub fn checkBasic(config: *const config_mod.Config) BasicConfigError!void {
    _ = RenameSettings.readLimit(config) catch return error.InvalidDiffSetting;
    const needs_value = [_][]const u8{ "funcname", "xfuncname", "command", "textconv", "wordregex", "algorithm" };
    for (config.entries.items) |entry| {
        if (!std.mem.eql(u8, entry.section, "diff") or !entry.has_subsection) continue;
        for (needs_value) |name| {
            if (std.mem.eql(u8, entry.name, name) and entry.value == null) return error.InvalidDiffSetting;
        }
        const value = entry.value orelse continue;
        if (std.mem.eql(u8, entry.name, "binary") and std.ascii.eqlIgnoreCase(value, "auto")) continue;
        if (std.mem.eql(u8, entry.name, "binary") or std.mem.eql(u8, entry.name, "trustexitcode") or std.mem.eql(u8, entry.name, "cachetextconv")) {
            _ = config_mod.parseBool(value) catch return error.InvalidDiffSetting;
        }
    }
    _ = try Colors.read(config);
    var it = config.iterate(&.{ "diff.wserrorhighlight", "diff.suppressblankempty", "diff.suppress-blank-empty", "diff.dirstat", "diff.indentheuristic" });
    while (it.next()) |entry| {
        if (std.ascii.eqlIgnoreCase(entry.name, "wserrorhighlight")) {
            _ = WsErrorHighlight.parse(entry.value orelse return error.InvalidDiffSetting) orelse return error.InvalidDiffSetting;
        } else if (std.ascii.eqlIgnoreCase(entry.name, "dirstat")) {
            if (entry.value == null) return error.InvalidDiffSetting;
        } else if (entry.value) |v| {
            _ = config_mod.parseBool(v) catch return error.InvalidDiffSetting;
        }
    }
}

/// What a rename setting asks for: git's `DIFF_DETECT_*`.
pub const RenameDetection = enum { off, renames, copies };

/// A rename setting's value as git's `git_config_rename` reads it, for
/// `diff.renames`, `merge.renames` and `status.renames`: a bare name is
/// renames, `copies` or `copy` in any case is copies, anything else one of
/// git's boolean spellings (`error.InvalidDiffSetting` where git dies).
pub fn parseRenameSetting(value: ?[]const u8) ConfigError!RenameDetection {
    const text = value orelse return .renames;
    if (std.ascii.eqlIgnoreCase(text, "copies") or std.ascii.eqlIgnoreCase(text, "copy")) return .copies;
    const on = config_mod.parseBool(text) catch return error.InvalidDiffSetting;
    return if (on) .renames else .off;
}

/// A rename limit as git's `git_config_int` reads it: an `int`, unit
/// suffixes included, and a bare name refused.
pub fn parseRenameLimit(value: ?[]const u8) ConfigError!i32 {
    return config_mod.parseInteger(i32, value orelse return error.InvalidDiffSetting) catch error.InvalidDiffSetting;
}

/// What `diff.renames` and `diff.renameLimit` say, read as git's diff
/// callbacks read them: every value in order, one git dies on refused
/// wherever it stands, the last deciding. `null` where a setting is not
/// there.
pub const RenameSettings = struct {
    detection: ?RenameDetection = null,
    limit: ?i32 = null,

    pub fn read(config: *const config_mod.Config) ConfigError!RenameSettings {
        var out: RenameSettings = .{};
        var it = config.iterate(&.{ "diff.renames", "diff.renamelimit" });
        while (it.next()) |entry| {
            if (std.ascii.eqlIgnoreCase(entry.name, "renames")) {
                out.detection = try parseRenameSetting(entry.value);
            } else out.limit = try parseRenameLimit(entry.value);
        }
        return out;
    }

    /// `diff.renameLimit` alone, every value in order as git's
    /// `git_diff_basic_config` reads it, a bad one refused wherever it
    /// stands, the last deciding: what a cherry-pick, a revert and a
    /// rebase read when they begin, where `diff.renames` is only the
    /// merge's own last value. `null` when it is not there.
    pub fn readLimit(config: *const config_mod.Config) ConfigError!?i32 {
        var out: ?i32 = null;
        var it = config.iterate(&.{"diff.renamelimit"});
        while (it.next()) |entry| out = try parseRenameLimit(entry.value);
        return out;
    }

    /// The renames a diff, `git log -p` or `format-patch` finds with
    /// nothing asked: on unless `diff.renames` says otherwise, copies too
    /// for `copies`, scored up to `diff.renameLimit` (1000, and none when
    /// it is zero or less); `null` for none.
    pub fn options(s: RenameSettings) ?RenameOptions {
        const detection = s.detection orelse .renames;
        if (detection == .off) return null;
        const limit = s.limit orelse 1000;
        return .{ .detect_copies = detection == .copies, .limit = @intCast(@max(0, limit)) };
    }
};

/// git's diff binary rule: a NUL in the first 8000 bytes.
///
/// This is not the rule that decides whether a file is normalised on
/// check-in; that one is `attributes.isBinaryForCheckIn`, and using this one
/// there writes a different blob.
pub fn isBinary(bytes: []const u8) bool {
    return attributes.isBinaryForDiff(bytes);
}

/// The whitespace rule a path's patch is marked by, as git's
/// `whitespace_rule` decides it: the path's `whitespace` attribute over
/// `configured`, which is `core.whitespace` as `configured` reads it into
/// `Options.whitespace_rule`.
pub const WhitespaceRule = struct {
    /// A path asked about leaves its directories entered (`Attrs.enter`)
    /// for the next one.
    attrs: ?*attributes.Attrs = null,
    /// The working tree whose `.gitattributes` are read on the way down to
    /// a path, which its owner keeps open; `null` reads only what `attrs`
    /// holds.
    work_dir: ?aegis.own.Unowned(Io.Dir) = null,
    /// The index behind that tree, for a diff that reads it: of the working
    /// tree or of the index (`attributes.Behind`). git's diff of two commits
    /// reads none.
    behind: ?attributes.Behind = null,
    configured: u32 = whitespace.default_rule,

    /// The rule for `path`. `a` holds the lookup.
    pub fn of(rule: WhitespaceRule, a: Allocator, io: Io, path: []const u8) (attributes.Error || error{ConflictingWhitespaceRules})!u32 {
        const attrs = rule.attrs orelse return rule.configured;
        if (rule.work_dir) |wt| try attrs.enter(io, .{ .wt = wt, .behind = rule.behind }, path);
        const attribute: whitespace.Attribute = if ((try attrs.lookup(a, path, .file)).get("whitespace")) |state| switch (state) {
            .set => .set,
            .unset => .unset,
            .unspecified => .unspecified,
            .value => |v| .{ .value = v },
        } else .unspecified;
        return whitespace.forAttribute(attribute, rule.configured);
    }
};

/// The added and removed line counts between two blobs, binary where
/// either holds a NUL near its start.
pub fn blobNumStat(gpa: Allocator, io: Io, old: []const u8, new: []const u8, options: Options) Self.TextError!NumStat {
    var differ: parallax.Differ = .init(gpa);
    defer differ.deinit();
    return countLines(&differ, io, old, new, isBinary(old) or isBinary(new), options);
}

/// `blobNumStat` in a workspace a caller keeps for many blobs, `binary`
/// already decided.
fn countLines(differ: *parallax.Differ, io: Io, old: []const u8, new: []const u8, binary: bool, options: Options) Self.TextError!NumStat {
    if (binary) return .{ .plus = 0, .minus = 0, .binary = true };
    try checkTextSize(old, new);
    const found = try changedLines(differ, io, .{ .old = old, .new = new }, options);
    const counts = found.stat();
    if (!options.ignore_blank_lines and options.ignored_lines == null) return .{ .plus = counts.added, .minus = counts.removed, .binary = false };
    // Of the hunks' lines alone, and those as they are without the function
    // around them, as git's stat has them.
    var grouping = options.grouping();
    grouping.function_context = false;
    var hunks = found.hunks(grouping);
    var out: NumStat = .{ .plus = 0, .minus = 0, .binary = false };
    while (hunks.next(Lines{ .options = &options })) |hunk| for (hunk.changes) |change| {
        out.plus += change.new_len;
        out.minus += change.old_len;
    };
    try IgnoredLines.finish(options.ignored_lines);
    return out;
}

/// Whether a hunk is made of what `found` holds, or of what `lines` cut from
/// it.
fn hasHunk(found: parallax.Diff, options: Options, lines: ?[]const LineRange) Self.TextError!bool {
    const context: Lines = .{ .options = &options };
    var hunks = found.hunks(options.grouping());
    const any = if (lines) |only| clipped.any(found, options.grouping(), only, context) else hunks.next(context) != null;
    try IgnoredLines.finish(options.ignored_lines);
    return any;
}

/// The lines `options` finds changed between `texts`, as git's `xdi_diff`
/// has them: with no context asked for, less the end both share.
fn changedLines(differ: *parallax.Differ, io: Io, texts: Texts, options: Options) Self.TextError!parallax.Diff {
    var old = texts.old;
    var new = texts.new;
    if (options.context == 0) common_tail.trim(&old, &new);
    return differ.lines(old, new, options.lines(io));
}

/// Errors from `numstat`.
pub const NumstatError = Self.Error || Self.TextError || attributes.Error || driver_mod.Drivers.BinaryError;

/// The borrowed object store, the changes counted and the drivers their
/// files take.
pub const NumstatInputs = struct {
    db: *odb_mod.Odb,
    changes: []const Change,
    /// The driver each side takes, which says whether it is binary as
    /// git's stat asks `diff_filespec_is_binary`: as the driver's `binary`
    /// or a `-diff` says, else past `core.bigFileThreshold` or by a NUL.
    /// A `textconv` changes nothing: git counts a stat in the bytes. The
    /// zero value is `default`'s for every file.
    drivers: driver_mod.Drivers = .{},
};

/// The counts for every change in a tree comparison, in the same order,
/// as git's `--numstat` counts them (`builtin_diffstat`). A directory's
/// (`Change.isDirectory`) has none, and git writes no line for it.
///
/// The result is the caller's.
pub fn numstat(gpa: Allocator, io: Io, inputs: NumstatInputs, options: Options) NumstatError![]NumStat {
    const db = inputs.db;
    var out = try gpa.alloc(NumStat, inputs.changes.len);
    errdefer gpa.free(out);
    // One workspace for every pair: after the first, a diff allocates
    // nothing it does not need more room for.
    var differ: parallax.Differ = .init(gpa);
    defer differ.deinit();
    var lookup: std.heap.ArenaAllocator = .init(gpa);
    defer lookup.deinit();
    for (inputs.changes, 0..) |change, i| {
        // git's `builtin_diffstat` counts nothing for an unmerged path, and
        // `diff_flush_stat` nothing for a directory.
        if (change.status == .unmerged or change.isDirectory()) {
            out[i] = .{ .plus = 0, .minus = 0, .binary = false };
            continue;
        }
        _ = lookup.reset(.retain_capacity);
        // A gitlink has no content in this repository; git counts it as one
        // line changed either way, which is what a commit name is.
        var gitlinks: [2][labels.gitlink_text_max]u8 = undefined;
        var read: [2]?[]u8 = .{ null, null };
        defer for (read) |r| if (r) |bytes| db.allocator().free(bytes);
        var bytes: [2][]const u8 = .{ "", "" };
        var binary = false;
        for ([_]?Entry{ change.old, change.new }, 0..) |side, s| {
            const file: ?driver_mod.Drivers.File = if (side) |e| .{ .path = e.path, .mode = e.mode } else null;
            const driver = try inputs.drivers.of(lookup.allocator(), io, file);
            if (side) |entry| {
                if (entry.mode == .gitlink) {
                    bytes[s] = labels.gitlinkText(&gitlinks[s], entry.oid);
                } else {
                    read[s] = try input.object(io, db, entry.oid, try inputs.drivers.binaryPast(driver)) orelse {
                        binary = true;
                        continue;
                    };
                    bytes[s] = read[s].?;
                }
            }
            if (try inputs.drivers.binary(driver, bytes[s])) binary = true;
        }
        const chosen = try options.ofDriver(lookup.allocator(), io, inputs.drivers, change);
        out[i] = try countLines(&differ, io, bytes[0], bytes[1], binary, chosen);
    }
    return out;
}

/// Errors from `unified`.
pub const UnifiedError = Self.Error || Self.TextError || Io.Writer.Error || attributes.Error || textconv_mod.Error || driver_mod.Error || WordDiffError || external_mod.Error || error{
    /// `Options.submodule` asks for a submodule's log or diff, and the
    /// inputs bring no `submodules` to write it.
    NoSubmoduleWriter,
};

/// How a gitlink's change is written, as git's `--submodule=<format>`.
pub const SubmoduleFormat = enum {
    /// The two commits as `Subproject commit` lines, git's default.
    short,
    /// `Submodule <path> <old>..<new>:` and the commits between, as git's
    /// `show_submodule_diff_summary` lists them.
    log,
    /// That line and the submodule's own diff between the two, as git's
    /// `show_submodule_inline_diff` runs it.
    diff,

    /// git's `parse_submodule_params`: `null` for a value it does not know.
    pub fn parse(value: []const u8) ?SubmoduleFormat {
        return std.meta.stringToEnum(SubmoduleFormat, value);
    }
};

/// One gitlink's side of a change, for `SubmoduleWriter`: either commit
/// may be missing, for a submodule added or removed.
pub const SubmoduleChange = struct {
    path: []const u8,
    old: ?Oid,
    new: ?Oid,
    /// The options the diff is written with: the format, colours and
    /// prefixes.
    options: *const Options,
};

/// What writes a submodule's log or diff for `Options.submodule`. This
/// layer cannot open another repository, so the change goes through here:
/// `submodule.DiffWriter` writes it as git does. A node its owner embeds,
/// found again from the node by `@fieldParentPtr`.
pub const SubmoduleWriter = struct {
    pub const Error = Io.Writer.Error || Allocator.Error || Io.Cancelable;

    vtable: *const VTable,

    pub const VTable = struct {
        write: *const fn (writer: *SubmoduleWriter, io: Io, w: *Io.Writer, change: SubmoduleChange) SubmoduleWriter.Error!void,
    };

    /// Write `change` to `w`.
    pub fn write(s: *SubmoduleWriter, io: Io, w: *Io.Writer, change: SubmoduleChange) SubmoduleWriter.Error!void {
        return s.vtable.write(s, io, w, change);
    }
};

/// The borrowed object store, the changes whose patch is written, and the
/// drivers their files take.
pub const UnifiedInputs = struct {
    db: *odb_mod.Odb,
    /// In the order they are written: one diff, as git's
    /// `diff_flush_patch_all_file_pairs` writes its queue.
    changes: []const Change,
    /// The driver each side takes, which says whether it is binary (git's
    /// `diff_filespec_is_binary`), what converts it and what starts its
    /// functions for the `@@` lines (unless `Options.function_line` says);
    /// the zero value is `default`'s for every file, binary by the bytes.
    drivers: driver_mod.Drivers = .{},
    /// `--textconv`, which `git diff` and `git log -p` have by default: a
    /// side whose driver has a `textconv` is diffed as the program's text,
    /// and is never binary. `null` diffs the bytes.
    textconv: ?*const textconv_mod.Textconv = null,
    /// `--ext-diff`, which `git diff` has by default: a file pair whose
    /// path names a driver with a `command`, or any where there is
    /// `External.command`, is the program's output instead of a patch.
    /// `null` writes every patch.
    external: ?*const external_mod.External = null,
    /// What writes a gitlink's change where `Options.submodule` is `log`
    /// or `diff`.
    submodules: ?*SubmoduleWriter = null,
    /// Lines a path's patch carries among its headers, after any rename
    /// lines and before its `index` line: git's `additional_path_headers`,
    /// which `git log --remerge-diff` fills with the conflicts its merge
    /// met. With headers, even none, a path they name that `changes` has
    /// no change for is written as its `diff --git` line and the headers
    /// alone, and every file comes in the order of its old path, as git
    /// sorts its queue for them. `null` writes `changes` as they are.
    headers: ?[]const PathHeader = null,
    /// `git log -L`: of a file named here by its new path, only these lines
    /// are shown, a hunk for each range that something in it changed, which
    /// holds the whole range and no context beside it. The ranges are in
    /// order, no two touching, and name their last line, as
    /// `rev_walk.line_log.Entry.lines` has them. A file renamed or copied
    /// has both its names and, as from git, no line that says it was.
    lines: []const PathLines = &.{},
};

/// Lines of the file at `path`.
pub const PathLines = struct { path: []const u8, lines: []const LineRange };

/// A header line, or lines, for a path's patch: `UnifiedInputs.headers`.
/// `path` is the path's old one where it has one.
pub const PathHeader = struct { path: []const u8, text: []const u8 };

/// Append the unified diff of `inputs.changes` to `w`, each with git's
/// headers, as `git diff`, `git log -p` and `git format-patch` write a
/// diff (git's `builtin_diff` for each file). A change between a file and
/// a symbolic link or a gitlink is written as a deletion and a creation,
/// as git's `run_diff` splits it, and a directory's (`Change.isDirectory`)
/// is passed over, as `diff_flush_patch` passes it. In colour, with
/// `Options.color_moved`, the lines that moved are found over every file of
/// the diff.
pub fn unified(
    gpa: Allocator,
    io: Io,
    w: *Io.Writer,
    inputs: UnifiedInputs,
    options: Options,
) UnifiedError!void {
    var recorder: ?paint.Recorder = if (movedWanted(options)) .init(gpa, options.color_moved, options.color_moved_ws) else null;
    defer if (recorder) |*r| r.deinit();
    const r: ?*paint.Recorder = if (recorder) |*r| r else null;
    const out = if (r) |rec| &rec.painted.writer else w;
    var file: UnifiedFile = .{ .inputs = inputs, .out = out, .recorder = r };
    if (inputs.headers) |headers| {
        const items = try listed(gpa, inputs.changes, headers);
        defer gpa.free(items);
        for (items) |item| file.write(gpa, io, item, options) catch |err| return recorded(r, err);
    } else for (inputs.changes) |change| file.write(gpa, io, .{ .change = change }, options) catch |err| return recorded(r, err);
    if (r) |rec| try rec.finish(w);
}

/// What `unified` writes each file with, and how many have gone to an
/// external program.
const UnifiedFile = struct {
    inputs: UnifiedInputs,
    out: *Io.Writer,
    recorder: ?*paint.Recorder,
    counter: usize = 0,

    fn write(f: *UnifiedFile, gpa: Allocator, io: Io, item: Listed, options: Options) UnifiedError!void {
        const change = switch (item) {
            .change => |c| c,
            .headers_only => |path| return writeHeadersOnly(gpa, f.out, f.inputs.headers.?, path, options),
        };
        if (change.isDirectory()) return;
        if (try externalCommand(gpa, io, f.inputs, change)) |command| {
            f.counter += 1;
            return writeExternal(gpa, io, f.inputs, .{ .command = command, .change = change, .counter = f.counter }, f.out, options);
        }
        // git's `run_diff_cmd` for a pair without sides: the name as it
        // is, unquoted.
        if (change.status == .unmerged) return f.out.print("* Unmerged path {s}\n", .{shownPath(options, change.path())});
        return writeChange(gpa, io, f.inputs, change, f.out, options, f.recorder);
    }
};

/// One file of a patch: a change, or a path only `UnifiedInputs.headers`
/// names.
const Listed = union(enum) {
    change: Change,
    headers_only: []const u8,

    /// The path git files the item's headers under, and sorts by: the old
    /// one where there is one.
    fn key(l: Listed) []const u8 {
        return switch (l) {
            .change => |c| if (c.old) |o| o.path else c.path(),
            .headers_only => |path| path,
        };
    }

    fn lessThan(_: void, a: Listed, b: Listed) bool {
        return std.mem.order(u8, a.key(), b.key()) == .lt;
    }
};

/// The files of a patch with headers in the order they are written:
/// `changes` and the paths only the headers name, sorted as git's
/// `create_filepairs_for_header_only_notifications` sorts them. The list
/// is `gpa`'s.
fn listed(gpa: Allocator, changes: []const Change, headers: []const PathHeader) Allocator.Error![]Listed {
    var out: std.ArrayList(Listed) = .empty;
    errdefer out.deinit(gpa);
    for (changes) |c| try out.append(gpa, .{ .change = c });
    for (headers) |h| {
        const known = for (out.items) |item| {
            if (std.mem.eql(u8, item.key(), h.path)) break true;
        } else false;
        if (!known) try out.append(gpa, .{ .headers_only = h.path });
    }
    try sorting.stable(Listed, gpa, out.items, {}, Listed.lessThan);
    return out.toOwnedSlice(gpa);
}

/// Whether a patch is recorded for its moved lines: git looks for them
/// only in colour.
fn movedWanted(options: Options) bool {
    return options.color_moved != .no and options.colors != null and options.word_diff == .none;
}

/// An error from writing into a recorder, whose writer fails only when its
/// allocator does.
fn recorded(r: ?*paint.Recorder, err: anytype) @TypeOf(err) {
    if (r != null and err == error.WriteFailed) return error.OutOfMemory;
    return err;
}

/// The external program a change goes to, as git's `run_diff_cmd` picks
/// it: the command of the driver its old path names (by the attribute
/// alone), else `External.command`; `null` for a patch.
fn externalCommand(gpa: Allocator, io: Io, inputs: UnifiedInputs, change: Change) UnifiedError!?driver_mod.Command {
    const ext = inputs.external orelse return null;
    var lookup: std.heap.ArenaAllocator = .init(gpa);
    defer lookup.deinit();
    const path = if (change.old) |o| o.path else change.path();
    if (try inputs.drivers.ofPath(lookup.allocator(), io, path)) |d| {
        if (try d.command(inputs.drivers.config)) |command| return command;
    }
    return ext.command;
}

/// One change given to an external program.
const ExternalChange = struct { command: driver_mod.Command, change: Change, counter: usize };

/// git's `run_external_diff` for one change: never split by a change of
/// kind, its names stripped as the patch's are, and for a rename or a copy
/// the metadata lines without colour.
fn writeExternal(gpa: Allocator, io: Io, inputs: UnifiedInputs, ec: ExternalChange, w: *Io.Writer, options: Options) UnifiedError!void {
    const change = ec.change;
    // An unmerged path goes to the program by its name alone.
    const old = if (change.status == .unmerged) null else change.old;
    const new = change.new;
    const name = shownPath(options, if (old) |o| o.path else change.path());
    const other: ?[]const u8 = if (old != null and new != null and !std.mem.eql(u8, old.?.path, new.?.path)) shownPath(options, new.?.path) else null;
    var metainfo: std.Io.Writer.Allocating = .init(gpa);
    defer metainfo.deinit();
    if (other != null) try writeMetainfo(gpa, io, inputs, change, &metainfo.writer, options);
    const side = struct {
        fn of(entry: ?Entry) ?external_mod.Side {
            const e = entry orelse return null;
            return .{ .path = e.path, .oid = e.oid, .mode = e.mode };
        }
    }.of;
    try external_mod.run(inputs.external.?, gpa, io, .{
        .command = ec.command,
        .db = inputs.db,
        .attrs = inputs.drivers.attrs,
        .name = name,
        .other = other,
        .metainfo = if (metainfo.written().len != 0) metainfo.written() else null,
        .old = side(old),
        .new = side(new),
        .counter = ec.counter,
        .total = inputs.changes.len,
    }, w);
}

/// git's `fill_metainfo` without colour, for a rename or a copy: the
/// similarity and the names, then where the objects differ the `index`
/// line, in full under `binary_patches` when a side is binary.
fn writeMetainfo(gpa: Allocator, io: Io, inputs: UnifiedInputs, change: Change, w: *Io.Writer, options: Options) UnifiedError!void {
    const old = change.old.?;
    const new = change.new.?;
    const word = if (change.status == .copied) "copy" else "rename";
    const from = try labels.quoteTwo(gpa, "", shownPath(options, old.path), options.quote_path);
    defer gpa.free(from);
    const to = try labels.quoteTwo(gpa, "", shownPath(options, new.path), options.quote_path);
    defer gpa.free(to);
    try w.print("similarity index {d}%\n{s} from {s}\n{s} to {s}\n", .{ change.similarity, word, from, word, to });
    if (old.oid.eql(new.oid)) return;
    var full = options.full_index;
    if (options.binary_patches and !full) {
        var pair: FilePair = undefined;
        try pair.init(gpa, io, .{ .db = inputs.db, .drivers = inputs.drivers, .by_size = bySize(options) }, .{ .old = old, .new = new });
        defer pair.deinit();
        full = pair.binary;
    }
    var old_hex: [hash.max_hex_len]u8 = undefined;
    var new_hex: [hash.max_hex_len]u8 = undefined;
    var mode_buf: [6]u8 = undefined;
    try w.print("index {s}..{s}", .{
        try labels.abbreviated(io, inputs.db, old.oid, options.abbrev, full, &old_hex),
        try labels.abbreviated(io, inputs.db, new.oid, options.abbrev, full, &new_hex),
    });
    if (old.mode == new.mode) try w.print(" {s:0>6}", .{old.mode.text(&mode_buf)});
    try w.writeByte('\n');
}

fn writeChange(gpa: Allocator, io: Io, inputs: UnifiedInputs, change: Change, w: *Io.Writer, options: Options, r: ?*paint.Recorder) UnifiedError!void {
    const file: FileInputs = .{ .db = inputs.db, .drivers = inputs.drivers, .textconv = inputs.textconv, .change = change, .recorder = r, .headers = inputs.headers orelse &.{}, .lines = for (inputs.lines) |of| {
        if (change.new != null and std.mem.eql(u8, of.path, change.new.?.path)) break of.lines;
    } else null };
    if (change.old != null and change.new != null and typeChanged(change.old.?.mode, change.new.?.mode)) {
        try writeSide(gpa, io, inputs, file, w, options, change.old, null);
        return writeSide(gpa, io, inputs, file, w, options, null, change.new);
    }
    return writeSide(gpa, io, inputs, file, w, options, change.old, change.new);
}

/// One side pair of a change: a submodule's log or diff where both are
/// gitlinks or missing and `Options.submodule` asks for one, as git's
/// `builtin_diff` turns to `show_submodule_diff_summary` and
/// `show_submodule_inline_diff`; else its patch.
fn writeSide(gpa: Allocator, io: Io, inputs: UnifiedInputs, file: FileInputs, w: *Io.Writer, options: Options, old: ?Entry, new: ?Entry) UnifiedError!void {
    const gitlinks = (old == null or old.?.mode == .gitlink) and (new == null or new.?.mode == .gitlink) and (old != null or new != null);
    if (options.submodule == .short or !gitlinks) return writeFilePatch(gpa, io, file, w, options, old, new);
    const writer = inputs.submodules orelse return error.NoSubmoduleWriter;
    return writer.write(io, w, .{
        .path = (old orelse new.?).path,
        .old = if (old) |e| e.oid else null,
        .new = if (new) |e| e.oid else null,
        .options = &options,
    });
}

/// One change's patch: what `writeFilePatch` reads it from, and where its
/// moved lines are recorded.
const FileInputs = struct {
    db: *odb_mod.Odb,
    drivers: driver_mod.Drivers,
    textconv: ?*const textconv_mod.Textconv,
    change: Change,
    recorder: ?*paint.Recorder,
    headers: []const PathHeader,
    /// `UnifiedInputs.lines` of the change's path, where it is named there.
    lines: ?[]const LineRange,
};

/// Whether a patch decides a side past `core.bigFileThreshold` binary for
/// its size: yes, but under `binary_patches`, where git reads both sides
/// for the `index` line before it asks, unless a stat of the diff asked
/// first (`Options.after_stat`).
fn bySize(options: Options) bool {
    return !options.binary_patches or options.after_stat;
}

/// One file pair of a diff as git's `builtin_diff` compares it: each
/// side's bytes (a gitlink's commit as git's `Subproject commit` line), the
/// driver it takes (`driver.Drivers`, git's `diff_filespec_load_driver`),
/// its text -- the `textconv` program's where there is one and the driver
/// has it (`fill_textconv`; a side that is not there is never converted)
/// -- whether the pair is binary (a converted side never is), and what
/// starts its functions on the `@@` lines. `unified` writes a patch from
/// one; a caller with its own headers, as range-diff has, writes the body
/// with `unifiedBody`. It must not move once made.
pub const FilePair = struct {
    pub const Error = UnifiedError;

    gpa: Allocator,
    db: *odb_mod.Odb,
    config: ?*const config_mod.Config,
    arena: std.heap.ArenaAllocator,
    /// The bytes read from `db`, the object database allocator's.
    read: [2]?[]u8 = .{ null, null },
    /// Old and new: the driver each side takes.
    drivers: [2]driver_mod.Driver = undefined,
    /// Old and new: what is diffed, `""` for a side that is not there.
    texts: [2][]const u8 = .{ "", "" },
    /// Old and new: the bytes, which a binary patch is made of.
    bytes: [2][]const u8 = .{ "", "" },
    /// Old and new: each side's mode, `null` for one that is not there.
    modes: [2]?object.Mode = .{ null, null },
    converted: [2]bool = .{ false, false },
    binary: bool = false,
    /// Whether a side's bytes are binary, converted or not, which a binary
    /// patch's `index` line goes by (git's `fill_metainfo`).
    binary_bytes: bool = false,
    rule: ?driver_mod.Rule = null,
    /// Why a function pattern's search did not end, which `finish` reports.
    failed: ?SearchError = null,

    /// How a function pattern's search fails.
    pub const SearchError = error{PatternTooComplex} || Allocator.Error;

    /// Where a pair's sides are read and how they are converted.
    pub const Sources = struct {
        db: *odb_mod.Odb,
        drivers: driver_mod.Drivers = .{},
        textconv: ?*const textconv_mod.Textconv = null,
        /// Whether a side past `core.bigFileThreshold` is binary for its
        /// size (`Drivers.binary`), as git decides it before reading the
        /// side; `false` decides by the bytes, as git does once it has
        /// read both sides for a binary patch's `index` line.
        by_size: bool = true,
        /// Whether the bytes of a side that is binary for its size are
        /// wanted, as a binary patch wants them; `false` leaves them unread
        /// and `FilePair.bytes` empty.
        read_binary: bool = true,
        /// Old and new: the bytes of a side `db` does not hold, a file of
        /// the working tree as it would be stored. The pair borrows them.
        given: [2]?[]const u8 = .{ null, null },
    };

    /// Old and new, either absent for a creation or a deletion.
    pub const Sides = struct { old: ?Entry, new: ?Entry };

    pub fn init(pair: *FilePair, gpa: Allocator, io: Io, sources: Sources, sides: Sides) UnifiedError!void {
        pair.* = .{ .gpa = gpa, .db = sources.db, .config = sources.drivers.config, .arena = .init(gpa) };
        errdefer pair.deinit();
        const a = pair.arena.allocator();
        for ([_]?Entry{ sides.old, sides.new }, 0..) |entry, i| {
            const file: ?driver_mod.Drivers.File = if (entry) |e| .{ .path = e.path, .mode = e.mode } else null;
            pair.drivers[i] = try sources.drivers.of(a, io, file);
            const e = entry orelse continue;
            pair.modes[i] = e.mode;
            const conversion = if (sources.textconv != null) try pair.drivers[i].conversion(pair.config) else null;
            if (e.mode == .gitlink) {
                var buf: [labels.gitlink_text_max]u8 = undefined;
                pair.bytes[i] = try a.dupe(u8, labels.gitlinkText(&buf, e.oid));
            } else if (sources.given[i]) |bytes| {
                pair.bytes[i] = bytes;
            } else {
                const whole = conversion != null or !sources.by_size or sources.read_binary;
                const limit = if (whole) std.math.maxInt(u64) else try sources.drivers.binaryPast(pair.drivers[i]);
                pair.read[i] = try input.object(io, sources.db, e.oid, limit) orelse {
                    pair.binary = true;
                    pair.binary_bytes = true;
                    continue;
                };
                pair.bytes[i] = pair.read[i].?;
            }
            pair.texts[i] = pair.bytes[i];
            const c = conversion orelse continue;
            pair.texts[i] = try sources.textconv.?.convert(a, io, .{ .conversion = c, .path = e.path, .blob = e.oid, .bytes = pair.bytes[i] });
            pair.converted[i] = true;
        }
        for (0..2) |i| {
            const binary = if (sources.by_size) try sources.drivers.binary(pair.drivers[i], pair.bytes[i]) else try pair.drivers[i].isBinary(pair.config, pair.bytes[i]);
            if (!binary) continue;
            pair.binary_bytes = true;
            if (!pair.converted[i]) pair.binary = true;
        }
        if (!pair.binary) try checkTextSize(pair.texts[0], pair.texts[1]);
    }

    pub fn deinit(pair: *FilePair) void {
        for (pair.read) |r| if (r) |bytes| pair.db.allocator().free(bytes);
        if (pair.rule) |*rule| rule.deinit();
        pair.arena.deinit();
        pair.* = undefined;
    }

    /// Whether git writes nothing at all for the pair, not even its
    /// headers: a change it need not announce -- no file made or removed,
    /// no mode moved, no rename or copy -- is written only with a hunk,
    /// which sides that convert to the same text have none of (git's
    /// `must_show_header`).
    pub fn silent(pair: *const FilePair, status: Status) bool {
        if (pair.binary or !(pair.converted[0] or pair.converted[1])) return false;
        if (!std.mem.eql(u8, pair.texts[0], pair.texts[1])) return false;
        const old = pair.modes[0] orelse return false;
        const new = pair.modes[1] orelse return false;
        return old == new and status != .renamed and status != .copied;
    }

    /// The function lines of the `@@` lines: the old side's driver's
    /// pattern, else the new side's (git's `diff_funcname_pattern`);
    /// `null` for git's default rule.
    pub fn functionLine(pair: *FilePair) driver_mod.Error!?FunctionLine {
        if (pair.rule == null) {
            for (pair.drivers) |d| {
                var rule = try driver_mod.Rule.init(pair.gpa, pair.config, d.name());
                if (rule.hasPattern()) {
                    pair.rule = rule;
                    break;
                }
                rule.deinit();
            } else return null;
        }
        return .{ .driver = pair };
    }

    /// The word regex of the drivers: the old side's, else the new side's
    /// (git's `userdiff_word_regex`), `null` for neither.
    pub fn wordRegex(pair: *const FilePair) ?[]const u8 {
        return pair.drivers[0].wordRegex(pair.config) orelse pair.drivers[1].wordRegex(pair.config);
    }

    /// Whether every function line was looked for: a search past the
    /// matcher's budget is `error.PatternTooComplex`, and one there was no
    /// memory for `error.OutOfMemory`, after the body that went on without
    /// it.
    pub fn finish(pair: *const FilePair) SearchError!void {
        if (pair.failed) |err| return err;
    }

    /// A search that fails shows no text, and `finish` reports it.
    fn findFunction(pair: *FilePair, line: []const u8) ?[]const u8 {
        return pair.rule.?.heading(line) catch |err| {
            pair.failed = err;
            return null;
        };
    }
};

/// One file pair's patch, either side absent for a creation or a deletion.
fn writeFilePatch(gpa: Allocator, io: Io, inputs: FileInputs, w: *Io.Writer, options: Options, old: ?Entry, new: ?Entry) UnifiedError!void {
    const db = inputs.db;
    const change = inputs.change;
    const colors = options.colors;
    const fully = options.quote_path;
    const old_path = shownPath(options, (old orelse new.?).path);
    const new_path = shownPath(options, (new orelse old.?).path);
    const old_name = try labels.quoteTwo(gpa, options.prefixes.src, old_path, fully);
    defer gpa.free(old_name);
    const new_name = try labels.quoteTwo(gpa, options.prefixes.dst, new_path, fully);
    defer gpa.free(new_name);

    const old_oid = if (old) |e| e.oid else Oid.zero(db.objectFormat());
    const new_oid = if (new) |e| e.oid else Oid.zero(db.objectFormat());
    const header: Header = .{ .old_name = old_name, .new_name = new_name, .old_path = old_path, .new_path = new_path, .old = old, .new = new, .change = change, .says_renamed = inputs.lines == null and (change.status == .renamed or change.status == .copied), .quote_fully = fully, .headers = inputs.headers };
    if (old_oid.eql(new_oid)) {
        // Only the mode moved: git prints no index line and no hunks.
        return writeHeader(gpa, w, colors, header);
    }

    var pair: FilePair = undefined;
    try pair.init(gpa, io, .{ .db = db, .drivers = inputs.drivers, .textconv = inputs.textconv, .by_size = bySize(options), .read_binary = options.binary_patches }, .{ .old = old, .new = new });
    defer pair.deinit();
    const binary = pair.binary;
    const texts: Texts = .{ .old = pair.texts[0], .new = pair.texts[1] };
    var differ: parallax.Differ = .init(gpa);
    defer differ.deinit();
    const chosen = try options.ofDriver(pair.arena.allocator(), io, inputs.drivers, change);
    const lines: ?parallax.Diff = if (binary) null else try changedLines(&differ, io, texts, chosen);
    // Sides that convert to one text, or differ in whitespace or lines not
    // looked at, have no hunk.
    if (lines) |found| if (!mustShowHeader(header) and !try hasHunk(found, chosen, inputs.lines)) return;
    try writeHeader(gpa, w, colors, header);

    // The mode is on the index line only when it did not change and the
    // file was neither created nor removed; otherwise it is on its own line
    // above. A binary patch names its objects in full, which `git apply`
    // checks, and so under `--binary` does the patch of a binary file's
    // converted text.
    const full = options.full_index or (options.binary_patches and pair.binary_bytes);
    var new_mode_buf: [6]u8 = undefined;
    var old_hex: [hash.max_hex_len]u8 = undefined;
    var new_hex: [hash.max_hex_len]u8 = undefined;
    const same_mode = old != null and new != null and old.?.mode == new.?.mode;
    try paint.writeMeta(w, colors, "index {s}..{s}{s}{s}", .{
        try labels.abbreviated(io, db, old_oid, options.abbrev, full, &old_hex),
        try labels.abbreviated(io, db, new_oid, options.abbrev, full, &new_hex),
        if (same_mode) " " else "",
        if (same_mode) new.?.mode.text(&new_mode_buf) else "",
    });

    const old_label = if (old == null) "/dev/null" else old_name;
    const new_label = if (new == null) "/dev/null" else new_name;
    if (binary) {
        if (options.binary_patches) {
            try binarypatch.write(gpa, w, pair.bytes[0], pair.bytes[1]);
        } else try w.print("Binary files {s} and {s} differ\n", .{ old_label, new_label });
        return;
    }

    var body_options = options;
    // A symbolic link is a line without its ending, which is no news.
    if (new) |entry| if (entry.mode == .symlink) {
        body_options.whitespace_rule &= ~whitespace.incomplete_line;
    };
    if (options.function_line == null and (options.function_context_names or options.function_context)) body_options.function_line = try pair.functionLine();
    const word_regex = if (options.word_diff == .none) null else options.word_regex orelse pair.wordRegex() orelse options.configured_word_regex;
    try writeBody(true, gpa, io, w, .{ .texts = texts, .diff = lines.? }, body_options, .{ .files = .{ .old = old_label, .new = new_label }, .recorder = inputs.recorder, .word_regex = word_regex, .lines = inputs.lines });
    try pair.finish();
}

/// The lines a file's patch starts with, before its `index` line.
const Header = struct {
    old_name: []const u8,
    new_name: []const u8,
    old_path: []const u8,
    new_path: []const u8,
    old: ?Entry,
    new: ?Entry,
    change: Change,
    /// Whether it says that the file was renamed or copied and how much of
    /// it stayed, which git does not where only some lines are asked for.
    says_renamed: bool,
    quote_fully: bool,
    /// `UnifiedInputs.headers`, those filed under the change's path written.
    headers: []const PathHeader,
};

fn writeHeader(gpa: Allocator, w: *Io.Writer, colors: ?*const Colors, h: Header) UnifiedError!void {
    const old_name = h.old_name;
    const new_name = h.new_name;
    const old_path = h.old_path;
    const new_path = h.new_path;
    const old = h.old;
    const new = h.new;
    const change = h.change;
    const fully = h.quote_fully;
    try paint.writeMeta(w, colors, "diff --git {s} {s}", .{ old_name, new_name });

    var old_mode_buf: [6]u8 = undefined;
    var new_mode_buf: [6]u8 = undefined;
    if (old == null) {
        try paint.writeMeta(w, colors, "new file mode {s}", .{new.?.mode.text(&new_mode_buf)});
    } else if (new == null) {
        try paint.writeMeta(w, colors, "deleted file mode {s}", .{old.?.mode.text(&old_mode_buf)});
    } else {
        if (old.?.mode != new.?.mode) {
            try paint.writeMeta(w, colors, "old mode {s}", .{old.?.mode.text(&old_mode_buf)});
            try paint.writeMeta(w, colors, "new mode {s}", .{new.?.mode.text(&new_mode_buf)});
        }
        if (h.says_renamed) {
            const word = if (change.status == .renamed) "rename" else "copy";
            try paint.writeMeta(w, colors, "similarity index {d}%", .{change.similarity});
            const from = try labels.quoteTwo(gpa, "", old_path, fully);
            defer gpa.free(from);
            const to = try labels.quoteTwo(gpa, "", new_path, fully);
            defer gpa.free(to);
            try paint.writeMeta(w, colors, "{s} from {s}", .{ word, from });
            try paint.writeMeta(w, colors, "{s} to {s}", .{ word, to });
        }
    }
    try writePathHeaders(w, colors, h.headers, (change.old orelse change.new.?).path);
}

/// git's `must_show_header`: whether the file is written though none of
/// its lines is, as one made, removed, renamed, copied or changed in mode
/// is.
fn mustShowHeader(h: Header) bool {
    const old = h.old orelse return true;
    const new = h.new orelse return true;
    if (old.mode != new.mode or h.says_renamed) return true;
    return hasHeaders(h.headers, h.change);
}

/// Whether `headers` has any for `change`'s path, which git then always
/// writes the file for (`must_show_header`).
fn hasHeaders(headers: []const PathHeader, change: Change) bool {
    const key = (change.old orelse change.new.?).path;
    for (headers) |h| {
        if (std.mem.eql(u8, h.path, key)) return true;
    }
    return false;
}

/// The headers filed under `path`, a line each, as git's
/// `add_formatted_header` writes them.
fn writePathHeaders(w: *Io.Writer, colors: ?*const Colors, headers: []const PathHeader, path: []const u8) Io.Writer.Error!void {
    for (headers) |h| {
        if (!std.mem.eql(u8, h.path, path)) continue;
        var rest = h.text;
        while (rest.len != 0) {
            const end = std.mem.findScalar(u8, rest, '\n') orelse rest.len;
            try paint.writeMeta(w, colors, "{s}", .{rest[0..end]});
            rest = if (end < rest.len) rest[end + 1 ..] else "";
        }
    }
}

/// A path only the headers name: its `diff --git` line and its headers,
/// as git writes the pair it makes for them.
fn writeHeadersOnly(gpa: Allocator, w: *Io.Writer, headers: []const PathHeader, path: []const u8, options: Options) UnifiedError!void {
    const shown = shownPath(options, path);
    const old_name = try labels.quoteTwo(gpa, options.prefixes.src, shown, options.quote_path);
    defer gpa.free(old_name);
    const new_name = try labels.quoteTwo(gpa, options.prefixes.dst, shown, options.quote_path);
    defer gpa.free(new_name);
    try paint.writeMeta(w, options.colors, "diff --git {s} {s}", .{ old_name, new_name });
    try writePathHeaders(w, options.colors, headers, path);
}

/// A path as a patch's headers name it: under `Options.relative_to`, from
/// that directory, as git's `strip_prefix` names it.
fn shownPath(options: Options, path: []const u8) []const u8 {
    return if (std.mem.startsWith(u8, path, options.relative_to)) path[options.relative_to.len..] else path;
}

/// The `---` and `+++` names a patch body is written under, quoted.
const FileNames = struct { old: []const u8, new: []const u8 };

/// Errors from `unifiedBody`.
pub const UnifiedBodyError = Self.TextError || Io.Writer.Error;

/// Errors from a word diff, which `unified` writes.
pub const WordDiffError = UnifiedBodyError || words.Error || error{
    /// A word regex that does not compile, which git dies on.
    InvalidWordRegex,
};

/// The two texts a body compares.
pub const Texts = struct { old: []const u8, new: []const u8 };

/// Append the `@@` hunks for two blobs, with no `diff --git` header.
///
/// This is what a caller that wants only the body asks for, and what
/// `unified` uses. Context lines are the new side's, as git prints them,
/// which shows where a whitespace option lets the two differ. Moved lines
/// are found within the body, a diff of one file. The line diff ends with
/// `error.Canceled` once the task `io` runs is canceled.
pub fn unifiedBody(
    gpa: Allocator,
    io: Io,
    w: *Io.Writer,
    texts: Texts,
    options: Options,
) UnifiedBodyError!void {
    var recorder: ?paint.Recorder = if (movedWanted(options)) .init(gpa, options.color_moved, options.color_moved_ws) else null;
    defer if (recorder) |*r| r.deinit();
    const r: ?*paint.Recorder = if (recorder) |*r| r else null;
    var differ: parallax.Differ = .init(gpa);
    defer differ.deinit();
    try checkTextSize(texts.old, texts.new);
    const body: Body = .{ .texts = texts, .diff = try changedLines(&differ, io, texts, options) };
    writeBody(false, gpa, io, if (r) |rec| &rec.painted.writer else w, body, options, .{ .recorder = r }) catch |err| return recorded(r, err);
    if (r) |rec| try rec.finish(w);
}

/// What a body is written with besides its options: the `---` and `+++`
/// lines' names, where the removed and added lines are recorded, and the
/// word diff's regex text.
const BodyExtras = struct {
    files: ?FileNames = null,
    recorder: ?*paint.Recorder = null,
    word_regex: ?[]const u8 = null,
    lines: ?[]const LineRange = null,
};

/// Two texts and the diff of their lines.
const Body = struct { texts: Texts, diff: parallax.Diff };

/// The hunks, under `---` and `+++` lines naming `files` where there are
/// any, painted where `options` has colours, or with `words` as a word
/// diff where `options` asks; the removed and added lines recorded in
/// `recorder` where there is one.
fn writeBody(comptime words_allowed: bool, gpa: Allocator, io: Io, w: *Io.Writer, body: Body, options: Options, extras: BodyExtras) (if (words_allowed) WordDiffError else UnifiedBodyError)!void {
    const files = extras.files;
    const recorder = extras.recorder;
    const texts = body.texts;
    const diff = body.diff;
    const word_diff = words_allowed and options.word_diff != .none;
    var own_painter: ?paint.Painter = if (options.colors != null or options.diff_of_patches != null or word_diff)
        .init(options.colors, options.whitespace_rule, options.ws_error_highlight, options.diff_of_patches, texts.old, texts.new)
    else
        null;
    // A recorded painter lives in the recorder, which replays its lines.
    const painter: ?*paint.Painter = if (own_painter) |*p|
        (if (recorder) |r| try r.addPainter(p.*) else p)
    else
        null;
    // The names as the `---` and `+++` lines write them; plain, a name with
    // a space gets a tab after it, for GNU patch, which a painter writes
    // itself outside the colour.
    var names: [2][]const u8 = .{ "", "" };
    defer for (names) |n| gpa.free(n);
    if (files) |f| for ([_][]const u8{ f.old, f.new }, &names) |name, *out| {
        const tab = painter == null and std.mem.findScalar(u8, name, ' ') != null;
        out.* = try std.mem.concat(gpa, u8, &.{ name, if (tab) "\t" else "" });
    };
    const unified_options: parallax.UnifiedOptions = .{
        .hunks = options.grouping(),
        .function_names = options.function_context_names,
        .files = if (files != null) .{ .old = names[0], .new = names[1] } else null,
        .suppress_blank_empty = options.suppress_blank_empty,
    };
    if (words_allowed) {
        if (word_diff) {
            try writeWords(gpa, io, w, .{ .diff = diff, .options = unified_options, .painter = painter.?, .lines = extras.lines }, options, extras.word_regex);
            return IgnoredLines.finish(options.ignored_lines);
        }
    }
    try writeHunks(w, diff, unified_options, extras.lines, Lines{ .options = &options, .painter = painter });
    try IgnoredLines.finish(options.ignored_lines);
}

/// Every hunk, or with `lines` theirs.
fn writeHunks(w: *Io.Writer, found: parallax.Diff, options: parallax.UnifiedOptions, lines: ?[]const LineRange, context: anytype) parallax.WriteError(@TypeOf(context))!void {
    return if (lines) |only| clipped.write(w, found, options, only, context) else parallax.writeUnified(w, found, options, context);
}

/// `paint.Painter`, named where a `paint` method would hide the module.
const PatchPainter = paint.Painter;

/// What parallax's unified writer asks of each line: the function lines by
/// the caller's rule, git's default where there is none, the lines whose
/// changes start no hunk, and the lines through the painter where there is
/// one.
const Lines = struct {
    options: *const Options,
    painter: ?*PatchPainter = null,

    pub fn heading(l: Lines, line: []const u8) ?[]const u8 {
        return FunctionLine.heading(l.options.function_line, line);
    }

    pub fn ignore(l: Lines, line: []const u8) bool {
        return IgnoredLines.matches(l.options.ignored_lines, line);
    }

    pub fn paint(l: Lines, w: *Io.Writer, line: parallax.UnifiedLine) Io.Writer.Error!void {
        if (l.painter) |p| return p.write(w, line);
        return parallax.writeLine(w, line);
    }
};

/// The unified writer's lines under a word diff: the content lines' words
/// through `words.Painter`, which hands it the rest.
const WordLines = struct {
    options: *const Options,
    painter: *words.Painter,

    pub fn heading(l: WordLines, line: []const u8) ?[]const u8 {
        return FunctionLine.heading(l.options.function_line, line);
    }

    pub fn ignore(l: WordLines, line: []const u8) bool {
        return IgnoredLines.matches(l.options.ignored_lines, line);
    }

    pub fn paint(l: WordLines, w: *Io.Writer, line: parallax.UnifiedLine) words.Error!void {
        return l.painter.write(w, line);
    }
};

/// A diff to write as a word diff, and how: the unified writer's options
/// and the painter of the file and hunk lines.
const WordBody = struct {
    diff: parallax.Diff,
    options: parallax.UnifiedOptions,
    painter: *paint.Painter,
    lines: ?[]const LineRange,
};

/// The hunks as a word diff: the file and hunk lines by `body`'s painter,
/// the content lines' words by `words.Painter`.
fn writeWords(gpa: Allocator, io: Io, w: *Io.Writer, body: WordBody, options: Options, word_regex: ?[]const u8) WordDiffError!void {
    var regex: ?ere.Regex = if (word_regex) |text|
        ere.Regex.compile(gpa, text, .{ .syntax = .extended, .newline = true }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.InvalidWordRegex,
        }
    else
        null;
    defer if (regex) |*re| re.deinit();
    var painter: words.Painter = .{
        .gpa = gpa,
        .io = io,
        .style = options.word_diff,
        .regex = if (regex) |*re| re else null,
        .colors = options.colors,
        .inner = body.painter,
    };
    defer painter.deinit();
    try writeHunks(w, body.diff, body.options, body.lines, WordLines{ .options = &options, .painter = &painter });
    try painter.finish(w);
}

test "a unified body matches the shape git prints" {
    const gpa = std.testing.allocator;
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try unifiedBody(
        gpa,
        std.testing.io,
        &out.writer,
        .{ .old = "one\ntwo\nthree\nfour\nfive\n", .new = "one\ntwo\nTHREE\nfour\nfive\n" },
        .{},
    );
    try std.testing.expectEqualStrings(
        "@@ -1,5 +1,5 @@\n one\n two\n-three\n+THREE\n four\n five\n",
        out.written(),
    );
}

test "the enclosing line on a hunk header is cut at eighty bytes, as xdiff's buffer cuts it" {
    const gpa = std.testing.allocator;
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    const long = "function_with_a_very_long_name_that_goes_on(int first_argument, int second_argument, int third)";
    try unifiedBody(gpa, std.testing.io, &out.writer, .{ .old = long ++ "\n1\n2\n3\n4\n5\n6\nx\n", .new = long ++ "\n1\n2\n3\n4\n5\n6\ny\n" }, .{});
    // `git diff --no-index` prints the same header for these two files
    try std.testing.expect(std.mem.startsWith(u8, out.written(), "@@ -5,4 +5,4 @@ " ++ long[0..80] ++ "\n"));
}

test "an empty range is printed the way a unified diff prints it" {
    const gpa = std.testing.allocator;
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try unifiedBody(gpa, std.testing.io, &out.writer, .{ .old = "", .new = "added\n" }, .{});
    try std.testing.expectEqualStrings("@@ -0,0 +1 @@\n+added\n", out.written());

    out.clearRetainingCapacity();
    try unifiedBody(gpa, std.testing.io, &out.writer, .{ .old = "gone\n", .new = "" }, .{});
    try std.testing.expectEqualStrings("@@ -1 +0,0 @@\n-gone\n", out.written());
}

test "a missing final newline is marked" {
    const gpa = std.testing.allocator;
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try unifiedBody(gpa, std.testing.io, &out.writer, .{ .old = "one\n", .new = "one" }, .{});
    try std.testing.expect(std.mem.find(u8, out.written(), "\\ No newline at end of file") != null);
}

test "the binary rule is the diff one" {
    try std.testing.expect(isBinary("a\x00b"));
    try std.testing.expect(!isBinary("a\rb"));
}

test "a text over Git's byte limit is refused, and a binary file of any length is binary" {
    // The binary rule looks at the bytes that are here and no further, and
    // the limit is a length, asked before the text is read.
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const text: [attributes.first_few_bytes]u8 = @splat('a');
    const nuls: [attributes.first_few_bytes]u8 = @splat(0);
    const text_start: [*]const u8 = &text;
    const nuls_start: [*]const u8 = &nuls;
    const long_text = text_start[0 .. max_text_bytes + 1];
    const long_binary = nuls_start[0 .. max_text_bytes + 1];
    try expect.failure(error.InputTooLarge, blobNumStat(gpa, io, long_text, "", .{}));
    try expect.failure(error.InputTooLarge, blobNumStat(gpa, io, "", long_text, .{}));
    try std.testing.expect((try blobNumStat(gpa, io, long_binary, "", .{})).binary);
    try std.testing.expect((try blobNumStat(gpa, io, long_text, long_binary, .{})).binary);
}
