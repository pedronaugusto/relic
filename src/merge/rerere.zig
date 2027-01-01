//! Reusing recorded resolutions: `git rerere`, as the commands that stop on
//! a conflict run it.
//!
//! When a merge, cherry-pick, revert or rebase stops with a text conflict,
//! the conflict is taken down in `.git/rr-cache/<id>/preimage`: the file
//! with its markers stripped to the bare `<<<<<<<`, `=======` and
//! `>>>>>>>`, the base's lines of a `diff3` conflict dropped, and each
//! conflict's two sides put in byte order, so that the same conflict met
//! from either side has the same name -- the hash of each conflict's two
//! sides, NUL after each. When the conflict is resolved and committed, the
//! file as it was committed is kept beside it as `postimage`. The next time
//! a conflict of that name comes up, the change from the preimage to the
//! postimage is merged into it; if that goes cleanly the file is written
//! resolved, and with `rerere.autoUpdate` staged. `MERGE_RR` lists the
//! paths in play, one `<id>\t<path>` and a NUL each. All of it is git's
//! format, byte for byte, so git and this read each other's records.
//!
//! It runs when `rerere.enabled` says so, or when that is unset and
//! `.git/rr-cache` is there, as with git.
//!
//! The subcommands are here too: `status`, `remaining` and `diff` read the
//! records, `forget` drops a recorded resolution so the conflict can be
//! resolved again, and `gc` prunes old records against a time the caller
//! gives, since nothing here reads a clock.

const ErrorNamespace = @This();
const Self = @This();

const std = @import("std");
const expect = @import("shakedown").expect;
const aegis = @import("aegis");
const input = @import("input.zig");
const decimal = @import("../text.zig").decimal;
const date = @import("../text.zig").date;
const state_file = @import("../repo/state.zig");
const shakedown = @import("shakedown");
const path_mod = @import("../names.zig").path;
const Allocator = std.mem.Allocator;
const Io = std.Io;

const hash = @import("../hash/hash.zig");
const object = @import("../object/object.zig");
const index_mod = @import("../index/index.zig");
const rule_files = @import("../index/rule_files.zig");
const repo_mod = @import("../repo/repo.zig");
const worktree = @import("../checkout/checkout.zig");
const convert = @import("../checkout/convert.zig");
const Grants = @import("../repo/grants.zig").Grants;
const program = @import("../process.zig").program;
const attributes = @import("../patterns.zig").attributes;
const blob_merge = @import("blob_merge.zig");
const fs = @import("../fs/fs.zig");
const disk_names = @import("../fs.zig").disk_names;
const head_mod = @import("../repo/head.zig");
const hooks = @import("../hooks.zig");
const diff_mod = @import("../diff/diff.zig");
const pathspec_mod = @import("../patterns.zig").pathspec;
const config_mod = @import("../config/config.zig");

const Oid = hash.Oid;
const Index = index_mod.Index;
const Repository = repo_mod.Repository;

/// Errors from reusing resolutions.
pub const Error = error{
    /// `merge.conflictStyle` is bare or names a style git does not know,
    /// which git dies on.
    InvalidConflictStyle,
    /// `MERGE_RR` does not say what git writes there.
    MalformedMergeRr,
    /// The repository has no working tree.
    BareRepository,
    /// A path's `merge` attribute names a driver `merge.<name>.driver`
    /// configures, which is a program this does not run.
    UnsupportedMergeDriver,
    /// `gc.rerereResolved` or `gc.rerereUnresolved` is a date rather than
    /// a number of days, `never` or `now`.
    UnsupportedExpiry,
    /// `diff` could not read a conflict's preimage or the file it is
    /// compared with, where git stops with "unable to generate diff".
    UnreadableForDiff,
} || pathspec_mod.Error || pathspec_mod.MatchError || diff_mod.TextError || head_mod.Error || odb_errors || worktree.Error || repo_mod.Error || index_mod.WriteError || index_mod.ReadError;

const odb_errors = @import("../odb/odb.zig").Error;

/// How a run goes.
pub const Options = struct {
    /// Stage a file a recorded resolution resolved: `--rerere-autoupdate`
    /// when `true`, `--no-rerere-autoupdate` when `false`, and
    /// `rerere.autoUpdate` when `null`.
    autoupdate: ?bool = null,
    /// The filters a resolution is staged through. With none a required one
    /// is refused and any other passed over. No hook runs here.
    grants: Grants,
};

/// What a run did, path by path, as git reports it.
pub const Outcome = struct {
    pub const Error = ErrorNamespace.Error;

    gpa: Allocator,
    arena: std.heap.ArenaAllocator.State,
    /// "Recorded preimage for '<path>'".
    recorded_preimage: []const []const u8 = &.{},
    /// "Recorded resolution for '<path>'.".
    recorded_resolution: []const []const u8 = &.{},
    /// "Resolved '<path>' using previous resolution.".
    resolved: []const []const u8 = &.{},
    /// "Staged '<path>' using previous resolution.".
    staged: []const []const u8 = &.{},

    /// Release the lists.
    pub fn deinit(o: *Outcome) void {
        var arena = o.arena.promote(o.gpa);
        arena.deinit();
        o.* = undefined;
    }
};

/// Whether rerere runs here: `rerere.enabled`, or, unset, whether
/// `.git/rr-cache` is there. A cancel that lands in looking for it is
/// returned; any other failure to look reads as not there, as git reads it.
pub fn enabled(io: Io, repo: *Repository) (config_mod.ValueError || Io.Cancelable)!bool {
    if (repo.configuration().get("rerere.enabled") == null) return state_file.exists(io, repo.commonDirectory(), "rr-cache");
    return repo.configuration().getBool("rerere.enabled", false);
}

const has_postimage: u8 = 1;
const has_preimage: u8 = 2;

const Id = struct {
    hex: []const u8,
    variant: i32 = -1,
};

const Run = struct {
    gpa: Allocator,
    arena: Allocator,
    io: Io,
    repo: *Repository,
    /// The working tree, which `repo` keeps open.
    wt: aegis.own.Unowned(Io.Dir),
    rules: worktree.Rules,
    /// Per conflict name, which variants have a preimage and a postimage.
    dirs: std.StringHashMapUnmanaged(std.ArrayList(u8)) = .empty,
    /// `MERGE_RR.lock`, held from `MERGE_RR`'s read to its write, as git's
    /// `setup_rerere` holds it: a second rerere in the same repository is
    /// refused rather than losing the first one's records.
    lock: ?fs.LockFile = null,
    lock_buffer: [4096]u8 = undefined,

    /// Take `MERGE_RR.lock`. `r` stays where it is until `release`.
    fn hold(r: *Run) Error!void {
        r.lock = try fs.LockFile.open(r.gpa, r.io, r.repo.gitDirectory(), .{ .sub_path = "MERGE_RR", .buffer = &r.lock_buffer }, .{ .sync = .none, .shared = r.repo.sharedPermissions(), .write_pid = r.repo.lockfilePid() });
    }

    /// Give `MERGE_RR.lock` up, `MERGE_RR` unchanged unless it was written.
    fn release(r: *Run) void {
        if (r.lock) |*lock| lock.deinit(r.io);
        r.lock = null;
    }

    fn pathOf(r: *Run, id: Id, file: []const u8) Allocator.Error![]const u8 {
        if (id.variant <= 0) return r.arena.print("rr-cache/{s}/{s}", .{ id.hex, file });
        return r.arena.print("rr-cache/{s}/{s}.{d}", .{ id.hex, file, id.variant });
    }

    /// `find_rerere_dir` and `scan_rerere_dir`.
    fn status(r: *Run, hex: []const u8) Error!*std.ArrayList(u8) {
        const slot = try r.dirs.getOrPut(r.arena, hex);
        if (slot.found_existing) return slot.value_ptr;
        slot.key_ptr.* = try r.arena.dupe(u8, hex);
        slot.value_ptr.* = .empty;
        const sub = try r.arena.print("rr-cache/{s}", .{hex});
        var dir = r.repo.commonDirectory().openDir(r.io, sub, .{ .iterate = true }) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => return slot.value_ptr,
        };
        defer dir.close(r.io);
        var it = dir.iterate();
        while (try it.next(r.io)) |entry| {
            if (variantOf(entry.name, "postimage")) |v| {
                try fit(r.arena, slot.value_ptr, v);
                slot.value_ptr.items[@intCast(v)] |= has_postimage;
            } else if (variantOf(entry.name, "preimage")) |v| {
                try fit(r.arena, slot.value_ptr, v);
                slot.value_ptr.items[@intCast(v)] |= has_preimage;
            }
        }
        return slot.value_ptr;
    }

    /// `sub` of the rr-cache, or null where it cannot be read; a cancel is
    /// returned.
    fn readFile(r: *Run, sub: []const u8) (Io.Cancelable || Allocator.Error)!?[]u8 {
        return state_file.read(r.arena, r.io, r.repo.commonDirectory(), sub) catch |err| switch (err) {
            error.Canceled, error.OutOfMemory => |e| e,
            else => null,
        };
    }

    fn writeFile(r: *Run, sub: []const u8, bytes: []const u8) Error!void {
        try state_file.write(r.io, r.repo.commonDirectory(), sub, bytes);
    }

    fn removeFile(r: *Run, sub: []const u8) Error!void {
        try state_file.remove(r.io, r.repo.commonDirectory(), sub);
    }

    /// The attributes of `path`, from every file git reads them from: the
    /// `.gitattributes` of the working tree's directories down to it too.
    fn attributesOf(r: *Run, path: []const u8) Error!attributes.Attributes {
        const attrs = r.rules.attrs orelse return .{ .items = &.{} };
        try attrs.enter(r.io, r.rules.from(r.wt.get()), path);
        return attrs.lookup(r.arena, path, .file);
    }

    fn markerSize(r: *Run, path: []const u8) Error!u32 {
        return (try r.attributesOf(path)).conflictMarkerSize();
    }
};

/// The variant a file in a conflict's directory is: `name` itself is 0,
/// `name.<n>` is n.
fn variantOf(file: []const u8, name: []const u8) ?i32 {
    if (std.mem.eql(u8, file, name)) return 0;
    if (!std.mem.startsWith(u8, file, name) or file.len <= name.len + 1 or file[name.len] != '.') return null;
    return parseVariant(file[name.len + 1 ..]);
}

/// The most variants one conflict may have. Each conflict's variants are
/// kept as a list as long as the highest, so a file name or a record past
/// this is not taken as rerere's: no repository records thousands of
/// resolutions of one conflict.
const max_variant: i32 = 1 << 16;

/// A variant as rerere writes one: decimal digits, no sign, at most
/// `max_variant`.
fn parseVariant(text: []const u8) ?i32 {
    const variant = decimal.digits(i32, text) orelse return null;
    return if (variant <= max_variant) variant else null;
}

fn fit(arena: Allocator, list: *std.ArrayList(u8), variant: i32) Allocator.Error!void {
    aegis.assert.invariant(variant >= 0, "variant >= 0");
    aegis.assert.invariant(variant <= max_variant, "variant <= max_variant");
    // The assertion keeps the variant small and not negative.
    const want: usize = @intCast(variant + 1);
    while (list.items.len < want) try list.append(arena, 0);
}

/// `is_cmarker`: exactly `size` of `c`, then whitespace -- a space for `<`
/// and `>`, whose markers always carry a label.
fn isMarker(line: []const u8, c: u8, size: u32) bool {
    if (line.len < size) return false;
    for (line[0..size]) |b| {
        if (b != c) return false;
    }
    if (line.len == size) return false;
    const next = line[size];
    if ((c == '<' or c == '>') and next != ' ') return false;
    return next == ' ' or next == '\t' or next == '\n' or next == '\r';
}

/// The lines of `bytes`, each with its newline.
const Lines = struct {
    bytes: []const u8,
    at: usize = 0,

    fn next(l: *Lines) ?[]const u8 {
        if (l.at >= l.bytes.len) return null;
        const end = if (std.mem.findScalarPos(u8, l.bytes, l.at, '\n')) |nl| nl + 1 else l.bytes.len;
        const line = l.bytes[l.at..end];
        l.at = end;
        return line;
    }
};

/// What `handle_path` makes of a file: whether it has conflicts, its
/// normalized form, and its conflict name.
const Normalized = struct {
    conflicts: i8,
    text: []const u8,
    id: ?[]const u8,
};

/// How many conflicts deep a file is read. One inside another is a file
/// merged again with its markers still in it, a few deep at most; the
/// conflicts of a file that nests deeper cannot be parsed.
const max_nesting = 128;

/// `handle_conflict`: one conflict, `depth` deep, from after its `<`
/// marker, into `out`, which is `gpa`'s. A conflict's text is let go once
/// it is in the one around it.
fn handleConflict(gpa: Allocator, out: *std.ArrayList(u8), lines: *Lines, size: u32, hasher: ?*hash.Hasher, depth: u32) Allocator.Error!i8 {
    var one: std.ArrayList(u8) = .empty;
    defer one.deinit(gpa);
    var two: std.ArrayList(u8) = .empty;
    defer two.deinit(gpa);
    const Hunk = enum { side1, side2, original };
    var hunk: Hunk = .side1;
    while (lines.next()) |line| {
        if (isMarker(line, '<', size)) {
            if (depth == max_nesting) break;
            var nested: std.ArrayList(u8) = .empty;
            defer nested.deinit(gpa);
            if (try handleConflict(gpa, &nested, lines, size, null, depth + 1) < 0) break;
            if (hunk == .side1) try one.appendSlice(gpa, nested.items) else try two.appendSlice(gpa, nested.items);
        } else if (isMarker(line, '|', size)) {
            if (hunk != .side1) break;
            hunk = .original;
        } else if (isMarker(line, '=', size)) {
            if (hunk != .side1 and hunk != .original) break;
            hunk = .side2;
        } else if (isMarker(line, '>', size)) {
            if (hunk != .side2) break;
            if (std.mem.order(u8, one.items, two.items) == .gt) std.mem.swap(std.ArrayList(u8), &one, &two);
            try putMarker(gpa, out, '<', size);
            try out.appendSlice(gpa, one.items);
            try putMarker(gpa, out, '=', size);
            try out.appendSlice(gpa, two.items);
            try putMarker(gpa, out, '>', size);
            if (hasher) |h| {
                h.update(one.items);
                h.update(&.{0});
                h.update(two.items);
                h.update(&.{0});
            }
            return 1;
        } else switch (hunk) {
            .side1 => try one.appendSlice(gpa, line),
            .original => {},
            .side2 => try two.appendSlice(gpa, line),
        }
    }
    return -1;
}

fn putMarker(gpa: Allocator, out: *std.ArrayList(u8), c: u8, size: u32) Allocator.Error!void {
    for (0..size) |_| try out.append(gpa, c);
    try out.append(gpa, '\n');
}

/// `handle_path`. What comes back is `arena`'s.
fn normalize(gpa: Allocator, arena: Allocator, bytes: []const u8, size: u32, kind: hash.Kind) Allocator.Error!Normalized {
    var hasher: hash.Hasher = .init(kind);
    var out: std.ArrayList(u8) = .empty;
    var lines: Lines = .{ .bytes = bytes };
    var conflicts: i8 = 0;
    while (lines.next()) |line| {
        if (isMarker(line, '<', size)) {
            var chunk: std.ArrayList(u8) = .empty;
            defer chunk.deinit(gpa);
            conflicts = try handleConflict(gpa, &chunk, &lines, size, &hasher, 1);
            if (conflicts < 0) break;
            try out.appendSlice(arena, chunk.items);
        } else try out.appendSlice(arena, line);
    }
    var id: ?[]const u8 = null;
    if (conflicts > 0) {
        var buf: [hash.max_hex_len]u8 = undefined;
        id = try arena.dupe(u8, hasher.final().hex(&buf));
    }
    return .{ .conflicts = conflicts, .text = out.items, .id = id };
}

/// `repo_rerere`: record the preimages of new text conflicts, replay a
/// recorded resolution where one merges cleanly, and record the
/// resolution of each path in `MERGE_RR` that is no longer conflicted.
/// `index` is the index as the conflict left it; a path a resolution is
/// staged for is changed in it, and the caller writes it. Nothing happens
/// when rerere is not enabled.
pub fn run(gpa: Allocator, io: Io, repo: *Repository, index: *Index, options: Options) Self.Error!Outcome {
    var arena_instance: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena_instance.deinit();
    const arena = arena_instance.allocator();
    var outcome: Outcome = .{ .gpa = gpa, .arena = undefined };
    if (!try enabled(io, repo)) {
        outcome.arena = arena_instance.state;
        return outcome;
    }
    const wt = repo.workDirectory() orelse return error.BareRepository;
    // `rerere.enabled` true makes the directory.
    try fs.makeDirs(io, repo.commonDirectory(), "rr-cache", repo.sharedPermissions());

    var state = try repo.loadWorktree(io, .{ .filters = options.grants.filters });
    defer state.deinit(io);
    var r: Run = .{ .gpa = gpa, .arena = arena, .io = io, .repo = repo, .wt = .of(wt), .rules = state.rules().over(index, repo.objectDatabase()) };
    const autoupdate = options.autoupdate orelse (try repo.configuration().getBool("rerere.autoupdate", false));

    try r.hold();
    defer r.release();
    var rr = try readMergeRr(&r);

    // `find_conflict`: regular files at both stage 2 and stage 3.
    var conflicts: std.ArrayList([]const u8) = .empty;
    var i: usize = 0;
    const entries = index.entries.items;
    while (i < entries.len) {
        const e = entries[i];
        if (e.stage == 0) {
            i += 1;
            continue;
        }
        var j = i;
        while (j < entries.len and entries[j].stage == 1 and std.mem.eql(u8, entries[j].path, e.path)) j += 1;
        if (j + 1 < entries.len and entries[j].stage == 2 and entries[j + 1].stage == 3 and
            std.mem.eql(u8, entries[j + 1].path, e.path) and isReg(entries[j].mode) and isReg(entries[j + 1].mode))
        {
            try conflicts.append(arena, try arena.dupe(u8, e.path));
        }
        while (j < entries.len and std.mem.eql(u8, entries[j].path, e.path)) j += 1;
        i = j;
    }

    // `do_plain_rerere`.
    for (conflicts.items) |path| {
        const bytes = (try readWorktree(&r, path)) orelse continue;
        const n = try normalize(gpa, arena, bytes, try r.markerSize(path), repo.objectFormat());
        if (n.conflicts != 0) {
            if (rr.get(path)) |existing| {
                if (existing) |id| try removeVariant(&r, id);
                _ = rr.orderedRemove(path);
            }
        }
        if (n.conflicts < 1) continue;
        try rr.put(arena, path, .{ .hex = n.id.? });
        _ = try r.status(n.id.?);
        const sub = try arena.print("rr-cache/{s}", .{n.id.?});
        try fs.makeDirs(io, repo.commonDirectory(), sub, repo.sharedPermissions());
    }
    sortRr(&rr);

    var recorded_preimage: std.ArrayList([]const u8) = .empty;
    var recorded_resolution: std.ArrayList([]const u8) = .empty;
    var resolved: std.ArrayList([]const u8) = .empty;
    var update: std.ArrayList([]const u8) = .empty;
    for (rr.keys(), rr.values()) |path, *slot| {
        const id = slot.* orelse continue;
        const outcome_kind = try oneAtPath(&r, path, id, autoupdate);
        switch (outcome_kind.kind) {
            .recorded_resolution => try recorded_resolution.append(arena, path),
            .resolved => try resolved.append(arena, path),
            .staged => try update.append(arena, path),
            .recorded_preimage => try recorded_preimage.append(arena, path),
            .none => {},
        }
        slot.* = outcome_kind.id;
    }
    if (update.items.len != 0) try stagePaths(&r, index, update.items, options.grants.programs);

    try writeMergeRr(&r, &rr);

    outcome.recorded_preimage = try recorded_preimage.toOwnedSlice(arena);
    outcome.recorded_resolution = try recorded_resolution.toOwnedSlice(arena);
    outcome.resolved = try resolved.toOwnedSlice(arena);
    outcome.staged = try update.toOwnedSlice(arena);
    outcome.arena = arena_instance.state;
    return outcome;
}

/// `read_rr`: `MERGE_RR`'s records, by path, each conflict's directory
/// scanned on the way.
fn readMergeRr(r: *Run) Error!std.array_hash_map.String(?Id) {
    const text = (try state_file.read(r.arena, r.io, r.repo.gitDirectory(), "MERGE_RR")) orelse return .empty;
    var rr = try parseMergeRr(r.arena, text, r.repo.objectFormat());
    for (rr.values()) |slot| {
        const id = slot.?;
        try fit(r.arena, try r.status(id.hex), id.variant);
    }
    sortRr(&rr);
    return rr;
}

/// The records of a `MERGE_RR`: `<id>[.<variant>]`, a tab and a path,
/// each ended by a NUL.
fn parseMergeRr(arena: Allocator, text: []const u8, kind: hash.Kind) (Allocator.Error || error{MalformedMergeRr})!std.array_hash_map.String(?Id) {
    var rr: std.array_hash_map.String(?Id) = .empty;
    const hex_len = kind.hexLen();
    var records = std.mem.splitScalar(u8, text, 0);
    while (records.next()) |record| {
        if (record.len == 0) continue;
        if (record.len < hex_len + 2) return error.MalformedMergeRr;
        const hex = record[0..hex_len];
        _ = Oid.parse(kind, hex) catch return error.MalformedMergeRr;
        var rest = record[hex_len..];
        var variant: i32 = 0;
        if (rest[0] == '.') {
            const tab = std.mem.findScalar(u8, rest, '\t') orelse return error.MalformedMergeRr;
            variant = parseVariant(rest[1..tab]) orelse return error.MalformedMergeRr;
            rest = rest[tab..];
        }
        if (rest[0] != '\t') return error.MalformedMergeRr;
        // The path is read and rewritten in the working tree.
        if (disk_names.tooLong(rest[1..])) return error.MalformedMergeRr;
        const path = (path_mod.checked(rest[1..], .{ .use = .stored, .protect = .{ .ntfs = true, .hfs = true } }) catch return error.MalformedMergeRr).bytes;
        try rr.put(arena, try arena.dupe(u8, path), .{ .hex = try arena.dupe(u8, hex), .variant = variant });
    }
    return rr;
}

/// Keys in byte order, as git's `string_list` sorts them.
pub const KeyOrder = struct {
    keys: []const []const u8,
    pub fn lessThan(o: KeyOrder, a: usize, b: usize) bool {
        return std.mem.order(u8, o.keys[a], o.keys[b]) == .lt;
    }
};

/// The records in path order, as git's `string_list` keeps them.
fn sortRr(rr: *std.array_hash_map.String(?Id)) void {
    rr.sort(KeyOrder{ .keys = rr.keys() });
}

/// `write_rr`: every record with a conflict name, `<id>[.<variant>]`, a
/// tab, the path and a NUL.
fn writeMergeRr(r: *Run, rr: *const std.array_hash_map.String(?Id)) Error!void {
    var out: std.ArrayList(u8) = .empty;
    const hex_len = r.repo.objectFormat().hexLen();
    for (rr.keys(), rr.values()) |path, slot| {
        const id = slot orelse continue;
        // What `parseMergeRr` takes back: a name of the format's length, a
        // variant that is not negative, and a path no NUL ends early.
        aegis.assert.invariant(id.hex.len == hex_len, "a conflict's name is as long as the format's hex names");
        aegis.assert.invariant(id.variant >= 0, "id.variant >= 0");
        aegis.assert.invariant(path.len != 0, "a record's path is not empty");
        aegis.assert.invariant(std.mem.findScalar(u8, path, 0) == null, "a record's path holds no NUL, which ends a record");
        if (id.variant > 0) {
            try out.print(r.arena, "{s}.{d}\t{s}", .{ id.hex, id.variant, path });
        } else try out.print(r.arena, "{s}\t{s}", .{ id.hex, path });
        try out.append(r.arena, 0);
    }
    const lock = &r.lock.?;
    try lock.writeAll(out.items);
    try lock.commit(r.io);
}

/// Whether `name` is a conflict's directory in `rr-cache`: an object name
/// in the format's hex, as git's `get_oid_hex` takes one, either case.
fn isConflictName(kind: hash.Kind, name: []const u8) bool {
    if (name.len != kind.hexLen()) return false;
    for (name) |c| if (!std.ascii.isHex(c)) return false;
    return true;
}

fn isReg(mode: object.Mode) bool {
    return mode == .file or mode == .exec;
}

/// `path` in the working tree, or null where it cannot be read; a cancel
/// is returned.
fn readWorktree(r: *Run, path: []const u8) (Io.Cancelable || Allocator.Error)!?[]u8 {
    return input.file(r.io, r.wt.get(), path, r.arena, .conflicted_file) catch |err| switch (err) {
        error.Canceled, error.OutOfMemory => |e| e,
        else => null,
    };
}

fn removeVariant(r: *Run, id: Id) Error!void {
    try r.removeFile(try r.pathOf(id, "postimage"));
    try r.removeFile(try r.pathOf(id, "preimage"));
    const st = try r.status(id.hex);
    if (id.variant >= 0 and @as(usize, @intCast(id.variant)) < st.items.len) st.items[@intCast(id.variant)] = 0;
}

const OneKind = enum { none, recorded_resolution, resolved, staged, recorded_preimage };

/// `do_rerere_one_path`.
fn oneAtPath(r: *Run, path: []const u8, id_in: Id, autoupdate: bool) Error!struct { kind: OneKind, id: ?Id } {
    var id = id_in;
    const st = try r.status(id.hex);
    const size = try r.markerSize(path);

    // Resolved by hand already?
    if (id.variant >= 0) {
        if (try readWorktree(r, path)) |bytes| {
            const n = try normalize(r.gpa, r.arena, bytes, size, r.repo.objectFormat());
            if (n.conflicts == 0) {
                const postimage = try r.pathOf(id, "postimage");
                try r.writeFile(postimage, bytes);
                // Not the preimage: git leaves that one to the umask.
                try fs.adjustShared(r.io, r.repo.commonDirectory(), postimage, r.repo.sharedPermissions());
                st.items[@intCast(id.variant)] |= has_postimage;
                return .{ .kind = .recorded_resolution, .id = null };
            }
        }
    }

    // Does a recorded resolution apply cleanly?
    var variant: i32 = 0;
    while (variant < st.items.len) : (variant += 1) {
        const both = has_preimage | has_postimage;
        if (st.items[@intCast(variant)] & both != both) continue;
        const vid: Id = .{ .hex = id.hex, .variant = variant };
        if (!try replay(r, vid, path, size)) continue;
        if (0 <= id.variant and id.variant != variant) try removeVariant(r, id);
        return .{ .kind = if (autoupdate) .staged else .resolved, .id = null };
    }

    // None does: a new variant, and its preimage.
    if (id.variant < 0) {
        var v: i32 = 0;
        while (v < st.items.len and st.items[@intCast(v)] != 0) v += 1;
        id.variant = v;
    }
    try fit(r.arena, st, id.variant);
    if (try readWorktree(r, path)) |bytes| {
        const n = try normalize(r.gpa, r.arena, bytes, size, r.repo.objectFormat());
        const preimage = try r.pathOf(id, "preimage");
        // Markers that say no conflict have no preimage: what comes before
        // them would pass for one. git's `handle_file` takes the file away.
        if (n.conflicts < 0) try r.removeFile(preimage) else try r.writeFile(preimage, n.text);
    }
    if (st.items[@intCast(id.variant)] & has_postimage != 0) {
        try r.removeFile(try r.pathOf(id, "postimage"));
        st.items[@intCast(id.variant)] &= ~has_postimage;
    }
    st.items[@intCast(id.variant)] |= has_preimage;
    return .{ .kind = .recorded_preimage, .id = id };
}

/// `merge`: the change from `vid`'s preimage to its postimage, merged into
/// the conflict at `path`; the file is rewritten when that is clean.
fn replay(r: *Run, vid: Id, path: []const u8, size: u32) Error!bool {
    const bytes = (try readWorktree(r, path)) orelse return false;
    const n = try normalize(r.gpa, r.arena, bytes, size, r.repo.objectFormat());
    if (n.conflicts < 0) return false;
    try r.writeFile(try r.pathOf(vid, "thisimage"), n.text);
    const merged = (try tryMerge(r, vid, path, n.text, size)) orelse return false;
    // A replay marks the postimage used, which is what keeps gc from
    // pruning a resolution still in use; git only warns when it cannot.
    fs.setTimestamps(r.io, r.repo.commonDirectory(), try r.pathOf(vid, "postimage"), .{ .access_timestamp = .now, .modify_timestamp = .now }) catch |err| switch (err) {
        error.FileNotFound, error.AccessDenied, error.PermissionDenied, error.ReadOnlyFileSystem => {},
        else => |e| return e,
    };
    try fs.atomicWrite(r.io, r.wt.get(), path, merged, .{ .prefix = ".relic-rerere-", .sync = .none, .permissions = .destination });
    return true;
}

/// `try_merge`: `vid`'s preimage to postimage change merged into `cur`, or
/// `null` when that conflicts or a record is missing.
fn tryMerge(r: *Run, vid: Id, path: []const u8, cur: []const u8, size: u32) Error!?[]const u8 {
    const base = (try r.readFile(try r.pathOf(vid, "preimage"))) orelse return null;
    const other = (try r.readFile(try r.pathOf(vid, "postimage"))) orelse return null;
    const merged = try llMerge(r, path, base, cur, other, size, .{ .ours = "", .base = "", .theirs = "" });
    return if (merged.clean) merged.bytes else null;
}

/// `ll_merge` with its defaults: the driver the path's attributes name,
/// Myers, and `merge.conflictStyle`.
fn llMerge(r: *Run, path: []const u8, base: []const u8, ours: []const u8, theirs: []const u8, size: u32, labels: blob_merge.Labels) Error!struct { bytes: []const u8, clean: bool } {
    const drivers: blob_merge.Drivers = try .read(r.arena, r.repo.configuration());
    const driver = try drivers.of(try r.attributesOf(path));
    if (driver.kind == .binary) return .{ .bytes = ours, .clean = false };
    const style = try blob_merge.configuredStyle(r.repo.configuration());
    var merged = blob_merge.blobs(r.arena, r.io, .{ .ancestor = base, .ours = ours, .theirs = theirs }, .{
        .labels = labels,
        .marker_size = size,
        .resolve = if (driver.kind == .union_) .both else .markers,
        .conflict_style = style,
    }) catch |err| switch (err) {
        // `ll_xdl_merge` hands a binary file to the binary driver.
        error.BinaryBlob => return .{ .bytes = ours, .clean = false },
        error.OutOfMemory => return error.OutOfMemory,
        error.Canceled => return error.Canceled,
    };
    return .{ .bytes = merged.bytes, .clean = merged.isClean() };
}

/// `update_paths`: each file as it is now at stage 0, as `git add` stages
/// it.
fn stagePaths(r: *Run, index: *Index, paths: []const []const u8, programs: ?program.Programs) Error!void {
    const db = r.repo.objectDatabase();
    var conv: convert.Session = .open(r.gpa, r.io, .{
        .wt = r.wt,
        .kind = db.objectFormat(),
        .core = r.rules.core,
        .filters = r.rules.filters,
        .programs = programs,
        .index = index,
        .db = db,
    });
    defer conv.deinit(r.io);
    for (paths) |path| try stagePath(r, index, &conv, path);
}

/// `add_file_to_index`: the file at `path`, of the mode it has on the disk
/// where the file system records one, and else of the index's.
fn stagePath(r: *Run, index: *Index, conv: *convert.Session, path: []const u8) Error!void {
    // Looked at before it is read, as git's `add_to_index` does: a file
    // changed while it is converted then differs from its entry.
    const found = (try fs.statAt(r.io, r.wt.get(), path)) orelse return;
    const bytes = (try readWorktree(r, path)) orelse return;
    const converted = try conv.toGit(r.arena, .{ .path = path, .bytes = bytes, .applied = try r.attributesOf(path) }, .{});
    if (converted.irreversible and r.rules.core.safecrlf == .true) return error.IrreversibleConversion;
    const oid = try r.repo.objectDatabase().write(r.io, .blob, converted.bytes);
    var mode: object.Mode = .file;
    if (index.findStage(path, 2)) |ours| mode = ours.mode;
    if (r.rules.file_mode) mode = if (found.executable) .exec else .file;
    // A stage-0 entry replaces the path's stages, which git remembers.
    _ = try index.resolveStages(path);
    _ = index.remove(path);
    var entry: index_mod.Entry = .{ .path = path, .oid = oid, .mode = mode };
    r.rules.fillStat(&entry, found.stat);
    try index.add(entry);
}

/// `rerere_clear`: forget the conflicts in play that have no resolution,
/// and `MERGE_RR` -- what an aborted rebase does.
pub fn clear(gpa: Allocator, io: Io, repo: *Repository) Self.Error!void {
    if (!try enabled(io, repo)) return;
    var arena_instance: std.heap.ArenaAllocator = .init(gpa);
    defer arena_instance.deinit();
    const arena = arena_instance.allocator();
    var r: Run = .{ .gpa = gpa, .arena = arena, .io = io, .repo = repo, .wt = .of(repo.workDirectory() orelse return error.BareRepository), .rules = .folder(null, null, .{ .without = &.{} }) };
    try r.hold();
    defer r.release();
    // `read_rr`, which refuses a corrupt `MERGE_RR` as git's dies on one:
    // each conflict name becomes a directory name below.
    const rr = try readMergeRr(&r);
    for (rr.values()) |slot| {
        const id = slot.?;
        const st = try r.status(id.hex);
        const both = has_preimage | has_postimage;
        if (st.items[@intCast(id.variant)] & both == both) continue;
        // `unlink_rr_item`: this variant's files, then the directory if
        // nothing else is in it.
        try r.removeFile(try r.pathOf(id, "thisimage"));
        try r.removeFile(try r.pathOf(id, "preimage"));
        try r.removeFile(try r.pathOf(id, "postimage"));
        const sub = try arena.print("rr-cache/{s}", .{id.hex});
        repo.commonDirectory().deleteDir(io, sub) catch |err| switch (err) {
            error.DirNotEmpty, error.FileNotFound => {},
            else => return err,
        };
    }
    try state_file.remove(io, repo.gitDirectory(), "MERGE_RR");
}

/// What `git commit` does to a stop's files once the commit that ends it
/// is made: `MERGE_HEAD`, `MERGE_MSG`, `MERGE_MODE`, `SQUASH_MSG` and
/// `AUTO_MERGE` go, and rerere records how each conflict it took down was
/// resolved. It only reads the index, and takes no lock on it. `runner`'s
/// `reference-transaction` hook is told of `AUTO_MERGE` whether or not it
/// was there, as git tells it. A cancel waits until the files are gone:
/// `HEAD` has moved, and one left would have the next commit made a merge.
pub fn afterCommit(gpa: Allocator, io: Io, repo: *Repository, runner: ?*hooks.Runner) Self.Error!void {
    {
        const protection = io.swapCancelProtection(.blocked);
        defer _ = io.swapCancelProtection(protection);
        try repo.refStore().special().delete(io, .merge_head);
        for ([_][]const u8{ "MERGE_MSG", "MERGE_MODE", "SQUASH_MSG" }) |name| {
            try state_file.remove(io, repo.gitDirectory(), name);
        }
        const root = repo.refStore().root();
        if (runner != null or try root.exists(repo.allocator(), io, .auto_merge)) try root.delete(repo.allocator(), io, .auto_merge, runner);
    }
    if (!try enabled(io, repo)) return;
    var index = try repo.openIndex(io);
    defer index.deinit();
    var outcome = try run(gpa, io, repo, &index, .{ .autoupdate = false, .grants = .none });
    outcome.deinit();
}

pub const AfterStopOptions = struct {
    arena: Allocator,
    /// `Options.autoupdate` and `Options.grants`.
    autoupdate: ?bool = null,
    grants: Grants,
};

/// Run rerere on a stop, as git does once a merge has left conflicts and
/// written its index: the index is taken under its lock, and written again
/// when rerere staged a resolution. The paths it resolved come back in
/// `arena`.
pub fn afterStop(gpa: Allocator, io: Io, repo: *Repository, options: AfterStopOptions) Self.Error![]const []const u8 {
    const arena = options.arena;
    var locked = try repo.lockIndex(io);
    defer locked.deinit(io);
    var outcome = try run(gpa, io, repo, &locked.index, .{ .autoupdate = options.autoupdate, .grants = options.grants });
    defer outcome.deinit();
    if (outcome.staged.len != 0) try locked.commit(io);
    var reused: std.ArrayList([]const u8) = .empty;
    for (outcome.resolved) |p| try reused.append(arena, try arena.dupe(u8, p));
    for (outcome.staged) |p| try reused.append(arena, try arena.dupe(u8, p));
    return reused.items;
}

//=========================================================================
// The subcommands
//=========================================================================

/// Paths, as `git rerere status` and `git rerere remaining` print them.
pub const Paths = struct {
    pub const Error = ErrorNamespace.Error;

    gpa: Allocator,
    arena: std.heap.ArenaAllocator.State,
    paths: []const []const u8 = &.{},

    /// Release the list.
    pub fn deinit(p: *Paths) void {
        var arena = p.arena.promote(p.gpa);
        arena.deinit();
        p.* = undefined;
    }
};

/// `state` stays where it is for as long as the run.
fn startRun(gpa: Allocator, arena: Allocator, io: Io, repo: *Repository, state: *Repository.WorktreeState) Error!Run {
    const wt = repo.workDirectory() orelse return error.BareRepository;
    return .{ .gpa = gpa, .arena = arena, .io = io, .repo = repo, .wt = .of(wt), .rules = state.rules() };
}

/// `git rerere status`: the paths `MERGE_RR` records, in path order.
/// Empty when rerere is not enabled.
pub fn status(gpa: Allocator, io: Io, repo: *Repository) Self.Error!Paths {
    var arena_instance: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena_instance.deinit();
    var out: Paths = .{ .gpa = gpa, .arena = undefined };
    if (try enabled(io, repo)) {
        var state = try repo.loadWorktree(io, .{ .filters = .none });
        defer state.deinit(io);
        var r = try startRun(gpa, arena_instance.allocator(), io, repo, &state);
        const rr = try readMergeRr(&r);
        out.paths = try arena_instance.allocator().dupe([]const u8, rr.keys());
    }
    out.arena = arena_instance.state;
    return out;
}

/// `git rerere remaining`: the paths `MERGE_RR` records that the index
/// has not resolved, and the conflicts rerere leaves alone -- any that is
/// not a regular file at both stage 2 and stage 3 -- in path order. Empty
/// when rerere is not enabled.
pub fn remaining(gpa: Allocator, io: Io, repo: *Repository) Self.Error!Paths {
    var arena_instance: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena_instance.deinit();
    const arena = arena_instance.allocator();
    var out: Paths = .{ .gpa = gpa, .arena = undefined };
    if (try enabled(io, repo)) {
        var state = try repo.loadWorktree(io, .{ .filters = .none });
        defer state.deinit(io);
        var r = try startRun(gpa, arena, io, repo, &state);
        var rr = try readMergeRr(&r);
        var resolved: std.StringHashMapUnmanaged(void) = .empty;
        var index = try repo.openIndex(io);
        defer index.deinit();
        // `check_one_conflict`, entry group by entry group.
        const entries = index.entries.items;
        var i: usize = 0;
        while (i < entries.len) {
            const e = entries[i];
            if (e.stage == 0) {
                if (rr.contains(e.path)) try resolved.put(arena, try arena.dupe(u8, e.path), {});
                i += 1;
                continue;
            }
            var j = i;
            while (j < entries.len and entries[j].stage == 1 and std.mem.eql(u8, entries[j].path, e.path)) j += 1;
            const three_staged = j + 1 < entries.len and entries[j].stage == 2 and entries[j + 1].stage == 3 and
                std.mem.eql(u8, entries[j + 1].path, e.path) and isReg(entries[j].mode) and isReg(entries[j + 1].mode);
            if (!three_staged and !rr.contains(e.path)) try rr.put(arena, try arena.dupe(u8, e.path), null);
            while (j < entries.len and std.mem.eql(u8, entries[j].path, e.path)) j += 1;
            i = j;
        }
        sortRr(&rr);
        var paths: std.ArrayList([]const u8) = .empty;
        for (rr.keys()) |path| {
            if (!resolved.contains(path)) try paths.append(arena, path);
        }
        out.paths = try paths.toOwnedSlice(arena);
    }
    out.arena = arena_instance.state;
    return out;
}

/// `git rerere diff`: for each path `MERGE_RR` records, in path order, a
/// unified diff from the conflict's preimage to the file as it is now,
/// under `--- a/<path>` and `+++ b/<path>`, as git prints it. The text is
/// the caller's; empty when rerere is not enabled.
pub fn diff(gpa: Allocator, io: Io, repo: *Repository) Self.Error![]u8 {
    var arena_instance: std.heap.ArenaAllocator = .init(gpa);
    defer arena_instance.deinit();
    const arena = arena_instance.allocator();
    var out: std.Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    if (!try enabled(io, repo)) return out.toOwnedSlice() catch return error.OutOfMemory;
    var state = try repo.loadWorktree(io, .{ .filters = .none });
    defer state.deinit(io);
    var r = try startRun(gpa, arena, io, repo, &state);
    const rr = try readMergeRr(&r);
    for (rr.keys(), rr.values()) |path, slot| {
        const id = slot orelse continue;
        const minus = (try r.readFile(try r.pathOf(id, "preimage"))) orelse return error.UnreadableForDiff;
        const plus = (try readWorktree(&r, path)) orelse return error.UnreadableForDiff;
        out.writer.print("--- a/{s}\n+++ b/{s}\n", .{ path, path }) catch return error.OutOfMemory;
        // `xdi_diff` with no flags: Myers, no indentation heuristic, no
        // function names, three lines of context.
        diff_mod.unifiedBody(arena, io, &out.writer, .{ .old = minus, .new = plus }, .{
            .indent_heuristic = false,
            .function_context_names = false,
        }) catch |err| switch (err) {
            error.WriteFailed => return error.OutOfMemory,
            else => |e| return e,
        };
    }
    return out.toOwnedSlice() catch return error.OutOfMemory;
}

/// What `forget` did, path by path, with git's words for each.
pub const Forgotten = struct {
    pub const Error = ErrorNamespace.Error;

    gpa: Allocator,
    arena: std.heap.ArenaAllocator.State,
    /// "Updated preimage for '<path>'" and "Forgot resolution for
    /// '<path>'".
    forgotten: []const []const u8 = &.{},
    /// "could not parse conflict hunks in '<path>'": the stages, merged
    /// again, conflict nowhere.
    unparsable: []const []const u8 = &.{},
    /// "no remembered resolution for '<path>'".
    unremembered: []const []const u8 = &.{},

    /// Release the lists.
    pub fn deinit(f: *Forgotten) void {
        var arena = f.arena.promote(f.gpa);
        arena.deinit();
        f.* = undefined;
    }
};

/// One conflicted path's stages, from the index or from what it
/// remembers of a resolution.
const Stages = [3]?struct { mode: u32, oid: Oid };

/// `git rerere forget <pathspec>`: for each conflicted path the pathspec
/// names -- one resolved already is put back to its conflict from the
/// index's `REUC` record, in memory, as git's `unmerge_index` does -- the
/// conflict is merged again from its stages, the resolution that applies
/// to it is dropped, its preimage is written anew and `MERGE_RR` records
/// it, so that the next resolution is recorded. No pathspec names every
/// path. Nothing happens when rerere is not enabled.
pub fn forget(gpa: Allocator, io: Io, repo: *Repository, pathspec: []const []const u8) Self.Error!Forgotten {
    var arena_instance: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena_instance.deinit();
    const arena = arena_instance.allocator();
    var out: Forgotten = .{ .gpa = gpa, .arena = undefined };
    if (!try enabled(io, repo)) {
        out.arena = arena_instance.state;
        return out;
    }
    var state = try repo.loadWorktree(io, .{ .filters = .none });
    defer state.deinit(io);
    var r = try startRun(gpa, arena, io, repo, &state);
    try r.hold();
    defer r.release();
    var rr = try readMergeRr(&r);
    var index = try repo.openIndex(io);
    defer index.deinit();
    r.rules.behind = rule_files.behind(&index, repo.objectDatabase());
    var parsed_paths = try repo.parsePathspec(arena, io, pathspec, .{ .index = &index });
    defer parsed_paths.deinit();

    // `unmerge_index`, then `find_conflict`.
    var conflicts: std.array_hash_map.String(Stages) = .empty;
    for (index.entries.items) |e| {
        if (e.stage == 0) continue;
        const slot = try conflicts.getOrPut(arena, e.path);
        if (!slot.found_existing) slot.value_ptr.* = .{ null, null, null };
        slot.value_ptr[e.stage - 1] = .{ .mode = e.mode.raw(), .oid = e.oid };
    }
    if (index.resolve_undo) |undo| {
        for (undo.entries.items) |item| {
            if (conflicts.contains(item.path)) continue;
            if (!try parsed_paths.matches(io, item.path)) continue;
            var stages: Stages = .{ null, null, null };
            for (0..3) |i| {
                if (item.modes[i] != 0) stages[i] = .{ .mode = item.modes[i], .oid = item.oids[i].? };
            }
            try conflicts.put(arena, try arena.dupe(u8, item.path), stages);
        }
    }
    conflicts.sort(KeyOrder{ .keys = conflicts.keys() });

    var forgotten: std.ArrayList([]const u8) = .empty;
    var unparsable: std.ArrayList([]const u8) = .empty;
    var unremembered: std.ArrayList([]const u8) = .empty;
    for (conflicts.keys(), conflicts.values()) |path, stages| {
        const ours = stages[1] orelse continue;
        const theirs = stages[2] orelse continue;
        if (!isRegRaw(ours.mode) or !isRegRaw(theirs.mode)) continue;
        if (!try parsed_paths.matches(io, path)) continue;
        const owned = try arena.dupe(u8, path);
        switch (try forgetOne(&r, &rr, owned, stages)) {
            .forgotten => try forgotten.append(arena, owned),
            .unparsable => try unparsable.append(arena, owned),
            .unremembered => try unremembered.append(arena, owned),
        }
    }
    try writeMergeRr(&r, &rr);
    out.forgotten = try forgotten.toOwnedSlice(arena);
    out.unparsable = try unparsable.toOwnedSlice(arena);
    out.unremembered = try unremembered.toOwnedSlice(arena);
    out.arena = arena_instance.state;
    return out;
}

fn isRegRaw(mode: u32) bool {
    return mode & 0o170000 == 0o100000;
}

/// `rerere_forget_one_path`.
fn forgetOne(r: *Run, rr: *std.array_hash_map.String(?Id), path: []const u8, stages: Stages) Error!enum { forgotten, unparsable, unremembered } {
    const size = try r.markerSize(path);
    const n = try handleCache(r, path, stages, size);
    if (n.conflicts < 1) return .unparsable;
    const hex = n.id.?;
    const st = try r.status(hex);
    var variant: i32 = 0;
    while (variant < st.items.len) : (variant += 1) {
        const both = has_preimage | has_postimage;
        if (st.items[@intCast(variant)] & both != both) continue;
        const vid: Id = .{ .hex = hex, .variant = variant };
        try r.writeFile(try r.pathOf(vid, "thisimage"), n.text);
        if (try tryMerge(r, vid, path, n.text, size) != null) break;
    }
    if (variant >= st.items.len) return .unremembered;
    const id: Id = .{ .hex = hex, .variant = variant };
    const postimage = try r.pathOf(id, "postimage");
    r.repo.commonDirectory().deleteFile(r.io, postimage) catch |err| switch (err) {
        error.FileNotFound => return .unremembered,
        else => |e| return e,
    };
    try r.writeFile(try r.pathOf(id, "preimage"), n.text);
    try rr.put(r.arena, path, id);
    sortRr(rr);
    return .forgotten;
}

/// `handle_cache`: the conflict merged again from its stages, the missing
/// ones empty, with `ll_merge`'s defaults, and normalized.
fn handleCache(r: *Run, path: []const u8, stages: Stages, size: u32) Error!Normalized {
    var texts: [3][]const u8 = .{ "", "", "" };
    for (stages, &texts) |stage, *text| {
        const s = stage orelse continue;
        const found = try r.repo.objectDatabase().read(r.io, s.oid);
        defer r.repo.objectDatabase().allocator().free(found.bytes);
        text.* = try r.arena.dupe(u8, found.bytes);
    }
    const merged = try llMerge(r, path, texts[0], texts[1], texts[2], size, .{ .ours = "ours", .base = "", .theirs = "theirs" });
    return normalize(r.gpa, r.arena, merged.bytes, size, r.repo.objectFormat());
}

/// `git rerere gc`: prune the records of conflicts not met or used for
/// long enough, counted from `now`, in seconds since the epoch. A
/// resolution is kept `gc.rerereResolved` days from when it was last
/// used, 60 unless set; a conflict never resolved `gc.rerereUnresolved`
/// days from when it was recorded, 15 unless set. `never` keeps every
/// one, `now` none. A conflict's directory goes once it is empty. Nothing
/// happens when rerere is not enabled.
pub fn gc(gpa: Allocator, io: Io, repo: *Repository, now_at: Io.Timestamp) Self.Error!void {
    const now = date.seconds(now_at);
    if (!try enabled(io, repo)) return;
    var arena_instance: std.heap.ArenaAllocator = .init(gpa);
    defer arena_instance.deinit();
    const arena = arena_instance.allocator();
    var state = try repo.loadWorktree(io, .{ .filters = .none });
    defer state.deinit(io);
    var r = try startRun(gpa, arena, io, repo, &state);
    const cutoffs = try gcCutoffs(repo, now);

    var dir = repo.commonDirectory().openDir(io, "rr-cache", .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return,
        else => |e| return e,
    };
    defer dir.close(io);
    var names: std.ArrayList([]const u8) = .empty;
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (!isConflictName(repo.objectFormat(), entry.name)) continue;
        try names.append(arena, try arena.dupe(u8, entry.name));
    }
    var to_remove: std.ArrayList([]const u8) = .empty;
    for (names.items) |hex| {
        const st = try r.status(hex);
        var now_empty = true;
        for (st.items, 0..) |*flags, v| {
            try pruneOne(&r, .{ .hex = hex, .variant = @intCast(v) }, flags, cutoffs);
            if (flags.* != 0) now_empty = false;
        }
        if (now_empty) try to_remove.append(arena, hex);
    }
    for (to_remove.items) |hex| {
        const sub = try arena.print("rr-cache/{s}", .{hex});
        repo.commonDirectory().deleteDir(io, sub) catch |err| switch (err) {
            error.DirNotEmpty, error.FileNotFound => {},
            else => return err,
        };
    }
}

/// git 2.56's `rerere_gc_needed`, `maintenance run --auto`'s condition for
/// its `rerere-gc` task: whether the records `gc` would prune, estimated
/// from the conflicts whose names start `17` and each of those times 256,
/// come to `limit`. Whether rerere is enabled is not asked, as git's does
/// not.
pub fn gcNeeded(gpa: Allocator, io: Io, repo: *Repository, now_at: Io.Timestamp, limit: u64) Self.Error!bool {
    var arena_instance: std.heap.ArenaAllocator = .init(gpa);
    defer arena_instance.deinit();
    const arena = arena_instance.allocator();
    var dir = repo.commonDirectory().openDir(io, "rr-cache", .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => |e| return e,
    };
    defer dir.close(io);
    var state = try repo.loadWorktree(io, .{ .filters = .none });
    defer state.deinit(io);
    var r = try startRun(gpa, arena, io, repo, &state);
    const cutoffs = try gcCutoffs(repo, date.seconds(now_at));
    var count: u64 = 0;
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (!std.mem.startsWith(u8, entry.name, "17") or !isConflictName(repo.objectFormat(), entry.name)) continue;
        const hex = try arena.dupe(u8, entry.name);
        for (0..(try r.status(hex)).items.len) |v| {
            if (!try isStale(&r, .{ .hex = hex, .variant = @intCast(v) }, cutoffs)) continue;
            count += 256;
            if (count >= limit) return true;
        }
    }
    return false;
}

/// `rerere_gc_cutoffs`: before when a resolution, and a conflict never
/// resolved, is stale.
const Cutoffs = struct { resolve: i64, noresolve: i64 };

fn gcCutoffs(repo: *Repository, now: i64) Error!Cutoffs {
    var cutoffs: Cutoffs = .{ .resolve = now - 60 * 86400, .noresolve = now - 15 * 86400 };
    try expiryInDays(repo, "gc.rerereresolved", &cutoffs.resolve, now);
    try expiryInDays(repo, "gc.rerereunresolved", &cutoffs.noresolve, now);
    return cutoffs;
}

/// `rerere_id_is_stale`: a variant last used, or recorded and never used,
/// before its cutoff.
fn isStale(r: *Run, id: Id, cutoffs: Cutoffs) Error!bool {
    var then = try mtimeOf(r, try r.pathOf(id, "postimage"));
    var cutoff = cutoffs.resolve;
    if (then == 0) {
        then = try mtimeOf(r, try r.pathOf(id, "preimage"));
        if (then == 0) return false;
        cutoff = cutoffs.noresolve;
    }
    return then < cutoff;
}

/// `prune_one`: a stale variant goes.
fn pruneOne(r: *Run, id: Id, flags: *u8, cutoffs: Cutoffs) Error!void {
    if (!try isStale(r, id, cutoffs)) return;
    // `unlink_rr_item`.
    try r.removeFile(try r.pathOf(id, "thisimage"));
    try r.removeFile(try r.pathOf(id, "postimage"));
    try r.removeFile(try r.pathOf(id, "preimage"));
    flags.* = 0;
}

fn mtimeOf(r: *Run, sub: []const u8) Error!i64 {
    const found = (try fs.statAt(r.io, r.repo.commonDirectory(), sub)) orelse return 0;
    return found.stat.mtime_sec;
}

/// `repo_config_get_expiry_in_days`: a number of days before `now`, or
/// `never` and `false` for none, `now` and `all` for everything.
fn expiryInDays(repo: *Repository, key: []const u8, cutoff: *i64, now: i64) Error!void {
    const text = repo.configuration().get(key) orelse return;
    // The names first: none of them is a number, so the order git reads
    // them in (the number first) gives the same answer.
    if (std.mem.eql(u8, text, "never") or std.mem.eql(u8, text, "false")) {
        cutoff.* = 0;
        return;
    }
    if (std.mem.eql(u8, text, "all") or std.mem.eql(u8, text, "now")) {
        cutoff.* = std.math.maxInt(i64);
        return;
    }
    // An `int` of days, as `git_parse_int` reads one; anything else is
    // a value git refuses.
    const days = config_mod.parseInteger(c_int, text) catch return error.UnsupportedExpiry;
    cutoff.* = now - @as(i64, days) * 86400;
}

//=========================================================================
// Tests
//=========================================================================

test {
    _ = input;
}

test "a conflict is named and normalized as git's rerere names it, whichever side it is met from" {
    const gpa = std.testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const ours_first = "top\n<<<<<<< HEAD\nmine\n||||||| base\nold\n=======\nyours\n>>>>>>> topic\nend\n";
    const theirs_first = "top\n<<<<<<< topic\nyours\n=======\nmine\n>>>>>>> HEAD\nend\n";
    const one = try normalize(gpa, a, ours_first, 7, .sha1);
    const two = try normalize(gpa, a, theirs_first, 7, .sha1);
    try expect.equal(@as(i8, 1), one.conflicts);
    try std.testing.expectEqualStrings(one.id.?, two.id.?);
    try std.testing.expectEqualStrings("top\n<<<<<<<\nmine\n=======\nyours\n>>>>>>>\nend\n", one.text);
    try std.testing.expectEqualStrings(one.text, two.text);
    const clean = try normalize(gpa, a, "no markers here\n<<<<<<<< eight\n", 7, .sha1);
    try expect.equal(@as(i8, 0), clean.conflicts);
}

test "a marker ends at a space, a tab or a line end, as git's isspace has it, and may be any length" {
    const gpa = std.testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    // A vertical tab or a form feed after the marker is content.
    for ([_][]const u8{ "\x0b", "\x0c" }) |space| {
        const text = try a.print("<<<<<<< a\nmine\n=======\nyours\n======={s}\n>>>>>>> b\n", .{space});
        const n = try normalize(gpa, a, text, 7, .sha1);
        try expect.equal(@as(i8, 1), n.conflicts);
        const want = try a.print("<<<<<<<\nmine\n=======\nyours\n======={s}\n>>>>>>>\n", .{space});
        try std.testing.expectEqualStrings(want, n.text);
    }
    // The markers a merge writes at a size past a byte's are the ones read.
    var merged = try blob_merge.blobs(a, std.testing.io, .{ .ancestor = "base\n", .ours = "mine\n", .theirs = "yours\n" }, .{ .marker_size = 300 });
    defer merged.deinit();
    try std.testing.expect(std.mem.startsWith(u8, merged.bytes, @as([300]u8, @splat('<')) ++ " "));
    try expect.equal(@as(i8, 1), (try normalize(gpa, a, merged.bytes, 300, .sha1)).conflicts);
}

test "conflicts nest as deep as rerere reads them, and a file that nests deeper is unparsable" {
    const gpa = std.testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]usize{ 1, 2, max_nesting, max_nesting + 1 }) |depth| {
        var text: std.ArrayList(u8) = .empty;
        for (0..depth) |_| try text.appendSlice(a, "<<<<<<< ours\n");
        for (0..depth) |_| try text.appendSlice(a, "mine\n=======\nyours\n>>>>>>> theirs\n");
        const n = try normalize(gpa, a, text.items, 7, .sha1);
        try expect.equal(@as(i8, if (depth > max_nesting) -1 else 1), n.conflicts);
    }
}

test "a variant is digits, no sign, and no more than rerere keeps" {
    try expect.equal(@as(?i32, 0), variantOf("preimage", "preimage"));
    try expect.equal(@as(?i32, 3), variantOf("preimage.3", "preimage"));
    for ([_][]const u8{ "preimage.-1", "preimage.+1", "preimage.", "preimage.2147483647", "preimage.99999999999", "preimage.1x" }) |name| {
        try expect.equal(@as(?i32, null), variantOf(name, "preimage"));
    }
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const id = &@as([40]u8, @splat('a'));
    try expect.failure(error.MalformedMergeRr, parseMergeRr(arena.allocator(), id ++ ".-1\tf\x00", .sha1));
    try expect.failure(error.MalformedMergeRr, parseMergeRr(arena.allocator(), id ++ ".2147483647\tf\x00", .sha1));
    try expect.failure(error.MalformedMergeRr, parseMergeRr(arena.allocator(), "../../victim/" ++ @as([27]u8, @splat('a')) ++ "\tf\x00", .sha1));
    try expect.failure(error.MalformedMergeRr, parseMergeRr(arena.allocator(), id ++ "\t../outside\x00", .sha1));
}

test "fuzz: any bytes are a MERGE_RR or a named failure" {
    try shakedown.check(std.testing.allocator, {}, fuzzMergeRr, .{});
}

fn fuzzMergeRr(_: void, case: *shakedown.Case) anyerror!void {
    var buf: [512]u8 = undefined;
    const text = buf[0..shakedown.gen.intRange(case.source, usize, 0, buf.len)];
    case.source.bytes(text);
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const rr = parseMergeRr(arena.allocator(), text, .sha1) catch |err| switch (err) {
        error.MalformedMergeRr => return,
        error.OutOfMemory => return err,
    };
    for (rr.values()) |slot| try std.testing.expect(slot.?.variant >= 0);
}

test "fuzz: any bytes normalize or are a named failure" {
    try shakedown.check(std.testing.allocator, {}, fuzzNormalize, .{});
}

fn fuzzNormalize(_: void, case: *shakedown.Case) anyerror!void {
    var buf: [512]u8 = undefined;
    const text = buf[0..shakedown.gen.intRange(case.source, usize, 0, buf.len)];
    case.source.bytes(text);
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    _ = try normalize(std.testing.allocator, arena.allocator(), text, 7, .sha1);
}

test "a rerere run holds MERGE_RR.lock from its read to its write, and is refused while another holds it" {
    const testgit = @import("../testing/git.zig");
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var g = try testgit.Repo.init(gpa, io, &.{});
    defer g.deinit();
    try g.setConfig(io, "rerere.enabled", "true");
    try g.writeFile(io, "f", "base\n");
    try g.exec(io, &.{ "add", "f" });
    try g.exec(io, &.{ "commit", "-q", "-m", "base" });
    var repo = try Repository.open(gpa, io, g.dir, .{});
    defer repo.deinit(io);
    try g.writeFile(io, ".git/MERGE_RR.lock", "");
    var locked = try repo.lockIndex(io);
    defer locked.deinit(io);
    try expect.failure(error.LockHeld, run(gpa, io, &repo, &locked.index, .{ .grants = .none }));
    try expect.failure(error.LockHeld, clear(gpa, io, &repo));
    try g.dir.deleteFile(io, ".git/MERGE_RR.lock");
    var outcome = try run(gpa, io, &repo, &locked.index, .{ .grants = .none });
    outcome.deinit();
    try g.dir.access(io, ".git/MERGE_RR", .{});
    try expect.failure(error.FileNotFound, g.dir.access(io, ".git/MERGE_RR.lock", .{}));
}
