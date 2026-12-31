//! Which commit each line of a file comes from, as `git blame` says.
//!
//! The answer is git's because the walk is git's (`blame.c`): every line
//! starts suspected of the commit blamed, and a commit passes each of its
//! suspects to a parent whose copy of the file has that line unchanged, by
//! the same line diff git takes (Myers with the indent heuristic, no
//! context). Parents are asked in order: first for the file at the same
//! path, then, for a parent that has none, for the file it was renamed
//! from, by git's rename detection with only this path as the destination.
//! A parent whose copy is the same blob takes every suspect at once, and of
//! two parents with the same blob only the first is asked. What no parent
//! takes is the commit's own, unless `Options.moves` or `Options.copies` has
//! it looked for elsewhere first: git's `-M` and `-C`, off as they are there.
//!
//! `reverse` asks the other way, from an old version on: which commit was the
//! last to have each line.
//!
//! Commits are taken newest first by committer date, as git takes them; a
//! commit that receives suspects after it was taken is taken again, so the
//! answer does not depend on the order. A shallow repository's boundary has
//! no parents here, so the lines that reach it are its own.
//!
//! A text no commit has, an editor's or the working file's, is a version of
//! its own after the commit blamed, `Buffer`: the walk begins with it, and
//! the lines none of its parents has are nobody's yet.

const ErrorNamespace = @This();
const Self = @This();

const std = @import("std");
const aegis = @import("aegis");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const hash = @import("../hash/hash.zig");
const object = @import("../object/object.zig");
const odb_mod = @import("../odb/odb.zig");
const index_mod = @import("../index/index.zig");
const diff = @import("diff.zig");
const rename = @import("rename.zig");
const common_tail = @import("common_tail.zig");
const blame_ignore = @import("blame/ignore.zig");
const line_range = @import("line_range.zig");
const textconv_mod = @import("textconv.zig");
const driver_mod = @import("driver.zig");
const attributes = @import("../patterns.zig").attributes;
const config_mod = @import("../config/config.zig");
const fs = @import("../fs/fs.zig");
const rev_walk = @import("../walk/walk.zig");
const sorting = @import("../sorting.zig");
const parallax = @import("parallax");

const Oid = hash.Oid;

/// Errors from a blame.
pub const Error = diff.Error || diff.TextError || object.ParseError || textconv_mod.Error || driver_mod.Error || attributes.Error || rev_walk.Error || error{
    /// The path is not a file in the commit blamed.
    PathNotFound,
    /// A line range that begins at line zero or ends before it begins.
    LineRangeInvalid,
    /// A line range that begins after the file's last line.
    LineRangePastEnd,
    /// `reverse` with `Options.first_parent`, and the first parents of the
    /// last commit do not lead to the first.
    NotOnFirstParentChain,
};

/// Errors from reading the commits to ignore.
pub const IgnoreError = Error || odb_mod.PeelError || config_mod.PathSettingError || aegis.own.ReadFileError || error{
    /// An ignore-revs file that is not there: "could not open object name
    /// list".
    IgnoreRevsFileMissing,
    /// A line of one that is not a full object name: "invalid object name".
    InvalidIgnoreRev,
};

/// How a blame is taken.
pub const Options = struct {
    /// `-L`: the lines blamed, of the version blamed, in any order; a line
    /// two ranges name is blamed once. Empty is every line. A range that
    /// ends after the last line ends there. `line_range.parse` reads git's
    /// spellings.
    lines: []const LineRange = &.{},
    /// `-w`: a line that differs from the parent's in whitespace alone is
    /// the parent's.
    ignore_all_whitespace: bool = false,
    /// `--first-parent`: a merge asks its first parent alone, so what came
    /// from another is the merge's.
    first_parent: bool = false,
    /// `^<commit>`: the blame goes no further back than these. A line that
    /// is still unsettled at a commit one of them is or reaches is that
    /// commit's, `Hunk.boundary`. What they reach is what `git rev-list`
    /// leaves out for them.
    oldest: []const Oid = &.{},
    /// Follow the file to the path it had before a whole-file rename, as
    /// git does unless told `--no-follow`.
    follow_renames: bool = true,
    /// `-M`: lines a commit moved within the file are blamed on where they
    /// were before. `null` asks for none, unless `copies` does.
    moves: ?Moves = null,
    /// `-C`: so are lines it moved or copied from another file. Moves within
    /// the file are looked for too, by `moves` or its defaults.
    copies: ?Copies = null,
    /// Commits whose changes are passed over: `--ignore-rev`,
    /// `--ignore-revs-file` and `blame.ignoreRevsFile` (see
    /// `ignoredRevisions`). A line such a commit changed is given to the
    /// parent line it most likely came from, as git guesses it, and marked
    /// `ignored`; one it finds no line for stays the commit's, marked
    /// `unblamable`.
    ignore: []const Oid = &.{},
    /// `--textconv`, which `git blame` has by default: each version of a
    /// file whose driver has a `textconv` is blamed as the program's text.
    textconv: ?*const textconv_mod.Textconv = null,
    /// The driver each version takes, as `diff.unified`'s sides take
    /// theirs: what converts it under `textconv`.
    drivers: driver_mod.Drivers = .{},
};

/// How lines moved within a file are looked for.
pub const Moves = struct {
    /// A run of lines counts as moved where it has as many letters and
    /// digits as this, or more: the braces and blank lines every file has
    /// say nothing.
    letters: u32 = 20,
};

/// How lines from other files are looked for.
pub const Copies = struct {
    from: From = .changed,
    /// As `Moves.letters`.
    letters: u32 = 40,

    pub const From = enum {
        /// `-C`: the files the same commit changed.
        changed,
        /// `-C -C`: in the commit that made the file, any file there was.
        any_at_creation,
        /// `-C -C -C`: in every commit, any file there was. Each one a line
        /// is still unsettled at reads them all.
        any,
    };
};

/// Lines of a file, counted from one as git and editors count them.
pub const LineRange = line_range.LineRange;

/// A run of lines that come from one commit, at consecutive lines there.
pub const Hunk = struct {
    /// Where the run starts in the file blamed, counting from one, and how
    /// many lines it has.
    final_start: u32,
    count: u32,
    /// The commit the lines come from; `null` for lines of the buffer that
    /// no commit has.
    commit: ?Oid,
    /// The file's path in that commit. Owned by the `Blame`.
    path: []const u8,
    /// Where the run starts in that commit's copy of the file, from one.
    orig_start: u32,
    /// The lines passed over an ignored commit to get here: what git marks
    /// with `?` under `blame.markIgnoredLines`.
    ignored: bool = false,
    /// The lines an ignored commit changed and no parent line was found
    /// for: what git marks with `*` under `blame.markUnblamableLines`.
    unblamable: bool = false,
    /// `Options.oldest` ended the blame here: the lines are this commit's or
    /// older. git marks them with `^`, and a root commit's too, which this
    /// does not.
    boundary: bool = false,
};

/// Every line asked for, by where it comes from.
pub const Blame = struct {
    pub const Error = ErrorNamespace.Error;

    gpa: Allocator,
    arena: std.heap.ArenaAllocator.State,
    /// In the order of the file's lines, covering each line asked for once.
    hunks: []Hunk,

    pub fn deinit(b: *Blame) void {
        var arena = b.arena.promote(b.gpa);
        arena.deinit();
        b.* = undefined;
    }
};

/// The file blamed.
pub const Inputs = struct {
    /// The commit whose version is blamed; with `buffer`, the one the buffer
    /// was made from.
    commit: Oid,
    path: []const u8,
    /// A version after `commit` that no commit has: an editor's unsaved
    /// text, or the working file, which `worktree.blame` reads. Its path
    /// need not be in `commit`: a new file's lines are all the buffer's.
    buffer: ?Buffer = null,
};

/// A version of a file that no commit has.
pub const Buffer = struct {
    /// The text as git would store it: line endings and filters undone.
    bytes: []const u8,
    /// The other commits a merge in progress would have as parents,
    /// `MERGE_HEAD`.
    merging: []const Oid = &.{},
    /// The index the file stands in. It says which files are gone since
    /// `commit`, so a file moved and not committed yet is followed to its
    /// old path. Without it such a file is a new one.
    index: ?*const index_mod.Index = null,
};

/// Blame `inputs.path` as `inputs.commit` has it, or as the buffer does.
pub fn file(gpa: Allocator, io: Io, db: *odb_mod.Odb, inputs: Inputs, options: Options) Self.Error!Blame {
    var work: std.heap.ArenaAllocator = .init(gpa);
    defer work.deinit();
    var s: Scoreboard = .{ .gpa = gpa, .arena = work.allocator(), .io = io, .db = db, .options = options, .differ = .init(gpa), .scratch = .init(gpa) };
    defer s.deinit();
    if (options.oldest.len != 0) s.newer = try newerThan(s.arena, gpa, io, db, inputs, options);
    const start, const origin = if (inputs.buffer) |*buffer| try s.unsaved(inputs, buffer) else committed: {
        break :committed try s.committed(inputs.commit, inputs.path);
    };
    return s.run(start, origin);
}

/// The versions a reverse blame goes through.
pub const ReverseInputs = struct {
    /// The commit whose version is blamed.
    commit: Oid,
    path: []const u8,
    /// The last commit looked at, which `commit` leads to.
    until: Oid,
};

/// `git blame --reverse <commit>..<until>`: for each line of `inputs.path` as
/// `inputs.commit` has it, the last commit up to `inputs.until` that still
/// has it, and where. A line gone in the very next commit is `inputs.commit`'s
/// own, which git marks with `^` and this leaves to the caller to see.
///
/// Where history branches, the line is followed down the branches in git's
/// order, the oldest commit after a fork first. `Options.oldest` is not read.
pub fn reverse(gpa: Allocator, io: Io, db: *odb_mod.Odb, inputs: ReverseInputs, options: Options) Self.Error!Blame {
    var work: std.heap.ArenaAllocator = .init(gpa);
    defer work.deinit();
    var s: Scoreboard = .{ .gpa = gpa, .arena = work.allocator(), .io = io, .db = db, .options = options, .differ = .init(gpa), .scratch = .init(gpa) };
    defer s.deinit();
    s.children = try childrenBetween(s.arena, gpa, io, db, inputs, options.first_parent);
    const start, const origin = try s.committed(inputs.commit, inputs.path);
    return s.run(start, origin);
}

/// A commit's children by its name.
const Children = std.AutoHashMapUnmanaged([hash.max_raw_len]u8, std.ArrayList(Oid));

/// The children each commit has among those `git rev-list <commit>..<until>`
/// lists, in the order git's `set_children` leaves them; with `first_parent`,
/// the one line of first parents alone.
fn childrenBetween(arena: Allocator, gpa: Allocator, io: Io, db: *odb_mod.Odb, inputs: ReverseInputs, first_parent: bool) Self.Error!Children {
    var out: Children = .empty;
    var walk: rev_walk.Walk = .init(gpa, db);
    defer walk.deinit();
    walk.first_parent = first_parent;
    try walk.push(inputs.until);
    if (!first_parent) try walk.hide(inputs.commit);
    const Listed = struct { oid: Oid, parents: []const Oid };
    var listed: std.ArrayList(Listed) = .empty;
    var arrived = !first_parent;
    while (try walk.next(io)) |commit| {
        if (first_parent and commit.oid.eql(inputs.commit)) {
            arrived = true;
            break;
        }
        const parents = if (first_parent and commit.parents.len > 1) commit.parents[0..1] else commit.parents;
        try listed.append(arena, .{ .oid = commit.oid, .parents = try arena.dupe(Oid, parents) });
    }
    if (!arrived) return error.NotOnFirstParentChain;
    // git puts each child before those it has.
    var i = listed.items.len;
    while (i != 0) {
        i -= 1;
        for (listed.items[i].parents) |parent| {
            const slot = try out.getOrPutValue(arena, parent.bytes, .empty);
            try slot.value_ptr.append(arena, listed.items[i].oid);
        }
    }
    return out;
}

fn sameCommit(a: ?Oid, b: ?Oid) bool {
    const one = a orelse return b == null;
    return one.eql(b orelse return false);
}

/// Lines counted from zero, `end` the first after them.
const Span = struct {
    start: u32,
    end: u32,

    fn lessThan(_: void, a: Span, b: Span) bool {
        return a.start < b.start;
    }
};

/// `ranges` in the file's order, those that overlap or touch made one.
fn spans(arena: Allocator, ranges: []const LineRange, line_count: u32) (Allocator.Error || error{ LineRangeInvalid, LineRangePastEnd })![]const Span {
    if (ranges.len == 0) return arena.dupe(Span, &.{.{ .start = 0, .end = line_count }});
    const given = try arena.alloc(Span, ranges.len);
    for (ranges, given) |range, *span| {
        const last = range.last orelse @max(range.first, line_count);
        if (range.first == 0 or last < range.first) return error.LineRangeInvalid;
        // From the first line to the last is a file with no line in it too.
        const everything = range.first == 1 and range.last == null;
        if (range.first > line_count and !everything) return error.LineRangePastEnd;
        span.* = .{ .start = range.first - 1, .end = @min(last, line_count) };
    }
    // Unique: spans that begin alike become one, whichever is first.
    std.mem.sortUnstable(Span, given, {}, Span.lessThan);
    var kept: usize = 0;
    for (given[1..]) |span| {
        if (span.start <= given[kept].end) {
            given[kept].end = @max(given[kept].end, span.end);
        } else {
            kept += 1;
            given[kept] = span;
        }
    }
    return given[0 .. kept + 1];
}

/// The commits a blame that ends at `options.oldest` goes through: what
/// `git rev-list <commit> <merging>... ^<oldest>...` lists.
fn newerThan(arena: Allocator, gpa: Allocator, io: Io, db: *odb_mod.Odb, inputs: Inputs, options: Options) rev_walk.Error!Oid.Set {
    var walk: rev_walk.Walk = .init(gpa, db);
    defer walk.deinit();
    walk.first_parent = options.first_parent;
    try walk.push(inputs.commit);
    if (inputs.buffer) |buffer| for (buffer.merging) |oid| try walk.push(oid);
    for (options.oldest) |oid| try walk.hide(oid);
    var newer: Oid.Set = .empty;
    while (try walk.next(io)) |commit| try newer.put(arena, commit.oid, {});
    return newer;
}

/// git's `build_ignorelist` for the files: the commits named in each
/// `blame.ignoreRevsFile` -- the values read as git's `string_list_insert`
/// keeps them, sorted and each once -- then in each of `files`
/// (`--ignore-revs-file`), an empty name forgetting what came before. A
/// line is a full object name, with what follows a `#` and blank lines
/// left out; one that does not peel to a commit is passed over.
/// `--ignore-rev` is the caller's to resolve.
/// The result is `arena`'s.
/// Where the commits to ignore are named.
pub const IgnoreSources = struct {
    /// Read for `blame.ignoreRevsFile`.
    config: *const config_mod.Config,
    /// Where a relative path is found from, which its owner keeps open.
    base: aegis.own.Unowned(Io.Dir),
    /// `--ignore-revs-file`, after the configured ones.
    files: []const []const u8 = &.{},
};

pub fn ignoredRevisions(arena: Allocator, io: Io, db: *odb_mod.Odb, sources: IgnoreSources) IgnoreError![]Oid {
    const config = sources.config;
    const base = sources.base.get();
    const files = sources.files;
    var names: std.ArrayList([]const u8) = .empty;
    var it = config.iterate(&.{"blame.ignorerevsfile"});
    while (it.next()) |entry| {
        const path = (try config_mod.pathSetting(arena, io, base, config.sources.home, entry.value)) orelse continue;
        const at = std.sort.lowerBound([]const u8, names.items, path, orderText);
        if (at < names.items.len and std.mem.eql(u8, names.items[at], path)) continue;
        try names.insert(arena, at, path);
    }
    try names.appendSlice(arena, files);
    var set: std.ArrayList(Oid) = .empty;
    for (names.items) |name| {
        if (name.len == 0) {
            set.clearRetainingCapacity();
            continue;
        }
        const text = (try fs.readFileAlloc(arena, io, base, name, 1 << 30)) orelse return error.IgnoreRevsFileMissing;
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |raw| {
            var line = raw[0 .. std.mem.findScalar(u8, raw, '#') orelse raw.len];
            line = std.mem.trim(u8, line, " \t\r\n\x0b\x0c");
            if (line.len == 0) continue;
            const oid = Oid.parse(db.objectFormat(), line) catch return error.InvalidIgnoreRev;
            const commit = try peelToCommit(io, db, oid) orelse continue;
            for (set.items) |x| {
                if (x.eql(commit)) break;
            } else try set.append(arena, commit);
        }
    }
    return set.items;
}

fn orderText(key: []const u8, item: []const u8) std.math.Order {
    return std.mem.order(u8, key, item);
}

/// The commit `oid` is or a tag chain ends at; `null` for anything else or
/// nothing.
fn peelToCommit(io: Io, db: *odb_mod.Odb, oid: Oid) odb_mod.PeelError!?Oid {
    return db.peelTo(io, oid, .commit) catch |err| switch (err) {
        error.ObjectNotFound => null,
        // A tag that does not read as one names no commit.
        error.MalformedObject, error.MissingHeader, error.InvalidObjectId, error.UnknownObjectType => null,
        else => |e| e,
    };
}

/// `blame.markIgnoredLines` and `blame.markUnblamableLines`: whether git
/// writes `?` before a line passed over an ignored commit, and `*` before
/// one an ignored commit changed that no parent line was found for.
pub const Marks = struct { ignored: bool, unblamable: bool };

pub fn marks(config: *const config_mod.Config) config_mod.ValueError!Marks {
    return .{
        .ignored = try config.getBool("blame.markignoredlines", false),
        .unblamable = try config.getBool("blame.markunblamablelines", false),
    };
}

/// How many lines `text` holds, a last one without a newline counted: a
/// `u32` numbers them, as a diff does, so a text of 4 GiB or more is
/// `error.InputTooLarge`.
fn lineCount(text: []const u8) error{InputTooLarge}!u32 {
    if (text.len > std.math.maxInt(u32)) return error.InputTooLarge;
    const newlines = std.mem.count(u8, text, "\n");
    const unterminated = text.len != 0 and text[text.len - 1] != '\n';
    return @intCast(newlines + @intFromBool(unterminated));
}

/// Lines under suspicion, git's `blame_entry`: where they begin in the file
/// blamed and in the suspect's copy, both from zero; and what an ignored
/// commit did to them on the way. What is moved is looked for a run at a
/// time, so two that come to stand side by side stay two.
const Suspect = struct {
    final: u32,
    at: u32,
    len: u32,
    ignored: bool = false,
    unblamable: bool = false,

    /// The first `len` lines, the others left in `e`.
    fn take(e: *Suspect, len: u32) Suspect {
        var head = e.*;
        head.len = len;
        e.final += len;
        e.at += len;
        e.len -= len;
        return head;
    }

    /// The same lines, beginning at `at` in another copy.
    fn movedTo(e: Suspect, at: u32) Suspect {
        var there = e;
        there.at = at;
        return there;
    }
};

/// The text of the file blamed by its lines, for what is moved to be looked
/// for by.
const Final = struct {
    text: []const u8,
    /// Where each line begins, and the end.
    starts: []const u32,
    /// The letters and digits before each line, and in all.
    letters: []const u32,

    fn of(arena: Allocator, given: []const u8, line_count: u32) Allocator.Error!Final {
        const text = try arena.dupe(u8, given);
        const starts = try arena.alloc(u32, @as(usize, line_count) + 1);
        const letters = try arena.alloc(u32, starts.len);
        starts[0] = 0;
        letters[0] = 0;
        var line: usize = 0;
        var count: u32 = 0;
        for (text, 1..) |byte, end| {
            count += @intFromBool(std.ascii.isAlphanumeric(byte));
            if (byte != '\n' and end != text.len) continue;
            line += 1;
            starts[line] = @intCast(end);
            letters[line] = count;
        }
        return .{ .text = text, .starts = starts, .letters = letters };
    }

    fn lines(f: *const Final, start: u32, len: u32) []const u8 {
        return f.text[f.starts[start]..f.starts[start + len]];
    }

    fn lettersIn(f: *const Final, start: u32, len: u32) u32 {
        return f.letters[start + len] - f.letters[start];
    }
};

/// A file in one commit, and the lines it is suspected of.
const Origin = struct {
    /// `null` for the buffer.
    commit: ?Oid,
    path: []const u8,
    /// As the entry it was found by has it: a tree may hold an entry its
    /// own path does not lead to, one named `a/b` beside a directory `a`.
    mode: object.Mode,
    /// The buffer's is what its bytes hash to, and may name no object.
    blob: Oid,
    /// The walk's `gpa`'s, freed once every line is passed on or settled.
    suspects: std.ArrayList(Suspect) = .empty,
    /// What `textFor` found, the database's allocator's; held while the
    /// walk has the file in hand (`Scoreboard.finished`).
    text: ?[]u8 = null,
};

/// A commit as the walk knows it.
const Node = struct {
    /// `null`, and so is the tree, for the buffer.
    oid: ?Oid,
    tree: ?Oid,
    /// Whom its lines are passed to: its parents, or in reverse its children.
    parents: []const Oid,
    /// When it is taken, the least first: newest commits, or in reverse the
    /// oldest.
    turn: i64,
    /// Of those with one turn, the first to be queued goes first.
    arrival: u64 = 0,
    origins: std.ArrayList(*Origin) = .empty,
    queued: bool = false,
};

/// Lines settled on their origin.
const Guilty = struct {
    final: u32,
    at: u32,
    len: u32,
    origin: *const Origin,
    ignored: bool,
    unblamable: bool,
    boundary: bool,

    fn lessThan(_: void, a: Guilty, b: Guilty) bool {
        return a.final < b.final;
    }
};

/// Where a run of lines was found in another file, or another place.
const Found = struct {
    /// Which of the files looked in.
    file: usize,
    /// The first of its lines, counted from the run's own first.
    start: u32,
    len: u32,
    /// Where it is there.
    at: u32,
};

/// A file lines may have come from.
const Place = struct {
    path: []const u8,
    entry: odb_mod.TreeEntry,
    /// Its text, where the walk holds it.
    text: ?[]const u8 = null,
};

fn soonerFirst(_: void, a: *Node, b: *Node) std.math.Order {
    const by_turn = std.math.order(a.turn, b.turn);
    return if (by_turn == .eq) std.math.order(a.arrival, b.arrival) else by_turn;
}

/// The walk. What it holds of the file's content is what the commits still
/// to be taken need: a version's text and its suspected lines go when its
/// commit is done, so a long history costs no more than a short one but for
/// the commits' names.
const Scoreboard = struct {
    gpa: Allocator,
    /// What lasts as long as the walk: the commits, their paths, and the
    /// lines settled.
    arena: Allocator,
    /// What lasts one `pass`.
    scratch: std.heap.ArenaAllocator,
    io: Io,
    db: *odb_mod.Odb,
    options: Options,
    nodes: std.AutoHashMapUnmanaged([hash.max_raw_len]u8, *Node) = .empty,
    /// The version no commit has, where the blame begins with one.
    buffer: ?struct { node: *Node, given: *const Buffer } = null,
    /// With `Options.oldest`, the commits the blame goes through; it ends at
    /// any other.
    newer: ?Oid.Set = null,
    /// In reverse, whom each commit passes its lines to.
    children: ?Children = null,
    /// With `Options.moves` or `Options.copies`, the file blamed.
    final: ?Final = null,
    /// The workspace every diff of the walk is taken in: after the first, a
    /// diff allocates only where it needs more room than any before it.
    differ: parallax.Differ,
    queue: std.PriorityQueue(*Node, void, soonerFirst) = .empty,
    arrivals: u64 = 0,
    guilty: std.ArrayList(Guilty) = .empty,

    fn deinit(s: *Scoreboard) void {
        var it = s.nodes.valueIterator();
        while (it.next()) |n| s.release(n.*);
        if (s.buffer) |buffer| s.release(buffer.node);
        s.scratch.deinit();
        s.differ.deinit();
    }

    fn release(s: *Scoreboard, n: *Node) void {
        for (n.origins.items) |o| {
            o.suspects.deinit(s.gpa);
            s.dropText(o);
        }
    }

    /// Blame the lines asked for on `origin`, in `start`, and pass them on
    /// until each is settled.
    fn run(s: *Scoreboard, start: *Node, blamed: *Origin) Self.Error!Blame {
        const io = s.io;
        const gpa = s.gpa;
        var out_arena: std.heap.ArenaAllocator = .init(gpa);
        errdefer out_arena.deinit();
        const text = try s.textFor(blamed);
        const line_count = try lineCount(text);
        if (s.options.moves != null or s.options.copies != null) s.final = try .of(s.arena, text, line_count);
        const asked = try spans(s.arena, s.options.lines, line_count);
        var asked_count: usize = 0;
        for (asked) |span| asked_count += span.end - span.start;
        for (asked) |span| if (span.end != span.start) try blamed.suspects.append(s.gpa, .{ .final = span.start, .at = span.start, .len = span.end - span.start });
        try s.enqueue(start);

        while (s.queue.pop()) |n| {
            // A step is one commit: its tree and its parents' read from the
            // database, which a cache may answer without a cancellation point.
            try io.checkCancel();
            n.queued = false;
            const at_boundary = s.endsAt(n);
            // Origins the walk adds to this commit while it works go on the
            // list behind these and are taken in turn.
            var i: usize = 0;
            while (i < n.origins.items.len) : (i += 1) {
                const o = n.origins.items[i];
                if (o.suspects.items.len == 0) continue;
                if (at_boundary) {
                    try s.settle(o, .{ .boundary = true });
                    s.finished(o, &.{});
                } else try s.pass(n, o);
            }
        }

        // One hunk per run of lines with one source, in the file's order.
        // Unique: each line of the file is blamed once, so no two begin alike.
        std.mem.sortUnstable(Guilty, s.guilty.items, {}, Guilty.lessThan);
        const arena = out_arena.allocator();
        var hunks: std.ArrayList(Hunk) = .empty;
        for (s.guilty.items) |g| {
            if (hunks.items.len != 0) {
                const last = &hunks.items[hunks.items.len - 1];
                if (sameCommit(last.commit, g.origin.commit) and std.mem.eql(u8, last.path, g.origin.path) and
                    last.final_start + last.count == g.final + 1 and last.orig_start + last.count == g.at + 1 and
                    last.ignored == g.ignored and last.unblamable == g.unblamable and last.boundary == g.boundary)
                {
                    last.count += g.len;
                    continue;
                }
            }
            const owned = if (hunks.items.len != 0 and std.mem.eql(u8, hunks.items[hunks.items.len - 1].path, g.origin.path))
                hunks.items[hunks.items.len - 1].path
            else
                try arena.dupe(u8, g.origin.path);
            try hunks.append(arena, .{ .final_start = g.final + 1, .count = g.len, .commit = g.origin.commit, .path = owned, .orig_start = g.at + 1, .ignored = g.ignored, .unblamable = g.unblamable, .boundary = g.boundary });
        }
        // What `Blame` promises: every line asked for blamed once, the hunks in
        // the file's order without an overlap.
        var next_line: usize = 1;
        var covered: usize = 0;
        for (hunks.items) |h| {
            aegis.assert.invariant(h.final_start >= next_line, "no line is in two hunks");
            next_line = @as(usize, h.final_start) + h.count;
            covered += h.count;
        }
        aegis.assert.invariant(covered == asked_count and next_line <= @as(usize, line_count) + 1, "every line asked for is blamed once");
        return .{ .gpa = gpa, .arena = out_arena.state, .hunks = hunks.items };
    }

    /// The file `path` of the commit `oid`.
    fn committed(s: *Scoreboard, oid: Oid, path: []const u8) Error!struct { *Node, *Origin } {
        const n = try s.node(oid);
        const found = (try s.db.treeEntry(s.io, n.tree.?, path)) orelse return error.PathNotFound;
        if (!found.mode.isBlob()) return error.PathNotFound;
        return .{ n, try s.origin(n, path, .{ .mode = found.mode, .oid = found.oid }) };
    }

    /// The buffer as a version of its own, git's `fake_working_tree_commit`:
    /// its parents are the commit it was made from and those being merged.
    /// Its mode is the index's where that has the file, else that of the
    /// first parent that does.
    fn unsaved(s: *Scoreboard, inputs: Inputs, buffer: *const Buffer) Error!struct { *Node, *Origin } {
        const parents = try s.arena.alloc(Oid, 1 + buffer.merging.len);
        parents[0] = inputs.commit;
        @memcpy(parents[1..], buffer.merging);
        const n = try s.arena.create(Node);
        n.* = .{ .oid = null, .tree = null, .parents = parents, .turn = std.math.minInt(i64) };
        s.buffer = .{ .node = n, .given = buffer };
        const mode: object.Mode = found: {
            if (buffer.index) |ix| if (ix.find(inputs.path)) |entry| if (entry.mode.isBlob()) break :found entry.mode;
            for (parents) |parent| {
                const entry = (try s.db.treeEntry(s.io, (try s.node(parent)).tree.?, inputs.path)) orelse continue;
                if (entry.mode.isBlob()) break :found entry.mode;
            }
            break :found .file;
        };
        const blob = hash.Hasher.object(s.db.objectFormat(), "blob", buffer.bytes);
        return .{ n, try s.origin(n, inputs.path, .{ .mode = mode, .oid = blob }) };
    }

    /// Whether the blame goes no further than `n`.
    fn endsAt(s: *const Scoreboard, n: *const Node) bool {
        const newer = s.newer orelse return false;
        return !newer.contains(n.oid orelse return false);
    }

    /// `o`'s lines are its own.
    fn settle(s: *Scoreboard, o: *const Origin, end: struct { boundary: bool = false }) Error!void {
        try s.guilty.ensureUnusedCapacity(s.arena, o.suspects.items.len);
        for (o.suspects.items) |l| s.guilty.appendAssumeCapacity(.{ .final = l.final, .at = l.at, .len = l.len, .origin = o, .ignored = l.ignored, .unblamable = l.unblamable, .boundary = end.boundary });
    }

    fn node(s: *Scoreboard, oid: Oid) Error!*Node {
        if (s.nodes.get(oid.bytes)) |n| return n;
        const found = try s.db.read(s.io, oid);
        defer s.db.allocator().free(found.bytes);
        if (found.type != .commit) return error.NotACommit;
        var parsed = try object.Commit.parse(s.gpa, s.db.objectFormat(), found.bytes);
        defer parsed.deinit();
        const n = try s.arena.create(Node);
        n.* = .{
            .oid = oid,
            .tree = parsed.tree,
            .parents = if (s.children) |*children|
                (if (children.get(oid.bytes)) |list| list.items else &.{})
            else
                try s.arena.dupe(Oid, rev_walk.parentsOf(s.db, oid, parsed.parents)),
            .turn = if (s.children == null) 0 -| parsed.committer.when_secs else parsed.committer.when_secs,
        };
        try s.nodes.put(s.arena, oid.bytes, n);
        return n;
    }

    fn enqueue(s: *Scoreboard, n: *Node) Error!void {
        if (n.queued) return;
        n.queued = true;
        n.arrival = s.arrivals;
        s.arrivals += 1;
        try s.queue.push(s.arena, n);
    }

    /// The origin for `path` in `n`, whose tree has `entry` there, made the
    /// first time it is asked for.
    fn origin(s: *Scoreboard, n: *Node, path: []const u8, entry: odb_mod.TreeEntry) Error!*Origin {
        for (n.origins.items) |o| {
            if (std.mem.eql(u8, o.path, path)) return o;
        }
        const o = try s.arena.create(Origin);
        o.* = .{ .commit = n.oid, .path = try s.arena.dupe(u8, path), .mode = entry.mode, .blob = entry.oid };
        try n.origins.append(s.arena, o);
        return o;
    }

    /// An origin's text: its blob's bytes, or as its driver's `textconv`
    /// writes them (git's `textconv_object`), the origin's until the walk
    /// is done with it.
    fn textFor(s: *Scoreboard, o: *Origin) Error![]const u8 {
        if (o.text) |text| return text;
        const text = try s.read(.{ .path = o.path, .entry = .{ .mode = o.mode, .oid = o.blob } }, .{ .unsaved = o.commit == null });
        o.text = text;
        return text;
    }

    /// The text of a file, the database's allocator's.
    fn read(s: *Scoreboard, place: Place, from: struct { unsaved: bool = false }) Error![]u8 {
        const owner = s.db.allocator();
        const stored: []u8 = if (from.unsaved) try owner.dupe(u8, s.buffer.?.given.bytes) else (try s.db.read(s.io, place.entry.oid)).bytes;
        const converted: ?[]u8 = convert: {
            errdefer owner.free(stored);
            const tc = s.options.textconv orelse break :convert null;
            const a = s.scratch.allocator();
            const drivers = s.options.drivers;
            const driver = try drivers.of(a, s.io, .{ .path = place.path, .mode = place.entry.mode });
            const conversion = (try driver.conversion(drivers.config)) orelse break :convert null;
            const written = try tc.convert(a, s.io, .{ .conversion = conversion, .path = place.path, .blob = if (from.unsaved) null else place.entry.oid, .bytes = stored });
            break :convert try owner.dupe(u8, written);
        };
        if (converted != null) owner.free(stored);
        return converted orelse stored;
    }

    fn dropText(s: *Scoreboard, o: *Origin) void {
        if (o.text) |text| s.db.allocator().free(text);
        o.text = null;
    }

    /// git's end of `pass_blame`: `o`'s lines are settled or passed on, and
    /// its text goes, as does that of a parent's copy that took none.
    fn finished(s: *Scoreboard, o: *Origin, scapegoats: []const ?*Origin) void {
        for (scapegoats) |maybe| {
            const p_origin = maybe orelse continue;
            if (p_origin.suspects.items.len == 0) s.dropText(p_origin);
        }
        s.dropText(o);
        o.suspects.clearAndFree(s.gpa);
    }

    /// git's `pass_blame` for one origin.
    fn pass(s: *Scoreboard, n: *Node, o: *Origin) Error!void {
        // A rename's candidates are not kept for the next pass.
        _ = s.scratch.reset(.{ .retain_with_limit = 1 << 20 });
        const parents = if (s.children == null and s.options.first_parent and n.parents.len > 1) n.parents[0..1] else n.parents;
        const scapegoats = try s.scratch.allocator().alloc(?*Origin, parents.len);
        @memset(scapegoats, null);
        defer s.finished(o, scapegoats);
        const passes: usize = if (s.options.follow_renames) 2 else 1;
        for (0..passes) |round| {
            for (parents, 0..) |parent_oid, i| {
                if (scapegoats[i] != null) continue;
                const parent = try s.node(parent_oid);
                const found = if (round == 0) try s.samePath(parent, o) else try s.renamedFrom(n, parent, o);
                const p_origin = found orelse continue;
                if (p_origin.blob.eql(o.blob)) {
                    // The parent has this very file: everything is its, the
                    // text too, where the same driver converts it.
                    try p_origin.suspects.appendSlice(s.gpa, o.suspects.items);
                    if (p_origin.text == null and (s.options.textconv == null or std.mem.eql(u8, p_origin.path, o.path)))
                        std.mem.swap(?[]u8, &p_origin.text, &o.text);
                    try s.enqueue(parent);
                    return;
                }
                const repeated = for (scapegoats[0..i]) |other| {
                    if (other) |earlier| if (earlier.blob.eql(p_origin.blob)) break true;
                } else false;
                if (!repeated) scapegoats[i] = p_origin;
            }
        }
        for (parents, scapegoats) |parent_oid, maybe| {
            const p_origin = maybe orelse continue;
            try s.passToParent(o, p_origin, false);
            if (p_origin.suspects.items.len != 0) try s.enqueue(try s.node(parent_oid));
            if (o.suspects.items.len == 0) return;
        }
        // An ignored commit's changed lines go to the parent lines they
        // most likely came from.
        if (s.ignored(n.oid)) for (parents, scapegoats) |parent_oid, maybe| {
            const p_origin = maybe orelse continue;
            try s.passToParent(o, p_origin, true);
            if (p_origin.suspects.items.len != 0) try s.enqueue(try s.node(parent_oid));
            if (o.suspects.items.len == 0) return;
        };
        try s.passMoved(n, o, parents, scapegoats);
        // What no parent took is this commit's.
        try s.settle(o, .{});
    }

    /// git's `find_origin`: the file at the same path in the parent, when
    /// it is a file of the same kind there.
    fn samePath(s: *Scoreboard, parent: *Node, o: *const Origin) Error!?*Origin {
        const entry = (try s.db.treeEntry(s.io, parent.tree.?, o.path)) orelse return null;
        if (!sameKind(entry.mode, o.mode)) return null;
        const found = try s.origin(parent, o.path, .{ .mode = entry.mode, .oid = entry.oid });
        return found;
    }

    /// git's `find_rename`: the file this one was renamed from, among the
    /// files the parent has and the commit does not, by git's rename
    /// detection with this path as the only destination.
    fn renamedFrom(s: *Scoreboard, n: *Node, parent: *Node, o: *const Origin) Error!?*Origin {
        // A path the parent has as a file is no destination: that is a
        // change of kind, not an addition.
        if (try s.db.treeEntry(s.io, parent.tree.?, o.path)) |entry| {
            if (!entry.mode.isTree()) return null;
        }
        const a = s.scratch.allocator();
        // The buffer's own tree is the index it stands in. With none, no
        // file is known to be gone.
        var changes = if (n.tree) |tree|
            try diff.tree(s.gpa, s.io, s.db, .{ .old = parent.tree.?, .new = tree }, .{})
        else if (s.buffer.?.given.index) |ix|
            try diff.index(s.gpa, s.io, s.db, .{ .tree = parent.tree.?, .index = ix }, .{})
        else
            return null;
        defer changes.deinit();
        const absent = Oid.zero(s.db.objectFormat());
        const target = try a.create(rename.Pair);
        target.* = .{ .one = try a.create(rename.Spec), .two = try a.create(rename.Spec) };
        target.one.* = .{ .path = o.path, .oid = absent };
        target.two.* = .{ .path = o.path, .mode = o.mode.raw(), .oid = o.blob };
        var queue: std.ArrayList(*rename.Pair) = .empty;
        try queue.append(a, target);
        for (changes.items) |c| {
            if (c.status != .deleted) continue;
            const old = c.old.?;
            const p = try a.create(rename.Pair);
            p.* = .{ .one = try a.create(rename.Spec), .two = try a.create(rename.Spec) };
            p.one.* = .{ .path = try a.dupe(u8, old.path), .mode = old.mode.raw(), .oid = old.oid };
            p.two.* = .{ .path = p.one.path, .oid = absent };
            try queue.append(a, p);
        }
        var contents: std.AutoHashMapUnmanaged(Oid, []const u8) = .empty;
        if (n.oid == null) try contents.put(a, o.blob, s.buffer.?.given.bytes);
        _ = try rename.detect(a, s.io, s.db, &queue, .{ .contents = &contents, .drivers = s.options.drivers });
        if (!target.renamed) return null;
        const found = try s.origin(parent, target.one.path, .{ .mode = .canonical(target.one.mode), .oid = target.one.oid });
        return found;
    }

    fn ignored(s: *const Scoreboard, commit: ?Oid) bool {
        const oid = commit orelse return false;
        for (s.options.ignore) |x| if (x.eql(oid)) return true;
        return false;
    }

    /// git's `pass_blame_to_parent`: every suspect on a line the diff from
    /// the parent's copy leaves alone goes to the parent, at its line there.
    /// With `ignoring`, a suspect inside a change goes to the parent line
    /// `blame_ignore.guess` finds for it, marked `ignored`, and one it finds
    /// none for stays, marked `unblamable`; every change is guessed, in
    /// order, as each takes what it matched out of the parent's lines.
    fn passToParent(s: *Scoreboard, target: *Origin, parent: *Origin, ignoring: bool) Error!void {
        const old = try s.textFor(parent);
        const new = try s.textFor(target);
        var ends: [2][]const u8 = .{ old, new };
        common_tail.trim(&ends[0], &ends[1]);
        const changes = (try s.differ.lines(ends[0], ends[1], .{ .compare = .{ .whitespace = .{ .all = s.options.ignore_all_whitespace } }, .io = s.io })).changes;
        var parent_prints: []blame_ignore.Fingerprint = &.{};
        var target_prints: []const blame_ignore.Fingerprint = &.{};
        var guesses: []const []const blame_ignore.Guess = &.{};
        if (ignoring) {
            const a = s.scratch.allocator();
            parent_prints = try blame_ignore.fingerprints(a, old);
            target_prints = try blame_ignore.fingerprints(a, new);
            const all = try a.alloc([]const blame_ignore.Guess, changes.len);
            for (changes, all) |ch, *g| g.* = try blame_ignore.guess(a, parent_prints, target_prints, .{
                .target_start = ch.new_start,
                .target_end = ch.new_start + ch.new_len,
                .parent_start = ch.old_start,
                .parent_len = ch.old_len,
            });
            guesses = all;
        }
        try sorting.stable(Suspect, s.gpa, target.suspects.items, {}, byAt);
        var kept: std.ArrayList(Suspect) = .empty;
        errdefer kept.deinit(s.gpa);
        // The first change that ends after the run in hand begins.
        var first: usize = 0;
        for (target.suspects.items) |whole| {
            while (first < changes.len and changes[first].new_start + changes[first].new_len <= whole.at) first += 1;
            var rest = whole;
            for (first..changes.len + 1) |c| {
                // Before the change the parent has the lines too.
                const until = if (c < changes.len) changes[c].new_start else std.math.maxInt(u32);
                if (rest.at < until) {
                    const same = rest.take(@min(rest.len, until - rest.at));
                    const there = if (c == 0) same.at else same.at - (changes[c - 1].new_start + changes[c - 1].new_len) + changes[c - 1].old_start + changes[c - 1].old_len;
                    try parent.suspects.append(s.gpa, same.movedTo(there));
                }
                if (rest.len == 0) break;
                const change = changes[c];
                const inside = rest.take(@min(rest.len, change.new_start + change.new_len - rest.at));
                if (inside.len == 0) continue;
                if (ignoring)
                    try s.passGuessed(parent, &kept, inside, guesses[c][inside.at - change.new_start ..][0..inside.len])
                else
                    // The target's own lines.
                    try kept.append(s.gpa, inside);
                if (rest.len == 0) break;
            }
        }
        std.mem.swap(std.ArrayList(Suspect), &target.suspects, &kept);
        kept.deinit(s.gpa);
    }

    /// git's `ignore_blame_entry`: `inside`'s lines to where each was
    /// guessed to be in the parent, or kept, in runs as long as they go.
    fn passGuessed(s: *Scoreboard, parent: *Origin, kept: *std.ArrayList(Suspect), inside: Suspect, guessed: []const blame_ignore.Guess) Allocator.Error!void {
        var rest = inside;
        var i: usize = 0;
        while (i < guessed.len) {
            var end = i + 1;
            while (end < guessed.len) : (end += 1) {
                const before = guessed[end - 1] orelse {
                    if (guessed[end] == null) continue else break;
                };
                if (guessed[end] != before + 1) break;
            }
            var piece = rest.take(@intCast(end - i));
            if (guessed[i]) |at| {
                piece.ignored = true;
                try parent.suspects.append(s.gpa, piece.movedTo(at));
            } else {
                piece.unblamable = true;
                try kept.append(s.gpa, piece);
            }
            i = end;
        }
    }

    /// git's `-M` and `-C` in `pass_blame`: what `o` still has is looked for
    /// elsewhere in each parent's copy of the file, then in its other files.
    fn passMoved(s: *Scoreboard, n: *Node, o: *Origin, parents: []const Oid, scapegoats: []const ?*Origin) Error!void {
        const copies = s.options.copies;
        const moves: Moves = s.options.moves orelse if (copies != null) .{} else return;
        // Runs too short to say anything, not looked for.
        var short: std.ArrayList(Suspect) = .empty;
        try s.setAside(&o.suspects, &short, moves.letters);
        for (parents, scapegoats) |parent, maybe| {
            const p_origin = maybe orelse continue;
            try s.lookIn(o, try s.node(parent), &.{.{ .path = p_origin.path, .entry = .{ .mode = p_origin.mode, .oid = p_origin.blob }, .text = p_origin.text }}, &short, moves.letters);
        }
        if (copies) |wanted| {
            if (wanted.letters < moves.letters) {
                try o.suspects.appendSlice(s.gpa, short.items);
                short.clearRetainingCapacity();
            }
            if (wanted.letters != moves.letters) try s.setAside(&o.suspects, &short, wanted.letters);
            for (parents, scapegoats) |parent_oid, maybe| {
                if (o.suspects.items.len == 0) break;
                const parent = try s.node(parent_oid);
                const same: ?[]const u8 = if (maybe) |p_origin| p_origin.path else null;
                const any = switch (wanted.from) {
                    .changed => false,
                    .any_at_creation => same == null or !std.mem.eql(u8, same.?, o.path),
                    .any => true,
                };
                try s.lookIn(o, parent, try s.placesIn(n, parent, .{ .any = any, .but = same }), &short, wanted.letters);
            }
        }
        try o.suspects.appendSlice(s.gpa, short.items);
    }

    /// git's `filter_small`: the runs of `from` with too few letters go to
    /// `short`, which lasts one `pass`.
    fn setAside(s: *Scoreboard, from: *std.ArrayList(Suspect), short: *std.ArrayList(Suspect), letters: u32) Allocator.Error!void {
        var kept: usize = 0;
        for (from.items) |e| {
            if (s.isEnough(e.final, e.len, letters)) {
                from.items[kept] = e;
                kept += 1;
            } else try short.append(s.scratch.allocator(), e);
        }
        from.shrinkRetainingCapacity(kept);
    }

    /// Whether lines of the file blamed have as many letters as asked. git's
    /// score is one more than the letters, and has to be above what is asked.
    fn isEnough(s: *const Scoreboard, start: u32, len: u32, letters: u32) bool {
        return s.final.?.lettersIn(start, len) >= letters;
    }

    /// The files of `parent` that lines of `n` may have come from, in the
    /// tree's order: those `n` changed or, with `any`, all; never `but`, where
    /// they were looked for as moves.
    fn placesIn(s: *Scoreboard, n: *Node, parent: *Node, which: struct { any: bool, but: ?[]const u8 }) Error![]const Place {
        const a = s.scratch.allocator();
        var changes = if (which.any)
            try diff.tree(s.gpa, s.io, s.db, .{ .old = parent.tree.? }, .{})
        else if (n.tree) |tree|
            try diff.tree(s.gpa, s.io, s.db, .{ .old = parent.tree.?, .new = tree }, .{})
        else if (s.buffer.?.given.index) |ix|
            try diff.index(s.gpa, s.io, s.db, .{ .tree = parent.tree.?, .index = ix }, .{})
        else
            return &.{};
        defer changes.deinit();
        var out: std.ArrayList(Place) = .empty;
        for (changes.items) |change| {
            const old = change.old orelse continue;
            if (!old.mode.isBlob()) continue;
            if (which.but) |path| if (std.mem.eql(u8, old.path, path)) continue;
            try out.append(a, .{ .path = try a.dupe(u8, old.path), .entry = .{ .mode = old.mode, .oid = old.oid } });
        }
        return out.items;
    }

    /// git's `find_move_in_parent` and `find_copy_in_parent`: each of `o`'s
    /// runs is given, where enough of it is found, to the place in `places`
    /// that has the most of it, the last of those that have as much; what is
    /// left before and after is looked for again.
    fn lookIn(s: *Scoreboard, o: *Origin, parent: *Node, places: []const Place, short: *std.ArrayList(Suspect), letters: u32) Error!void {
        if (o.suspects.items.len == 0 or places.len == 0) return;
        const a = s.scratch.allocator();
        var untested: std.ArrayList(Suspect) = .empty;
        try untested.appendSlice(a, o.suspects.items);
        // Every run is in `untested`, `short` or `o` again before an error
        // could lose one: an error ends the blame.
        o.suspects.clearRetainingCapacity();
        while (untested.items.len != 0) {
            const best = try a.alloc(?Found, untested.items.len);
            @memset(best, null);
            for (places, 0..) |place, i| {
                try s.io.checkCancel();
                const fresh: ?[]u8 = if (place.text == null) try s.read(place, .{}) else null;
                defer if (fresh) |bytes| s.db.allocator().free(bytes);
                const text = fresh orelse place.text.?;
                for (untested.items, best) |e, *b| {
                    const found = (try s.findRun(text, e)) orelse continue;
                    if (b.*) |so_far| if (s.lettersOf(e, found) < s.lettersOf(e, so_far)) continue;
                    b.* = found;
                    b.*.?.file = i;
                }
            }
            var again: std.ArrayList(Suspect) = .empty;
            for (untested.items, best) |e, maybe| {
                const found = maybe orelse {
                    try o.suspects.append(s.gpa, e);
                    continue;
                };
                if (s.lettersOf(e, found) < letters) {
                    try o.suspects.append(s.gpa, e);
                    continue;
                }
                var rest = e;
                if (found.start != 0) try again.append(a, rest.take(found.start));
                const place = places[found.file];
                const there = try s.origin(parent, place.path, place.entry);
                try there.suspects.append(s.gpa, rest.take(found.len).movedTo(found.at));
                try s.enqueue(parent);
                if (rest.len != 0) try again.append(a, rest);
            }
            try s.setAside(&again, short, letters);
            untested = again;
        }
    }

    fn lettersOf(s: *const Scoreboard, e: Suspect, found: Found) u32 {
        return s.final.?.lettersIn(e.final + found.start, found.len);
    }

    /// git's `find_copy_in_blob`: the lines of `e` that `text` has too, by a
    /// diff of the two; of several runs the one with the most letters, the
    /// last of those that have as many.
    fn findRun(s: *Scoreboard, text: []const u8, e: Suspect) Error!?Found {
        var ends: [2][]const u8 = .{ text, s.final.?.lines(e.final, e.len) };
        common_tail.trim(&ends[0], &ends[1]);
        const changes = (try s.differ.lines(ends[0], ends[1], .{ .compare = .{ .whitespace = .{ .all = s.options.ignore_all_whitespace } }, .io = s.io })).changes;
        var best: ?Found = null;
        // Where the two agree again after the change before.
        var here: u32 = 0;
        var there: u32 = 0;
        for (0..changes.len + 1) |c| {
            const until = if (c < changes.len) changes[c].new_start else e.len;
            if (here < until) {
                const found: Found = .{ .file = 0, .start = here, .len = until - here, .at = there };
                if (best == null or s.lettersOf(e, found) >= s.lettersOf(e, best.?)) best = found;
            }
            if (c == changes.len) break;
            here = changes[c].new_start + changes[c].new_len;
            there = changes[c].old_start + changes[c].old_len;
        }
        return best;
    }
};

fn byAt(_: void, a: Suspect, b: Suspect) bool {
    return a.at < b.at;
}

/// Whether two modes are files of one kind: both regular files, both
/// symlinks or both gitlinks, which is when git's diff says `M` and not `T`.
fn sameKind(a: object.Mode, b: object.Mode) bool {
    const regular_a = a == .file or a == .exec;
    const regular_b = b == .file or b == .exec;
    if (regular_a or regular_b) return regular_a and regular_b;
    return a == b;
}
