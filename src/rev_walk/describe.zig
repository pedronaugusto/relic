//! `git describe`: a commit named after the nearest tag behind it, as
//! `v1.2-3-gdeadbee`; and with `contains`, after the nearest tag ahead of
//! it, as `git name-rev` names it, `v1.3~2`.
//!
//! The search is git's, step for step, because which tag wins is decided by
//! it: commits are taken newest committer date first, ties in the order they
//! were met; each tag met is a candidate and marks what it reaches; the
//! search gives up once it holds `candidates` of them (ten by default) or
//! every name there is, or once the last path left is behind the best ones;
//! and the winner's depth -- the commits the described one reaches and it
//! does not -- is then finished over what is left. Only annotated tags are
//! names unless `tags` or `all` says otherwise; two annotated tags on one
//! commit go by the later tagger date. An annotated tag whose object names
//! itself differently from its ref is printed by the object's name, with a
//! warning, and always with the suffix, as git does.
//!
//! A blob is described as `<commit>:<path>`, the commit being the first, in
//! `git rev-list --reverse HEAD` order, whose tree holds it.
//!
//! `dirty` compares `HEAD` with the index and the working tree as `git
//! diff-index HEAD` does after a refresh; the index file itself is read and
//! not rewritten with fresher stat data, which git's refresh would do.

const ErrorNamespace = @This();
const Self = @This();

const std = @import("std");
const aegis = @import("aegis");
const expect = @import("shakedown").expect;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const index_mod = @import("../index/index.zig");

const hash = @import("../hash/hash.zig");
const object = @import("../object/object.zig");
const odb_mod = @import("../odb/odb.zig");
const refs_mod = @import("../refs/refs.zig");
const repo_mod = @import("../repo/repo.zig");
const rev_parse = @import("../repo/rev_parse.zig");
const gitdate = @import("../text.zig").date;
const rev_walk = @import("../walk/walk.zig");
const walk_commit = @import("../walk/commit.zig");
const abbrev_mod = @import("../odb/abbrev.zig");
const glob_mod = @import("../text.zig").glob;
const worktree = @import("../checkout/checkout.zig");
const Grants = @import("../repo/grants.zig").Grants;
const gitlink = @import("../discover.zig").gitlink;
const warning = @import("../report.zig").warning;
const sorting = @import("../sorting.zig");

const Oid = hash.Oid;
const Repository = repo_mod.Repository;

/// git's `MAX_TAGS`: the object flags left for candidates.
pub const max_candidates: u32 = 27;

/// How to describe.
pub const Options = struct {
    /// `--all`: any ref under `refs/` is a name, not only tags.
    all: bool = false,
    /// `--tags`: a lightweight tag is a name too.
    tags: bool = false,
    /// `--long`: the suffix even on an exact match.
    long: bool = false,
    /// `--abbrev=<n>`: the digits after `-g`. `null` is `core.abbrev`, or
    /// git's automatic length; zero prints the tag alone. Below four is
    /// four, past the hash's length is the whole name.
    abbrev: ?u32 = null,
    /// `--candidates=<n>`: how many tags the search may hold. Zero is
    /// `--exact-match`; past `max_candidates` is `max_candidates`.
    candidates: u32 = 10,
    /// `--match`: names whose part after `refs/tags/` (and with `all`, after
    /// `refs/heads/` or `refs/remotes/`) matches one of these globs.
    match: []const []const u8 = &.{},
    /// `--exclude`: names matching any of these are not used.
    exclude: []const []const u8 = &.{},
    /// `--first-parent`: follow only first parents in the search.
    first_parent: bool = false,
    /// `--always`: the abbreviated name when nothing describes the commit.
    always: bool = false,
    /// `--contains`: the nearest tag that contains the commit, as `git
    /// name-rev --peel-tag --name-only --no-undefined` names it.
    contains: bool = false,
    /// `--dirty=<mark>`: appended to a description of `HEAD` when the
    /// working tree differs from it. Only `head` reads it.
    dirty: ?[]const u8 = null,
    /// `--broken=<mark>`: appended instead when the working tree cannot be
    /// compared at all. Only `head` reads it.
    broken: ?[]const u8 = null,
    /// How `dirty` and `broken` look into a submodule: git's answer is
    /// `submodule.StatusProbe`'s, with `unset` as `untracked` and
    /// `unreadable` as `refused`. Without one a submodule is dirty when its
    /// `HEAD` is not the commit recorded, its content is not looked at and
    /// no ignore setting is read.
    submodules: ?*worktree.SubmoduleProbe = null,
    /// The filters a file whose stat changed is compared through. With none
    /// a file under a required filter cannot be compared, and the others are
    /// taken as they are. No hook runs here.
    grants: Grants,
    /// Where git's warnings go: a tag whose object calls itself by another
    /// name.
    warnings: ?*warning.Warnings = null,
    /// What an `@{<date>}` in the revision
    /// `describe` is given is read against; `null` refuses one with
    /// `error.DateNeedsClock`.
    clock: ?gitdate.Context = null,
};

/// Errors from describing.
pub const Error = error{
    /// No ref the options allow: `No names found, cannot describe anything.`
    NoNames,
    /// A tree nests deeper than `core.maxTreeDepth`.
    TreeTooDeep,
    /// `--exact-match` and no name is on the commit.
    NoExactMatch,
    /// Only lightweight tags reach the commit; `tags` would use them.
    NoAnnotatedTags,
    /// Nothing reaches the commit and `always` was not asked for.
    NoTags,
    /// The object is neither a commit nor a blob.
    NotCommitOrBlob,
    /// A blob no commit reachable from `HEAD` holds.
    BlobNotReachable,
    /// `HEAD` has no commit, and a blob is searched for from it.
    UnbornBranch,
    /// `long` and an `abbrev` of zero, which git refuses together.
    LongWithoutAbbrev,
    /// `contains` and no tag contains the commit.
    CannotDescribe,
    /// An annotated tag that cannot be read.
    TagUnavailable,
    /// A repository with no working tree has nothing to be dirty.
    BareRepository,
} || Allocator.Error || odb_mod.Error || object.ParseError || refs_mod.ReadError || repo_mod.Error ||
    rev_parse.Error || worktree.Error || error{ NotACommit, WalkTooLong, TagDepthExceeded } ||
    index_mod.ReadError;

const prio_head: u2 = 0;
const prio_lightweight: u2 = 1;
const prio_annotated: u2 = 2;

const TagInfo = struct {
    /// The name the tag object gives itself.
    name: []const u8,
    /// The tagger's date, zero when there is no tagger.
    date: i64,
    /// What the tag points at, not peeled.
    target: Oid,
};

const Name = struct {
    peeled: Oid,
    /// The ref's own value: a tag object for an annotated tag.
    oid: Oid,
    prio: u2,
    /// The ref's name less `refs/`, or less `refs/tags/` without `all`.
    path: []const u8,
    tag: ?TagInfo = null,
    name_checked: bool = false,
    misnamed: bool = false,
};

const Node = struct {
    parents: []const Oid = &.{},
    time: i64 = 0,
    parsed: bool = false,
    flags: u32 = 0,
};

const seen_flag: u32 = 1;

/// Describes commits and blobs of one repository with one set of options,
/// reading its refs once.
pub const Describer = struct {
    pub const Error = ErrorNamespace.Error;

    gpa: Allocator,
    arena: std.heap.ArenaAllocator,
    repo: *Repository,
    options: Options,
    abbrev: ?u32,
    names: Oid.Map(Name) = .empty,
    /// The names that are on commits, by commit: git's `commit_names`, made
    /// the first time a search needs it.
    on_commit: ?Oid.Map(*Name) = null,
    /// Every commit a search has read, for the next.
    parsed: Oid.Map(Parsed) = .empty,
    /// What the searches read commits through, once the first has opened it.
    reader: ?walk_commit.Reader = null,

    /// Read the refs the options allow.
    pub fn init(gpa: Allocator, io: Io, repo: *Repository, options_in: Options) Self.Error!Describer {
        var options = options_in;
        if (options.abbrev) |n| {
            if (n != 0 and n < abbrev_mod.minimum) options.abbrev = abbrev_mod.minimum;
            if (n > repo.objectFormat().hexLen()) options.abbrev = @intCast(repo.objectFormat().hexLen());
        }
        if (options.candidates > max_candidates) options.candidates = max_candidates;
        if (options.long and options.abbrev != null and options.abbrev.? == 0) return error.LongWithoutAbbrev;
        var d: Describer = .{ .gpa = gpa, .arena = .init(gpa), .repo = repo, .options = options, .abbrev = options.abbrev };
        errdefer d.deinit();
        if (!options.contains) {
            try d.loadNames(io);
            if (d.names.count() == 0 and !options.always) return error.NoNames;
        }
        return d;
    }

    /// Release everything.
    pub fn deinit(d: *Describer) void {
        if (d.on_commit) |*m| m.deinit(d.gpa);
        if (d.reader) |*reader| reader.deinit();
        d.parsed.deinit(d.gpa);
        d.names.deinit(d.gpa);
        d.arena.deinit();
        d.* = undefined;
    }

    fn commitReader(d: *Describer, io: Io) ErrorNamespace.Error!*const walk_commit.Reader {
        if (d.reader == null) d.reader = try walk_commit.Reader.open(io, d.repo.objectDatabase(), .database);
        return &d.reader.?;
    }

    /// `get_name`, over every ref git's `for_each_ref` would hand it.
    fn loadNames(d: *Describer, io: Io) ErrorNamespace.Error!void {
        const a = d.arena.allocator();
        const exclude = try compileAll(a, d.options.exclude);
        const match = try compileAll(a, d.options.match);
        const store = d.repo.refStore();
        var listing = try store.list(d.gpa, io, if (d.options.all) "refs/" else "refs/tags/");
        defer listing.deinit();
        for (listing.entries) |entry| {
            const refname = entry.name;
            var path_to_match: ?[]const u8 = null;
            var is_tag = false;
            if (std.mem.startsWith(u8, refname, "refs/tags/")) {
                is_tag = true;
                path_to_match = refname["refs/tags/".len..];
            } else if (d.options.all) {
                if (d.options.exclude.len != 0 or d.options.match.len != 0) {
                    if (std.mem.startsWith(u8, refname, "refs/heads/")) {
                        path_to_match = refname["refs/heads/".len..];
                    } else if (std.mem.startsWith(u8, refname, "refs/remotes/")) {
                        path_to_match = refname["refs/remotes/".len..];
                    } else continue;
                }
            } else continue;

            if (path_to_match) |p| {
                if (anyMatch(exclude, p)) continue;
                if (match.len != 0 and !anyMatch(match, p)) continue;
            }

            const oid = switch (entry.target) {
                .direct => |o| o,
                .symbolic => blk: {
                    const resolved = (try store.resolveUnbroken(d.gpa, io, refname)) orelse continue;
                    defer d.gpa.free(resolved.name);
                    break :blk resolved.oid;
                },
            };
            // A tag that does not peel names its own object, as git's does.
            const peeled = entry.peeled orelse (d.repo.objectDatabase().peelTo(io, oid, .any) catch |err| switch (err) {
                error.OutOfMemory, error.Canceled => |e| return e,
                else => oid,
            }).?;
            const annotated = !peeled.eql(oid);
            const prio: u2 = if (annotated) prio_annotated else if (is_tag) prio_lightweight else prio_head;
            const path = if (d.options.all) refname["refs/".len..] else refname["refs/tags/".len..];
            try d.addKnownName(a, io, path, peeled, prio, oid);
        }
    }

    /// `add_to_known_names` with `replace_name`.
    fn addKnownName(d: *Describer, a: Allocator, io: Io, path: []const u8, peeled: Oid, prio: u2, oid: Oid) ErrorNamespace.Error!void {
        const slot = try d.names.getOrPut(d.gpa, peeled);
        var tag: ?TagInfo = null;
        if (slot.found_existing) {
            const e = slot.value_ptr;
            if (e.prio >= prio) {
                if (!(e.prio == prio_annotated and prio == prio_annotated)) return;
                // Two annotated tags on one commit: the later tagger date.
                if (e.tag == null) e.tag = readTag(a, io, d.repo, e.oid) catch |err| switch (err) {
                    error.Canceled, error.OutOfMemory => |x| return x,
                    else => null,
                };
                if (e.tag != null) {
                    tag = readTag(a, io, d.repo, oid) catch |err| switch (err) {
                        error.Canceled, error.OutOfMemory => |x| return x,
                        else => return,
                    };
                    if (!(e.tag.?.date < tag.?.date)) return;
                }
            }
        }
        slot.value_ptr.* = .{
            .peeled = peeled,
            .oid = oid,
            .prio = prio,
            .path = try a.dupe(u8, path),
            .tag = tag,
        };
    }

    fn appendName(d: *Describer, io: Io, n: *Name, out: *std.ArrayList(u8)) ErrorNamespace.Error!void {
        const a = d.arena.allocator();
        if (n.prio == prio_annotated and n.tag == null) {
            n.tag = readTag(a, io, d.repo, n.oid) catch |err| return switch (err) {
                error.Canceled, error.OutOfMemory => |e| e,
                else => error.TagUnavailable,
            };
        }
        if (n.tag) |t| {
            if (!n.name_checked) {
                // git passes over the length of `tags/`, whatever the ref is
                // under; a path without that much is no tag's name
                const expected_name: ?[]const u8 = if (!d.options.all)
                    n.path
                else if (n.path.len >= "tags/".len)
                    n.path["tags/".len..]
                else
                    null;
                if (expected_name == null or !std.mem.eql(u8, t.name, expected_name.?)) {
                    n.misnamed = true;
                    if (d.options.warnings) |w| try w.add(.{ .tag_known_as = .{ .path = n.path, .name = t.name } });
                }
                n.name_checked = true;
            }
            if (d.options.all) try out.appendSlice(d.gpa, "tags/");
            try out.appendSlice(d.gpa, t.name);
        } else {
            try out.appendSlice(d.gpa, n.path);
        }
    }

    fn appendSuffix(d: *Describer, io: Io, depth: u32, oid: Oid, out: *std.ArrayList(u8)) ErrorNamespace.Error!void {
        var buf: [hash.max_hex_len]u8 = undefined;
        const short = try d.shortName(io, oid, &buf);
        try out.print(d.gpa, "-{d}-g{s}", .{ depth, short });
    }

    /// `repo_find_unique_abbrev` at the length asked for: zero is the
    /// whole name.
    fn shortName(d: *Describer, io: Io, oid: Oid, buf: *[hash.max_hex_len]u8) ErrorNamespace.Error![]const u8 {
        const len: usize = if (d.abbrev) |n| (if (n == 0) oid.kind.hexLen() else n) else abbrev_mod.defaultLength(d.repo.configuration(), d.repo.objectDatabase());
        return abbrev_mod.unique(io, d.repo.objectDatabase(), oid, len, buf);
    }

    /// The description of the object `oid` names: a commit (or a tag of
    /// one), or a blob. The result is the caller's.
    pub fn describe(d: *Describer, io: Io, oid: Oid) Self.Error![]u8 {
        return d.describeWithSuffix(io, oid, null);
    }

    fn describeWithSuffix(d: *Describer, io: Io, oid: Oid, suffix: ?[]const u8) ErrorNamespace.Error![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(d.gpa);
        const commit = peelToCommit(io, d.repo, oid) catch |err| switch (err) {
            error.NotACommit => null,
            else => |e| return e,
        };
        if (d.options.contains) {
            const c = commit orelse return error.NotACommit;
            try d.nameRev(io, c, &out);
            return out.toOwnedSlice(d.gpa);
        }
        if (commit) |c| {
            try d.describeCommit(io, c, suffix, &out);
        } else {
            const header = try d.repo.objectDatabase().readHeader(io, oid);
            if (header.type != .blob) return error.NotCommitOrBlob;
            try d.describeBlob(io, oid, &out);
        }
        return out.toOwnedSlice(d.gpa);
    }

    /// `describe_commit`.
    fn describeCommit(d: *Describer, io: Io, cmit: Oid, suffix: ?[]const u8, out: *std.ArrayList(u8)) ErrorNamespace.Error!void {
        if (d.names.getPtr(cmit)) |n| {
            if (d.options.tags or d.options.all or n.prio == prio_annotated) {
                try d.appendName(io, n, out);
                if (n.misnamed or d.options.long)
                    try d.appendSuffix(io, 0, if (n.tag) |t| t.target else cmit, out);
                if (suffix) |s| try out.appendSlice(d.gpa, s);
                return;
            }
        }
        if (d.options.candidates == 0) return error.NoExactMatch;

        var walk: Walk = .{ .gpa = d.gpa, .reader = try d.commitReader(io), .parsed = &d.parsed, .arena = d.arena.allocator() };
        defer walk.deinit();
        if (d.on_commit == null) {
            var map: Oid.Map(*Name) = .empty;
            errdefer map.deinit(d.gpa);
            var it = d.names.valueIterator();
            while (it.next()) |n| {
                // `peeled` is past every tag already: only its type is asked,
                // and one that cannot be read names nothing, as git's
                // `lookup_commit_reference_gently` answers.
                const header = d.repo.objectDatabase().readHeader(io, n.peeled) catch |err| switch (err) {
                    error.Canceled, error.OutOfMemory => |e| return e,
                    else => continue,
                };
                if (header.type != .commit) continue;
                try map.put(d.gpa, n.peeled, n);
            }
            d.on_commit = map;
        }
        const on_commit = &d.on_commit.?;

        const Possible = struct { name: *Name, depth: u32, found_order: u32, flag_within: u32 };
        var matches: [max_candidates]Possible = undefined;
        var match_cnt: u32 = 0;
        var annotated_cnt: u32 = 0;
        var unannotated_cnt: u32 = 0;
        var seen_commits: u64 = 0;
        var gave_up_on: ?Oid = null;

        (try walk.node(io, cmit)).flags = seen_flag;
        try walk.put(io, cmit);
        while (walk.get()) |c| {
            try io.checkCancel();
            seen_commits += 1;
            if (match_cnt == d.options.candidates or match_cnt == d.names.count()) {
                gave_up_on = c;
                break;
            }
            const cn = try walk.node(io, c);
            if (on_commit.get(c)) |n| {
                if (!d.options.tags and !d.options.all and n.prio < prio_annotated) {
                    unannotated_cnt += 1;
                } else if (match_cnt < d.options.candidates) {
                    match_cnt += 1;
                    const t = &matches[match_cnt - 1];
                    t.* = .{ .name = n, .depth = @intCast(seen_commits - 1), .flag_within = @as(u32, 1) << @intCast(match_cnt), .found_order = match_cnt };
                    cn.flags |= t.flag_within;
                    if (n.prio == prio_annotated) annotated_cnt += 1;
                }
            }
            for (matches[0..match_cnt]) |*t| {
                if (cn.flags & t.flag_within == 0) t.depth += 1;
            }
            if (annotated_cnt != 0 and walk.queue.items.len == 0) {
                var best_depth: u32 = std.math.maxInt(u32);
                var best_within: u32 = 0;
                for (matches[0..match_cnt]) |t| {
                    if (t.depth < best_depth) {
                        best_depth = t.depth;
                        best_within = t.flag_within;
                    } else if (t.depth == best_depth) {
                        best_within |= t.flag_within;
                    }
                }
                if (cn.flags & best_within == best_within) break;
            }
            const flags = cn.flags;
            for (cn.parents) |p| {
                const pn = try walk.node(io, p);
                if (pn.flags & seen_flag == 0) try walk.put(io, p);
                pn.flags |= flags;
                if (d.options.first_parent) break;
            }
        }

        if (match_cnt == 0) {
            if (d.options.always) {
                var buf: [hash.max_hex_len]u8 = undefined;
                try out.appendSlice(d.gpa, try d.shortName(io, cmit, &buf));
                if (suffix) |s| try out.appendSlice(d.gpa, s);
                return;
            }
            if (unannotated_cnt != 0) return error.NoAnnotatedTags;
            return error.NoTags;
        }

        std.sort.pdq(Possible, matches[0..match_cnt], {}, struct {
            fn lessThan(_: void, a: Possible, b: Possible) bool {
                if (a.depth != b.depth) return a.depth < b.depth;
                return a.found_order < b.found_order;
            }
        }.lessThan);

        if (gave_up_on) |g| try walk.put(io, g);
        try finishDepth(&walk, io, &matches[0].depth, matches[0].flag_within);

        try d.appendName(io, matches[0].name, out);
        if (matches[0].name.misnamed or d.abbrev == null or d.abbrev.? != 0)
            try d.appendSuffix(io, matches[0].depth, cmit, out);
        if (suffix) |s| try out.appendSlice(d.gpa, s);
    }

    /// `describe_blob`: the first commit, oldest first along `HEAD`'s
    /// history, whose tree holds the blob, and the path it is at there.
    fn describeBlob(d: *Describer, io: Io, blob: Oid, out: *std.ArrayList(u8)) ErrorNamespace.Error!void {
        const tip = (try d.repo.head(io)) orelse return error.UnbornBranch;
        defer d.gpa.free(tip.name);
        var walk: rev_walk.Walk = .init(d.gpa, d.repo.objectDatabase());
        defer walk.deinit();
        walk.reverse = true;
        try walk.push(tip.oid);
        var seen: Oid.Set = .empty;
        defer seen.deinit(d.gpa);
        var path: std.ArrayList(u8) = .empty;
        defer path.deinit(d.gpa);
        while (try walk.next(io)) |c| {
            const tree = try d.repo.commitTree(io, c.oid);
            path.clearRetainingCapacity();
            if (try findInTree(d, io, tree, blob, &seen, &path, 0)) {
                try d.describeCommit(io, c.oid, null, out);
                try out.append(d.gpa, ':');
                try out.appendSlice(d.gpa, path.items);
                return;
            }
        }
        return error.BlobNotReachable;
    }

    /// git's `name_rev` over the tip table, then `get_rev_name` for `cmit`.
    fn nameRev(d: *Describer, io: Io, cmit: Oid, out: *std.ArrayList(u8)) ErrorNamespace.Error!void {
        var nr: NameRev = .{ .gpa = d.gpa, .arena = .init(d.gpa), .repo = d.repo, .reader = try d.commitReader(io) };
        defer nr.deinit();
        try nr.setCutoff(io, cmit);
        try nr.loadTips(io, d.options);
        try nr.nameTips(io);
        if (nr.names.get(cmit)) |n| {
            return n.label.append(d.gpa, n.generation, out);
        }
        if (d.options.always) {
            var buf: [hash.max_hex_len]u8 = undefined;
            const len = abbrev_mod.defaultLength(d.repo.configuration(), d.repo.objectDatabase());
            try out.appendSlice(d.gpa, try abbrev_mod.unique(io, d.repo.objectDatabase(), cmit, len, &buf));
            return;
        }
        return error.CannotDescribe;
    }
};

/// The description of what `rev` names, as `git describe <rev>` prints it
/// without its newline. The result is the caller's.
pub fn describe(gpa: Allocator, io: Io, repo: *Repository, rev: []const u8, options: Options) Self.Error![]u8 {
    const oid = try rev_parse.resolve(gpa, io, repo.revisionSource(), rev, .{ .clock = options.clock });
    var d = try Describer.init(gpa, io, repo, options);
    defer d.deinit();
    return d.describe(io, oid);
}

/// `git describe` with no revision: `HEAD`, with `dirty` or `broken`
/// appended as the working tree says. The result is the caller's.
pub fn head(gpa: Allocator, io: Io, repo: *Repository, options: Options) Self.Error![]u8 {
    var d = try Describer.init(gpa, io, repo, options);
    defer d.deinit();
    const resolved = (try repo.head(io)) orelse return error.BadRevision;
    gpa.free(resolved.name);
    if (options.contains) return d.describe(io, resolved.oid);
    var suffix: ?[]const u8 = null;
    if (options.broken) |broken| {
        const dirty_mark = options.dirty orelse "-dirty";
        suffix = if (isDirty(gpa, io, repo, resolved.oid, options)) |dirty| (if (dirty) dirty_mark else null) else |err| switch (err) {
            error.OutOfMemory, error.Canceled => |e| return e,
            else => broken,
        };
    } else if (options.dirty) |dirty_mark| {
        if (try isDirty(gpa, io, repo, resolved.oid, options)) suffix = dirty_mark;
    }
    return d.describeWithSuffix(io, resolved.oid, suffix);
}

/// Whether the index or the working tree differs from `HEAD`'s tree,
/// untracked files aside: `git diff-index --quiet HEAD`. git stops at the
/// first path that differs, so a submodule it cannot read is an error only
/// when no path before it does.
fn isDirty(gpa: Allocator, io: Io, repo: *Repository, head_oid: Oid, options: Options) Error!bool {
    const wt = repo.workDirectory() orelse return error.BareRepository;
    var index = try repo.openIndex(io);
    defer index.deinit();
    var state = try repo.loadWorktree(io, .{ .filters = options.grants.filters });
    defer state.deinit(io);
    var submodules: Submodules = .init(gpa, wt, options.submodules);
    defer submodules.deinit();
    var status = try worktree.status(gpa, io, wt, .{ .index = &index, .db = repo.objectDatabase() }, .{
        .rules = state.rules(),
        .head_tree = try repo.commitTree(io, head_oid),
        .untracked = .no,
        .submodules = &submodules.interface,
        .programs = options.grants.programs,
    });
    defer status.deinit();
    const unreadable = submodules.unreadable orelse return !status.isClean();
    for (status.entries) |entry| {
        if (!std.mem.lessThan(u8, entry.path, unreadable)) break;
        if (entry.conflicted or entry.staged != .unmodified) return true;
        switch (entry.unstaged) {
            .unmodified, .untracked, .ignored => {},
            else => return true,
        }
    }
    return error.SubmoduleUnreadable;
}

/// What a status asks about each submodule: the caller's probe, or whether
/// its `HEAD` moved. One that cannot be read is remembered and the status
/// goes on.
const Submodules = struct {
    gpa: Allocator,
    wt: aegis.own.Unowned(Io.Dir),
    asked: ?*worktree.SubmoduleProbe,
    /// The first submodule, by path, that could not be read.
    unreadable: ?[]u8 = null,
    interface: worktree.SubmoduleProbe,

    fn init(gpa: Allocator, wt: Io.Dir, asked: ?*worktree.SubmoduleProbe) Submodules {
        return .{
            .gpa = gpa,
            .wt = .of(wt),
            .asked = asked,
            .interface = .{ .vtable = &.{ .inspect = inspect }, .ignore_staged = if (asked) |probe| probe.ignore_staged else false },
        };
    }

    fn deinit(s: *Submodules) void {
        if (s.unreadable) |path| s.gpa.free(path);
        s.* = undefined;
    }

    fn inspect(interface: *worktree.SubmoduleProbe, io: Io, path: []const u8, recorded: Oid) worktree.Error!worktree.SubmoduleState {
        const s: *Submodules = @fieldParentPtr("interface", interface);
        if (s.asked) |probe| return probe.inspect(io, path, recorded) catch |err| switch (err) {
            error.SubmoduleUnreadable => return s.passOver(path),
            else => |e| return e,
        };
        if (try gitlink.isBroken(s.gpa, io, s.wt.get(), path)) return s.passOver(path);
        const checked_out = (try gitlink.head(s.gpa, io, s.wt.get(), path)) orelse return .{};
        return .{ .new_commits = !checked_out.eql(recorded) };
    }

    fn passOver(s: *Submodules, path: []const u8) Allocator.Error!worktree.SubmoduleState {
        if (s.unreadable) |first| if (!std.mem.lessThan(u8, path, first)) return .{};
        const kept = try s.gpa.dupe(u8, path);
        if (s.unreadable) |later| s.gpa.free(later);
        s.unreadable = kept;
        return .{};
    }
};

/// `patterns` compiled in `a`, which holds them: every ref is asked of
/// them. git matches them without `WM_PATHNAME`, so a `*` crosses `/`.
fn compileAll(a: Allocator, patterns: []const []const u8) Allocator.Error![]const glob_mod.Glob {
    const globs = try a.alloc(glob_mod.Glob, patterns.len);
    for (patterns, globs) |p, *glob| glob.* = try .compile(a, p, .{ .pathname = false });
    return globs;
}

fn anyMatch(globs: []const glob_mod.Glob, text: []const u8) bool {
    for (globs) |*glob| if (glob.matches(text)) return true;
    return false;
}

/// `lookup_commit_reference_gently`: the commit `oid` is, or peels to.
fn peelToCommit(io: Io, repo: *Repository, oid: Oid) Error!Oid {
    const peeled = repo.objectDatabase().peelTo(io, oid, .commit) catch |err| switch (err) {
        error.ObjectNotFound => return error.NotACommit,
        else => |e| return e,
    };
    return peeled orelse error.NotACommit;
}

fn readTag(a: Allocator, io: Io, repo: *Repository, oid: Oid) Error!TagInfo {
    const found = try repo.objectDatabase().read(io, oid);
    defer repo.objectDatabase().allocator().free(found.bytes);
    if (found.type != .tag) return error.UnexpectedObjectType;
    var tag = try object.Tag.parse(repo.allocator(), repo.objectFormat(), found.bytes);
    defer tag.deinit();
    return .{
        .name = try a.dupe(u8, tag.name),
        .date = if (tag.tagger) |t| t.when_secs else 0,
        .target = tag.target,
    };
}

/// git's commit-date priority queue over the commits of one search, each
/// with its flags.
/// A commit's parents and date, kept for every search a describer makes, as
/// git's parsed commits are.
const Parsed = struct { parents: []const Oid, time: i64 };

const Walk = struct {
    gpa: Allocator,
    reader: *const walk_commit.Reader,
    /// Commits read by earlier searches, and where new ones' parents go.
    parsed: *Oid.Map(Parsed),
    arena: Allocator,
    nodes: Oid.Map(*Node) = .empty,
    queue: std.PriorityQueue(Queued, void, Queued.newerFirst) = .empty,
    counter: u64 = 0,

    const Queued = struct {
        oid: Oid,
        time: i64,
        ctr: u64,
        fn newerFirst(_: void, a: Queued, b: Queued) std.math.Order {
            if (a.time != b.time) return std.math.order(b.time, a.time);
            return std.math.order(a.ctr, b.ctr);
        }
    };

    fn deinit(w: *Walk) void {
        var it = w.nodes.valueIterator();
        while (it.next()) |n| w.gpa.destroy(n.*);
        w.nodes.deinit(w.gpa);
        w.queue.deinit(w.gpa);
        w.* = undefined;
    }

    fn node(w: *Walk, io: Io, oid: Oid) Error!*Node {
        const slot = try w.nodes.getOrPut(w.gpa, oid);
        if (!slot.found_existing) {
            errdefer _ = w.nodes.remove(oid);
            slot.value_ptr.* = try w.gpa.create(Node);
            slot.value_ptr.*.* = .{};
        }
        const n = slot.value_ptr.*;
        if (!n.parsed) {
            const known = try w.parsed.getOrPut(w.gpa, oid);
            if (!known.found_existing) {
                errdefer _ = w.parsed.remove(oid);
                const followed = try w.reader.read(w.gpa, io, oid);
                defer w.gpa.free(followed.parents);
                known.value_ptr.* = .{ .parents = try w.arena.dupe(Oid, followed.parents), .time = followed.time };
            }
            n.parents = known.value_ptr.parents;
            n.time = known.value_ptr.time;
            n.parsed = true;
        }
        return n;
    }

    fn put(w: *Walk, io: Io, oid: Oid) Error!void {
        const n = try w.node(io, oid);
        try w.queue.push(w.gpa, .{ .oid = oid, .time = n.time, .ctr = w.counter });
        w.counter += 1;
    }

    fn get(w: *Walk) ?Oid {
        const q = w.queue.pop() orelse return null;
        return q.oid;
    }
};

/// `finish_depth_computation`: walk on from where the search stopped,
/// counting the commits the best candidate does not reach, until every
/// commit left is one it does.
fn finishDepth(w: *Walk, io: Io, depth: *u32, within: u32) Error!void {
    var unflagged: Oid.Set = .empty;
    defer unflagged.deinit(w.gpa);
    for (w.queue.items) |q| {
        if ((try w.node(io, q.oid)).flags & within == 0) try unflagged.put(w.gpa, q.oid, {});
    }
    while (w.get()) |c| {
        try io.checkCancel();
        const cn = try w.node(io, c);
        if (cn.flags & within != 0) {
            if (unflagged.count() == 0) break;
        } else {
            _ = unflagged.remove(c);
            depth.* += 1;
        }
        const flags = cn.flags;
        for (cn.parents) |p| {
            const pn = try w.node(io, p);
            const seen = pn.flags & seen_flag != 0;
            if (!seen) try w.put(io, p);
            const before = pn.flags & within != 0;
            pn.flags |= flags;
            const after = pn.flags & within != 0;
            if (!seen and !after) try unflagged.put(w.gpa, p, {});
            if (seen and !before and after) _ = unflagged.remove(p);
        }
    }
}

/// `traverse_commit_list`'s tree walk for one commit: entries in tree
/// order, a subtree as it is met, nothing seen in an earlier commit again.
fn findInTree(d: *Describer, io: Io, tree: Oid, blob: Oid, seen: *Oid.Set, path: *std.ArrayList(u8), depth: u32) Error!bool {
    if (depth > d.repo.objectDatabase().maxTreeDepth()) return error.TreeTooDeep;
    if ((try seen.getOrPut(d.gpa, tree)).found_existing) return false;
    const found = try d.repo.objectDatabase().read(io, tree);
    defer d.repo.objectDatabase().allocator().free(found.bytes);
    var it = object.Tree.parse(d.repo.objectFormat(), found.bytes).iterate();
    while (try it.next()) |entry| {
        const base = path.items.len;
        switch (entry.mode) {
            .tree => {
                try path.appendSlice(d.gpa, entry.name);
                try path.append(d.gpa, '/');
                if (try findInTree(d, io, entry.oid, blob, seen, path, depth + 1)) return true;
            },
            .gitlink => {},
            else => {
                if ((try seen.getOrPut(d.gpa, entry.oid)).found_existing) continue;
                if (entry.oid.eql(blob)) {
                    try path.appendSlice(d.gpa, entry.name);
                    return true;
                }
            },
        }
        path.shrinkRetainingCapacity(base);
    }
    return false;
}

/// `git name-rev`: every commit named after the best tip that reaches it.
const NameRev = struct {
    gpa: Allocator,
    arena: std.heap.ArenaAllocator,
    repo: *Repository,
    reader: *const walk_commit.Reader,
    names: Oid.Map(RevName) = .empty,
    commits: Oid.Map(walk_commit.Followed) = .empty,
    tips: std.ArrayList(Tip) = .empty,
    /// The generation of the commit asked about, where a commit-graph gives
    /// it: a commit of a lower one does not reach it, and is not named.
    least_generation: ?u64 = null,
    /// The date below which commits are not named, a day before the commit
    /// asked about, where no commit-graph holds that commit.
    cutoff: ?i64 = null,

    const merge_traversal_weight: u64 = 65535;

    const RevName = struct {
        label: *const Label,
        taggerdate: i64,
        generation: u32,
        /// Steps from the tip, a second parent `merge_traversal_weight` of
        /// them: no history is long enough to fill it.
        distance: u64,
        from_tag: bool,
    };

    /// The name first parents are counted from: a tip, or the later parent
    /// of a commit named after another label. Each holds its own step and
    /// no more, so names cost what the commits do, however many merges one
    /// is behind.
    const Label = union(enum) {
        tip: struct { name: []const u8, deref: bool },
        parent: struct { of: *const Label, generation: u32, number: usize },

        /// The name of the commit `generation` first parents behind it.
        fn append(label: *const Label, gpa: Allocator, generation: u32, out: *std.ArrayList(u8)) Allocator.Error!void {
            var steps: std.ArrayList(*const Label) = .empty;
            defer steps.deinit(gpa);
            var at = label;
            const tip = while (true) switch (at.*) {
                .tip => |t| break t,
                .parent => |p| {
                    try steps.append(gpa, at);
                    at = p.of;
                },
            };
            try out.appendSlice(gpa, tip.name);
            // git's `^0` says the tip is the tag's commit, and goes once
            // the name says more
            if (tip.deref and steps.items.len == 0 and generation == 0) try out.appendSlice(gpa, "^0");
            while (steps.pop()) |step| {
                if (step.parent.generation > 0) try out.print(gpa, "~{d}", .{step.parent.generation});
                try out.print(gpa, "^{d}", .{step.parent.number});
            }
            if (generation > 0) try out.print(gpa, "~{d}", .{generation});
        }
    };

    const Tip = struct {
        refname: []const u8,
        commit: ?Oid,
        taggerdate: i64,
        from_tag: bool,
        deref: bool,
    };

    fn deinit(nr: *NameRev) void {
        var it = nr.commits.valueIterator();
        while (it.next()) |n| nr.gpa.free(n.parents);
        nr.commits.deinit(nr.gpa);
        nr.names.deinit(nr.gpa);
        nr.tips.deinit(nr.gpa);
        nr.arena.deinit();
        nr.* = undefined;
    }

    fn commit(nr: *NameRev, io: Io, oid: Oid) Error!*const walk_commit.Followed {
        const slot = try nr.commits.getOrPut(nr.gpa, oid);
        if (!slot.found_existing) {
            errdefer _ = nr.commits.remove(oid);
            slot.value_ptr.* = try nr.reader.read(nr.gpa, io, oid);
        }
        return slot.value_ptr;
    }

    /// `set_commit_cutoff`: by generation where the graph holds the commit,
    /// and by date where none does.
    fn setCutoff(nr: *NameRev, io: Io, cmit: Oid) Error!void {
        const asked = try nr.commit(io, cmit);
        if (!asked.in_graph) {
            nr.cutoff = asked.time -| 86400;
        } else if (nr.reader.hasGenerations()) nr.least_generation = asked.generation;
    }

    /// `commit_is_before_cutoff`. A commit past the graph has no generation
    /// yet, and is above every one that has.
    fn beforeCutoff(nr: *NameRev, io: Io, oid: Oid) Error!bool {
        const found = try nr.commit(io, oid);
        if (nr.least_generation) |least| return (found.generation orelse return false) < least;
        return if (nr.cutoff) |cutoff| found.time < cutoff else false;
    }

    /// `name_ref` over every ref, as `describe --contains` calls name-rev.
    fn loadTips(nr: *NameRev, io: Io, options: Options) Error!void {
        const a = nr.arena.allocator();
        const tags_only = !options.all;
        var filters: std.ArrayList(glob_mod.Glob) = .empty;
        var excludes: std.ArrayList(glob_mod.Glob) = .empty;
        const prefixes: []const []const u8 = if (options.all) &.{ "refs/tags/", "refs/heads/", "refs/remotes/" } else &.{"refs/tags/"};
        for (prefixes) |prefix| {
            for (options.match) |m| try filters.append(a, try .compile(a, try std.mem.concat(a, u8, &.{ prefix, m }), .{ .pathname = false }));
            for (options.exclude) |m| try excludes.append(a, try .compile(a, try std.mem.concat(a, u8, &.{ prefix, m }), .{ .pathname = false }));
        }
        const store = nr.repo.refStore();
        var listing = try store.list(nr.gpa, io, "refs/");
        defer listing.deinit();
        for (listing.entries) |entry| {
            const refname = entry.name;
            var can_abbreviate = tags_only; // and `--name-only`
            if (tags_only and !std.mem.startsWith(u8, refname, "refs/tags/")) continue;
            var excluded = false;
            for (excludes.items) |*f| {
                if (subpathMatches(refname, f) != null) excluded = true;
            }
            if (excluded) continue;
            if (filters.items.len != 0) {
                var matched = false;
                for (filters.items) |*f| {
                    if (subpathMatches(refname, f)) |at| {
                        matched = true;
                        if (at != 0) can_abbreviate = true;
                    }
                }
                if (!matched) continue;
            }
            const oid = switch (entry.target) {
                .direct => |o| o,
                .symbolic => blk: {
                    const resolved = (try store.resolveUnbroken(nr.gpa, io, refname)) orelse continue;
                    defer nr.gpa.free(resolved.name);
                    break :blk resolved.oid;
                },
            };
            var current = oid;
            var deref = false;
            var taggerdate: ?i64 = null;
            var kind: ?object.Type = null;
            var depth: u8 = 0;
            while (depth < 16) : (depth += 1) {
                const header = nr.repo.objectDatabase().readHeader(io, current) catch |err| switch (err) {
                    error.Canceled, error.OutOfMemory => |e| return e,
                    else => break,
                };
                kind = header.type;
                if (header.type != .tag) break;
                const tag = readTag(a, io, nr.repo, current) catch |err| switch (err) {
                    error.Canceled, error.OutOfMemory => |e| return e,
                    else => {
                        kind = null;
                        break;
                    },
                };
                current = tag.target;
                deref = true;
                taggerdate = tag.date;
            }
            var tip: Tip = .{ .refname = undefined, .commit = null, .taggerdate = taggerdate orelse std.math.maxInt(i64), .from_tag = false, .deref = deref };
            if (kind != null and kind.? == .commit) {
                tip.commit = current;
                tip.from_tag = std.mem.startsWith(u8, refname, "refs/tags/");
                if (taggerdate == null) tip.taggerdate = (try nr.commit(io, current)).time;
            }
            tip.refname = if (can_abbreviate)
                try shortenUnambiguous(a, io, store, refname)
            else if (std.mem.startsWith(u8, refname, "refs/heads/"))
                try a.dupe(u8, refname["refs/heads/".len..])
            else
                try a.dupe(u8, refname["refs/".len..]);
            try nr.tips.append(nr.gpa, tip);
        }
    }

    /// `name_tips`: the better tips first -- tags before other refs, then
    /// the older -- so worse names spread less.
    fn nameTips(nr: *NameRev, io: Io) Error!void {
        try sorting.stable(Tip, nr.gpa, nr.tips.items, {}, struct {
            fn lessThan(_: void, a: Tip, b: Tip) bool {
                if (a.from_tag != b.from_tag) return a.from_tag;
                return a.taggerdate < b.taggerdate;
            }
        }.lessThan);
        for (nr.tips.items) |tip| {
            const c = tip.commit orelse continue;
            try nr.nameRev(io, c, tip.refname, tip.taggerdate, tip.from_tag, tip.deref);
        }
    }

    fn effectiveDistance(distance: u64, generation: u32) u64 {
        return distance + (if (generation > 0) merge_traversal_weight else 0);
    }

    /// git's `is_better_name` and `create_or_update_name`: whether `name` is
    /// the one for `oid`, which has none or a worse one.
    fn takes(nr: *const NameRev, oid: Oid, name: RevName) bool {
        const has = nr.names.get(oid) orelse return true;
        const has_distance = effectiveDistance(has.distance, has.generation);
        const new_distance = effectiveDistance(name.distance, name.generation);
        if (name.from_tag and has.from_tag) return has_distance > new_distance;
        if (has.from_tag != name.from_tag) return name.from_tag;
        if (has_distance != new_distance) return has_distance > new_distance;
        return has.taggerdate > name.taggerdate;
    }

    /// `name_rev`: depth first from the tip, first parents first.
    fn nameRev(nr: *NameRev, io: Io, start: Oid, tip_name: []const u8, taggerdate: i64, from_tag: bool, deref: bool) Error!void {
        const a = nr.arena.allocator();
        if (try nr.beforeCutoff(io, start)) return;
        const tip = try a.create(Label);
        tip.* = .{ .tip = .{ .name = tip_name, .deref = deref } };
        const start_name: RevName = .{ .label = tip, .taggerdate = taggerdate, .generation = 0, .distance = 0, .from_tag = from_tag };
        if (!nr.takes(start, start_name)) return;
        try nr.names.put(nr.gpa, start, start_name);

        var stack: std.ArrayList(Oid) = .empty;
        defer stack.deinit(nr.gpa);
        var to_queue: std.ArrayList(Oid) = .empty;
        defer to_queue.deinit(nr.gpa);
        try stack.append(nr.gpa, start);
        while (stack.pop()) |c| {
            try io.checkCancel();
            const name = nr.names.get(c).?;
            to_queue.clearRetainingCapacity();
            const parents = (try nr.commit(io, c)).parents;
            for (parents, 1..) |parent, number| {
                if (try nr.beforeCutoff(io, parent)) continue;
                var parent_name = name;
                if (number > 1) {
                    parent_name.generation = 0;
                    parent_name.distance += merge_traversal_weight;
                } else {
                    parent_name.generation += 1;
                    parent_name.distance += 1;
                }
                if (!nr.takes(parent, parent_name)) continue;
                if (number > 1) {
                    const label = try a.create(Label);
                    label.* = .{ .parent = .{ .of = name.label, .generation = name.generation, .number = number } };
                    parent_name.label = label;
                }
                try nr.names.put(nr.gpa, parent, parent_name);
                try to_queue.append(nr.gpa, parent);
            }
            // The first parent must come out of the stack first.
            while (to_queue.pop()) |p| try stack.append(nr.gpa, p);
        }
    }
};

/// `subpath_matches`: where in `path` -- at its start or after a `/` --
/// `pattern` matches the rest, or `null`.
fn subpathMatches(path: []const u8, pattern: *const glob_mod.Glob) ?usize {
    var at: usize = 0;
    while (true) {
        if (pattern.matches(path[at..])) return at;
        const slash = std.mem.findScalarPos(u8, path, at, '/') orelse return null;
        at = slash + 1;
    }
}

/// `refs_shorten_unambiguous_ref`, not strict: the shortest form of
/// `refname` that no rule before the one it matches resolves to another
/// ref.
fn shortenUnambiguous(a: Allocator, io: Io, store: *refs_mod.Store, refname: []const u8) Error![]const u8 {
    const rules = [_][2][]const u8{
        .{ "", "" },
        .{ "refs/", "" },
        .{ "refs/tags/", "" },
        .{ "refs/heads/", "" },
        .{ "refs/remotes/", "" },
        .{ "refs/remotes/", "/HEAD" },
    };
    var i: usize = rules.len - 1;
    while (i > 0) : (i -= 1) {
        const rule = rules[i];
        if (!std.mem.startsWith(u8, refname, rule[0]) or !std.mem.endsWith(u8, refname, rule[1])) continue;
        if (refname.len <= rule[0].len + rule[1].len) continue;
        const short = refname[rule[0].len .. refname.len - rule[1].len];
        var ambiguous = false;
        for (rules[0..i]) |other| {
            const candidate = try std.mem.concat(a, u8, &.{ other[0], short, other[1] });
            const found = store.read(a, io, candidate) catch |err| switch (err) {
                error.OutOfMemory, error.Canceled => |e| return e,
                else => null,
            };
            if (found) |_| {
                ambiguous = true;
                break;
            }
        }
        if (!ambiguous) return a.dupe(u8, short);
    }
    return a.dupe(u8, refname);
}

const testgit = @import("../testing/git.zig");
const shakedown = @import("shakedown");

/// A history with merges, a clock skew, annotated and lightweight tags,
/// two annotated tags on one commit, a tag that calls itself by another
/// name, a tag of a tree and a branch of its own: what `describe` is asked
/// about below.
const Fixture = struct {
    env: std.process.Environ.Map,
    r: testgit.Repo,
    /// `label=<hex>` for every commit.
    commits: std.ArrayList([2][]const u8) = .empty,

    fn init(gpa: Allocator, io: Io, f: *Fixture) !void {
        f.env = try testgit.datedEnv(gpa, base);
        errdefer f.env.deinit();
        f.r = try testgit.Repo.init(gpa, io, &.{});
        f.r.environ = &f.env;
        f.commits = .empty;
        errdefer {
            for (f.commits.items) |c| {
                gpa.free(c[0]);
                gpa.free(c[1]);
            }
            f.commits.deinit(gpa);
            f.r.deinit();
        }
        try f.commit(io, "c1", 1000);
        try f.tagAt(io, &.{ "tag", "-a", "-m", "zero one", "v0.1" }, 1000);
        try f.commit(io, "c2", 2000);
        try f.r.exec(io, &.{ "checkout", "-q", "-b", "side" });
        try f.commit(io, "s1", 2500);
        try f.commit(io, "s2", 2600);
        try f.r.exec(io, &.{ "tag", "light-side" });
        try f.r.exec(io, &.{ "checkout", "-q", "main" });
        try f.commit(io, "c3", 3000);
        try f.tagAt(io, &.{ "tag", "-a", "-m", "zero two", "v0.2" }, 3000);
        try testgit.setDate(&f.env, base + 4000);
        try f.r.exec(io, &.{ "merge", "-q", "--no-ff", "-m", "c4", "side" });
        try f.label(io, "c4");
        try f.commit(io, "c5", 5000);
        try f.r.exec(io, &.{ "tag", "lw5" });
        try f.commit(io, "c6", 6000);
        try f.tagAt(io, &.{ "tag", "-a", "-m", "rc", "v1.0-rc" }, 5900);
        try f.tagAt(io, &.{ "tag", "-a", "-m", "one", "v1.0" }, 6100);
        try f.commit(io, "c7", 7000);
        try f.tagAt(io, &.{ "tag", "-a", "-m", "real", "real", "HEAD~6" }, 7000);
        const real = try f.r.line(io, &.{ "rev-parse", "refs/tags/real" });
        defer gpa.free(real);
        try f.r.exec(io, &.{ "update-ref", "refs/tags/alias", real });
        try f.r.exec(io, &.{ "tag", "-d", "real" });
        try f.tagAt(io, &.{ "tag", "-a", "-m", "a tree", "treetag", "HEAD^{tree}" }, 7000);
        // A commit dated before its parent.
        try f.commit(io, "c8", 1500);
        try f.r.exec(io, &.{ "checkout", "-q", "-b", "topic", "HEAD~3" });
        try f.commit(io, "t1", 8000);
        try f.r.exec(io, &.{ "checkout", "-q", "main" });
    }

    const base: i64 = 1_700_000_000;

    fn deinit(f: *Fixture, gpa: Allocator) void {
        for (f.commits.items) |c| {
            gpa.free(c[0]);
            gpa.free(c[1]);
        }
        f.commits.deinit(gpa);
        f.r.deinit();
        f.env.deinit();
        f.* = undefined;
    }

    fn commit(f: *Fixture, io: Io, name: []const u8, when: i64) !void {
        try testgit.setDate(&f.env, base + when);
        try f.r.writeFile(io, name, name);
        try f.r.exec(io, &.{ "add", name });
        try f.r.exec(io, &.{ "commit", "-q", "-m", name });
        try f.label(io, name);
    }

    fn label(f: *Fixture, io: Io, name: []const u8) !void {
        const hex = try f.r.line(io, &.{ "rev-parse", "HEAD" });
        try f.commits.append(f.r.gpa, .{ try f.r.gpa.dupe(u8, name), hex });
    }

    fn tagAt(f: *Fixture, io: Io, args: []const []const u8, when: i64) !void {
        try testgit.setDate(&f.env, base + when);
        try f.r.exec(io, args);
    }
};

/// What git prints, or `<failed>`.
fn gitSays(gpa: Allocator, io: Io, r: *testgit.Repo, args: []const []const u8) ![]u8 {
    r.report_failures = false;
    defer r.report_failures = true;
    return r.run(io, args) catch |err| switch (err) {
        error.GitFailed => gpa.dupe(u8, "<failed>"),
        else => |e| e,
    };
}

fn relicSays(gpa: Allocator, io: Io, repo: *Repository, rev: []const u8, options: Options) ![]u8 {
    const text = describe(gpa, io, repo, rev, options) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return gpa.dupe(u8, "<failed>"),
    };
    defer gpa.free(text);
    return gpa.print("{s}\n", .{text});
}

test "describe names every commit as git describe does, under every option" {
    // git 2.48 stops the search earlier than older gits; this is its search.
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var f: Fixture = undefined;
    try Fixture.init(gpa, io, &f);
    defer f.deinit(gpa);
    var repo = try Repository.open(gpa, io, f.r.dir, .{});
    defer repo.deinit(io);

    const Case = struct { args: []const []const u8, options: Options };
    const cases = [_]Case{
        .{ .args = &.{}, .options = .{ .grants = .none } },
        .{ .args = &.{"--tags"}, .options = .{ .tags = true, .grants = .none } },
        .{ .args = &.{"--all"}, .options = .{ .all = true, .grants = .none } },
        .{ .args = &.{"--long"}, .options = .{ .long = true, .grants = .none } },
        .{ .args = &.{"--abbrev=0"}, .options = .{ .abbrev = 0, .grants = .none } },
        .{ .args = &.{"--abbrev=12"}, .options = .{ .abbrev = 12, .grants = .none } },
        .{ .args = &.{"--abbrev=2"}, .options = .{ .abbrev = 2, .grants = .none } },
        .{ .args = &.{"--candidates=1"}, .options = .{ .candidates = 1, .grants = .none } },
        .{ .args = &.{ "--candidates=2", "--tags" }, .options = .{ .candidates = 2, .tags = true, .grants = .none } },
        .{ .args = &.{"--exact-match"}, .options = .{ .candidates = 0, .grants = .none } },
        .{ .args = &.{ "--exact-match", "--tags" }, .options = .{ .candidates = 0, .tags = true, .grants = .none } },
        .{ .args = &.{ "--match", "v0*" }, .options = .{ .match = &.{"v0*"}, .grants = .none } },
        .{ .args = &.{ "--exclude", "v1*", "--tags" }, .options = .{ .exclude = &.{"v1*"}, .tags = true, .grants = .none } },
        .{ .args = &.{ "--all", "--match", "s*" }, .options = .{ .all = true, .match = &.{"s*"}, .grants = .none } },
        .{ .args = &.{"--first-parent"}, .options = .{ .first_parent = true, .grants = .none } },
        .{ .args = &.{ "--first-parent", "--tags" }, .options = .{ .first_parent = true, .tags = true, .grants = .none } },
        .{ .args = &.{ "--match", "none*", "--always" }, .options = .{ .match = &.{"none*"}, .always = true, .grants = .none } },
        .{ .args = &.{ "--match", "none*" }, .options = .{ .match = &.{"none*"}, .grants = .none } },
        .{ .args = &.{ "--long", "--abbrev=0" }, .options = .{ .long = true, .abbrev = 0, .grants = .none } },
        .{ .args = &.{"--contains"}, .options = .{ .contains = true, .grants = .none } },
        .{ .args = &.{ "--contains", "--all" }, .options = .{ .contains = true, .all = true, .grants = .none } },
        .{ .args = &.{ "--contains", "--match", "v0*" }, .options = .{ .contains = true, .match = &.{"v0*"}, .grants = .none } },
        .{ .args = &.{ "--contains", "--always", "--exclude", "v*" }, .options = .{ .contains = true, .always = true, .exclude = &.{"v*"}, .grants = .none } },
    };
    for (cases) |case| {
        for (f.commits.items) |c| {
            var args: std.ArrayList([]const u8) = .empty;
            defer args.deinit(gpa);
            try args.append(gpa, "describe");
            try args.appendSlice(gpa, case.args);
            try args.append(gpa, c[1]);
            const expected = try gitSays(gpa, io, &f.r, args.items);
            defer gpa.free(expected);
            const got = try relicSays(gpa, io, &repo, c[1], case.options);
            defer gpa.free(got);
            std.testing.expectEqualStrings(expected, got) catch |err| {
                std.debug.print("git describe {any} {s} differs\n", .{ case.args, c[0] });
                return err;
            };
        }
    }
}

test "describe's --match and --exclude cross a slash, as git's wildmatch without WM_PATHNAME does" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var r = try testgit.Repo.init(gpa, io, &.{});
    defer r.deinit();
    try r.writeFile(io, "a", "a");
    try r.exec(io, &.{ "add", "a" });
    try r.exec(io, &.{ "commit", "-q", "-m", "a" });
    try r.exec(io, &.{ "tag", "-a", "-m", "release", "rel/1.0" });
    try r.writeFile(io, "b", "b");
    try r.exec(io, &.{ "add", "b" });
    try r.exec(io, &.{ "commit", "-q", "-m", "b" });
    try r.exec(io, &.{ "tag", "-a", "-m", "other", "zz" });
    var repo = try Repository.open(gpa, io, r.dir, .{});
    defer repo.deinit(io);
    const Case = struct { args: []const []const u8, rev: []const u8, options: Options };
    for ([_]Case{
        .{ .args = &.{ "--match", "rel*" }, .rev = "HEAD", .options = .{ .match = &.{"rel*"}, .grants = .none } },
        .{ .args = &.{ "--exclude", "rel*" }, .rev = "HEAD~1", .options = .{ .exclude = &.{"rel*"}, .grants = .none } },
        .{ .args = &.{ "--contains", "--match", "rel*" }, .rev = "HEAD~1", .options = .{ .contains = true, .match = &.{"rel*"}, .grants = .none } },
        .{ .args = &.{ "--contains", "--exclude", "rel*" }, .rev = "HEAD~1", .options = .{ .contains = true, .exclude = &.{"rel*"}, .grants = .none } },
    }) |case| {
        var args: std.ArrayList([]const u8) = .empty;
        defer args.deinit(gpa);
        try args.append(gpa, "describe");
        try args.appendSlice(gpa, case.args);
        try args.append(gpa, case.rev);
        const expected = try gitSays(gpa, io, &r, args.items);
        defer gpa.free(expected);
        const got = try relicSays(gpa, io, &repo, case.rev, case.options);
        defer gpa.free(got);
        std.testing.expectEqualStrings(expected, got) catch |err| {
            std.debug.print("git describe {any} differs\n", .{case.args});
            return err;
        };
    }
}

test "describe --all names a commit after a tag object under any ref, as git does" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var r = try testgit.Repo.init(gpa, io, &.{});
    defer r.deinit();
    try r.exec(io, &.{ "commit", "-q", "--allow-empty", "-m", "a" });
    try r.exec(io, &.{ "checkout", "-q", "--detach" });
    try r.exec(io, &.{ "branch", "-D", "main" });
    try r.exec(io, &.{ "tag", "-a", "-m", "one", "v1" });
    const tag = try r.line(io, &.{ "rev-parse", "refs/tags/v1" });
    defer gpa.free(tag);
    try r.exec(io, &.{ "tag", "-d", "v1" });
    for ([_][]const u8{ "refs/x", "refs/pr/1", "refs/keep/v1", "refs/custom/v1" }) |ref| {
        try r.exec(io, &.{ "update-ref", ref, tag });
        var repo = try Repository.open(gpa, io, r.dir, .{});
        defer repo.deinit(io);
        const expected = try gitSays(gpa, io, &r, &.{ "describe", "--all", "HEAD" });
        defer gpa.free(expected);
        const got = try relicSays(gpa, io, &repo, "HEAD", .{ .all = true, .grants = .none });
        defer gpa.free(got);
        try std.testing.expectEqualStrings(expected, got);
        try r.exec(io, &.{ "update-ref", "-d", ref });
    }
}

test "a ref that is broken names nothing, and describe names the commit after the others, as git does" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var r = try testgit.Repo.init(gpa, io, &.{});
    defer r.deinit();
    try r.exec(io, &.{ "commit", "-q", "--allow-empty", "-m", "one" });
    try r.exec(io, &.{ "commit", "-q", "--allow-empty", "-m", "two" });
    try r.exec(io, &.{ "tag", "-a", "-m", "one", "v1" });
    const tip = try r.line(io, &.{ "rev-parse", "HEAD" });
    defer gpa.free(tip);
    // A symbolic ref to an empty file, two that go round, and one to a name
    // no ref has.
    try r.writeFile(io, ".git/refs/tags/empty", "");
    try r.writeFile(io, ".git/refs/tags/hollow", "ref: refs/tags/empty\n");
    try r.writeFile(io, ".git/refs/tags/round", "ref: refs/tags/about\n");
    try r.writeFile(io, ".git/refs/tags/about", "ref: refs/tags/round\n");
    try r.writeFile(io, ".git/refs/tags/odd", "ref: refs/heads/no..name\n");
    var repo = try Repository.open(gpa, io, r.dir, .{});
    defer repo.deinit(io);
    const cases = [_]struct { args: []const []const u8, options: Options, named: []const u8 }{
        .{ .args = &.{ "describe", tip }, .options = .{ .grants = .none }, .named = "v1\n" },
        .{ .args = &.{ "describe", "--all", tip }, .options = .{ .all = true, .grants = .none }, .named = "tags/v1\n" },
        .{ .args = &.{ "describe", "--contains", tip }, .options = .{ .contains = true, .grants = .none }, .named = "v1^0\n" },
    };
    for (cases) |case| {
        const expected = try gitSays(gpa, io, &r, case.args);
        defer gpa.free(expected);
        try std.testing.expectEqualStrings(case.named, expected);
        const got = try relicSays(gpa, io, &repo, tip, case.options);
        defer gpa.free(got);
        try std.testing.expectEqualStrings(expected, got);
    }
}

test "describe --contains names a commit behind any number of merges" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var r = try testgit.Repo.init(gpa, io, &.{});
    defer r.deinit();
    // The distance to the last commit is past 32 bits: each merge has the
    // root for its first parent and the merge before it for its second.
    const merges = 65_600;
    var stream: std.ArrayList(u8) = .empty;
    defer stream.deinit(gpa);
    try stream.appendSlice(gpa, "commit refs/heads/main\nmark :1\ncommitter A <a@b> 1700000000 +0000\ndata 0\n\n");
    try stream.appendSlice(gpa, "commit refs/heads/main\nmark :2\ncommitter A <a@b> 1700000000 +0000\ndata 0\nfrom :1\n\n");
    for (3..3 + merges) |mark| {
        try stream.print(gpa, "commit refs/heads/main\nmark :{d}\ncommitter A <a@b> 1700000000 +0000\ndata 0\nfrom :1\nmerge :{d}\n\n", .{ mark, mark - 1 });
    }
    try stream.print(gpa, "reset refs/tags/v1\nfrom :{d}\n\nreset refs/heads/last\nfrom :2\n\ndone\n", .{2 + merges});
    gpa.free(try r.runInput(io, &.{ "fast-import", "--quiet", "--force", "--done" }, stream.items));

    var repo = try Repository.open(gpa, io, r.dir, .{});
    defer repo.deinit(io);
    const last = try describe(gpa, io, &repo, "last", .{ .contains = true, .grants = .none });
    defer gpa.free(last);
    try expect.equal("v1".len + merges * "^2".len, last.len);
    try std.testing.expect(std.mem.startsWith(u8, last, "v1^2^2"));
    try std.testing.expect(std.mem.endsWith(u8, last, "^2^2"));
    const root = try describe(gpa, io, &repo, "last~1", .{ .contains = true, .grants = .none });
    defer gpa.free(root);
    try std.testing.expectEqualStrings("v1~1", root);
}

test "describe --contains reads the commits from the tags down to the one asked about, and none of them where a commit-graph holds them" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const faults = try shakedown.FaultIo.init(gpa, io, .{});
    defer faults.deinit();
    var opened: [2]u64 = undefined;
    for ([_]usize{ 60, 240 }, &opened) |commits, *count| {
        var r = try testgit.Repo.init(gpa, io, &.{});
        defer r.deinit();
        // Every commit in a file of its own, so that reading one opens one,
        // and all of them within a day, so that no date ends the walk.
        try r.setConfig(io, "fastimport.unpackLimit", "100000");
        var stream: std.ArrayList(u8) = .empty;
        defer stream.deinit(gpa);
        for (1..commits + 1) |mark| {
            try stream.print(gpa, "commit refs/heads/main\nmark :{d}\ncommitter A <a@b> {d} +0000\ndata 0\n", .{ mark, 1_700_000_000 + mark });
            if (mark > 1) try stream.print(gpa, "from :{d}\n", .{mark - 1});
            try stream.append(gpa, '\n');
        }
        try stream.print(gpa, "reset refs/tags/v1\nfrom :{d}\n\ndone\n", .{commits});
        gpa.free(try r.runInput(io, &.{ "fast-import", "--quiet", "--done" }, stream.items));
        const asked = try r.line(io, &.{ "rev-parse", "main~5" });
        defer gpa.free(asked);
        const oid = try Oid.parse(.sha1, asked);
        for ([_]bool{ false, true }) |with_graph| {
            if (with_graph) try r.exec(io, &.{ "commit-graph", "write", "--reachable" });
            var repo = try Repository.open(gpa, faults.io(), r.dir, .{});
            defer repo.deinit(faults.io());
            var d = try Describer.init(gpa, faults.io(), &repo, .{ .contains = true, .grants = .none });
            defer d.deinit();
            faults.reset();
            const name = try d.describe(faults.io(), oid);
            defer gpa.free(name);
            try std.testing.expectEqualStrings("v1~5", name);
            count.* = faults.count(.dirOpenFile);
        }
    }
    try expect.equal(opened[0], opened[1]);
    try std.testing.expect(opened[1] < 60);
}

test "describe names a blob after the first commit that holds it, and a dirty HEAD as git does" {
    // git 2.52 reworked describing a blob; this is its answer.
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var f: Fixture = undefined;
    try Fixture.init(gpa, io, &f);
    defer f.deinit(gpa);
    var repo = try Repository.open(gpa, io, f.r.dir, .{});
    defer repo.deinit(io);
    for ([_][]const u8{ "HEAD:c3", "HEAD:s1", "topic:t1" }) |spec| {
        const blob = try f.r.line(io, &.{ "rev-parse", spec });
        defer gpa.free(blob);
        const expected = try gitSays(gpa, io, &f.r, &.{ "describe", blob });
        defer gpa.free(expected);
        const got = try relicSays(gpa, io, &repo, blob, .{ .grants = .none });
        defer gpa.free(got);
        try std.testing.expectEqualStrings(expected, got);
    }
    const tree = try f.r.line(io, &.{ "rev-parse", "HEAD^{tree}" });
    defer gpa.free(tree);
    try expect.failure(error.NotCommitOrBlob, describe(gpa, io, &repo, tree, .{ .grants = .none }));

    var warnings: warning.Warnings = .init(gpa);
    defer warnings.deinit();
    const misnamed = try describe(gpa, io, &repo, f.commits.items[0][1], .{ .warnings = &warnings, .grants = .none });
    defer gpa.free(misnamed);
    // `alias` names a tag object that calls itself `real`, on c1.
    try std.testing.expect(warnings.items.items.len == 1);

    const clean = try head(gpa, io, &repo, .{ .dirty = "-dirty", .grants = .none });
    defer gpa.free(clean);
    try f.r.writeFile(io, "c7", "changed");
    for ([_]Options{ .{ .dirty = "-dirty", .grants = .none }, .{ .dirty = ".mod", .grants = .none }, .{ .broken = "-broken", .grants = .none } }, [_][]const []const u8{
        &.{ "describe", "--dirty" }, &.{ "describe", "--dirty=.mod" }, &.{ "describe", "--broken" },
    }) |options, args| {
        const expected = try gitSays(gpa, io, &f.r, args);
        defer gpa.free(expected);
        const got = try head(gpa, io, &repo, options);
        defer gpa.free(got);
        try std.testing.expectEqualStrings(expected[0 .. expected.len - 1], got);
        try std.testing.expect(std.mem.endsWith(u8, got, if (options.dirty) |m| m else "-dirty"));
    }
}
