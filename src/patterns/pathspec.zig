//! Pathspecs, as git's commands take them: which paths a `grep`, a `clean`
//! or an `add` is about.
//!
//! A pathspec is a path prefix (`src` takes `src/main.zig`) or a glob
//! matched against the whole path with git's wildmatch, a `*` crossing `/`
//! unless `:(glob)` asks otherwise. Magic is git's, long and short:
//! `:(top)`/`:/`, `:(exclude)`/`:!`/`:^`, `:(icase)`, `:(literal)`,
//! `:(glob)`, `:(attr:...)`. Paths are from the top of the working tree:
//! there is no current directory to be relative to, and an absolute path is
//! refused, as git refuses one outside the repository.
//!
//! An `attr:` item names a path by its attributes, which a `Reader` answers
//! for: `Repository.parsePathspec` gives a pathspec its repository's. A
//! pathspec without such an item asks nobody and reads nothing.

const ErrorNamespace = @This();
const Self = @This();

const std = @import("std");
const shakedown = @import("shakedown");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const attributes = @import("attributes.zig");
const fs = @import("../fs/fs.zig");
const glob_mod = @import("../text.zig").glob;
const decimal = @import("../text.zig").decimal;
const byte_order = @import("../text.zig").order;
const top_path = @import("top_path.zig");

/// Errors from reading a pathspec.
pub const Error = error{
    /// Magic git does not know, short or long, a long form without its `)`,
    /// or a `prefix:` that is not a number.
    InvalidPathspecMagic,
    /// `""`, which git refuses ("empty string is not a valid pathspec").
    EmptyPathspec,
    /// An `attr:` git refuses: an empty one, a second one in the same item,
    /// a name no attribute may have, or a value with a character other than
    /// letters, digits, `,`, `-` and `_`.
    InvalidPathspecAttribute,
    /// `literal` and `glob` together, which git refuses.
    IncompatiblePathspecMagic,
    /// A `..` that climbs above the top of the working tree, or an absolute
    /// path: git's "is outside repository". The working tree's own place is
    /// not known here, so an absolute path inside it is refused too, where
    /// git takes it.
    PathspecOutsideRepository,
} || Allocator.Error;

/// Errors from asking whether a pathspec names a path. Only one with an
/// `attr:` item has any.
pub const MatchError = error{
    /// The pathspec has an `attr:` item and no `Reader`: it was parsed with
    /// `parse` and not with `Repository.parsePathspec`.
    PathspecWithoutAttributes,
    /// `attr:builtin_objectmode` was asked of a file the working tree does
    /// not have: git's "unable to stat". Only a path the item's pattern
    /// names is asked, where git may ask first and then fail on a missing
    /// file the pattern does not name.
    PathspecFileMissing,
} || attributes.Error || fs.StatError;

/// What an `attr:` item asks of one attribute: `name`, `-name`, `!name` or
/// `name=value`.
pub const Want = struct {
    name: []const u8,
    state: attributes.State,

    /// The attribute git answers itself with a path's mode, in octal, where
    /// no file says anything of it.
    const object_mode = "builtin_objectmode";

    /// Whether `wants` ask for the mode of a path `applied` are the
    /// attributes of.
    pub fn askMode(wants: []const Want, applied: attributes.Attributes) bool {
        for (wants) |want| {
            if (std.mem.eql(u8, want.name, object_mode) and applied.get(object_mode) == null) return true;
        }
        return false;
    }

    /// Whether every one of `wants` holds of a path whose attributes are
    /// `applied` and whose mode is `mode`, `null` where it has none or
    /// `askMode` did not ask: git's `match_pathspec_attrs`.
    pub fn allHold(wants: []const Want, applied: attributes.Attributes, mode: ?[]const u8) bool {
        for (wants) |want| {
            const found = applied.get(want.name) orelse found: {
                if (mode) |m| if (std.mem.eql(u8, want.name, object_mode)) break :found attributes.State{ .value = m };
                break :found .unspecified;
            };
            const holds = switch (want.state) {
                .set => found == .set,
                .unset => found == .unset,
                .unspecified => found == .unspecified,
                .value => |v| found == .value and std.mem.eql(u8, v, found.value),
            };
            if (!holds) return false;
        }
        return true;
    }
};

/// Who knows the attributes of a path, for the `attr:` items of a pathspec.
pub const Reader = struct {
    context: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        /// Whether every one of `wants` holds of `path`, which ends in a `/`
        /// where it is asked about as a directory. Threads that share the
        /// pathspec call it at the same time.
        holds: *const fn (context: *anyopaque, io: Io, path: []const u8, wants: []const Want) MatchError!bool,
        /// Give back what `context` holds, where the pathspec owns it.
        deinit: ?*const fn (context: *anyopaque) void = null,
    };
};

const Item = struct {
    /// As it was given; empty for the one `parse` adds where each excludes.
    given: []const u8,
    match: []const u8,
    nowildcard_len: usize,
    exclude: bool,
    icase: bool,
    glob: bool,
    literal: bool,
    /// `:(top)` or `:/`.
    top: bool,
    onestar: bool,
    /// What follows the literal prefix, compiled, when it holds a wildcard
    /// a plain comparison cannot answer.
    matcher: ?glob_mod.Glob,
    /// What its `attr:` asks for; `null` where it has none.
    wants: ?[]const Want,
};

/// A parsed pathspec.
pub const Pathspec = struct {
    pub const Error = ErrorNamespace.Error;

    arena: std.heap.ArenaAllocator,
    items: []const Item,
    has_exclude: bool,
    /// Who answers for the `attr:` items. It goes with the pathspec.
    reader: ?Reader = null,

    pub fn deinit(p: *Pathspec) void {
        if (p.reader) |reader| if (reader.vtable.deinit) |f| f(reader.context);
        p.arena.deinit();
        p.* = undefined;
    }

    /// Whether an item asks for attributes, so that the pathspec needs a
    /// `Reader`.
    pub fn asksAttributes(p: *const Pathspec) bool {
        for (p.items) |item| if (item.wants) |wants| if (wants.len != 0) return true;
        return false;
    }

    /// Whether `path` is one the pathspec names, a path under a named
    /// directory included. An empty pathspec names every path.
    pub fn matches(p: *const Pathspec, io: Io, path: []const u8) MatchError!bool {
        return p.matchesEntry(io, path, false);
    }

    /// `matches` for an entry of a tree or an index that is no subtree: a
    /// gitlink is named as a directory is, as git's `match_entry` and
    /// `ie_match` name it.
    pub fn matchesEntry(p: *const Pathspec, io: Io, path: []const u8, gitlink: bool) MatchError!bool {
        if (p.items.len == 0) return true;
        for (p.items) |item| {
            if (!item.exclude and matchItem(item, path, gitlink) and try p.attributesHold(io, item, path)) break;
        } else return false;
        if (!p.has_exclude) return true;
        for (p.items) |item| {
            if (item.exclude and matchItem(item, path, gitlink) and try p.attributesHold(io, item, path)) return false;
        }
        return true;
    }

    /// Whether the pathspec names the directory of a tree at `path`, which
    /// `dir/` also names, and so what is under it. No attribute is asked: an
    /// `attr:` item speaks of the files, which are asked one by one, so a
    /// walk of a tree enters a directory such an item names, and none of
    /// them takes one away, as git's `do_match` has it.
    pub fn matchesDir(p: *const Pathspec, path: []const u8) bool {
        if (p.items.len == 0) return true;
        for (p.items) |item| {
            if (!item.exclude and matchItem(item, path, true)) break;
        } else return false;
        if (!p.has_exclude) return true;
        for (p.items) |item| {
            if (item.exclude and item.wants == null and matchItem(item, path, true)) return false;
        }
        return true;
    }

    /// How `path` is named, the strongest of the items that name it, or
    /// `none` when an exclusion takes it back: git's
    /// `match_pathspec_with_flags`. An empty pathspec names every path
    /// `recursively`.
    pub fn how(p: *const Pathspec, io: Io, path: []const u8, flags: Flags) MatchError!How {
        return p.howEach(io, path, flags, null);
    }

    /// `how`, and in `seen`, one per item in `parse`'s order, the strongest
    /// way each item has named a path so far: git's `seen` of
    /// `match_pathspec`, kept for a path an exclusion then takes back too,
    /// as git keeps it. An exclusion is `fnmatch` once another item names a
    /// path, whether or not it takes anything back: git reports none as
    /// matching no file.
    pub fn howSeen(p: *const Pathspec, io: Io, path: []const u8, flags: Flags, seen: []How) MatchError!How {
        return p.howEach(io, path, flags, seen);
    }

    fn howEach(p: *const Pathspec, io: Io, path: []const u8, flags: Flags, seen: ?[]How) MatchError!How {
        if (p.items.len == 0) return .recursively;
        var best: How = .none;
        for (p.items, 0..) |item, i| {
            if (item.exclude) continue;
            const h = howItem(item, path, flags, false);
            if (h == .none or !try p.attributesHold(io, item, path)) continue;
            if (@backingInt(h) > @backingInt(best)) best = h;
            if (seen) |s| if (@backingInt(h) > @backingInt(s[i])) {
                s[i] = h;
            };
        }
        if (best == .none or !p.has_exclude) return best;
        if (seen) |s| for (p.items, s) |item, *of_item| {
            if (item.exclude) of_item.* = .fnmatch;
        };
        for (p.items) |item| {
            if (!item.exclude or howItem(item, path, flags, true) == .none) continue;
            if (try p.attributesHold(io, item, path)) return .none;
        }
        return best;
    }

    /// Whether a walk that looks for untracked files goes into `dir`, which
    /// ends in a `/` and holds none that is tracked. An `attr:` item is
    /// asked of the directory itself, as git's `treat_directory` asks it, so
    /// one without the attribute hides what is in it.
    pub fn entersUntracked(p: *const Pathspec, io: Io, dir: []const u8) MatchError!bool {
        if (!p.asksAttributes()) return true;
        return try p.how(io, dir, .{ .leading = true }) != .none;
    }

    /// Whether `path`, which the item's pattern names, has the attributes
    /// its `attr:` asks for.
    fn attributesHold(p: *const Pathspec, io: Io, item: Item, path: []const u8) MatchError!bool {
        const wants = item.wants orelse return true;
        if (wants.len == 0) return true;
        const reader = p.reader orelse return error.PathspecWithoutAttributes;
        return reader.vtable.holds(reader.context, io, path, wants);
    }

    /// Whether no item's literal part agrees with `path` as far as both
    /// go: a walk passes such a path by without looking at it. git's
    /// `simplify_away`.
    pub fn simplifyAway(p: *const Pathspec, path: []const u8) bool {
        if (p.items.len == 0) return false;
        for (p.items) |item| {
            const n = @min(item.nowildcard_len, path.len);
            if (eqlIcase(item.match[0..n], path[0..n], item.icase)) return false;
        }
        return true;
    }

    /// Whether an item holds a wildcard: git's `has_wildcard`.
    pub fn hasWildcard(p: *const Pathspec) bool {
        for (p.items) |item| {
            if (item.nowildcard_len < item.match.len) return true;
        }
        return false;
    }

    /// Whether every item is a plain path, with no wildcard and no magic:
    /// git's `!has_wildcard && !magic`.
    pub fn isExact(p: *const Pathspec) bool {
        for (p.items) |item| {
            if (item.nowildcard_len < item.match.len or item.exclude or item.icase or item.glob or item.literal or item.top or item.wants != null) return false;
        }
        return true;
    }

    /// Whether a tree diff limited to `max_depth` levels enters the
    /// directory `dir`: git's `check_recursion_depth`. The levels are
    /// counted below the top, or below the last item `dir` lies in; a
    /// directory on the way to an item is always entered.
    pub fn entersAt(p: *const Pathspec, dir: []const u8, max_depth: u32) bool {
        if (p.items.len == 0) return entersTop(dir, max_depth);
        var i = p.items.len;
        while (i > 0) {
            i -= 1;
            const m = p.items[i].match;
            if (dir.len >= m.len) {
                if (!isDirPrefix(dir, m)) continue;
                return withinDepth(dir[m.len..], 1, max_depth);
            }
            if (isDirPrefix(m, dir)) return true;
        }
        return false;
    }

    /// Whether a path under `dir` could be named: a directory a walk must
    /// enter.
    pub fn couldMatchUnder(p: *const Pathspec, dir: []const u8) bool {
        if (p.items.len == 0) return true;
        for (p.items) |item| {
            if (item.exclude) continue;
            const m = item.match;
            if (m.len == 0) return true;
            // the directory is under the item's literal part, or the item
            // reaches into the directory
            const lit = m[0..item.nowildcard_len];
            const shared = @min(lit.len, dir.len);
            if (!eqlIcase(dir[0..shared], lit[0..shared], item.icase)) continue;
            if (item.nowildcard_len < m.len) return true;
            if (lit.len > dir.len) {
                if (lit[dir.len] == '/') return true;
            } else if (lit[lit.len - 1] == '/' or dir.len == lit.len or dir[lit.len] == '/') return true;
        }
        return false;
    }
};

/// `Pathspec.entersAt` with no pathspec: the levels counted from the top.
pub fn entersTop(dir: []const u8, max_depth: u32) bool {
    return withinDepth(dir, 1, max_depth);
}

/// git's `within_depth`: whether `name` holds few enough slashes that,
/// counted from `depth`, it stays at or above `max_depth`.
fn withinDepth(name: []const u8, depth: u32, max_depth: u32) bool {
    var d = depth;
    for (name) |c| {
        if (c != '/') continue;
        d += 1;
        if (d > max_depth) return false;
    }
    return d <= max_depth;
}

/// git's `is_dir_prefix`: `dir` is `path` or one of its leading
/// directories.
fn isDirPrefix(path: []const u8, dir: []const u8) bool {
    return std.mem.startsWith(u8, path, dir) and (path.len == dir.len or path[dir.len] == '/');
}

/// How a path was named, git's `MATCHED_*` in its order: a caller that
/// keeps the strongest compares them.
pub const How = enum(u3) {
    none = 0,
    /// A prefix of the path was named: `src` for `src/main.zig`.
    recursively = 1,
    /// The path is a directory the pathspec reaches below: `src/` for
    /// `src/main.zig`. Asked only with `Flags.leading`.
    leading = 2,
    /// A glob matched.
    fnmatch = 3,
    /// The path itself was named.
    exactly = 4,
};

/// What `how` is asked about.
pub const Flags = struct {
    /// The path is a directory, which `dir/` names too.
    directory: bool = false,
    /// Report a directory a pathspec reaches below as `leading`, which is
    /// how a walk decides to enter it.
    leading: bool = false,
};

fn howItem(item: Item, name: []const u8, flags: Flags, exclude: bool) How {
    const m = item.match;
    if (m.len == 0) return .recursively;
    if (m.len <= name.len and eqlIcase(m, name[0..m.len], item.icase)) {
        if (m.len == name.len) return .exactly;
        if (m[m.len - 1] == '/' or name[m.len] == '/') return .recursively;
    } else if (flags.directory and m[m.len - 1] == '/' and name.len == m.len - 1 and eqlIcase(name, m[0..name.len], item.icase)) {
        return .exactly;
    }
    if (item.nowildcard_len < m.len and fnmatchItem(item, name)) return .fnmatch;
    if (flags.leading and !exclude and name.len > 0) {
        const offset: usize = if (name[name.len - 1] == '/') 1 else 0;
        if (name.len < m.len and m[name.len - offset] == '/' and eqlIcase(m[0..name.len], name, item.icase)) return .leading;
        // the name must agree with everything before the first wildcard,
        // which a name shorter than that cannot
        const nw = item.nowildcard_len;
        if (nw < m.len and (name.len < nw or !eqlIcase(m[0..nw], name[0..nw], item.icase))) return .none;
        if (item.nowildcard_len == m.len) return .none;
        return .leading;
    }
    return .none;
}

fn fnmatchItem(item: Item, name: []const u8) bool {
    const m = item.match;
    const prefix = item.nowildcard_len;
    if (name.len < prefix or !eqlIcase(m[0..prefix], name[0..prefix], item.icase)) return false;
    const pat = m[prefix..];
    const str = name[prefix..];
    if (item.onestar) {
        const tail = pat[1..];
        return str.len >= tail.len and eqlIcase(tail, str[str.len - tail.len ..], item.icase);
    }
    return item.matcher.?.matches(str);
}

fn eqlIcase(a: []const u8, b: []const u8, icase: bool) bool {
    if (icase) return std.ascii.eqlIgnoreCase(a, b);
    return std.mem.eql(u8, a, b);
}

fn matchItem(item: Item, name: []const u8, is_dir: bool) bool {
    const m = item.match;
    if (m.len == 0) return true;
    if (m.len <= name.len and eqlIcase(m, name[0..m.len], item.icase)) {
        if (m.len == name.len) return true;
        if (m[m.len - 1] == '/' or name[m.len] == '/') return true;
    } else if (is_dir and m[m.len - 1] == '/' and name.len == m.len - 1 and eqlIcase(name, m[0..name.len], item.icase)) {
        return true;
    }
    return item.nowildcard_len < m.len and fnmatchItem(item, name);
}

/// Read `specs`, each as git reads a pathspec argument at the top of the
/// working tree. The caller's until `deinit`.
pub fn parse(gpa: Allocator, specs: []const []const u8) Self.Error!Pathspec {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();
    var items: std.ArrayList(Item) = .empty;
    var has_exclude = false;
    var all_exclude = specs.len > 0;
    for (specs) |spec| {
        var exclude = false;
        var icase = false;
        var glob = false;
        var literal = false;
        var top = false;
        var wants: ?[]const Want = null;
        var bare_attr = false;
        if (spec.len == 0) return error.EmptyPathspec;
        var rest = spec;
        if (rest.len > 0 and rest[0] == ':') {
            if (rest.len > 1 and rest[1] == '(') {
                var at: usize = 2;
                while (at < rest.len and rest[at] != ')') {
                    const w = magicWord(rest[at..]);
                    at += w.len;
                    if (at < rest.len and rest[at] == ',') at += 1;
                    if (w.len == 0) continue;
                    if (std.mem.eql(u8, w, "top")) {
                        top = true;
                    } else if (std.mem.eql(u8, w, "exclude")) {
                        exclude = true;
                    } else if (std.mem.eql(u8, w, "icase")) {
                        icase = true;
                    } else if (std.mem.eql(u8, w, "glob")) {
                        glob = true;
                    } else if (std.mem.eql(u8, w, "literal")) {
                        literal = true;
                    } else if (std.mem.eql(u8, w, "attr")) {
                        // A word of git's own table, which asks for nothing
                        // and is not counted with an `attr:`.
                        bare_attr = true;
                    } else if (std.mem.startsWith(u8, w, "attr:")) {
                        if (wants != null) return error.InvalidPathspecAttribute;
                        wants = try parseWants(a, w["attr:".len..]);
                    } else if (std.mem.startsWith(u8, w, "prefix:")) {
                        // A number `strtol` reads to the end of the word.
                        if (decimal.strtol(w["prefix:".len..], 10, 64).end != w.len - "prefix:".len) return error.InvalidPathspecMagic;
                    } else return error.InvalidPathspecMagic;
                }
                if (at == rest.len) return error.InvalidPathspecMagic;
                rest = rest[at + 1 ..];
            } else {
                var i: usize = 1;
                // git's `parse_short_magic`: `/` and `!` (or `^`) are the
                // mnemonics; another character of its magic class is magic
                // git has no mnemonic for, which it refuses; anything else
                // ends the magic.
                while (i < rest.len and rest[i] != ':') : (i += 1) {
                    switch (rest[i]) {
                        '/' => top = true,
                        '!', '^' => exclude = true,
                        '"', '#', '%', '&', '\'', ',', '-', ';', '<', '=', '>', '@', '_', '`', '~' => return error.InvalidPathspecMagic,
                        else => break,
                    }
                }
                if (i < rest.len and rest[i] == ':') i += 1;
                rest = rest[i..];
            }
        }
        if (literal and glob) return error.IncompatiblePathspecMagic;
        if (exclude) has_exclude = true else all_exclude = false;
        // What follows `:(top)` git takes as written: `:/.`, `:(top)../a` and
        // `:(top)/a` name nothing, for no path in a tree is spelled so.
        const match = if (top) try a.dupe(u8, rest) else try top_path.normalize(a, rest);
        const nowildcard_len = if (literal) match.len else glob_mod.literalPrefix(match);
        var onestar = false;
        if (!glob and nowildcard_len < match.len and match[nowildcard_len] == '*') {
            const tail = match[nowildcard_len + 1 ..];
            onestar = glob_mod.literalPrefix(tail) == tail.len;
        }
        // git's `git_fnmatch` matches what follows the literal prefix as a
        // pattern of its own, so a `**` right after a prefix that ends
        // inside a component starts that pattern and spans components.
        const matcher: ?glob_mod.Glob = if (nowildcard_len < match.len and !onestar)
            try .compile(a, match[nowildcard_len..], .{ .pathname = glob, .case_fold = icase })
        else
            null;
        try items.append(a, .{ .given = try a.dupe(u8, spec), .match = match, .nowildcard_len = nowildcard_len, .exclude = exclude, .icase = icase, .glob = glob, .literal = literal, .top = top, .onestar = onestar, .matcher = matcher, .wants = wants orelse if (bare_attr) &.{} else null });
    }
    // only exclusions: everything else is named, as git adds `:/`
    if (all_exclude) try items.append(a, .{ .given = "", .match = "", .nowildcard_len = 0, .exclude = false, .icase = false, .glob = false, .literal = false, .top = false, .onestar = false, .matcher = null, .wants = null });
    return .{ .arena = arena, .items = items.items, .has_exclude = has_exclude };
}

/// The word of a long magic `text` starts with: up to a `,` or a `)` that no
/// `\` escapes, git's `strcspn_escaped`.
fn magicWord(text: []const u8) []const u8 {
    var i: usize = 0;
    while (i < text.len) : (i += 1) switch (text[i]) {
        '\\' => if (i + 1 < text.len) {
            i += 1;
        },
        ',', ')' => break,
        else => {},
    };
    return text[0..i];
}

/// What the body of an `attr:` asks for, its words parted by spaces: git's
/// `parse_pathspec_attr_match`.
fn parseWants(a: Allocator, body: []const u8) Self.Error![]const Want {
    if (body.len == 0) return error.InvalidPathspecAttribute;
    var wants: std.ArrayList(Want) = .empty;
    var words = std.mem.tokenizeScalar(u8, body, ' ');
    while (words.next()) |word| {
        const want: Want = switch (word[0]) {
            '!' => .{ .name = word[1..], .state = .unspecified },
            '-' => .{ .name = word[1..], .state = .unset },
            else => if (std.mem.cutScalar(u8, word, '=')) |parts|
                .{ .name = parts[0], .state = .{ .value = try wantedValue(a, parts[1]) } }
            else
                .{ .name = word, .state = .set },
        };
        if (!attributes.nameValid(want.name)) return error.InvalidPathspecAttribute;
        try wants.append(a, .{ .name = try a.dupe(u8, want.name), .state = want.state });
    }
    return wants.items;
}

/// The value of a `name=value`, its escapes undone: git's
/// `attr_value_unescape`, which takes few characters.
fn wantedValue(a: Allocator, text: []const u8) Self.Error![]const u8 {
    var value: std.ArrayList(u8) = try .initCapacity(a, text.len);
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        if (text[i] == '\\') i += 1;
        if (i == text.len) return error.InvalidPathspecAttribute;
        switch (text[i]) {
            'a'...'z', 'A'...'Z', '0'...'9', ',', '-', '_' => |c| value.appendAssumeCapacity(c),
            else => return error.InvalidPathspecAttribute,
        }
    }
    return value.items;
}

test "pathspecs name prefixes, globs and exclusions as git's do" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var p = try parse(gpa, &.{ "src", "*.md", ":!src/gen", ":(icase)DOCS/" });
    defer p.deinit();
    try std.testing.expect(try p.matches(io, "src/main.zig"));
    try std.testing.expect(try p.matches(io, "src"));
    try std.testing.expect(!try p.matches(io, "srcs/x"));
    try std.testing.expect(try p.matches(io, "a/b/README.md"));
    try std.testing.expect(!try p.matches(io, "src/gen/out.zig"));
    try std.testing.expect(try p.matches(io, "docs/x"));
    var only = try parse(gpa, &.{":(exclude)*.o"});
    defer only.deinit();
    try std.testing.expect(try only.matches(io, "a.c"));
    try std.testing.expect(!try only.matches(io, "a.o"));
    var g = try parse(gpa, &.{":(glob)*.c"});
    defer g.deinit();
    try std.testing.expect(!try g.matches(io, "dir/a.c"));
    try std.testing.expect(try g.matches(io, "a.c"));
}

test "shared pathspec magic and exclusions" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var magic = try parse(gpa, &.{ ":(icase)SRC/**", ":(exclude)src/private/**" });
    defer magic.deinit();
    try std.testing.expect(try magic.matches(io, "src/public/main.zig"));
    try std.testing.expect(!try magic.matches(io, "src/private/main.zig"));
    try std.testing.expect(magic.couldMatchUnder("src/public"));
    try std.testing.expect(!magic.couldMatchUnder("lib"));
    var literal = try parse(gpa, &.{":(literal)a*b"});
    defer literal.deinit();
    try std.testing.expect(try literal.matches(io, "a*b"));
    try std.testing.expect(!try literal.matches(io, "axb"));
}

test "fuzz: any pathspec parses or is refused by name, and any path is asked of it" {
    try shakedown.check(std.testing.allocator, {}, struct {
        fn one(_: void, case: *shakedown.Case) anyerror!void {
            var spec_buf: [128]u8 = undefined;
            var path_buf: [128]u8 = undefined;
            const spec_text = spec_buf[0..shakedown.gen.intRange(case.source, usize, 0, spec_buf.len)];
            case.source.bytes(spec_text);
            const path = path_buf[0..shakedown.gen.intRange(case.source, usize, 0, path_buf.len)];
            case.source.bytes(path);
            var p = parse(std.testing.allocator, &.{spec_text}) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => return,
            };
            defer p.deinit();
            p.reader = .{ .context = &p, .vtable = &.{ .holds = everyOther } };
            const io = std.testing.io;
            _ = try p.matches(io, path);
            _ = p.matchesDir(path);
            _ = p.couldMatchUnder(path);
            _ = p.simplifyAway(path);
            _ = try p.how(io, path, .{ .leading = true });
            _ = try p.how(io, path, .{ .directory = true });
        }

        /// Attributes that hold of every other path.
        fn everyOther(_: *anyopaque, _: Io, path: []const u8, wants: []const Want) MatchError!bool {
            return (path.len + wants.len) % 2 == 0;
        }
    }.one, .{});
}

test "a pathspec's magic is read as git's parse_short_magic and parse_long_magic read it, and an empty one refused" {
    const testgit = @import("../testing/git.zig");
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    try testgit.requireGit(gpa, io);
    var repo = try testgit.Repo.init(gpa, io, &.{});
    defer repo.deinit();
    const files = [_][]const u8{ "a", "b/c", "xyz", "-a", "%a", "_a" };
    for (files) |f| try repo.writeFile(io, f, "x\n");
    try repo.exec(io, &.{ "add", "--", "." });
    repo.report_failures = false;
    for ([_][]const u8{
        "",              ":/",            ":!a",          ":^a",          ":-a",          ":%a",
        ":_a",           ":/a",           ":xyz",         ":(top)a",      ":(prefix:0)a", ":(prefix:x)a",
        ":(prefix:1 )a", ":(prefix:+0)a", ":(nonsense)a", ":(exclude",    ":(,top,)a",    "/a",
        "//b/c",         "/",             ":(glob)/a",    ":(literal)/a", ":(exclude)/a", ":(top)/a",
        "://a",          ":!/a",          ":/.",          ":/./a",        ":(top)./a",    ":(top)b/../a",
        ":(top)../a",    ":(top)b//c",    ":(top)b/",     ":(top)b/.",    ":(top)/",      ":/b/",
    }) |spec| {
        const theirs: ?[]u8 = repo.run(io, &.{ "ls-files", "--", spec }) catch |err| switch (err) {
            error.GitFailed => null,
            else => |e| return e,
        };
        defer if (theirs) |t| gpa.free(t);
        var p = parse(gpa, &.{spec}) catch |err| {
            std.testing.expect(theirs == null) catch |e| {
                std.debug.print("relic refused [{s}] ({t}), git listed:\n{s}", .{ spec, err, theirs.? });
                return e;
            };
            continue;
        };
        defer p.deinit();
        var ours: std.ArrayList(u8) = .empty;
        defer ours.deinit(gpa);
        // ls-files lists in index order, which is byte order here.
        var sorted = files;
        byte_order.bytes([]const u8, &sorted);
        for (sorted) |f| if (try p.matches(io, f)) try ours.print(gpa, "{s}\n", .{f});
        std.testing.expect(theirs != null) catch |e| {
            std.debug.print("git refused [{s}], relic listed:\n{s}", .{ spec, ours.items });
            return e;
        };
        std.testing.expectEqualStrings(theirs.?, ours.items) catch |e| {
            std.debug.print("spec [{s}]\n", .{spec});
            return e;
        };
    }
}
