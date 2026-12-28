//! A revision expression, read as git's `get_oid_with_context` reads it:
//! the name `git rev-parse <expr>` prints for it.
//!
//! - an object name, whole or abbreviated to four digits or more, or the
//!   `<tag>-<n>-g<hex>` that `git describe` writes;
//! - a ref, found by git's rules — as written, then under `refs/`,
//!   `refs/tags/`, `refs/heads/`, `refs/remotes/` and
//!   `refs/remotes/<name>/HEAD` — and `@` for `HEAD`;
//! - `<ref>@{<n>}`, the reflog's n-th entry back, `@{<n>}` the current
//!   branch's, or `HEAD`'s own when it is on none; `@{-<n>}`, the n-th
//!   branch checked out before;
//!   `<branch>@{upstream}` (`@{u}`) and `<branch>@{push}`;
//! - `<rev>^<n>`, `<rev>~<n>`, `<rev>^{<type>}`, `<rev>^{}` and
//!   `<rev>^{/<regex>}`, and `:/<regex>` from every ref and `HEAD`, with
//!   `:/!-` to negate and `:/!!` for a literal `!`;
//! - `<rev>:<path>`, and `:<path>` or `:<n>:<path>` from the index.
//!
//! `<ref>@{<date>}` and `@{<date>}` pick the reflog entry in force at a
//! date, read as git's `approxidate` reads it: `yesterday`, `3.days.ago`,
//! `2023-11-14 22:15`, or seconds since the epoch. The time now and the
//! zone of a date naming none are the caller's, `Options.clock`; only
//! seconds since the epoch are read without it. A path relative to a
//! working directory (`:./x`) is refused; there is none here to be relative
//! to.
//!
//! `range` reads what `git rev-list` takes: revisions, those a `^` leaves
//! out, `<a>..<b>`, `<a>...<b>`, and a commit's parents by `^@`, `^!` and
//! `^-<n>`.

const Self = @This();

const std = @import("std");
const aegis = @import("aegis");
const decimal = @import("../text.zig").decimal;
const Allocator = std.mem.Allocator;
const Io = std.Io;

const hash = @import("../hash/hash.zig");
const ref_names = @import("../names.zig").ref;
const object = @import("../object/object.zig");
const config_mod = @import("../config/config.zig");
const odb_mod = @import("../odb/odb.zig");
const index_mod = @import("../index/index.zig");
const sparse_index = @import("../index/sparse_index.zig");
const commit_cache = @import("cache.zig");
const refs_mod = @import("../refs/refs.zig");
const rev_walk = @import("../walk/walk.zig");
const remote_mod = @import("../wire.zig").remote;
const refspec_mod = @import("../wire.zig").refspec;
const ere = @import("../text.zig").ere;
const gitdate = @import("../text.zig").date;

const Oid = hash.Oid;

/// A repository's stores, which an expression is read against, as git's
/// `get_oid_with_context` reads a repository's: `Repository.revisionSource`.
pub const Source = struct {
    /// The repository's allocator, which its commit cache and reflogs are
    /// kept with.
    gpa: Allocator,
    config: *const config_mod.Config,
    odb: *odb_mod.Odb,
    refs: *refs_mod.Store,
    commits: *commit_cache.Cache,
    /// How the repository's index is read, for `:<path>`.
    index: index_mod.ReadOptions,
};

// Failures to obtain the bytes are distinct from an expression naming
// nothing. These are the resource errors the readers below can return.
const ResourceError = Allocator.Error || Io.Dir.OpenError || aegis.own.ReadFileError ||
    Io.Dir.Iterator.Error || Io.File.Reader.Error || Io.File.Reader.SeekError;

/// Errors from reading an expression.
pub const Error = error{
    /// Not an expression git reads, or one that names nothing here.
    BadRevision,
    /// An abbreviation more than one object begins with.
    AmbiguousRevision,
    /// A path relative to a working directory: `:./x`, `HEAD:../x`.
    RelativePathUnsupported,
    /// `@{<date>}` and no `Options.clock` to read it against.
    DateNeedsClock,
    /// `packed-refs` holds a line that is not one of its: no ref can be
    /// said to be missing.
    MalformedPackedRefs,
    /// The replacement refs cannot be read: no object can be said to be the
    /// one its name gives.
    ReplaceRefsUnreadable,
} || ere.Error || ResourceError || config_mod.ValueError;

/// How an expression is read.
pub const Options = struct {
    /// What `@{<date>}` is read against. `null` refuses such a date with
    /// `error.DateNeedsClock`, because relic reads no clock.
    clock: ?gitdate.Context = null,
};

/// What `expr` names in `source`.
pub fn resolve(gpa: Allocator, io: Io, source: Source, expr: []const u8, options: Options) Self.Error!Oid {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    var r: Resolver = .{ .gpa = gpa, .a = arena_state.allocator(), .io = io, .src = source, .clock = options.clock };
    return r.withContext(expr, .any);
}

/// Errors from reading a range. `error.NotACommit` is an argument that
/// names an object which is no commit and no tag of one.
pub const RangeError = Self.Error || odb_mod.PeelError || rev_walk.Error;

/// `git rev-list`'s arguments, read in order: `A`, `^A`, `A..B`, `A...B`,
/// `A^@`, `A^!`, `A^-<n>`. An empty side is `HEAD`. An argument whose sides
/// name nothing is read whole, so `main:a..b` is a path. The result is the
/// caller's until `deinit`.
pub fn range(gpa: Allocator, io: Io, source: Source, args: []const []const u8, options: Options) RangeError!rev_walk.Range {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    var r: Resolver = .{ .gpa = gpa, .a = arena_state.allocator(), .io = io, .src = source, .clock = options.clock };
    var starts: std.ArrayList(rev_walk.Range.Start) = .empty;
    errdefer starts.deinit(gpa);
    for (args) |arg| try r.argument(&starts, arg);
    return .{ .gpa = gpa, .starts = try starts.toOwnedSlice(gpa) };
}

/// What `resolve` gives, or for `<a>...<b>` the one merge base of the two,
/// an empty side `HEAD`: git's `repo_get_oid_mb`, by which `git branch`,
/// `git switch` and `git rebase --onto` read where to start. Two with no
/// merge base, or with several, are `error.BadRevision`.
pub fn resolveMergeBase(gpa: Allocator, io: Io, source: Source, expr: []const u8, options: Options) RangeError!Oid {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    var r: Resolver = .{ .gpa = gpa, .a = arena_state.allocator(), .io = io, .src = source, .clock = options.clock };
    const dots = std.mem.find(u8, expr, "...") orelse return r.withContext(expr, .any);
    const left = expr[0..dots];
    const right = expr[dots + 3 ..];
    const bases = try rev_walk.mergeBases(gpa, io, source.odb, .{
        .a = try r.commitAt(try r.withContext(if (left.len == 0) "HEAD" else left, .committish)),
        .b = try r.commitAt(try r.withContext(if (right.len == 0) "HEAD" else right, .committish)),
    }, .{});
    defer gpa.free(bases);
    if (bases.len != 1) return error.BadRevision;
    return bases[0];
}

/// A short name taken as git takes it for a ref: `repo_dwim_ref`.
pub const Dwim = struct {
    /// How many of git's rules name a ref: all of them are tried, unless
    /// `core.warnAmbiguousRefs` is off, when the first that names one
    /// stops the search.
    count: usize,
    /// The first such ref, through any symbolic ref to the one it ends at.
    ref: []const u8,
    oid: Oid,
};

/// git's `repo_dwim_ref`: `name` with `@`, `@{-<n>}`, `<branch>@{upstream}`
/// and `<branch>@{push}` put in place (`substitute_branch_name`), then
/// looked up by `ref_rev_parse_rules`; `null` when no rule names a ref.
/// What it returns is in `arena`.
pub fn dwimRef(arena: Allocator, io: Io, source: Source, name: []const u8) Self.Error!?Dwim {
    var r: Resolver = .{ .gpa = arena, .a = arena, .io = io, .src = source, .clock = null };
    const full = try r.substituteBranch(name);
    const warn = try source.config.getBool("core.warnambiguousrefs", true);
    var found: ?Dwim = null;
    const rules = ref_names.rev_parse_rules;
    inline for (rules) |rule| {
        if (try r.resolvedRef(try arena.print(rule, .{full}))) |got| {
            if (found) |*f| f.count += 1 else found = .{ .count = 1, .ref = got.name, .oid = got.oid };
            if (!warn) return found;
        }
    }
    return found;
}

/// The fewest digits that name an object, as git's `MINIMUM_ABBREV`.
pub const min_short = 4;

/// The object the abbreviated name `digits`, `min_short` hexadecimal digits
/// or more, begins, read where a commit must stand: of several objects, the
/// only one that is a commit or a tag of one, as git reads the name in
/// `<digits>^{commit}`. No ref is looked for.
pub fn shortCommit(gpa: Allocator, io: Io, source: Source, digits: []const u8) Self.Error!Oid {
    if (digits.len < min_short or !Resolver.allHex(digits)) return error.BadRevision;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    var r: Resolver = .{ .gpa = gpa, .a = arena_state.allocator(), .io = io, .src = source, .clock = null };
    return r.short(digits, .committish);
}

fn revisionError(err: anyerror) Error {
    switch (err) {
        error.MalformedPackedRefs, error.ReplaceRefsUnreadable => |e| return e,
        else => {},
    }
    inline for (@typeInfo(ResourceError).error_set.error_names.?) |name| {
        const resource = @field(ResourceError, name);
        if (err == resource) return resource;
    }
    return error.BadRevision;
}

const Resolver = struct {
    gpa: Allocator,
    a: Allocator,
    io: Io,
    src: Source,
    /// What a date is read against, `Options.clock`.
    clock: ?gitdate.Context,

    /// git's `get_oid_with_context`: `hint` what an abbreviation with no
    /// suffix and no path is taken to name.
    fn withContext(r: *Resolver, name: []const u8, hint: Hint) Error!Oid {
        if (name.len == 0) return error.BadRevision;
        if (name[0] == ':') {
            if (name.len >= 2 and name[1] == '/') return r.oneline(name[2..], null);
            // `:<n>:<path>` or `:<path>`: the index.
            var stage: u2 = 0;
            var path = name[1..];
            if (path.len >= 2 and path[1] == ':' and path[0] >= '0' and path[0] <= '3') {
                stage = @intCast(path[0] - '0');
                path = path[2..];
            }
            return r.fromIndex(stage, path);
        }
        // `<rev>:<path>`: the first colon outside braces.
        var depth: usize = 0;
        for (name, 0..) |c, i| {
            if (c == '{') depth += 1 else if (depth > 0 and c == '}') depth -= 1 else if (depth == 0 and c == ':') {
                const tree = try r.peelTo(try r.one(name[0..i], .treeish), .tree);
                return r.inTree(tree, name[i + 1 ..]);
            }
        }
        return r.one(name, hint);
    }

    /// git's `handle_revision_arg`: the commits `arg` gives, added to
    /// `starts`.
    fn argument(r: *Resolver, starts: *std.ArrayList(rev_walk.Range.Start), arg: []const u8) RangeError!void {
        // Alone it is the path of the directory above, to git.
        if (std.mem.eql(u8, arg, "..")) return error.BadRevision;
        if (std.mem.find(u8, arg, "..")) |dots| if (try r.dotted(starts, arg, dots)) return;
        var text = arg;
        if (std.mem.cutSuffix(u8, text, "^@")) |of| {
            if (try r.addParents(starts, of, .{ .hidden = false })) return;
        }
        if (std.mem.cutSuffix(u8, text, "^!")) |of| {
            if (try r.addParents(starts, of, .{ .hidden = true })) text = of;
        }
        if (std.mem.find(u8, text, "^-")) |at| {
            var nth: u31 = 1;
            const digits = text[at + 2 ..];
            if (digits.len != 0) {
                const read = decimal.strtol(digits, 10, 32);
                if (read.end != digits.len or read.overflow or read.value < 1) return error.BadRevision;
                nth = std.math.cast(u31, read.value) orelse return error.BadRevision;
            }
            if (try r.addParents(starts, text[0..at], .{ .hidden = true, .only = nth })) text = text[0..at];
        }
        const hidden = std.mem.startsWith(u8, text, "^");
        const oid = try r.withContext(if (hidden) text[1..] else text, .committish);
        try starts.append(r.gpa, .{ .oid = try r.commitAt(oid), .hidden = hidden });
    }

    /// git's `handle_dotdot`: `<a>..<b>` or `<a>...<b>`, `dots` where the
    /// dots begin. `false`, with nothing added, where a side names nothing.
    fn dotted(r: *Resolver, starts: *std.ArrayList(rev_walk.Range.Start), arg: []const u8, dots: usize) RangeError!bool {
        const after = arg[dots + 2 ..];
        const symmetric = std.mem.startsWith(u8, after, ".");
        const left = arg[0..dots];
        const right = if (symmetric) after[1..] else after;
        const a_oid = (try r.maybe(if (left.len == 0) "HEAD" else left)) orelse return false;
        const b_oid = (try r.maybe(if (right.len == 0) "HEAD" else right)) orelse return false;
        const a_commit = try r.commitAt(a_oid);
        const b_commit = try r.commitAt(b_oid);
        if (symmetric) {
            const bases = try rev_walk.mergeBases(r.gpa, r.io, r.src.odb, .{ .a = a_commit, .b = b_commit }, .{});
            defer r.gpa.free(bases);
            for (bases) |base| try starts.append(r.gpa, .{ .oid = base, .hidden = true });
        }
        try starts.append(r.gpa, .{ .oid = a_commit, .hidden = !symmetric, .left = symmetric });
        try starts.append(r.gpa, .{ .oid = b_commit, .hidden = false });
        return true;
    }

    /// Which parents `addParents` adds: every one, or the `only`-th from
    /// one, and whether they are hidden.
    const ParentsOf = struct { hidden: bool, only: ?u31 = null };

    /// git's `add_parents_only`: the parents of the commit `text` names, a
    /// `^` before it turning `which.hidden` round. `false`, with nothing
    /// added, where it names no commit or one without that parent.
    fn addParents(r: *Resolver, starts: *std.ArrayList(rev_walk.Range.Start), text: []const u8, which: ParentsOf) RangeError!bool {
        const turned = std.mem.startsWith(u8, text, "^");
        const hidden = which.hidden != turned;
        const oid = (try r.maybe(if (turned) text[1..] else text)) orelse return false;
        const commit = (try r.src.odb.peelTo(r.io, oid, .commit)) orelse return false;
        const list = try r.parents(commit);
        const chosen: []const Oid = if (which.only) |nth| blk: {
            if (nth > list.len) return false;
            break :blk list[nth - 1 ..][0..1];
        } else list;
        for (chosen) |each| try starts.append(r.gpa, .{ .oid = each, .hidden = hidden });
        return true;
    }

    /// The object `text`, a part of an argument, names, or `null` where it
    /// names none: the argument may still be one revision, whole.
    fn maybe(r: *Resolver, text: []const u8) Error!?Oid {
        return r.withContext(text, .committish) catch |err| switch (err) {
            error.BadRevision, error.RelativePathUnsupported, error.InvalidPattern, error.PatternTooComplex => return null,
            else => |e| return e,
        };
    }

    /// The commit `oid` is or tags.
    fn commitAt(r: *Resolver, oid: Oid) RangeError!Oid {
        return (try r.src.odb.peelTo(r.io, oid, .commit)) orelse error.NotACommit;
    }

    /// What the place an abbreviation is written in says it names, git's
    /// `GET_OID_DISAMBIGUATORS`: of several objects it begins, the one of
    /// that kind is meant.
    const Hint = enum {
        any,
        commit,
        /// A commit, or a tag of one.
        committish,
        /// A tree or a commit, or a tag of either.
        treeish,
    };

    /// git's `get_oid_1`: suffixes from the end, then the name.
    fn one(r: *Resolver, name: []const u8, hint: Hint) Error!Oid {
        if (name.len == 0) return error.BadRevision;
        // `^{...}`
        if (name[name.len - 1] == '}') {
            var sp = name.len - 1;
            while (sp > 0) : (sp -= 1) {
                if (name[sp] == '{' and name[sp - 1] == '^') {
                    const what = name[sp + 1 .. name.len - 1];
                    const wanted: Hint = if (std.mem.eql(u8, what, "commit") or std.mem.startsWith(u8, what, "/"))
                        .committish
                    else if (std.mem.eql(u8, what, "tree"))
                        .treeish
                    else
                        .any;
                    return r.peelOnion(try r.one(name[0 .. sp - 1], wanted), what);
                }
            }
        }
        // `^<n>` and `~<n>`.
        var cp = name.len;
        while (cp > 0 and std.ascii.isDigit(name[cp - 1])) cp -= 1;
        if (cp > 0 and (name[cp - 1] == '^' or name[cp - 1] == '~')) {
            const kind = name[cp - 1];
            const digits = name[cp..];
            const n: u32 = if (digits.len == 0) 1 else decimal.digits(u32, digits) orelse return error.BadRevision;
            const base = try r.one(name[0 .. cp - 1], .committish);
            return if (kind == '^') r.parent(base, n) else r.ancestor(base, n);
        }
        return r.basic(name, hint);
    }

    /// A name with no suffix: `@{...}`, an object name, a ref, a `describe`
    /// name, an abbreviation.
    fn basic(r: *Resolver, name: []const u8, hint: Hint) Error!Oid {
        const kind = r.src.refs.objectFormat();
        // Text that is no full object id is resolved as a name below, as
        // git's get_oid_basic reads it.
        if (name.len == kind.hexLen() and allHex(name))
            return Oid.parse(kind, name) catch aegis.assert.never("hexLen hexadecimal digits are an object id");
        if (std.mem.findLast(u8, name, "@{")) |at| {
            if (name[name.len - 1] != '}') return error.BadRevision;
            return r.reflogSelect(name[0..at], name[at + 2 .. name.len - 1]);
        }
        if (std.mem.eql(u8, name, "@")) return r.ref("HEAD");
        if (try r.dwim(name)) |oid| return oid;
        // `git describe`'s `<tag>-<n>-g<hex>`.
        if (std.mem.findLast(u8, name, "-g")) |g| {
            const hex = name[g + 2 ..];
            if (hex.len >= 4 and allHex(hex)) return r.short(hex, .commit);
        }
        if (name.len >= 4 and allHex(name)) return r.short(name, hint);
        return error.BadRevision;
    }

    fn allHex(text: []const u8) bool {
        for (text) |c| if (!std.ascii.isHex(c)) return false;
        return true;
    }

    fn short(r: *Resolver, hex: []const u8, hint: Hint) Error!Oid {
        var lower: [hash.max_hex_len]u8 = undefined;
        if (hex.len > lower.len) return error.BadRevision;
        for (hex, 0..) |c, i| lower[i] = std.ascii.toLower(c);
        const prefix = lower[0..hex.len];
        return r.src.odb.findPrefix(r.io, prefix) catch |err| switch (err) {
            error.AmbiguousPrefix => r.shortOf(prefix, hint),
            error.ObjectNotFound => error.BadRevision,
            error.OutOfMemory => error.OutOfMemory,
            error.Canceled => error.Canceled,
            else => |e| revisionError(e),
        };
    }

    /// Of the objects whose names begin with `prefix`, more than one, the
    /// only one `hint` can mean.
    fn shortOf(r: *Resolver, prefix: []const u8, hint: Hint) Error!Oid {
        if (hint == .any) return error.AmbiguousRevision;
        const db = r.src.odb;
        var named = db.listPrefix(r.io, prefix) catch |err| return revisionError(err);
        defer named.deinit(db.allocator());
        var found: ?Oid = null;
        var it = named.keyIterator();
        while (it.next()) |oid| {
            if (!try r.fits(oid.*, hint)) continue;
            if (found != null) return error.AmbiguousRevision;
            found = oid.*;
        }
        return found orelse error.AmbiguousRevision;
    }

    /// Whether `oid` is of the kind `hint` says, its tags followed where the
    /// kind takes a tag.
    fn fits(r: *Resolver, oid: Oid, hint: Hint) Error!bool {
        const at = if (hint == .commit) oid else r.peelTo(oid, .any) catch |err| {
            if (err == error.BadRevision) return false;
            return err;
        };
        const is = r.typeOf(at) catch |err| {
            if (err == error.BadRevision) return false;
            return err;
        };
        return is == .commit or (hint == .treeish and is == .tree);
    }

    /// git's `ref_rev_parse_rules`, in order: the first that names a ref.
    fn dwim(r: *Resolver, name: []const u8) Error!?Oid {
        const rules = ref_names.rev_parse_rules;
        inline for (rules) |rule| {
            const full = try r.a.print(rule, .{name});
            if (try r.refMaybe(full)) |oid| return oid;
        }
        return null;
    }

    /// A ref whose log is read, and what the ref holds now.
    const Logged = struct { name: []const u8, oid: Oid };

    /// The ref whose log `<name>@{<n>}` reads, or `null` for none: git's
    /// `repo_dwim_log`. The first of the rules' refs that has a log, or
    /// that ends at one that has; a ref without one is passed over.
    fn dwimLog(r: *Resolver, name: []const u8) Error!?Logged {
        const rules = ref_names.rev_parse_rules;
        inline for (rules) |rule| {
            const full = try r.a.print(rule, .{name});
            if (try r.resolvedRef(full)) |got| {
                defer r.gpa.free(got.name);
                if (try r.hasLog(full)) return .{ .name = full, .oid = got.oid };
                if (!std.mem.eql(u8, got.name, full) and try r.hasLog(got.name)) return .{ .name = try r.a.dupe(u8, got.name), .oid = got.oid };
            }
        }
        return null;
    }

    /// The ref whose log `@{<n>}` reads, whether it has one or not: the
    /// branch `HEAD` is on, or `HEAD` when it is detached. `null` when that
    /// branch is not there yet.
    fn currentLog(r: *Resolver) Error!?Logged {
        const got = (try r.resolvedRef("HEAD")) orelse return null;
        defer r.gpa.free(got.name);
        return .{ .name = try r.a.dupe(u8, got.name), .oid = got.oid };
    }

    fn hasLog(r: *Resolver, full: []const u8) Error!bool {
        return r.src.refs.logExists(r.gpa, r.io, full) catch |err| return revisionError(err);
    }

    fn refMaybe(r: *Resolver, full: []const u8) Error!?Oid {
        const got = (try r.resolvedRef(full)) orelse return null;
        r.gpa.free(got.name);
        return got.oid;
    }

    /// The ref `full` ends at and its value, or `null` for none. The name
    /// is `r.gpa`'s.
    fn resolvedRef(r: *Resolver, full: []const u8) Error!?struct { name: []const u8, oid: Oid } {
        // Only names a ref can have: `HEAD` and its kind at the top,
        // everything under `refs/`, and another worktree's,
        // `main-worktree/HEAD` and `worktrees/<id>/HEAD`.
        if (!std.mem.startsWith(u8, full, "refs/") and ref_names.parseWorktreeRef(full).owner == .shared) return null;
        const resolved = r.src.refs.resolve(r.gpa, r.io, full) catch |err| {
            const mapped = revisionError(err);
            if (mapped == error.BadRevision) return null;
            return mapped;
        };
        const got = resolved orelse return null;
        return .{ .name = got.name, .oid = got.oid };
    }

    /// git's `substitute_branch_name`: `@` is `HEAD`, `@{-<n>}` the branch
    /// left n checkouts ago, `<branch>@{upstream}` and `<branch>@{push}` the
    /// refs that track them; anything else, or a `@{-<n>}` naming no
    /// checkout, as it is.
    fn substituteBranch(r: *Resolver, name: []const u8) Error![]const u8 {
        if (std.mem.eql(u8, name, "@")) return "HEAD";
        if (name.len == 0 or name[name.len - 1] != '}') return name;
        const at = std.mem.findLast(u8, name, "@{") orelse return name;
        const base = name[0..at];
        const what = name[at + 2 .. name.len - 1];
        if (std.ascii.eqlIgnoreCase(what, "u") or std.ascii.eqlIgnoreCase(what, "upstream")) return r.upstreamOf(try r.branchOf(base));
        if (std.ascii.eqlIgnoreCase(what, "push")) return r.pushOf(try r.branchOf(base));
        if (at != 0) return name;
        return (try r.previousName(priorCount(what) orelse return name)) orelse name;
    }

    /// The n of `@{-<n>}`, given `-<n>`, or `null` where it is none: git's
    /// `interpret_nth_prior_checkout` reads the count with `strtol` (spaces
    /// and a sign before it, leading zeros), which must end at the brace
    /// and be above zero.
    fn priorCount(what: []const u8) ?u32 {
        if (what.len < 2 or what[0] != '-') return null;
        const read = decimal.strtol(what[1..], 10, 64);
        if (read.end != what.len - 1 or read.value <= 0) return null;
        return std.math.cast(u32, read.value) orelse std.math.maxInt(u32);
    }

    fn ref(r: *Resolver, full: []const u8) Error!Oid {
        return (try r.refMaybe(full)) orelse error.BadRevision;
    }

    /// `<ref>@{<what>}`.
    fn reflogSelect(r: *Resolver, base: []const u8, what: []const u8) Error!Oid {
        if (std.ascii.eqlIgnoreCase(what, "u") or std.ascii.eqlIgnoreCase(what, "upstream")) {
            return r.ref(try r.upstreamOf(try r.branchOf(base)));
        }
        if (std.ascii.eqlIgnoreCase(what, "push")) {
            return r.ref(try r.pushOf(try r.branchOf(base)));
        }
        if (what.len > 1 and what[0] == '-') {
            if (base.len != 0) return error.BadRevision;
            return r.previousBranch(priorCount(what) orelse return error.BadRevision);
        }
        // All digits is an entry's place, or seconds since the epoch from
        // 100000000 on, as git reads it; anything else is a date.
        var n: u64 = 0;
        const digits = what.len != 0 and for (what) |c| {
            if (!std.ascii.isDigit(c)) break false;
            n = n *| 10 +| (c - '0');
        } else true;
        const at_time: ?i64 = if (!digits)
            try r.approximate(what)
        else if (n >= 100_000_000)
            @intCast(@min(n, std.math.maxInt(i64))) // clamped to i64's range
        else
            null;
        // Before it `@`, `@{-<n>}`, `@{upstream}` and `@{push}` stand for a
        // ref, as git's `repo_dwim_log` puts one in their place.
        const logged = (if (base.len == 0) try r.currentLog() else try r.dwimLog(try r.substituteBranch(base))) orelse return error.BadRevision;
        var log = r.src.refs.readLog(r.src.gpa, r.io, logged.name) catch |err| return revisionError(err);
        defer log.deinit();
        // With no entry, the newest state is what the ref holds, and there
        // is none before it and none at a date.
        if (log.entries.len == 0) return if (at_time == null and n == 0) logged.oid else error.BadRevision;
        if (at_time) |time| return reflogAt(logged.oid, log.entries, time);
        if (n == 0) return log.entries[log.entries.len - 1].new;
        if (n > log.entries.len) return error.BadRevision;
        // What the entry replaced: nothing where it made the ref. Where older
        // entries follow one (`HEAD`'s after a commit on an orphan branch),
        // git warns that the log ended and gives what the ref holds now;
        // there is no warning to give here, so that is refused too.
        const old = log.entries[log.entries.len - n].old;
        return if (old.isZero()) error.BadRevision else old;
    }

    /// The seconds the date `text` is. Words that mean nothing are no date,
    /// with a clock or without.
    fn approximate(r: *Resolver, text: []const u8) Error!i64 {
        const clock = r.clock orelse {
            if (gitdate.approximate(text, .{ .now = gitdate.timestamp(0) }) == null) return error.BadRevision;
            return error.DateNeedsClock;
        };
        return gitdate.approximate(text, clock) orelse error.BadRevision;
    }

    /// git's `read_ref_at` by date: the newest entry made at or before
    /// `time` says what the ref held then. Where that is the newest entry
    /// of all and not made at `time` exactly, it is what the ref holds now;
    /// where every entry is later, it is what the oldest one replaced, or
    /// what it made where it created the ref.
    fn reflogAt(now: Oid, entries: []const refs_mod.LogEntry, time: i64) Oid {
        var newer_old: ?Oid = null;
        var i = entries.len;
        while (i > 0) {
            i -= 1;
            const entry = entries[i];
            if (entry.who.when_secs <= time) {
                if (newer_old) |old| {
                    if (!old.isZero()) return entry.new;
                }
                if (entry.who.when_secs == time) return entry.new;
                return now;
            }
            newer_old = entry.old;
        }
        const oldest = entries[0];
        return if (oldest.old.isZero()) oldest.new else oldest.old;
    }

    fn currentBranchRef(r: *Resolver) Error![]const u8 {
        const head = r.src.refs.read(r.gpa, r.io, "HEAD") catch |err| return revisionError(err);
        const h = head orelse return error.BadRevision;
        return switch (h) {
            .symbolic => |target| {
                defer r.gpa.free(target);
                return r.a.dupe(u8, target);
            },
            .direct => error.BadRevision,
        };
    }

    /// The branch `base` names — the current one when it is empty, the one
    /// left n checkouts ago for `@{-<n>}` — as a short name.
    fn branchOf(r: *Resolver, base: []const u8) Error![]const u8 {
        if (base.len == 0 or std.mem.eql(u8, base, "HEAD") or std.mem.eql(u8, base, "@")) {
            const full = try r.currentBranchRef();
            if (!std.mem.startsWith(u8, full, "refs/heads/")) return error.BadRevision;
            return full["refs/heads/".len..];
        }
        if (std.mem.startsWith(u8, base, "refs/heads/")) return base["refs/heads/".len..];
        if (std.mem.startsWith(u8, base, "@{") and base[base.len - 1] == '}') {
            if (priorCount(base[2 .. base.len - 1])) |n| return (try r.previousName(n)) orelse error.BadRevision;
        }
        return base;
    }

    /// `branch.<b>.merge` through `branch.<b>.remote`'s fetch refspecs: the
    /// ref that tracks it here.
    fn upstreamOf(r: *Resolver, branch: []const u8) Error![]const u8 {
        var b = remote_mod.Branch.get(r.gpa, r.src.config, branch) catch |err| return revisionError(err);
        defer b.deinit();
        const remote_name = b.remote orelse return error.BadRevision;
        if (b.merge.len == 0) return error.BadRevision;
        const merge = try r.a.dupe(u8, b.merge[0]);
        if (std.mem.eql(u8, remote_name, ".")) return merge;
        var remote = remote_mod.Remote.get(r.gpa, r.src.config, r.src.refs.objectFormat(), remote_name) catch |err| return revisionError(err);
        defer remote.deinit();
        return (try refspec_mod.map(r.a, remote.fetch, merge)) orelse error.BadRevision;
    }

    /// Where `git push` would send `branch`, as the ref that tracks it:
    /// git's `branch_get_push`. The remote is the branch's push remote,
    /// `remote.pushDefault`, its remote, else `origin`; its push refspecs
    /// name the destination when it has some, a mirror the branch itself,
    /// else `push.default` does (`simple` only where that is the upstream).
    fn pushOf(r: *Resolver, branch: []const u8) Error![]const u8 {
        const config = r.src.config;
        var b = remote_mod.Branch.get(r.gpa, config, branch) catch |err| return revisionError(err);
        defer b.deinit();
        const remote_name = b.push_remote orelse config.get("remote.pushdefault") orelse b.remote orelse "origin";
        var remote = remote_mod.Remote.get(r.gpa, config, r.src.refs.objectFormat(), remote_name) catch |err| return revisionError(err);
        defer remote.deinit();
        const refname = try r.a.print("refs/heads/{s}", .{branch});
        if (remote.push.len != 0) {
            const dst = (try refspec_mod.map(r.a, remote.push, refname)) orelse return error.BadRevision;
            return r.pushTracking(&remote, dst);
        }
        if (remote.mirror) return r.pushTracking(&remote, refname);
        switch (remote_mod.pushDefault(config) catch return error.BadRevision) {
            .matching, .current => return r.pushTracking(&remote, refname),
            .upstream => return r.upstreamOf(branch),
            .simple => {
                const up = try r.upstreamOf(branch);
                const current = try r.pushTracking(&remote, refname);
                // git's "cannot resolve 'simple' push to a single destination".
                if (!std.mem.eql(u8, up, current)) return error.BadRevision;
                return current;
            },
            .nothing => return error.BadRevision,
        }
    }

    /// git's `tracking_for_push_dest`: the ref `dst` on `remote` is tracked
    /// by, through the fetch refspecs of the remote that tracks a push
    /// there (`Remote.forPushTracking`, for a remote given as a URL).
    fn pushTracking(r: *Resolver, remote: *const remote_mod.Remote, dst: []const u8) Error![]const u8 {
        var for_tracking = remote.forPushTracking(r.gpa, r.src.config, r.src.refs.objectFormat()) catch |err| return revisionError(err);
        defer if (for_tracking) |*t| t.deinit();
        const tracking = if (for_tracking) |*t| t else remote;
        return (try refspec_mod.map(r.a, tracking.fetch, dst)) orelse error.BadRevision;
    }

    /// `@{-<n>}`: the branch `HEAD`'s reflog says was left n checkouts ago.
    fn previousBranch(r: *Resolver, n: u32) Error!Oid {
        const from = (try r.previousName(n)) orelse return error.BadRevision;
        // The name a checkout left, which is an object name when it
        // left a detached HEAD, or a ref, and is never read as a
        // revision: a log line naming `@{-1}` would otherwise name
        // itself without end. git's `get_oid_basic` reads it so.
        const kind = r.src.refs.objectFormat();
        if (from.len == kind.hexLen() and allHex(from))
            return Oid.parse(kind, from) catch aegis.assert.never("hexLen hexadecimal digits are an object id");
        if (try r.refMaybe(try r.a.print("refs/heads/{s}", .{from}))) |oid| return oid;
        return (try r.dwim(from)) orelse error.BadRevision;
    }

    /// git's `interpret_nth_prior_checkout`: the name the n-th checkout
    /// back moved from, as `HEAD`'s reflog says it, or `null`.
    fn previousName(r: *Resolver, n: u32) Error!?[]const u8 {
        if (n == 0) return null;
        var log = r.src.refs.readLog(r.src.gpa, r.io, "HEAD") catch |err| return revisionError(err);
        defer log.deinit();
        var seen: u32 = 0;
        var i = log.entries.len;
        while (i > 0) {
            i -= 1;
            const message = log.entries[i].message;
            const prefix = "checkout: moving from ";
            if (!std.mem.startsWith(u8, message, prefix)) continue;
            const rest = message[prefix.len..];
            const to = std.mem.find(u8, rest, " to ") orelse continue;
            seen += 1;
            if (seen == n) return try r.a.dupe(u8, rest[0..to]);
        }
        return null;
    }

    const Want = enum { commit, tree, blob, tag, any };

    fn typeOf(r: *Resolver, oid: Oid) Error!object.Type {
        const header = r.src.odb.readHeader(r.io, oid) catch |err| return revisionError(err);
        return header.type;
    }

    /// Peel tags, and a commit to its tree when a tree is wanted.
    fn peelTo(r: *Resolver, start: Oid, want: Want) Error!Oid {
        const wanted: odb_mod.PeelWant = switch (want) {
            .commit => .commit,
            .tree => .tree,
            .any => .any,
            .tag => return if (try r.typeOf(start) == .tag) start else error.BadRevision,
            .blob => {
                const end = try r.peelTo(start, .any);
                return if (try r.typeOf(end) == .blob) end else error.BadRevision;
            },
        };
        const end = r.src.odb.peelTo(r.io, start, wanted) catch |err| return revisionError(err);
        return end orelse error.BadRevision;
    }

    /// A commit's parents, none for one at a shallow repository's boundary.
    fn parents(r: *Resolver, commit: Oid) Error![]const Oid {
        const info = r.src.commits.get(r.src.gpa, r.io, r.src.odb, commit, .{ .out = r.a }) catch |err| return revisionError(err);
        return rev_walk.parentsOf(r.src.odb, commit, info.parents);
    }

    fn parent(r: *Resolver, base: Oid, n: u32) Error!Oid {
        const commit = try r.peelTo(base, .commit);
        if (n == 0) return commit;
        const list = try r.parents(commit);
        if (n > list.len) return error.BadRevision;
        return list[n - 1];
    }

    fn ancestor(r: *Resolver, base: Oid, n: u32) Error!Oid {
        var commit = try r.peelTo(base, .commit);
        for (0..n) |_| {
            const list = try r.parents(commit);
            if (list.len == 0) return error.BadRevision;
            commit = list[0];
        }
        return commit;
    }

    /// `^{<what>}`.
    fn peelOnion(r: *Resolver, base: Oid, what: []const u8) Error!Oid {
        if (what.len == 0) return r.peelTo(base, .any);
        if (what[0] == '/') {
            const commit = try r.peelTo(base, .commit);
            return r.oneline(what[1..], commit);
        }
        if (std.mem.eql(u8, what, "object")) {
            // Whatever it is, it is here: a whole name is one object's
            // without that.
            _ = try r.typeOf(base);
            return base;
        }
        const want: Want = if (std.mem.eql(u8, what, "commit"))
            .commit
        else if (std.mem.eql(u8, what, "tree"))
            .tree
        else if (std.mem.eql(u8, what, "blob"))
            .blob
        else if (std.mem.eql(u8, what, "tag"))
            .tag
        else
            return error.BadRevision;
        return r.peelTo(base, want);
    }

    /// Start `walk` at the commit `name` ends at, if it ends at one.
    fn pushRef(r: *Resolver, walk: *rev_walk.Walk, name: []const u8) Error!void {
        const oid = (try r.refMaybe(name)) orelse return;
        const commit = r.peelTo(oid, .commit) catch |err| {
            if (err == error.BadRevision) return;
            return err;
        };
        try walk.push(commit);
    }

    /// The youngest commit whose message the pattern matches: reached from
    /// `from`, or from every ref and `HEAD` when it is `null`, as git's
    /// `get_oid_oneline` searches.
    fn oneline(r: *Resolver, raw: []const u8, from: ?Oid) Error!Oid {
        var pattern_text = raw;
        var negate = false;
        if (pattern_text.len != 0 and pattern_text[0] == '!') {
            if (pattern_text.len > 1 and pattern_text[1] == '-') {
                negate = true;
                pattern_text = pattern_text[2..];
            } else if (pattern_text.len > 1 and pattern_text[1] == '!') {
                pattern_text = pattern_text[1..];
            } else return error.BadRevision;
        }
        var pattern = try ere.Pattern.compile(r.gpa, pattern_text);
        defer pattern.deinit();
        var walk = rev_walk.Walk.init(r.gpa, r.src.odb);
        defer walk.deinit();
        if (from) |oid| {
            try walk.push(oid);
        } else {
            // Every ref, and `HEAD`, which is on none of them when it is
            // detached.
            var listing = r.src.refs.list(r.gpa, r.io, "refs/") catch |err| return revisionError(err);
            defer listing.deinit();
            for (listing.entries) |entry| try r.pushRef(&walk, entry.name);
            try r.pushRef(&walk, "HEAD");
        }
        while (walk.next(r.io) catch |err| return revisionError(err)) |c| {
            const found = r.src.odb.read(r.io, c.oid) catch |err| return revisionError(err);
            defer r.src.odb.allocator().free(found.bytes);
            var commit = object.Commit.parse(r.gpa, r.src.refs.objectFormat(), found.bytes) catch |err| return revisionError(err);
            defer commit.deinit();
            const hit = try pattern.search(r.gpa, commit.message);
            if (hit != negate) return c.oid;
        }
        return error.BadRevision;
    }

    fn inTree(r: *Resolver, tree: Oid, path: []const u8) Error!Oid {
        if (std.mem.startsWith(u8, path, "./") or std.mem.startsWith(u8, path, "../") or std.mem.eql(u8, path, ".")) return error.RelativePathUnsupported;
        const entry = r.src.odb.treeEntry(r.io, tree, path) catch |err| return revisionError(err);
        return (entry orelse return error.BadRevision).oid;
    }

    fn fromIndex(r: *Resolver, stage: u2, path: []const u8) Error!Oid {
        if (std.mem.startsWith(u8, path, "./") or std.mem.startsWith(u8, path, "../")) return error.RelativePathUnsupported;
        var index = index_mod.Index.read(r.gpa, r.io, r.src.index.git_dir.?.get(), "index", r.src.index) catch |err| return revisionError(err);
        defer index.deinit();
        // A name that ends in a slash is a directory's, which an index holds
        // only where it holds the whole of it as one entry.
        if (path.len == 0 or path[path.len - 1] == '/') return error.BadRevision;
        for (index.entries.items) |entry| {
            if (entry.stage == stage and std.mem.eql(u8, entry.path, path)) return entry.oid;
        }
        // A file under such an entry is one of the index's too, as git finds
        // by expanding it, at stage 0.
        if (stage != 0) return error.BadRevision;
        const above = sparse_index.containing(&index, path) orelse return error.BadRevision;
        const found = (r.src.odb.treeEntry(r.io, above.oid, path[above.path.len..]) catch |err| return revisionError(err)) orelse return error.BadRevision;
        return if (found.mode == .tree) error.BadRevision else found.oid;
    }
};
