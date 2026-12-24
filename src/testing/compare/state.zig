//! The repository a comparison draws: six paths, and for each what `HEAD`,
//! the other branch, the index and the disk hold there, with the settings
//! they are read by.
//!
//! Each path is drawn from a table rather than edited at random, because
//! what goes wrong needs several of the four to disagree in one place: a
//! file staged as the other branch has it while the disk is `HEAD`'s, a link
//! where the index has a directory. Most paths are the same everywhere, so
//! an operation has something it may do. The first value of every table is
//! the plainest, which is what a failure shrinks toward.
//!
//! Nothing here touches a disk: `twin.zig` makes what this says.

const std = @import("std");
const builtin = @import("builtin");
const shakedown = @import("shakedown");
const testgit = @import("../git.zig");
const object = @import("../../object/object.zig");
const Allocator = std.mem.Allocator;
const Source = shakedown.Source;
const gen = shakedown.gen;

const on_windows = builtin.target.os.tag == .windows;

/// The six paths, each a place where the four sides may disagree.
pub const Place = enum {
    /// A file at the top, renamed to `A` on the other branch when the
    /// settings say so.
    top,
    /// Two files of one directory, which goes when both do.
    first,
    second,
    /// A path that is a file on one side and a directory on another.
    turning,
    /// The one path a sparse checkout leaves out. Something other than a
    /// directory may stand above it.
    away,
    /// Where the submodule is.
    sub,

    pub fn path(p: Place) []const u8 {
        return switch (p) {
            .top => "a",
            .first => "d/b",
            .second => "d/c",
            .turning => "e",
            .away => "o/p",
            .sub => "s",
        };
    }

    /// The letter its files' contents end in, so no two paths ever hold the
    /// same bytes and none is taken for another's rename.
    fn letter(p: Place) u8 {
        return 'a' + @as(u8, @backingInt(p));
    }
};

pub const places = std.enums.values(Place);

/// The longest path of a file drawn: `d/b/f`.
pub const max_file_path = 5;

/// What a tree or the index holds at a path.
pub const Held = enum {
    one,
    two,
    three,
    absent,
    /// `one`'s bytes, executable.
    exec,
    /// A link to nothing.
    link,
    /// A link to the directory beside the working tree, whose files are the
    /// person's own and no git's.
    link_outside,
    /// A directory with one file.
    directory,
    submodule,
    /// The submodule at its next commit.
    submodule_moved,
};

const tree_table = [_]Held{ .one, .two, .three, .absent, .exec, .link, .link_outside, .directory };
const sub_tree_table = [_]Held{ .submodule, .submodule_moved, .absent, .one };

/// What the index holds at a path.
pub const Staged = union(enum) {
    as_head,
    as_target,
    other: Held,
    /// Three stages; the submodule's two sides alone.
    conflict,
    /// `git add -N`.
    intended,
};

/// What stands on the disk at a path.
pub const Disk = enum {
    /// What the index says, as a checkout writes it.
    as_index,
    /// A file of the person's own.
    changed,
    absent,
    as_head,
    as_target,
    exec,
    link,
    link_outside,
    /// A directory with a file of the person's own.
    directory,
    empty_directory,
    /// A file of the person's own where the path's directory goes.
    above_file,
    /// A link to the outside directory where the path's directory goes.
    above_link,
    /// The submodule, whatever the index holds there.
    submodule,
};

const disk_table = [_]Disk{ .as_index, .changed, .absent, .as_head, .as_target, .exec, .link, .link_outside, .directory, .empty_directory };
const away_disk_table = disk_table ++ [_]Disk{ .above_file, .above_link };
const sub_disk_table = [_]Disk{ .as_index, .submodule, .absent, .changed, .directory, .empty_directory };

/// The submodule's working tree, wherever one stands.
pub const Submodule = struct {
    at: At = .not_cloned,
    /// Its git directory is under the repository's `modules`, not in place.
    absorbed: bool = false,
    ignore: Ignore = .unset,

    pub const At = enum {
        /// An empty directory, as a checkout leaves it.
        not_cloned,
        /// At the commit `HEAD` records.
        recorded,
        /// At a commit of its own, which nothing else has.
        moved,
        /// One of its files changed.
        changed,
        /// A file of its own that it does not track.
        untracked,
        /// A change staged in it.
        staged,
        /// Another repository inside it.
        nested,
        /// Files, and no repository.
        files_only,

        /// Whether a repository stands there.
        pub fn populated(at: At) bool {
            return at != .not_cloned and at != .files_only;
        }
    };
    /// `submodule.s.ignore`, as `.gitmodules` says it.
    pub const Ignore = enum { unset, untracked, dirty, all };
};

pub const Settings = struct {
    attributes: Attributes = .none,
    sparse: Sparse = .none,
    index: IndexForm = .plain,
    /// The other branch has `A` where this one has `a`.
    case_rename: bool = false,
    /// `core.ignoreCase`, on a disk that folds case or not.
    ignore_case: bool = false,
    /// `core.fileMode=false`.
    modes_ignored: bool = false,
    /// The exclude file begins with a byte order mark.
    marked_rules: bool = false,
    /// `HEAD` is a symbolic link, as git made it once.
    head_link: bool = false,

    pub const Attributes = enum {
        none,
        /// `text eol=crlf`.
        crlf,
        /// A filter with a clean and a smudge command.
        filter,
    };
    pub const Sparse = enum {
        none,
        cone,
        cone_sparse_index,
        /// `sparse.expectFilesOutsideOfPatterns` with it.
        cone_expecting_files,
    };
    /// `core.splitIndex` and `index.skipHash`, never both: git names the
    /// shared index by the hash it skips, and reads back an empty index.
    pub const IndexForm = enum { plain, split, unhashed };
};

/// One path of a tree, the index or the disk.
pub const Entry = struct {
    path: []const u8,
    mode: object.Mode,
    /// A file's content, a link's target, or a submodule commit's name.
    bytes: []const u8,
};

pub const StagedEntry = struct { entry: Entry, stage: u2 };

/// The submodule's commits: the one recorded and the next.
pub const Commits = struct { recorded: []const u8, next: []const u8 };

/// Something to put on the disk.
pub const Put = union(enum) {
    /// A file or a link.
    entry: Entry,
    /// An empty directory.
    directory: []const u8,
    submodule,
};

pub const Side = enum { base, head, target };

pub const State = struct {
    format: testgit.RefFormat,
    settings: Settings,
    submodule: Submodule,
    /// The other branch grew from this one, which may move forward to it.
    ahead: bool,
    /// Whether the index knows the files' times, or every one is read. It
    /// knows them wherever a path is marked assume-unchanged.
    refreshed: bool,
    drawn: [places.len]At,

    pub const At = struct {
        head: Held,
        target: Held,
        /// Whether the commit both branches grew from has the target's
        /// side, so this branch made the change; the other made it if not.
        base_as_target: bool = false,
        index: Staged = .as_head,
        disk: Disk = .as_index,
        assumed: bool = false,
        ignored: bool = false,
    };

    /// The plainest there is, for a test that says itself what differs.
    pub const plain: State = made: {
        var state: State = .{ .format = .files, .settings = .{}, .submodule = .{}, .ahead = false, .refreshed = true, .drawn = @splat(.{ .head = .one, .target = .one }) };
        state.drawn[@backingInt(Place.sub)] = .{ .head = .absent, .target = .absent };
        break :made state;
    };

    pub fn at(state: *const State, place: Place) *const At {
        return &state.drawn[@backingInt(place)];
    }

    /// One in `n`, and what a failure shrinks toward is no.
    fn rarely(s: *Source, n: u32) bool {
        return gen.weighted(s, &.{ n - 1, 1 }) == 1;
    }

    pub fn draw(s: *Source, formats: []const testgit.RefFormat) State {
        var state: State = .{
            .format = gen.oneOf(s, testgit.RefFormat, formats),
            .settings = drawSettings(s),
            .submodule = .{
                .at = gen.enumValue(s, Submodule.At),
                .absorbed = gen.boolean(s),
                .ignore = if (rarely(s, 3)) gen.enumValue(s, Submodule.Ignore) else .unset,
            },
            .ahead = gen.boolean(s),
            .refreshed = !rarely(s, 3),
            .drawn = undefined,
        };
        if (state.format == .reftable or on_windows) state.settings.head_link = false;
        // git dies on an index that is both split and sparse.
        if (state.settings.sparse == .cone_sparse_index and state.settings.index == .split) state.settings.index = .plain;
        for (&state.drawn, places) |*to, place| to.* = drawAt(s, place);
        // Nearly nothing runs on an index with a conflict, so one is rare
        // and drawn once.
        if (rarely(s, 12)) state.drawn[@intCast(s.below(places.len - 1))].index = .conflict;
        return state;
    }

    fn drawSettings(s: *Source) Settings {
        return .{
            .attributes = if (rarely(s, 3)) gen.enumValue(s, Settings.Attributes) else .none,
            .sparse = if (rarely(s, 4)) gen.enumValue(s, Settings.Sparse) else .none,
            .index = if (rarely(s, 6)) gen.enumValue(s, Settings.IndexForm) else .plain,
            .case_rename = rarely(s, 10),
            .ignore_case = rarely(s, 8),
            .modes_ignored = rarely(s, 8),
            .marked_rules = rarely(s, 8),
            .head_link = rarely(s, 12),
        };
    }

    fn drawAt(s: *Source, place: Place) At {
        const quiet: Held = if (place == .sub) .absent else .one;
        if (gen.weighted(s, &.{ 3, 2 }) == 0) return .{ .head = quiet, .target = quiet };
        const trees: []const Held = if (place == .sub) &sub_tree_table else &tree_table;
        const head = gen.oneOf(s, Held, trees);
        var out: At = .{
            .head = head,
            .target = if (gen.weighted(s, &.{ 2, 3 }) == 0) head else gen.oneOf(s, Held, trees),
            .base_as_target = gen.boolean(s),
            .index = switch (gen.weighted(s, &.{ 6, 2, 2, 1 })) {
                0 => .as_head,
                1 => .as_target,
                2 => .{ .other = gen.oneOf(s, Held, trees) },
                else => if (place == .sub) .as_head else .intended,
            },
            .assumed = rarely(s, 10),
            .ignored = rarely(s, 4),
        };
        out.disk = if (gen.weighted(s, &.{ 6, 5 }) == 0) .as_index else gen.oneOf(s, Disk, switch (place) {
            .sub => &sub_disk_table,
            .away => &away_disk_table,
            else => &disk_table,
        });
        // A path is staged as coming only where a file is.
        if (out.index == .intended) out.disk = .changed;
        return out;
    }

    /// What `side` has at `place`.
    pub fn held(state: *const State, place: Place, side: Side) Held {
        const drawn = state.at(place);
        return switch (side) {
            .head => drawn.head,
            .target => drawn.target,
            .base => if (drawn.base_as_target) drawn.target else drawn.head,
        };
    }

    /// The path of the file or link `side` has at `place`, written into
    /// `buffer`; null where it has none, and for a submodule.
    pub fn filePath(state: *const State, place: Place, side: Side, buffer: *[max_file_path]u8) ?[]const u8 {
        return switch (state.held(place, side)) {
            .absent, .submodule, .submodule_moved => null,
            .directory => {
                const top = place.path();
                @memcpy(buffer[0..top.len], top);
                @memcpy(buffer[top.len..][0..2], "/f");
                return buffer[0 .. top.len + 2];
            },
            else => place.path(),
        };
    }

    /// What the index has at `place`; null for a conflict and for a path
    /// staged as coming.
    pub fn staged(state: *const State, place: Place) ?Held {
        const drawn = state.at(place);
        return switch (drawn.index) {
            .as_head => drawn.head,
            .as_target => drawn.target,
            .other => |other| other,
            .conflict, .intended => null,
        };
    }

    /// Whether the submodule is named anywhere, and so has a `.gitmodules`.
    pub fn usesSubmodule(state: *const State) bool {
        const drawn = state.at(.sub);
        for ([_]Held{ drawn.head, drawn.target, state.staged(.sub) orelse .submodule }) |held_there| {
            if (held_there == .submodule or held_there == .submodule_moved) return true;
        }
        return drawn.disk == .submodule;
    }

    /// Whether something leads to the directory outside.
    pub fn leadsOutside(state: *const State) bool {
        for (&state.drawn) |*drawn| {
            const other = switch (drawn.index) {
                .other => |held_there| held_there,
                else => .absent,
            };
            if (drawn.head == .link_outside or drawn.target == .link_outside or other == .link_outside) return true;
            if (drawn.disk == .link_outside or drawn.disk == .above_link) return true;
        }
        return false;
    }

    /// Whether the rules drawn ignore `path`.
    pub fn ignores(state: *const State, path: []const u8) bool {
        for (places) |place| if (state.at(place).ignored and isUnder(path, place.path())) return true;
        return false;
    }

    /// Whether the sparse checkout, where there is one, leaves `path` out.
    pub fn leavesOut(state: *const State, path: []const u8) bool {
        if (state.settings.sparse == .none) return false;
        return std.mem.findScalar(u8, path, '/') != null and !std.mem.startsWith(u8, path, "d/");
    }

    /// The exclude file.
    pub fn rules(state: *const State, arena: Allocator) ![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        if (state.settings.marked_rules) try out.appendSlice(arena, "\xef\xbb\xbf");
        for (places) |place| if (state.at(place).ignored) try out.print(arena, "/{s}\n", .{place.path()});
        return out.items;
    }

    /// The files both branches, the index and the disk have alike.
    pub fn common(state: *const State, arena: Allocator) ![]const Entry {
        var out: std.ArrayList(Entry) = .empty;
        // The rule files themselves stay as they are.
        const attributes = switch (state.settings.attributes) {
            .none => null,
            .crlf => "* text eol=crlf\n.git* !text !eol\n",
            .filter => "* filter=case\n.git* !filter\n",
        };
        if (attributes) |bytes| try out.append(arena, .{ .path = ".gitattributes", .mode = .file, .bytes = bytes });
        if (state.usesSubmodule()) try out.append(arena, .{
            .path = ".gitmodules",
            .mode = .file,
            .bytes = switch (state.submodule.ignore) {
                .unset => gitmodules,
                .untracked => gitmodules ++ "\tignore = untracked\n",
                .dirty => gitmodules ++ "\tignore = dirty\n",
                .all => gitmodules ++ "\tignore = all\n",
            },
        });
        return out.items;
    }

    /// The tree of `side`'s commit, by path.
    pub fn tree(state: *const State, arena: Allocator, commits: Commits, side: Side) ![]const Entry {
        var out: std.ArrayList(Entry) = .empty;
        try out.appendSlice(arena, try state.common(arena));
        for (places) |place| {
            var entry = try entryOf(arena, place, state.held(place, side), commits) orelse continue;
            if (side == .target and place == .top and state.settings.case_rename) entry.path = try renamed(arena, entry.path);
            try out.append(arena, entry);
        }
        return out.items;
    }

    /// The index's entries. A path staged as coming is not among them.
    pub fn index(state: *const State, arena: Allocator, commits: Commits) ![]const StagedEntry {
        var out: std.ArrayList(StagedEntry) = .empty;
        for (try state.common(arena)) |entry| try out.append(arena, .{ .entry = entry, .stage = 0 });
        for (places) |place| {
            if (state.at(place).index == .conflict) {
                const stages: [3]?Held = if (place == .sub) .{ null, .submodule, .submodule_moved } else .{ .one, .two, .three };
                for (stages, 1..) |stage, n| if (stage) |there| {
                    try out.append(arena, .{ .entry = (try entryOf(arena, place, there, commits)).?, .stage = @intCast(n) });
                };
                continue;
            }
            const there = state.staged(place) orelse continue;
            const entry = try entryOf(arena, place, there, commits) orelse continue;
            try out.append(arena, .{ .entry = entry, .stage = 0 });
        }
        return out.items;
    }

    /// The path of the index's one entry at `place`, or null.
    pub fn indexPath(state: *const State, arena: Allocator, place: Place) !?[]const u8 {
        if (state.at(place).index == .conflict) return null;
        const there = state.staged(place) orelse return place.path();
        if (there == .absent) return null;
        return if (there == .directory) try arena.print("{s}/f", .{place.path()}) else place.path();
    }

    /// What to put on an empty disk, in order.
    pub fn disk(state: *const State, arena: Allocator, commits: Commits) ![]const Put {
        var out: std.ArrayList(Put) = .empty;
        for (try state.common(arena)) |entry| try out.append(arena, .{ .entry = entry });
        for (places) |place| try state.putAt(arena, commits, place, &out);
        return out.items;
    }

    fn putAt(state: *const State, arena: Allocator, commits: Commits, place: Place, out: *std.ArrayList(Put)) !void {
        const drawn = state.at(place);
        const path = place.path();
        const there: ?Held = switch (drawn.disk) {
            .as_index => state.staged(place) orelse @as(Held, if (place == .sub) .submodule else .two),
            .as_head => drawn.head,
            .as_target => drawn.target,
            .exec => .exec,
            .link => .link,
            .link_outside => .link_outside,
            .submodule => .submodule,
            .changed, .absent, .directory, .empty_directory, .above_file, .above_link => null,
        };
        if (there) |kind| {
            if (kind == .submodule or kind == .submodule_moved) return out.append(arena, .submodule);
            var entry = try entryOf(arena, place, kind, commits) orelse return;
            // What a sparse checkout leaves out is not on the disk unless
            // the person put something there.
            if (drawn.disk == .as_index and state.leavesOut(entry.path)) return;
            if (drawn.disk == .as_target and place == .top and state.settings.case_rename) entry.path = try renamed(arena, entry.path);
            return out.append(arena, .{ .entry = try state.smudged(arena, entry) });
        }
        const own: Entry = switch (drawn.disk) {
            .changed => .{ .path = path, .mode = .file, .bytes = try content(arena, "my", place) },
            .directory => .{ .path = try arena.print("{s}/f", .{path}), .mode = .file, .bytes = try content(arena, "in", place) },
            .above_file => .{ .path = "o", .mode = .file, .bytes = try content(arena, "ab", place) },
            .above_link => .{ .path = "o", .mode = if (on_windows) .file else .symlink, .bytes = if (on_windows) try content(arena, "ab", place) else "../outside" },
            .empty_directory => return out.append(arena, .{ .directory = path }),
            else => return,
        };
        try out.append(arena, .{ .entry = try state.smudged(arena, own) });
    }

    /// `entry` as a checkout writes it.
    fn smudged(state: *const State, arena: Allocator, entry: Entry) !Entry {
        if (entry.mode != .file and entry.mode != .exec) return entry;
        var out = entry;
        out.bytes = switch (state.settings.attributes) {
            .none => entry.bytes,
            .crlf => try std.mem.replaceOwned(u8, arena, entry.bytes, "\n", "\r\n"),
            .filter => try std.ascii.allocUpperString(arena, entry.bytes),
        };
        return out;
    }
};

const gitmodules = "[submodule \"s\"]\n\tpath = s\n\turl = ./s\n";

/// `bytes` as they are stored, whatever a checkout made of them: no content
/// drawn has a capital or a carriage return of its own.
pub fn stored(arena: Allocator, bytes: []const u8) ![]const u8 {
    const lower = try std.ascii.allocLowerString(arena, bytes);
    return std.mem.replaceOwned(u8, arena, lower, "\r\n", "\n");
}

/// Whether `path` is `top` or below it.
pub fn isUnder(path: []const u8, top: []const u8) bool {
    if (!std.mem.startsWith(u8, path, top)) return false;
    return path.len == top.len or path[top.len] == '/';
}

/// `path` with its first letter a capital.
fn renamed(arena: Allocator, path: []const u8) ![]const u8 {
    const out = try arena.dupe(u8, path);
    out[0] = std.ascii.toUpper(out[0]);
    return out;
}

/// Every content is as long as every other, so a size alone tells no two
/// apart.
fn content(arena: Allocator, tag: *const [2]u8, place: Place) Allocator.Error![]const u8 {
    return arena.print("{s}{c}\n", .{ tag, place.letter() });
}

/// What `held` is as an entry at `place`; null for nothing.
fn entryOf(arena: Allocator, place: Place, held: Held, commits: Commits) Allocator.Error!?Entry {
    const path = place.path();
    return switch (held) {
        .absent => null,
        .one => .{ .path = path, .mode = .file, .bytes = try content(arena, "v1", place) },
        .two => .{ .path = path, .mode = .file, .bytes = try content(arena, "v2", place) },
        .three => .{ .path = path, .mode = .file, .bytes = try content(arena, "v3", place) },
        .exec => .{ .path = path, .mode = if (on_windows) .file else .exec, .bytes = try content(arena, "v1", place) },
        // Windows makes a link only for a person allowed to.
        .link => if (on_windows) try entryOf(arena, place, .two, commits) else .{ .path = path, .mode = .symlink, .bytes = "nowhere" },
        .link_outside => if (on_windows) try entryOf(arena, place, .three, commits) else .{
            .path = path,
            .mode = .symlink,
            .bytes = if (std.mem.findScalar(u8, path, '/') == null) "../outside" else "../../outside",
        },
        .directory => .{ .path = try arena.print("{s}/f", .{path}), .mode = .file, .bytes = try content(arena, "dt", place) },
        .submodule => .{ .path = path, .mode = .gitlink, .bytes = commits.recorded },
        .submodule_moved => .{ .path = path, .mode = .gitlink, .bytes = commits.next },
    };
}

/// How often each value of a table came up.
const Seen = struct {
    head: std.EnumSet(Held) = .empty,
    disk: std.EnumSet(Disk) = .empty,
    index: std.EnumSet(std.meta.Tag(Staged)) = .empty,
    submodule: std.EnumSet(Submodule.At) = .empty,
    attributes: std.EnumSet(Settings.Attributes) = .empty,
    sparse: std.EnumSet(Settings.Sparse) = .empty,
};

fn seen(all: *Seen, case: *shakedown.Case) anyerror!void {
    const state: State = .draw(case.source, &.{.files});
    const commits: Commits = .{ .recorded = &@as([40]u8, @splat('1')), .next = &@as([40]u8, @splat('2')) };
    for (&state.drawn) |drawn| {
        all.head.insert(drawn.head);
        all.disk.insert(drawn.disk);
        all.index.insert(std.meta.activeTag(drawn.index));
    }
    all.submodule.insert(state.submodule.at);
    all.attributes.insert(state.settings.attributes);
    all.sparse.insert(state.settings.sparse);
    // No path is twice in a tree, nor under another that is a file.
    for (std.enums.values(Side)) |side| {
        const tree = try state.tree(case.gpa, commits, side);
        for (tree, 0..) |a, i| for (tree, 0..) |b, j| {
            if (i != j and isUnder(b.path, a.path)) return error.PathTwice;
        };
    }
    _ = try state.index(case.gpa, commits);
    _ = try state.disk(case.gpa, commits);
}

test "every value of the tables is drawn, and every tree drawn is one git can hold" {
    var all: Seen = .{};
    try shakedown.check(std.testing.allocator, &all, seen, .{ .cases = 3000, .seed = 0xc09a, .fuzz = false });
    try std.testing.expectEqual(std.enums.values(Held).len, all.head.count());
    try std.testing.expectEqual(std.enums.values(Disk).len, all.disk.count());
    try std.testing.expectEqual(std.enums.values(std.meta.Tag(Staged)).len, all.index.count());
    try std.testing.expectEqual(std.enums.values(Submodule.At).len, all.submodule.count());
    try std.testing.expectEqual(std.enums.values(Settings.Attributes).len, all.attributes.count());
    try std.testing.expectEqual(std.enums.values(Settings.Sparse).len, all.sparse.count());
}
