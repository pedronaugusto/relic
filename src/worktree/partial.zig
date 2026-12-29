//! A part of one file's changes staged, unstaged or discarded: `git add -p`,
//! `git reset -p` and `git checkout -p` with the asking left to the caller.
//!
//! `read` gives what a file's change is, as lines a person can be shown, and
//! `stage`, `unstage` and `discard` take the ones chosen. The text the
//! choice makes is stored as it is, through no patch. Each of the three
//! first looks whether what it is about to change is still what was read,
//! so a view left open changes nothing it did not show; but for what the
//! index has beside the path, which `stage` and `unstage` name.

const ErrorNamespace = @This();
const Self = @This();

const std = @import("std");
const aegis = @import("aegis");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const hash = @import("../hash/hash.zig");
const object = @import("../object/object.zig");
const index_mod = @import("../index/index.zig");
const sparse_index = @import("../index/sparse_index.zig");
const sparse_checkout = @import("sparse_checkout.zig");
const fs = @import("../fs/fs.zig");
const safe_path = @import("../names.zig").path;
const checkout = @import("../checkout/checkout.zig");
const convert = @import("../checkout/convert.zig");
const filter = @import("../checkout/filter.zig");
const attributes = @import("../patterns.zig").attributes;
const sparse = @import("../patterns.zig").sparse;
const Odb = @import("../odb/odb.zig").Odb;
const diff_mod = @import("../diff/diff.zig");
const driver_mod = @import("../diff/driver.zig");
const textconv_mod = @import("../diff/textconv.zig");
const hunks = @import("../diff/hunks.zig");
const input = @import("../checkout/input.zig");
const Grants = @import("../repo/grants.zig").Grants;
const Repository = @import("../repo/repo.zig").Repository;

const Oid = hash.Oid;
const Index = index_mod.Index;

/// Errors from reading a file's changes and from taking some of them.
pub const Error = checkout.Error || Repository.Error || Repository.LoadWorktreeError || Repository.LockIndexError ||
    Repository.WriteIndexError || hunks.Error || sparse_index.Error || sparse_checkout.UnmarkPresentError || error{
    /// The repository has no working tree.
    BareRepository,
    /// Neither side has a file at the path.
    NoSuchPath,
    /// The path is a submodule's, which has no lines.
    Submodule,
    /// The path is in conflict: it is resolved, not staged in part.
    UnmergedPath,
    /// A part was asked for of a change that has no lines: of a binary file,
    /// a symbolic link, a file shown through a `textconv` program, or one
    /// that is a Git LFS pointer on either side, whose lines are a name for
    /// content kept apart: some of them name none. It is taken whole or not
    /// at all.
    NotByLines,
    /// Some lines were to be discarded, and the grants run another filter
    /// than when the file was read: its program where none cleaned it, or
    /// none where one did. The lines not chosen would be filtered once too
    /// often, or not at all.
    FilterNotGranted,
    /// Some lines were to be discarded, and the lines not chosen would
    /// change too: the file is another one once it is stored and written
    /// again, as where a filter's clean strips what its smudge does not give
    /// back, the line endings are mixed or not the ones written here, or an
    /// `$Id$` is expanded; or it is written with other line endings or in
    /// another encoding without the chosen lines than with them. Nothing is
    /// written; `WriteOptions.others` goes on.
    OtherLinesChange,
    /// What the call would change is no longer what was read, or the
    /// `Partial` was used already. Nothing is changed; read again.
    Changed,
};

/// Which of a file's changes are read.
pub const Which = enum {
    /// The index against the working tree, as `git diff` compares them. A
    /// file the index has nothing for is one to add.
    unstaged,
    /// `HEAD` against the index, as `git diff --cached`.
    staged,
};

/// How a file's changes are read.
pub const Options = struct {
    /// What the working tree's file may be read through.
    grants: Grants,
    /// How the lines are compared and what context they come with.
    diff: diff_mod.Options = .{},
    /// Show a file through its driver's `textconv` program, as `git diff`
    /// does. Its change is then taken whole. `git add -p` shows none.
    textconv: ?*const textconv_mod.Textconv = null,
    /// Told of the files a filter passed over and why one failed.
    filter_report: ?*filter.Report = null,
};

/// How a choice is written.
pub const WriteOptions = struct {
    /// What the working tree's file may be read and written through.
    grants: Grants,
    filter_report: ?*filter.Report = null,
    /// Of `discard` alone, and of a part: the lines not chosen, where they
    /// do not come back as they are from being stored and written.
    others: Others = .kept,

    pub const Others = enum {
        /// `error.OtherLinesChange`, and nothing is written.
        kept,
        /// They are written as git writes them, which is a loss: what a
        /// filter's clean strips is gone from the whole file, as the outputs
        /// of a notebook are, and is kept nowhere, and every line ending
        /// becomes the one the settings say.
        as_stored,
    };
};

/// What of a file's change is taken.
pub const Choice = union(enum) {
    /// All of it: the content, the mode, and whether the file is there.
    whole,
    part: Part,

    pub const Part = struct {
        /// Made of the `lines` of the `Partial`'s own diff.
        lines: *const hunks.Chosen,
        /// Whether the change of the executable bit is taken, where there is
        /// one.
        mode: bool = false,
        /// Whether a file that is new or gone comes or goes. One that comes
        /// does with its first chosen line, asked for or not. One that goes
        /// does only with every line chosen, and else stays with the rest.
        file: bool = false,
    };
};

/// One file's change, read by `read`.
pub const Partial = struct {
    pub const Error = ErrorNamespace.Error;

    /// What the change is, line by line. It has no lines where it is
    /// binary, and where only the mode changed.
    diff: hunks.FileDiff,
    /// The file's mode on either side, `null` where there is no file.
    old_mode: ?object.Mode,
    new_mode: ?object.Mode,
    which: Which,

    /// Private: what the rest is in.
    arena: std.heap.ArenaAllocator,
    path: []const u8,
    old_oid: ?Oid,
    new_oid: ?Oid,
    /// The index's entry, on whichever side it is.
    entry: ?Entry,
    /// What stood in the working tree, its bytes as they would be stored,
    /// `null` where they were not held, and by what means they are other
    /// than the file's.
    standing: checkout.Standing = .absent,
    held: ?[]const u8 = null,
    means: convert.Session.Means = .{ .apart = false, .program = false, .encoded = false },
    /// Whether its line endings, stored and written again, are others.
    irreversible: bool = false,
    /// Whether either side is a pointer to content LFS keeps apart.
    pointer: bool = false,
    used: bool = false,

    const Entry = struct { oid: Oid, mode: object.Mode, intent_to_add: bool };

    pub fn deinit(p: *Partial) void {
        p.diff.deinit();
        p.arena.deinit();
        p.* = undefined;
    }

    /// Whether a part may be chosen by lines, or only the whole.
    pub fn isByLines(p: *const Partial) bool {
        return !p.diff.binary and !p.diff.converted and !p.pointer and p.old_mode != .symlink and p.new_mode != .symlink;
    }

    /// Whether the two sides are the same.
    pub fn isEmpty(p: *const Partial) bool {
        if (p.old_mode != p.new_mode) return false;
        const old = p.old_oid orelse return true;
        return old.eql(p.new_oid.?);
    }
};

/// The file `read` reads, `/`-separated from the working tree's root, and
/// which of its changes.
pub const Inputs = struct { path: []const u8, which: Which };

/// Read what changed in the file `inputs.path`. One marked assume-unchanged
/// has no unstaged change, as in git, and neither has one a sparse checkout
/// leaves out; but one that is there all the same is read as any other,
/// unless `sparse.expectFilesOutsideOfPatterns` is set.
pub fn read(gpa: Allocator, io: Io, repo: *Repository, inputs: Inputs, options: Options) Self.Error!Partial {
    const path = inputs.path;
    const which = inputs.which;
    const wt = repo.workDirectory() orelse return error.BareRepository;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena_state.deinit();
    const arena = arena_state.allocator();
    var state = try repo.loadWorktree(io, .{ .filters = options.grants.filters });
    defer state.deinit(io);
    var index = try openIndex(io, repo);
    defer index.deinit();
    const rules = state.rules().over(&index, repo.objectDatabase());
    const checked = try checkout.readable(try arena.dupe(u8, path), rules.protect);

    const entry = try entryAt(gpa, io, repo, &index, path);
    const staged: ?Side = if (entry) |e| (if (e.intent_to_add) null else .{ .mode = e.mode, .oid = e.oid }) else null;
    var out: Partial = .{
        .diff = undefined,
        .old_mode = null,
        .new_mode = null,
        .which = which,
        .arena = undefined,
        .path = checked.bytes,
        .old_oid = null,
        .new_oid = null,
        .entry = if (entry) |e| .{ .oid = e.oid, .mode = e.mode, .intent_to_add = e.intent_to_add } else null,
    };
    const old: ?Side, const new: ?Side = switch (which) {
        .staged => .{ try headSide(io, repo, path), staged },
        .unstaged => .{ staged, blk: {
            if (entry) |e| {
                if (e.mode == .gitlink) return error.Submodule;
                if (checkout.unwatched(e)) break :blk staged;
            }
            break :blk try fileSide(gpa, arena, io, wt, &out, checked, .{
                .index = &index,
                .repo = repo,
                .rules = rules,
                .grants = options.grants,
                .report = options.filter_report,
                .tracked = if (entry) |e| e.mode else null,
            });
        } },
    };
    if (old == null and new == null) return error.NoSuchPath;
    for ([_]?Side{ old, new }) |side| if (side) |s| if (s.mode == .gitlink) return error.Submodule;
    if (old) |s| {
        out.old_mode = s.mode;
        out.old_oid = s.oid;
    }
    if (new) |s| {
        out.new_mode = s.mode;
        out.new_oid = s.oid;
    }
    out.diff = try diffOf(gpa, io, repo, rules.from(wt), &state.attributes, &out, options);
    out.pointer = out.means.apart or isPointer(out.diff.old) or isPointer(out.diff.new);
    out.arena = arena_state;
    return out;
}

/// Whether `text` is laid out as a Git LFS pointer is, whichever program
/// made it one: relic's own LFS or git-lfs, run or not.
fn isPointer(text: []const u8) bool {
    if (text.len >= 1024) return false;
    const rest = for ([_][]const u8{ "version https://git-lfs.github.com/spec/", "version https://hawser.github.com/spec/", "version http://git-media.io/v/" }) |marker| {
        if (std.mem.cutPrefix(u8, text, marker)) |rest| break rest;
    } else return false;
    return std.mem.find(u8, rest, "\noid sha256:") != null;
}

const Side = struct { mode: object.Mode, oid: Oid };

/// The index, to look at, with no entry marked `skip-worktree` whose file is
/// there after all.
fn openIndex(io: Io, repo: *Repository) Self.Error!Index {
    var index = try repo.openIndex(io);
    errdefer index.deinit();
    _ = try sparse_checkout.unmarkPresent(io, repo, &index);
    return index;
}

/// The entry of `index` for `path`, a sparse directory it lies in opened
/// first.
fn entryAt(gpa: Allocator, io: Io, repo: *Repository, index: *Index, path: []const u8) Self.Error!?index_mod.Entry {
    if (sparse_index.containing(index, path) != null) try sparse_index.expand(gpa, io, index, repo.objectDatabase(), null);
    for ([_]u2{ 1, 2, 3 }) |side| if (index.findStage(path, side) != null) return error.UnmergedPath;
    return if (index.find(path)) |entry| entry.* else null;
}

fn headSide(io: Io, repo: *Repository, path: []const u8) Self.Error!?Side {
    const tree = try repo.headTree(io) orelse return null;
    const found = try repo.objectDatabase().treeEntry(io, tree, path) orelse return null;
    return if (found.mode == .tree) null else .{ .mode = found.mode, .oid = found.oid };
}

/// What a file of the working tree is read by.
const FileInputs = struct {
    index: *const Index,
    repo: *Repository,
    rules: checkout.Rules,
    grants: Grants,
    report: ?*filter.Report,
    /// The mode of the index's entry.
    tracked: ?object.Mode,

    fn session(inputs: FileInputs, gpa: Allocator, io: Io, wt: Io.Dir) convert.Session {
        const db = inputs.repo.objectDatabase();
        return .open(gpa, io, .{
            .wt = .of(wt),
            .kind = db.objectFormat(),
            .core = inputs.rules.core,
            .filters = inputs.rules.filters,
            .programs = inputs.grants.programs,
            .report = inputs.report,
            .index = inputs.index,
            .db = db,
        });
    }
};

/// The working tree's file as it would be stored, which `out` keeps.
fn fileSide(gpa: Allocator, arena: Allocator, io: Io, wt: Io.Dir, out: *Partial, path: safe_path.Checked, inputs: FileInputs) Self.Error!?Side {
    const kind = inputs.repo.objectFormat();
    // Looked at before the bytes are read: a write in between leaves the two
    // apart, and `discard` then refuses.
    out.standing = try .at(io, wt, kind, path);
    switch (out.standing) {
        .absent, .directory => return null,
        .special => return error.UnsupportedEntry,
        .file, .link => {},
    }
    const found = (try fs.statAt(io, wt, path.bytes)) orelse return null;
    const mode = inputs.rules.modeOnDisk(found, inputs.tracked);
    if (found.kind == .sym_link) {
        var buf: [input.max_link_len]u8 = undefined;
        out.held = try arena.dupe(u8, try input.link(io, wt, path.bytes, &buf));
    } else if (found.kind != .file) {
        return null;
    } else {
        var conv = inputs.session(gpa, io, wt);
        defer conv.deinit(io);
        const stored = try storedAs(arena, io, wt, &conv, path, found, .{ .rules = inputs.rules, .mode = mode, .storing = .hash_only });
        out.held = stored.bytes;
        out.means = stored.means;
        out.irreversible = stored.irreversible;
        if (stored.bytes == null) return .{ .mode = mode, .oid = try checkout.hashFile(io, wt, kind, path) };
    }
    return .{ .mode = mode, .oid = hash.Hasher.object(kind, "blob", out.held.?) };
}

const StoredOptions = struct { rules: checkout.Rules, mode: object.Mode, storing: @FieldType(convert.Session.ToGitOptions, "storing") };

/// A file's bytes as they are stored, `null` where it is so large, and
/// converted by nothing, that it is read in pieces instead.
const Stored = struct {
    bytes: ?[]const u8,
    means: convert.Session.Means = .{ .apart = false, .program = false, .encoded = false },
    irreversible: bool = false,
};

fn storedAs(arena: Allocator, io: Io, wt: Io.Dir, conv: *convert.Session, path: safe_path.Checked, found: fs.Entry, options: StoredOptions) Self.Error!Stored {
    const large = options.rules.big_file_bytes;
    // Without `core.symlinks` a link is a file holding its target.
    const attrs = if (options.mode == .symlink) null else options.rules.attrs;
    const a = attrs orelse {
        if (try checkout.streamsIn(large, found, null)) return .{ .bytes = null };
        return .{ .bytes = try fs.readFileSized(arena, io, wt, path.bytes, .{ .size = found.size, .max_bytes = 1 << 31 }) };
    };
    try a.enter(io, options.rules.from(wt), path.bytes);
    const applied = try a.lookup(arena, path.bytes, .file);
    if (try checkout.streamsIn(large, found, .{ .session = conv, .path = path.bytes, .applied = applied })) return .{ .bytes = null };
    const converted = try conv.toGitFile(arena, .{ .path = path.bytes, .size = found.size, .applied = applied }, .{ .storing = options.storing });
    return .{ .bytes = converted.bytes, .means = try conv.meansOf(path.bytes, applied), .irreversible = converted.irreversible };
}

fn diffOf(gpa: Allocator, io: Io, repo: *Repository, from: attributes.From, attrs: *attributes.Attrs, p: *const Partial, options: Options) Self.Error!hunks.FileDiff {
    const nothing: diff_mod.Texts = .{ .old = "", .new = "" };
    // The same content on both sides is not read.
    if (p.old_oid) |old| if (p.new_oid) |new| if (old.eql(new) and p.old_mode != .symlink and p.new_mode != .symlink) return .of(gpa, io, nothing, options.diff);
    if (p.which == .unstaged and p.new_oid != null and p.held == null) {
        var large: hunks.FileDiff = try .of(gpa, io, nothing, options.diff);
        large.binary = true;
        return large;
    }
    const drivers: driver_mod.Drivers = .{ .attrs = attrs, .work_dir = from.wt, .behind = from.behind, .config = repo.configuration() };
    return .ofChange(gpa, io, .{
        .db = repo.objectDatabase(),
        .drivers = drivers,
        .textconv = options.textconv,
        // A binary change is taken whole, by its name.
        .read_binary = false,
        .given = .{ null, p.held },
    }, .{
        .status = if (p.old_oid == null) .added else if (p.new_oid == null) .deleted else .modified,
        .old = if (p.old_oid) |oid| .{ .path = p.path, .mode = p.old_mode.?, .oid = oid } else null,
        .new = if (p.new_oid) |oid| .{ .path = p.path, .mode = p.new_mode.?, .oid = oid } else null,
    }, options.diff);
}

/// What a choice makes of the side it changes.
const Outcome = struct {
    mode: object.Mode,
    content: union(enum) {
        /// What it holds already.
        same,
        /// What the other side holds.
        other,
        /// A text of its own, `arena`'s.
        made: []const u8,
    },
};

/// Which side a choice changes: the old one, as staging does, or the new one,
/// as unstaging and discarding do.
const Onto = enum { old, new };

/// The file `choice` makes of the side `onto`, `null` for none.
fn outcome(p: *const Partial, arena: Allocator, choice: Choice, onto: Onto) Self.Error!?Outcome {
    const base = if (onto == .old) p.old_mode else p.new_mode;
    const other = if (onto == .old) p.new_mode else p.old_mode;
    const part = switch (choice) {
        .whole => {
            const mode = other orelse return null;
            const equal = base != null and base != .symlink and mode != .symlink and p.old_oid.?.eql(p.new_oid.?);
            return .{ .mode = mode, .content = if (equal) .same else .other };
        },
        .part => |part| part,
    };
    if (!p.isByLines()) return error.NotByLines;
    const lines = part.lines;
    const all = lines.hasAll(p.diff.lines);
    const any = lines.hasAny(p.diff.lines);
    if (base == null and !part.file and !any) return null;
    if (other == null and part.file and all) return null;
    const mode = if (base == null) other.? else if (other == null) base.? else if (part.mode) other.? else base.?;
    if (base != null and !any) return .{ .mode = mode, .content = .same };
    const text = if (onto == .old) try p.diff.apply(arena, lines) else try p.diff.revert(arena, lines);
    const theirs = if (onto == .old) p.diff.new else p.diff.old;
    if (base != null and std.mem.eql(u8, text, if (onto == .old) p.diff.old else p.diff.new)) return .{ .mode = mode, .content = .same };
    if (other != null and std.mem.eql(u8, text, theirs)) return .{ .mode = mode, .content = .other };
    return .{ .mode = mode, .content = .{ .made = text } };
}

/// Take `choice` of what `read` found unstaged into the index. A new file is
/// added with the lines chosen, an intent to add with it, and one that is
/// gone from the working tree leaves the index once all of it is chosen.
///
/// `error.Changed` where the index has another entry for the path than when
/// it was read. What is stored is what was read, whatever the file holds by
/// now; only a file whose content LFS keeps apart, one too large to have
/// been held, or one in another encoding taken whole, has to be the same
/// still.
///
/// A file taken whole is refused where `git add` refuses it: one that is not
/// in its `working-tree-encoding`, or whose line endings `core.safecrlf`
/// keeps out (`error.IrreversibleConversion`). Lines are not, as with
/// `git add -p`.
///
/// A file that comes where the index has a directory takes the place of
/// every entry in it, and an entry for a directory above it goes too, as with
/// `git add`; neither is part of what was read.
pub fn stage(p: *Partial, io: Io, repo: *Repository, choice: Choice, options: WriteOptions) Self.Error!void {
    aegis.assert.invariant(p.which == .unstaged, "what is staged was read as unstaged");
    const gpa = p.arena.child_allocator;
    if (p.used) return error.Changed;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const made = try outcome(p, arena.allocator(), choice, .old);
    if (isNothing(made, p.old_mode)) return;
    var locked = try lockUnchanged(p, gpa, io, repo);
    defer locked.deinit(io);
    var stat: fs.Stat = .none;
    const oid: ?Oid = if (made) |to| switch (to.content) {
        .same => p.old_oid.?,
        .made => |text| try repo.objectDatabase().write(io, .blob, text),
        .other => try storeFile(p, gpa, arena.allocator(), io, repo, &locked.index, .{ .write = options, .whole = choice == .whole }, &stat),
    } else null;
    try install(p, io, &locked, if (made) |to| .{ .mode = to.mode, .oid = oid.?, .stat = stat } else null);
}

/// Put the index back to `HEAD` in what `choice` takes of the staged
/// change. The working tree is not touched. `error.Changed` where the index
/// or `HEAD` has something else for the path than when it was read.
///
/// A file that comes back where the index has a directory by now takes the
/// place of every entry staged in it, as with `git reset`; none of them is
/// part of what was read. One that a sparse checkout leaves out is marked
/// `skip-worktree`, as `git reset` marks it, so that it is not taken for
/// deleted.
pub fn unstage(p: *Partial, io: Io, repo: *Repository, choice: Choice) Self.Error!void {
    aegis.assert.invariant(p.which == .staged, "what is unstaged was read as staged");
    const gpa = p.arena.child_allocator;
    if (p.used) return error.Changed;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const made = try outcome(p, arena.allocator(), choice, .new);
    if (isNothing(made, p.new_mode)) return;
    var locked = try lockUnchanged(p, gpa, io, repo);
    defer locked.deinit(io);
    const head = try headSide(io, repo, p.path);
    const same = if (head) |now| p.old_oid != null and now.mode == p.old_mode.? and now.oid.eql(p.old_oid.?) else p.old_oid == null;
    if (!same) return error.Changed;
    const to = made orelse return install(p, io, &locked, null);
    const oid = switch (to.content) {
        .same => p.new_oid.?,
        .other => p.old_oid.?,
        .made => |text| try repo.objectDatabase().write(io, .blob, text),
    };
    const left_out = p.entry == null and try leftOut(io, repo, p.path);
    try install(p, io, &locked, .{ .mode = to.mode, .oid = oid, .skip_worktree = left_out });
}

/// Whether a sparse checkout leaves `path` out.
fn leftOut(io: Io, repo: *Repository, path: []const u8) Self.Error!bool {
    var state = try repo.loadWorktree(io, .{ .filters = .none });
    defer state.deinit(io);
    return sparse.leavesOut(state.rules().sparse, path);
}

/// Put the working tree's file back to the index in what `choice` takes of
/// the unstaged change. The index is not touched, and what is taken back is
/// kept nowhere: it is gone, as with `git checkout -p`. A file the index has
/// nothing for, which git's command never offers, is deleted by `.whole`,
/// and by a part where all of it is chosen and `Part.file` says so.
///
/// Of a part, the lines not chosen stay byte for byte: the file is stored and
/// written once more to see that it comes back as it is, a filter's program
/// run for it, and what is written in its place has to get the same line
/// endings and the same encoding. Else it is `error.OtherLinesChange`, where
/// git changes those lines and says nothing. `WriteOptions.others` asks for
/// git's way. A filter's program that makes of one line what the others
/// decide, as one that sorts or encrypts the file, cannot be found out like
/// this: with one, lines not chosen may change.
///
/// `error.Changed` where the index has another entry for the path than when
/// it was read, or the file is not what was read, looked at once the
/// new one is whole and right before it takes the old one's place. A write
/// by another program between the two is lost: no file system offers a
/// rename that would tell.
pub fn discard(p: *Partial, io: Io, repo: *Repository, choice: Choice, options: WriteOptions) Self.Error!void {
    aegis.assert.invariant(p.which == .unstaged, "what is discarded was read as unstaged");
    const gpa = p.arena.child_allocator;
    if (p.used) return error.Changed;
    const wt = repo.workDirectory() orelse return error.BareRepository;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const made = try outcome(p, arena.allocator(), choice, .new);
    if (isNothing(made, p.new_mode)) return;
    var index = try openIndex(io, repo);
    defer index.deinit();
    try requireEntry(p, gpa, io, repo, &index);
    var state = try repo.loadWorktree(io, .{ .filters = options.grants.filters });
    defer state.deinit(io);
    const db = repo.objectDatabase();
    const rules = state.rules().over(&index, db);
    var conv: convert.Session = .open(gpa, io, .{
        .wt = .of(wt),
        .kind = db.objectFormat(),
        .core = rules.core,
        .filters = rules.filters,
        .programs = options.grants.programs,
        .report = options.filter_report,
    });
    defer conv.deinit(io);
    if (choice == .part) if (made) |to| {
        const text: ?[]const u8 = switch (to.content) {
            .same => null,
            .other => p.diff.old,
            .made => |own| own,
        };
        if (text) |new| try requireOthers(p, arena.allocator(), io, wt, .{ .conv = &conv, .rules = rules, .text = new, .others = options.others });
    };
    putBack(p, gpa, io, wt, db, &conv, rules, made) catch |err| return switch (err) {
        error.LocalChangesWouldBeOverwritten => error.Changed,
        else => |e| e,
    };
    p.used = true;
}

/// The text a part is to be written as, and by what.
const Rewrite = struct { conv: *convert.Session, rules: checkout.Rules, text: []const u8, others: WriteOptions.Others };

/// That what is read of the file is written as the file is, by the filter it
/// was read through, and `to.text` with the same line endings and in the same
/// encoding, so that it changes no line but the chosen. A filter's program
/// that goes by the whole text may still write another line otherwise.
fn requireOthers(p: *const Partial, arena: Allocator, io: Io, wt: Io.Dir, to: Rewrite) Self.Error!void {
    const conv = to.conv;
    const rules = to.rules;
    // No file there has no other lines.
    if (p.standing != .file) return;
    const held = p.held orelse return;
    const path = try checkout.readable(p.path, rules.protect);
    const applied: attributes.Attributes = if (rules.attrs) |attrs| blk: {
        try attrs.enter(io, rules.from(wt), path.bytes);
        break :blk try attrs.lookup(arena, path.bytes, .file);
    } else .{ .items = &.{} };
    const means = try conv.meansOf(path.bytes, applied);
    if (means.program != p.means.program or means.apart != p.means.apart) return error.FilterNotGranted;
    if (to.others == .as_stored) return;
    if (!try conv.writesAlike(arena, .{ held, to.text }, applied)) return error.OtherLinesChange;
    const was = p.standing.file.oid;
    switch (try conv.toWorktree(arena, .{ .path = path.bytes, .blob = held, .applied = applied }, .{})) {
        .bytes => |back| if (!hash.Hasher.object(was.kind, "blob", back).eql(was)) return error.OtherLinesChange,
        // Only content LFS keeps apart, which has no lines.
        .file => |file| {
            var owned = file;
            owned.deinit(io);
            return error.OtherLinesChange;
        },
        .delayed => return error.OtherLinesChange,
    }
}

fn putBack(p: *const Partial, gpa: Allocator, io: Io, wt: Io.Dir, db: *Odb, conv: *convert.Session, rules: checkout.Rules, made: ?Outcome) checkout.Error!void {
    const path = try checkout.readable(p.path, rules.protect);
    const to = made orelse {
        try p.standing.require(io, wt, path);
        return checkout.removeEntry(io, wt, p.path, rules.protect);
    };
    switch (to.content) {
        .same => {
            try p.standing.require(io, wt, path);
            try fs.setExecutable(io, wt, p.path, to.mode == .exec);
        },
        .other => _ = try checkout.writeEntry(gpa, io, wt, .{ .db = db, .conv = conv, .path = p.path, .mode = to.mode, .oid = p.old_oid.?, .rules = rules, .replacing = p.standing }),
        .made => |text| _ = try checkout.writeBytes(gpa, io, wt, .{ .conv = conv, .path = p.path, .mode = to.mode, .bytes = text, .rules = rules, .replacing = p.standing }),
    }
}

/// Whether what a choice makes is what is there.
fn isNothing(made: ?Outcome, mode: ?object.Mode) bool {
    const to = made orelse return mode == null;
    return to.content == .same and to.mode == mode;
}

/// The index, locked, with the entry `p` was read with, and its marks as
/// `openIndex` gives them.
fn lockUnchanged(p: *const Partial, gpa: Allocator, io: Io, repo: *Repository) Self.Error!Repository.LockedIndex {
    var locked = try repo.lockIndex(io);
    errdefer locked.deinit(io);
    _ = try sparse_checkout.unmarkPresent(io, repo, &locked.index);
    try requireEntry(p, gpa, io, repo, &locked.index);
    return locked;
}

/// That `index` has the entry `p` was read with.
fn requireEntry(p: *const Partial, gpa: Allocator, io: Io, repo: *Repository, index: *Index) Self.Error!void {
    const now = entryAt(gpa, io, repo, index, p.path) catch |err| return switch (err) {
        error.UnmergedPath => error.Changed,
        else => |e| e,
    };
    const was = p.entry orelse return if (now == null) {} else error.Changed;
    const is = now orelse return error.Changed;
    if (!was.oid.eql(is.oid) or was.mode != is.mode or was.intent_to_add != is.intent_to_add) return error.Changed;
}

/// What `install` makes of an entry.
const Installed = struct {
    mode: object.Mode,
    oid: Oid,
    stat: fs.Stat = .none,
    /// The mark of an entry the index does not have yet; any other keeps its
    /// own.
    skip_worktree: bool = false,
};

/// Make the path's entry `to`, or take it out, and write the index.
fn install(p: *Partial, io: Io, locked: *Repository.LockedIndex, to: ?Installed) Self.Error!void {
    const index = &locked.index;
    if (to) |new| {
        var entry: index_mod.Entry = if (index.find(p.path)) |was| was.* else .{ .path = p.path, .oid = new.oid, .mode = new.mode, .skip_worktree = new.skip_worktree };
        entry.oid = new.oid;
        entry.mode = new.mode;
        entry.stat = new.stat;
        entry.intent_to_add = false;
        entry.fsmonitor_valid = false;
        try index.takeRoom(p.path);
        try index.add(entry);
    } else _ = index.remove(p.path);
    try locked.commit(io);
    p.used = true;
}

/// How `storeFile` stores: `whole` as `git add` does, refusing what it does.
const Storing = struct { write: WriteOptions, whole: bool };

/// Store the working tree's side whole, and give its stat where the file is
/// still the one that was read.
fn storeFile(p: *const Partial, gpa: Allocator, arena: Allocator, io: Io, repo: *Repository, index: *const Index, storing: Storing, stat: *fs.Stat) Self.Error!Oid {
    const options = storing.write;
    const wt = repo.workDirectory() orelse return error.BareRepository;
    const db = repo.objectDatabase();
    const want = p.new_oid.?;
    var state = try repo.loadWorktree(io, .{ .filters = options.grants.filters });
    defer state.deinit(io);
    const rules = state.rules().over(index, db);
    if (storing.whole and p.irreversible and rules.core.safecrlf == .true) return error.IrreversibleConversion;
    const again = p.means.apart or (storing.whole and p.means.encoded);
    const path = try checkout.readable(p.path, rules.protect);
    // Looked at before the content, so a stat is never newer than it.
    const seen = try fs.statAt(io, wt, p.path);
    if (seen) |found| if (p.standing.eql(try .at(io, wt, db.objectFormat(), path))) {
        stat.* = found.stat;
        // Its bytes are the ones held; only what is kept elsewhere, or was
        // not held, is read again.
        if (!again) if (p.held) |bytes| return db.write(io, .blob, bytes);
        if (p.held == null) {
            const pack = try db.beginPack(io, checkout.streamedPackOptions(db));
            const oid = checkout.writeFileInto(io, wt, db, pack, path) catch |err| {
                db.abortPack(io, pack);
                return err;
            };
            _ = try db.finishPack(io, pack);
            return if (oid.eql(want)) oid else error.Changed;
        }
        const inputs: FileInputs = .{ .index = index, .repo = repo, .rules = rules, .grants = options.grants, .report = options.filter_report, .tracked = null };
        var conv = inputs.session(gpa, io, wt);
        defer conv.deinit(io);
        const stored = try storedAs(arena, io, wt, &conv, path, found, .{ .rules = rules, .mode = p.new_mode.?, .storing = .store });
        // `null` where the attributes have changed since and nothing
        // converts it any more.
        const oid = try db.write(io, .blob, stored.bytes orelse return error.Changed);
        return if (oid.eql(want)) oid else error.Changed;
    };
    if (again) return error.Changed;
    return db.write(io, .blob, p.held orelse return error.Changed);
}
