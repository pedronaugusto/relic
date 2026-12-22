//! Pairing deleted paths with added ones: git's `diffcore-rename`, for
//! `git diff -M` and `-C` and for the merge.
//!
//! Which deletion an addition is paired with decides what a diff says and
//! what a merge does, and git's answer comes from a particular sequence:
//! identical objects first, the most similar source by basename breaking
//! ties among them; then, for renames only, a file with the same basename
//! as a single deleted one, or the one a moved directory suggests, at a
//! higher bar; then every remaining pair scored, the best four per
//! destination kept, and all of them taken from the best down. Each step
//! is here as git takes it, in git's order, with git's similarity score
//! (`similarity.zig`) and its limit on how many pairs are scored at all.
//!
//! A merge asks for less than a diff: only the sources it names as
//! relevant, with the directories removed on its side so that a directory
//! that moved can be recognised, and a count of where each one's files
//! went. Those inputs are optional; a diff leaves them out.

const rename = @This();

const std = @import("std");
const aegis = @import("aegis");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const hash = @import("../hash/hash.zig");
const odb_mod = @import("../odb/odb.zig");
const sorting = @import("../sorting.zig");
const similarity = @import("similarity.zig");
const attributes = @import("../patterns.zig").attributes;
const driver_mod = @import("driver.zig");

const Oid = hash.Oid;

/// Errors from pairing.
pub const Error = error{
    /// A path's object is not a blob.
    NotABlob,
    /// A `diff.<name>.binary` that is neither a boolean nor `auto`, which
    /// git dies on.
    InvalidDriverBinary,
} || Allocator.Error || odb_mod.Error || attributes.Error;

/// A mode as git keeps it, 0 for none.
pub const Mode = u32;

/// Whether a raw mode is a regular file.
pub fn isReg(mode: Mode) bool {
    return mode & 0o170000 == 0o100000;
}

/// One side of a pair: a path, and what was there.
pub const Spec = struct {
    path: []const u8,
    /// 0 when the side is absent.
    mode: Mode = 0,
    oid: Oid,
    /// How many destinations took this as their source.
    rename_used: u32 = 0,

    /// Whether the side is there.
    pub fn valid(s: *const Spec) bool {
        return s.mode != 0;
    }
};

/// A change: `one` before, `two` after.
pub const Pair = struct {
    one: *Spec,
    two: *Spec,
    /// The status letter, once the caller decides it.
    status: u8 = 0,
    /// The similarity, out of `similarity.max_score`, for a pair found
    /// here; a caller may reuse it.
    score: u32 = 0,
    /// Whether `one` was swapped in by the search.
    renamed: bool = false,
    /// git's `is_unmerged`: the path's conflict stages, `two` absent and
    /// `one` the tree's side where there is one. It is no rename source,
    /// though `-C` may copy from that side.
    unmerged: bool = false,
};

/// Why a directory matters: `dirs_removed`'s values.
pub const DirRelevance = struct {
    pub const not_relevant: i64 = 0;
    pub const for_ancestor: i64 = 1;
    pub const for_self: i64 = 2;
};

/// Why a source matters: `relevant_sources`' values.
pub const SourceRelevance = struct {
    pub const no_more: i64 = 0;
    pub const content: i64 = 1;
    pub const location: i64 = 2;
};

/// What the pairing is asked to do.
pub const Options = struct {
    /// `-C`: a modified file may be the source of a copy too.
    copies: bool = false,
    /// The least similarity a pair needs, out of `similarity.max_score`;
    /// zero is git's default of half.
    minimum_score: u32 = 0,
    /// The most sources times destinations scored, squared: git's
    /// `diff.renameLimit`. Zero or less is no limit.
    rename_limit: i64 = 1000,
    /// Whether an empty file can be the source or destination of a rename;
    /// a diff says yes and a merge no.
    rename_empty: bool = true,
    /// git's `single_follow`: the one path that may be a destination, for
    /// `git log --follow`; every other addition stays one.
    single_follow: ?[]const u8 = null,
    /// The only sources worth pairing, when the caller knows which.
    relevant_sources: ?*std.StringHashMapUnmanaged(i64) = null,
    /// The directories removed on this side, and why each matters.
    dirs_removed: ?*std.StringHashMapUnmanaged(i64) = null,
    /// Where the files of each removed directory went: old directory to
    /// new directory to count, filled here.
    dir_rename_count: ?*GitMap(*GitMap(i64)) = null,
    /// Renames found before, source to destination or to nothing for a
    /// deletion, counted towards the directories' moves.
    cached_pairs: ?*const GitMap(?[]const u8) = null,
    /// Blobs read from here rather than from the database: files of a
    /// working tree, as they would be stored, each under the name its bytes
    /// hash to, as git's `hash_filespec` names a file it read from the
    /// working tree.
    contents: ?*const std.AutoHashMapUnmanaged(Oid, []const u8) = null,
    /// The diff drivers the files take, which may say a file is text or
    /// binary whatever its bytes, and so whether the carriage returns of
    /// its line ends are scored.
    drivers: driver_mod.Drivers = .{},
};

/// What the pairing reports back.
pub const Outcome = struct {
    /// When the scoring was skipped for want of a higher limit, or left out
    /// the unchanged files `--find-copies-harder` offers, the limit that
    /// would have run it whole; otherwise 0.
    needed_limit: u64 = 0,
};

/// Pair the additions and deletions in `queue`, as `diffcore_rename`
/// does, and write the queue back as git does: a rename or copy stands
/// where its destination stood, and a deletion whose file went somewhere is
/// gone. What the queue and the maps of `options` are given is `arena`'s;
/// what the search needs besides goes when it ends.
pub fn detect(arena: Allocator, io: Io, db: *odb_mod.Odb, queue: *std.ArrayList(*Pair), options: Options) rename.Error!Outcome {
    var scratch: std.heap.ArenaAllocator = .init(db.allocator());
    defer scratch.deinit();
    var r: Run = .{ .arena = arena, .scratch = scratch.allocator(), .io = io, .db = db, .options = options };
    const empty = hash.Hasher.object(db.objectFormat(), "blob", "");
    for (queue.items) |p| {
        if (!p.one.valid()) {
            if (!p.two.valid()) continue;
            if (options.single_follow) |only| if (!std.mem.eql(u8, only, p.two.path)) continue;
            if (!options.rename_empty and p.two.oid.eql(empty)) continue;
            try r.dst.append(r.scratch, .{ .p = p });
        } else if (!options.rename_empty and p.one.oid.eql(empty)) {
            continue;
        } else if (!p.unmerged and !p.two.valid()) {
            try r.src.append(r.scratch, .{ .p = p, .score = p.score });
        } else if (options.copies) {
            p.one.rename_used += 1;
            try r.src.append(r.scratch, .{ .p = p, .score = p.score });
        }
    }
    var minimum = options.minimum_score;
    if (minimum == 0) minimum = similarity.default_minimum;
    if (r.dst.items.len != 0 and r.src.items.len != 0) try r.run(minimum);
    if (r.setup) try r.cleanupDirRenameInfo();

    var out: std.ArrayList(*Pair) = .empty;
    for (queue.items) |p| {
        if (p.unmerged or (!p.one.valid() and p.two.valid())) {
            try out.append(arena, p);
        } else if (p.one.valid() and !p.two.valid()) {
            if (p.one.rename_used == 0) try out.append(arena, p);
        } else if (!unmodified(p)) {
            try out.append(arena, p);
        }
    }
    queue.* = out;
    return .{ .needed_limit = r.needed_limit };
}

/// `diff_unmodified_pair`: the same file at the same path.
pub fn unmodified(p: *const Pair) bool {
    if (p.one.valid() != p.two.valid()) return false;
    if (p.one.mode != p.two.mode) return false;
    if (!std.mem.eql(u8, p.one.path, p.two.path)) return false;
    return p.one.oid.eql(p.two.oid);
}

/// `basename_same`.
pub fn basenameSame(src: []const u8, dst: []const u8) bool {
    var src_len = src.len;
    var dst_len = dst.len;
    while (src_len != 0 and dst_len != 0) {
        src_len -= 1;
        dst_len -= 1;
        const c1 = src[src_len];
        const c2 = dst[dst_len];
        if (c1 != c2) return false;
        if (c1 == '/') return true;
    }
    return (src_len == 0 or src[src_len - 1] == '/') and (dst_len == 0 or dst[dst_len - 1] == '/');
}

const unknown_dir = "/";

const Src = struct { p: *Pair, score: u32 };
const Dst = struct { p: *Pair, is_rename: bool = false };
const Score = struct { src: i32 = -1, dst: i32 = -1, score: u32 = 0, name_score: i32 = 0 };

/// What is known of one side of the pairs it is scored in: its size, and
/// its spans once a pair's sizes leave something to score.
const Side = struct { path: []const u8, oid: Oid, size: ?u64 = null, spans: ?similarity.Spans = null };

/// A blob, and what the driver of a path it stands at says of it: its spans
/// are the same wherever that is.
const Counted = struct { oid: Oid, binary: ?bool };

const Run = struct {
    /// What the caller keeps comes from here: the maps of `options`.
    arena: Allocator,
    /// What goes when the search ends.
    scratch: Allocator,
    io: Io,
    db: *odb_mod.Odb,
    options: Options,
    src: std.ArrayList(Src) = .empty,
    dst: std.ArrayList(Dst) = .empty,
    idx_map: std.StringHashMapUnmanaged(i64) = .empty,
    dir_rename_guess: std.StringHashMapUnmanaged([]const u8) = .empty,
    /// Each blob's size, read the first time it is weighed.
    sizes: std.AutoHashMapUnmanaged(Oid, u64) = .empty,
    /// Each blob's spans, counted the first time it is scored. The blob
    /// itself is let go once they are.
    spans: std.AutoHashMapUnmanaged(Counted, similarity.Spans) = .empty,
    /// `dir_rename_info.setup`: whether directory renames are tracked.
    setup: bool = false,
    needed_limit: u64 = 0,
    /// How many sources the search for identical files looked at, which is
    /// what it costs.
    looked: usize = 0,

    /// The size of `oid`'s blob, for which it is not read.
    fn sizeOf(r: *Run, oid: Oid) Error!u64 {
        if (r.options.contents) |held| if (held.get(oid)) |bytes| return bytes.len;
        if (r.sizes.get(oid)) |size| return size;
        const header = try r.db.readHeader(r.io, oid);
        if (header.type != .blob) return error.NotABlob;
        try r.sizes.put(r.scratch, oid, header.size);
        return header.size;
    }

    /// The spans of the regular file `side`, counted once for its blob.
    fn spansOf(r: *Run, side: *const Side) Error!similarity.Spans {
        const drivers = r.options.drivers;
        const taken = try drivers.of(r.scratch, r.io, .{ .path = side.path, .mode = .file });
        const what: Counted = .{ .oid = side.oid, .binary = try taken.says(drivers.config) };
        if (r.spans.get(what)) |found| return found;
        if (r.options.contents) |held| if (held.get(what.oid)) |bytes| return r.countSpans(what, bytes);
        const found = try r.db.read(r.io, what.oid);
        defer r.db.allocator().free(found.bytes);
        if (found.type != .blob) return error.NotABlob;
        return r.countSpans(what, found.bytes);
    }

    /// Count the spans of `bytes`, which are `what`'s, and keep them alone:
    /// counting takes more room than what it comes to.
    fn countSpans(r: *Run, what: Counted, bytes: []const u8) Allocator.Error!similarity.Spans {
        const gpa = r.db.allocator();
        var counted = try similarity.spansAs(gpa, bytes, what.binary orelse attributes.isBinaryForDiff(bytes));
        defer counted.deinit(gpa);
        const kept: similarity.Spans = .{ .size = counted.size, .entries = try r.scratch.dupe(similarity.Span, counted.entries) };
        try r.spans.put(r.scratch, what, kept);
        return kept;
    }

    /// `estimate_similarity`.
    fn estimate(r: *Run, one: *const Spec, two: *const Spec, minimum: u32) Error!u32 {
        if (!isReg(one.mode) or !isReg(two.mode)) return 0;
        var from: Side = .{ .path = one.path, .oid = one.oid };
        var into: Side = .{ .path = two.path, .oid = two.oid };
        return r.estimateSides(&from, &into, minimum);
    }

    /// `estimate` of two regular files, each side keeping what is learned of
    /// it for the next pair it is in. The sizes come first: a pair they rule
    /// out has neither blob read.
    fn estimateSides(r: *Run, from: *Side, into: *Side, minimum: u32) Error!u32 {
        const src_size = from.size orelse try r.sizeOf(from.oid);
        from.size = src_size;
        const dst_size = into.size orelse try r.sizeOf(into.oid);
        into.size = dst_size;
        if (similarity.sizesRuleOut(src_size, dst_size, minimum)) return 0;
        const src = from.spans orelse try r.spansOf(from);
        from.spans = src;
        const dst = into.spans orelse try r.spansOf(into);
        into.spans = dst;
        return similarity.scoreSpans(&src, &dst, minimum);
    }

    fn recordRenamePair(r: *Run, dst_index: usize, src_index: usize, score: u32) void {
        const src = r.src.items[src_index].p;
        const dst = r.dst.items[dst_index].p;
        src.one.rename_used += 1;
        r.dst.items[dst_index].is_rename = true;
        dst.one = src.one;
        dst.renamed = true;
        dst.score = if (std.mem.eql(u8, dst.one.path, dst.two.path)) r.src.items[src_index].score else score;
    }

    fn dirsRemoved(r: *Run) ?*std.StringHashMapUnmanaged(i64) {
        return r.options.dirs_removed;
    }

    fn countIncrement(r: *Run, old_dir: []const u8, new_dir: []const u8) Allocator.Error!void {
        const counts_map = r.options.dir_rename_count orelse return;
        const counts = counts_map.get(old_dir) orelse blk: {
            const created = try r.arena.create(GitMap(i64));
            created.* = .{};
            try counts_map.put(r.arena, old_dir, created);
            break :blk created;
        };
        if (counts.getPtr(new_dir)) |c| {
            c.* += 1;
        } else try counts.put(r.arena, new_dir, 1);
    }

    /// `update_dir_rename_counts`.
    fn updateDirRenameCounts(r: *Run, oldname: []const u8, newname: []const u8) Allocator.Error!void {
        if (!r.setup) return;
        const dirs_removed = r.dirsRemoved();
        var old_dir = oldname;
        var new_dir = newname;
        var first = true;
        while (true) {
            const old_split = splitLast(old_dir);
            old_dir = old_split.parent;
            if (dirs_removed) |d| {
                if (!d.contains(old_dir)) break;
            }
            const new_split = splitLast(new_dir);
            new_dir = new_split.parent;
            if (!first and !std.mem.eql(u8, old_split.component, new_split.component)) break;
            const drd_flag = if (dirs_removed) |d| d.get(old_dir) orelse DirRelevance.not_relevant else DirRelevance.not_relevant;
            if (drd_flag == DirRelevance.for_self or first) try r.countIncrement(old_dir, new_dir);
            first = false;
            if (drd_flag == DirRelevance.not_relevant) break;
            if (old_dir.len == 0 or new_dir.len == 0) break;
        }
    }

    fn splitLast(path: []const u8) struct { parent: []const u8, component: []const u8 } {
        if (std.mem.findScalarLast(u8, path, '/')) |slash| return .{ .parent = path[0..slash], .component = path[slash + 1 ..] };
        return .{ .parent = "", .component = path };
    }

    fn dirname(path: []const u8) []const u8 {
        return splitLast(path).parent;
    }

    fn basename(path: []const u8) []const u8 {
        return splitLast(path).component;
    }

    /// `find_exact_renames`: each destination looks only at the sources of
    /// its own object, found by name and in their order.
    fn findExactRenames(r: *Run) Allocator.Error!usize {
        const none = std.math.maxInt(usize);
        // The first source of each object, and after each source the next
        // one of its object: filled from the last, as git fills its table.
        var first: std.AutoHashMapUnmanaged(Oid, usize) = .empty;
        const next = try r.scratch.alloc(usize, r.src.items.len);
        var i = r.src.items.len;
        while (i > 0) {
            i -= 1;
            const found = try first.getOrPut(r.scratch, r.src.items[i].p.one.oid);
            next[i] = if (found.found_existing) found.value_ptr.* else none;
            found.value_ptr.* = i;
        }
        var renames: usize = 0;
        for (r.dst.items, 0..) |d, dst_index| {
            const target = d.p.two;
            var best: ?usize = null;
            var best_score: i32 = -1;
            var tries: u32 = 100;
            var link = first.getPtr(target.oid) orelse continue;
            while (link.* != none) {
                const src_index = link.*;
                const source = r.src.items[src_index].p.one;
                r.looked += 1;
                if (source.rename_used != 0 and !r.options.copies) {
                    // Gone, and to every later destination too.
                    link.* = next[src_index];
                    continue;
                }
                link = &next[src_index];
                if (!isReg(source.mode) or !isReg(target.mode)) {
                    if (source.mode != target.mode) continue;
                }
                var score: i32 = if (source.rename_used == 0) 1 else 0;
                score += if (basenameSame(source.path, target.path)) 1 else 0;
                if (score > best_score) {
                    best = src_index;
                    best_score = score;
                    if (score == 2) break;
                }
                tries -= 1;
                if (tries == 0) break;
            }
            if (best) |src_index| {
                r.recordRenamePair(dst_index, src_index, similarity.max_score);
                renames += 1;
            }
        }
        return renames;
    }

    /// `remove_unneeded_paths_from_src`.
    fn removeUnneededPathsFromSrc(r: *Run, interesting: ?*std.StringHashMapUnmanaged(i64)) void {
        if (r.options.copies and interesting == null) return;
        var kept: usize = 0;
        for (r.src.items) |s| {
            if (!r.options.copies and s.p.one.rename_used != 0) continue;
            if (interesting) |set| {
                if (!set.contains(s.p.one.path)) continue;
            }
            r.src.items[kept] = s;
            kept += 1;
        }
        r.src.shrinkRetainingCapacity(kept);
    }

    /// `initialize_dir_rename_info`.
    fn initializeDirRenameInfo(r: *Run) Allocator.Error!void {
        if (r.options.dirs_removed == null and r.options.relevant_sources == null) return;
        r.setup = true;
        for (r.dst.items, 0..) |d, i| {
            if (!d.is_rename) {
                try r.idx_map.put(r.scratch, d.p.two.path, @intCast(i));
                continue;
            }
            try r.updateDirRenameCounts(d.p.one.path, d.p.two.path);
        }
        if (r.options.cached_pairs) |cached| {
            var it = cached.iterator();
            while (it.next()) |node| {
                const new_name = node.value orelse continue;
                try r.updateDirRenameCounts(node.key, new_name);
            }
        }
        const counts_map = r.options.dir_rename_count orelse return;
        var it = counts_map.iterator();
        while (it.next()) |entry| {
            // `get_highest_rename_path`, in git's order.
            var highest: i64 = 0;
            var best: ?[]const u8 = null;
            var count_it = entry.value.iterator();
            while (count_it.next()) |c| {
                if (c.value > highest) {
                    highest = c.value;
                    best = c.key;
                }
            }
            try r.dir_rename_guess.put(r.scratch, entry.key, best orelse "");
        }
    }

    fn idxPossibleRename(r: *Run, filename: []const u8) Allocator.Error!i64 {
        if (!r.setup) return -1;
        const new_dir = r.dir_rename_guess.get(dirname(filename)) orelse return -1;
        const new_path = try std.mem.concat(r.scratch, u8, &.{ new_dir, "/", basename(filename) });
        return r.idx_map.get(new_path) orelse -1;
    }

    /// `find_basename_matches`.
    fn findBasenameMatches(r: *Run, minimum_score: u32) Error!usize {
        var renames: usize = 0;
        var sources: std.StringHashMapUnmanaged(i64) = .empty;
        var dests: std.StringHashMapUnmanaged(i64) = .empty;
        for (r.src.items, 0..) |s, i| {
            const base = basename(s.p.one.path);
            if (sources.contains(base)) try sources.put(r.scratch, base, -1) else try sources.put(r.scratch, base, @intCast(i));
        }
        for (r.dst.items, 0..) |d, i| {
            if (d.is_rename) continue;
            const base = basename(d.p.two.path);
            if (dests.contains(base)) try dests.put(r.scratch, base, -1) else try dests.put(r.scratch, base, @intCast(i));
        }
        for (r.src.items, 0..) |s, i| {
            const filename = s.p.one.path;
            if (r.options.relevant_sources) |relevant| {
                if (!relevant.contains(filename)) continue;
            }
            const base = basename(filename);
            var src_index: i64 = sources.get(base) orelse -1;
            if (dests.get(base)) |dest_value| {
                var dst_index = dest_value;
                if (src_index == -1 or dst_index == -1) {
                    src_index = @intCast(i);
                    dst_index = try r.idxPossibleRename(filename);
                }
                if (dst_index == -1) continue;
                const di: usize = @intCast(dst_index);
                if (r.dst.items[di].is_rename) continue;
                const si: usize = @intCast(src_index);
                const one = r.src.items[si].p.one;
                const two = r.dst.items[di].p.two;
                const score = try r.estimate(one, two, minimum_score);
                if (score < minimum_score) continue;
                r.recordRenamePair(di, si, score);
                renames += 1;
                try r.updateDirRenameCounts(one.path, two.path);
            }
        }
        return renames;
    }

    fn dirRenameAlreadyDeterminable(counts: *const GitMap(i64)) bool {
        var first: i64 = 0;
        var second: i64 = 0;
        var unknown: i64 = 0;
        var it = counts.iterator();
        while (it.next()) |c| {
            if (std.mem.eql(u8, c.key, unknown_dir)) {
                unknown = c.value;
            } else if (c.value >= first) {
                second = first;
                first = c.value;
            } else if (c.value >= second) {
                second = c.value;
            }
        }
        return first > second + unknown;
    }

    /// `handle_early_known_dir_renames`.
    fn handleEarlyKnownDirRenames(r: *Run) Allocator.Error!void {
        const dirs_removed = r.options.dirs_removed orelse return;
        const relevant = r.options.relevant_sources orelse return;
        for (r.src.items) |s| {
            var old_dir = dirname(s.p.one.path);
            while (old_dir.len != 0 and (dirs_removed.get(old_dir) orelse DirRelevance.not_relevant) != DirRelevance.not_relevant) {
                try r.countIncrement(old_dir, unknown_dir);
                old_dir = dirname(old_dir);
            }
        }
        if (r.options.dir_rename_count) |counts_map| {
            var it = counts_map.iterator();
            while (it.next()) |entry| {
                if ((dirs_removed.get(entry.key) orelse DirRelevance.not_relevant) == DirRelevance.for_self and dirRenameAlreadyDeterminable(entry.value)) {
                    try dirs_removed.put(r.arena, entry.key, DirRelevance.for_ancestor);
                }
            }
        }
        var kept: usize = 0;
        for (r.src.items) |s| {
            const val = relevant.get(s.p.one.path).?;
            if (val == SourceRelevance.location) {
                var removable = true;
                var dir = dirname(s.p.one.path);
                while (true) {
                    const res = dirs_removed.get(dir) orelse DirRelevance.not_relevant;
                    if (res == DirRelevance.not_relevant) break;
                    if (res == DirRelevance.for_self) {
                        removable = false;
                        break;
                    }
                    dir = dirname(dir);
                }
                if (removable) {
                    try relevant.put(r.arena, s.p.one.path, SourceRelevance.no_more);
                    continue;
                }
            }
            r.src.items[kept] = s;
            kept += 1;
        }
        r.src.shrinkRetainingCapacity(kept);
    }

    fn scoreCompare(a: Score, b: Score) i64 {
        if (a.dst < 0) return if (0 <= b.dst) 1 else 0;
        if (b.dst < 0) return -1;
        if (a.score == b.score) return @as(i64, b.name_score) - a.name_score;
        return @as(i64, b.score) - @as(i64, a.score);
    }

    fn recordIfBetter(m4: *[4]Score, o: Score) void {
        var worst: usize = 0;
        for (1..4) |i| {
            if (scoreCompare(m4[i], m4[worst]) > 0) worst = i;
        }
        if (scoreCompare(m4[worst], o) > 0) m4[worst] = o;
    }

    fn lessThanScore(_: void, a: Score, b: Score) bool {
        return scoreCompare(a, b) < 0;
    }

    /// `find_renames`.
    fn findRenames(r: *Run, mx: []const Score, minimum_score: u32, copies: bool) Allocator.Error!usize {
        var count: usize = 0;
        for (mx) |candidate| {
            if (candidate.dst < 0 or candidate.score < minimum_score) break;
            const di: usize = @intCast(candidate.dst);
            const si: usize = @intCast(candidate.src);
            if (r.dst.items[di].is_rename) continue;
            if (!copies and r.src.items[si].p.one.rename_used != 0) continue;
            r.recordRenamePair(di, si, candidate.score);
            count += 1;
            try r.updateDirRenameCounts(r.src.items[si].p.one.path, r.dst.items[di].p.two.path);
        }
        return count;
    }

    /// Whether scoring so many pairs is past the limit, a square of
    /// `rename_limit` on a side.
    fn overLimit(r: *const Run, num_destinations: usize, num_sources: usize) bool {
        if (r.options.rename_limit <= 0) return false;
        const limit: u64 = @intCast(r.options.rename_limit);
        return @as(u128, num_destinations) * num_sources > @as(u128, limit) * limit;
    }

    fn run(r: *Run, minimum_score: u32) Error!void {
        var rename_count = try r.findExactRenames();
        if (minimum_score == similarity.max_score) return;

        if (r.options.copies) {
            r.removeUnneededPathsFromSrc(r.options.relevant_sources);
        } else {
            const min_basename_score: u32 = minimum_score + @as(u32, @intFromFloat(0.5 * @as(f64, @floatFromInt(similarity.max_score - minimum_score))));
            r.removeUnneededPathsFromSrc(null);
            try r.initializeDirRenameInfo();
            rename_count += try r.findBasenameMatches(min_basename_score);
            r.removeUnneededPathsFromSrc(r.options.relevant_sources);
            try r.handleEarlyKnownDirRenames();
        }

        const num_destinations = r.dst.items.len - rename_count;
        const num_sources = r.src.items.len;
        if (num_destinations == 0 or num_sources == 0) return;

        // `too_many_rename_candidates`: past the limit with the unchanged
        // files `--find-copies-harder` offers, the changed ones are scored
        // alone where they are within it, as under `-C`.
        var skip_unmodified = false;
        if (r.overLimit(num_destinations, num_sources)) {
            r.needed_limit = @max(num_sources, num_destinations);
            var changed: usize = 0;
            for (r.src.items) |s| changed += @intFromBool(!unmodified(s.p));
            if (r.overLimit(num_destinations, changed)) return;
            skip_unmodified = true;
        }

        var mx: std.ArrayList(Score) = .empty;
        // What is learned of each source, as git keeps it on the file: the
        // matrix is then comparisons.
        const sources = try r.scratch.alloc(Side, r.src.items.len);
        for (sources, r.src.items) |*side, s| side.* = .{ .path = s.p.one.path, .oid = s.p.one.oid };
        for (r.dst.items, 0..) |d, i| {
            if (d.is_rename) continue;
            var m4: [4]Score = .{ .{}, .{}, .{}, .{} };
            const two = d.p.two;
            var into: Side = .{ .path = two.path, .oid = two.oid };
            for (r.src.items, sources, 0..) |s, *from, j| {
                if (skip_unmodified and unmodified(s.p)) continue;
                const one = s.p.one;
                const score: u32 = if (!isReg(one.mode) or !isReg(two.mode)) 0 else try r.estimateSides(from, &into, minimum_score);
                const this: Score = .{
                    .score = score,
                    .name_score = if (basenameSame(one.path, two.path)) 1 else 0,
                    .dst = @intCast(i),
                    .src = @intCast(j),
                };
                recordIfBetter(&m4, this);
            }
            try mx.appendSlice(r.scratch, &m4);
        }
        try sorting.stable(Score, r.scratch, mx.items, {}, lessThanScore);
        _ = try r.findRenames(mx.items, minimum_score, false);
        if (r.options.copies) _ = try r.findRenames(mx.items, minimum_score, true);
    }

    /// `cleanup_dir_rename_info`, keeping the counts: a directory that was
    /// not removed has no rename, and the unknown destinations go.
    fn cleanupDirRenameInfo(r: *Run) Allocator.Error!void {
        const counts_map = r.options.dir_rename_count orelse return;
        const dirs_removed = r.options.dirs_removed orelse return;
        var to_remove: std.ArrayList([]const u8) = .empty;
        var it = counts_map.iterator();
        while (it.next()) |entry| {
            if ((dirs_removed.get(entry.key) orelse DirRelevance.not_relevant) == DirRelevance.not_relevant) {
                try to_remove.append(r.scratch, entry.key);
                continue;
            }
            if (entry.value.contains(unknown_dir)) try entry.value.remove(r.arena, unknown_dir);
        }
        for (to_remove.items) |key| try counts_map.remove(r.arena, key);
    }
};

//=========================================================================
// git's hashmap, for iteration order
//=========================================================================

/// git's `strhash`: FNV-1 over the bytes, multiply then xor.
fn strhash(key: []const u8) u32 {
    var h: u32 = 0x811c9dc5;
    for (key) |c| h = (h *% 0x01000193) ^ c;
    return h;
}

/// A map that hands its entries back in the order git's `strmap` would:
/// FNV-1 over the key, a table of 64 buckets growing fourfold past 80%
/// full and shrinking when a fifth of that, each bucket a list with the
/// newest entry first, and the table read from the first bucket to the
/// last. Where git iterates one of its maps and the order decides an
/// answer, this decides it the same way.
pub fn GitMap(comptime V: type) type {
    return struct {
        const Self = @This();

        /// One entry.
        pub const Node = struct { key: []const u8, hash: u32, value: V, next: ?u32 };

        nodes: std.ArrayList(Node) = .empty,
        table: []?u32 = &.{},
        size: u32 = 0,
        grow_at: u32 = 0,
        shrink_at: u32 = 0,
        index: std.StringHashMapUnmanaged(u32) = .empty,

        fn allocTable(self: *Self, arena: Allocator, size: u32) Allocator.Error!void {
            // A bucket is the hash masked by `size - 1`, as git's is, and the
            // table never shrinks below its first size.
            aegis.assert.invariant(std.math.isPowerOfTwo(size), "a table's size is a power of two, so a hash masked by size - 1 is a bucket");
            aegis.assert.invariant(size >= 64, "a table never shrinks below its first size, 64");
            self.table = try arena.alloc(?u32, size);
            @memset(self.table, null);
            self.grow_at = @intCast(@as(u64, size) * 80 / 100);
            self.shrink_at = if (size <= 64) 0 else self.grow_at / 5;
        }

        fn rehash(self: *Self, arena: Allocator, new_size: u32) Allocator.Error!void {
            const old = self.table;
            try self.allocTable(arena, new_size);
            for (old) |head| {
                var at = head;
                while (at) |i| {
                    const next = self.nodes.items[i].next;
                    const b = self.nodes.items[i].hash & (new_size - 1);
                    self.nodes.items[i].next = self.table[b];
                    self.table[b] = i;
                    at = next;
                }
            }
        }

        /// The value at `key`, or `null`.
        pub fn get(self: *const Self, key: []const u8) ?V {
            const i = self.index.get(key) orelse return null;
            return self.nodes.items[i].value;
        }

        /// A pointer to the value at `key`, or `null`.
        pub fn getPtr(self: *Self, key: []const u8) ?*V {
            const i = self.index.get(key) orelse return null;
            return &self.nodes.items[i].value;
        }

        /// Whether `key` is in the map.
        pub fn contains(self: *const Self, key: []const u8) bool {
            return self.index.contains(key);
        }

        /// `strmap_put`: a new key goes into its bucket; an old one keeps
        /// its place and takes the new value.
        pub fn put(self: *Self, arena: Allocator, key: []const u8, value: V) Allocator.Error!void {
            if (self.index.get(key)) |i| {
                self.nodes.items[i].value = value;
                return;
            }
            if (self.table.len == 0) try self.allocTable(arena, 64);
            const owned = try arena.dupe(u8, key);
            const h = strhash(owned);
            const i: u32 = @intCast(self.nodes.items.len);
            const b = h & @as(u32, @intCast(self.table.len - 1));
            try self.nodes.append(arena, .{ .key = owned, .hash = h, .value = value, .next = self.table[b] });
            self.table[b] = i;
            try self.index.put(arena, owned, i);
            self.size += 1;
            if (self.size > self.grow_at) try self.rehash(arena, @intCast(self.table.len << 2));
            aegis.assert.invariant(self.size == self.index.count(), "self.size == self.index.count()");
        }

        /// `strmap_remove`.
        pub fn remove(self: *Self, arena: Allocator, key: []const u8) Allocator.Error!void {
            const i = self.index.get(key) orelse return;
            _ = self.index.remove(key);
            const b = self.nodes.items[i].hash & @as(u32, @intCast(self.table.len - 1));
            var link: *?u32 = &self.table[b];
            while (link.*) |at| {
                if (at == i) {
                    link.* = self.nodes.items[at].next;
                    break;
                }
                link = &self.nodes.items[at].next;
            }
            self.size -= 1;
            if (self.size < self.shrink_at) try self.rehash(arena, @intCast(self.table.len >> 2));
            aegis.assert.invariant(self.size == self.index.count(), "the count of entries is the index's count after a removal");
        }

        /// A walk in git's order.
        pub const Iterator = GitMapIterator(Self);

        /// Every entry, in git's order.
        pub fn iterator(self: *const Self) Iterator {
            return .{ .map = self };
        }
    };
}

/// A walk over a `GitMap` in git's order: bucket by bucket from the first,
/// each bucket's list newest first.
pub fn GitMapIterator(comptime Map: type) type {
    return struct {
        const Self = @This();

        map: *const Map,
        bucket: usize = 0,
        at: ?u32 = null,

        /// The next entry, or `null`.
        pub fn next(it: *Self) ?*const Map.Node {
            while (true) {
                if (it.at) |i| {
                    it.at = it.map.nodes.items[i].next;
                    return &it.map.nodes.items[i];
                }
                if (it.bucket >= it.map.table.len) return null;
                it.at = it.map.table[it.bucket];
                it.bucket += 1;
            }
        }
    };
}

//=========================================================================
// Tests
//=========================================================================

const expect = @import("../testing/expect.zig");

/// Pair `n` files moved from one directory to another, each with contents
/// of its own or all with the `same`, and return how many sources that took
/// a look at.
fn lookedAt(n: usize, same: bool) !usize {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var r: Run = .{ .arena = a, .scratch = a, .io = undefined, .db = undefined, .options = .{} };
    const absent = Oid.zero(.sha1);
    for (0..n) |i| {
        const oid = hash.Hasher.object(.sha1, "blob", try a.print("{d}\n", .{if (same) 0 else i}));
        const from = try a.print("from/{d}", .{i});
        const to = try a.print("to/{d}", .{i});
        const specs = try a.create([4]Spec);
        specs.* = .{
            .{ .path = from, .mode = 0o100644, .oid = oid },
            .{ .path = from, .oid = absent },
            .{ .path = to, .oid = absent },
            .{ .path = to, .mode = 0o100644, .oid = oid },
        };
        const pairs = try a.create([2]Pair);
        pairs.* = .{ .{ .one = &specs[0], .two = &specs[1] }, .{ .one = &specs[2], .two = &specs[3] } };
        try r.src.append(a, .{ .p = &pairs[0], .score = 0 });
        try r.dst.append(a, .{ .p = &pairs[1] });
    }
    try expect.equal(n, try r.findExactRenames());
    // The most similar of the identical sources is the one of the same name.
    for (r.src.items, r.dst.items) |s, d| try std.testing.expectEqualStrings(s.p.one.path, d.p.one.path);
    return r.looked;
}

test "a file moved unchanged is looked for among the files of its contents, not among all that moved" {
    for ([_]usize{ 500, 2000 }) |n| {
        for ([_]bool{ false, true }) |same| {
            const looked = try lookedAt(n, same);
            if (looked > 2 * n) {
                std.debug.print("{d} files moved, {d} sources looked at\n", .{ n, looked });
                return error.TestUnexpectedResult;
            }
        }
    }
}
