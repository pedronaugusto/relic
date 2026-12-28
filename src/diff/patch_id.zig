//! Patch ids: a name for what a commit changes, whatever lines it moved and
//! whatever whitespace it touched, as git computes it to tell that a commit
//! is already upstream.
//!
//! A rebase leaves out a commit whose patch id matches one of upstream's,
//! so the id has to be git's to leave out the same ones. It is the stable
//! form: each file's part of the diff is hashed on its own and the hashes
//! are summed, so the order of files does not matter, and within a file what
//! is hashed is the diff with a context of three lines, every hunk header
//! and every whitespace character left out, with rename detection off. A
//! binary file -- by its `diff` attribute, as git's diff decides, or by its
//! bytes -- contributes its two object names instead of its lines. A merge
//! commit has no patch id.
//!
//! Reading every file of a far upstream to take its ids would cost more
//! than the rebase, so `Ids` tells two commits apart by the paths and
//! modes they change where it can, as git's `patch-ids.c` does.

const Self = @This();

const std = @import("std");
const expect = @import("shakedown").expect;
const aegis = @import("aegis");
const ctype = @import("../text.zig").ctype;
const Allocator = std.mem.Allocator;
const Io = std.Io;

const hash = @import("../hash/hash.zig");
const object = @import("../object/object.zig");
const odb_mod = @import("../odb/odb.zig");
const diff = @import("diff.zig");
const driver = @import("driver.zig");
const parallax = @import("parallax");
const attributes = @import("../patterns.zig").attributes;
const pathspec = @import("../patterns.zig").pathspec;
const rev_walk = @import("../walk/walk.zig");

const Oid = hash.Oid;

/// Errors from computing a patch id.
pub const Error = diff.Error || diff.TextError || object.ParseError || attributes.Error || error{
    NotACommit,
    /// A `diff.<name>.binary` that is neither a boolean nor `auto`, which
    /// git dies on.
    InvalidDriverBinary,
    /// A `core.bigFileThreshold` that is no unsigned number, which git dies
    /// on.
    InvalidBigFileThreshold,
};

/// The patch id of `commit` against its parent, or against nothing for a
/// root commit and for one at a shallow repository's boundary. `null` for a
/// merge, which has none. `drivers` says which files are binary: a rebase
/// hands it the repository's attributes, as git's patch ids read them.
pub fn ofCommit(gpa: Allocator, io: Io, db: *odb_mod.Odb, commit_oid: Oid, drivers: driver.Drivers) Self.Error!?Oid {
    const found = try db.read(io, commit_oid);
    defer db.allocator().free(found.bytes);
    if (found.type != .commit) return error.NotACommit;
    var commit = try object.Commit.parse(gpa, db.objectFormat(), found.bytes);
    defer commit.deinit();
    const parents = rev_walk.parentsOf(db, commit_oid, commit.parents);
    if (parents.len > 1) return null;
    var parent_tree: ?Oid = null;
    if (parents.len == 1) {
        const parent = try db.read(io, parents[0]);
        defer db.allocator().free(parent.bytes);
        if (parent.type != .commit) return error.NotACommit;
        var parsed = try object.Commit.parse(gpa, db.objectFormat(), parent.bytes);
        defer parsed.deinit();
        parent_tree = parsed.tree;
    }
    return try ofTrees(gpa, io, db, .{ .old = parent_tree, .new = commit.tree }, drivers);
}

/// The patch id of the change from `old` to `new`, either of which may be
/// the empty tree.
pub fn ofTrees(gpa: Allocator, io: Io, db: *odb_mod.Odb, inputs: diff.TreeInputs, drivers: driver.Drivers) Self.Error!Oid {
    return summed(gpa, io, db, inputs, .{ .drivers = drivers });
}

/// git's header-only patch id of the change from `old` to `new`: the paths
/// and the modes it changes, no file read. Two changes with one patch id
/// have one of these.
pub fn headerOfTrees(gpa: Allocator, io: Io, db: *odb_mod.Odb, inputs: diff.TreeInputs) Self.Error!Oid {
    return summed(gpa, io, db, inputs, .{});
}

/// The trees `commit` goes between, or `null` for a merge, which has no
/// patch id.
pub fn changeOf(gpa: Allocator, io: Io, db: *odb_mod.Odb, commit: rev_walk.Commit) Self.Error!?diff.TreeInputs {
    if (commit.parents.len > 1) return null;
    if (commit.parents.len == 0) return .{ .old = null, .new = commit.tree };
    const found = try db.read(io, commit.parents[0]);
    defer db.allocator().free(found.bytes);
    if (found.type != .commit) return error.NotACommit;
    var parent = try object.Commit.parse(gpa, db.objectFormat(), found.bytes);
    defer parent.deinit();
    return .{ .old = parent.tree, .new = commit.tree };
}

/// git's `struct patch_ids`: the changes some commits make, to ask of
/// another whether it is one of them. What is added is kept by its
/// header-only id, and has its files read only when a change with the same
/// one is asked about, and once.
pub const Ids = struct {
    arena: Allocator,
    /// What says which files are a driver's, for every change read.
    drivers: driver.Drivers,
    /// Compare only what these name of each change. Set before the first is
    /// added.
    paths: ?*const pathspec.Pathspec = null,
    slots: std.AutoHashMapUnmanaged([hash.max_raw_len]u8, Slot) = .empty,

    /// The changes with one header-only id.
    const Slot = struct {
        /// Those whose files are not read yet, and the ids of the others.
        pending: std.ArrayList(diff.TreeInputs) = .empty,
        whole: std.AutoHashMapUnmanaged([hash.max_raw_len]u8, void) = .empty,
    };

    /// No changes yet; everything kept is `arena`'s, and `drivers` outlives
    /// it.
    pub fn init(arena: Allocator, drivers: driver.Drivers) Ids {
        return .{ .arena = arena, .drivers = drivers };
    }

    /// Add the change from `change.old` to `change.new`.
    pub fn add(ids: *Ids, gpa: Allocator, io: Io, db: *odb_mod.Odb, change: diff.TreeInputs) Self.Error!void {
        const header = try summed(gpa, io, db, change, .{ .paths = ids.paths });
        const slot = try ids.slots.getOrPut(ids.arena, header.bytes);
        if (!slot.found_existing) slot.value_ptr.* = .{};
        try slot.value_ptr.pending.append(ids.arena, change);
    }

    /// Whether a change added has the patch id of `change`.
    pub fn has(ids: *Ids, gpa: Allocator, io: Io, db: *odb_mod.Odb, change: diff.TreeInputs) Self.Error!bool {
        if (ids.slots.count() == 0) return false;
        const header = try summed(gpa, io, db, change, .{ .paths = ids.paths });
        const slot = ids.slots.getPtr(header.bytes) orelse return false;
        const id = try summed(gpa, io, db, change, .{ .drivers = ids.drivers, .paths = ids.paths });
        if (slot.whole.contains(id.bytes)) return true;
        while (slot.pending.items.len != 0) {
            const known = try summed(gpa, io, db, slot.pending.items[slot.pending.items.len - 1], .{ .drivers = ids.drivers, .paths = ids.paths });
            try slot.whole.put(ids.arena, known.bytes, {});
            _ = slot.pending.pop();
            if (known.eql(id)) return true;
        }
        return false;
    }
};

/// What of a change is hashed.
const Part = struct {
    /// `null` hashes the headers alone.
    drivers: ?driver.Drivers = null,
    paths: ?*const pathspec.Pathspec = null,
};

/// The hashes of the files changed, summed.
fn summed(gpa: Allocator, io: Io, db: *odb_mod.Odb, inputs: diff.TreeInputs, what: Part) Error!Oid {
    var changes = try diff.tree(gpa, io, db, inputs, .{ .paths = what.paths });
    defer changes.deinit();
    var result: [hash.max_raw_len]u8 = @splat(0);
    const raw_len = db.objectFormat().rawLen();
    for (changes.items) |change| {
        var h: hash.Hasher = .init(db.objectFormat());
        hashHeader(&h, change);
        if (what.drivers) |d| try hashContent(gpa, io, db, &h, change, d);
        const part = h.final();
        // Summed byte by byte with a carry, from the first byte up.
        var carry: u16 = 0;
        for (0..raw_len) |i| {
            carry += @as(u16, result[i]) + part.bytes[i];
            result[i] = @truncate(carry);
            carry >>= 8;
        }
    }
    return Oid.fromCut(db.objectFormat(), result[0..raw_len]);
}

/// The bytes of `text` that are not whitespace, in `buf`.
fn withoutSpace(text: []const u8, buf: []u8) []const u8 {
    var n: usize = 0;
    for (text) |c| {
        if (ctype.isSpace(c)) continue;
        buf[n] = c;
        n += 1;
    }
    return buf[0..n];
}

fn addPath(h: *hash.Hasher, path: []const u8) void {
    for (path) |c| {
        if (ctype.isSpace(c)) continue;
        h.update(&.{c});
    }
}

fn addMode(h: *hash.Hasher, mode: object.Mode) void {
    var buf: [16]u8 = undefined;
    h.update(std.mem.print(&buf, "{o:0>6}", .{mode.raw()}) catch
        aegis.assert.never("a mode is a u32, at most 11 octal digits in a 16-byte buffer"));
}

/// A side as its driver is found by.
fn side(entry: ?diff.Entry) ?driver.Drivers.File {
    const e = entry orelse return null;
    return .{ .path = e.path, .mode = e.mode };
}

/// Read a side of a change: a blob's bytes, a symlink's target, or what git
/// prints for a submodule. The bytes are `db`'s allocator's to free.
fn sideBytes(io: Io, db: *odb_mod.Odb, entry: ?diff.Entry) Error![]u8 {
    const gpa = db.allocator();
    const e = entry orelse return gpa.alloc(u8, 0);
    if (e.mode == .gitlink) {
        var hex: [hash.max_hex_len]u8 = undefined;
        return gpa.print("Subproject commit {s}\n", .{e.oid.hex(&hex)});
    }
    return (try db.read(io, e.oid)).bytes;
}

/// The part of a file's diff that names it and its modes.
fn hashHeader(h: *hash.Hasher, change: diff.Change) void {
    const path = change.path();
    h.update("diff--git");
    h.update("a/");
    addPath(h, path);
    h.update("b/");
    addPath(h, path);
    const old = change.old;
    const new = change.new;
    if (old == null) {
        h.update("newfilemode");
        addMode(h, new.?.mode);
    } else if (new == null) {
        h.update("deletedfilemode");
        addMode(h, old.?.mode);
    } else if (old.?.mode != new.?.mode) {
        h.update("oldmode");
        addMode(h, old.?.mode);
        h.update("newmode");
        addMode(h, new.?.mode);
    }
}

/// The part that says what changed in it: its lines, or the two object
/// names of a binary file.
fn hashContent(gpa: Allocator, io: Io, db: *odb_mod.Odb, h: *hash.Hasher, change: diff.Change, drivers: driver.Drivers) Error!void {
    const path = change.path();
    const old = change.old;
    const new = change.new;
    const old_bytes = try sideBytes(io, db, old);
    defer db.allocator().free(old_bytes);
    const new_bytes = try sideBytes(io, db, new);
    defer db.allocator().free(new_bytes);
    var lookup: std.heap.ArenaAllocator = .init(gpa);
    defer lookup.deinit();
    const old_binary = try drivers.isBinary(lookup.allocator(), io, side(old), old_bytes);
    const new_binary = try drivers.isBinary(lookup.allocator(), io, side(new), new_bytes);
    if (old_binary or new_binary) {
        var hex: [hash.max_hex_len]u8 = undefined;
        const zero = Oid.zero(db.objectFormat());
        h.update((if (old) |e| e.oid else zero).hex(&hex));
        h.update((if (new) |e| e.oid else zero).hex(&hex));
        return;
    }
    if (old == null) {
        h.update("---/dev/null");
        h.update("+++b/");
        addPath(h, path);
    } else if (new == null) {
        h.update("---a/");
        addPath(h, path);
        h.update("+++/dev/null");
    } else {
        h.update("---a/");
        addPath(h, path);
        h.update("+++b/");
        addPath(h, path);
    }

    // No indentation heuristic: the patch id is taken with xdiff's plain
    // settings.
    var script = try parallax.diffLines(gpa, old_bytes, new_bytes, .{ .indent_heuristic = false, .io = io });
    defer script.deinit();
    const d = script.diff;

    var scratch: std.ArrayList(u8) = .empty;
    defer scratch.deinit(gpa);
    var hunks = d.hunks(.{});
    while (hunks.next(.{})) |hunk| {
        var old_at = hunk.old_start;
        var new_at = hunk.new_start;
        for (hunk.changes) |c| {
            while (old_at < c.old_start) : ({
                old_at += 1;
                new_at += 1;
            }) try addLine(gpa, h, &scratch, "", d.new.get(new_at));
            for (c.old_start..c.old_start + c.old_len) |i| try addLine(gpa, h, &scratch, "-", d.old.get(@intCast(i)));
            for (c.new_start..c.new_start + c.new_len) |i| try addLine(gpa, h, &scratch, "+", d.new.get(@intCast(i)));
            old_at = c.old_start + c.old_len;
            new_at = c.new_start + c.new_len;
        }
        while (new_at < hunk.new_start + hunk.new_len) : (new_at += 1) {
            try addLine(gpa, h, &scratch, "", d.new.get(new_at));
        }
    }
}

/// One diff line, its marker kept and every whitespace byte dropped -- the
/// space that marks a context line with them.
fn addLine(gpa: Allocator, h: *hash.Hasher, scratch: *std.ArrayList(u8), marker: []const u8, line: []const u8) Allocator.Error!void {
    try scratch.resize(gpa, line.len);
    h.update(marker);
    h.update(withoutSpace(line, scratch.items));
}

//=========================================================================
// Tests
//=========================================================================

const testgit = @import("../testing/git.zig");
const config_mod = @import("../config/config.zig");

test "patch ids are the ones git patch-id --stable reads from the same diff" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var repo = try testgit.Repo.init(gpa, io, &.{});
    defer repo.deinit();

    try repo.writeFile(io, "text", "one\ntwo\nthree\nfour\nfive\nsix\nseven\neight\nnine\nten\n");
    try repo.writeFile(io, "gone", "bye\n");
    try repo.writeFile(io, "tail", "no newline");
    try repo.exec(io, &.{ "add", "-A" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "root" });
    // What git patch-id reads is a patch's text, which says nothing about a
    // binary file or a change of mode alone; the id a rebase takes of those
    // is checked by the rebase tests, against git's own rebase.
    try repo.writeFile(io, "text", "one\nTWO\nthree\nfour\nfive\nsix\nseven\n  eight  spaced\nnine\nten\neleven\n");
    try repo.dir.deleteFile(io, "gone");
    try repo.writeFile(io, "new file", "hello\n");
    try repo.writeFile(io, "tail", "no newline, still");
    try repo.exec(io, &.{ "add", "-A" });
    try repo.exec(io, &.{ "update-index", "--chmod=+x", "text" });
    try repo.exec(io, &.{ "commit", "-q", "-m", "change" });

    const git_dir = try repo.gitDir(io);
    defer git_dir.close(io);
    var db = try odb_mod.Odb.open(gpa, io, git_dir, .sha1, .{});
    defer db.deinit(io);
    for ([_][]const u8{ "HEAD", "HEAD~1" }) |rev| {
        const patch = try repo.run(io, &.{ "show", "--no-renames", "--no-indent-heuristic", "--format=commit %H", rev });
        defer gpa.free(patch);
        const line = try repo.runInput(io, &.{ "patch-id", "--stable" }, patch);
        defer gpa.free(line);
        const commit_text = try repo.line(io, &.{ "rev-parse", rev });
        defer gpa.free(commit_text);
        const got = (try ofCommit(gpa, io, &db, try Oid.parse(.sha1, commit_text), .{})).?;
        var hex: [hash.max_hex_len]u8 = undefined;
        try std.testing.expectEqualStrings(line[0..40], got.hex(&hex));
    }
}

test "a file the attributes call binary, or past core.bigFileThreshold, is hashed by its names, so git cherry and the patch id agree on what is upstream" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    for ([_]enum { text, attribute, big }{ .text, .attribute, .big }) |kind| {
        const binary_attribute = kind == .attribute;
        var repo = try testgit.Repo.init(gpa, io, &.{});
        defer repo.deinit();
        var lines: [20][]const u8 = undefined;
        for (&lines, 0..) |*l, i| l.* = try gpa.print("line {d}\n", .{i});
        defer for (lines) |l| gpa.free(l);
        const base_text = try std.mem.concat(gpa, u8, &lines);
        defer gpa.free(base_text);
        try repo.writeFile(io, "f", base_text);
        if (binary_attribute) try repo.writeFile(io, ".gitattributes", "f binary\n");
        try repo.exec(io, &.{ "add", "-A" });
        try repo.exec(io, &.{ "commit", "-q", "-m", "base" });
        try repo.exec(io, &.{ "branch", "topic" });
        // Upstream changes line 1 and then line 15; the topic changes line
        // 15 the same way.
        const first = try std.mem.replaceOwned(u8, gpa, base_text, "line 1\n", "LINE 1\n");
        defer gpa.free(first);
        try repo.writeFile(io, "f", first);
        try repo.exec(io, &.{ "commit", "-q", "-am", "u1" });
        const both = try std.mem.replaceOwned(u8, gpa, first, "line 15\n", "LINE 15\n");
        defer gpa.free(both);
        try repo.writeFile(io, "f", both);
        try repo.exec(io, &.{ "commit", "-q", "-am", "u2" });
        try repo.exec(io, &.{ "checkout", "-q", "topic" });
        const topic = try std.mem.replaceOwned(u8, gpa, base_text, "line 15\n", "LINE 15\n");
        defer gpa.free(topic);
        try repo.writeFile(io, "f", topic);
        try repo.exec(io, &.{ "commit", "-q", "-am", "t1" });

        // The file is 150 bytes.
        if (kind == .big) try repo.setConfig(io, "core.bigFileThreshold", "100");
        const cherry = try repo.run(io, &.{ "cherry", "main", "topic" });
        defer gpa.free(cherry);
        const git_equal = cherry[0] == '-';
        try expect.equal(kind == .text, git_equal);
        var config = try config_mod.Config.parseText(gpa, if (kind == .big) "[core]\n\tbigFileThreshold = 100\n" else "", .local);
        defer config.deinit();

        const git_dir = try repo.gitDir(io);
        defer git_dir.close(io);
        var db = try odb_mod.Odb.open(gpa, io, git_dir, .sha1, .{});
        defer db.deinit(io);
        var attrs: attributes.Attrs = try .init(gpa, .{});
        defer attrs.deinit();
        defer attrs.leave();
        const rule: driver.Drivers = .{ .attrs = &attrs, .work_dir = .of(repo.dir), .config = &config };
        const upstream_text = try repo.line(io, &.{ "rev-parse", "main" });
        defer gpa.free(upstream_text);
        const topic_text = try repo.line(io, &.{ "rev-parse", "topic" });
        defer gpa.free(topic_text);
        const upstream_id = (try ofCommit(gpa, io, &db, try Oid.parse(.sha1, upstream_text), rule)).?;
        const topic_id = (try ofCommit(gpa, io, &db, try Oid.parse(.sha1, topic_text), rule)).?;
        try expect.equal(git_equal, upstream_id.eql(topic_id));
    }
}
