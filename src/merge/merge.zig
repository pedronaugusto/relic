//! Three-way merges of blob contents and trees.
//!
//! The blob merge is git's `ll_merge` on parallax's, xdiff's decision for decision. The
//! tree merge here is stage-only by default: every path both sides changed
//! differently is left at stages 1, 2 and 3, which is not what any git
//! command does, and is for a caller that wants to decide every path
//! itself. With `content_merge` it is git's merge, `ort.zig`'s: renames
//! followed, files merged, conflicts recorded as git records them.

const ErrorNamespace = @This();
const Self = @This();

// The modules relic's API puts under this one, as `relic.merge.<name>`.
const ort = @import("ort.zig");

const std = @import("std");
const expect = @import("shakedown").expect;
const aegis = @import("aegis");
const shakedown = @import("shakedown");
const repeat = shakedown.corpus.repeat;
const Allocator = std.mem.Allocator;
const Io = std.Io;

const hash = @import("../hash/hash.zig");
const object = @import("../object/object.zig");
const odb_mod = @import("../odb/odb.zig");
const index_mod = @import("../index/index.zig");
const attributes = @import("../patterns.zig").attributes;
const blob_merge = @import("blob_merge.zig");
const order = @import("../text.zig").order;

const Oid = hash.Oid;

/// Errors from a merge.
pub const Error = error{
    /// A tree entry pointed at something that is not a tree.
    NotATree,
    /// The trees nest deeper than `Odb.maxTreeDepth`.
    TreeTooDeep,
} || ort.Error || attributes.Error || Allocator.Error || odb_mod.Error || object.TreeParseError || index_mod.Index.AddError ||
    object.Tree.Builder.AddError || index_mod.ReadError;

/// A content merge refuses data git classifies as binary.
pub const BlobError = blob_merge.BlobError;
/// Which conflict body to write: `merge.conflictStyle`, parallax's.
pub const ConflictStyle = blob_merge.ConflictStyle;
/// The style a `merge.conflictStyle` value names.
pub const parseConflictStyle = blob_merge.parseConflictStyle;
/// `merge.conflictStyle` as git's merging commands read it.
pub const configuredStyle = blob_merge.configuredStyle;
/// What a conflict becomes: markers, one side, or both, parallax's.
pub const Resolve = blob_merge.Resolve;
/// How far conflicts are narrowed, parallax's.
pub const Level = blob_merge.Level;
/// The words after the markers.
pub const Labels = blob_merge.Labels;
/// Options for a blob merge.
pub const BlobOptions = blob_merge.BlobOptions;
/// The owned bytes produced by a blob merge.
pub const BlobResult = blob_merge.BlobResult;
/// Merge `ours` and `theirs` against `ancestor`, as git's `ll_merge` does.
pub const Sides = blob_merge.Sides;
pub const blobs = blob_merge.blobs;
/// Where a refusal writes the path that caused it.
pub const Blocked = ort.Blocked;

/// One side's view of a path.
pub const Side = struct {
    mode: object.Mode,
    oid: Oid,
};

/// A path both sides changed differently.
pub const Conflict = struct {
    /// Owned by the result.
    path: []const u8,
    /// Absent when the path was added on both sides.
    base: ?Side,
    /// Absent when our side deleted it.
    ours: ?Side,
    /// Absent when their side deleted it.
    theirs: ?Side,
    kind: Kind,
    /// What git leaves in the working tree for the path, and records in
    /// `AUTO_MERGE`, when content merging was requested: the conflict-marked
    /// blob, the surviving side of a modify/delete, our side where nothing
    /// could be merged. `null` where the merged tree has nothing there, and
    /// in a stage-only merge.
    result: ?Side = null,

    /// Which stages the index holds for the path -- the shapes `git status`
    /// names, from `UU` to `DD`.
    pub const Kind = enum {
        /// Stages 1, 2 and 3: both sides changed it. `UU`.
        both_modified,
        /// Stage 1 and one of 2 and 3: one side changed it and the other
        /// deleted it. `UD` and `DU`.
        modify_delete,
        /// Stages 2 and 3: both sides added it. `AA`.
        both_added,
        /// Stage 1 alone: both sides took it away, one of them by a rename
        /// the other does not share. `DD`.
        deleted_by_both,
        /// Stage 2 alone: ours put it there, and where it goes is the
        /// conflict. `AU`.
        added_by_ours,
        /// Stage 3 alone: theirs put it there. `UA`.
        added_by_theirs,

        /// The shape of these stages.
        pub fn of(base: bool, ours: bool, theirs: bool) Conflict.Kind {
            if (base and ours and theirs) return .both_modified;
            if (ours and theirs) return .both_added;
            if (base and (ours or theirs)) return .modify_delete;
            if (base) return .deleted_by_both;
            if (ours) return .added_by_ours;
            return .added_by_theirs;
        }
    };
};

/// What a merge produced.
pub const Result = struct {
    pub const Error = ErrorNamespace.Error;

    gpa: Allocator,
    /// The merged index: stage 0 for everything that reconciled, and stages
    /// 1, 2 and 3 for everything that did not. The caller owns it.
    index: index_mod.Index,
    arena: std.heap.ArenaAllocator.State,
    conflicts: []Conflict,
    /// The merged tree, conflict markers and moved-aside files included,
    /// when content merging was asked for: what git's merge leaves in the
    /// working tree.
    tree: ?Oid = null,
    /// What git's merge says about the paths it merged, when content
    /// merging was asked for.
    messages: []const ort.Message = &.{},
    /// Whether rename processing came out clean: `ort.Result.renames_clean`.
    renames_clean: bool = true,

    /// Whether the merge is clean: every path reconciled, and no rename
    /// conflict that leaves none conflicted.
    pub fn isClean(r: *const Result) bool {
        return r.renames_clean and r.conflicts.len == 0;
    }

    /// Release everything.
    pub fn deinit(r: *Result) void {
        r.index.deinit();
        var arena = r.arena.promote(r.gpa);
        arena.deinit();
        r.* = undefined;
    }
};

const Entries = std.StringHashMapUnmanaged(Side);

/// Options for a tree merge.
pub const TreeInputs = ort.TreeInputs;
pub const TreeOptions = struct {
    /// Merge as git's merge machinery does (`ort.zig`): renames followed,
    /// files content-merged, and every conflict -- file against directory,
    /// file against symlink, rename against rename -- resolved or recorded
    /// as git leaves it. Without it the merge is stage-only: every path
    /// both sides changed differently is left at stages 1, 2 and 3, which
    /// is not git's merge.
    content_merge: bool = false,
    /// The labels, conflict style, favoured side, line diff and overlooked
    /// whitespace of the content merges. Their marker size is a path's
    /// `conflict-marker-size` attribute, as git's merge reads it, and not
    /// `blob.marker_size`.
    blob: BlobOptions = .{ .algorithm = .histogram },
    /// The attributes that decide how a path is content-merged: `merge`
    /// (`-merge` and `merge=binary` keep our side as a conflict,
    /// `merge=union` keeps both, `merge=text` and an unknown name merge as
    /// text) and `conflict-marker-size`. git reads them from the working
    /// tree, and so does a caller that wants its answer.
    attributes: ?*attributes.Attrs = null,
    /// Where the `.gitattributes` files along a merged path are read from,
    /// into `attributes`, the first time a path under them is merged. Without
    /// it `attributes` is used as the caller loaded it.
    /// Its owner keeps it open for the merge.
    attributes_dir: ?aegis.own.Unowned(Io.Dir) = null,
    /// The names of the merge drivers `merge.<name>.driver` configures.
    /// Such a driver is a program; a path whose `merge` attribute names one
    /// is `error.UnsupportedMergeDriver`.
    configured_drivers: []const []const u8 = &.{},
    /// Everything else git's merge takes: renames, directory renames,
    /// submodules. Its labels and content options come from `blob` and
    /// the fields above.
    ort: ort.Options = .{},
};

/// Stage `ours` and `theirs` against their common ancestor `base`, and
/// merge nothing.
///
/// A path only one side changed takes that side; a path both changed the
/// same way takes it once; every other path is left at stages 1, 2 and 3,
/// contents unread, and so is a file where the merge leaves a directory of
/// its name. That is not what any git command does -- git's merge
/// follows renames and merges files, and `content_merge` asks for that --
/// but a caller that wants to decide every changed path itself starts
/// here. `base` may be `null`, which is what an unrelated-histories merge
/// looks like: every path that is in both sides and differs is a conflict.
/// `trees`, or with `options.content_merge` git's own merge of the three
/// (`ort.trees`): renames followed, files merged, conflicts recorded
/// as git records them.

//=========================================================================
// The merge git's commands make
//=========================================================================

/// `ort.trees`, its answer put in this file's shape: the merged tree's
/// files at stage 0 and each conflicted path at the stages git gives it.
fn contentMerge(
    gpa: Allocator,
    io: Io,
    db: *odb_mod.Odb,
    base: ?Oid,
    ours: Oid,
    theirs: Oid,
    options: TreeOptions,
) Error!Result {
    var ort_options = options.ort;
    ort_options.labels = options.blob.labels;
    ort_options.conflict_style = options.blob.conflict_style;
    ort_options.resolve = options.blob.resolve;
    ort_options.algorithm = options.blob.algorithm;
    ort_options.minimal = options.blob.minimal;
    ort_options.whitespace = options.blob.whitespace;
    ort_options.attributes = options.attributes;
    ort_options.attributes_dir = options.attributes_dir;
    ort_options.configured_drivers = options.configured_drivers;
    var merged = try ort.trees(gpa, io, db, .{ .base = base, .ours = ours, .theirs = theirs }, ort_options);
    defer merged.deinit();
    return fromOrt(gpa, io, db, &merged);
}

/// The index and conflicts of an `ort.Result`.
pub fn trees(gpa: Allocator, io: Io, db: *odb_mod.Odb, inputs: TreeInputs, options: TreeOptions) Self.Error!Result {
    const base = inputs.base;
    const ours = inputs.ours;
    const theirs = inputs.theirs;

    if (options.content_merge) return contentMerge(gpa, io, db, base, ours, theirs, options);

    var arena_instance: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena_instance.deinit();
    const arena = arena_instance.allocator();

    var base_entries: Entries = .empty;
    if (base) |oid| try flatten(arena, io, db, oid, "", &base_entries, 0);
    var our_entries: Entries = .empty;
    try flatten(arena, io, db, ours, "", &our_entries, 0);
    var their_entries: Entries = .empty;
    try flatten(arena, io, db, theirs, "", &their_entries, 0);

    var paths: std.ArrayList([]const u8) = .empty;
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    inline for (.{ &base_entries, &our_entries, &their_entries }) |set| {
        var it = set.keyIterator();
        while (it.next()) |key| {
            const slot = try seen.getOrPut(arena, key.*);
            if (!slot.found_existing) try paths.append(arena, key.*);
        }
    }
    order.bytes([]const u8, paths.items);

    var index: index_mod.Index = .initEmpty(gpa, db.objectFormat());
    errdefer index.deinit();
    var conflicts: std.ArrayList(Conflict) = .empty;
    // The directories the merge leaves something in. A path that stays a
    // file and is one of these is a conflict, whichever sides the two came
    // from: one path cannot be both.
    var directories: std.StringHashMapUnmanaged(void) = .empty;
    for (paths.items) |path| {
        const stays = switch (decide(base_entries.get(path), our_entries.get(path), their_entries.get(path))) {
            .take => |side| side != null,
            .conflict => true,
        };
        if (stays) try addDirectories(arena, &directories, path);
    }

    for (paths.items) |path| {
        const b = base_entries.get(path);
        const o = our_entries.get(path);
        const t = their_entries.get(path);
        switch (decide(b, o, t)) {
            .take => |taken| {
                const side = taken orelse continue;
                if (!directories.contains(path)) {
                    try stage(&index, path, side, 0);
                    continue;
                }
            },
            .conflict => {},
        }
        try conflicts.append(arena, .{
            .path = path,
            .base = b,
            .ours = o,
            .theirs = t,
            .kind = Conflict.Kind.of(b != null, o != null, t != null),
        });
        try stageAll(&index, path, b, o, t);
    }

    return .{
        .gpa = gpa,
        .index = index,
        .arena = arena_instance.state,
        .conflicts = conflicts.items,
    };
}

pub fn fromOrt(gpa: Allocator, io: Io, db: *odb_mod.Odb, merged: *const ort.Result) Self.Error!Result {
    var arena_instance: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena_instance.deinit();
    const arena = arena_instance.allocator();

    var files: Entries = .empty;
    try flatten(arena, io, db, merged.tree, "", &files, 0);
    var conflicted: std.StringHashMapUnmanaged(void) = .empty;
    var conflicts: std.ArrayList(Conflict) = .empty;
    var index: index_mod.Index = .initEmpty(gpa, db.objectFormat());
    errdefer index.deinit();
    for (merged.conflicted) |c| {
        const path = try arena.dupe(u8, c.path);
        try conflicted.put(arena, path, {});
        var sides: [3]?Side = .{ null, null, null };
        for (c.stages, 0..) |stage_entry, i| {
            const st = stage_entry orelse continue;
            // git's index takes a mode of nothing as a regular file.
            const mode = object.Mode.fromRaw(st.mode) catch .file;
            sides[i] = .{ .mode = mode, .oid = st.oid };
            try stage(&index, path, sides[i].?, @intCast(i + 1));
        }
        try conflicts.append(arena, .{
            .path = path,
            .base = sides[0],
            .ours = sides[1],
            .theirs = sides[2],
            .kind = Conflict.Kind.of(c.stages[0] != null, c.stages[1] != null, c.stages[2] != null),
            .result = files.get(path),
        });
    }
    // Every clean path at once: one at a time, in the map's order, each
    // would be an insertion into the middle of a sorted list.
    var clean: std.ArrayList(index_mod.Entry) = .empty;
    try clean.ensureTotalCapacity(arena, files.count());
    var it = files.iterator();
    while (it.next()) |entry| {
        if (conflicted.contains(entry.key_ptr.*)) continue;
        clean.appendAssumeCapacity(.{ .path = entry.key_ptr.*, .oid = entry.value_ptr.oid, .mode = entry.value_ptr.mode, .stage = 0 });
    }
    try index.addMany(clean.items);
    const messages = try ort.dupeMessages(arena, merged.messages);
    return .{
        .gpa = gpa,
        .index = index,
        .arena = arena_instance.state,
        .conflicts = conflicts.items,
        .tree = merged.tree,
        .messages = messages,
        .renames_clean = merged.renames_clean,
    };
}

fn sameSide(a: ?Side, b: ?Side) bool {
    if (a == null and b == null) return true;
    if (a == null or b == null) return false;
    return a.?.mode == b.?.mode and a.?.oid.eql(b.?.oid);
}

/// What a stage-only merge makes of a path by its three sides alone.
const Decision = union(enum) {
    /// The side the path takes, `null` where it goes.
    take: ?Side,
    /// Both sides changed it, differently.
    conflict,
};

fn decide(base: ?Side, ours: ?Side, theirs: ?Side) Decision {
    // The same on both sides, or only our side moved.
    if (sameSide(ours, theirs) or sameSide(theirs, base)) return .{ .take = ours };
    // Only their side moved.
    if (sameSide(ours, base)) return .{ .take = theirs };
    return .conflict;
}

/// Put every directory `path` is under in `directories`, which holds a
/// directory's parents wherever it holds the directory.
fn addDirectories(arena: Allocator, directories: *std.StringHashMapUnmanaged(void), path: []const u8) Allocator.Error!void {
    var end = path.len;
    while (std.mem.findScalarLast(u8, path[0..end], '/')) |slash| {
        const slot = try directories.getOrPut(arena, path[0..slash]);
        // A directory already met has its parents in already.
        if (slot.found_existing) return;
        end = slash;
    }
}

/// Whether `path` is under one of `files`.
fn isUnder(files: *const std.StringHashMapUnmanaged(void), path: []const u8) bool {
    if (files.count() == 0) return false;
    var end = path.len;
    while (std.mem.findScalarLast(u8, path[0..end], '/')) |slash| {
        if (files.contains(path[0..slash])) return true;
        end = slash;
    }
    return false;
}

fn stage(index: *index_mod.Index, path: []const u8, side: Side, at: u2) index_mod.Index.AddError!void {
    try index.add(.{
        .path = path,
        .oid = side.oid,
        .mode = side.mode,
        .stage = at,
    });
}

fn stageAll(index: *index_mod.Index, path: []const u8, b: ?Side, o: ?Side, t: ?Side) index_mod.Index.AddError!void {
    if (b) |side| try stage(index, path, side, 1);
    if (o) |side| try stage(index, path, side, 2);
    if (t) |side| try stage(index, path, side, 3);
}

fn flatten(
    arena: Allocator,
    io: Io,
    db: *odb_mod.Odb,
    tree_oid: Oid,
    prefix: []const u8,
    out: *Entries,
    depth: u32,
) Error!void {
    if (depth > db.maxTreeDepth()) return error.TreeTooDeep;
    const found = try db.read(io, tree_oid);
    defer db.allocator().free(found.bytes);
    if (found.type != .tree) return error.NotATree;
    const parsed: object.Tree = .parse(db.objectFormat(), found.bytes);
    var it = parsed.iterate();
    while (try it.next()) |entry| {
        const path = if (prefix.len == 0)
            try arena.dupe(u8, entry.name)
        else
            try arena.print("{s}/{s}", .{ prefix, entry.name });
        if (entry.mode == .tree) {
            try flatten(arena, io, db, entry.oid, path, out, depth + 1);
            continue;
        }
        try out.put(arena, path, .{ .mode = entry.mode, .oid = entry.oid });
    }
}

/// Errors from `tree`.
pub const TreeError = Error || error{MergeConflict};

/// The tree a clean merge produces, written to the object database.
///
/// `error.MergeConflict` when the merge is not clean; the caller inspects
/// the `Result` for the conflicts instead.
pub fn tree(
    io: Io,
    db: *odb_mod.Odb,
    result: *Result,
) TreeError!Oid {
    if (!result.isClean()) return error.MergeConflict;
    const cache_tree = try result.index.cacheTree();
    cache_tree.invalidateAll();
    return cache_tree.rebuild(io, result.index.entries.items, db);
}

/// The tree of what a merge leaves behind, conflicts and all: for a
/// content merge the tree it wrote, which is the one git records as
/// `AUTO_MERGE` and `git merge-tree --write-tree` prints; for a stage-only
/// one, every resolved path and our side of every conflicted one. Where
/// our side of a conflict is a file and theirs a directory, that is our
/// file, without what their side put under its name.
pub fn conflictedTree(gpa: Allocator, io: Io, db: *odb_mod.Odb, result: *const Result) Self.Error!Oid {
    if (result.tree) |merged| return merged;
    var index: index_mod.Index = .initEmpty(gpa, db.objectFormat());
    defer index.deinit();
    var entries: std.ArrayList(index_mod.Entry) = .empty;
    defer entries.deinit(gpa);
    var our_files: std.StringHashMapUnmanaged(void) = .empty;
    defer our_files.deinit(gpa);
    for (result.conflicts) |conflict| {
        const side = conflict.ours orelse continue;
        try entries.append(gpa, .{ .path = conflict.path, .oid = side.oid, .mode = side.mode });
        try our_files.put(gpa, conflict.path, {});
    }
    for (result.index.entries.items) |entry| {
        if (entry.stage != 0 or isUnder(&our_files, entry.path)) continue;
        try entries.append(gpa, .{ .path = entry.path, .oid = entry.oid, .mode = entry.mode });
    }
    try index.addMany(entries.items);
    const cache_tree = try index.cacheTree();
    return cache_tree.rebuild(io, index.entries.items, db);
}

//=========================================================================
// Tests
//=========================================================================

const testgit = @import("../testing/git.zig");

fn gitMergeFileFixture(
    gpa: Allocator,
    io: Io,
    ancestor: []const u8,
    ours: []const u8,
    theirs: []const u8,
    style: ConflictStyle,
) ![]u8 {
    var repo = try testgit.Repo.init(gpa, io, &.{});
    defer repo.deinit();
    try repo.writeFile(io, "ancestor", ancestor);
    try repo.writeFile(io, "ours", ours);
    try repo.writeFile(io, "theirs", theirs);
    repo.report_failures = false;
    const args: []const []const u8 = if (style == .diff3)
        &.{ "merge-file", "--diff3", "-L", "ours", "-L", "base", "-L", "theirs", "ours", "ancestor", "theirs" }
    else
        &.{ "merge-file", "-L", "ours", "-L", "base", "-L", "theirs", "ours", "ancestor", "theirs" };
    repo.exec(io, args) catch |err| switch (err) {
        error.GitFailed => {},
        else => |other| return other,
    };
    return repo.readFile(io, "ours");
}

/// What `git merge-file` makes of three texts under `options`, in a
/// repository the caller already has, so that a corpus pays for one `git
/// init` and not one per case.
fn gitMergeFile(
    gpa: Allocator,
    io: Io,
    repo: *testgit.Repo,
    ancestor: []const u8,
    ours: []const u8,
    theirs: []const u8,
    options: BlobOptions,
) ![]u8 {
    try repo.writeFile(io, "ancestor", ancestor);
    try repo.writeFile(io, "ours", ours);
    try repo.writeFile(io, "theirs", theirs);
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(gpa);
    try argv.appendSlice(gpa, &.{ "merge-file", "-p" });
    switch (options.conflict_style) {
        .merge => {},
        .diff3 => try argv.append(gpa, "--diff3"),
        .zdiff3 => try argv.append(gpa, "--zdiff3"),
    }
    switch (options.algorithm) {
        .myers => if (options.minimal) try argv.append(gpa, "--diff-algorithm=minimal"),
        .patience => try argv.append(gpa, "--diff-algorithm=patience"),
        .histogram => try argv.append(gpa, "--diff-algorithm=histogram"),
    }
    switch (options.resolve) {
        .markers => {},
        .ours => try argv.append(gpa, "--ours"),
        .theirs => try argv.append(gpa, "--theirs"),
        .both => try argv.append(gpa, "--union"),
    }
    var size_buf: [32]u8 = undefined;
    if (options.marker_size != 7) {
        try argv.append(gpa, try std.mem.print(&size_buf, "--marker-size={d}", .{options.marker_size}));
    }
    try argv.appendSlice(gpa, &.{
        "-L",   options.labels.ours, "-L",     options.labels.base, "-L", options.labels.theirs,
        "ours", "ancestor",          "theirs",
    });
    // It exits with the number of conflicts, 127 for any more, and the
    // merged text is still printed.
    const conflicts: [128]u8 = comptime codes: {
        var codes: [128]u8 = undefined;
        for (&codes, 0..) |*code, n| code.* = n;
        break :codes codes;
    };
    return repo.answer(io, argv.items, "", &conflicts);
}

test "blob conflicts match git merge-file in merge and diff3 styles" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const ancestor = "one\nbase\nend\n";
    const ours = "one\nours\nend\n";
    const theirs = "one\ntheirs\nend\n";

    for ([_]ConflictStyle{ .merge, .diff3 }) |style| {
        const expected = try gitMergeFileFixture(gpa, io, ancestor, ours, theirs, style);
        defer gpa.free(expected);
        var got = try blobs(gpa, std.testing.io, .{ .ancestor = ancestor, .ours = ours, .theirs = theirs }, .{ .conflict_style = style });
        defer got.deinit();
        try expect.equal(BlobResult.Status.conflicted, got.status);
        try expect.equalSlices(u8, expected, got.bytes);
    }
}

test "adjacent blob edits form the same conflict region as git" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const ancestor = "a\nb\nc\n";
    const ours = "A\nb\nc\n";
    const theirs = "a\nB\nc\n";
    const expected = try gitMergeFileFixture(gpa, io, ancestor, ours, theirs, .merge);
    defer gpa.free(expected);
    var got = try blobs(gpa, std.testing.io, .{ .ancestor = ancestor, .ours = ours, .theirs = theirs }, .{});
    defer got.deinit();
    try expect.equal(BlobResult.Status.conflicted, got.status);
    try expect.equalSlices(u8, expected, got.bytes);
}

test "conflict markers terminate lines that had no newline" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const expected = try gitMergeFileFixture(gpa, io, "base", "ours", "theirs", .merge);
    defer gpa.free(expected);
    var got = try blobs(gpa, std.testing.io, .{ .ancestor = "base", .ours = "ours", .theirs = "theirs" }, .{});
    defer got.deinit();
    try expect.equalSlices(u8, expected, got.bytes);
}

test "merge style moves a shared conflict tail outside the markers" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const ancestor = "a\nb\nc\n";
    const ours = "A\nX\nc\n";
    const theirs = "B\nX\nc\n";
    const expected = try gitMergeFileFixture(gpa, io, ancestor, ours, theirs, .merge);
    defer gpa.free(expected);
    var got = try blobs(gpa, std.testing.io, .{ .ancestor = ancestor, .ours = ours, .theirs = theirs }, .{});
    defer got.deinit();
    try expect.equalSlices(u8, expected, got.bytes);
}

test "conflicts with only punctuation between them join as git merge-file joins them" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const ancestor = "1\n}\n}\n}\n}\n2\n";
    const ours = "X\n}\n}\n}\n}\nY\n";
    const theirs = "P\n}\n}\n}\n}\nQ\n";
    const expected = try gitMergeFileFixture(gpa, io, ancestor, ours, theirs, .merge);
    defer gpa.free(expected);
    var got = try blobs(gpa, std.testing.io, .{ .ancestor = ancestor, .ours = ours, .theirs = theirs }, .{ .level = .zealous_alnum });
    defer got.deinit();
    try expect.equalSlices(u8, expected, got.bytes);
    // The merge machinery keeps them apart.
    var apart = try blobs(gpa, std.testing.io, .{ .ancestor = ancestor, .ours = ours, .theirs = theirs }, .{});
    defer apart.deinit();
    try expect.equal(@as(usize, 2), std.mem.count(u8, apart.bytes, "<<<<<<<"));
}

test "independent and identical blob changes match git merge-file" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const ancestor = "a\nb\nc\nd\n";
    for ([_]struct { ours: []const u8, theirs: []const u8 }{
        .{ .ours = "A\nb\nc\nd\n", .theirs = "a\nb\nc\nD\n" },
        .{ .ours = "a\nB\nc\nd\n", .theirs = "a\nB\nc\nd\n" },
    }) |fixture| {
        const expected = try gitMergeFileFixture(gpa, io, ancestor, fixture.ours, fixture.theirs, .merge);
        defer gpa.free(expected);
        var got = try blobs(gpa, std.testing.io, .{ .ancestor = ancestor, .ours = fixture.ours, .theirs = fixture.theirs }, .{});
        defer got.deinit();
        try std.testing.expect(got.isClean());
        try expect.equalSlices(u8, expected, got.bytes);
    }
}

test "a delete modify blob conflict matches git merge-file" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const ancestor = "base\n";
    const ours = "";
    const theirs = "changed\n";
    const expected = try gitMergeFileFixture(gpa, io, ancestor, ours, theirs, .merge);
    defer gpa.free(expected);
    var got = try blobs(gpa, std.testing.io, .{ .ancestor = ancestor, .ours = ours, .theirs = theirs }, .{});
    defer got.deinit();
    try expect.equal(BlobResult.Status.conflicted, got.status);
    try expect.equalSlices(u8, expected, got.bytes);
}

test "binary blob content is refused like git merge-file" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const ancestor = "a\x00base\n";
    const ours = "a\x00ours\n";
    const theirs = "a\x00theirs\n";
    const git_bytes = try gitMergeFileFixture(gpa, io, ancestor, ours, theirs, .merge);
    defer gpa.free(git_bytes);
    try expect.equalSlices(u8, ours, git_bytes);
    try expect.failure(error.BinaryBlob, blobs(gpa, std.testing.io, .{ .ancestor = ancestor, .ours = ours, .theirs = theirs }, .{}));
}

test "a random corpus of three-way merges matches git merge-file in every style and every algorithm" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    // `--diff-algorithm` reached merge-file in 2.44, and git before 2.54
    // splits some of these histogram merges otherwise (case 14, for one).
    var repo = try testgit.Repo.init(gpa, io, &.{});
    defer repo.deinit();

    var prng = std.Random.DefaultPrng.init(0x6d65726765);
    const rng = prng.random();
    var texts: [3]std.ArrayList(u8) = .{ .empty, .empty, .empty };
    defer for (&texts) |*t| t.deinit(gpa);

    for (0..testgit.corpusCases(24)) |case| {
        const alphabet: u8 = 2 + rng.uintLessThan(u8, 5);
        texts[0].clearRetainingCapacity();
        for (0..rng.uintLessThan(usize, 18)) |_| {
            try texts[0].append(gpa, 'a' + rng.uintLessThan(u8, alphabet));
            try texts[0].append(gpa, '\n');
        }
        for (texts[1..]) |*side| {
            side.clearRetainingCapacity();
            var lines = std.mem.splitScalar(u8, texts[0].items, '\n');
            while (lines.next()) |line| {
                if (line.len == 0) continue;
                switch (rng.uintLessThan(u8, 8)) {
                    0 => {},
                    1 => try side.appendSlice(gpa, &.{ 'a' + rng.uintLessThan(u8, alphabet), '\n', line[0], '\n' }),
                    2 => try side.appendSlice(gpa, &.{ line[0], '\n', 'a' + rng.uintLessThan(u8, alphabet), '\n' }),
                    3 => try side.appendSlice(gpa, &.{ 'a' + rng.uintLessThan(u8, alphabet), '\n' }),
                    else => try side.appendSlice(gpa, &.{ line[0], '\n' }),
                }
            }
            if (case % 5 == 0 and side.items.len != 0) _ = side.pop();
        }
        for ([_]ConflictStyle{ .merge, .diff3, .zdiff3 }) |style| {
            for ([_]BlobOptions{
                .{ .algorithm = .myers, .level = .zealous_alnum },
                .{ .algorithm = .myers, .minimal = true, .level = .zealous_alnum },
                .{ .algorithm = .patience, .level = .zealous_alnum },
                .{ .algorithm = .histogram, .level = .zealous_alnum },
            }) |variant| {
                var options = variant;
                options.conflict_style = style;
                const algorithm = if (options.minimal) "minimal" else @tagName(options.algorithm);
                const expected = try gitMergeFile(gpa, io, &repo, texts[0].items, texts[1].items, texts[2].items, options);
                defer gpa.free(expected);
                var got = try blobs(gpa, std.testing.io, .{ .ancestor = texts[0].items, .ours = texts[1].items, .theirs = texts[2].items }, options);
                defer got.deinit();
                std.testing.expectEqualStrings(expected, got.bytes) catch |err| {
                    std.debug.print("case {d}, {s}, {s}\n", .{ case, @tagName(style), algorithm });
                    return err;
                };
            }
        }
    }
}

test "labels, marker size and a resolved side are written as git merge-file writes them" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var repo = try testgit.Repo.init(gpa, io, &.{});
    defer repo.deinit();
    const ancestor = "one\nbase\nend\nkeep\nbase two\n";
    const ours = "one\nours\nend\nkeep\nours two\n";
    const theirs = "one\ntheirs\nend\nkeep\ntheirs two\n";
    const labels: Labels = .{ .ours = "HEAD", .base = "parent of 1234567 (a subject)", .theirs = "1234567 (a subject)" };
    for ([_]BlobOptions{
        .{ .labels = labels, .conflict_style = .diff3 },
        .{ .labels = labels, .marker_size = 10 },
        .{ .labels = labels, .resolve = .ours },
        .{ .labels = labels, .resolve = .theirs },
        .{ .labels = labels, .resolve = .both },
    }) |options| {
        const expected = try gitMergeFile(gpa, io, &repo, ancestor, ours, theirs, options);
        defer gpa.free(expected);
        var got = try blobs(gpa, std.testing.io, .{ .ancestor = ancestor, .ours = ours, .theirs = theirs }, options);
        defer got.deinit();
        try std.testing.expectEqualStrings(expected, got.bytes);
        try expect.equal(options.resolve == .markers, !got.isClean());
    }
}

test "markers take a carriage return where both sides end their lines with one" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var repo = try testgit.Repo.init(gpa, io, &.{});
    defer repo.deinit();
    const ancestor = "a\r\nb\r\nc\r\n";
    const ours = "a\r\nB\r\nc\r\n";
    const theirs = "a\r\nX\r\nc\r\n";
    for ([_]ConflictStyle{ .merge, .diff3, .zdiff3 }) |style| {
        const expected = try gitMergeFile(gpa, io, &repo, ancestor, ours, theirs, .{ .conflict_style = style });
        defer gpa.free(expected);
        var got = try blobs(gpa, std.testing.io, .{ .ancestor = ancestor, .ours = ours, .theirs = theirs }, .{ .conflict_style = style });
        defer got.deinit();
        try std.testing.expectEqualStrings(expected, got.bytes);
        try std.testing.expect(std.mem.find(u8, got.bytes, "=======\r\n") != null);
    }
}

test "the content-merging tree merge writes the tree and the stages git merge-tree does" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var repo = try testgit.Repo.init(gpa, io, &.{});
    defer repo.deinit();

    try repo.writeFile(io, "conflict", "a\nb\nc\n");
    try repo.writeFile(io, "clean", "1\n2\n3\n4\n5\n");
    try repo.writeFile(io, "mode", "m\n");
    try repo.writeFile(io, "gone-mine", "x\n");
    try repo.writeFile(io, "both-gone", "y\n");
    try repo.writeFile(io, "binary", "a\x00b\n");
    try repo.writeFile(io, "was-file", "f\n");
    try repo.writeFile(io, "was-dir/inside", "i\n");
    try repo.exec(io, &.{ "add", "-A" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "base" });
    try repo.exec(io, &.{ "branch", "theirs" });

    try repo.writeFile(io, "conflict", "a\nOURS\nc\n");
    try repo.writeFile(io, "clean", "one\n2\n3\n4\n5\n");
    try repo.writeFile(io, "added", "ours\nshared\n");
    try repo.writeFile(io, "added-same", "same\n");
    try repo.writeFile(io, "gone-mine", "x changed\n");
    try repo.writeFile(io, "binary", "a\x00ours\n");
    try repo.dir.deleteFile(io, "both-gone");
    try repo.dir.deleteFile(io, "was-file");
    try repo.writeFile(io, "was-file/now-dir", "d\n");
    try repo.dir.deleteTree(io, "was-dir");
    try repo.writeFile(io, "was-dir", "now a file\n");
    try repo.exec(io, &.{ "add", "-A" });
    try repo.exec(io, &.{ "update-index", "--chmod=+x", "mode" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "ours" });

    // The executable bit went into the index and not onto the disk, which is
    // the one way to put it in a tree on every platform; checkout is told to
    // mind that no more than the commit did.
    try repo.exec(io, &.{ "checkout", "-q", "-f", "theirs" });
    try repo.writeFile(io, "conflict", "a\nTHEIRS\nc\n");
    try repo.writeFile(io, "clean", "1\n2\n3\n4\nfive\n");
    try repo.writeFile(io, "mode", "m\nmore\n");
    try repo.writeFile(io, "added", "theirs\nshared\n");
    try repo.writeFile(io, "added-same", "same\n");
    try repo.dir.deleteFile(io, "gone-mine");
    try repo.dir.deleteFile(io, "both-gone");
    try repo.writeFile(io, "binary", "a\x00theirs\n");
    try repo.exec(io, &.{ "add", "-A" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "theirs" });

    // `merge-tree` exits 1 on a conflicted merge; its output is what is
    // compared.
    const git_stdout = try repo.answer(io, &.{ "merge-tree", "--write-tree", "main", "theirs" }, "", &.{ 0, 1 });
    defer gpa.free(git_stdout);

    const git_dir = try repo.gitDir(io);
    defer git_dir.close(io);
    var db = try odb_mod.Odb.open(gpa, io, git_dir, .sha1, .{});
    defer db.deinit(io);
    const tree_of = struct {
        fn get(g: Allocator, i: Io, r: *testgit.Repo, rev: []const u8) !Oid {
            const text = try r.line(i, &.{ "rev-parse", rev });
            defer g.free(text);
            return Oid.parse(.sha1, text);
        }
    }.get;
    var result = try trees(gpa, io, &db, .{ .base = try tree_of(gpa, io, &repo, "main~1^{tree}"), .ours = try tree_of(gpa, io, &repo, "main^{tree}"), .theirs = try tree_of(gpa, io, &repo, "theirs^{tree}") }, .{ .content_merge = true, .blob = .{ .labels = .{ .ours = "main", .theirs = "theirs" }, .algorithm = .histogram } });
    defer result.deinit();

    // The first line is the tree, then one line per conflicted stage.
    var lines = std.mem.splitScalar(u8, git_stdout, '\n');
    const tree_line = lines.next().?;
    const merged_tree = try conflictedTree(gpa, io, &db, &result);
    var hex: [hash.max_hex_len]u8 = undefined;
    try std.testing.expectEqualStrings(tree_line, merged_tree.hex(&hex));

    var expected_stages: std.ArrayList(u8) = .empty;
    defer expected_stages.deinit(gpa);
    while (lines.next()) |line| {
        if (line.len == 0) break;
        try expected_stages.appendSlice(gpa, line);
        try expected_stages.append(gpa, '\n');
    }
    var got_stages: std.ArrayList(u8) = .empty;
    defer got_stages.deinit(gpa);
    for (result.index.entries.items) |entry| {
        if (entry.stage == 0) continue;
        var mode_buf: [6]u8 = undefined;
        const line = try gpa.print("{s} {s} {d}\t{s}\n", .{
            entry.mode.text(&mode_buf), entry.oid.hex(&hex), entry.stage, entry.path,
        });
        defer gpa.free(line);
        try got_stages.appendSlice(gpa, line);
    }
    try std.testing.expectEqualStrings(expected_stages.items, got_stages.items);
    try expect.equal(@as(usize, 4), result.conflicts.len);
}

test "the content merge takes blob.whitespace, and reads a file 66 directories down, as git merge-tree does" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    // `merge-tree --write-tree` with `-X` is 2.40's.
    var repo = try testgit.Repo.init(gpa, io, &.{});
    defer repo.deinit();
    const deep = repeat("d/", 66) ++ "f";
    try repo.writeFile(io, deep, "a\nb\nc\n");
    try repo.writeFile(io, "w", "x y\n");
    try repo.exec(io, &.{ "add", "-A" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "base" });
    try repo.exec(io, &.{ "branch", "theirs" });
    try repo.writeFile(io, deep, "A\nb\nc\n");
    try repo.writeFile(io, "w", "x  y\n");
    try repo.exec(io, &.{ "commit", "-q", "-am", "ours" });
    try repo.exec(io, &.{ "checkout", "-q", "theirs" });
    try repo.writeFile(io, "w", "x y z\n");
    try repo.exec(io, &.{ "commit", "-q", "-am", "theirs" });

    const git_tree = try repo.line(io, &.{ "merge-tree", "--write-tree", "-X", "ignore-space-change", "main", "theirs" });
    defer gpa.free(git_tree);
    const git_dir = try repo.gitDir(io);
    defer git_dir.close(io);
    var db = try odb_mod.Odb.open(gpa, io, git_dir, .sha1, .{});
    defer db.deinit(io);
    var sides: [3]Oid = undefined;
    for ([_][]const u8{ "main~1^{tree}", "main^{tree}", "theirs^{tree}" }, &sides) |rev, *oid| {
        const text = try repo.line(io, &.{ "rev-parse", rev });
        defer gpa.free(text);
        oid.* = try Oid.parse(.sha1, text);
    }
    var result = try trees(gpa, io, &db, .{ .base = sides[0], .ours = sides[1], .theirs = sides[2] }, .{
        .content_merge = true,
        .blob = .{ .algorithm = .histogram, .whitespace = .{ .change = true } },
    });
    defer result.deinit();
    try std.testing.expect(result.isClean());
    var hex: [hash.max_hex_len]u8 = undefined;
    try std.testing.expectEqualStrings(git_tree, (try tree(io, &db, &result)).hex(&hex));
}

/// The tree of `files`, each a path and its content, written to `db`.
fn treeOfFiles(gpa: Allocator, io: Io, db: *odb_mod.Odb, files: []const [2][]const u8) !Oid {
    var index: index_mod.Index = .initEmpty(gpa, db.objectFormat());
    defer index.deinit();
    for (files) |file| {
        const oid = try db.write(io, .blob, file[1]);
        try index.add(.{ .path = file[0], .oid = oid, .mode = .file });
    }
    const cache_tree = try index.cacheTree();
    return cache_tree.rebuild(io, index.entries.items, db);
}

test "the tree of a stage-only merge holds our side of every conflicted path" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var repo = try testgit.Repo.init(gpa, io, &.{});
    defer repo.deinit();
    const git_dir = try repo.gitDir(io);
    defer git_dir.close(io);
    var db = try odb_mod.Odb.open(gpa, io, git_dir, .sha1, .{});
    defer db.deinit(io);

    const base = try treeOfFiles(gpa, io, &db, &.{ .{ "both", "base\n" }, .{ "file", "base\n" }, .{ "gone", "base\n" }, .{ "same", "same\n" } });
    const ours = try treeOfFiles(gpa, io, &db, &.{ .{ "both", "ours\n" }, .{ "dir/in", "ours\n" }, .{ "file", "ours\n" }, .{ "same", "same\n" } });
    // `file` is a directory here and `dir` a file, and `gone` is changed.
    const theirs = try treeOfFiles(gpa, io, &db, &.{ .{ "both", "theirs\n" }, .{ "dir", "theirs\n" }, .{ "file/in", "theirs\n" }, .{ "gone", "theirs\n" }, .{ "new", "theirs\n" }, .{ "same", "same\n" } });
    var result = try trees(gpa, io, &db, .{ .base = base, .ours = ours, .theirs = theirs }, .{});
    defer result.deinit();
    try expect.equal(@as(usize, 4), result.conflicts.len);

    const expected = try treeOfFiles(gpa, io, &db, &.{ .{ "both", "ours\n" }, .{ "dir/in", "ours\n" }, .{ "file", "ours\n" }, .{ "new", "theirs\n" }, .{ "same", "same\n" } });
    var expected_hex: [hash.max_hex_len]u8 = undefined;
    var hex: [hash.max_hex_len]u8 = undefined;
    try std.testing.expectEqualStrings(expected.hex(&expected_hex), (try conflictedTree(gpa, io, &db, &result)).hex(&hex));
}

test "a stage-only merge takes a file and a directory only one side exchanged, and conflicts where both are left" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var repo = try testgit.Repo.init(gpa, io, &.{});
    defer repo.deinit();
    const git_dir = try repo.gitDir(io);
    defer git_dir.close(io);
    var db = try odb_mod.Odb.open(gpa, io, git_dir, .sha1, .{});
    defer db.deinit(io);

    const file = try treeOfFiles(gpa, io, &db, &.{ .{ "d", "file\n" }, .{ "keep", "k\n" } });
    const directory = try treeOfFiles(gpa, io, &db, &.{ .{ "d/x", "x\n" }, .{ "keep", "k\n" } });
    const neither = try treeOfFiles(gpa, io, &db, &.{.{ "keep", "k\n" }});
    var expected_hex: [hash.max_hex_len]u8 = undefined;
    var hex: [hash.max_hex_len]u8 = undefined;
    for ([_][2]Oid{ .{ file, directory }, .{ directory, file } }) |change| {
        const before, const after = change;
        for ([_]TreeInputs{
            .{ .base = before, .ours = after, .theirs = before },
            .{ .base = before, .ours = before, .theirs = after },
        }) |inputs| {
            var result = try trees(gpa, io, &db, inputs, .{});
            defer result.deinit();
            try std.testing.expect(result.isClean());
            try std.testing.expectEqualStrings(after.hex(&expected_hex), (try tree(io, &db, &result)).hex(&hex));
        }
    }

    // Each side put its own there: the file is the conflict, and what the
    // directory holds is resolved.
    var ours = try trees(gpa, io, &db, .{ .base = neither, .ours = file, .theirs = directory }, .{});
    defer ours.deinit();
    var theirs = try trees(gpa, io, &db, .{ .base = neither, .ours = directory, .theirs = file }, .{});
    defer theirs.deinit();
    for ([_]*const Result{ &ours, &theirs }, [_]Conflict.Kind{ .added_by_ours, .added_by_theirs }) |result, kind| {
        try expect.equal(@as(usize, 1), result.conflicts.len);
        try std.testing.expectEqualStrings("d", result.conflicts[0].path);
        try expect.equal(kind, result.conflicts[0].kind);
        try std.testing.expect(result.index.find("d/x") != null);
    }
}

test "fuzz: three-way blob merges never crash and an unchanged theirs preserves ours" {
    try shakedown.check(std.testing.allocator, {}, fuzzBlobs, .{});
}

fn fuzzBlobs(_: void, case: *shakedown.Case) anyerror!void {
    const gpa = std.testing.allocator;
    var ancestor_buf: [192]u8 = undefined;
    var ours_buf: [192]u8 = undefined;
    var theirs_buf: [192]u8 = undefined;
    const ancestor = ancestor_buf[0..shakedown.gen.intRange(case.source, usize, 0, ancestor_buf.len)];
    case.source.bytes(ancestor);
    const ours = ours_buf[0..shakedown.gen.intRange(case.source, usize, 0, ours_buf.len)];
    case.source.bytes(ours);
    const theirs = theirs_buf[0..shakedown.gen.intRange(case.source, usize, 0, theirs_buf.len)];
    case.source.bytes(theirs);

    if (blobs(gpa, std.testing.io, .{ .ancestor = ancestor, .ours = ours, .theirs = theirs }, .{})) |result_value| {
        var result = result_value;
        result.deinit();
    } else |err| switch (err) {
        error.BinaryBlob => {},
        else => |other| return other,
    }

    var unchanged = try blobs(gpa, std.testing.io, .{ .ancestor = ancestor, .ours = ours, .theirs = ancestor }, .{});
    defer unchanged.deinit();
    try std.testing.expect(unchanged.isClean());
    try expect.equalSlices(u8, ours, unchanged.bytes);
}
