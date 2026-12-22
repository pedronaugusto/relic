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
//! takes is the commit's own. Copies and moves between files, `-M` and
//! `-C`, are off, as they are in git unless asked for.
//!
//! Commits are taken newest first by committer date, as git takes them; a
//! commit that receives suspects after it was taken is taken again, so the
//! answer does not depend on the order. A shallow repository's boundary has
//! no parents here, so the lines that reach it are its own.

const ErrorNamespace = @This();
const Self = @This();

const std = @import("std");
const aegis = @import("aegis");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const hash = @import("../hash/hash.zig");
const object = @import("../object/object.zig");
const odb_mod = @import("../odb/odb.zig");
const diff = @import("diff.zig");
const rename = @import("rename.zig");
const blame_ignore = @import("blame/ignore.zig");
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
pub const Error = diff.Error || diff.TextError || object.ParseError || textconv_mod.Error || driver_mod.Error || attributes.Error || error{
    /// A commit named is not a commit.
    NotACommit,
    /// The path is not a file in the commit blamed.
    PathNotFound,
};

/// Errors from reading the commits to ignore.
pub const IgnoreError = Error || config_mod.PathSettingError || aegis.own.ReadFileError || error{
    /// An ignore-revs file that is not there: "could not open object name
    /// list".
    IgnoreRevsFileMissing,
    /// A line of one that is not a full object name: "invalid object name".
    InvalidIgnoreRev,
};

/// How a blame is taken.
pub const Options = struct {
    /// Follow the file to the path it had before a whole-file rename, as
    /// git does unless told `--no-follow`.
    follow_renames: bool = true,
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

/// A run of lines that come from one commit, at consecutive lines there.
pub const Hunk = struct {
    /// Where the run starts in the file blamed, counting from one, and how
    /// many lines it has.
    final_start: u32,
    count: u32,
    /// The commit the lines come from.
    commit: Oid,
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
};

/// Every line of a file, by where it comes from.
pub const Blame = struct {
    pub const Error = ErrorNamespace.Error;

    gpa: Allocator,
    arena: std.heap.ArenaAllocator.State,
    /// In the order of the file's lines, covering each once.
    hunks: []Hunk,

    pub fn deinit(b: *Blame) void {
        var arena = b.arena.promote(b.gpa);
        arena.deinit();
        b.* = undefined;
    }
};

/// The file identity within the commit being blamed.
pub const Inputs = struct {
    commit: Oid,
    path: []const u8,
};

/// Blame `path` as `commit` has it.
pub fn file(gpa: Allocator, io: Io, db: *odb_mod.Odb, inputs: Inputs, options: Options) Self.Error!Blame {
    const commit = inputs.commit;
    const path = inputs.path;
    var out_arena: std.heap.ArenaAllocator = .init(gpa);
    errdefer out_arena.deinit();
    var work: std.heap.ArenaAllocator = .init(gpa);
    defer work.deinit();

    // One workspace for every diff the walk takes: after the first, a diff
    // allocates only where it needs more room than any before it.
    var s: Scoreboard = .{ .gpa = gpa, .arena = work.allocator(), .io = io, .db = db, .options = options, .differ = .init(gpa), .scratch = .init(gpa) };
    defer s.deinit();
    const start = try s.node(commit);
    const found = (try s.entryAt(start.tree, path)) orelse return error.PathNotFound;
    if (!found.mode.isBlob()) return error.PathNotFound;
    const origin = try s.origin(start, path, found.oid);
    const line_count = try lineCount(try s.textFor(origin));
    try origin.suspects.ensureTotalCapacity(s.gpa, line_count);
    for (0..line_count) |i| origin.suspects.appendAssumeCapacity(.{ .final = @intCast(i), .at = @intCast(i) });
    try s.enqueue(start);

    while (s.queue.pop()) |n| {
        // A step is one commit: its tree and its parents' read from the
        // database, which a cache may answer without a cancellation point.
        try io.checkCancel();
        n.queued = false;
        // Origins the walk adds to this commit while it works go on the
        // list behind these and are taken in turn.
        var i: usize = 0;
        while (i < n.origins.items.len) : (i += 1) {
            const o = n.origins.items[i];
            if (o.suspects.items.len == 0) continue;
            try s.pass(n, o);
        }
    }

    // One hunk per run of lines with one source, in the file's order.
    // Unique: each line of the file is blamed once.
    std.mem.sortUnstable(Guilty, s.guilty.items, {}, Guilty.lessThan);
    const arena = out_arena.allocator();
    var hunks: std.ArrayList(Hunk) = .empty;
    for (s.guilty.items) |g| {
        if (hunks.items.len != 0) {
            const last = &hunks.items[hunks.items.len - 1];
            if (last.commit.eql(g.origin.commit) and std.mem.eql(u8, last.path, g.origin.path) and
                last.final_start + last.count == g.final + 1 and last.orig_start + last.count == g.at + 1 and
                last.ignored == g.ignored and last.unblamable == g.unblamable)
            {
                last.count += 1;
                continue;
            }
        }
        const owned = if (hunks.items.len != 0 and std.mem.eql(u8, hunks.items[hunks.items.len - 1].path, g.origin.path))
            hunks.items[hunks.items.len - 1].path
        else
            try arena.dupe(u8, g.origin.path);
        try hunks.append(arena, .{ .final_start = g.final + 1, .count = 1, .commit = g.origin.commit, .path = owned, .orig_start = g.at + 1, .ignored = g.ignored, .unblamable = g.unblamable });
    }
    // What `Blame` promises: every line blamed once, the hunks running from
    // the first line to the last without a gap or an overlap.
    aegis.assert.invariant(s.guilty.items.len == line_count, "every line of the final file is blamed once");
    var next_line: usize = 1;
    for (hunks.items) |h| {
        aegis.assert.invariant(h.final_start == next_line, "h.final_start == next_line");
        next_line += h.count;
    }
    aegis.assert.invariant(next_line == line_count + 1, "the hunks run to the last line of the final file");
    return .{ .gpa = gpa, .arena = out_arena.state, .hunks = hunks.items };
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
        const path = (try config_mod.pathSetting(arena, io, base, config.context.home, entry.value)) orelse continue;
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
            const commit = try peelToCommit(arena, io, db, oid) orelse continue;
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
fn peelToCommit(arena: Allocator, io: Io, db: *odb_mod.Odb, start: Oid) Error!?Oid {
    var oid = start;
    while (true) {
        const found = db.read(io, oid) catch |err| switch (err) {
            error.ObjectNotFound => return null,
            else => |e| return e,
        };
        defer db.allocator().free(found.bytes);
        switch (found.type) {
            .commit => return oid,
            .tag => {
                const tag = object.Tag.parse(arena, db.objectFormat(), found.bytes) catch return null;
                oid = tag.target;
            },
            else => return null,
        }
    }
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

/// A line under suspicion: where it is in the file blamed, and where it is
/// in the suspect's copy, both from zero; and what an ignored commit did
/// to it on the way.
const Suspect = struct { final: u32, at: u32, ignored: bool = false, unblamable: bool = false };

/// A file in one commit, and the lines it is suspected of.
const Origin = struct {
    commit: Oid,
    path: []const u8,
    blob: Oid,
    /// The walk's `gpa`'s, freed once every line is passed on or settled.
    suspects: std.ArrayList(Suspect) = .empty,
    /// What `textFor` found, the database's allocator's; held while the
    /// walk has the file in hand (`Scoreboard.finished`).
    text: ?[]u8 = null,
};

/// A commit as the walk knows it.
const Node = struct {
    oid: Oid,
    tree: Oid,
    parents: []const Oid,
    time: i64,
    origins: std.ArrayList(*Origin) = .empty,
    queued: bool = false,
};

/// A line settled on its origin.
const Guilty = struct {
    final: u32,
    at: u32,
    origin: *const Origin,
    ignored: bool,
    unblamable: bool,

    fn lessThan(_: void, a: Guilty, b: Guilty) bool {
        return a.final < b.final;
    }
};

fn newerFirst(_: void, a: *Node, b: *Node) std.math.Order {
    return std.math.order(b.time, a.time);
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
    /// The workspace every diff of the walk is taken in.
    differ: parallax.Differ,
    queue: std.PriorityQueue(*Node, void, newerFirst) = .empty,
    guilty: std.ArrayList(Guilty) = .empty,

    fn deinit(s: *Scoreboard) void {
        var it = s.nodes.valueIterator();
        while (it.next()) |n| for (n.*.origins.items) |o| {
            o.suspects.deinit(s.gpa);
            s.dropText(o);
        };
        s.scratch.deinit();
        s.differ.deinit();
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
            .parents = try s.arena.dupe(Oid, rev_walk.parentsOf(s.db, oid, parsed.parents)),
            .time = parsed.committer.when_secs,
        };
        try s.nodes.put(s.arena, oid.bytes, n);
        return n;
    }

    fn enqueue(s: *Scoreboard, n: *Node) Error!void {
        if (n.queued) return;
        n.queued = true;
        try s.queue.push(s.arena, n);
    }

    /// The origin for `path` in `n`, made the first time it is asked for.
    fn origin(s: *Scoreboard, n: *Node, path: []const u8, blob: Oid) Error!*Origin {
        for (n.origins.items) |o| {
            if (std.mem.eql(u8, o.path, path)) return o;
        }
        const o = try s.arena.create(Origin);
        o.* = .{ .commit = n.oid, .path = try s.arena.dupe(u8, path), .blob = blob };
        try n.origins.append(s.arena, o);
        return o;
    }

    /// An origin's text: its blob's bytes, or as its driver's `textconv`
    /// writes them (git's `textconv_object`), the origin's until the walk
    /// is done with it.
    fn textFor(s: *Scoreboard, o: *Origin) Error![]const u8 {
        if (o.text) |text| return text;
        const owner = s.db.allocator();
        const found = try s.db.read(s.io, o.blob);
        const converted: ?[]u8 = convert: {
            errdefer owner.free(found.bytes);
            const tc = s.options.textconv orelse break :convert null;
            const a = s.scratch.allocator();
            const drivers = s.options.drivers;
            const driver = try drivers.of(a, s.io, .{ .path = o.path, .mode = try s.modeAt(o) });
            const conversion = (try driver.conversion(drivers.config)) orelse break :convert null;
            const written = try tc.convert(a, s.io, .{ .conversion = conversion, .path = o.path, .blob = o.blob, .bytes = found.bytes });
            break :convert try owner.dupe(u8, written);
        };
        if (converted != null) owner.free(found.bytes);
        const text = converted orelse found.bytes;
        o.text = text;
        return text;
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

    /// The entry at `path` under `tree`, or `null`.
    fn entryAt(s: *Scoreboard, tree: Oid, path: []const u8) Error!?object.Tree.Entry {
        var at = tree;
        var parts = std.mem.splitScalar(u8, path, '/');
        while (parts.next()) |part| {
            const found = try s.db.read(s.io, at);
            defer s.db.allocator().free(found.bytes);
            if (found.type != .tree) return null;
            const entry = (try object.Tree.parse(s.db.objectFormat(), found.bytes).find(part)) orelse return null;
            if (parts.peek() == null) return entry;
            if (!entry.mode.isTree()) return null;
            at = entry.oid;
        }
        return null;
    }

    /// git's `pass_blame` for one origin.
    fn pass(s: *Scoreboard, n: *Node, o: *Origin) Error!void {
        // A rename's candidates are not kept for the next pass.
        _ = s.scratch.reset(.{ .retain_with_limit = 1 << 20 });
        const scapegoats = try s.scratch.allocator().alloc(?*Origin, n.parents.len);
        @memset(scapegoats, null);
        defer s.finished(o, scapegoats);
        const passes: usize = if (s.options.follow_renames) 2 else 1;
        for (0..passes) |round| {
            for (n.parents, 0..) |parent_oid, i| {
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
        for (n.parents, scapegoats) |parent_oid, maybe| {
            const p_origin = maybe orelse continue;
            try s.passToParent(o, p_origin, false);
            if (p_origin.suspects.items.len != 0) try s.enqueue(try s.node(parent_oid));
            if (o.suspects.items.len == 0) return;
        }
        // An ignored commit's changed lines go to the parent lines they
        // most likely came from.
        if (s.ignored(n.oid)) for (n.parents, scapegoats) |parent_oid, maybe| {
            const p_origin = maybe orelse continue;
            try s.passToParent(o, p_origin, true);
            if (p_origin.suspects.items.len != 0) try s.enqueue(try s.node(parent_oid));
            if (o.suspects.items.len == 0) return;
        };
        // What no parent took is this commit's.
        for (o.suspects.items) |l| try s.guilty.append(s.arena, .{ .final = l.final, .at = l.at, .origin = o, .ignored = l.ignored, .unblamable = l.unblamable });
    }

    /// git's `find_origin`: the file at the same path in the parent, when
    /// it is a file of the same kind there.
    fn samePath(s: *Scoreboard, parent: *Node, o: *const Origin) Error!?*Origin {
        const entry = (try s.entryAt(parent.tree, o.path)) orelse return null;
        if (!sameKind(entry.mode, try s.modeAt(o))) return null;
        const found = try s.origin(parent, o.path, entry.oid);
        return found;
    }

    fn modeAt(s: *Scoreboard, o: *const Origin) Error!object.Mode {
        const n = s.nodes.get(o.commit.bytes).?;
        return (try s.entryAt(n.tree, o.path)).?.mode;
    }

    /// git's `find_rename`: the file this one was renamed from, among the
    /// files the parent has and the commit does not, by git's rename
    /// detection with this path as the only destination.
    fn renamedFrom(s: *Scoreboard, n: *Node, parent: *Node, o: *const Origin) Error!?*Origin {
        // A path the parent has as a file is no destination: that is a
        // change of kind, not an addition.
        if (try s.entryAt(parent.tree, o.path)) |entry| {
            if (!entry.mode.isTree()) return null;
        }
        const a = s.scratch.allocator();
        var changes = try diff.tree(s.gpa, s.io, s.db, .{ .old = parent.tree, .new = n.tree }, .{});
        defer changes.deinit();
        var queue: std.ArrayList(*rename.Pair) = .empty;
        var target: ?*rename.Pair = null;
        for (changes.items) |c| {
            const is_source = c.status == .deleted;
            const is_target = c.status == .added and std.mem.eql(u8, c.new.?.path, o.path);
            if (!is_source and !is_target) continue;
            const one = try a.create(rename.Spec);
            const two = try a.create(rename.Spec);
            if (is_source) {
                one.* = .{ .path = try a.dupe(u8, c.old.?.path), .mode = c.old.?.mode.raw(), .oid = c.old.?.oid };
                two.* = .{ .path = one.path, .oid = Oid.zero(s.db.objectFormat()) };
            } else {
                two.* = .{ .path = o.path, .mode = c.new.?.mode.raw(), .oid = c.new.?.oid };
                one.* = .{ .path = o.path, .oid = Oid.zero(s.db.objectFormat()) };
            }
            const p = try a.create(rename.Pair);
            p.* = .{ .one = one, .two = two };
            try queue.append(a, p);
            if (is_target) target = p;
        }
        const wanted = target orelse return null;
        _ = try rename.detect(a, s.io, s.db, &queue, .{ .drivers = s.options.drivers });
        if (!wanted.renamed) return null;
        const found = try s.origin(parent, wanted.one.path, wanted.one.oid);
        return found;
    }

    fn ignored(s: *const Scoreboard, oid: Oid) bool {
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
        const changes = (try s.differ.lines(old, new, .{ .io = s.io })).changes;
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
        var kept: usize = 0;
        var c: usize = 0;
        var offset: i64 = 0;
        for (target.suspects.items) |l| {
            while (c < changes.len and changes[c].new_start + changes[c].new_len <= l.at) : (c += 1) {
                offset = @as(i64, changes[c].old_start + changes[c].old_len) - @as(i64, changes[c].new_start + changes[c].new_len);
            }
            if (c < changes.len and changes[c].new_start <= l.at) {
                if (ignoring) {
                    if (guesses[c][l.at - changes[c].new_start]) |at| {
                        try parent.suspects.append(s.gpa, .{ .final = l.final, .at = at, .ignored = true, .unblamable = l.unblamable });
                        continue;
                    }
                    var stays = l;
                    stays.unblamable = true;
                    target.suspects.items[kept] = stays;
                    kept += 1;
                    continue;
                }
                // Inside a change: the target's own line.
                target.suspects.items[kept] = l;
                kept += 1;
                continue;
            }
            try parent.suspects.append(s.gpa, .{ .final = l.final, .at = @intCast(@as(i64, l.at) + offset), .ignored = l.ignored, .unblamable = l.unblamable });
        }
        target.suspects.shrinkRetainingCapacity(kept);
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
